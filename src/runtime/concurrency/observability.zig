//! P0-12 — immutable-generation snapshot stores for runtime observability.
//!
//! This module is the mechanics half of the P0-12 remediation (the
//! concurrent-observers-to-global-runtime-snapshot trust boundary): the
//! process-listing and trace-ring captures behind `abi.zig`'s
//! `zap_introspect_*` / `zap_trace_*` exports and, through them, Zap's
//! `RuntimeInfo`. It replaces the former mutable global capture storage
//! (`introspect_snapshot_storage` / `trace_snapshot_storage`, overwritten
//! under a spinlock while every getter read it unlocked) with IMMUTABLE,
//! REFERENCE-COUNTED GENERATIONS reached only through opaque,
//! generation-validated SNAPSHOT HANDLES.
//!
//! ## The generation discipline (the P0-12 invariants)
//!
//!   * **One capture = one immutable generation (I1).** A generation is a
//!     SINGLE allocation: a header (atomic refcount, readable record count,
//!     allocation capacity, and the freeing allocator) followed by the
//!     trailing record array, copied in at construction and never mutated
//!     afterwards. Publication is one release-store swap of the store's
//!     publication slot.
//!   * **Retain before read (I2).** A reader holds an open snapshot handle
//!     — the handle IS the retain (one refcount per open handle). Every
//!     read validates the handle and copies the COMPLETE record out by
//!     value while that retain is held, so one logical observation can
//!     never assemble fields from different generations (the D4
//!     cross-record mixing defect).
//!   * **Writers never mutate published storage (I3).** A new capture
//!     allocates a FRESH generation and releases only the store's own
//!     publication reference to its predecessor; storage a reader still
//!     retains is never freed, reallocated, or overwritten (the D1/D2
//!     torn-read and use-after-realloc defects).
//!   * **Reclaim at zero only (I4).** Generation storage is freed exactly
//!     when its refcount reaches zero, never before. Publication is
//!     bounded: a long-lived retain adds exactly one live generation no
//!     matter how many captures race past it, and writers never wait on
//!     readers.
//!   * **No raw pointer crosses the seam (I5).** Handles are
//!     `{slot, generation, kind}` words into a bounded generational handle
//!     table (the pid-table / blob-domain slot discipline); getters
//!     validate the handle, bounds-check against the generation's
//!     immutable count, and copy fields out by value.
//!   * **Independent observer lifetimes (I6).** Ownership is tracked
//!     per-process in a `SnapshotLedger` on the PCB (mirroring the blob
//!     ledger); teardown drains exactly the dying process's handles, so a
//!     killed or exited observer can never invalidate another observer's
//!     generation.
//!   * **Shutdown safety (I7).** `shutdown` revokes the publication slot
//!     and reclaims only unretained generations; a retained generation
//!     stays fully valid until its last release. The store self-frees when
//!     nothing can reach it any more (shut down, publication revoked, no
//!     live generations) — the generation header carries its allocator, so
//!     reclamation never depends on the store outliving its generations.
//!   * **Stale handles fail typed (I8).** A released, fabricated, or
//!     recycled-slot handle misses generation validation and yields
//!     `error.InvalidHandle` / `.invalid_handle` — never a use-after-free,
//!     never an alias of a newer generation.
//!   * **Explicit disabled behavior (I9).** A fresh store publishes a
//!     permanently-empty generation, so the read API is total from
//!     construction on — no dangling publication, ever. Trace-OFF builds
//!     simply never publish non-empty generations through the same path.
//!   * **Gate-off identical path (I10).** The same retain/release/
//!     publication code runs uncontended when concurrency is compiled
//!     down (P0-11 convention): one code path, correctness-first
//!     `std.atomic.Mutex` around handle-table mutation, release/acquire
//!     ordering on the refcount.
//!   * **Transactional OOM (I11).** An allocation failure while building
//!     or minting a generation leaves the previously published generation
//!     intact and observable; the capture fails typed and publishes
//!     nothing partial.
//!
//! The module is self-contained inside the concurrency unit (the unit
//! stays trace-staged flat): it imports only `introspection.zig` (the
//! `ProcessSnapshot` record type) and `trace.zig` (the `TraceEventRecord`
//! record type). The runtime-global store pair and the per-process ledger
//! drain wiring live in `abi.zig` / `scheduler.zig`.

const std = @import("std");

const introspection = @import("introspection.zig");
const trace_module = @import("trace.zig");

/// An opaque snapshot handle: `{slot, generation, kind}` packed into one
/// `u64` — the value that crosses the public ABI. The low 32 bits are the
/// handle-table slot, the next 31 the slot generation (0 is reserved
/// never-issued, so the all-zero word is the invalid handle), and the top
/// bit the store-kind tag, which lets a reader of bare handle bits route
/// to the owning store (`abi.zig`'s kind-generic count/release exports)
/// without a second word. Generation validation follows the pid-table
/// discipline: a stale or fabricated handle touches only type-stable slot
/// words and misses typed.
pub const SnapshotHandle = packed struct(u64) {
    /// Which generation store minted the handle.
    pub const Kind = enum(u1) {
        /// `ProcessListingStore` (the `zap_introspect_*` surface).
        process_listing = 0,
        /// `TraceStore` (the `zap_trace_*` surface).
        trace = 1,
    };

    /// Handle-table slot index.
    slot: u32,
    /// Slot generation (0 = never issued — the invalid handle).
    generation: u31,
    /// The minting store's kind.
    kind: Kind,

    /// The reserved never-valid handle (all-zero bits).
    pub const invalid = SnapshotHandle{ .slot = 0, .generation = 0, .kind = .process_listing };

    /// The raw `u64` encoding that crosses the ABI.
    pub fn toBits(handle: SnapshotHandle) u64 {
        return @bitCast(handle);
    }

    /// Reinterpret raw ABI bits as a handle. Validation happens at the
    /// store; `fromBits` itself is total for every bit pattern.
    pub fn fromBits(bits: u64) SnapshotHandle {
        return @bitCast(bits);
    }
};

/// The outcome of an explicit `release`: either the handle was live and
/// its retain was dropped, or it was stale/released/fabricated and missed
/// typed (never a fault, never a second free).
pub const ReleaseOutcome = enum {
    /// The handle was live; its generation reference was released.
    released,
    /// The handle failed validation — typed, no state changed.
    invalid_handle,
};

/// The per-owner ledger of open snapshot handles (the I6 PCB-teardown
/// discipline, mirroring `blob.zig`'s `BlobLedger`): one entry per handle
/// the owner captured and has not released. Owner-only (only the owning
/// process appends/removes while alive; the scheduler drains it at that
/// process's teardown). The bits are store-typed — an owner keeps ONE
/// ledger per store kind (handles from different stores can share bit
/// patterns apart from the kind tag, and each store drains its own).
pub const SnapshotLedger = struct {
    entries: ?[*]u64,
    entry_count: u32,
    capacity: u32,
    /// The allocator the storage came from (recorded at append so the
    /// teardown drain frees it without threading an allocator through).
    allocator: ?std.mem.Allocator,

    /// The zero ledger.
    pub const empty = SnapshotLedger{
        .entries = null,
        .entry_count = 0,
        .capacity = 0,
        .allocator = null,
    };

    const initial_capacity: u32 = 8;

    /// Record one owned handle. `allocator` must be the same on every
    /// append to one ledger (the kernel's `backing_allocator` in
    /// production; the drain frees the storage through it).
    pub fn append(
        ledger: *SnapshotLedger,
        allocator: std.mem.Allocator,
        handle_bits: u64,
    ) error{OutOfMemory}!void {
        if (ledger.entry_count == ledger.capacity) {
            const new_capacity = if (ledger.capacity == 0) initial_capacity else ledger.capacity * 2;
            const new_storage = try allocator.alloc(u64, new_capacity);
            if (ledger.entries) |old_storage| {
                @memcpy(new_storage[0..ledger.entry_count], old_storage[0..ledger.entry_count]);
                (ledger.allocator orelse allocator).free(old_storage[0..ledger.capacity]);
            }
            ledger.entries = new_storage.ptr;
            ledger.capacity = new_capacity;
        }
        ledger.allocator = allocator;
        ledger.entries.?[ledger.entry_count] = handle_bits;
        ledger.entry_count += 1;
    }

    /// Remove ONE entry matching `handle_bits`, scanning from the tail.
    /// Returns false when this owner holds no such handle — the
    /// ownership gate for explicit release: releasing a handle the
    /// calling process does not own is rejected without touching the
    /// store, so one process can never drop another's retain.
    pub fn removeOne(ledger: *SnapshotLedger, handle_bits: u64) bool {
        const entries = ledger.entries orelse return false;
        var index = ledger.entry_count;
        while (index > 0) {
            index -= 1;
            if (entries[index] == handle_bits) {
                entries[index] = entries[ledger.entry_count - 1];
                ledger.entry_count -= 1;
                return true;
            }
        }
        return false;
    }

    /// Number of open handles recorded (test/observability surface).
    pub fn ownedCount(ledger: *const SnapshotLedger) u32 {
        return ledger.entry_count;
    }
};

/// One generation store of immutable `Record` snapshots: the publication
/// slot, the generational handle table, and the lifetime discipline in
/// the module doc. Thread-safe: every operation takes the store mutex
/// (the correctness-first kernel spinlock convention — critical sections
/// are O(1) table operations plus one bounded record copy); the refcount
/// is atomic so the publication swap and reader retains order correctly.
pub fn SnapshotStore(comptime Record: type, comptime kind: SnapshotHandle.Kind) type {
    return struct {
        const Store = @This();

        /// The header of one immutable generation block. The block is ONE
        /// allocation — header plus `capacity` trailing records — freed
        /// through the carried allocator exactly when the refcount
        /// reaches zero (I4, I7). `record_count` (the readable count,
        /// `<= capacity`) is written once at construction, before
        /// publication, and never again.
        const GenerationHeader = struct {
            /// Publication slot + one per open handle. Atomic with
            /// acq_rel RMWs so the last release orders after every
            /// reader's copies.
            reference_count: std.atomic.Value(usize),
            /// How many trailing records are readable.
            record_count: usize,
            /// How many trailing records the allocation holds (the free
            /// size; `>= record_count` — a `publishFill` generation may
            /// be allocated for an upper bound and filled short).
            capacity: usize,
            /// The allocator that frees the block (post-shutdown
            /// reclamation must not depend on the store's lifetime).
            allocator: std.mem.Allocator,
        };

        /// Byte offset of the trailing records within a generation block.
        const record_offset = std.mem.alignForward(usize, @sizeOf(GenerationHeader), @alignOf(Record));
        /// Alignment of a whole generation block.
        const block_alignment = @max(@alignOf(GenerationHeader), @alignOf(Record));

        /// One handle-table slot. Slot words are type-stable (the table
        /// never shrinks and slots are never individually freed before the
        /// store's own destruction), so a fabricated handle touches only
        /// stable memory. `generation` 0 marks a vacant slot;
        /// `next_generation` is the per-slot issue counter — monotone,
        /// skipping 0, retiring the slot at the top of the space (the
        /// pid-table wrap discipline).
        const Slot = struct {
            generation: u31,
            next_generation: u32,
            block: ?*GenerationHeader,
        };

        /// Slot issue-counter value marking a retired slot (never
        /// reissued). The issuable space is the u31 generation field:
        /// `1 ..= maxInt(u31)`; the counter sitting one past the top
        /// means retired (the pid-table wrap discipline).
        const retired_generation: u32 = @as(u32, std.math.maxInt(u31)) + 1;

        /// The fill callback `publishFill` invokes on the PRIVATE,
        /// not-yet-published generation storage: write up to
        /// `buffer.len` records and return how many were written (the
        /// generation's readable count). Infallible — OOM is ruled out
        /// before the callback runs (the block is already allocated), so
        /// publication stays transactional (I11).
        pub const FillFn = *const fn (context: ?*anyopaque, buffer: []Record) usize;

        /// Optional hook invoked exactly once, just before the store's
        /// own storage is freed (see `shutdown`): the runtime clears its
        /// global store pointer here so post-destruction calls miss typed
        /// instead of dereferencing freed storage.
        pub const DestroyHook = *const fn (context: ?*anyopaque, store: *Store) void;

        /// Backing allocator for the store struct, the handle table, and
        /// every generation block.
        allocator: std.mem.Allocator,
        /// Guards the handle table, the publication slot swap, and the
        /// shutdown flag (the kernel spinlock convention:
        /// `std.atomic.Mutex` exposes only `tryLock`/`unlock`, so a
        /// blocking acquire is a `tryLock` spin).
        mutex: std.atomic.Mutex,
        /// The ONE publication slot: the generation new readers' handles
        /// are minted against. Null only after `shutdown` (I7).
        publication: ?*GenerationHeader,
        /// Set by `shutdown`; publish/reset fail typed from here on.
        shut_down: bool,
        /// The generational handle table (grows on demand, never
        /// shrinks).
        slots: std.ArrayListUnmanaged(Slot),
        /// Vacant slot indices available for reuse (LIFO).
        free_slots: std.ArrayListUnmanaged(u32),
        /// Live generations (publication + handle-retained), for the
        /// leak-exactness and bounded-publication oracles. Mutated only
        /// under the mutex; read atomically.
        live_generation_count: std.atomic.Value(usize),
        /// Open handles (each pinning exactly one generation).
        open_handle_count: std.atomic.Value(usize),
        /// See `DestroyHook`. Set once, before the store is shared.
        destroy_hook: ?DestroyHook,
        destroy_context: ?*anyopaque,

        /// Create a store publishing the permanent EMPTY generation (I9):
        /// the publication slot is never dangling, from construction to
        /// shutdown. Transactional — a mid-construction allocation failure
        /// leaves no observable partial store.
        pub fn create(allocator: std.mem.Allocator) error{OutOfMemory}!*Store {
            const store = try allocator.create(Store);
            errdefer allocator.destroy(store);
            store.* = .{
                .allocator = allocator,
                .mutex = .unlocked,
                .publication = null,
                .shut_down = false,
                .slots = .empty,
                .free_slots = .empty,
                .live_generation_count = .init(0),
                .open_handle_count = .init(0),
                .destroy_hook = null,
                .destroy_context = null,
            };
            const empty_generation = try allocateGeneration(allocator, 0);
            empty_generation.record_count = 0;
            store.publication = empty_generation;
            _ = store.live_generation_count.fetchAdd(1, .monotonic);
            return store;
        }

        inline fn lock(self: *Store) void {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        }

        inline fn unlock(self: *Store) void {
            self.mutex.unlock();
        }

        /// Allocate one generation block with room for `capacity`
        /// records (refcount 1 — the creator's reference, which becomes
        /// the publication reference at the swap). The records are
        /// undefined until filled.
        fn allocateGeneration(allocator: std.mem.Allocator, capacity: usize) error{OutOfMemory}!*GenerationHeader {
            const byte_count = record_offset + capacity * @sizeOf(Record);
            const bytes = try allocator.alignedAlloc(u8, .fromByteUnits(block_alignment), byte_count);
            const header: *GenerationHeader = @ptrCast(@alignCast(bytes.ptr));
            header.* = .{
                .reference_count = .init(1),
                .record_count = capacity,
                .capacity = capacity,
                .allocator = allocator,
            };
            return header;
        }

        /// The generation's readable records (valid while retained).
        fn generationRecords(header: *GenerationHeader) []Record {
            const pointer: [*]Record = @ptrCast(@alignCast(@as([*]u8, @ptrCast(header)) + record_offset));
            return pointer[0..header.record_count];
        }

        /// Free a generation block through its carried allocator (the
        /// refcount-zero path only).
        fn freeGeneration(header: *GenerationHeader) void {
            const byte_count = record_offset + header.capacity * @sizeOf(Record);
            const bytes: []align(block_alignment) u8 = @alignCast(@as([*]u8, @ptrCast(header))[0..byte_count]);
            header.allocator.free(bytes);
        }

        /// Drop one reference under the store mutex; at zero the block
        /// is freed and the live counter drops (I4).
        fn releaseReferenceLocked(self: *Store, header: *GenerationHeader) void {
            if (header.reference_count.fetchSub(1, .acq_rel) == 1) {
                freeGeneration(header);
                _ = self.live_generation_count.fetchSub(1, .monotonic);
            }
        }

        /// Validate a handle against the table under the mutex: kind,
        /// reserved-zero generation, slot bounds, and the slot's current
        /// generation must all match (I8).
        fn validateLocked(self: *Store, handle: SnapshotHandle) ?*GenerationHeader {
            if (handle.kind != kind) return null;
            if (handle.generation == 0) return null;
            if (@as(usize, handle.slot) >= self.slots.items.len) return null;
            const slot = &self.slots.items[handle.slot];
            if (slot.generation != handle.generation) return null;
            return slot.block;
        }

        /// Mint a handle pinning `header` (its refcount gains the handle's
        /// reference) under the mutex. Reuses a vacant slot or grows the
        /// table; a retired slot is never reissued (a fresh slot is carved
        /// instead), so a stale handle can never alias a recycled slot's
        /// new generation.
        fn mintHandleLocked(self: *Store, header: *GenerationHeader) error{OutOfMemory}!SnapshotHandle {
            var slot_index: ?u32 = null;
            while (self.free_slots.pop()) |candidate| {
                if (self.slots.items[candidate].next_generation == retired_generation) continue;
                slot_index = candidate;
                break;
            }
            if (slot_index == null) {
                try self.slots.append(self.allocator, .{
                    .generation = 0,
                    .next_generation = 1,
                    .block = null,
                });
                slot_index = @intCast(self.slots.items.len - 1);
            }
            const index = slot_index.?;
            const slot = &self.slots.items[index];
            const issued: u31 = @intCast(slot.next_generation);
            slot.next_generation = if (slot.next_generation == std.math.maxInt(u31))
                retired_generation
            else
                slot.next_generation + 1;
            slot.generation = issued;
            slot.block = header;
            _ = header.reference_count.fetchAdd(1, .monotonic);
            _ = self.open_handle_count.fetchAdd(1, .monotonic);
            return .{ .slot = index, .generation = issued, .kind = kind };
        }

        /// Publish an already-filled generation (refcount 1, the new
        /// publication reference) and mint its first handle, as ONE
        /// critical section: the publication slot swaps to the new
        /// generation and the store's own reference to the predecessor is
        /// released — freeing it exactly when its refcount reaches zero
        /// (I3, I4). Typed shutdown failure publishes nothing.
        fn publishPreparedLocked(self: *Store, header: *GenerationHeader) error{OutOfMemory, Shutdown}!SnapshotHandle {
            self.lock();
            if (self.shut_down) {
                self.unlock();
                freeGeneration(header);
                return error.Shutdown;
            }
            const handle = self.mintHandleLocked(header) catch |mint_error| {
                self.unlock();
                freeGeneration(header);
                return mint_error;
            };
            const predecessor = self.publication;
            self.publication = header;
            _ = self.live_generation_count.fetchAdd(1, .monotonic);
            if (predecessor) |old| self.releaseReferenceLocked(old);
            self.unlock();
            return handle;
        }

        /// Publish `records` as one new immutable generation (I1) and
        /// return the caller's owned snapshot handle. Transactional: an
        /// allocation failure leaves the previously published generation
        /// intact and observable and mints nothing (I11).
        pub fn publish(self: *Store, records: []const Record) error{OutOfMemory, Shutdown}!SnapshotHandle {
            const header = try allocateGeneration(self.allocator, records.len);
            @memcpy(generationRecords(header), records);
            return self.publishPreparedLocked(header);
        }

        /// Publish a generation built in place: the block is allocated
        /// with room for `capacity` records, `fill` writes the actual
        /// records into the private storage and returns how many are
        /// readable, and the result is published as above. This is the
        /// one-allocation capture path for producers whose count is only
        /// bounded up front (the live-process listing; the trace ring).
        pub fn publishFill(
            self: *Store,
            capacity: usize,
            context: ?*anyopaque,
            fill: FillFn,
        ) error{OutOfMemory, Shutdown}!SnapshotHandle {
            const header = try allocateGeneration(self.allocator, capacity);
            header.record_count = fill(context, generationRecords(header));
            return self.publishPreparedLocked(header);
        }

        /// The snapshot's immutable record count. A stale handle fails
        /// typed (I8) — DISTINCT from an out-of-range index, which is a
        /// total null on `recordAt`.
        pub fn recordCount(self: *Store, handle: SnapshotHandle) error{InvalidHandle}!usize {
            self.lock();
            defer self.unlock();
            const header = self.validateLocked(handle) orelse return error.InvalidHandle;
            // The handle's own retain keeps the generation alive for the
            // whole read (I2); the count is immutable since construction.
            return header.record_count;
        }

        /// Copy the COMPLETE record at `index` out by value while the
        /// caller's handle retain is held (I2, I5) — one observation, one
        /// generation, no torn fields. Out of range against the
        /// generation's immutable count is a total null (T9); a stale
        /// handle fails typed (I8).
        pub fn recordAt(self: *Store, handle: SnapshotHandle, index: usize) error{InvalidHandle}!?Record {
            self.lock();
            defer self.unlock();
            const header = self.validateLocked(handle) orelse return error.InvalidHandle;
            if (index >= header.record_count) return null;
            return generationRecords(header)[index];
        }

        /// Release one handle under the mutex (the caller's retain; the
        /// generation is freed when its refcount reaches zero).
        fn releaseLocked(self: *Store, handle: SnapshotHandle) ReleaseOutcome {
            const header = self.validateLocked(handle) orelse return .invalid_handle;
            const slot = &self.slots.items[handle.slot];
            slot.generation = 0;
            slot.block = null;
            self.free_slots.append(self.allocator, handle.slot) catch {
                // Free-list growth failed: the slot is already vacant and
                // simply never re-enters circulation (it is not on the
                // free list) — the released handle stays correctly dead.
                slot.next_generation = retired_generation;
            };
            _ = self.open_handle_count.fetchSub(1, .monotonic);
            self.releaseReferenceLocked(header);
            return .released;
        }

        /// Whether the store's own storage may be reclaimed: shut down,
        /// publication revoked, and no live generation left (open handles
        /// imply live generations, so this subsumes "no open handles").
        fn destructionDueLocked(self: *Store) bool {
            return self.shut_down and self.publication == null and
                self.live_generation_count.load(.monotonic) == 0;
        }

        /// Free the store's own storage after `destructionDueLocked`
        /// fired (called AFTER the mutex is released — the mutex lives in
        /// the freed storage). The destroy hook runs first, so the
        /// runtime's global pointer is cleared before the bytes go away.
        fn destroyStorage(self: *Store) void {
            const allocator = self.allocator;
            const hook = self.destroy_hook;
            const context = self.destroy_context;
            self.slots.deinit(allocator);
            self.free_slots.deinit(allocator);
            if (hook) |destroy_hook| destroy_hook(context, self);
            allocator.destroy(self);
        }

        /// Unlock-and-maybe-destroy epilogue shared by every path that
        /// can drop the last reference.
        fn unlockDestroyingIfDue(self: *Store, due: bool) void {
            self.unlock();
            if (due) self.destroyStorage();
        }

        /// Explicit close: drop the caller's retain. Typed
        /// `.invalid_handle` on a stale/released/fabricated handle —
        /// never a fault, never a second free (I8). Post-shutdown this is
        /// the path that reclaims retained generations (I7) and,
        /// ultimately, the store itself.
        pub fn release(self: *Store, handle: SnapshotHandle) ReleaseOutcome {
            self.lock();
            const outcome = self.releaseLocked(handle);
            const due = self.destructionDueLocked();
            self.unlockDestroyingIfDue(due);
            return outcome;
        }

        /// PCB-teardown drain (I6): release every handle the ledger
        /// records, then free the ledger's own storage — exactly the
        /// dying owner's handles, never another observer's. Resets the
        /// ledger to `empty`.
        ///
        /// Fast path (P0-12 R1, mirroring `blob.zig`'s
        /// `BlobLedger.releaseAllOwned`): an owner that never captured
        /// has no entries storage, so the drain returns WITHOUT touching
        /// the store — a process exit must not serialize on the global
        /// store mutexes when there is nothing to drain.
        pub fn releaseAllOwned(self: *Store, ledger: *SnapshotLedger) void {
            const entries = ledger.entries orelse {
                std.debug.assert(ledger.entry_count == 0);
                ledger.* = .empty;
                return;
            };
            self.lock();
            for (entries[0..ledger.entry_count]) |handle_bits| {
                _ = self.releaseLocked(.fromBits(handle_bits));
            }
            if (ledger.allocator) |allocator| allocator.free(entries[0..ledger.capacity]);
            ledger.* = .empty;
            const due = self.destructionDueLocked();
            self.unlockDestroyingIfDue(due);
        }

        /// Revoke the current publication by installing a fresh EMPTY
        /// generation (the trace-reset semantic): retained readers keep
        /// their old generation untouched, and new captures observe only
        /// the fresh window. Transactional on OOM — the old publication
        /// stays installed.
        pub fn resetPublication(self: *Store) error{OutOfMemory, Shutdown}!void {
            const empty_generation = try allocateGeneration(self.allocator, 0);
            empty_generation.record_count = 0;
            self.lock();
            if (self.shut_down) {
                self.unlock();
                freeGeneration(empty_generation);
                return error.Shutdown;
            }
            const predecessor = self.publication;
            self.publication = empty_generation;
            _ = self.live_generation_count.fetchAdd(1, .monotonic);
            if (predecessor) |old| self.releaseReferenceLocked(old);
            self.unlock();
        }

        /// Revoke the publication slot and reclaim every unretained
        /// generation (I7). Retained generations stay FULLY valid — reads
        /// and releases through their handles keep working — until the
        /// last release; when nothing can reach the store any more (no
        /// publication, no live generations) its own storage self-frees
        /// here or at that last release. Once-only: calling `shutdown`
        /// twice is a contract violation (the store may already be
        /// freed).
        pub fn shutdown(self: *Store) void {
            self.lock();
            if (!self.shut_down) {
                self.shut_down = true;
                const predecessor = self.publication;
                self.publication = null;
                if (predecessor) |old| self.releaseReferenceLocked(old);
            }
            const due = self.destructionDueLocked();
            self.unlockDestroyingIfDue(due);
        }

        /// Live generations right now (publication + handle-retained) —
        /// the bounded-publication and leak-exactness oracle.
        pub fn liveGenerationCount(self: *Store) usize {
            return self.live_generation_count.load(.monotonic);
        }

        /// Open handles right now (each pinning exactly one generation).
        pub fn openHandleCount(self: *Store) usize {
            return self.open_handle_count.load(.monotonic);
        }
    };
}

/// The process-listing generation store (the `zap_introspect_*` surface).
pub const ProcessListingStore = SnapshotStore(introspection.ProcessSnapshot, .process_listing);

/// The trace-event generation store (the `zap_trace_*` surface). Trace-OFF
/// builds run the identical store with permanently-empty generations (I9).
pub const TraceStore = SnapshotStore(trace_module.TraceEventRecord, .trace);

/// The runtime-global store pair, shared with every scheduler core via
/// `Scheduler.Options.observability` so PCB teardown drains each dying
/// process's per-kind snapshot ledgers into the right store (I6).
pub const Stores = struct {
    /// The process-listing store.
    listing: *ProcessListingStore,
    /// The trace-event store.
    trace: *TraceStore,
};
