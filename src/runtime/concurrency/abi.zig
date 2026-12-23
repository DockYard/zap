//! Zap concurrency kernel — C-ABI intrinsic bridge (P2-J1).
//!
//! The minimal `zap_proc_*` intrinsic surface that makes the Phase 1
//! kernel (`concurrency.zig`) callable from Zap user binaries. This file
//! is the ROOT of the kernel compilation unit: the build driver
//! (`src/concurrency_driver.zig`) compiles it per target through the
//! Zig-fork primitive `zap_fork_compile_zig_to_object` — exactly like
//! manager sources (plan §4) — and the resulting object is spliced into
//! the user binary's link line via `zir_compilation_add_link_object_file`
//! when the `runtime_concurrency` gate is ON. The gate is comptime and
//! defaults OFF: no gate, no object, no `zap_proc_*` symbol anywhere in
//! the binary (the plan §3 zero-cost guarantee).
//!
//! ## ABI conventions (mirroring `docs/memory-manager-abi.md`)
//!
//! * Every export is `callconv(.c)` with fixed-width/pointer-only
//!   parameters. No Zig error unions cross the boundary: failures are
//!   signaled by documented sentinel returns (`Pid.invalid` bits = 0 for
//!   pid-returning calls, negative `i32` codes otherwise).
//! * Pids travel as their raw `u64` encoding (`Pid.toBits`); `0` is the
//!   canonical invalid pid (never issued — generation 0 is reserved).
//! * The consuming side of this surface is `src/runtime.zig`'s
//!   comptime-gated `ZapConcurrencyRuntime` extern mirror; the two
//!   declaration sets MUST stay signature-identical (drift fails at link
//!   time or corrupts at runtime — both sides carry this cross-reference).
//! * P2-J2/J3's ZIR lowering calls these intrinsics through the same
//!   extern shapes; nothing here assumes a Zig caller.
//!
//! ## Threading contract (single-scheduler Phase 2 posture)
//!
//! Exactly ONE thread — "the driver thread", the thread that called
//! `zap_proc_runtime_init` — may call `zap_proc_spawn`,
//! `zap_proc_run_until_quiescent`, and `zap_proc_runtime_deinit`.
//! Process-scoped intrinsics run inside process bodies, which execute on
//! that same thread (the kernel's cooperative fibers run on the thread
//! that drives the scheduler). This is the Phase 1 scheduler's own
//! contract (`scheduler.zig` module doc) surfaced through the ABI;
//! Phase 4's M:N scheduler revises it behind the same intrinsic names.
//!
//! ## The current-process handle (plan A.2.4 / A.4.1)
//!
//! Process-scoped intrinsics take an explicit opaque `process` handle —
//! the value the kernel passed to the process entry function. This is
//! the kernel's parameter-threading discipline carried across the C-ABI
//! boundary: no TLS read per intrinsic call. Appendix A.4.1's
//! register-vs-parameter-vs-TLS decision for compiled Zap code stays
//! open; parameter threading is the shape that keeps every option
//! available to P2-J2/J3 (an ambient-lookup variant can be added
//! additively if Phase 2 measurement picks TLS). Passing anything other
//! than the entry-delivered handle is undefined behavior — the handle is
//! a `*ProcessContext` borrowed from the process's own fiber frame.
//!
//! ## Payload seam (P2-J5)
//!
//! `zap_proc_send` carries OPAQUE PAYLOAD BYTES: the deep-copy walker
//! that turns a Zap value graph into a detachable pool-carved fragment
//! is plan item 2.4 (job P2-J5). Until it lands, this bridge copies the
//! caller's bytes into a heap block owned by the message system and
//! tracked in the runtime's payload ledger:
//!
//! * delivered payloads are freed by `zap_proc_envelope_free`;
//! * payloads still sitting in a mailbox when the receiver is torn down,
//!   or held in its envelope custody, are freed by the kernel's teardown
//!   through the signal runtime's payload seam (`signalPayloadFree`),
//!   before the receiver's exit signals go out — so a sender cannot pin
//!   memory by sending to processes that die.
//!
//! The ledger is exact: every block is freed by the event that consumes
//! it (an `zap_proc_envelope_free`, a receiver teardown, a dead-lettered
//! send undoing its block). `zap_proc_runtime_deinit` first tears every
//! process still live at deinit down through that same teardown
//! (`shutdownAndDeinit`), so each straggler frees its own blocks, and only
//! then sweeps the ledger: a backstop that meets only blocks no consuming
//! event reached, of which a correct runtime has none. The kernel test
//! suite asserts the ledger drains to zero. The ABI contract (opaque bytes in,
//! borrowed `{pointer,length}` view out, receiver frees via
//! `zap_proc_envelope_free`) is unchanged by the P2-J5 replacement.
//!
//! ## Process-heap manager binding (plan item 2.4 / P2-J5)
//!
//! Spawned processes bind the REAL manifest memory manager as their PCB
//! manager context, through the kernel adapter `ManifestManagerBinding`.
//! The gated-on runtime bootstrap (`src/runtime.zig`,
//! `concurrencyStartupForEntry`) hands the kernel the manifest manager's
//! v1.x core vtable + live context via `zap_proc_bind_manager` right after
//! `zap_proc_runtime_init`; `zap_proc_spawn` then binds every process to
//! it. This REPLACED the Phase-1 std-allocator bootstrap arena (the
//! no-fallbacks rule — the placeholder is gone, not layered over), the
//! replacement `process.zig`'s "Manager binding" module doc reserved for
//! this item. Phase-2 is single-model (ARC) and single-scheduler, so the
//! binding is the one shared binary-wide ARC instance and the adapter's
//! `teardown` is a no-op; the per-process private-instance model with a
//! real per-process wholesale free is the documented Phase-3 seam (plan
//! item 3.1). See `ManifestManagerBinding` for the full rationale.
//!
//! ## Exit semantics (Phase 5 seam)
//!
//! `zap_proc_exit` tears the calling process down through the kernel's
//! kill path (`pending_kill` + safepoint yield — the only teardown
//! reachable from arbitrary call depth on a cooperative fiber). Exit
//! REASONS (`:normal` vs abnormal, links/monitors/exit signals) are
//! Phase 5 (plan 5.1); until then an intrinsic exit is indistinguishable
//! from a kill in the scheduler's counters, and a process body that
//! simply returns remains the "normal exit" shape.

const std = @import("std");
const builtin = @import("builtin");
const concurrency = @import("concurrency.zig");
const traced_root_admission = @import("traced_root_admission.zig");
const root_provider_abi = @import("root_provider_abi.zig");

const process_module = @import("process.zig");
const envelope_pool_module = @import("envelope_pool.zig");
const mailbox_module = @import("mailbox.zig");
const pid_table = @import("pid_table.zig");
const trace_module = @import("trace.zig");
const observability = @import("observability.zig");

/// Backing allocator for the runtime structures this bridge creates (pid
/// table, envelope-pool pages, scheduler records, observability stores,
/// bootstrap manager states). The page allocator is deliberate: it
/// allocates straight from the OS (mmap), carries no C-runtime init-order
/// dependency, and keeps kernel memory visibly separate from whatever
/// allocator user code links. (Since 7.1a the kernel object always
/// compiles with `link_libc = true` — matching the final binary, so the
/// `std.c` seams the kernel reads resolve on every target — but the page
/// allocator remains the right choice on its own merits, not as a libc
/// workaround.) The small blocks the runtime allocates per message and per
/// process are the exception: see `message_and_process_block_allocator`.
const backing_allocator = std.heap.page_allocator;

/// Backing allocator for the small blocks whose lifetime is one message or
/// one process:
///
/// * payload-ledger blocks (`Ledger`): copied-send payloads, spawn
///   closures, exit/`DOWN` signal payloads, dead-letter forwards and socket
///   flight cells;
/// * per-process manager bindings (`ProcessManagerBinding`), one per spawn.
///
/// These are small, variable-count blocks that one thread allocates and
/// another may free: a payload on the receiver's core, a sender undoing a
/// failed send, or a teardown; a binding on whichever core tears its
/// process down after a steal. That is the workload a general-purpose
/// allocator exists for. libc's allocator, linked into the kernel object
/// since 7.1a, serves it from size-classed, thread-safe heaps with
/// cross-thread free. It hands freed memory back under its own bounded
/// policy (freed small blocks are reused or returned under memory pressure,
/// large blocks are unmapped).
///
/// The page allocator this replaces mapped a fresh OS region for every
/// block and unmapped it on free, so every copied `Process.send` paid an
/// mmap and a munmap (P1-PROG-03a CP5 finding D1: an 8-byte round trip
/// cost 8-13 us against ~200 ns for the kernel ping-pong), and so did
/// every spawn for its binding. A kernel slab that amortizes pages for
/// these blocks would re-implement this allocator, and the walker's
/// serialized message on the same send already lives in it
/// (`src/runtime.zig`, `serializeMessage`). Ownership does not change: the
/// ledger stays the message system's accounting and sweep authority for
/// every payload block, no process's memory manager ever sees one, and a
/// binding still lives exactly as long as its process.
const message_and_process_block_allocator = std.heap.c_allocator;

// ---------------------------------------------------------------------------
// C-ABI result codes
// ---------------------------------------------------------------------------

/// `i32` result codes shared by the status-returning intrinsics. Success
/// and domain outcomes are non-negative; failures are negative. The
/// numeric values are ABI — the runtime-side mirror and future ZIR
/// lowering compare against them directly.
pub const ZapProcStatus = struct {
    /// Operation completed (send: message delivered).
    pub const ok: i32 = 0;
    /// Send-only outcome: the target pid did not resolve; the message
    /// was dropped (Erlang dead-letter semantics — not an error).
    pub const dead_lettered: i32 = 1;
    /// String-tier outcome (`zap_blob_string_concat`): the base pointer
    /// is not the calling process's whole-blob-backed string view, so
    /// the blob tier declines and the runtime keeps its ordinary string
    /// path (not an error — the common case for every non-promoted
    /// string).
    pub const string_not_blob_backed: i32 = 2;
    /// Region-send outcome (`zap_proc_send_region`, P1-PROG-03a): the target
    /// is live but not admitted to the sender's relocation domain (or the
    /// sender is not relocation-admitted). Nothing was enqueued or
    /// allocated; the sender still owns the region and sends a copy instead
    /// (not an error — `Process.send_move` promises a copy to every receiver
    /// outside the sender's domain).
    pub const relocation_domain_mismatch: i32 = 3;
    /// The runtime is not initialized (or was already deinitialized).
    pub const not_initialized: i32 = -1;
    /// `zap_proc_runtime_init` was called on an already-live runtime.
    pub const already_initialized: i32 = -2;
    /// Allocation failure inside the runtime.
    pub const out_of_memory: i32 = -3;
    /// `zap_proc_bind_manager` / `zap_proc_register_manager` was handed a core
    /// vtable whose ABI the kernel cannot consume (major != 1, or a sub-v1.0
    /// `size`).
    pub const manager_abi_unsupported: i32 = -4;
    /// `zap_proc_register_manager` / `zap_proc_spawn_at` was given a manager
    /// index outside `[0, MAX_MANAGER_SLOTS)`.
    pub const manager_index_out_of_range: i32 = -5;
    /// A `zap_blob_*` intrinsic was handed a blob handle the calling process
    /// does not own (its ledger holds no reference — a use-after-release, a
    /// forged/re-typed handle, or a release without a matching acquisition).
    /// The runtime surfaces this as a loud panic, never a silent no-op.
    pub const blob_not_owned: i32 = -6;
    /// A `zap_socket_*` intrinsic was handed a socket handle the calling
    /// process does not own (its ledger holds no such handle — a
    /// use-after-close, a forged handle, or a close of a socket it never
    /// owned). The runtime surfaces this as a loud panic (the stale-handle
    /// discipline), never a silent no-op. Distinct from the positive
    /// `socket_io.Reason` codes `zap_socket_connect`/`listen` return.
    pub const socket_not_owned: i32 = -7;
    /// `zap_proc_register_manager` / `zap_proc_bind_manager` was handed a core
    /// that declares the TRACED reclamation model while some root class has
    /// no provider for process fibers on this target
    /// (`traced_root_admission.processFiberRootSupport`, P0-09). The slot is
    /// left unchanged, so no process can ever get a heap from the core.
    /// Registration runs at startup, before user code, so the runtime stops
    /// the image there. The value lives in `traced_root_admission.zig`, which
    /// the runtime-mirror drift test can import.
    pub const manager_root_classes_missing: i32 = traced_root_admission.manager_root_classes_missing_status;
    /// `zap_proc_install_root_provider` was handed a provider whose
    /// `version` the kernel does not know or whose `size` is smaller than the
    /// v1 provider (P0-09).
    pub const root_provider_unsupported: i32 = -9;
    /// `zap_proc_install_root_provider` was called again in the same runtime
    /// cycle: the runtime installs its provider exactly once (P0-09).
    pub const root_provider_already_installed: i32 = -10;
};

/// The C-ABI process entry shape `zap_proc_spawn` accepts. `process` is
/// the opaque current-process handle (see the module doc) that the body
/// threads into every process-scoped intrinsic; `argument` is the
/// caller's opaque argument, delivered verbatim. Returning from the
/// entry is the normal-exit path.
pub const ZapProcEntry = *const fn (
    process: *anyopaque,
    argument: ?*anyopaque,
) callconv(.c) void;

// ---------------------------------------------------------------------------
// Payload / closure ledger
// ---------------------------------------------------------------------------

/// Header of one runtime-owned heap block (message payload or spawn
/// closure), linked into the runtime's ledger: the event that consumes a
/// block frees it (a receive, a receiver's teardown, a process's first
/// quantum or its teardown before one). `zap_proc_runtime_deinit` tears
/// the processes still live at deinit down first, so they free their own
/// blocks, and then sweeps only what no consuming event reached.
/// Blocks are the P2-J5 seam described in the module doc. The memory comes
/// from the ledger's backing allocator (`message_and_process_block_allocator`
/// in production); the header and body share one allocation.
const LedgerBlock = struct {
    previous: ?*LedgerBlock,
    next: ?*LedgerBlock,
    /// Byte length of the caller-visible region that FOLLOWS this header
    /// in the same allocation.
    body_byte_length: usize,

    /// First byte of the caller-visible region.
    fn bodyPointer(block: *LedgerBlock) [*]u8 {
        const raw: [*]u8 = @ptrCast(block);
        return raw + @sizeOf(LedgerBlock);
    }

    /// Recover the header from a caller-visible body pointer.
    fn fromBodyPointer(body: [*]const u8) *LedgerBlock {
        const raw = @intFromPtr(body) - @sizeOf(LedgerBlock);
        return @ptrFromInt(raw);
    }
};

/// Intrusive doubly-linked ledger of live `LedgerBlock`s with an exact
/// count. Allocation and free run on any thread (see `lock`).
const Ledger = struct {
    /// Where every block's memory comes from and goes back to. Thread-safe
    /// with cross-thread free (a block allocated on a sender's core is freed
    /// on its receiver's), and it owns all caching of freed memory: the
    /// ledger keeps none, so a consumed block's bytes go straight back to
    /// it. Production passes `message_and_process_block_allocator`.
    backing_allocator: std.mem.Allocator,
    head: ?*LedgerBlock = null,
    live_block_count: usize = 0,
    /// Guards the intrusive list and the count (P4-J1): under M:N a `send` on
    /// any core allocates a payload block here, and a receiver's teardown on any
    /// core frees one, so both ends run cross-thread. A `std.atomic.Mutex`
    /// spinlock by kernel convention; the critical section is O(1) list surgery.
    /// The backing-allocator call itself is done OUTSIDE the lock (the
    /// allocator is thread-safe on its own) so it does not serialize senders.
    lock: std.atomic.Mutex = .unlocked,

    /// An empty ledger whose blocks come from `block_allocator`. Allocates
    /// nothing.
    fn init(block_allocator: std.mem.Allocator) Ledger {
        return .{ .backing_allocator = block_allocator };
    }

    fn acquire(ledger: *Ledger) void {
        while (!ledger.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn allocate(ledger: *Ledger, body_byte_length: usize) error{OutOfMemory}!*LedgerBlock {
        const raw = ledger.backing_allocator.alignedAlloc(
            u8,
            .of(LedgerBlock),
            @sizeOf(LedgerBlock) + body_byte_length,
        ) catch return error.OutOfMemory;
        const block: *LedgerBlock = @ptrCast(@alignCast(raw.ptr));
        ledger.acquire();
        defer ledger.lock.unlock();
        block.* = .{
            .previous = null,
            .next = ledger.head,
            .body_byte_length = body_byte_length,
        };
        if (ledger.head) |head| head.previous = block;
        ledger.head = block;
        ledger.live_block_count += 1;
        return block;
    }

    fn free(ledger: *Ledger, block: *LedgerBlock) void {
        {
            ledger.acquire();
            defer ledger.lock.unlock();
            if (block.previous) |previous| {
                previous.next = block.next;
            } else {
                ledger.head = block.next;
            }
            if (block.next) |next| next.previous = block.previous;
            std.debug.assert(ledger.live_block_count > 0);
            ledger.live_block_count -= 1;
        }
        ledger.freeBlockMemory(block);
    }

    fn sweep(ledger: *Ledger) void {
        while (ledger.head) |block| {
            ledger.head = block.next;
            std.debug.assert(ledger.live_block_count > 0);
            ledger.live_block_count -= 1;
            ledger.freeBlockMemory(block);
        }
        std.debug.assert(ledger.live_block_count == 0);
    }

    fn freeBlockMemory(ledger: *Ledger, block: *LedgerBlock) void {
        const raw: [*]align(@alignOf(LedgerBlock)) u8 = @ptrCast(@alignCast(block));
        ledger.backing_allocator.free(raw[0 .. @sizeOf(LedgerBlock) + block.body_byte_length]);
    }
};

// ---------------------------------------------------------------------------
// Real manifest-manager binding (plan item 3.1 / P3-J1 — per-process instances)
// ---------------------------------------------------------------------------
//
// The gated-on runtime bootstrap (`src/runtime.zig`,
// `concurrencyStartupForEntry`) hands the kernel the manifest memory
// manager's v1.x core VTABLE via `zap_proc_bind_manager` immediately after
// `zap_proc_runtime_init`. The binary's manifest model is ARC (single model
// in Phase 3), so this is the real `Memory.ARC` manager's core vtable — the
// seam the `process.zig` "Manager binding" module doc reserves for this item.
//
// Phase-3 per-process-instance discipline (plan item 3.1 — the BEAM model,
// project memory `project_beam_process_memory_model.md`): each process owns
// its OWN manager instance (a private heap), minted at spawn by calling the
// core vtable's `init` (`ManifestManagerBinding.createProcessContext`) and
// stored as the PCB manager context. The adapter's `teardown` performs a
// REAL per-process wholesale free by calling the core vtable's `deinit` on
// that private context — the process's entire heap released in one call
// (cheaper than per-cell release; crash-safe, since a killed process's
// still-live cells are bulk-freed regardless of refcount state). This
// REPLACES the Phase-2 shared-singleton binding whose `teardown` was a
// documented no-op (the no-fallbacks rule — the no-op is gone, not layered
// over): a per-process wholesale free is now correct precisely because each
// process's context is private, so freeing it tears down only that
// process's heap.
//
// The kernel is deliberately manager-agnostic: it calls the ABI's own
// `init`/`deinit`/`allocate`/`deallocate` entry points and never reads the
// manager's identity (it does not know the context is an ARC slab pool).
// The core vtable is one per runtime (Phase-3 single model), so the adapter
// thunks read it from the pinned `runtime_state.manager_binding` rather than
// storing a `{core, ctx}` pair per process; the multi-manager symbol
// families are plan item 3.1's J3 follow-on. Adopting cross-process message
// payloads into a receiver's manager (plan item 2.4, the deep-copy walker)
// uses the runtime's ARC allocation path directly (`src/runtime.zig`), which
// in Phase 3 routes to the receiver process's OWN private context through the
// scheduler-published `zap_proc_active_arc_context` (`process.zig`) — not
// this kernel-side adapter, because materializing typed Zap cells needs the
// runtime value representation the kernel is deliberately free of.

/// Locally-redeclared v1.0 prefix of the memory-manager core vtable
/// (`docs/memory-manager-abi.md` §4; canonical Zig definition in
/// `src/memory/abi.zig`, self-contained ARC copy in
/// `src/memory/arc/manager.zig`). The kernel adapter calls
/// `init`/`deinit`/`allocate`/`deallocate` — `init`/`deinit` are the
/// Phase-3 per-process-instance factory (`ManifestManagerBinding` calls
/// `init` once per spawn to mint a fresh private heap and `deinit` once at
/// teardown for the real wholesale free), so they are now real typed
/// pointers rather than the Phase-2 opaque placeholders.
/// `get_capability_desc` is typed as of P6-J4: `createProcessBinding` probes
/// it once per spawn for the descriptor-only `ARSR` (watermark/reset — the
/// receive-back-edge arena auto-reset) and `STAT` (heap-bytes observability)
/// capabilities (spec §7.2/§9/§10). Redeclared per the
/// self-contained-manager convention (spec §11.1.1); the `comptime` layout
/// asserts below catch drift from the canonical definition. A newer-minor
/// manager advertises a larger `size` and appends trailing fields (spec
/// §2.3); the kernel reads only this v1.0 prefix, so it stays
/// forward-compatible.
const ZapMemoryManagerCoreV1 = extern struct {
    abi_major: u16,
    abi_minor: u16,
    size: u32,
    declared_caps: u64,
    init: *const fn (options: ?*const anyopaque) callconv(.c) ?*anyopaque,
    deinit: *const fn (context: *anyopaque) callconv(.c) void,
    allocate: *const fn (context: *anyopaque, byte_length: usize, alignment: u32) callconv(.c) ?[*]u8,
    deallocate: *const fn (context: *anyopaque, memory: [*]u8, byte_length: usize, alignment: u32) callconv(.c) void,
    get_capability_desc: *const fn (context: *anyopaque, id: u32) callconv(.c) ?*const ZapCapabilityDescV1,
};

/// Locally-redeclared `ZapCapabilityDescV1` (spec §5; canonical definition in
/// `src/memory/abi.zig`) — the record `get_capability_desc` answers with.
const ZapCapabilityDescV1 = extern struct {
    id: u32,
    version: u16,
    size: u16,
    flags: u32,
    vtable: *const anyopaque,
};

/// Locally-redeclared `ZapArenaWatermarkV1` (spec §9): a BULK_OR_NEVER
/// manager's opaque bulk-set position. The kernel stores one per process
/// binding (captured at the first proven receive-back-edge reset) and only
/// round-trips it — the four words are manager-private.
const ZapArenaWatermarkV1 = extern struct {
    chunk: ?*anyopaque,
    bump_cursor: usize,
    chunk_end: usize,
    next_chunk_size: usize,
};

/// Locally-redeclared `ZapArenaResetCapabilityV1` (spec §9) — the
/// descriptor-only `ARSR` watermark/reset capability.
const ZapArenaResetCapabilityV1 = extern struct {
    watermark: *const fn (context: *anyopaque, out_watermark: *ZapArenaWatermarkV1) callconv(.c) void,
    reset_to_watermark: *const fn (context: *anyopaque, watermark: *const ZapArenaWatermarkV1) callconv(.c) void,
};

/// Locally-redeclared `ZapStatsCapabilityV1` (spec §10) — the
/// descriptor-only `STAT` heap-bytes observability capability.
const ZapStatsCapabilityV1 = extern struct {
    heap_byte_count: *const fn (context: *anyopaque) callconv(.c) usize,
};

/// `ARSR` capability tag at the target's native endianness (spec §7.1/§9;
/// mirrors `src/memory/abi.zig`'s `ARSR_TAG` — the correspondence is locked
/// by the layout-assert discipline plus the round-trip test below).
const ARSR_TAG: u32 = std.mem.readInt(u32, "ARSR", builtin.target.cpu.arch.endian());

/// `STAT` capability tag at the target's native endianness (spec §7.1/§10).
const STAT_TAG: u32 = std.mem.readInt(u32, "STAT", builtin.target.cpu.arch.endian());

/// `REFC` capability tag at the target's native endianness (spec §7.1).
/// `createProcessBinding` reads the REFC descriptor only to mint the
/// relocation admission (the relocate slots' presence and the
/// `free_detached_region` reclaim authority).
const REFC_TAG: u32 = std.mem.readInt(u32, "REFC", builtin.target.cpu.arch.endian());

/// `RLOC` capability tag at the target's native endianness (spec §8.9;
/// mirrors `src/memory/abi.zig`'s `RLOC_TAG`).
const RLOC_TAG: u32 = std.mem.readInt(u32, "RLOC", builtin.target.cpu.arch.endian());

/// Locally-redeclared `ZapDeepWalkFn` (spec §8.3) — only so the REFC mirror
/// below carries the canonical slot types.
const ZapDeepWalkFn = *const fn (object: *anyopaque) callconv(.c) void;

/// Locally-redeclared REFCOUNT_V1 v1.2 vtable (spec §8/§8.6; canonical
/// `ZapRefcountCapabilityV1` in `src/memory/abi.zig`). The kernel never
/// dispatches retain/release — the runtime does — and reads exactly one slot:
/// `free_detached_region`, the detaching manager's reclaim authority, copied
/// into the relocation admission at spawn. A descriptor whose `size` does not
/// cover all nine slots (a v1.0/v1.1 manager) has no relocate slots and is
/// never relocation-admitted.
const ZapRefcountCapabilityV1 = extern struct {
    retain: *const fn (context: *anyopaque, object: *anyopaque) callconv(.c) void,
    release: *const fn (context: *anyopaque, object: *anyopaque, deep_walk: ?ZapDeepWalkFn) callconv(.c) void,
    retain_sized: *const fn (context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void,
    release_sized: *const fn (context: *anyopaque, object: *anyopaque, size: usize, alignment: u32, deep_walk: ?ZapDeepWalkFn) callconv(.c) void,
    allocate_refcounted: *const fn (context: *anyopaque, size: usize, alignment: u32) callconv(.c) ?[*]u8,
    refcount_sized: *const fn (context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) u32,
    detach_region: *const fn (context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) bool,
    adopt_region: *const fn (context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void,
    free_detached_region: mailbox_module.RegionReclaimFn,
};

/// `ZapRelocationDomainIdV1` (spec §8.9): the kernel's value type lives in
/// `mailbox.zig` because the region witness and the per-process
/// `ManagerAdmission` both carry it; this alias names it by its ABI
/// identity and the asserts below lock the layout.
const ZapRelocationDomainIdV1 = mailbox_module.RelocationDomainId;

/// Locally-redeclared `ZapRelocationCapabilityV1` (spec §8.9) — the
/// descriptor-only `RLOC` vtable: exactly the attested domain id.
const ZapRelocationCapabilityV1 = extern struct {
    domain: ZapRelocationDomainIdV1,
};

comptime {
    const ptr = @sizeOf(*const anyopaque);
    // 16-byte integer prefix + five pointer-width slots (spec §4 core
    // vtable layout; mirrors the assert in src/memory/arc/manager.zig).
    if (@sizeOf(ZapMemoryManagerCoreV1) != std.mem.alignForward(usize, 16 + 5 * ptr, @alignOf(ZapMemoryManagerCoreV1)))
        @compileError("abi: ZapMemoryManagerCoreV1 must be its 16-byte prefix plus five pointers");
    if (@offsetOf(ZapMemoryManagerCoreV1, "allocate") != 16 + 2 * ptr)
        @compileError("abi: ZapMemoryManagerCoreV1.allocate offset drift");
    if (@offsetOf(ZapMemoryManagerCoreV1, "deallocate") != 16 + 3 * ptr)
        @compileError("abi: ZapMemoryManagerCoreV1.deallocate offset drift");
    if (@offsetOf(ZapMemoryManagerCoreV1, "get_capability_desc") != 16 + 4 * ptr)
        @compileError("abi: ZapMemoryManagerCoreV1.get_capability_desc offset drift");
    // Descriptor + P6-J4 capability mirrors (spec §5/§9/§10 layouts, matching
    // the canonical asserts in src/memory/abi.zig).
    if (@sizeOf(ZapCapabilityDescV1) != std.mem.alignForward(usize, 12, ptr) + ptr)
        @compileError("abi: ZapCapabilityDescV1 must be its integer prefix plus one pointer");
    if (@sizeOf(ZapArenaWatermarkV1) != 4 * ptr)
        @compileError("abi: ZapArenaWatermarkV1 must be exactly four pointer-width words");
    if (@sizeOf(ZapArenaResetCapabilityV1) != 2 * ptr)
        @compileError("abi: ZapArenaResetCapabilityV1 must be exactly two pointer slots wide");
    if (@sizeOf(ZapStatsCapabilityV1) != 1 * ptr)
        @compileError("abi: ZapStatsCapabilityV1 must be exactly one pointer slot wide");
    // P1-PROG-03a relocation mirrors (spec §8.6/§8.9 layouts, matching the
    // canonical asserts in src/memory/abi.zig).
    if (@sizeOf(ZapRefcountCapabilityV1) != 9 * ptr)
        @compileError("abi: ZapRefcountCapabilityV1 (v1.2) must be exactly nine pointer slots wide");
    if (@offsetOf(ZapRefcountCapabilityV1, "free_detached_region") != 8 * ptr)
        @compileError("abi: ZapRefcountCapabilityV1.free_detached_region must be the ninth pointer slot");
    if (@sizeOf(ZapRelocationDomainIdV1) != 16 or
        @offsetOf(ZapRelocationDomainIdV1, "high") != 0 or
        @offsetOf(ZapRelocationDomainIdV1, "low") != 8)
        @compileError("abi: ZapRelocationDomainIdV1 must be {high: u64, low: u64}");
    if (@sizeOf(ZapRelocationCapabilityV1) != 16)
        @compileError("abi: ZapRelocationCapabilityV1 must be exactly the 16-byte domain id");
}

/// Number of manager slots the per-spawn manager registry holds (plan item
/// 3.1/3.3, P3-J3). Index 0 is ALWAYS the manifest default manager (bound by
/// the runtime bootstrap through `zap_proc_bind_manager`); indices 1.. are the
/// distinct non-manifest managers referenced by `spawn(f, .{ .manager = X })`
/// sites, each registered by the runtime from the compiler-generated manager
/// registry module (`zap_manager_registry`, `src/runtime.zig`). The bound is
/// generous relative to the number of distinct reclamation-model backends a
/// real program selects; a program referencing more managers than this fails
/// registration loudly rather than silently overflowing.
const MAX_MANAGER_SLOTS: u32 = 16;

/// Per-process manager binding: the manager's core vtable plus the fresh
/// private per-process context minted from it at spawn (plan item 3.1/3.3).
///
/// `ManagerContext.manager_state` points at one of these. The kernel-side
/// per-process vtable thunks below unpack it to route this process's
/// `allocate`/`deallocate`/wholesale-`teardown` to ITS manager on ITS private
/// heap; the runtime reads the SAME `{core, context}` pair (published per
/// quantum via the scheduler as `manager.manager_state`) so a process's
/// compiled-code allocations land in its own manager's heap — the multi-
/// manager per-process dispatch that lets an ARC process and an Arena process
/// coexist in one binary.
///
/// The layout is FROZEN in its two-field PREFIX and mirrored on the runtime
/// side (`src/runtime.zig`, `ProcessManagerBinding`): `core` first, `context`
/// second, both non-optional (a bound process always has both). `extern
/// struct` pins the field order. The runtime mirror reads ONLY that prefix
/// from the published pointer, so the P6-J4 fields appended after it are
/// kernel-private and prefix-compatible by construction (the §2.3 trailing-
/// extension discipline applied to an internal struct).
const ProcessManagerBinding = extern struct {
    core: *const ZapMemoryManagerCoreV1,
    context: *anyopaque,
    // -- P6-J4 kernel-private extension (never read by the runtime mirror) --
    /// The manager's `ARSR` watermark/reset capability, discovered once at
    /// spawn (`createProcessBinding`), or null when the manager does not
    /// expose it (every non-Arena first-party manager). Null keeps the
    /// receive-back-edge reset a no-op — the sound conservative default.
    arena_reset: ?*const ZapArenaResetCapabilityV1,
    /// The manager's `STAT` heap-bytes capability, discovered once at spawn,
    /// or null (heap-byte queries then report 0, the pre-P6-J4 behavior).
    stats: ?*const ZapStatsCapabilityV1,
    /// The iteration watermark for the receive-back-edge auto-reset: captured
    /// by the FIRST `iterationHeapReset` call (the process's first proven
    /// receive), then bulk-reset back to by every later call. Owner-only,
    /// like the allocation path (the reset thunk runs on the thread driving
    /// the process's quantum). Meaningful only when
    /// `iteration_watermark_captured` is true.
    iteration_watermark: ZapArenaWatermarkV1,
    /// Whether `iteration_watermark` has been captured (see above).
    iteration_watermark_captured: bool,
};

/// The frozen two-field prefix of every manager binding the kernel publishes
/// as an execution context's binding: a process's `ProcessManagerBinding`,
/// and the runtime's bootstrap binding the driver publishes (`runtime.zig`
/// `ProcessManagerBinding`, which is exactly this prefix). The root
/// provider's ownership check reads only this prefix.
const ManagerBindingPrefix = extern struct {
    core: *const ZapMemoryManagerCoreV1,
    context: *anyopaque,
};

comptime {
    if (@offsetOf(ManagerBindingPrefix, "core") != @offsetOf(ProcessManagerBinding, "core") or
        @offsetOf(ManagerBindingPrefix, "context") != @offsetOf(ProcessManagerBinding, "context")) @compileError(
        "abi: ManagerBindingPrefix must be ProcessManagerBinding's {core, context} prefix",
    );
}

/// The per-process `ManagerVTable` every production (non-test) process
/// dispatches its cold-path allocate/deallocate/teardown through. Unlike the
/// Phase-3 single-model binding it replaces (which read one shared core from
/// the runtime), each thunk reads the PROCESS'S OWN core from the
/// `ProcessManagerBinding` in `manager_state`, so distinct-model processes in
/// one binary each dispatch to their own manager (no-fallbacks: the shared
/// `sharedCore()` singleton is gone, not layered over).
const process_manager_vtable = process_module.ManagerVTable{
    .allocate = processAllocateThunk,
    .deallocate = processDeallocateThunk,
    .teardown = processTeardownThunk,
    .heapByteCount = processHeapByteCountThunk,
    .iterationHeapReset = processIterationHeapResetThunk,
};

fn processBinding(manager_state: ?*anyopaque) *ProcessManagerBinding {
    return @ptrCast(@alignCast(manager_state.?));
}

/// Mint a FRESH private per-process binding for `core` — the SINGLE mint point
/// for the per-process manager facts. Decode the reclamation model from the
/// manager's `declared_caps` and refuse a model the process's execution
/// context cannot run soundly (`processHeapAdmitted`, P0-09) before any heap
/// exists; then call the
/// core vtable's `init` to create this process's private heap, wrap
/// `{core, context}` in a `ProcessManagerBinding` from
/// `message_and_process_block_allocator` (no OS mapping per spawn), and mint the
/// immutable `ManagerAdmission` (model + relocation admission) that rides in
/// the returned `ManagerContext` into the PCB. The scheduler stamps the pid's
/// model bits from that admission. Returns null on an unsound model, an `init`
/// failure (out of memory) or a binding-allocation failure — the caller
/// surfaces it as spawn failure and no heap leaks (the context is torn down on
/// the binding-allocation failure path). `teardown` wholesale-frees the
/// context via `deinit` and releases the binding.
fn createProcessBinding(core: *const ZapMemoryManagerCoreV1) ?process_module.ManagerContext {
    // Pid model bits (plan §2.4, J3): the reclamation model of the process's
    // OWN manager, decoded from its declared capabilities.
    const model = reclamationModelForCaps(core.declared_caps);
    // P0-09 traced-heap admission: a TRACED manager without a provider for
    // every root class of a process fiber never gets a heap — refused here,
    // before its `init` runs. Registration refuses the same core first.
    if (!processHeapAdmitted(model)) return null;
    // Core ABI 1.3 options (P0-09): every process heap is created with the
    // runtime's root provider; a manager below 1.3 reads only the v1.0
    // prefix. The options live only for the `init` call.
    const options = root_provider_abi.ZapInitOptions.forProcessHeap(runtime_state.root_provider);
    const context = core.init(&options) orelse return null;
    const binding = message_and_process_block_allocator.create(ProcessManagerBinding) catch {
        core.deinit(context);
        return null;
    };
    binding.* = .{
        .core = core,
        .context = context,
        // Descriptor-only capability discovery (spec §7.2): one probe per
        // capability per SPAWN, never on a hot path. A manager without the
        // descriptor keeps the sound defaults (no-op reset, 0 heap bytes).
        .arena_reset = discoverCapabilityVtable(ZapArenaResetCapabilityV1, core, context, ARSR_TAG),
        .stats = discoverCapabilityVtable(ZapStatsCapabilityV1, core, context, STAT_TAG),
        .iteration_watermark = .{ .chunk = null, .bump_cursor = 0, .chunk_end = 0, .next_chunk_size = 0 },
        .iteration_watermark_captured = false,
    };
    return .{
        .manager_state = binding,
        .vtable = &process_manager_vtable,
        .admission = .{
            .version = process_module.ManagerAdmission.current_version,
            .model = model,
            .relocation = mintRelocationAdmission(core, context),
        },
    };
}

/// The relocation half of the admission (spec §3.1 / manager ABI §8.9):
/// non-null only when ALL of these hold —
///
///   * the manager declares REFCOUNT_V1 in `declared_caps`;
///   * its REFC descriptor is version 1 and covers the nine v1.2 slots (the
///     relocate extension exists, so there is a `free_detached_region`);
///   * its descriptor-only RLOC answers version 1, `size >= 16`, and a domain
///     other than the reserved all-zero id.
///
/// An absent or malformed descriptor means "not relocation-admitted" — the
/// conservative degradation spec §2.3/§5.1 prescribes — and every move to or
/// from the process copies. Two probes per spawn, never on a hot path; the
/// domain is COPIED, so the admission is immutable for the pid generation.
fn mintRelocationAdmission(core: *const ZapMemoryManagerCoreV1, context: *anyopaque) ?process_module.RelocationAdmission {
    if ((core.declared_caps & CAPS_REFCOUNT_V1_BIT) == 0) return null;
    const refcount = discoverCapabilityVtable(ZapRefcountCapabilityV1, core, context, REFC_TAG) orelse return null;
    const relocation = discoverCapabilityVtable(ZapRelocationCapabilityV1, core, context, RLOC_TAG) orelse return null;
    const domain = relocation.domain;
    if (domain.isZero()) return null;
    return .{ .domain = domain, .free_detached_region = refcount.free_detached_region };
}

/// Probe `core.get_capability_desc(tag)` and validate the answer against the
/// expected v1 vtable shape (spec §5.1 selection rules, restricted to the one
/// version the kernel understands): matching id, version 1, and a `size`
/// covering at least the slots the kernel reads. Any mismatch — including a
/// manager that answers with a FUTURE version only — resolves to null, i.e.
/// "capability absent", the conservative degradation the spec prescribes for
/// an older consumer.
fn discoverCapabilityVtable(
    comptime CapabilityVtable: type,
    core: *const ZapMemoryManagerCoreV1,
    context: *anyopaque,
    tag: u32,
) ?*const CapabilityVtable {
    const desc = core.get_capability_desc(context, tag) orelse return null;
    if (desc.id != tag) return null;
    if (desc.version != 1) return null;
    if (desc.size < @sizeOf(CapabilityVtable)) return null;
    return @ptrCast(@alignCast(desc.vtable));
}

fn processAllocateThunk(manager_state: ?*anyopaque, byte_length: usize, alignment: std.mem.Alignment) ?[*]u8 {
    const binding = processBinding(manager_state);
    return binding.core.allocate(binding.context, byte_length, @intCast(alignment.toByteUnits()));
}

fn processDeallocateThunk(manager_state: ?*anyopaque, memory: [*]u8, byte_length: usize, alignment: std.mem.Alignment) void {
    const binding = processBinding(manager_state);
    binding.core.deallocate(binding.context, memory, byte_length, @intCast(alignment.toByteUnits()));
}

/// The REAL per-process wholesale free (plan item 3.1): release this process's
/// entire private heap in one call via the core vtable's `deinit`, then free
/// the binding. Sound and crash-safe: the context is private to this process,
/// so `deinit` tears down only its heap — every still-live cell (a cleanly
/// exited process has none; a killed one may have many) is bulk-reclaimed.
fn processTeardownThunk(manager_state: ?*anyopaque) void {
    const binding = processBinding(manager_state);
    binding.core.deinit(binding.context);
    message_and_process_block_allocator.destroy(binding);
}

/// Per-process heap bytes (plan item 1.6), resolved through the manager's
/// descriptor-only `STAT` capability when it provides one (spec §10; the
/// first-party Arena reports reserved chunk bytes through an atomic counter,
/// so this is safe to call from any thread — introspection snapshots read
/// other processes' managers). A manager without `STAT` reports 0, the
/// pre-P6-J4 advisory behavior; teardown returns the whole heap regardless.
fn processHeapByteCountThunk(manager_state: ?*anyopaque) usize {
    const binding = processBinding(manager_state);
    const stats = binding.stats orelse return 0;
    return stats.heap_byte_count(binding.context);
}

/// The receive-back-edge arena auto-reset (plan item 6.4, P6-J4). Reached
/// ONLY through `zap_proc_receive_iteration_reset`, which the compiler emits
/// solely at receive sites whose iteration closure it PROVED
/// (`src/receive_reset.zig`) — the soundness precondition for the bulk free
/// below. Per-model semantics (documented on `ManagerVTable.iterationHeapReset`):
///
///   * Manager WITHOUT `ARSR` (ARC/ORC/Tracking/GC/Leak/NoOp): no-op.
///     REFCOUNTED models already reclaimed each iteration's garbage
///     deterministically through drops; Tracking frees at last use;
///     Leak/NoOp never reclaim by design. Nothing to bulk-free.
///   * Manager WITH `ARSR` (Arena — BULK_OR_NEVER): the FIRST call captures
///     the iteration watermark (the boundary between spawn-era state and
///     iteration-era garbage — everything the process allocated before its
///     first proven receive stays untouched forever); every LATER call
///     bulk-frees back to it in O(chunks-allocated-since). This is what
///     bounds a long-lived Arena server's heap (the §2.4 growth warning):
///     message adoptions, handler temporaries, and reply staging from
///     iteration i are wholesale-reclaimed when iteration i+1 reaches the
///     receive point.
///
/// Owner-only: runs on the thread driving the process's quantum, exactly
/// like the allocate path.
fn processIterationHeapResetThunk(manager_state: ?*anyopaque) void {
    const binding = processBinding(manager_state);
    const reset = binding.arena_reset orelse return;
    if (!binding.iteration_watermark_captured) {
        reset.watermark(binding.context, &binding.iteration_watermark);
        binding.iteration_watermark_captured = true;
        return;
    }
    reset.reset_to_watermark(binding.context, &binding.iteration_watermark);
}

// ---------------------------------------------------------------------------
// declared_caps → reclamation model decode (pid model bits — plan §2.4, J3)
//
// The pid packs a 2-bit reclamation-model field (`pid_table.ReclamationModel`)
// that a sender reads together with the generation (§2.4 invariant). J3 makes
// those bits LIVE: the model is decoded from the SELECTED manager's
// `declared_caps` at spawn and stamped into the pid. The kernel is a
// self-contained source tree (`concurrency.zig` doc) and cannot import the
// compiler's `src/memory/elision.zig`, so this decode is redeclared here and
// asserted name-for-name equivalent to `elision.reclamationModel` /
// `src/memory/abi.zig`'s axis encoding by the `capsModelCorrespondence` test
// below (the plan item 3.3 correspondence seam the `pid_table` doc reserves).
// ---------------------------------------------------------------------------

/// `REFCOUNT_V1` capability flag — bit 0 of `declared_caps` (spec §7.1).
const CAPS_REFCOUNT_V1_BIT: u64 = 0x1;
/// Low bit of the 2-bit Axis-A reclamation-model field within `declared_caps`.
const CAPS_RECLAMATION_MODEL_SHIFT: u6 = 1;
/// Width mask (pre-shift) of the Axis-A reclamation-model field.
const CAPS_RECLAMATION_MODEL_MASK: u64 = 0b11;

/// Decode a manager's `declared_caps` into the pid reclamation-model bits.
/// Mirrors `elision.reclamationModel`: bit 0 set ⇒ `refcounted`; otherwise the
/// Axis-A field selects the model, with the reserved `0b11` code mapping
/// conservatively to `bulk_or_never` (elide all individual frees).
fn reclamationModelForCaps(declared_caps: u64) pid_table.ReclamationModel {
    if ((declared_caps & CAPS_REFCOUNT_V1_BIT) != 0) return .refcounted;
    return switch ((declared_caps >> CAPS_RECLAMATION_MODEL_SHIFT) & CAPS_RECLAMATION_MODEL_MASK) {
        0b00 => .bulk_or_never,
        0b01 => .individual_no_refcount,
        0b10 => .traced,
        0b11 => .bulk_or_never,
        else => unreachable,
    };
}

/// Traced-heap admission for process heaps (P0-09): whether a manager of
/// reclamation `model` may own a process heap on THIS build's target.
/// Comptime on `builtin.target` — the kernel object is compiled per
/// user-binary target. Every non-TRACED model is admitted. A TRACED one is
/// admitted only when every root class has a provider for a process fiber
/// (`traced_root_admission.tracedHeapAdmittedForProcessFibers`, the mirror of
/// the canonical table) AND the runtime has installed its root provider,
/// through which those classes reach the collector. The table admits none
/// yet: process fibers' execution stack is published (P0-09 CP3), but it is
/// admitted only with the collector that consumes it and the core ABI 1.3
/// requirement (CP4). The build-time driver refuses the same selections
/// before a binary exists, and the runtime's startup refuses a TRACED
/// manifest; this is the kernel's half.
fn processHeapAdmitted(model: pid_table.ReclamationModel) bool {
    if (model != .traced) return true;
    const classes_provided = comptime traced_root_admission.tracedHeapAdmittedForProcessFibers(
        builtin.target.cpu.arch,
        builtin.target.os.tag,
        builtin.target.abi,
    );
    if (!classes_provided) return false;
    // The runtime-provided classes reach a collector only through the
    // installed root provider, so a traced heap needs it.
    return runtime_state.root_provider != null;
}

// ---------------------------------------------------------------------------
// Spawn closure trampoline
// ---------------------------------------------------------------------------

/// Ledger-tracked bridge from the kernel's Zig entry shape to the C-ABI
/// `ZapProcEntry`: the closure body carries the C entry pointer and its
/// argument. The trampoline frees the closure's ledger block before
/// invoking the C entry; a process that ends before it ever runs (killed
/// while still queued, or unstarted at shutdown) never reaches the
/// trampoline, so its teardown frees the block through
/// `reclaimUnstartedSpawnClosure` instead.
const SpawnClosure = struct {
    c_entry: ZapProcEntry,
    c_argument: ?*anyopaque,
};

fn spawnTrampoline(context: *concurrency.ProcessContext, argument: ?*anyopaque) void {
    const block: *LedgerBlock = @ptrCast(@alignCast(argument.?));
    const closure: *SpawnClosure = @ptrCast(@alignCast(block.bodyPointer()));
    const c_entry = closure.c_entry;
    const c_argument = closure.c_argument;
    runtime_state.ledger.free(block);
    c_entry(@ptrCast(context), c_argument);
}

/// The kernel's `reclaim_unstarted_argument` for a spawn closure: free the
/// ledger block of a process that ended without running the trampoline.
fn reclaimUnstartedSpawnClosure(argument: ?*anyopaque) void {
    const block: *LedgerBlock = @ptrCast(@alignCast(argument.?));
    runtime_state.ledger.free(block);
}

// ---------------------------------------------------------------------------
// Runtime singleton
// ---------------------------------------------------------------------------

/// The binary-wide runtime instance `zap_proc_runtime_init` owns
/// (deliverable: "owning the scheduler instance for the binary").
/// Instance-based kernel structures behind a single process-wide
/// binding; Phase 4 multiplies scheduler instances over the shared pid
/// table and envelope pool without changing this ABI.
const RuntimeState = struct {
    pid_table: concurrency.PidTable,
    /// The dead-letter SINK (plan item 5.3's keep-alive sink): the raw pid
    /// bits of a process that asked (via `zap_proc_install_dead_letter_sink`)
    /// to be notified of send-path dead-letters. `0` = no sink installed.
    /// On a dead-lettered user send, a 12-byte metadata message
    /// `{target: u64 LE, reason_atom: u32 LE}` — matching the P2-J5 walker's
    /// serialization of a Zap `%Process.DeadLetter{target :: u64, reason ::
    /// Atom}` — is forwarded to the sink; a sink that has itself died is
    /// skipped silently (the guard against recursive dead-lettering).
    dead_letter_sink_bits: std.atomic.Value(u64),
    /// Reason atoms for the sink message, registered FROM Zap (never
    /// hardcoded here — the `register_reason_atoms` precedent), indexed by
    /// `pid_table.DeadLetterReason` enum order, plus one trailing slot for
    /// the lookup-passed-but-teardown-raced case.
    dead_letter_reason_atoms: [6]u32,
    envelope_pool: concurrency.EnvelopePool,
    /// The scheduler backend over the shared pid table + envelope pool: the
    /// production M:N pool by default, or — when `ZAP_SCHED_SEED` is set — the
    /// seeded deterministic M:N simulator (P4-J4). Both drive the SAME
    /// instance-based `Scheduler` cores and honor the SAME `zap_proc_*`
    /// intrinsics; only the driver differs (real OS threads vs a single-threaded
    /// seed-reproducible interleaving). See `SchedulerBackend`.
    backend: SchedulerBackend,
    ledger: Ledger,
    /// The kernel signal runtime (P5-J1, `signal.zig`): the shared link/monitor
    /// node pool, the reason-atom registry, and the exit/`DOWN` payload seam
    /// (wired to `ledger` below). Shared across every scheduler core via
    /// `Scheduler.Options.signal_runtime`.
    signal_runtime: concurrency.SignalRuntime,
    /// The local process registry (P5-J2, `registry.zig`): the shared
    /// name→pid table `Process.register`/`whereis`/`unregister` and send-by-name
    /// stand on. Shared across every scheduler core via
    /// `Scheduler.Options.registry`; validated against `pid_table` for liveness.
    registry: concurrency.ProcessRegistry,
    /// The `Zap.Blob` allocation domain + persistent-term registry (P6-J2,
    /// `blob.zig`): THE one sanctioned atomically-refcounted share tier.
    /// Owned by the runtime (blob payloads belong to NEITHER process's
    /// manager — the envelope-pool third-allocation-domain discipline),
    /// shared across every scheduler core via `Scheduler.Options.blob_domain`
    /// (teardown ledger drains), and torn down leak-exactly at
    /// `zap_proc_runtime_deinit` (its `deinit` releases the registry's
    /// references and asserts zero live blobs).
    blob_domain: concurrency.BlobDomain,
    /// The kernel pool of raise origin-trace buffers (P0-01): a stash copies
    /// the raise's captured backtrace into one, the take or the raising
    /// process's teardown returns it. Page-allocator backed and bounded; no
    /// allocation until the first traced raise.
    raise_trace_pool: process_module.RaiseTracePool,
    /// The exit category of the root joined by the most recent
    /// `zap_proc_run_until_exit` (`ZapRootExitCategory`), read through
    /// `zap_proc_root_exit_category` (P0-01 T8).
    root_exit_category: u8,
    /// The `Socket` allocation domain (Phase S0, `socket_table.zig`): the
    /// FOURTH kernel-owned allocation domain — single-owner, move-only
    /// generational socket handles mapping to `{fd, owner, kind, state}`.
    /// Owned by the runtime (socket state belongs to NEITHER process's
    /// manager — the third-allocation-domain discipline, applied a fourth
    /// time), reached by the `zap_socket_*` bridge below, and torn down
    /// leak-exactly at `zap_proc_runtime_deinit` (its `deinit` asserts zero
    /// open sockets — every process's socket ledger closed/drained first).
    /// Unlike `blob_domain` it is NOT shared through `Scheduler.Options`:
    /// the teardown sweep destructor reaches it through this global, and
    /// standalone kernel schedulers never open sockets.
    socket_domain: concurrency.SocketDomain,
    /// The process-listing observability generation store (P0-12,
    /// `observability.zig`): immutable, refcounted snapshot generations
    /// behind the `zap_introspect_*` surface, reached by readers only
    /// through generation-validated snapshot handles. Heap-owned and
    /// SELF-FREEING: `zap_proc_runtime_deinit` revokes its publication
    /// (`shutdown`), and the store's storage is reclaimed when nothing
    /// can reach it any more — a detached handle retained across deinit
    /// keeps it (and its generation) fully valid until the last release,
    /// at which point the destroy hook clears this pointer so later
    /// calls miss typed instead of dereferencing freed storage. Null
    /// before init and after self-free.
    observability_listing: ?*observability.ProcessListingStore,
    /// The trace-event twin of `observability_listing` (the
    /// `zap_trace_*` surface; permanently-empty generations in a
    /// trace-OFF kernel — the read API stays total, I9).
    observability_trace: ?*observability.TraceStore,
    /// The store pair handed to every scheduler core via
    /// `Scheduler.Options.observability` (PCB teardown drains each dying
    /// process's per-kind snapshot ledgers into it — independent
    /// observer lifetimes). Rewritten at every init before the backend
    /// is created; the pointed-to stores outlive every process because
    /// deinit revokes them only AFTER `shutdownAndDeinit` tore down the
    /// last process.
    observability_store_refs: observability.Stores,
    /// The per-spawn manager registry (plan item 3.1/3.3, P3-J3): core
    /// vtables indexed by manager id. Slot 0 is the manifest default (bound by
    /// `zap_proc_bind_manager`); slots 1.. are the distinct `spawn(f, .{
    /// .manager = X })` managers registered from the compiler-generated
    /// registry module. `zap_proc_spawn_at` mints a fresh private per-process
    /// context from the slot's core. Null slots are unregistered. Replaces the
    /// Phase-3 single `manager_binding` singleton (no-fallbacks: the singleton
    /// is gone, not layered over).
    manager_registry: [MAX_MANAGER_SLOTS]?*const ZapMemoryManagerCoreV1,
    /// The runtime's root provider (P0-09; `root_provider_abi.zig`),
    /// installed once per runtime cycle by `zap_proc_install_root_provider`
    /// before any spawn, or null. Every process heap is created with init
    /// options carrying it, and a TRACED heap is admitted only once it is
    /// installed (`processHeapAdmitted`).
    root_provider: ?*const root_provider_abi.ZapRootProviderV1,
};

/// The scheduler backend the runtime drives. Selected once at
/// `zap_proc_runtime_init` and fixed for the runtime's lifetime; every
/// `zap_proc_*` intrinsic that reaches the scheduler goes through these
/// helpers, so the two backends are interchangeable behind the ABI.
///
/// The seeded backend (P4-J4, plan item 4.4) is the payoff of exposing the
/// seeded deterministic scheduler to the Zap layer: with `ZAP_SCHED_SEED` set,
/// a concurrency program (or Zest concurrency suite) runs as a single-threaded,
/// seed-reproducible M:N interleaving — a failing run replays EXACTLY by
/// re-running with the same seed. P2-J8 deferred this on two obstacles;
/// P4-J1's `Scheduler.currentThreadScheduler` (which the simulator publishes
/// per step via `swapCurrentThreadScheduler`) resolves the first
/// (scheduler-relative process intrinsics — `zap_proc_current`/`zap_proc_spawn`
/// resolve on the stepping core exactly as under the pool). The residual
/// constraint is scope, not mechanism: the runtime is a process-wide singleton,
/// so a seeded run is whole-program; a sibling test that asserts a PRODUCTION
/// interleaving (e.g. `test_concurrency/safepoint_test.zap`'s "quick replies
/// before slow" ordering) can be legitimately violated by a seeded schedule, so
/// seeded runs target interleaving-ROBUST tests (invariants that hold under any
/// schedule — ping-pong, pairwise FIFO, teardown exactness, after-timeout),
/// while ordering-assertion tests stay in the default production run.
const SchedulerBackend = union(enum) {
    /// Production: the M:N work-stealing pool (P4-J1) over real OS threads
    /// (default = CPU count). An in-process spawn routes to the running core, an
    /// external spawn to core 0.
    production_pool: concurrency.SchedulerPool,
    /// Seeded deterministic M:N simulator (P4-J4): N logical cores on ONE
    /// thread, every scheduling decision a pure function of the seed. Owned
    /// (heap-allocated by `MnSimulator.create`); borrows the runtime's pid table
    /// + envelope pool.
    seeded_simulator: *concurrency.MnSimulator,

    /// The core an external (driver-thread) spawn admits to.
    fn primaryCore(backend: *SchedulerBackend) *concurrency.Scheduler {
        return switch (backend.*) {
            .production_pool => |*pool| pool.primaryCore(),
            .seeded_simulator => |simulator| simulator.primaryCore(),
        };
    }

    /// Drive until every process has exited. A seeded run that deadlocks
    /// (`AllProcessesWaiting`) terminates here instead of hanging — the seed
    /// reproduces the deadlock; stragglers are reaped at deinit (Erlang halt).
    fn runUntilQuiescent(backend: *SchedulerBackend) void {
        switch (backend.*) {
            .production_pool => |*pool| pool.runUntilQuiescent(),
            .seeded_simulator => |simulator| simulator.runToQuiescence() catch {},
        }
    }

    /// Drive until `root` exits (Erlang halt model). Returns the root's exit
    /// status, or null when the root was already dead before the run — or,
    /// for a seeded run, when the scenario deadlocked before the root exited
    /// (the seed reproduces the deadlock; stragglers are reaped at deinit).
    fn runUntilRootExits(backend: *SchedulerBackend, root: concurrency.Pid) ?concurrency.ExitStatus {
        return switch (backend.*) {
            .production_pool => |*pool| pool.runUntilRootExits(root),
            .seeded_simulator => |simulator| simulator.runUntilRootExits(root) catch null,
        };
    }

    /// Reap every straggler and tear the backend down (`runtime_deinit`).
    fn shutdownAndDeinit(backend: *SchedulerBackend) void {
        switch (backend.*) {
            .production_pool => |*pool| {
                pool.shutdownAllProcesses();
                pool.deinit();
            },
            .seeded_simulator => |simulator| simulator.destroy(),
        }
    }
};

/// Read `ZAP_SCHED_SEED` — the opt-in seeded deterministic scheduler seam
/// (P4-J4). Null (unset/empty/unparseable) selects the production pool. Accepts
/// decimal or `0x`-prefixed hex (base 0). Uses `std.c.getenv`, matching the
/// kernel's other env knobs (module doc: the Linux CI leg links libc).
fn readSeededSchedulerSeed() ?u64 {
    const raw = std.c.getenv("ZAP_SCHED_SEED") orelse return null;
    const text = std.mem.sliceTo(raw, 0);
    if (text.len == 0) return null;
    return std.fmt.parseInt(u64, text, 0) catch null;
}

/// Read `ZAP_SCHED_CORES` — the number of logical cores the seeded simulator
/// models. Default 2 (the smallest genuinely-M:N configuration); clamped ≥ 1.
fn readSeededSchedulerCoreCount() usize {
    const default_core_count: usize = 2;
    const raw = std.c.getenv("ZAP_SCHED_CORES") orelse return default_core_count;
    const text = std.mem.sliceTo(raw, 0);
    const parsed = std.fmt.parseInt(usize, text, 10) catch return default_core_count;
    return @max(parsed, 1);
}

/// Read `ZAP_BLOCKING_MAX_THREADS` — the runtime knob for the shared
/// blocking / dirty-scheduler pool's grow ceiling (Phase S0: the socket
/// layer's blocking connect/DNS offloads run here). Absent or unparseable
/// keeps the pool's default (64). Clamped to at least 1.
fn readBlockingPoolOptions() concurrency.BlockingPool.Options {
    var options = concurrency.BlockingPool.Options{};
    if (std.c.getenv("ZAP_BLOCKING_MAX_THREADS")) |raw| {
        const text = std.mem.sliceTo(raw, 0);
        if (std.fmt.parseInt(usize, text, 10)) |parsed| {
            options.max_thread_count = @max(parsed, 1);
        } else |_| {}
    }
    return options;
}

/// Read `ZAP_RESOLVER_MAX_THREADS` — the runtime knob for the DEDICATED
/// DNS-resolver pool's grow ceiling (the Decision-C isolation fix: hostname
/// resolves offload here, SEPARATE from the I/O pool, so `getaddrinfo` can only
/// pin resolver threads). Absent or unparseable keeps the default (16). Clamped
/// to at least 1.
fn readResolverPoolOptions() concurrency.ResolverPool.Options {
    var options = concurrency.ResolverPool.Options{};
    if (std.c.getenv("ZAP_RESOLVER_MAX_THREADS")) |raw| {
        const text = std.mem.sliceTo(raw, 0);
        if (std.fmt.parseInt(usize, text, 10)) |parsed| {
            options.max_thread_count = @max(parsed, 1);
        } else |_| {}
    }
    return options;
}

/// Read `ZAP_DEADLOCK_ACTION` — what the pool does after DETECTING a
/// system deadlock (P6-J6, plan item 6.5): `continue` (the default —
/// report once to stderr and stay parked, BEAM-compatible-plus-diagnostic),
/// `stop` (stop the pool; the run returns and stragglers are reaped at
/// deinit), or `panic` (fail fast, non-zero exit — legitimate because a
/// detected deadlock is permanent: no external wake source exists).
/// Unknown values keep the default.
fn readDeadlockAction() concurrency.DeadlockAction {
    const raw = std.c.getenv("ZAP_DEADLOCK_ACTION") orelse return .report_and_continue;
    const text = std.mem.sliceTo(raw, 0);
    if (std.mem.eql(u8, text, "stop")) return .report_and_stop;
    if (std.mem.eql(u8, text, "panic")) return .report_and_panic;
    return .report_and_continue;
}

/// The observability store slots are the ONLY fields that must be valid
/// before the first init: `createObservabilityStores` asserts them null —
/// the cross-cycle leak oracle (a non-null slot at init means a previous
/// cycle's detached handle was never released). Every later init relies
/// on the destroy hooks having cleared the slots on clean self-free; no
/// init path may pre-clear them, or a leaked previous-cycle store is
/// silently orphaned and the assertion is vacuous.
var runtime_state_storage: RuntimeState = blk: {
    var storage: RuntimeState = undefined;
    storage.observability_listing = null;
    storage.observability_trace = null;
    break :blk storage;
};
var runtime_initialized: bool = false;

/// Alias so kernel-internal code reads through one name. The scheduler
/// is PINNED after the first spawn (records hold back-pointers), which a
/// global satisfies by construction.
const runtime_state = &runtime_state_storage;

/// Test/observability hook: live blocks in the payload/closure ledger.
/// Not exported — kernel tests assert the exactness contract with it.
pub fn payloadLedgerLiveBlockCount() usize {
    return runtime_state.ledger.live_block_count;
}

/// Test/observability hook: whether the runtime is currently live.
pub fn runtimeIsInitialized() bool {
    return runtime_initialized;
}

/// Test/observability hooks: the runtime lifecycle + detached-capture
/// surface for cross-file guard scenarios (`panic_guards.zig`'s P0-12
/// cross-init leak-oracle child — `export fn`s are not cross-file
/// visible without `pub`).
pub fn runtimeInitForTest() i32 {
    return zap_proc_runtime_init();
}

/// See `runtimeInitForTest`.
pub fn runtimeDeinitForTest() void {
    zap_proc_runtime_deinit();
}

/// See `runtimeInitForTest` — a driver-thread (detached, null-process)
/// introspection capture: no owner ledger, so nothing releases the
/// retain at deinit.
pub fn introspectCaptureDetachedForTest() u64 {
    return zap_introspect_capture(null);
}

fn contextFromHandle(process: *anyopaque) *concurrency.ProcessContext {
    return @ptrCast(@alignCast(process));
}

// ---------------------------------------------------------------------------
// Observability store lifecycle (P0-12): the runtime-global generation
// store pair. Created at every runtime init BEFORE the backend (so no
// process can capture before publication exists), wired into every
// scheduler core for the PCB-teardown ledger drain, and revoked at deinit
// AFTER the last process is torn down. The stores self-free: a store whose
// publication is revoked and whose last generation is released destroys
// its own storage and clears its global slot here through the destroy
// hook, so a getter reaching in afterwards misses typed.
// ---------------------------------------------------------------------------

/// Destroy hook for the listing store: clear the runtime's global slot
/// when the store self-frees (compare-and-clear — a NEW runtime cycle may
/// already have installed its own store).
fn observabilityListingDestroyed(context: ?*anyopaque, store: *observability.ProcessListingStore) void {
    _ = context;
    if (runtime_state.observability_listing == store) runtime_state.observability_listing = null;
}

/// Destroy hook for the trace store (see `observabilityListingDestroyed`).
fn observabilityTraceDestroyed(context: ?*anyopaque, store: *observability.TraceStore) void {
    _ = context;
    if (runtime_state.observability_trace == store) runtime_state.observability_trace = null;
}

/// Create the observability store pair for a runtime init. Returns false
/// on allocation failure with nothing observable (each store's `create`
/// is transactional; the first store is revoked — and thereby destroyed —
/// if the second fails).
fn createObservabilityStores() bool {
    // A non-null slot here means a PREVIOUS cycle's detached handle was
    // never released — a leak only driver-thread test code can produce
    // (Zap always captures with its process handle, drained at teardown);
    // surface it loudly like the kernel's other leak oracles.
    std.debug.assert(runtime_state.observability_listing == null);
    std.debug.assert(runtime_state.observability_trace == null);
    const listing = observability.ProcessListingStore.create(backing_allocator) catch return false;
    const trace_store = observability.TraceStore.create(backing_allocator) catch {
        listing.shutdown();
        return false;
    };
    listing.destroy_hook = observabilityListingDestroyed;
    trace_store.destroy_hook = observabilityTraceDestroyed;
    runtime_state.observability_listing = listing;
    runtime_state.observability_trace = trace_store;
    runtime_state.observability_store_refs = .{ .listing = listing, .trace = trace_store };
    return true;
}

/// Roll back `createObservabilityStores` on an init error path: no
/// process exists yet, so no handle can be open — `shutdown` reclaims
/// each store synchronously (the destroy hooks clear the globals).
fn destroyObservabilityStoresAtInit() void {
    if (runtime_state.observability_listing) |store| store.shutdown();
    if (runtime_state.observability_trace) |store| store.shutdown();
}

// ---------------------------------------------------------------------------
// Signal payload seam (P5-J1): an exit/`DOWN` message payload lives in a ledger
// block so the receiver's ordinary `zap_proc_envelope_free` reclaims it exactly
// like a copied user payload. The scheduler allocates signal payloads through
// these hooks (it cannot reach the ledger directly), and frees through them
// every copied payload a dying process never received, user payloads included
// (`signal.PayloadSeam`); `installSignalRuntime` wires them.
// ---------------------------------------------------------------------------

fn signalPayloadAllocate(context: ?*anyopaque, byte_length: usize) callconv(.c) ?[*]u8 {
    _ = context;
    const block = runtime_state.ledger.allocate(byte_length) catch return null;
    return block.bodyPointer();
}

fn signalPayloadFree(context: ?*anyopaque, body: [*]const u8, byte_length: usize) callconv(.c) void {
    _ = context;
    _ = byte_length;
    runtime_state.ledger.free(LedgerBlock.fromBodyPointer(body));
}

/// Install the shared signal runtime (node pool + reason registry + payload
/// seam) BEFORE the scheduler backend is created, so `&runtime_state.signal_
/// runtime` is a wired, stable pointer to hand every core.
fn installSignalRuntime() void {
    runtime_state.signal_runtime = concurrency.SignalRuntime.init(backing_allocator);
    runtime_state.signal_runtime.payload_seam = .{
        .context = null,
        .allocate = signalPayloadAllocate,
        .free = signalPayloadFree,
    };
}

// ---------------------------------------------------------------------------
// Intrinsics — runtime lifecycle (driver thread)
// ---------------------------------------------------------------------------

/// Initialize the binary-wide concurrency runtime: pid table (BEAM-default
/// capacity), shared envelope pool, and the single Phase 2 scheduler.
/// Must complete before any other `zap_proc_*` call. The calling thread
/// becomes the driver thread (module doc, threading contract).
///
/// Returns `ZapProcStatus.ok`, `already_initialized`, or `out_of_memory`.
/// Usable bytes per PRODUCTION fiber stack (1 MiB). Larger than the stack
/// pool's `default_usable_size` (256 KiB) because offloaded blocking operations
/// run on the fiber's own stack, and the heaviest of them — the TLS 1.3 server
/// handshake — needs well over 256 KiB (the fork's `std.crypto.tls.Server.init`
/// frames a 64 KiB handshake-flight buffer plus several `max_ciphertext_record_len`
/// record buffers, ~130 KiB, on top of the accept/blocking calling chain). Only
/// the production `SchedulerPool` uses this; the deterministic/seeded backends
/// and the kernel unit tests keep their own explicit (smaller) sizes. Lazily
/// paged, so this bounds the VIRTUAL reservation, not the resident footprint of
/// a shallow process.
///
/// Public so the P0-14 measurement harnesses can IMPORT the production
/// geometry instead of restating it. Round 5's finding was that
/// `p014_latency_measure.zig` ran at the pool's 256 KiB default while
/// production runs 1 MiB, which silently clamped the modelled
/// `crypto.tls.Server.init` frame from 557056 bytes to 262144 — a copied
/// constant is precisely how that drift happens.
pub const production_fiber_stack_size: usize = 1024 * 1024;

export fn zap_proc_runtime_init() callconv(.c) i32 {
    if (runtime_initialized) return ZapProcStatus.already_initialized;

    runtime_state.ledger = .init(message_and_process_block_allocator);
    runtime_state.manager_registry = @splat(null);
    runtime_state.root_provider = null;
    // P0-12: the observability store slots are NEVER pre-cleared here —
    // a non-null slot at `createObservabilityStores` means a previous
    // cycle's detached handle leaked, and the assertion there must fire
    // (the destroy hooks clear the slots on clean self-free).
    runtime_state.dead_letter_sink_bits = std.atomic.Value(u64).init(0);
    runtime_state.dead_letter_reason_atoms = @splat(0);
    runtime_state.pid_table = concurrency.PidTable.init(backing_allocator, .{}) catch
        return ZapProcStatus.out_of_memory;
    runtime_state.envelope_pool = concurrency.EnvelopePool.init(backing_allocator, .{});
    installSignalRuntime();
    runtime_state.registry = concurrency.ProcessRegistry.init(backing_allocator, .{}) catch {
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    runtime_state.blob_domain = concurrency.BlobDomain.init() catch {
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    // Phase S0: the socket domain (infallible init — an empty slot table
    // that grows on demand). Placed after the blob domain so the cleanup
    // paths below tear it down in the reverse order they were built.
    runtime_state.socket_domain = concurrency.SocketDomain.init();
    // P0-12: the observability generation stores, created BEFORE the
    // backend so no process can capture before publication exists.
    if (!createObservabilityStores()) {
        runtime_state.socket_domain.deinit();
        runtime_state.blob_domain.deinit();
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    }

    if (readSeededSchedulerSeed()) |seed| {
        // Seeded deterministic M:N backend (P4-J4): a single-threaded,
        // seed-reproducible interleaving over the shared structures. A failing
        // concurrency run replays exactly by re-running with the same seed.
        const core_count = readSeededSchedulerCoreCount();
        const simulator = concurrency.MnSimulator.create(
            backing_allocator,
            &runtime_state.pid_table,
            &runtime_state.envelope_pool,
            seed,
            .{
                .core_count = core_count,
                .signal_runtime = &runtime_state.signal_runtime,
                .registry = &runtime_state.registry,
                .blob_domain = &runtime_state.blob_domain,
                .observability = &runtime_state.observability_store_refs,
                .raise_trace_pool = &runtime_state.raise_trace_pool,
            },
        ) catch {
            destroyObservabilityStoresAtInit();
            runtime_state.socket_domain.deinit();
            runtime_state.blob_domain.deinit();
            runtime_state.registry.deinit();
            runtime_state.signal_runtime.deinit();
            runtime_state.envelope_pool.deinit();
            runtime_state.pid_table.deinit();
            return ZapProcStatus.out_of_memory;
        };
        runtime_state.backend = .{ .seeded_simulator = simulator };
        // Announce the active seed so a failing run is replayable (the plan-4.4
        // failing-seed contract at the program level). Suppressed under `zig
        // test` so a kernel-test build never writes to stderr (build-runner
        // capture would flag it as failure noise).
        if (!@import("builtin").is_test) std.debug.print(
            "[zap] seeded deterministic scheduler ACTIVE — ZAP_SCHED_SEED={d} (0x{x}) cores={d}: single-threaded reproducible M:N; re-run with this seed to replay exactly\n",
            .{ seed, seed, core_count },
        );
    } else {
        runtime_state.backend = .{ .production_pool = undefined };
        concurrency.SchedulerPool.init(
            &runtime_state.backend.production_pool,
            backing_allocator,
            &runtime_state.pid_table,
            &runtime_state.envelope_pool,
            .{
                .core_options = .{
                    .signal_runtime = &runtime_state.signal_runtime,
                    .registry = &runtime_state.registry,
                    .blob_domain = &runtime_state.blob_domain,
                    // P0-12: PCB teardown drains each dying process's
                    // snapshot ledgers into the generation stores.
                    .observability = &runtime_state.observability_store_refs,
                    // P0-01: teardown returns discarded raise traces here.
                    .raise_trace_pool = &runtime_state.raise_trace_pool,
                    // P6-J6: the deadlock detector's post-report action
                    // (default: report to stderr once, keep parking).
                    .deadlock_action = readDeadlockAction(),
                    // PRODUCTION fiber stack size. The blocking pool runs an
                    // offloaded operation ON THE FIBER'S OWN STACK (see
                    // `blocking_pool.zig`: the op resumes the fiber, which uses
                    // its fiber stack), so a blocking op's stack footprint is
                    // bounded by this size — and blocking ops are exactly the
                    // heavy work the runtime is meant to offload (blocking FFI,
                    // CPU-bound work, and the TLS 1.3 handshake, whose
                    // `std.crypto.tls.Server.init` alone frames ~130 KiB of
                    // record/flight buffers). The `default_usable_size` (256 KiB)
                    // is too tight for that plus the calling chain, so a TLS
                    // server handshake overflowed the fiber stack guard page.
                    // Provision a real stack for offloaded work here (production
                    // only; the deterministic/seeded/test backends keep their
                    // own smaller sizes). Stacks are lazily paged, so the larger
                    // VIRTUAL size costs RSS only for fibers that actually run
                    // deep — an idle process still pays only the pages it touches.
                    .stack_usable_size = production_fiber_stack_size,
                },
                // Phase S0: the socket layer's blocking offloads run on this
                // pool; `ZAP_BLOCKING_MAX_THREADS` tunes its ceiling.
                .blocking_pool_options = readBlockingPoolOptions(),
                // The dedicated DNS-resolver pool (isolation fix);
                // `ZAP_RESOLVER_MAX_THREADS` tunes its ceiling.
                .resolver_pool_options = readResolverPoolOptions(),
            },
        ) catch {
            destroyObservabilityStoresAtInit();
            runtime_state.socket_domain.deinit();
            runtime_state.blob_domain.deinit();
            runtime_state.registry.deinit();
            runtime_state.signal_runtime.deinit();
            runtime_state.envelope_pool.deinit();
            runtime_state.pid_table.deinit();
            return ZapProcStatus.out_of_memory;
        };
    }
    initializeRaiseState();
    runtime_initialized = true;
    return ZapProcStatus.ok;
}

/// Test-only: initialize the runtime with the seeded deterministic M:N backend
/// DIRECTLY (no env var, no stderr banner) — the seam the abi-level seeded
/// reproducibility test drives, so it need not mutate process-global
/// environment. Mirrors the seeded branch of `zap_proc_runtime_init`.
fn runtimeInitSeededForTest(seed: u64, core_count: usize) i32 {
    if (runtime_initialized) return ZapProcStatus.already_initialized;
    runtime_state.ledger = .init(message_and_process_block_allocator);
    runtime_state.manager_registry = @splat(null);
    runtime_state.root_provider = null;
    // P0-12: the observability store slots are NEVER pre-cleared (see
    // `zap_proc_runtime_init`) — `createObservabilityStores` asserts the
    // cross-cycle leak oracle.
    runtime_state.dead_letter_sink_bits = std.atomic.Value(u64).init(0);
    runtime_state.dead_letter_reason_atoms = @splat(0);
    runtime_state.pid_table = concurrency.PidTable.init(backing_allocator, .{}) catch
        return ZapProcStatus.out_of_memory;
    runtime_state.envelope_pool = concurrency.EnvelopePool.init(backing_allocator, .{});
    installSignalRuntime();
    runtime_state.registry = concurrency.ProcessRegistry.init(backing_allocator, .{}) catch {
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    runtime_state.blob_domain = concurrency.BlobDomain.init() catch {
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    runtime_state.socket_domain = concurrency.SocketDomain.init();
    if (!createObservabilityStores()) {
        runtime_state.socket_domain.deinit();
        runtime_state.blob_domain.deinit();
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    }
    const simulator = concurrency.MnSimulator.create(
        backing_allocator,
        &runtime_state.pid_table,
        &runtime_state.envelope_pool,
        seed,
        .{
            .core_count = core_count,
            .signal_runtime = &runtime_state.signal_runtime,
            .registry = &runtime_state.registry,
            .blob_domain = &runtime_state.blob_domain,
            .observability = &runtime_state.observability_store_refs,
            .raise_trace_pool = &runtime_state.raise_trace_pool,
        },
    ) catch {
        destroyObservabilityStoresAtInit();
        runtime_state.socket_domain.deinit();
        runtime_state.blob_domain.deinit();
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    runtime_state.backend = .{ .seeded_simulator = simulator };
    initializeRaiseState();
    runtime_initialized = true;
    return ZapProcStatus.ok;
}

/// Test-only: initialize the runtime with the PRODUCTION M:N pool backend
/// DIRECTLY with caller-supplied `SchedulerPool.Options` (no env vars) — the
/// seam the two-stage `connect_host` DoS-isolation / deadline / abandon tests
/// drive, so they can size the resolver + blocking pools small AND inject a
/// deterministic stub resolve (no live network). Mirrors the production branch
/// of `zap_proc_runtime_init`, wiring the shared kernel structures identically;
/// the caller's `core_options` signal/registry/blob fields are overwritten with
/// the runtime's own (they are runtime-owned).
fn runtimeInitProductionForTest(pool_options: concurrency.SchedulerPool.Options) i32 {
    if (runtime_initialized) return ZapProcStatus.already_initialized;
    runtime_state.ledger = .init(message_and_process_block_allocator);
    runtime_state.manager_registry = @splat(null);
    runtime_state.root_provider = null;
    // P0-12: the observability store slots are NEVER pre-cleared (see
    // `zap_proc_runtime_init`) — `createObservabilityStores` asserts the
    // cross-cycle leak oracle.
    runtime_state.dead_letter_sink_bits = std.atomic.Value(u64).init(0);
    runtime_state.dead_letter_reason_atoms = @splat(0);
    runtime_state.pid_table = concurrency.PidTable.init(backing_allocator, .{}) catch
        return ZapProcStatus.out_of_memory;
    runtime_state.envelope_pool = concurrency.EnvelopePool.init(backing_allocator, .{});
    installSignalRuntime();
    runtime_state.registry = concurrency.ProcessRegistry.init(backing_allocator, .{}) catch {
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    runtime_state.blob_domain = concurrency.BlobDomain.init() catch {
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    runtime_state.socket_domain = concurrency.SocketDomain.init();
    if (!createObservabilityStores()) {
        runtime_state.socket_domain.deinit();
        runtime_state.blob_domain.deinit();
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    }
    var options = pool_options;
    options.core_options.signal_runtime = &runtime_state.signal_runtime;
    options.core_options.registry = &runtime_state.registry;
    options.core_options.blob_domain = &runtime_state.blob_domain;
    options.core_options.observability = &runtime_state.observability_store_refs;
    options.core_options.raise_trace_pool = &runtime_state.raise_trace_pool;
    runtime_state.backend = .{ .production_pool = undefined };
    concurrency.SchedulerPool.init(
        &runtime_state.backend.production_pool,
        backing_allocator,
        &runtime_state.pid_table,
        &runtime_state.envelope_pool,
        options,
    ) catch {
        destroyObservabilityStoresAtInit();
        runtime_state.socket_domain.deinit();
        runtime_state.blob_domain.deinit();
        runtime_state.registry.deinit();
        runtime_state.signal_runtime.deinit();
        runtime_state.envelope_pool.deinit();
        runtime_state.pid_table.deinit();
        return ZapProcStatus.out_of_memory;
    };
    initializeRaiseState();
    runtime_initialized = true;
    return ZapProcStatus.ok;
}

/// Bind the manifest memory manager FACTORY for spawned processes:
/// `core_vtable` is the manager's v1.x core vtable
/// (`ZapMemoryManagerCoreV1`), created and owned by the runtime
/// (`src/runtime.zig`, `active_manager_state.core`). Called once by the
/// gated-on bootstrap immediately after `zap_proc_runtime_init`, BEFORE any
/// spawn. Every process spawned thereafter MINTS ITS OWN private context
/// from this vtable's `init` (`ManifestManagerBinding.createProcessContext`)
/// — the Phase-3 per-process-instance model (plan item 3.1) replacing the
/// Phase-2 shared-context binding. Note the signature change from Phase 2:
/// no shared `context` is passed, because each process creates its own
/// (`docs/memory-manager-abi.md` records the ABI). Rebinds are
/// idempotent-friendly (last wins); the runtime binds exactly once. Driver
/// thread only.
///
/// Returns `ZapProcStatus.ok`, `not_initialized`, `manager_abi_unsupported`
/// (the core declares a non-1 ABI major, a newer minor than the kernel knows or
/// a sub-v1.0 `size`), or `manager_root_classes_missing` (the core declares
/// TRACED and process fibers lack a root provider; P0-09).
export fn zap_proc_bind_manager(core_vtable: *const anyopaque) callconv(.c) i32 {
    return zap_proc_register_manager(0, core_vtable);
}

/// Register a manager core vtable into per-spawn registry slot `manager_index`
/// (plan item 3.1/3.3, P3-J3). Slot 0 is the manifest default (also reachable
/// through `zap_proc_bind_manager`); slots 1.. are the distinct non-manifest
/// managers a `spawn(f, .{ .manager = X })` site selects, registered by the
/// gated-on runtime bootstrap from the compiler-generated registry module
/// BEFORE any managed spawn. `zap_proc_spawn_at` mints each process's private
/// context from the selected slot's core. Rebinds are last-wins; the runtime
/// registers each slot exactly once. Driver thread only.
///
/// Returns `ZapProcStatus.ok`, `not_initialized`, `manager_index_out_of_range`
/// (`manager_index >= MAX_MANAGER_SLOTS`), `manager_abi_unsupported` (the core
/// declares a non-1 ABI major, a newer minor than the kernel knows or a
/// sub-v1.0 `size`), or
/// `manager_root_classes_missing` (the core declares TRACED and process
/// fibers lack a root provider on this target — `processHeapAdmitted`,
/// P0-09). A refused core leaves the slot unchanged.
export fn zap_proc_register_manager(manager_index: u32, core_vtable: *const anyopaque) callconv(.c) i32 {
    if (!runtime_initialized) return ZapProcStatus.not_initialized;
    if (manager_index >= MAX_MANAGER_SLOTS) return ZapProcStatus.manager_index_out_of_range;
    const core: *const ZapMemoryManagerCoreV1 = @ptrCast(@alignCast(core_vtable));
    if (core.abi_major != 1 or core.abi_minor > root_provider_abi.core_abi_minor or
        core.size < @sizeOf(ZapMemoryManagerCoreV1))
    {
        return ZapProcStatus.manager_abi_unsupported;
    }
    if (!processHeapAdmitted(reclamationModelForCaps(core.declared_caps))) {
        return ZapProcStatus.manager_root_classes_missing;
    }
    runtime_state.manager_registry[manager_index] = core;
    return ZapProcStatus.ok;
}

// ---------------------------------------------------------------------------
// The root provider's kernel half (P0-09; `root_provider_abi.zig`,
// `docs/memory-manager-abi.md` §4.8)
//
// A tracing collector asks the runtime's root provider for the roots of the
// heap it collects. The provider owns the image globals; the execution stack
// and the runtime roots belong to the CURRENT execution context, which only
// the kernel knows (`process.zig` `current_execution`), so the provider
// resolves them here.
// ---------------------------------------------------------------------------

/// Install the runtime's root provider for this runtime cycle. Called once by
/// the runtime bootstrap right after `zap_proc_runtime_init`, before any bind,
/// registration or spawn; every process heap created afterwards gets init
/// options carrying it. Driver thread only.
///
/// Returns `ZapProcStatus.ok`, `not_initialized`, `root_provider_unsupported`
/// (`size` below the v1 provider, or an unknown `version`), or
/// `root_provider_already_installed`.
export fn zap_proc_install_root_provider(provider: *const root_provider_abi.ZapRootProviderV1) callconv(.c) i32 {
    if (!runtime_initialized) return ZapProcStatus.not_initialized;
    if (provider.size < @sizeOf(root_provider_abi.ZapRootProviderV1)) return ZapProcStatus.root_provider_unsupported;
    if (provider.version != root_provider_abi.root_provider_version) return ZapProcStatus.root_provider_unsupported;
    if (runtime_state.root_provider != null) return ZapProcStatus.root_provider_already_installed;
    runtime_state.root_provider = provider;
    return ZapProcStatus.ok;
}

/// Publish the calling thread as the driver (`process.zig`
/// `publishDriverExecution`): outside any quantum it runs on its OS stack
/// `segment` (empty when the runtime discovered none) and owns the bootstrap
/// heap of `bootstrap_binding` (a `ManagerBindingPrefix`, pinned for the
/// program's life). Called once by the runtime bootstrap, right after it
/// creates the bootstrap heap and before any other allocation; needs no live
/// runtime. Also publishes the binding as `zap_proc_active_arc_context`, the
/// allocation hot path's out-of-quantum heap.
export fn zap_proc_publish_driver_execution(segment: root_provider_abi.ZapRootRangeV1, bootstrap_binding: *anyopaque) callconv(.c) void {
    process_module.publishDriverExecution(segment, bootstrap_binding);
}

/// Resolve the execution stack and the runtime roots of a collection of
/// `manager_context` on the calling thread into `roots` (P0-09). The heap
/// must be the one the thread's execution context owns: a core quantum's or
/// a blocking phase's process heap, or the driver's bootstrap heap. Assigns
/// `provided`: the `execution_stack` class with the context's exact segment
/// (when it has one) and the `runtime_roots` class with the owner-only ranges of
/// the context (a process's raise record; none on the driver). The runtime adds
/// its own classes. Allocates nothing, never yields, needs no live runtime.
///
/// Returns `root_provider_abi.execution_roots_resolved`, or the
/// `ZapRootRefusal` value `foreign_execution_context` when the thread
/// executes no published context or its context does not own the heap. The
/// runtime's provider then refuses the collection.
export fn zap_proc_execution_roots(manager_context: *anyopaque, roots: *root_provider_abi.ZapRootSetV1) callconv(.c) u32 {
    const foreign: u32 = @intFromEnum(root_provider_abi.ZapRootRefusal.foreign_execution_context);
    const execution = process_module.current_execution;
    const runtime_root_ranges: []const root_provider_abi.ZapRootRangeV1 = switch (execution.kind) {
        .none => return foreign,
        .driver => &.{},
        .core_quantum, .blocking_phase => execution.process.?.runtimeRootRanges(),
    };
    const binding: *const ManagerBindingPrefix = @ptrCast(@alignCast(execution.binding orelse return foreign));
    if (binding.context != manager_context) return foreign;
    roots.provided = 0;
    if (!execution.segment.isEmpty()) {
        roots.execution_stack = execution.segment;
        roots.provided |= root_provider_abi.rootClassBit(.execution_stack);
    }
    roots.runtime_roots = runtime_root_ranges.ptr;
    roots.runtime_root_count = runtime_root_ranges.len;
    roots.provided |= root_provider_abi.rootClassBit(.runtime_roots);
    return root_provider_abi.execution_roots_resolved;
}

/// Tear the runtime down: kill and tear down every straggler process
/// (`shutdownAllProcesses` — drop-lists run, mailboxes drain, stacks and
/// pid slots return), sweep the payload/closure ledger (module doc), and
/// release the pools. Driver thread only; idempotent (a second call is a
/// no-op). After deinit the runtime may be initialized again.
export fn zap_proc_runtime_deinit() callconv(.c) void {
    if (!runtime_initialized) return;
    // Reap stragglers (a root-mode run leaves the root's children live per the
    // Erlang halt model; also covers an init→spawn→deinit without a run). Safe
    // and single-threaded: the pool's workers have already joined inside `run`.
    runtime_state.backend.shutdownAndDeinit();
    runtime_state.envelope_pool.deinit();
    runtime_state.pid_table.deinit();
    runtime_state.ledger.sweep();
    // Every process's raise record was discarded at its teardown (above),
    // returning its trace buffer — `deinit` asserts none is outstanding.
    runtime_state.raise_trace_pool.deinit();
    // Every process's signal sets were drained at its teardown (above), so no
    // signal node is live — `deinit` asserts that and returns the pool's blocks.
    runtime_state.signal_runtime.deinit();
    // Every registered process released its name at teardown (above), so no
    // registration is live — `deinit` asserts that (the leak oracle) and frees
    // the slot storage.
    runtime_state.registry.deinit();
    // Phase S0: every process's socket ledger closed/drained its fds at
    // teardown (the `socket_sweep_node` drop-list destructor, which runs on
    // every exit path), so no socket is still open — `deinit` asserts ZERO
    // open sockets (the socket tier's leak-exactness oracle) and frees the
    // slot-table segments. Placed before the blob domain (reverse of init).
    runtime_state.socket_domain.deinit();
    // Every process's blob ledger drained at its teardown and every in-flight
    // blob envelope was reclaimed by the mailbox drains (both above), so the
    // only remaining references are the persistent-term registry's own —
    // `deinit` releases those and asserts ZERO live blobs (the share tier's
    // leak-exactness oracle), then frees the domain.
    runtime_state.blob_domain.deinit();
    // P0-12: revoke both observability publications. Process teardown
    // (above) already drained every process-owned snapshot handle, so
    // this reclaims each store — UNLESS a detached handle still retains
    // a generation, in which case the store stays fully valid until that
    // last release and self-frees there (the destroy hook clears the
    // global slot). Either way no raw snapshot storage outlives its
    // readers (D6).
    if (runtime_state.observability_listing) |store| store.shutdown();
    if (runtime_state.observability_trace) |store| store.shutdown();
    runtime_initialized = false;
}

/// Drive the scheduler until every process has exited (the kernel's
/// `runUntilQuiescent`). Driver thread only. Returns immediately when no
/// process is live. P2-J2/J3's entry-process design calls this from the
/// generated bootstrap once user main runs as the root process.
///
/// Returns `ZapProcStatus.ok` or `not_initialized`.
export fn zap_proc_run_until_quiescent() callconv(.c) i32 {
    if (!runtime_initialized) return ZapProcStatus.not_initialized;
    runtime_state.backend.runUntilQuiescent();
    return ZapProcStatus.ok;
}

/// Drive the scheduler until the process identified by `target_pid_bits`
/// has exited, then return — other processes may still be live (the
/// kernel's `runUntilProcessExits`). This is the root-process join the
/// P2-J2 generated bootstrap drives: user main runs as the root process
/// and the program's lifetime is the root's lifetime; stragglers are torn
/// down by `zap_proc_runtime_deinit`'s `shutdownAllProcesses` (Erlang
/// halt semantics). Driver thread only. Returns immediately when the pid
/// does not resolve (already dead, stale, or forged).
///
/// Returns `ZapProcStatus.ok` or `not_initialized`.
export fn zap_proc_run_until_exit(target_pid_bits: u64) callconv(.c) i32 {
    if (!runtime_initialized) return ZapProcStatus.not_initialized;
    const target = concurrency.Pid.fromBits(target_pid_bits);
    runtime_state.root_exit_category = if (runtime_state.backend.runUntilRootExits(target)) |status|
        switch (status.category) {
            .normal => ZapRootExitCategory.normal,
            .abnormal => ZapRootExitCategory.abnormal,
        }
    else
        ZapRootExitCategory.unjoined;
    return ZapProcStatus.ok;
}

/// How the root joined by the most recent `zap_proc_run_until_exit` ended
/// (`zap_proc_root_exit_category`).
pub const ZapRootExitCategory = struct {
    /// The root returned from its entry, or exited with a normal reason.
    pub const normal: u8 = 0;
    /// The root ended abnormally: killed, ended by a linked process's
    /// abnormal exit signal, or self-exited with an abnormal reason.
    pub const abnormal: u8 = 1;
    /// No root exit was observed: no join ran yet, the root was already dead
    /// when the join began, or the run stopped without the root exiting (a
    /// deadlock the seeded simulator, or the pool under
    /// `ZAP_DEADLOCK_ACTION=stop`, detected and stopped on).
    pub const unjoined: u8 = 2;
};

/// The exit category of the root joined by the most recent
/// `zap_proc_run_until_exit` (`ZapRootExitCategory`). P0-01 T8: the
/// generated bootstrap turns every category but `normal` into a non-zero
/// image status, so neither a root ended by a signal nor a deadlocked run
/// reports success. Driver thread only.
export fn zap_proc_root_exit_category() callconv(.c) u8 {
    return runtime_state.root_exit_category;
}

/// The current process's opaque handle — the same value the kernel
/// passed to the process entry function — or null when no process
/// quantum is running (including on the driver thread outside the
/// scheduler loop) or the runtime is not initialized.
///
/// This is the ambient-lookup companion to the parameter-threaded
/// current-process discipline (module doc): compiled Zap code reaches
/// process-scoped intrinsics through the runtime's process wrappers,
/// which cannot thread the entry-delivered handle through every Zap
/// call frame in Phase 2, so they re-resolve it per operation through
/// this intrinsic (one global read plus one field read on the Phase 2
/// single scheduler — the A.4.1 register-vs-parameter-vs-TLS decision
/// for compiled code stays open, and this surface is additive over it).
/// Kernel-internal code never calls this.
export fn zap_proc_current() callconv(.c) ?*anyopaque {
    if (!runtime_initialized) return null;
    // The current process is the one this CORE is running (M:N): resolve through
    // the calling thread's scheduler. Null on the driver thread outside the run
    // loop, or on any thread with no quantum in flight.
    const core = concurrency.Scheduler.currentThreadScheduler() orelse return null;
    return @ptrCast(core.currentProcessContext());
}

// ---------------------------------------------------------------------------
// Intrinsics — spawn (driver thread or process body; same OS thread)
// ---------------------------------------------------------------------------

/// The optional parent relationship a spawn establishes ATOMICALLY, before the
/// child is admitted and can run/exit (Erlang `spawn_link`/`spawn_monitor`
/// atomicity — the relationship must exist before the child can exit, so a
/// child that exits immediately still propagates to the parent). Carried by
/// value from the `spawn_link`/`spawn_monitor` intrinsics through `spawnAtWith`.
const SpawnRelationship = union(enum) {
    /// A plain spawn — no parent relationship.
    none,
    /// `spawn_link`: bidirectionally link the child to this parent process.
    link: *concurrency.ProcessContext,
    /// `spawn_monitor`: install a monitor from `parent` on the child; the minted
    /// reference is written to `ref_out`.
    monitor: struct { parent: *concurrency.ProcessContext, ref_out: *u64 },
};

/// Spawn a process running `entry(process_handle, argument)` under the manager
/// in registry slot `manager_index`, optionally establishing a parent
/// `relationship` (`spawn_link`/`spawn_monitor`) ATOMICALLY before the child is
/// admitted. The spawn mints a FRESH private per-process context and its
/// `ManagerAdmission` from that manager's core vtable (`createProcessBinding`;
/// the context is wholesale-freed at the process's teardown), and the
/// scheduler stamps the pid's model bits from the admission so a sender reads
/// the target's reclamation model together with its generation (§2.4
/// invariant). Returns the new pid's raw
/// encoding, or `0` (the invalid pid) on failure: runtime not initialized,
/// `manager_index` out of range/unregistered, an unsound manager model on this
/// target, manager `init`/allocation failure, or process-table exhaustion.
fn spawnAtWith(
    entry: ZapProcEntry,
    argument: ?*anyopaque,
    manager_index: u32,
    relationship: SpawnRelationship,
) u64 {
    if (!runtime_initialized) return concurrency.Pid.invalid.toBits();
    if (manager_index >= MAX_MANAGER_SLOTS) return concurrency.Pid.invalid.toBits();
    // No fallback bootstrap arena (the no-fallbacks rule): a process cannot
    // spawn until the selected registry slot has a manager registered.
    const core = runtime_state.manager_registry[manager_index] orelse
        return concurrency.Pid.invalid.toBits();

    // Per-process instance (plan item 3.1): mint a FRESH private manager
    // context (a private heap) and its admission for this process from the
    // SELECTED manager — null also when the manager's model is unsound on
    // this target (plan item 3.5). On any downstream spawn failure the context
    // is wholesale-freed via `manager_context.teardown()` so the private heap
    // never leaks.
    const manager_context = createProcessBinding(core) orelse
        return concurrency.Pid.invalid.toBits();

    const closure_block = runtime_state.ledger.allocate(@sizeOf(SpawnClosure)) catch {
        manager_context.teardown();
        return concurrency.Pid.invalid.toBits();
    };
    const closure: *SpawnClosure = @ptrCast(@alignCast(closure_block.bodyPointer()));
    closure.* = .{ .c_entry = entry, .c_argument = argument };

    // Route the spawn to the RUNNING core for an in-process spawn (locality;
    // stealing rebalances) and to core 0 for an external spawn from the driver
    // (its stack pool + record cache are the driver thread's own — see
    // `SchedulerPool.primaryCore`). Either core's `spawn` touches only that
    // core's per-scheduler resources on its own thread. A `spawn_link`/
    // `spawn_monitor` parent runs on THIS core (it is the caller), so the
    // relationship record is resolved on the same core the spawn runs on.
    const spawn_core = concurrency.Scheduler.currentThreadScheduler() orelse runtime_state.backend.primaryCore();
    const pid = spawn_core.spawn(.{
        .entry = spawnTrampoline,
        .argument = closure_block,
        .reclaim_unstarted_argument = reclaimUnstartedSpawnClosure,
        // The process runs on its OWN private context; the per-process vtable's
        // teardown wholesale-frees it at exit (`ProcessManagerBinding`). Its
        // admission supplies the pid's model bits.
        .manager = manager_context,
        .link_parent = switch (relationship) {
            .link => |parent| parent.record,
            else => null,
        },
        .monitor_parent = switch (relationship) {
            .monitor => |m| m.parent.record,
            else => null,
        },
        .monitor_ref_out = switch (relationship) {
            .monitor => |m| m.ref_out,
            else => null,
        },
    }) catch {
        runtime_state.ledger.free(closure_block);
        manager_context.teardown();
        return concurrency.Pid.invalid.toBits();
    };
    return pid.toBits();
}

/// Spawn a process under the MANIFEST default manager (registry slot 0) — the
/// no-option `Process.spawn(f)` path. Kept as the ABI-stable convenience the
/// Phase-2 surface and the root-process bootstrap already call.
export fn zap_proc_spawn(entry: ZapProcEntry, argument: ?*anyopaque) callconv(.c) u64 {
    return spawnAtWith(entry, argument, 0, .none);
}

/// Spawn under the manager in registry slot `manager_index` (plan item 3.1/3.3,
/// P3-J3 — the `spawn(f, .{ .manager = X })` surface). See `spawnAtWith`.
export fn zap_proc_spawn_at(entry: ZapProcEntry, argument: ?*anyopaque, manager_index: u32) callconv(.c) u64 {
    return spawnAtWith(entry, argument, manager_index, .none);
}

/// `spawn_link(f)` (P5-J2): spawn under the manifest manager and ATOMICALLY link
/// the caller to the child before it is admitted, so a child that exits
/// immediately still propagates its exit to the caller (Erlang `spawn_link`
/// atomicity — no racy link-after-spawn). Returns the child's pid bits, or `0`
/// on failure or when called outside a process (no parent to link).
export fn zap_proc_spawn_link(entry: ZapProcEntry, argument: ?*anyopaque) callconv(.c) u64 {
    const spawn_core = concurrency.Scheduler.currentThreadScheduler() orelse
        return concurrency.Pid.invalid.toBits();
    const parent = spawn_core.currentProcessContext() orelse
        return concurrency.Pid.invalid.toBits();
    return spawnAtWith(entry, argument, 0, .{ .link = parent });
}

/// `spawn_monitor(f) -> {pid, ref}` (P5-J2): spawn under the manifest manager
/// and ATOMICALLY install a monitor from the caller on the child before it is
/// admitted; the minted reference is written to `ref_out`. Returns the child's
/// pid bits (and the ref via `ref_out`), or `0`/`ref_out = 0` on failure or when
/// called outside a process.
export fn zap_proc_spawn_monitor(entry: ZapProcEntry, argument: ?*anyopaque, ref_out: *u64) callconv(.c) u64 {
    ref_out.* = 0;
    const spawn_core = concurrency.Scheduler.currentThreadScheduler() orelse
        return concurrency.Pid.invalid.toBits();
    const parent = spawn_core.currentProcessContext() orelse
        return concurrency.Pid.invalid.toBits();
    return spawnAtWith(entry, argument, 0, .{ .monitor = .{ .parent = parent, .ref_out = ref_out } });
}

// ---------------------------------------------------------------------------
// Intrinsics — process-scoped (handle = the entry-delivered process value)
// ---------------------------------------------------------------------------

/// The calling process's pid (raw encoding).
export fn zap_proc_self(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).selfPid().toBits();
}

/// The precise `DeadLetterReason` of the CURRENT thread's most recent
/// pid-table lookup failure, recorded by `recordingDeadLetterHook` and
/// consumed by the send wrappers' sink forwarding: `sendEnvelope`
/// collapses every failure to `.dead_lettered`, but the hook fires
/// synchronously inside the same call stack, so a thread-local carries
/// the reason across the collapse. Null when the dead-letter came from
/// the lookup-passed-but-teardown-raced window (no hook fires there).
threadlocal var last_dead_letter_reason: ?pid_table.DeadLetterReason = null;

/// The kernel's dead-letter hook once a sink is (or may be) installed:
/// preserves the default debug log and records the reason for the
/// send-path sink forwarding.
fn recordingDeadLetterHook(context: ?*anyopaque, stale_pid: pid_table.Pid, reason: pid_table.DeadLetterReason) void {
    last_dead_letter_reason = reason;
    pid_table.defaultDeadLetterHook(context, stale_pid, reason);
}

/// Enter a user send export — `zap_proc_send` (copy), `zap_proc_send_region`
/// or `zap_proc_send_flight`: resolve the calling process and clear the
/// dead-letter reason the pid-table hook records into, so a dead letter this
/// send forwards (`forwardDeadLetterToSink`) carries this send's own lookup
/// failure, or the hook-less teardown race, never a stale reason left by an
/// earlier lookup.
fn enterUserSend(process: *anyopaque) *concurrency.ProcessContext {
    last_dead_letter_reason = null;
    return contextFromHandle(process);
}

/// Forward one dead-lettered user send to the installed sink (plan item
/// 5.3): a 12-byte `{target: u64 LE, reason_atom: u32 LE}` message —
/// byte-identical to the P2-J5 walker's serialization of a Zap
/// `%Process.DeadLetter{target :: u64, reason :: Atom}` value, which is
/// how the sink's typed `receive Process.DeadLetter` decodes it. The one
/// forwarding point of every user send export (each entered through
/// `enterUserSend`): the copy send, the region publish and the flight
/// publish (and so the Blob, large-String and Socket moves riding it) all
/// forward through here. Silently
/// skipped when no sink is installed, when the failed send was itself
/// addressed to the sink, or when the sink has died (`context.send`'s own
/// dead-letter — never recursive: the sink lookup failing fires only the
/// logging hook, and no second forward is attempted).
fn forwardDeadLetterToSink(context: *concurrency.ProcessContext, target_bits: u64) void {
    const sink_bits = runtime_state.dead_letter_sink_bits.load(.acquire);
    if (sink_bits == 0 or sink_bits == target_bits) return;
    const reason_index: usize = if (last_dead_letter_reason) |reason| @intFromEnum(reason) else 5;
    const reason_atom = runtime_state.dead_letter_reason_atoms[reason_index];

    const payload_len = @sizeOf(u64) + @sizeOf(u32);
    const block = runtime_state.ledger.allocate(payload_len) catch return;
    const body = block.bodyPointer();
    std.mem.writeInt(u64, body[0..8], target_bits, .little);
    std.mem.writeInt(u32, body[8..12], reason_atom, .little);
    const outcome = context.send(concurrency.Pid.fromBits(sink_bits), .{
        .payload_pointer = body,
        .payload_byte_length = payload_len,
        .payload_origin_page = null,
    }) catch {
        runtime_state.ledger.free(block);
        return;
    };
    if (outcome == .dead_lettered) runtime_state.ledger.free(block);
}

/// Install the CALLING process as the dead-letter sink (plan item 5.3),
/// binding the reason atoms — registered FROM Zap in
/// `pid_table.DeadLetterReason` enum order plus the trailing
/// teardown-race slot. Also swaps the pid table's hook to the
/// reason-recording variant. Returns the previous sink's bits (0 = none).
export fn zap_proc_install_dead_letter_sink(
    process: *anyopaque,
    reason_atoms_pointer: [*]const u32,
    reason_atoms_len: usize,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    if (reason_atoms_len != 6) return 0;
    for (runtime_state.dead_letter_reason_atoms[0..], reason_atoms_pointer[0..6]) |*slot, atom| {
        slot.* = atom;
    }
    runtime_state.pid_table.dead_letter_hook = recordingDeadLetterHook;
    return runtime_state.dead_letter_sink_bits.swap(context.record.pcb.pid.toBits(), .acq_rel);
}

/// Release the dead-letter sink IF the calling process holds it (the
/// `Process.unregister` symmetry): a compare-and-swap from the caller's
/// bits to 0. Returns 1 when a registration was released, 0 otherwise.
export fn zap_proc_release_dead_letter_sink(process: *anyopaque) callconv(.c) i32 {
    const context = contextFromHandle(process);
    const own_bits = context.record.pcb.pid.toBits();
    const swapped = runtime_state.dead_letter_sink_bits.cmpxchgStrong(own_bits, 0, .acq_rel, .acquire);
    return if (swapped == null) 1 else 0;
}

/// Send `payload_len` opaque bytes (copied — the caller keeps ownership
/// of its buffer) to `target_pid_bits`. Zero-length sends are legal and
/// carry a null payload view. Returns `ZapProcStatus.ok` (delivered),
/// `dead_lettered` (target dead/stale — message dropped, Erlang
/// semantics, and forwarded to the dead-letter sink), or `out_of_memory`.
/// See the module doc's payload seam: the byte-copy transport is replaced
/// by the P2-J5 deep-copy walker.
export fn zap_proc_send(
    process: *anyopaque,
    target_pid_bits: u64,
    payload_pointer: ?[*]const u8,
    payload_len: usize,
) callconv(.c) i32 {
    const context = enterUserSend(process);
    const target = concurrency.Pid.fromBits(target_pid_bits);

    var fragment = mailbox_module.Fragment{};
    var payload_block: ?*LedgerBlock = null;
    if (payload_len > 0) {
        const block = runtime_state.ledger.allocate(payload_len) catch
            return ZapProcStatus.out_of_memory;
        @memcpy(block.bodyPointer()[0..payload_len], payload_pointer.?[0..payload_len]);
        fragment = .{
            .payload_pointer = block.bodyPointer(),
            .payload_byte_length = payload_len,
            .payload_origin_page = null,
        };
        payload_block = block;
    }

    const outcome = context.send(target, fragment) catch {
        if (payload_block) |block| runtime_state.ledger.free(block);
        return ZapProcStatus.out_of_memory;
    };
    return switch (outcome) {
        .delivered => ZapProcStatus.ok,
        .dead_lettered => blk: {
            // Nothing was enqueued; the payload block has no consumer.
            if (payload_block) |block| runtime_state.ledger.free(block);
            forwardDeadLetterToSink(context, target_pid_bits);
            break :blk ZapProcStatus.dead_lettered;
        },
    };
}

/// Publish a DETACHED manager region to `target_pid_bits` — the authoritative
/// publish step of the O(1) region-move send (plan item 6.1, P3-J5;
/// P1-PROG-03a). `root_pointer` is a container block the sender's manager
/// detached from the sender's heap (proven uniquely owned), transported by
/// pointer with ZERO byte copy. The caller supplies no domain and no reclaim
/// hook: the kernel stamps the witness from the SENDER's admission (its
/// relocation domain and its manager's `free_detached_region`) and enqueues
/// only into a live target admitted to that same domain. This is the move's
/// one authority — there is no separate admissibility query — so the target
/// is resolved exactly once per move. Returns `ok`, `dead_lettered`,
/// `relocation_domain_mismatch` (nothing enqueued — the sender re-adopts and
/// copies), or `out_of_memory`. On every non-`ok` result nothing was enqueued
/// and the CALLER still owns the detached region. A dead letter is forwarded
/// to the dead-letter sink like any user send's.
export fn zap_proc_send_region(
    process: *anyopaque,
    target_pid_bits: u64,
    root_pointer: [*]const u8,
    byte_length: usize,
) callconv(.c) i32 {
    const context = enterUserSend(process);
    const outcome = context.sendRegion(concurrency.Pid.fromBits(target_pid_bits), root_pointer, byte_length) catch
        return ZapProcStatus.out_of_memory;
    return switch (outcome) {
        .delivered => ZapProcStatus.ok,
        .dead_lettered => blk: {
            forwardDeadLetterToSink(context, target_pid_bits);
            break :blk ZapProcStatus.dead_lettered;
        },
        .relocation_domain_mismatch => ZapProcStatus.relocation_domain_mismatch,
    };
}

/// Publish a FLIGHT to `target_pid_bits`: a Blob or Socket reference riding a
/// moved envelope, NOT a manager region (it is never adopted into a manager
/// heap, so no relocation domain applies). `reclaim` is the leak-exactness
/// hook invoked if the envelope is freed without the receiver taking the
/// reference (a receiver teardown drain). On `dead_lettered`/`out_of_memory`
/// nothing was enqueued; the CALLER re-owns the reference (the kernel does
/// not reclaim it here). A dead letter is forwarded to the dead-letter sink
/// like any user send's.
export fn zap_proc_send_flight(
    process: *anyopaque,
    target_pid_bits: u64,
    root_pointer: [*]const u8,
    byte_length: usize,
    reclaim: mailbox_module.MovedReclaimFn,
) callconv(.c) i32 {
    const context = enterUserSend(process);
    const fragment = mailbox_module.Fragment{
        .payload_pointer = root_pointer,
        .payload_byte_length = byte_length,
        .payload_origin_page = null,
        .transfer = .{ .flight = .{ .reclaim = reclaim } },
    };
    const outcome = context.send(concurrency.Pid.fromBits(target_pid_bits), fragment) catch
        return ZapProcStatus.out_of_memory;
    return switch (outcome) {
        .delivered => ZapProcStatus.ok,
        .dead_lettered => blk: {
            forwardDeadLetterToSink(context, target_pid_bits);
            break :blk ZapProcStatus.dead_lettered;
        },
    };
}

/// How a parked envelope's payload travels (`mailbox.Transfer`'s tag), as the
/// C-ABI `u8` `zap_proc_envelope_transfer_kind` returns. The receive lowering
/// reads it once to pick the decode arm: a copied payload is reconstructed
/// from the byte view, a region goes through the transactional adopt, a
/// flight through `zap_proc_envelope_take_flight`.
pub const ZapEnvelopeTransfer = struct {
    pub const copied: u8 = 0;
    pub const region: u8 = 1;
    pub const flight: u8 = 2;
};

/// Status of `zap_proc_envelope_begin_region_adopt` (P1-PROG-03a).
pub const ZapRegionAdoptStatus = struct {
    /// A region of THIS process's relocation domain: `view.root` is its root.
    /// Validate it, adopt it, then `zap_proc_envelope_commit_region_adopt`.
    pub const ready: i32 = 0;
    /// The fragment is not a region (a copied payload or a Blob/Socket
    /// flight). The obligation is untouched.
    pub const not_a_region: i32 = 1;
    /// A region whose witness domain is not this process's admitted domain
    /// (unreachable through the enqueue check unless something is broken).
    /// `view` carries both domain ids; the obligation is untouched. Same code
    /// as the publish refusal (`ZapProcStatus.relocation_domain_mismatch`).
    pub const relocation_domain_mismatch: i32 = 3;
};

/// What `zap_proc_envelope_begin_region_adopt` reports. `root` is set on
/// `ready`; the two domains are set on every status for which they exist (the
/// witness domain for any region, the receiver's admitted domain or all-zero
/// when this process is not relocation-admitted).
pub const ZapRegionAdoptView = extern struct {
    root: ?[*]const u8,
    witness_domain: ZapRelocationDomainIdV1,
    receiver_domain: ZapRelocationDomainIdV1,
};

/// The `mailbox.Transfer` tag of a parked envelope (see `ZapEnvelopeTransfer`).
export fn zap_proc_envelope_transfer_kind(envelope_handle: *anyopaque) callconv(.c) u8 {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    return switch (envelope.fragment.transfer) {
        .copied => ZapEnvelopeTransfer.copied,
        .region => ZapEnvelopeTransfer.region,
        .flight => ZapEnvelopeTransfer.flight,
    };
}

/// BEGIN the transactional region receive (spec §3.3 step 4): check — BEFORE
/// the reclaim obligation is touched — that the parked envelope carries a
/// region and that its kernel-stamped witness domain is the calling process's
/// admitted domain (`relocationAdmissible`, the one comparison). On `ready`
/// the caller validates the payload against its receive type, adopts it into
/// its own heap, and immediately commits (no safepoint between adopt and
/// commit). On any refusal, and on a validation failure after `ready`, the
/// caller does NOT commit: the obligation stays, and `zap_proc_envelope_free`
/// reclaims through the witness. An abort needs no call.
export fn zap_proc_envelope_begin_region_adopt(
    process: *anyopaque,
    envelope_handle: *anyopaque,
    out_view: *ZapRegionAdoptView,
) callconv(.c) i32 {
    const context = contextFromHandle(process);
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    const admission = context.record.pcb.manager.admission;
    const zero_domain = ZapRelocationDomainIdV1{ .high = 0, .low = 0 };
    out_view.* = .{
        .root = null,
        .witness_domain = zero_domain,
        .receiver_domain = if (admission.relocation) |relocation| relocation.domain else zero_domain,
    };
    const witness = switch (envelope.fragment.transfer) {
        .region => |region_witness| region_witness,
        .copied, .flight => return ZapRegionAdoptStatus.not_a_region,
    };
    out_view.witness_domain = witness.domain;
    if (!process_module.relocationAdmissible(witness.domain, admission)) return ZapRegionAdoptStatus.relocation_domain_mismatch;
    out_view.root = envelope.fragment.payload_pointer;
    return ZapRegionAdoptStatus.ready;
}

/// COMMIT a region receive: the caller has adopted the region into its own
/// heap, so the witness — and with it the reclaim obligation — is cleared and
/// the following `zap_proc_envelope_free` performs a pure header free. Only
/// valid after `zap_proc_envelope_begin_region_adopt` answered `ready` on this
/// envelope; anything else is a runtime bug and aborts.
export fn zap_proc_envelope_commit_region_adopt(envelope_handle: *anyopaque) callconv(.c) void {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    if (envelope.fragment.transfer != .region) @panic(
        "zap concurrency kernel: region adopt committed on an envelope that carries no region (runtime receive bug)",
    );
    envelope.fragment = .{};
}

/// Take a FLIGHT (a Blob or Socket reference) out of a parked envelope: return
/// its root and TRANSFER ownership to the caller, clearing the fragment so the
/// following `zap_proc_envelope_free` neither reclaims nor byte-frees it.
/// Returns null — with the fragment and its obligation untouched — for
/// anything that is not a flight: a copied payload, or a region (a region is
/// only ever adopted transactionally, never handed out as a flight).
export fn zap_proc_envelope_take_flight(envelope_handle: *anyopaque) callconv(.c) ?[*]const u8 {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    if (envelope.fragment.transfer != .flight) return null;
    const root = envelope.fragment.payload_pointer;
    envelope.fragment = .{};
    return root;
}

/// Park the calling process until a USER message is queued, then return
/// the oldest user envelope as an opaque reference, with the payload
/// view written through the out-parameters (`null`/`0` for payload-less
/// messages). Signal envelopes (trapped exits / `DOWN`s) are SKIPPED and
/// stay queued, in order, for `zap_proc_await_signal` (P5-R1) — the
/// typed receive never decodes a `SignalPayload` as the message type.
/// The payload view BORROWS from the envelope: it is valid until
/// `zap_proc_envelope_free`, which the caller MUST eventually invoke on
/// the returned reference. If the process is killed while parked, the
/// call never returns.
export fn zap_proc_receive_park(
    process: *anyopaque,
    out_payload_pointer: *?[*]const u8,
    out_payload_len: *usize,
) callconv(.c) *anyopaque {
    const context = contextFromHandle(process);
    const envelope = context.receiveUser();
    out_payload_pointer.* = envelope.fragment.payload_pointer;
    out_payload_len.* = envelope.fragment.payload_byte_length;
    return @ptrCast(envelope);
}

/// Release an envelope returned by `zap_proc_receive_park` or
/// `zap_proc_take_correlated`: take it out of the calling process's envelope
/// custody (P0-01 — it must be the envelope the process holds), free the
/// payload ledger block (when present) and return the envelope header to
/// the shared pool. Exactly-once per received envelope.
export fn zap_proc_envelope_free(process: *anyopaque, envelope_handle: *anyopaque) callconv(.c) void {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    contextFromHandle(process).releaseHeldEnvelope(envelope);
    freeReceivedEnvelope(envelope);
}

/// Free an envelope this process took off its mailbox: run an untaken moved
/// payload's reclaim obligation or free its payload ledger block, then return
/// the header to the pool. Shared by the receiver free above and the mailbox
/// flush, whose envelopes never leave the kernel (so never enter custody).
fn freeReceivedEnvelope(envelope: *mailbox_module.Envelope) void {
    if (envelope.fragment.transfer != .copied) {
        // A MOVED payload the receiver did NOT take (a committed region adopt
        // or a taken flight clears the fragment, so this branch sees only
        // orphans). A region is reclaimed through its witness — the DETACHING
        // manager's static free function, never this receiver's manager or the
        // manifest's; a flight through its own hook.
        envelope.fragment.reclaimUntakenMove();
        envelope.fragment = .{};
    } else if (envelope.fragment.payload_pointer) |payload| {
        // P2-J1 transport invariant: a non-null payload with a null
        // origin page is a ledger block (module doc). P2-J5's pool-carved
        // fragments set `payload_origin_page` and take the other branch.
        std.debug.assert(envelope.fragment.payload_origin_page == null);
        runtime_state.ledger.free(LedgerBlock.fromBodyPointer(payload));
        envelope.fragment = .{};
    }
    envelope_pool_module.free(envelope);
}

/// The receive-back-edge arena auto-reset (plan item 6.4, P6-J4). The
/// compiler emits a call to this intrinsic IMMEDIATELY BEFORE a receive
/// primitive ONLY at receive sites whose iteration closure it proved
/// (`src/receive_reset.zig`: no allocation made after the process's first
/// proven receive is reachable at this program point) — that proof is the
/// soundness precondition for the bulk free. Dispatches through the calling
/// process's OWN manager binding: a BULK_OR_NEVER manager exposing `ARSR`
/// (Arena) captures the iteration watermark on the first call and bulk-frees
/// back to it on every later call; every other model is a no-op (see
/// `processIterationHeapResetThunk` for the per-model table). Never parks,
/// never fails; O(chunks-allocated-since-the-watermark).
export fn zap_proc_receive_iteration_reset(process: *anyopaque) callconv(.c) void {
    const context = contextFromHandle(process);
    context.record.pcb.manager.iterationHeapReset();
    // Reclaim the process's received-chunk arena at the SAME proven iteration-
    // closure point (the HIGH-4 per-chunk bound). The compiler emits this
    // intrinsic ONLY where it proved no allocation reachable here was made since
    // the process's first proven receive — a guarantee that COVERS any recv
    // chunk from a prior iteration exactly as it covers a manager-heap cell: a
    // still-live recv chunk is a heap-possible local live across the receive
    // site, which FAILS the closure proof and suppresses the emission, so a
    // recv-arena reference can never outlive this reset. (Chunks that escaped
    // the process were deep-copied at the send/Blob boundary, never aliased.)
    // Resetting here is therefore sound by the SAME proof that authorises the
    // manager-heap reset above — and it makes a receive-loop server that reads
    // and discards socket chunks hold O(chunk) memory for the life of the
    // connection instead of O(total received): `.retain_capacity` reuses the
    // arena's backing each loop, so RSS stays FLAT. Manager-independent (the
    // recv arena is a raw arena, not the manager heap), so this bounds recv
    // memory under EVERY manager — including the default refcounted ARC, whose
    // per-cell free never sees a header-less String slice.
    _ = context.record.pcb.socket_recv_arena.reset(.retain_capacity);
}

/// Bytes currently held by the CALLING process's own heap, per its manager's
/// accounting granularity (the descriptor-only `STAT` capability, spec §10 —
/// the first-party Arena reports reserved chunk bytes; a manager without
/// `STAT` reports 0). Self-inspection only — the introspection surface
/// (`introspection.zig`) covers cross-process snapshots — so there is no
/// liveness race to defend against: a process reading its own live binding.
export fn zap_proc_heap_byte_count(process: *anyopaque) callconv(.c) usize {
    return contextFromHandle(process).record.pcb.manager.heapByteCount();
}

/// Park the calling process until a USER message is queued, WITHOUT
/// consuming it, shrinking the process's idle footprint at the park — the
/// BEAM `hibernate` analogue (plan item 6.4; research.md §6.5 note 4).
/// While the fiber is suspended the scheduler releases the committed stack
/// pages below its saved stack pointer back to the OS
/// (`Scheduler.shrinkHibernatedStack`) — they recommit by fault on wake —
/// and heap-side reclamation is model-governed (see `ProcessContext.hibernate`
/// for the per-model table). Returns when the mailbox holds a user message
/// (a following `receive` consumes it); returns immediately — without
/// shrinking — if one is already queued. If the process is killed while
/// hibernated, the call never returns.
export fn zap_proc_hibernate(process: *anyopaque) callconv(.c) void {
    contextFromHandle(process).hibernate();
}

// ---------------------------------------------------------------------------
// Intrinsics — observability (P6-J6, plan item 6.5; P0-12 immutable
// snapshot generations)
//
// The runtime-wide introspection surface behind `lib/runtime_info.zap`
// (`:zig.RuntimeInfo.*`): process listing, per-core scheduler utilization and
// run-queue depth, and the trace-ring read API. Read-side only — the trace
// EMIT sites live in the kernel and are comptime-gated (`trace.zig`); these
// exports exist in BOTH trace modes so the runtime's externs always resolve
// (they report disabled/empty when tracing is compiled OFF).
//
// Snapshot protocol (P0-12 — immutable retained generations, replacing the
// former overwrite-in-place capture buffer): a `*_capture` intrinsic builds
// ONE immutable generation (pid, state, mailbox depth, heap bytes per
// process / one trace window) inside the runtime-global generation store
// (`observability.zig`) and returns an opaque SNAPSHOT HANDLE — a
// generation-validated table word, never a pointer and never a count. Every
// indexed getter takes (handle, index), validates the handle, and copies
// the requested field(s) out of that RETAINED generation by value, so one
// logical observation is always one consistent generation: concurrent
// captures by other processes can never tear, mix, or invalidate it. A
// capture taken with a live process handle is ledger-tracked on that
// process and drained at its teardown (exit, kill, or hibernate teardown —
// independent observer lifetimes); a null process captures DETACHED (the
// caller owns the release — driver-thread/test code only). A detached
// handle must be released before the runtime is re-initialized; reading or
// releasing one across a re-init may alias the new cycle's stores. The
// listing inherits `introspection.zig`'s consistency contract: per-process
// point-in-time, never globally atomic; mailbox depth approximate; exact at
// quiescence.
// ---------------------------------------------------------------------------

/// Stable ABI encoding of a `ProcessState` (independent of the kernel
/// enum's ordinal layout; `lib/runtime_info.zap` maps these to atoms).
fn processStateCode(state: process_module.ProcessState) i64 {
    return switch (state) {
        .embryo => 0,
        .runnable => 1,
        .running => 2,
        .waiting => 3,
        .blocking => 4,
        .exiting => 5,
    };
}

/// The `publishFill` producer for the process listing: walk the pid
/// table's lock-free live-process iterator, materializing one
/// `ProcessSnapshot` per live process into the private generation
/// storage. Spawns racing the walk past the capacity bound simply fall
/// outside the snapshot — the iterator's own consistency contract.
fn introspectListingFill(context: ?*anyopaque, buffer: []concurrency.introspection.ProcessSnapshot) usize {
    _ = context;
    var listing = concurrency.introspection.listProcesses(&runtime_state.pid_table);
    var written: usize = 0;
    while (written < buffer.len) {
        const snapshot = listing.next() orelse break;
        buffer[written] = snapshot;
        written += 1;
    }
    return written;
}

/// Snapshot the live process set into ONE immutable generation and return
/// the caller's owned snapshot handle (0 = typed failure: runtime not
/// initialized, shut down, or memory exhausted — never a count, never a
/// partial capture). With a live `process` the handle is ledger-tracked
/// and drained at that process's teardown; a null `process` captures
/// DETACHED (explicit `zap_introspect_release` required).
export fn zap_introspect_capture(process: ?*anyopaque) callconv(.c) u64 {
    if (!runtime_initialized) return 0;
    const store = runtime_state.observability_listing orelse return 0;
    // Capacity: the live-process count plus one (the walk is racy anyway;
    // excess spawns simply fall outside the snapshot).
    const capacity = @as(usize, runtime_state.pid_table.statistics().live_process_count) + 1;
    const handle = store.publishFill(capacity, null, introspectListingFill) catch return 0;
    if (process) |process_handle| {
        contextFromHandle(process_handle).snapshotListingLedger().append(backing_allocator, handle.toBits()) catch {
            _ = store.release(handle);
            return 0;
        };
    }
    return handle.toBits();
}

/// The captured process record at `index` of the RETAINED generation
/// behind `snapshot`, or null when the handle is stale or the index is
/// past the generation's immutable count. Copies the whole record out by
/// value while the caller's retain is held — one observation, one
/// generation (no cross-generation field mixing).
fn capturedProcessRecordAt(snapshot: u64, index: u64) ?concurrency.introspection.ProcessSnapshot {
    const store = runtime_state.observability_listing orelse return null;
    return (store.recordAt(.fromBits(snapshot), @intCast(index)) catch return null) orelse return null;
}

/// Immutable record count of the snapshot behind `handle` (−1 = stale or
/// revoked handle — the typed invalid sentinel).
export fn zap_introspect_count(snapshot: u64) callconv(.c) i64 {
    const store = runtime_state.observability_listing orelse return -1;
    const count = store.recordCount(.fromBits(snapshot)) catch return -1;
    return @intCast(count);
}

/// Raw pid bits of process `index` in the snapshot (0 past the snapshot's
/// count or for a stale handle).
export fn zap_introspect_pid(snapshot: u64, index: u64) callconv(.c) u64 {
    const record = capturedProcessRecordAt(snapshot, index) orelse return 0;
    return record.pid.toBits();
}

/// State code of process `index` in the snapshot (see `processStateCode`;
/// −1 past the count or for a stale handle).
export fn zap_introspect_state(snapshot: u64, index: u64) callconv(.c) i64 {
    const record = capturedProcessRecordAt(snapshot, index) orelse return -1;
    return processStateCode(record.state);
}

/// Mailbox depth of process `index` in the snapshot (0 past the count or
/// for a stale handle).
export fn zap_introspect_mailbox_depth(snapshot: u64, index: u64) callconv(.c) u64 {
    const record = capturedProcessRecordAt(snapshot, index) orelse return 0;
    return record.mailbox_depth;
}

/// Heap bytes of process `index` in the snapshot per its manager's
/// accounting (the P6-J4 `STAT` capability; 0 without one, past the
/// count, or for a stale handle).
export fn zap_introspect_heap_bytes(snapshot: u64, index: u64) callconv(.c) u64 {
    const record = capturedProcessRecordAt(snapshot, index) orelse return 0;
    return record.heap_byte_count;
}

/// Explicit close of a process-listing snapshot handle. With a live
/// `process` the handle must be one THAT process captured (the ledger
/// ownership gate — releasing another process's handle, or one already
/// released, fails typed `false` without touching the store); with a
/// null `process` the detached handle is released directly. Returns
/// false for a stale/released/fabricated handle — never a fault, never a
/// second free.
export fn zap_introspect_release(process: ?*anyopaque, snapshot: u64) callconv(.c) bool {
    const store = runtime_state.observability_listing orelse return false;
    if (process) |process_handle| {
        if (!contextFromHandle(process_handle).snapshotListingLedger().removeOne(snapshot)) return false;
        const outcome = store.release(.fromBits(snapshot));
        // A ledger entry means the handle was minted for this owner and
        // never released — the store must still hold it live.
        std.debug.assert(outcome == .released);
        return true;
    }
    return store.release(.fromBits(snapshot)) == .released;
}

/// The scheduler core at `core_index` for the active backend, or null out
/// of range / uninitialized.
fn backendCoreAt(core_index: u64) ?*concurrency.Scheduler {
    if (!runtime_initialized) return null;
    return switch (runtime_state.backend) {
        .production_pool => |*pool| if (core_index < pool.coreCount())
            &pool.cores[@intCast(core_index)]
        else
            null,
        .seeded_simulator => |simulator| if (core_index < simulator.coreCount())
            &simulator.cores[@intCast(core_index)]
        else
            null,
    };
}

/// Number of scheduler cores in the active backend (0 when the runtime is
/// not initialized).
export fn zap_sched_core_count() callconv(.c) u64 {
    if (!runtime_initialized) return 0;
    return switch (runtime_state.backend) {
        .production_pool => |*pool| pool.coreCount(),
        .seeded_simulator => |simulator| simulator.coreCount(),
    };
}

/// Run-queue depth of core `core_index` (local FIFO + LIFO slot;
/// `Scheduler.runQueueDepth`). 0 out of range.
export fn zap_sched_run_queue_depth(core_index: u64) callconv(.c) u64 {
    const core = backendCoreAt(core_index) orelse return 0;
    return core.runQueueDepth();
}

/// Depth of the shared global overflow run queue (approximate under
/// concurrency; exact at quiescence).
export fn zap_sched_global_queue_depth() callconv(.c) u64 {
    if (!runtime_initialized) return 0;
    return switch (runtime_state.backend) {
        .production_pool => |*pool| pool.globalRunQueueDepth(),
        .seeded_simulator => |simulator| simulator.global_queue.count.load(.monotonic),
    };
}

/// Wall nanoseconds core `core_index`'s run episodes have spanned so far
/// (`Scheduler.utilizationSnapshot`). 0 out of range.
export fn zap_sched_window_nanos(core_index: u64) callconv(.c) u64 {
    const core = backendCoreAt(core_index) orelse return 0;
    return core.utilizationSnapshot().window_nanoseconds;
}

/// Nanoseconds of core `core_index`'s window spent parked (idle).
export fn zap_sched_parked_nanos(core_index: u64) callconv(.c) u64 {
    const core = backendCoreAt(core_index) orelse return 0;
    return core.utilizationSnapshot().parked_nanoseconds;
}

/// Nanoseconds of core `core_index`'s window spent busy (window − parked).
export fn zap_sched_busy_nanos(core_index: u64) callconv(.c) u64 {
    const core = backendCoreAt(core_index) orelse return 0;
    return core.utilizationSnapshot().busy_nanoseconds;
}

/// Futex parks core `core_index` has entered (thread-safe counter).
export fn zap_sched_park_count(core_index: u64) callconv(.c) u64 {
    const core = backendCoreAt(core_index) orelse return 0;
    return core.parkCount();
}

/// Whether this binary's kernel was compiled with the message-flow trace
/// instrumentation (`runtime_tracing` — manifest field or
/// `-Druntime-tracing=on`).
export fn zap_trace_enabled() callconv(.c) bool {
    return trace_module.runtime_trace_active;
}

/// Capacity bound for a trace generation: the events the ring can still
/// yield (0 when tracing is compiled OFF — the permanently-empty
/// generation path, I9).
fn traceCaptureCapacity() usize {
    if (comptime !trace_module.runtime_trace_active) return 0;
    return @intCast(@min(trace_module.emittedTotalGlobal(), trace_module.ring_capacity));
}

/// The `publishFill` producer for the trace ring: copy the ring's
/// retained events (oldest first) into the private generation storage
/// (`trace.zig`'s seqlock-consistent ring capture; 0 when OFF).
fn traceRingFill(context: ?*anyopaque, buffer: []trace_module.TraceEventRecord) usize {
    _ = context;
    return trace_module.captureGlobal(buffer);
}

/// Snapshot the trace ring into ONE immutable generation and return the
/// caller's owned snapshot handle (0 = typed failure: runtime not
/// initialized, shut down, or memory exhausted). When tracing is compiled
/// OFF the generation is permanently empty — the read API stays total.
/// Ledger/teardown semantics match `zap_introspect_capture`. Exact at
/// quiescence; a capture racing active emitters may skip the entries
/// being overwritten in that instant (`trace.zig` module doc).
export fn zap_trace_capture(process: ?*anyopaque) callconv(.c) u64 {
    if (!runtime_initialized) return 0;
    const store = runtime_state.observability_trace orelse return 0;
    const handle = store.publishFill(traceCaptureCapacity(), null, traceRingFill) catch return 0;
    if (process) |process_handle| {
        contextFromHandle(process_handle).snapshotTraceLedger().append(backing_allocator, handle.toBits()) catch {
            _ = store.release(handle);
            return 0;
        };
    }
    return handle.toBits();
}

/// The captured trace event at `index` of the RETAINED generation behind
/// `snapshot`, or null when the handle is stale or the index is past the
/// generation's immutable count (always null when tracing is compiled
/// OFF). Whole-record copy by value — one observation, one generation.
fn capturedTraceEventAt(snapshot: u64, index: u64) ?trace_module.TraceEventRecord {
    const store = runtime_state.observability_trace orelse return null;
    return (store.recordAt(.fromBits(snapshot), @intCast(index)) catch return null) orelse return null;
}

/// Immutable event count of the trace snapshot behind `handle` (−1 =
/// stale or revoked handle).
export fn zap_trace_count(snapshot: u64) callconv(.c) i64 {
    const store = runtime_state.observability_trace orelse return -1;
    const count = store.recordCount(.fromBits(snapshot)) catch return -1;
    return @intCast(count);
}

/// Global emission sequence of trace event `index` in the snapshot
/// (strictly increasing across the generation; 0 past the count or for a
/// stale handle).
export fn zap_trace_sequence(snapshot: u64, index: u64) callconv(.c) u64 {
    const event = capturedTraceEventAt(snapshot, index) orelse return 0;
    return event.sequence;
}

/// Monotonic-nanosecond timestamp of trace event `index` in the snapshot
/// (0 past the count or for a stale handle).
export fn zap_trace_timestamp_nanos(snapshot: u64, index: u64) callconv(.c) u64 {
    const event = capturedTraceEventAt(snapshot, index) orelse return 0;
    return event.timestamp_nanoseconds;
}

/// Kind of trace event `index` in the snapshot (`trace.TraceEventKind`
/// raw value: 1 = spawn, 2 = exit, 3 = send, 4 = receive, 5 = signal; 0
/// past the count or for a stale handle).
export fn zap_trace_kind(snapshot: u64, index: u64) callconv(.c) i64 {
    const event = capturedTraceEventAt(snapshot, index) orelse return 0;
    return @intFromEnum(event.kind);
}

/// Acting process's raw pid bits of trace event `index` in the snapshot
/// (0 past the count or for a stale handle).
export fn zap_trace_pid(snapshot: u64, index: u64) callconv(.c) u64 {
    const event = capturedTraceEventAt(snapshot, index) orelse return 0;
    return event.pid_bits;
}

/// Counterparty raw pid bits of trace event `index` in the snapshot (send
/// target / signal target; 0 when the event has none, past the count, or
/// for a stale handle).
export fn zap_trace_peer(snapshot: u64, index: u64) callconv(.c) u64 {
    const event = capturedTraceEventAt(snapshot, index) orelse return 0;
    return event.peer_pid_bits;
}

/// Kind-specific detail byte of trace event `index` in the snapshot (see
/// `trace.TraceEventKind`; 0 past the count or for a stale handle).
export fn zap_trace_detail(snapshot: u64, index: u64) callconv(.c) u64 {
    const event = capturedTraceEventAt(snapshot, index) orelse return 0;
    return event.detail;
}

/// Explicit close of a trace snapshot handle — the same ownership-gated,
/// typed-stale discipline as `zap_introspect_release`.
export fn zap_trace_release(process: ?*anyopaque, snapshot: u64) callconv(.c) bool {
    const store = runtime_state.observability_trace orelse return false;
    if (process) |process_handle| {
        if (!contextFromHandle(process_handle).snapshotTraceLedger().removeOne(snapshot)) return false;
        const outcome = store.release(.fromBits(snapshot));
        std.debug.assert(outcome == .released);
        return true;
    }
    return store.release(.fromBits(snapshot)) == .released;
}

/// Discard the retained trace events and restart sequence numbering — a
/// test/diagnostic aid; call at quiescence (`trace.TraceRing.reset`).
/// Revokes the current trace publication (installing an empty
/// generation; a retained reader keeps its old generation untouched) and
/// resets the ring. No-op when tracing is compiled OFF or the runtime is
/// not initialized.
export fn zap_trace_reset() callconv(.c) void {
    if (!runtime_initialized) return;
    // Transactional like every publication: an allocation failure leaves
    // the previous publication installed (the ring reset below still
    // stands — the next capture simply observes the fresh window through
    // the previous generation's successor).
    if (runtime_state.observability_trace) |store| store.resetPublication() catch {};
    trace_module.resetGlobal();
}

/// Snapshot-kind-generic record count for the `:zig.RuntimeInfo` bridge:
/// routes on the handle's kind tag so Zap's `RuntimeInfo.snapshot_count`
/// needs no kind word of its own (−1 = stale or revoked handle).
export fn zap_observability_snapshot_count(snapshot: u64) callconv(.c) i64 {
    return switch (observability.SnapshotHandle.fromBits(snapshot).kind) {
        .process_listing => zap_introspect_count(snapshot),
        .trace => zap_trace_count(snapshot),
    };
}

/// Snapshot-kind-generic close for the `:zig.RuntimeInfo` bridge (see
/// `zap_observability_snapshot_count`; the same ownership gate and typed
/// stale failure as the per-store releases).
export fn zap_observability_snapshot_release(process: ?*anyopaque, snapshot: u64) callconv(.c) bool {
    return switch (observability.SnapshotHandle.fromBits(snapshot).kind) {
        .process_listing => zap_introspect_release(process, snapshot),
        .trace => zap_trace_release(process, snapshot),
    };
}

/// Test/diagnostic counter of HANDLE-RETAINED generations across BOTH
/// observability stores (0 for a store that has self-freed): each open
/// snapshot handle pins exactly one generation. The independent-
/// lifetimes oracle — capturing and HOLDING a snapshot pins exactly one
/// generation until its owner releases it or is torn down, regardless of
/// which generation the publication slot has moved on to (a published-
/// but-released generation is reclaimed without moving this counter).
export fn zap_observability_live_generation_count() callconv(.c) u64 {
    var total: u64 = 0;
    if (runtime_state.observability_listing) |store| total += store.openHandleCount();
    if (runtime_state.observability_trace) |store| total += store.openHandleCount();
    return total;
}

// ---------------------------------------------------------------------------
// Intrinsics — Zap.Blob, the sanctioned atomic immutable share tier (P6-J2)
//
// The `zap_blob_*` surface over `blob.zig`'s `BlobDomain` + the per-process
// `BlobLedger`. Two disciplines govern every entry point:
//
//   * **Ownership-gated payload access.** Every intrinsic that could touch
//     payload bytes (or mint a new reference from an existing one) takes the
//     calling process handle and VERIFIES the handle against the caller's
//     ledger first. A blob operation on a handle this process does not own
//     is a program bug surfaced as a sentinel (the runtime panics loudly),
//     never a racy read of memory another owner may free concurrently. The
//     generation-validated slot CAS already makes stale/forged handles
//     memory-safe (they touch only type-stable slot words); the ledger gate
//     upgrades "memory-safe" to "semantically rejected".
//   * **Acquisition = ledger entry.** `create`/`slice`/`adopt`/
//     `registry_get` append the granted reference to the caller's ledger;
//     `release_owned` removes one; teardown drains the rest
//     (`scheduler.zig` step 4b). The flight reference a send mints is NOT
//     ledger-tracked — it belongs to the in-flight envelope and is released
//     by adoption transfer, dead-letter undo, or the envelope reclaim hook.
// ---------------------------------------------------------------------------

/// Resolve the calling process's ledger and verify it owns `handle_bits`.
fn callerOwnsBlob(process: *anyopaque, handle_bits: u64) bool {
    return contextFromHandle(process).blobLedger().contains(handle_bits);
}

/// Create a blob by copying `byte_length` bytes from `bytes_pointer` into
/// the blob domain (the one copy of the blob's life), granting the calling
/// process one owned (ledger-tracked) reference. Zero-length blobs are
/// legal (`bytes_pointer` may then be null). Returns the handle bits, or 0
/// on allocation failure / table exhaustion (the runtime panics — OOM
/// posture).
export fn zap_blob_create(
    process: *anyopaque,
    bytes_pointer: ?[*]const u8,
    byte_length: usize,
) callconv(.c) u64 {
    const bytes: []const u8 = if (byte_length == 0) &.{} else bytes_pointer.?[0..byte_length];
    const handle = runtime_state.blob_domain.create(bytes) catch return 0;
    contextFromHandle(process).blobLedger().append(handle.toBits()) catch {
        _ = runtime_state.blob_domain.release(handle);
        return 0;
    };
    return handle.toBits();
}

/// Release ONE owned reference the calling process holds on `handle_bits`
/// (the explicit early release; unreleased references drain at teardown).
/// Returns `ZapProcStatus.ok`, or `blob_not_owned` when the caller's ledger
/// holds no such reference (a use-after-release or a release of a blob this
/// process never acquired — the runtime panics).
export fn zap_blob_release_owned(process: *anyopaque, handle_bits: u64) callconv(.c) i32 {
    const ledger = contextFromHandle(process).blobLedger();
    if (!ledger.removeOne(handle_bits)) return ZapProcStatus.blob_not_owned;
    _ = runtime_state.blob_domain.release(concurrency.BlobHandle.fromBits(handle_bits));
    return ZapProcStatus.ok;
}

/// Payload byte length. Returns −1 when the caller does not own
/// `handle_bits` (stale handles are never owned — the ledger gate subsumes
/// the generation check).
export fn zap_blob_size(process: *anyopaque, handle_bits: u64) callconv(.c) i64 {
    if (!callerOwnsBlob(process, handle_bits)) return -1;
    const length = runtime_state.blob_domain.byteLength(concurrency.BlobHandle.fromBits(handle_bits)) orelse return -1;
    return @intCast(length);
}

/// The byte at `index` (0–255). Returns −1 when not owned/stale, −2 when
/// `index` is out of bounds.
export fn zap_blob_byte_at(process: *anyopaque, handle_bits: u64, index: u64) callconv(.c) i64 {
    if (!callerOwnsBlob(process, handle_bits)) return -1;
    const view = runtime_state.blob_domain.bytesView(concurrency.BlobHandle.fromBits(handle_bits)) orelse return -1;
    if (index >= view.len) return -2;
    return view[@intCast(index)];
}

/// A BORROWED view of the payload bytes, written through `out_pointer`;
/// returns the byte length, or −1 when not owned/stale. The view is valid
/// while the caller retains its owned reference (the immutable payload is
/// never moved or mutated) — the runtime copies out of it synchronously.
export fn zap_blob_bytes_view(
    process: *anyopaque,
    handle_bits: u64,
    out_pointer: *?[*]const u8,
) callconv(.c) i64 {
    out_pointer.* = null;
    if (!callerOwnsBlob(process, handle_bits)) return -1;
    const view = runtime_state.blob_domain.bytesView(concurrency.BlobHandle.fromBits(handle_bits)) orelse return -1;
    out_pointer.* = view.ptr;
    return @intCast(view.len);
}

/// COPY the byte range `[start, start+length)` OUT into a fresh blob (the
/// v1 no-aliasing slice — module doc of `blob.zig`: the Erlang sub-binary /
/// Java substring pin pathology is defeated by construction), granting the
/// caller one owned reference on the new blob. Returns the new handle bits;
/// 0 when the source is not owned/stale, the range is out of bounds, or
/// allocation fails (the runtime distinguishes via prior size validation).
export fn zap_blob_slice(
    process: *anyopaque,
    handle_bits: u64,
    start: u64,
    length: u64,
) callconv(.c) u64 {
    if (!callerOwnsBlob(process, handle_bits)) return 0;
    const view = runtime_state.blob_domain.bytesView(concurrency.BlobHandle.fromBits(handle_bits)) orelse return 0;
    if (start > view.len or length > view.len - @as(usize, @intCast(start))) return 0;
    const slice_start: usize = @intCast(start);
    const slice_length: usize = @intCast(length);
    const handle = runtime_state.blob_domain.create(view[slice_start .. slice_start + slice_length]) catch return 0;
    contextFromHandle(process).blobLedger().append(handle.toBits()) catch {
        _ = runtime_state.blob_domain.release(handle);
        return 0;
    };
    return handle.toBits();
}

/// Current share count (advisory — exact at quiescence; the test surface
/// for "the atomic count reflects both holders"). −1 when not owned/stale.
export fn zap_blob_share_count(process: *anyopaque, handle_bits: u64) callconv(.c) i64 {
    if (!callerOwnsBlob(process, handle_bits)) return -1;
    const count = runtime_state.blob_domain.shareCount(concurrency.BlobHandle.fromBits(handle_bits)) orelse return -1;
    return @intCast(count);
}

/// Opaque identity token of the payload buffer (its address bits): equal
/// tokens ⟺ the SAME bytes in memory — the pointer-identity witness the
/// zero-copy share tests assert on. 0 when not owned/stale.
export fn zap_blob_identity(process: *anyopaque, handle_bits: u64) callconv(.c) u64 {
    if (!callerOwnsBlob(process, handle_bits)) return 0;
    const payload = runtime_state.blob_domain.payloadPointer(concurrency.BlobHandle.fromBits(handle_bits)) orelse return 0;
    return @intFromPtr(payload);
}

/// Number of live blobs in the domain (test/observability surface — the
/// leak-exactness oracle Zap tests assert against).
export fn zap_blob_live_count() callconv(.c) u64 {
    if (!runtime_initialized) return 0;
    return runtime_state.blob_domain.statistics().live_blob_count;
}

/// SEND half of the blob share: verify the sender owns `handle_bits`,
/// atomically retain one FLIGHT reference (owned by the in-flight envelope,
/// not any ledger), and return the payload pointer to ride the moved
/// envelope as a flight (`zap_proc_send_flight`) with `byte_length` written
/// through.
/// Null when the sender does not own the handle. The flight reference is
/// consumed by receiver adoption (`zap_blob_adopt`), released by the sender
/// on dead-letter, or released by the envelope reclaim hook
/// (`zap_blob_flight_release`) when the receiver dies with the envelope
/// still queued.
export fn zap_blob_flight_retain(
    process: *anyopaque,
    handle_bits: u64,
    out_byte_length: *usize,
) callconv(.c) ?[*]const u8 {
    out_byte_length.* = 0;
    if (!callerOwnsBlob(process, handle_bits)) return null;
    const handle = concurrency.BlobHandle.fromBits(handle_bits);
    // Rooted in the ledger-verified owned reference, so the count is
    // pinned above zero and the retain cannot race a free.
    if (!runtime_state.blob_domain.tryRetain(handle)) return null;
    const payload = runtime_state.blob_domain.payloadPointer(handle).?;
    out_byte_length.* = runtime_state.blob_domain.byteLength(handle).?;
    return payload;
}

/// Release one FLIGHT reference by payload pointer — the moved-envelope
/// reclaim hook (a blob envelope drained at receiver teardown) and the
/// sender's dead-letter undo path. Callable from ANY thread (the atomic
/// tier's whole point).
export fn zap_blob_flight_release(payload_pointer: [*]const u8) callconv(.c) void {
    _ = runtime_state.blob_domain.release(concurrency.BlobDomain.handleForPayloadPointer(payload_pointer));
}

/// RECEIVE half of the blob share: transfer the moved envelope's flight
/// reference to the calling process — recover the handle from the payload
/// header and record it in the receiver's ledger (no count change: the
/// flight +1 becomes the receiver's owned reference). Returns the handle
/// bits, or 0 when the ledger allocation fails (the flight reference is
/// then released so nothing leaks; the runtime panics — OOM posture).
export fn zap_blob_adopt(process: *anyopaque, payload_pointer: [*]const u8) callconv(.c) u64 {
    const handle = concurrency.BlobDomain.handleForPayloadPointer(payload_pointer);
    contextFromHandle(process).blobLedger().append(handle.toBits()) catch {
        _ = runtime_state.blob_domain.release(handle);
        return 0;
    };
    return handle.toBits();
}

/// Store the caller-owned blob under atom `key` in the global immutable
/// registry (the `persistent_term` analogue), retaining one reference FOR
/// THE REGISTRY; a put on an existing key REPLACES and releases the old
/// value's registry reference (it dies with its last outside holder).
/// Returns `ZapProcStatus.ok`, `blob_not_owned`, or `out_of_memory` (the
/// fixed registry is full).
export fn zap_blob_registry_put(process: *anyopaque, key: u64, handle_bits: u64) callconv(.c) i32 {
    if (!callerOwnsBlob(process, handle_bits)) return ZapProcStatus.blob_not_owned;
    runtime_state.blob_domain.registryPut(
        @truncate(key),
        concurrency.BlobHandle.fromBits(handle_bits),
    ) catch |err| return switch (err) {
        error.RegistryFull => ZapProcStatus.out_of_memory,
        // The ledger gate above already vouched for the handle; a stale
        // result here would mean the owned count hit zero concurrently,
        // which ownership precludes — kernel bug.
        error.StaleBlobHandle => unreachable,
    };
    return ZapProcStatus.ok;
}

/// Look up atom `key` in the global registry; when present, atomically
/// retain one reference for the calling process (recorded in its ledger —
/// released explicitly or at teardown like any acquisition). Lock-free
/// (see `blob.zig`, `registryGet`). Returns the handle bits, or 0 when the
/// key is absent (or the ledger allocation failed, in which case the
/// granted reference is released first).
export fn zap_blob_registry_get(process: *anyopaque, key: u64) callconv(.c) u64 {
    const handle = runtime_state.blob_domain.registryGet(@truncate(key)) orelse return 0;
    contextFromHandle(process).blobLedger().append(handle.toBits()) catch {
        _ = runtime_state.blob_domain.release(handle);
        return 0;
    };
    return handle.toBits();
}

// ---------------------------------------------------------------------------
// Intrinsics — the Blob-backed String tier (P6-J3, plan item 6.3)
//
// The `zap_blob_string_*` surface behind `src/runtime.zig`'s large-string
// send/receive/concat integration (rev-2 §5.4). A Zap `String` is a bare
// `[]const u8`, so blob-backing is recognized from the pointer LAYOUT
// (`BlobDomain.resolveWholePayloadView` — whole-payload views only, the
// copy-out-slices law) and gated on the caller's ledger exactly like every
// other blob intrinsic. POLICY (the promotion threshold, when a send
// promotes) lives in the runtime; these entry points are mechanism only.
// ---------------------------------------------------------------------------

/// The fixed page offset of every blob payload — the runtime caches this at
/// startup for its inline pre-filter on the string-concat hot path (one
/// mask-and-compare before any C-ABI call). Pure layout constant; callable
/// before runtime init.
export fn zap_blob_string_payload_offset() callconv(.c) u64 {
    return concurrency.blob.payloadPageOffset();
}

/// SEND half for an ALREADY blob-backed string: when `{string_pointer,
/// string_length}` is the whole-payload view of a live blob the calling
/// process owns, atomically retain one FLIGHT reference and return the
/// payload pointer to ride the moved envelope (the sender keeps its own
/// reference — its string stays readable). Null when the string is not
/// this process's whole-blob view — the caller then promotes a fresh copy
/// (`zap_blob_string_create_flight`), which is sound in every case.
export fn zap_blob_string_flight_retain(
    process: *anyopaque,
    string_pointer: [*]const u8,
    string_length: usize,
) callconv(.c) ?[*]const u8 {
    const handle = runtime_state.blob_domain.resolveWholePayloadView(
        string_pointer,
        string_length,
    ) orelse return null;
    if (!contextFromHandle(process).blobLedger().contains(handle.toBits())) return null;
    // Rooted in the ledger-verified owned reference, so the count is pinned
    // above zero; a failed retain is unreachable for an owned handle, and
    // declining here would still be sound (the caller promotes a copy).
    if (!runtime_state.blob_domain.tryRetain(handle)) return null;
    return string_pointer;
}

/// Promote a string's bytes into a fresh blob at the SEND BOUNDARY — the
/// one copy of the string's cross-process life. The new blob's single
/// reference IS the flight reference (no ledger entry anywhere): it is
/// consumed by receiver adoption (`zap_blob_adopt`), released by the sender
/// on dead-letter, or released by the envelope reclaim hook
/// (`zap_blob_flight_release`). Returns the payload pointer (page-slack
/// capacity included, so the receiver can append in place), or null on
/// allocation failure / table exhaustion (the runtime panics — OOM posture).
export fn zap_blob_string_create_flight(
    bytes_pointer: [*]const u8,
    byte_length: usize,
) callconv(.c) ?[*]const u8 {
    const handle = runtime_state.blob_domain.createFromParts(
        bytes_pointer[0..byte_length],
        &.{},
        0,
    ) catch return null;
    return runtime_state.blob_domain.payloadPointer(handle).?;
}

/// String concat over a blob-backed base — the `String.concat` integration
/// (the `<>` operator's runtime). Two legs, one call:
///
///   * **rc==1 in-place append** (the Erlang writable-binary optimization):
///     when the base is the whole view of a blob this process solely owns
///     and the capacity has room, `extra` is copied in at the frontier and
///     `out_payload` is the UNCHANGED base pointer — no allocation, no
///     copy of the base.
///   * **copy-on-shared / growth re-promotion**: otherwise a fresh blob is
///     created carrying `base ++ extra` with capacity ≥ 2× the base blob's
///     (geometric growth — amortized O(1) per appended byte), recorded in
///     the caller's ledger, and `out_payload` is the NEW payload. The base
///     blob's ledger reference is deliberately KEPT (it drains at teardown):
///     same-process aliases of the base string must stay readable, exactly
///     the bump-arena lifetime discipline ordinary strings already have.
///
/// Returns `ok` with `out_payload` set, `string_not_blob_backed` when the
/// base is not this process's whole-blob view (the runtime keeps its
/// ordinary string path), or `out_of_memory`.
export fn zap_blob_string_concat(
    process: *anyopaque,
    base_pointer: [*]const u8,
    base_length: usize,
    extra_pointer: [*]const u8,
    extra_length: usize,
    out_payload: *?[*]const u8,
) callconv(.c) i32 {
    out_payload.* = null;
    const handle = runtime_state.blob_domain.resolveWholePayloadView(
        base_pointer,
        base_length,
    ) orelse return ZapProcStatus.string_not_blob_backed;
    const ledger = contextFromHandle(process).blobLedger();
    if (!ledger.contains(handle.toBits())) return ZapProcStatus.string_not_blob_backed;

    const extra = extra_pointer[0..extra_length];
    if (runtime_state.blob_domain.tryAppendInPlace(handle, base_length, extra)) {
        out_payload.* = base_pointer;
        return ZapProcStatus.ok;
    }

    // Shared (frozen) or out of capacity: re-promote with geometric growth.
    const base = base_pointer[0..base_length];
    const base_capacity = runtime_state.blob_domain.payloadCapacity(handle).?;
    const growth_capacity = std.math.mul(usize, base_capacity, 2) catch
        return ZapProcStatus.out_of_memory;
    const promoted = runtime_state.blob_domain.createFromParts(base, extra, growth_capacity) catch
        return ZapProcStatus.out_of_memory;
    ledger.append(promoted.toBits()) catch {
        _ = runtime_state.blob_domain.release(promoted);
        return ZapProcStatus.out_of_memory;
    };
    out_payload.* = runtime_state.blob_domain.payloadPointer(promoted).?;
    return ZapProcStatus.ok;
}

// ---------------------------------------------------------------------------
// The drop-list ABI (Phase S0): expose the process drop-list so external
// (non-heap) resources — starting with socket fds — can register a
// destructor that runs on EVERY teardown path (normal exit + kill). The
// mechanism was built in `process.zig`/`scheduler.zig` but never exposed
// over the C-ABI (only kernel tests reached it). `registerDropResource` is
// the generic facility; the socket layer's own sweep node registers through
// the SAME `ProcessContext.registerDropResource` internally
// (`ensureSocketSweep`), so both the export and the socket path exercise the
// one drop-list.
// ---------------------------------------------------------------------------

/// Register `node` (a `*process.DropListNode`, opaque here) on the calling
/// process's drop-list. Its `destructor` runs LIFO at process teardown — on
/// normal exit AND on kill — so an external resource is reclaimed on every
/// exit path. The node is owned by the resource it destroys; the kernel
/// never allocates or frees it.
export fn zap_proc_register_drop_resource(process: *anyopaque, node: *anyopaque) callconv(.c) void {
    contextFromHandle(process).registerDropResource(@ptrCast(@alignCast(node)));
}

// ---------------------------------------------------------------------------
// The `zap_socket_*` surface over `socket_table.zig`'s `SocketDomain` + the
// per-process `SocketLedger` (Phase S0). Disciplines, mirroring the blob
// surface:
//
//   * **Ownership-gated.** `close` verifies the handle against the caller's
//     socket ledger first — a socket op on a handle this process does not
//     own is a program bug surfaced as a sentinel (the runtime panics),
//     never a racy fd operation. The generation-validated domain slot makes
//     stale/forged handles memory-safe; the ledger gate upgrades that to
//     "semantically rejected".
//   * **Offload-iff-kernel-live (Decision D).** `connect` is a BLOCKING
//     syscall, so gate-ON it offloads onto the blocking pool
//     (`ProcessContext.blocking`) — the fiber runs the connect off its core,
//     freeing the core to run peers, then re-attaches. (Gate-OFF this whole
//     surface is bypassed; `runtime.zig` calls `socket_io` inline.)
//   * **Crash-safe fd lifetime.** The process's socket-sweep drop-node is
//     registered on first `connect` (`ensureSocketSweep`); at teardown it
//     drains the ledger and closes every still-owned fd.
// ---------------------------------------------------------------------------

/// The blocking-pool request for an offloaded connect: `outcome` is written
/// on the pool thread (the fiber's stack stays live off-core) and read back
/// on the core after re-attach.
const SocketConnectRequest = struct {
    ip: [4]u8,
    port: u16,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    /// The process's teardown-visible pending-fd slot (HIGH-1). The pool
    /// thread records a just-connected fd here as its FINAL act before
    /// re-attach, so a kill that skips the fiber continuation still reclaims
    /// the fd via the socket-sweep. Captured on-core (the PCB is pinned).
    pending_fd_slot: *concurrency.socket_io.Fd,
    outcome: concurrency.socket_io.ConnectOutcome,
};

/// The blocking trampoline (`BlockingOperation`): runs the connect syscall
/// off-core through the portable `socket_io` seam. The poll-quantum connect
/// leaf observes `kill_flag` (the process's `pending_kill`, captured on-core)
/// once per quantum, so a connect to a black-hole address yields promptly to
/// teardown instead of pinning a pool thread on the OS default (~127s). The
/// result rides the request struct, so the opaque return is unused.
fn socketConnectBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketConnectRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.connectIp4(request.ip, request.port, request.timeout_ms, request.kill_flag);
    // HIGH-1: record a just-produced fd in the process's teardown-visible
    // pending slot BEFORE re-attach (this pool-thread write happens-before the
    // re-attach handoff edge that the core's continuation OR the kill teardown
    // reads after). If a kill lands before the continuation promotes the fd
    // into the domain+ledger, the socket-sweep closes it from this slot. Only a
    // successful connect yields a live fd; a failure leaves the slot untouched
    // (still `no_pending_socket_fd`), and the transient fd was already closed on
    // this thread by `connectIp4`'s own error/kill path.
    if (request.outcome.reason == .ok) request.pending_fd_slot.* = request.outcome.fd;
    return null;
}

/// The socket-sweep drop-list destructor (registered per process on first
/// `connect`). Runs at teardown on EVERY exit path: it drains the process's
/// socket ledger, closing each still-owned fd through the `socket_io` seam,
/// then frees the ledger storage. Reached from the node via
/// `@fieldParentPtr` (the node is embedded in the PCB, so this only ever
/// closes THIS process's sockets — never a sibling that reused a slot).
/// Act on a domain-`close` result: drop the TLS state the slot carried —
/// scrub + free a session (its best-effort `close_notify` leaves first), or
/// release a config reference — then close the fd, in that order
/// (`socket_io.closeSocketWithTlsState`: the alert must leave over THIS fd
/// before its number can be reused). Funnelling EVERY close path through here
/// makes the no-leak / no-key-residue guarantee structural — a TLS socket
/// closed on any path (explicit close, kill/crash sweep, handoff-undo,
/// dead-letter reclaim, a failed handshake) drops its state exactly once (the
/// fd is closed exactly once). The gate-OFF twin is `gateOffCloseResolved` in
/// `runtime.zig`.
fn closeResolvedSocket(closed: concurrency.socket_table.SocketDomain.ClosedSocket) void {
    concurrency.socket_io.closeSocketWithTlsState(closed.fd, if (closed.tls_state) |state| switch (closed.kind) {
        // A TLS SERVER LISTENER and an accepted connection still PENDING its
        // handshake each hold ONE reference to the shared `*TlsServerConfig`
        // (cert chain + private key). The last release anywhere scrubs the key
        // and frees the config.
        .tls_listener, .tls_server_pending => .{ .server_config_reference = state },
        // A TLS CONNECTION's opaque state is a `*TlsSession`.
        .tls_session => .{ .session = state },
        // A plaintext slot never holds TLS state: every attach binds state and
        // flips the kind in one step (socket_table.zig module doc).
        .plain => unreachable,
    } else .none);
}

fn socketSweepDestructor(node: *process_module.DropListNode) void {
    const pcb: *process_module.ProcessControlBlock = @fieldParentPtr("socket_sweep_node", node);
    // An IN-FLIGHT Stage-1 DNS resolve (the process was killed while parked in
    // `.waiting_for_resolve_deadline`) is reclaimed FIRST: ABANDON the resolver
    // slab slot — mark it (so a worker still in `getaddrinfo` discards its
    // result), drop the fiber's slab reference (the worker frees the slot when
    // it finishes), and clear the slot so a later run cannot double-abandon it.
    // A resolve produces NO fd (Stage 2 does), so this adds no fd-lifecycle
    // surface — it only returns the slab slot to the free-list, the ONLY
    // reclamation path for a resolve a kill skipped the continuation of. The
    // normal path clears `pending_resolve` on completion/timeout, so the sweep
    // finds nothing there.
    if (pcb.pending_resolve) |raw_slot| {
        if (productionResolverPool()) |resolver_pool| {
            resolver_pool.abandon(@ptrCast(@alignCast(raw_slot)));
        }
        pcb.pending_resolve = null;
    }
    // HIGH-1: an fd produced by an in-flight connect/accept offload but NOT yet
    // promoted into the domain+ledger (a kill skipped the fiber continuation)
    // is parked in `socket_pending_fd`. Close it here — the ONLY reclamation
    // path for it, since it is invisible to the domain (`domain.open` never
    // ran). Cleared to `no_pending_socket_fd` so a later run cannot double-close
    // it, and so the normal path (which clears it on promotion) leaves nothing
    // for the sweep. Done BEFORE the ledger drain (order is immaterial — a
    // promoted fd is in the ledger and the slot is `-1`; an un-promoted fd is in
    // the slot and NOT the ledger — the two sets are disjoint, so no fd is
    // closed twice).
    if (pcb.socket_pending_fd != concurrency.socket_table.no_pending_socket_fd) {
        concurrency.socket_io.closeFd(pcb.socket_pending_fd);
        pcb.socket_pending_fd = concurrency.socket_table.no_pending_socket_fd;
    }
    // A TLS session an offloaded handshake established but no continuation
    // bound (a kill landed after the handshake succeeded) is parked in
    // `socket_pending_tls_session`: scrub and free it here — the ONLY
    // reclamation path for it — BEFORE the ledger drain, so its close_notify
    // leaves over its connection's fd while that fd is still open (the fd
    // belongs to a socket in the ledger, closed just below). Cleared so a later
    // run cannot free it twice; the normal path takes it on binding and leaves
    // nothing here.
    if (pcb.socket_pending_tls_session) |session| {
        concurrency.socket_io.tlsFreeSession(session);
        pcb.socket_pending_tls_session = null;
    }
    for (pcb.socket_ledger.ownedHandles()) |handle_bits| {
        if (runtime_state.socket_domain.close(concurrency.SocketHandle.fromBits(handle_bits))) |closed| {
            closeResolvedSocket(closed);
        }
    }
    pcb.socket_ledger.releaseStorage();
}

/// Store a failed op's reason as the calling process's socket last-error
/// (the errno-style per-process slot `lib/socket.zap` reads in the error
/// arm), and return the invalid handle (`0`) the surface treats as failure.
fn socketConnectFailed(context: *concurrency.ProcessContext, reason: concurrency.socket_io.Reason) u64 {
    context.socketLedger().last_error = @intFromEnum(reason);
    return concurrency.SocketHandle.invalid.toBits();
}

/// Connect an IPv4 stream socket to `ip0.ip1.ip2.ip3:port`, offloading the
/// blocking connect onto the pool (Decision D). Returns the new socket
/// handle bits on success (a live handle is never `0`), recording ownership
/// in the caller's socket ledger and ensuring the socket-sweep drop-node is
/// registered. On failure returns `0` and stores the reason in the process's
/// socket last-error (read by `zap_socket_last_error`, mapped to a
/// `SocketError` reason atom by the runtime).
export fn zap_socket_connect(
    process: *anyopaque,
    ip0: u8,
    ip1: u8,
    ip2: u8,
    ip3: u8,
    port: u16,
    timeout_ms: i64,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    var request = SocketConnectRequest{
        .ip = .{ ip0, ip1, ip2, ip3 },
        .port = port,
        .timeout_ms = timeout_ms,
        // Capture the process's `pending_kill` on-core so the poll-quantum
        // connect leaf stays kill-responsive off-core (HIGH-2).
        .kill_flag = context.pendingKillFlag(),
        // Capture the teardown-visible pending-fd slot on-core (HIGH-1): the
        // pool thread records the connected fd here so a kill that skips the
        // continuation below still reclaims it via the socket-sweep.
        .pending_fd_slot = context.socketPendingFdSlot(),
        .outcome = undefined,
    };
    // Register the socket-sweep drop-node BEFORE the offload (HIGH-1): the pool
    // thread may park a fd in the pending slot during the offload, and a kill
    // during the offload runs the drop-list — so the sweep node MUST already be
    // on the list, even on the process's very first connect (idempotent).
    context.ensureSocketSweep(socketSweepDestructor);
    // Offload the blocking connect off this process's core (Decision D). On a
    // runtime with no blocking pool this degrades to inline (documented).
    _ = context.blocking(socketConnectBlockingTrampoline, &request);
    if (request.outcome.reason != .ok) return socketConnectFailed(context, request.outcome.reason);

    // Promotion (the fiber continuation the kill teardown skips): we are back
    // on-core with the fd, so PROMOTE it into the domain+ledger and clear the
    // pending slot FIRST — from here the fd lives in the ledger, so the sweep
    // must NOT also close it from the slot (that would be a double-close). No
    // kill can interpose between the clear and the ledger append: this is
    // straight-line on-core code with no safepoint/yield.
    request.pending_fd_slot.* = concurrency.socket_table.no_pending_socket_fd;
    // A client's local ephemeral port is not tracked in S0 (local_port = 0).
    const handle = runtime_state.socket_domain.open(
        request.outcome.fd,
        context.selfPid().toBits(),
        0,
        .plain,
    ) catch {
        concurrency.socket_io.closeFd(request.outcome.fd);
        return socketConnectFailed(context, .out_of_memory);
    };
    context.socketLedger().append(handle.toBits()) catch {
        if (runtime_state.socket_domain.close(handle)) |closed| closeResolvedSocket(closed);
        return socketConnectFailed(context, .out_of_memory);
    };
    return handle.toBits();
}

/// The dedicated DNS-resolver pool for the running backend, or null — the
/// seeded simulator (single-threaded, no thread pools) has none. Returns the
/// pool POINTER regardless of `isLive()`; callers gate on liveness themselves
/// (`connect_host` degrades when not live, the sweep just drops a slab ref
/// which works on any pool). Reached through `runtime_state` exactly as the
/// socket domain is (a socket-layer concern, not a `Scheduler.Options` seam).
fn productionResolverPool() ?*concurrency.ResolverPool {
    return switch (runtime_state.backend) {
        .production_pool => |*pool| pool.resolverPool(),
        .seeded_simulator => null,
    };
}

/// Whether the two-stage (resolver-isolated) hostname connect is available on
/// this target: posix only (Stage 2 is the poll-quantum race). The poll-less
/// targets keep the single-offload `connectHost` path.
const two_stage_connect_supported = builtin.os.tag != .windows and builtin.os.tag != .wasi;

/// STAGE 2's blocking request: race an already-resolved address batch on the
/// I/O (blocking) pool. The resolve is NO LONGER coupled to this — the addresses
/// were produced off a resolver thread in Stage 1, so a resolve storm can never
/// pin one of THESE (I/O) threads. Otherwise identical to `zap_socket_connect`'s
/// single-address offload: ONLY the winner fd rides back and is parked in
/// `pending_fd_slot`; every loser fd was closed on this pool thread.
const SocketRaceRequest = struct {
    addresses: [concurrency.socket_io.max_addresses]concurrency.socket_io.IpAddress,
    count: usize,
    /// The REMAINING budget after Stage 1's resolve consumed part of the
    /// caller's absolute deadline (relative ms; 0 = no deadline).
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    pending_fd_slot: *concurrency.socket_io.Fd,
    outcome: concurrency.socket_io.ConnectOutcome,
};

fn socketRaceBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketRaceRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.raceConnectAddresses(
        request.addresses[0..request.count],
        request.timeout_ms,
        request.kill_flag,
    );
    if (request.outcome.reason == .ok) request.pending_fd_slot.* = request.outcome.fd;
    return null;
}

/// The INLINE (single-offload) hostname connect — today's behavior: resolve +
/// race run TOGETHER on one blocking-pool offload through `connectHost`. Used
/// as the R4 DEGRADE path when the resolver pool is unavailable (seeded
/// simulator, standalone, spawn-OOM, or a poll-less target): correctness holds,
/// only the DNS↔I/O isolation is lost in that degenerate case.
const SocketConnectManyRequest = struct {
    host: []const u8,
    port: u16,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    pending_fd_slot: *concurrency.socket_io.Fd,
    outcome: concurrency.socket_io.ConnectOutcome,
};

fn socketConnectManyBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketConnectManyRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.connectHost(request.host, request.port, request.timeout_ms, request.kill_flag);
    if (request.outcome.reason == .ok) request.pending_fd_slot.* = request.outcome.fd;
    return null;
}

fn connectHostInline(
    context: *concurrency.ProcessContext,
    host: []const u8,
    port: u16,
    timeout_ms: i64,
) u64 {
    var request = SocketConnectManyRequest{
        .host = host,
        .port = port,
        .timeout_ms = timeout_ms,
        .kill_flag = context.pendingKillFlag(),
        .pending_fd_slot = context.socketPendingFdSlot(),
        .outcome = undefined,
    };
    _ = context.blocking(socketConnectManyBlockingTrampoline, &request);
    if (request.outcome.reason != .ok) return socketConnectFailed(context, request.outcome.reason);
    request.pending_fd_slot.* = concurrency.socket_table.no_pending_socket_fd;
    return promoteConnectedFd(context, request.outcome.fd);
}

/// Promote a just-connected winner fd into the socket domain + the caller's
/// ledger, returning the handle bits (never `0`) — the shared tail of every
/// connect path. The pending-fd slot MUST already be cleared by the caller.
fn promoteConnectedFd(context: *concurrency.ProcessContext, fd: concurrency.socket_io.Fd) u64 {
    const handle = runtime_state.socket_domain.open(
        fd,
        context.selfPid().toBits(),
        0,
        .plain,
    ) catch {
        concurrency.socket_io.closeFd(fd);
        return socketConnectFailed(context, .out_of_memory);
    };
    context.socketLedger().append(handle.toBits()) catch {
        if (runtime_state.socket_domain.close(handle)) |closed| closeResolvedSocket(closed);
        return socketConnectFailed(context, .out_of_memory);
    };
    return handle.toBits();
}

/// The TWO-STAGE hostname connect (the DoS root fix): Stage 1 resolves on the
/// dedicated resolver pool while the fiber parks ON-CORE with the caller's
/// deadline (`resolveWaitDeadline`), then Stage 2 races the resolved addresses
/// on the I/O pool. `getaddrinfo` can only ever pin a resolver thread, so a
/// resolve storm never starves `recv`/`send`.
fn connectHostTwoStage(
    context: *concurrency.ProcessContext,
    resolver_pool: *concurrency.ResolverPool,
    host: []const u8,
    port: u16,
    timeout_ms: i64,
) u64 {
    // Normalize at the seam via the fork's ONE textual contract (253 bytes
    // excluding at most one trailing root dot): an invalid or over-long name
    // is a prompt typed failure (`.invalid_argument`), never silently
    // truncated into the fixed resolver slot; a valid root-dotted name fills
    // the slot in its dot-stripped form (≤ `host_max_len`).
    const normalized_host = std.Io.net.HostName.normalize(host) catch return socketConnectFailed(context, .invalid_argument);

    // ONE absolute deadline (scheduler-clock ns) spans Stage 1 (the timed park)
    // and Stage 2 (the remaining budget). `timeout_ms == 0` → null (no timeout:
    // an indefinite no-timer park).
    const deadline_nanoseconds: ?u64 = if (timeout_ms > 0) blk: {
        const timeout_ns = @as(u64, @intCast(timeout_ms)) *| std.time.ns_per_ms;
        break :blk context.schedulerNowNanoseconds() +| timeout_ns;
    } else null;

    // Acquire a slab slot — a full slab REJECTS (bounded backpressure): the
    // caller gets `:etimedout`, and the storm grows nothing (in-flight ≤ cap,
    // outstanding ≤ slab).
    const slot = resolver_pool.acquire() orelse return socketConnectFailed(context, .timed_out);
    concurrency.ResolverPool.fillHost(slot, normalized_host.name, port);
    slot.waiter_record = context.record;
    // Publish the slot into the teardown-visible pending-resolve slot BEFORE
    // submit (mirror `socket_pending_fd`): a kill during the Stage-1 park runs
    // the socket-sweep, which abandons the still-in-flight resolve.
    context.resolvePendingSlot(slot);
    // Plain enqueue + worker wake (NOT a fiber evacuation — the fiber keeps its
    // PCB and parks on-core).
    resolver_pool.submit(slot);

    switch (context.resolveWaitDeadline(&slot.completed, deadline_nanoseconds)) {
        .completed => {
            // Snapshot the result off the slab slot while we still hold the fiber
            // ref, then clear the pending slot and drop the ref. Straight-line
            // on-core (no safepoint), so no kill interposes between clear+drop.
            const resolve_reason = slot.result.reason;
            const resolve_count = slot.result.count;
            var addresses: [concurrency.socket_io.max_addresses]concurrency.socket_io.IpAddress = undefined;
            if (resolve_count > 0) @memcpy(addresses[0..resolve_count], slot.result.addresses[0..resolve_count]);
            context.resolvePendingSlot(null);
            resolver_pool.releaseCompleted(slot);

            if (resolve_reason != .ok) return socketConnectFailed(context, resolve_reason);
            if (resolve_count == 0) return socketConnectFailed(context, .unknown_host);

            // Stage 2's REMAINING budget (relative ms — Stage 2's poll loop uses
            // its own posix monotonic clock, so an absolute deadline cannot
            // cross; a fully-consumed deadline is a prompt timeout).
            var stage2_timeout_ms: i64 = 0;
            if (deadline_nanoseconds) |deadline| {
                const now_nanoseconds = context.schedulerNowNanoseconds();
                if (now_nanoseconds >= deadline) return socketConnectFailed(context, .timed_out);
                stage2_timeout_ms = @intCast(@max((deadline - now_nanoseconds) / std.time.ns_per_ms, 1));
            }

            var race = SocketRaceRequest{
                .addresses = addresses,
                .count = resolve_count,
                .timeout_ms = stage2_timeout_ms,
                .kill_flag = context.pendingKillFlag(),
                .pending_fd_slot = context.socketPendingFdSlot(),
                .outcome = undefined,
            };
            _ = context.blocking(socketRaceBlockingTrampoline, &race);
            if (race.outcome.reason != .ok) return socketConnectFailed(context, race.outcome.reason);
            race.pending_fd_slot.* = concurrency.socket_table.no_pending_socket_fd;
            return promoteConnectedFd(context, race.outcome.fd);
        },
        .timed_out => {
            // Deadline elapsed with the resolve still in flight: ABANDON (mark,
            // clear the pending slot, drop the fiber ref → the worker frees the
            // slot when it finishes) and report `:etimedout`. No fd is produced
            // by a resolve, so nothing else leaks.
            context.resolvePendingSlot(null);
            resolver_pool.abandon(slot);
            return socketConnectFailed(context, .timed_out);
        },
    }
}

/// Connect to `host_ptr[0..host_len]:port` with RFC-8305 Happy Eyeballs.
/// Two-stage (resolver-isolated) when the dedicated resolver pool is live and
/// the target is posix; otherwise the inline single-offload degrade. Returns the
/// new socket handle bits on success (a live handle is never `0`); on failure
/// returns `0` with the reason in the process socket last-error.
export fn zap_socket_connect_host(
    process: *anyopaque,
    host_ptr: [*]const u8,
    host_len: usize,
    port: u16,
    timeout_ms: i64,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    const host = host_ptr[0..host_len];
    // Register the socket-sweep drop-node BEFORE any offload/park (HIGH-1 + the
    // resolve-abandon seam): a kill during Stage 1's park OR Stage 2's race must
    // find the sweep node on the drop-list to reclaim the parked slot/fd.
    context.ensureSocketSweep(socketSweepDestructor);

    if (two_stage_connect_supported) {
        if (productionResolverPool()) |resolver_pool| {
            if (resolver_pool.isLive()) {
                return connectHostTwoStage(context, resolver_pool, host, port, timeout_ms);
            }
        }
    }
    // R4 degrade: no live resolver pool (seeded sim / standalone / spawn-OOM) or
    // a poll-less target → resolve + race together on one I/O offload.
    return connectHostInline(context, host, port, timeout_ms);
}

/// Bind + listen an IPv4 stream socket on `ip0.ip1.ip2.ip3:port` (port 0 →
/// an ephemeral port, discoverable via `zap_socket_local_port`). Returns the
/// listener handle bits on success (recording ownership + the bound port in
/// the domain slot + registering the sweep node), `0` on failure (reason in
/// the process last-error). The S0 minimal listener (for a self-contained
/// loopback exchange); the distinct `Socket.Listener` type + `accept` are
/// S1/S3.
export fn zap_socket_listen(
    process: *anyopaque,
    ip0: u8,
    ip1: u8,
    ip2: u8,
    ip3: u8,
    port: u16,
    backlog: u32,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    const outcome = concurrency.socket_io.listenIp4(.{ ip0, ip1, ip2, ip3 }, port, @intCast(backlog));
    return promoteListener(context, outcome);
}

/// The pre-bind-option-aware listen (`Socket.listen/3`): bind + listen honoring
/// `reuse_address` (`SO_REUSEADDR`) and `reuse_port` (`SO_REUSEPORT`), which the
/// OS only respects when set BEFORE `bind` — so the seam applies them to the
/// fresh socket pre-bind. Otherwise identical to `zap_socket_listen`
/// (ownership recorded, bound port stored, sweep node ensured).
export fn zap_socket_listen_with_options(
    process: *anyopaque,
    ip0: u8,
    ip1: u8,
    ip2: u8,
    ip3: u8,
    port: u16,
    backlog: u32,
    reuse_address: i32,
    reuse_port: i32,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    const outcome = concurrency.socket_io.listenIp4WithOptions(
        .{ ip0, ip1, ip2, ip3 },
        port,
        @intCast(backlog),
        reuse_address != 0,
        reuse_port != 0,
    );
    return promoteListener(context, outcome);
}

/// Promote a just-bound listener fd into the socket domain + the caller's
/// ledger (bound port stored, sweep node ensured), returning the handle bits —
/// the shared tail of `zap_socket_listen`/`zap_socket_listen_with_options`.
/// On the outcome's failure it records the reason in the caller's last-error
/// and returns the invalid handle.
fn promoteListener(context: *concurrency.ProcessContext, outcome: concurrency.socket_io.ListenOutcome) u64 {
    if (outcome.reason != .ok) return socketConnectFailed(context, outcome.reason);
    const handle = runtime_state.socket_domain.open(
        outcome.fd,
        context.selfPid().toBits(),
        outcome.bound_port,
        .plain,
    ) catch {
        concurrency.socket_io.closeFd(outcome.fd);
        return socketConnectFailed(context, .out_of_memory);
    };
    context.socketLedger().append(handle.toBits()) catch {
        if (runtime_state.socket_domain.close(handle)) |closed| closeResolvedSocket(closed);
        return socketConnectFailed(context, .out_of_memory);
    };
    context.ensureSocketSweep(socketSweepDestructor);
    return handle.toBits();
}

/// The local (bound) port of a socket the calling process owns, or `-1`
/// when the handle is not owned / stale (the runtime turns that into a
/// use-after-close panic).
export fn zap_socket_local_port(process: *anyopaque, handle_bits: u64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const port = runtime_state.socket_domain.localPort(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return -1;
    return @intCast(port);
}

/// The calling process's socket last-error reason code (the errno-style slot
/// set by the most recent failed `connect`/`listen`). Read by
/// `lib/socket.zap` in the error arm, immediately after a `0` handle, to
/// build the typed `SocketError`.
export fn zap_socket_last_error(process: *anyopaque) callconv(.c) i32 {
    return contextFromHandle(process).socketLedger().last_error;
}

/// Close a socket the calling process owns: verify ownership, recycle the
/// domain slot (bumping the generation so every outstanding copy of the
/// handle goes stale), remove it from the ledger, and close the fd. Returns
/// `ZapProcStatus.ok`, or `socket_not_owned` when the caller's ledger holds
/// no such handle (a use-after-close or a close of a socket it never owned —
/// the runtime panics). `close` is a leaf syscall that does not meaningfully
/// block for a client socket, so it runs inline (not offloaded).
export fn zap_socket_close(process: *anyopaque, handle_bits: u64) callconv(.c) i32 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return ZapProcStatus.socket_not_owned;
    const closed = runtime_state.socket_domain.close(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return ZapProcStatus.socket_not_owned;
    _ = context.socketLedger().removeOne(handle_bits);
    closeResolvedSocket(closed);
    return ZapProcStatus.ok;
}

/// Whether the calling process owns a LIVE socket named by `handle_bits`
/// (ledger-owned AND generation-valid). The introspection/test surface for
/// the stale-handle discipline. Returns 1 (live), 0 (stale/closed/forged).
export fn zap_socket_is_live(process: *anyopaque, handle_bits: u64) callconv(.c) i32 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return 0;
    return if (runtime_state.socket_domain.isLive(concurrency.SocketHandle.fromBits(handle_bits))) 1 else 0;
}

/// The number of sockets currently open across the whole runtime (the
/// socket tier's leak-exactness observability surface — returns to baseline
/// after every process closes/drains).
export fn zap_socket_live_count() callconv(.c) i64 {
    return @intCast(runtime_state.socket_domain.statistics().live_socket_count);
}

// ---------------------------------------------------------------------------
// Cross-process socket handoff (Phase S3) — the send/reclaim/adopt trio, an
// EXACT mirror of the Blob flight/adopt pair (`zap_blob_flight_retain` /
// `zap_blob_flight_release` / `zap_blob_adopt`) applied to a MOVE-ONLY
// kernel-domain handle. A socket is single-owner: unlike a Blob it is NOT
// refcount-shared, so the transport carries the SUCCESSOR handle bits (minted
// by `beginHandoff`'s in-place generation bump) in an 8-byte flight cell
// rather than sharing a payload by pointer. The exactly-one-owner invariant
// (socket_table.zig module header) holds across every crash window:
//
//   * before send  → the sender's ledger owns it (its teardown sweep closes);
//   * in flight     → the moved envelope owns it (its reclaim hook closes on a
//                     dead-letter or a receiver-teardown mailbox drain);
//   * after adopt   → the receiver's ledger owns it (its teardown sweep closes).
//
// RELINQUISH-BEFORE-ENQUEUE (step 2 below) is load-bearing: it makes the
// sender-ledger and in-flight-envelope windows DISJOINT, so a killed sender's
// sweep can never close a fd the envelope (or the receiver) now owns. The
// whole `zap_socket_handoff_send` sequence is NON-PARKING straight-line code,
// so a kill acts only at teardown (off-quantum) — the sender is never torn
// down mid-handoff.
// ---------------------------------------------------------------------------

/// Leak-exactness reclaim for an in-flight socket handoff whose moved envelope
/// is freed WITHOUT the receiver adopting it — a dead-letter, or (the crash
/// window this closes) a mailbox drained at the receiver's teardown when the
/// receiver died before dequeuing. Recovers the successor handle bits from the
/// 8-byte flight cell, CLOSES the domain slot (the in-flight envelope was the
/// sole owner of the close obligation), closes the fd through the I/O seam, and
/// frees the cell. Any-thread safe (a teardown drain runs on any core; the
/// domain close is MED-2 atomic, `closeFd` and the ledger free are
/// self-synchronizing) — the same discipline as `zap_blob_flight_release`.
fn socketFlightReclaim(payload_pointer: [*]const u8) callconv(.c) void {
    var handle_bits: u64 = 0;
    @memcpy(std.mem.asBytes(&handle_bits), payload_pointer[0..@sizeOf(u64)]);
    if (runtime_state.socket_domain.close(concurrency.SocketHandle.fromBits(handle_bits))) |closed| {
        closeResolvedSocket(closed);
    }
    runtime_state.ledger.free(LedgerBlock.fromBodyPointer(payload_pointer));
}

/// SEND half of the socket handoff, run by the SENDER (`Process.send_move` of a
/// `Socket`/`SocketListener`). NON-PARKING straight-line (atomic w.r.t. the
/// sender's death — a kill acts only at teardown, off-quantum):
///
///   1. GATE against the caller's socket ledger — a move of a socket this
///      process does not own is `socket_not_owned` (the runtime panics; the
///      compile-time move-only check already precludes it at the surface, so
///      this is defense in depth — the only-owner-moves security property).
///   2. RELINQUISH from the ledger BEFORE the enqueue — disjoint ownership
///      windows, so a killed sender's sweep cannot close the fd the envelope
///      (or the receiver) now owns.
///   3. `beginHandoff` — bump the generation in place (the sender's OLD bits go
///      stale everywhere), re-point ownership to the target, set in-flight.
///   4. Allocate an 8-byte flight cell and write the SUCCESSOR bits.
///   5. Ride the moved-envelope transport with `socketFlightReclaim` as the
///      reclaim hook (the receiver-teardown / drain leak-exactness path).
///   6. FAILURE UNDO (dead-letter to a dead/stale pid, or OOM): nothing
///      consumed the flight cell — close the domain slot, close the fd, free
///      the cell. DOC: a socket moved to a DEAD pid is CLOSED by the runtime
///      (the Blob analogue — a moved value with no receiver is reclaimed here).
///
/// Returns `ZapProcStatus.ok` (delivered), `dead_lettered` (target dead/stale —
/// the fd was closed by the undo), `out_of_memory`, or `socket_not_owned`.
export fn zap_socket_handoff_send(
    process: *anyopaque,
    target_pid_bits: u64,
    handle_bits: u64,
) callconv(.c) i32 {
    const context = contextFromHandle(process);
    // (1) Ownership gate [SECURITY: only the owner moves a socket].
    if (!context.socketLedger().contains(handle_bits)) return ZapProcStatus.socket_not_owned;
    // (2) RELINQUISH before enqueue — the disjoint-ownership-windows invariant.
    _ = context.socketLedger().removeOne(handle_bits);
    // (3) Begin the handoff: mint the successor (generation bumped, owner
    // re-pointed to the target, in-flight set).
    const successor = runtime_state.socket_domain.beginHandoff(
        concurrency.SocketHandle.fromBits(handle_bits),
        context.selfPid().toBits(),
        target_pid_bits,
    ) orelse {
        // The ledger vouched for the handle, so a validation failure here is a
        // kernel bug (ledger/domain disagreement) — or the astronomically-rare
        // generation-exhaustion carve OOM. Either way the fd is no longer in any
        // ledger, so it must not leak: close it through the original handle
        // (still live — `beginHandoff` did not mutate on failure).
        if (runtime_state.socket_domain.close(concurrency.SocketHandle.fromBits(handle_bits))) |closed| {
            closeResolvedSocket(closed);
        }
        return ZapProcStatus.out_of_memory;
    };
    // (4) Allocate the 8-byte flight cell and write the SUCCESSOR bits.
    const cell = runtime_state.ledger.allocate(@sizeOf(u64)) catch {
        // No cell: the successor is owned by nobody — close it.
        if (runtime_state.socket_domain.close(successor)) |closed| closeResolvedSocket(closed);
        return ZapProcStatus.out_of_memory;
    };
    const successor_bits = successor.toBits();
    @memcpy(cell.bodyPointer()[0..@sizeOf(u64)], std.mem.asBytes(&successor_bits));
    // (5) Ride the moved-envelope transport as a FLIGHT with the reclaim hook.
    const status = zap_proc_send_flight(
        process,
        target_pid_bits,
        cell.bodyPointer(),
        @sizeOf(u64),
        socketFlightReclaim,
    );
    if (status == ZapProcStatus.ok) return ZapProcStatus.ok;
    // (6) Not delivered — undo: close the slot, close the fd, free the cell.
    if (runtime_state.socket_domain.close(successor)) |closed| closeResolvedSocket(closed);
    runtime_state.ledger.free(cell);
    return status;
}

/// RECEIVE half of the socket handoff, run by the RECEIVER at DELIVERY (the
/// re-parent point, in `decodeReceivedEnvelope`'s socket arm). `payload_pointer`
/// is the 8-byte flight cell the moved envelope carried. Reads the successor
/// bits, COMPLETES the handoff (requires in-flight AND owner == this process —
/// the no-forged-adoption + no-double-adopt gate; a laundered `u64` fails the
/// post-bump generation check), records ownership in this process's ledger, and
/// ENSURES the socket-sweep drop node is registered (REQUIRED — the receiver may
/// never have opened a socket, and without the node its teardown would not drain
/// the ledger and the adopted fd would leak). Frees the flight cell.
///
/// Returns the successor handle bits, or 0 when the ledger append fails (OOM —
/// the socket is then owned by nobody, so it is closed and the cell freed; the
/// runtime panics, the OOM posture). A payload that is NOT a valid in-flight
/// handoff to this process is a protocol violation: the slot is closed if
/// somehow live, the cell freed, and the process panics loudly.
export fn zap_socket_adopt(process: *anyopaque, payload_pointer: [*]const u8) callconv(.c) u64 {
    const context = contextFromHandle(process);
    var successor_bits: u64 = 0;
    @memcpy(std.mem.asBytes(&successor_bits), payload_pointer[0..@sizeOf(u64)]);
    const successor = concurrency.SocketHandle.fromBits(successor_bits);
    // Complete the handoff: in-flight && owner == this process (defense against
    // forged/replayed fragments; the take_flight fragment-clear is the first
    // no-double-adopt guard, this in-flight clear under the lock is the second).
    if (!runtime_state.socket_domain.completeHandoff(successor, context.selfPid().toBits())) {
        if (runtime_state.socket_domain.close(successor)) |closed| closeResolvedSocket(closed);
        runtime_state.ledger.free(LedgerBlock.fromBodyPointer(payload_pointer));
        @panic("zap: adopted a socket that is not an in-flight handoff to this process (protocol violation — a forged or replayed moved fragment)");
    }
    // Register the socket-sweep drop node — REQUIRED even if this process never
    // opened a socket, else its teardown would not drain the ledger below.
    context.ensureSocketSweep(socketSweepDestructor);
    // Record ownership. On OOM the socket is owned by nobody (in-flight already
    // cleared) — close it, free the cell, and report 0 (the runtime panics).
    context.socketLedger().append(successor_bits) catch {
        if (runtime_state.socket_domain.close(successor)) |closed| closeResolvedSocket(closed);
        runtime_state.ledger.free(LedgerBlock.fromBodyPointer(payload_pointer));
        return 0;
    };
    runtime_state.ledger.free(LedgerBlock.fromBodyPointer(payload_pointer));
    return successor_bits;
}

// ---------------------------------------------------------------------------
// The Tier-1 stream op surface (Phase S1). Every BLOCKING leaf offloads onto
// the blocking pool (Decision D — off the process's core), captures the
// process's `pending_kill` atom on-core so the poll-quantum leaf is kill-
// responsive (§6.1), and is ownership-gated against the caller's ledger. The
// socket is resolved to its fd on-core (before the offload); the pool thread
// touches only the fd + the caller's pre-allocated buffer (the parked fiber's
// own memory), never the domain or the ledger.
// ---------------------------------------------------------------------------

/// The next-available `recv` buffer size (`byte_count == 0`): a moderate chunk,
/// deliberately below the 64 KiB String→Blob promotion threshold so stream
/// chunks stay in the ordinary String tier. The exact-read growth floor lives
/// in `socket_io.recv` (`recv_exact_initial_capacity`).
const socket_recv_next_available_capacity: usize = 16384;

/// A `recv`'s blocking request: the per-process recv-arena ALLOCATOR the leaf
/// grows the destination buffer from (the HIGH-4 recv-lifetime fix — captured
/// on-core, so the arena pointer is stable across the offload), the fd, the
/// receive shape (`exact_target > 0` = recv_exact; `0` = next-available), the
/// timeout, and the kill flag. The leaf allocates + grows the buffer off-core
/// into `outcome`; `outcome` is `null` iff the allocation failed (OOM).
const SocketRecvRequest = struct {
    allocator: std.mem.Allocator,
    fd: concurrency.socket_io.Fd,
    exact_target: usize,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    outcome: ?concurrency.socket_io.RecvOutcome,
};

/// A TLS `recv`'s blocking request: the opaque `*TlsSession` (resolved on-core
/// from the domain slot), the per-process recv-arena allocator the DECRYPTED
/// plaintext is COPIED into (never the session's own buffers — UAF-safe), the
/// receive shape, the timeout, and the kill flag. The leaf drives the record
/// decrypt off-core into `outcome`; `outcome` is null iff the arena allocation
/// failed (OOM).
const SocketTlsRecvRequest = struct {
    session: *anyopaque,
    allocator: std.mem.Allocator,
    exact_target: usize,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    outcome: ?concurrency.socket_io.RecvOutcome,
};

fn socketTlsRecvBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketTlsRecvRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.tlsRecv(
        request.session,
        request.allocator,
        request.exact_target,
        socket_recv_next_available_capacity,
        request.timeout_ms,
        request.kill_flag,
    ) catch null;
    return null;
}

/// The `.tls_session` arm of `zap_socket_recv`: offload the record decrypt +
/// arena copy off-core, then publish the CHUNK/CLOSED/FAILED status and the
/// chunk backing exactly like the plain path.
fn socketTlsRecv(
    context: *concurrency.ProcessContext,
    session: *anyopaque,
    byte_count: i64,
    timeout_ms: i64,
    out_chunk_ptr: *?[*]const u8,
) i64 {
    var request = SocketTlsRecvRequest{
        .session = session,
        .allocator = context.socketRecvArena().allocator(),
        .exact_target = if (byte_count > 0) @intCast(byte_count) else 0,
        .timeout_ms = timeout_ms,
        .kill_flag = context.pendingKillFlag(),
        .outcome = null,
    };
    _ = context.blocking(socketTlsRecvBlockingTrampoline, &request);
    if (request.outcome) |outcome| {
        context.socketLedger().last_recv_status = outcome.status;
        out_chunk_ptr.* = if (outcome.bytes_filled == 0) null else outcome.buffer.ptr;
        return @intCast(outcome.bytes_filled);
    }
    context.socketLedger().last_recv_status = @intFromEnum(concurrency.socket_io.Reason.out_of_memory);
    return 0;
}

fn socketRecvBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketRecvRequest = @ptrCast(@alignCast(operation_argument.?));
    // Read DIRECTLY into a buffer grown from the process's private recv arena
    // (no intermediate scratch — HIGH-1 recv-scratch-on-kill is structurally
    // gone: a killed process's partial recv buffer is reclaimed wholesale with
    // the arena at teardown, never leaked). `catch null` surfaces OOM to the
    // on-core caller. Off-core arena access is exclusive here (the owning
    // process is parked `.blocking`; only this pool thread touches its PCB).
    request.outcome = concurrency.socket_io.recv(
        request.allocator,
        request.fd,
        request.exact_target,
        socket_recv_next_available_capacity,
        request.timeout_ms,
        request.kill_flag,
    ) catch null;
    return null;
}

/// Receive into a buffer grown from the calling process's PRIVATE recv arena
/// (the HIGH-4 recv-lifetime fix), offloading the poll-quantum-bounded read
/// off-core (Decision D). `byte_count > 0` accumulates exactly that many bytes
/// (`recv_exact`, allocation growing toward the target only as bytes ARRIVE —
/// MED-3); `byte_count == 0` returns after the first non-empty read (next-
/// available). Records the CHUNK/CLOSED/FAILED status in the caller's ledger
/// (`zap_socket_recv_status`), writes the chunk's backing pointer to
/// `out_chunk_ptr` (null when zero bytes), and returns the byte count deposited
/// (`>= 0`), or `-1` when the caller does not own a live handle (a use-after-
/// close / foreign-handle program bug the runtime turns into a panic). The
/// chunk lives in the process's recv arena — valid until the process's own
/// teardown, and reclaimed wholesale there. NEVER closes the socket — a timeout
/// leaves it usable.
export fn zap_socket_recv(
    process: *anyopaque,
    handle_bits: u64,
    byte_count: i64,
    timeout_ms: i64,
    out_chunk_ptr: *?[*]const u8,
) callconv(.c) i64 {
    const context = contextFromHandle(process);
    out_chunk_ptr.* = null;
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const handle = concurrency.SocketHandle.fromBits(handle_bits);
    // Branch on the socket kind: a TLS session decrypts + arena-copies via the
    // TLS leaf; a plaintext socket takes the raw recv path unchanged.
    const socket_kind = runtime_state.socket_domain.kind(handle) orelse return -1;
    if (socket_kind == .tls_session) {
        const session = runtime_state.socket_domain.tlsState(handle) orelse return -1;
        return socketTlsRecv(context, session, byte_count, timeout_ms, out_chunk_ptr);
    }
    // An accepted TLS server connection still waiting for its handshake has no
    // session to decrypt with, and its raw bytes are the client's handshake:
    // refuse the read without touching the fd (`Tls.handshake` first).
    if (socket_kind == .tls_server_pending) {
        context.socketLedger().last_recv_status = @intFromEnum(concurrency.socket_io.Reason.tls_handshake_pending);
        return 0;
    }
    const fd = runtime_state.socket_domain.fd(handle) orelse return -1;
    var request = SocketRecvRequest{
        // Captured on-core: the arena pointer (`&pcb.socket_recv_arena`) is
        // stable across the offload (the PCB is pinned), and the leaf's
        // off-core access to it is exclusive (this process is parked).
        .allocator = context.socketRecvArena().allocator(),
        .fd = fd,
        .exact_target = if (byte_count > 0) @intCast(byte_count) else 0,
        .timeout_ms = timeout_ms,
        .kill_flag = context.pendingKillFlag(),
        .outcome = null,
    };
    _ = context.blocking(socketRecvBlockingTrampoline, &request);
    if (request.outcome) |outcome| {
        context.socketLedger().last_recv_status = outcome.status;
        out_chunk_ptr.* = if (outcome.bytes_filled == 0) null else outcome.buffer.ptr;
        return @intCast(outcome.bytes_filled);
    }
    // OOM growing the recv buffer off-core: report it as a failed recv (the
    // partial buffer, if any, was freed by `socket_io.recv` on its error path).
    context.socketLedger().last_recv_status = @intFromEnum(concurrency.socket_io.Reason.out_of_memory);
    return 0;
}

/// The status of the caller's most recent `recv` (`0` chunk / `-1` closed /
/// positive `Reason` code failed) — the per-process slot `lib/socket.zap`
/// reads to build the `SocketRecv` union.
export fn zap_socket_recv_status(process: *anyopaque) callconv(.c) i32 {
    return contextFromHandle(process).socketLedger().last_recv_status;
}

/// The CALLING process's private recv-arena pointer (`&pcb.socket_recv_arena`,
/// a `*std.heap.ArenaAllocator`) erased to `*anyopaque` — `null` when no
/// process quantum is running (the driver thread) or the runtime is not
/// initialized. Ambient-lookup companion to `zap_proc_current`, specialized to
/// the recv arena so the Part-2c recv-memory back-edge gate resolves the arena
/// in ONE call rather than a `zap_proc_current` + `socketRecvArena` pair.
///
/// The gate (`src/zir_builder.zig` loopify preheader → the `zap_runtime.Kernel
/// .recvArena*` helpers) calls this ONCE per loop entry: the pointer is
/// loop-invariant because a fiber runs its whole loopified loop as a single
/// process and the PCB is address-pinned for the process's lifetime, so a
/// per-iteration current-process lookup is unnecessary. The Kernel then reads
/// the arena's emptiness and probes loop-carried String pointers against its
/// live buffers (`ArenaAllocator.ownsPtr`) directly off this pointer. Bounded
/// to the concurrency runtime (the recv arena exists gate-ON only); gate-OFF
/// builds never emit a call to it.
export fn zap_socket_current_recv_arena() callconv(.c) ?*anyopaque {
    if (!runtime_initialized) return null;
    const core = concurrency.Scheduler.currentThreadScheduler() orelse return null;
    const context = core.currentProcessContext() orelse return null;
    return @ptrCast(context.socketRecvArena());
}

/// A `send`/`send_some`'s blocking request: the fd, the caller-owned payload,
/// the all-or-error flag, the per-call `timeout_ms`, and the kill flag — the
/// poll-quantum write leaf observes both off-core.
const SocketSendRequest = struct {
    fd: concurrency.socket_io.Fd,
    bytes: []const u8,
    all: bool,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    outcome: concurrency.socket_io.SendOutcome,
};

fn socketSendBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketSendRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = if (request.all)
        concurrency.socket_io.send(request.fd, request.bytes, request.timeout_ms, request.kill_flag)
    else
        concurrency.socket_io.sendSome(request.fd, request.bytes, request.timeout_ms, request.kill_flag);
    return null;
}

/// A TLS `send`'s blocking request: the opaque `*TlsSession`, the caller-owned
/// plaintext payload, the timeout, and the kill flag. The leaf encrypts +
/// double-flushes off-core into `outcome`.
const SocketTlsSendRequest = struct {
    session: *anyopaque,
    bytes: []const u8,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    outcome: concurrency.socket_io.SendOutcome,
};

fn socketTlsSendBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketTlsSendRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.tlsSend(request.session, request.bytes, request.timeout_ms, request.kill_flag);
    return null;
}

/// Send `bytes_ptr[0..bytes_len]`, offloading the poll-quantum-bounded write
/// off-core (Decision D). `all != 0` is all-or-error (`Socket.send`); `all ==
/// 0` is one write (`Socket.send_some`). `timeout_ms` (`0` = no deadline)
/// bounds a stalled write against a peer that never reads (slowloris-on-send,
/// HIGH-2); the process's `pending_kill` (captured on-core) is observed each
/// quantum so the send is kill-responsive. Records the failure reason in the
/// caller's ledger (`zap_socket_last_error`) and returns the byte count
/// committed (`>= 0`), or `-1` when the caller does not own a live handle
/// (panic at the surface). NEVER closes the socket — a timeout leaves it usable.
export fn zap_socket_send(
    process: *anyopaque,
    handle_bits: u64,
    bytes_ptr: [*]const u8,
    bytes_len: usize,
    all: i32,
    timeout_ms: i64,
) callconv(.c) i64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const handle = concurrency.SocketHandle.fromBits(handle_bits);
    // Branch on the socket kind: a TLS session encrypts + double-flushes via the
    // TLS leaf; a plaintext socket takes the raw send path unchanged.
    const socket_kind = runtime_state.socket_domain.kind(handle) orelse return -1;
    if (socket_kind == .tls_session) {
        const session = runtime_state.socket_domain.tlsState(handle) orelse return -1;
        var tls_request = SocketTlsSendRequest{
            .session = session,
            .bytes = bytes_ptr[0..bytes_len],
            .timeout_ms = timeout_ms,
            .kill_flag = context.pendingKillFlag(),
            .outcome = undefined,
        };
        _ = context.blocking(socketTlsSendBlockingTrampoline, &tls_request);
        if (tls_request.outcome.reason != .ok)
            context.socketLedger().last_error = @intFromEnum(tls_request.outcome.reason);
        return @intCast(tls_request.outcome.bytes_sent);
    }
    // An accepted TLS server connection still waiting for its handshake has no
    // session to encrypt with: refuse the write — not one plaintext byte may
    // reach the client before the session exists (`Tls.handshake` first).
    if (socket_kind == .tls_server_pending) {
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.tls_handshake_pending);
        return 0;
    }
    const fd = runtime_state.socket_domain.fd(handle) orelse return -1;
    var request = SocketSendRequest{
        .fd = fd,
        .bytes = bytes_ptr[0..bytes_len],
        .all = all != 0,
        .timeout_ms = timeout_ms,
        .kill_flag = context.pendingKillFlag(),
        .outcome = undefined,
    };
    _ = context.blocking(socketSendBlockingTrampoline, &request);
    if (request.outcome.reason != .ok)
        context.socketLedger().last_error = @intFromEnum(request.outcome.reason);
    return @intCast(request.outcome.bytes_sent);
}

/// Half-close the socket (`Socket.shutdown`): `how` is `0` read / `1` write /
/// `2` both. Runs inline (a fast leaf syscall, not a blocking wait). Returns
/// `0` on success, `-1` when the caller does not own the handle, or a positive
/// `Reason` code on failure. `how` crosses the C ABI as the caller's
/// unnarrowed Zap `i64`; `socket_io.shutdownFd` judges it over the whole
/// domain (any value outside `0..2` is `invalid_argument`). Does NOT recycle
/// the domain slot — the handle stays valid after `shutdown(:write)` for the
/// graceful handshake.
export fn zap_socket_shutdown(process: *anyopaque, handle_bits: u64, how: i64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const fd = runtime_state.socket_domain.fd(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return -1;
    const reason = concurrency.socket_io.shutdownFd(fd, how);
    if (reason != .ok) return @intFromEnum(reason);
    return 0;
}

// ---------------------------------------------------------------------------
// TLS client surface (Phase S4 Jobs 2+3) — the handshake over an already-owned
// fd, offloaded onto the blocking pool (Decision D) like connect/recv/send.
// The whole synchronous `Client.init` (which drives verification MANDATORY over
// the poll-quantum adapter) runs as ONE blocking-pool job bounded by a SINGLE
// absolute deadline + the process's `kill_flag`, so a slowloris handshake times
// out and stays killable (§8 DoS). On success the domain binds the opaque
// session to the handle (fresh-connect → `attachTls`, no gen bump; STARTTLS →
// `upgradeToTls`, gen-bump-consume). On failure the session is scrubbed + freed
// on the pool thread and the caller keeps its (still plaintext) fd.
// ---------------------------------------------------------------------------

/// A TLS handshake's blocking request: the raw fd, the TYPED reference
/// identity (DNS name or IP literal — P0-16), the optional custom-anchor PEM
/// (null = the OS system trust store), the single absolute-deadline budget,
/// and the captured kill flag. The pool thread allocates + populates the
/// session box off-core and PARKS it in the process's teardown-visible
/// `established_session_slot` (`socketPendingTlsSessionSlot`), or records the
/// failure `reason`.
const SocketTlsHandshakeRequest = struct {
    fd: concurrency.socket_io.Fd,
    identity: concurrency.socket_io.TlsIdentity,
    anchors_pem: ?[]const u8,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    // ⚠ Verification-disabled (testing-only) when true — set ONLY by the
    // separate `zap_socket_tls_handshake_insecure` export; the verified
    // connect/upgrade exports leave it `false`.
    insecure: bool,
    /// The process's in-flight-handshake session slot (captured on-core):
    /// the established session's custody from the pool thread's last act
    /// until the continuation binds it (`takeEstablishedSession`).
    established_session_slot: *?*anyopaque,
    reason: concurrency.socket_io.Reason,
};

fn socketTlsHandshakeBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketTlsHandshakeRequest = @ptrCast(@alignCast(operation_argument.?));
    // Allocate the heap-stable session box over the fd (page allocator — the
    // kernel-memory convention), then run the WHOLE verification handshake.
    const session = concurrency.socket_io.tlsSessionCreate(request.fd, request.timeout_ms, request.kill_flag) orelse {
        request.reason = .out_of_memory;
        return null;
    };
    const reason = concurrency.socket_io.tlsHandshake(session, request.identity, request.anchors_pem, request.timeout_ms, request.kill_flag, request.insecure);
    if (reason != .ok) {
        // Handshake failed (bad cert, timeout, kill, protocol error): scrub +
        // free the session here (no key residue). The fd is untouched — it is
        // still owned by the caller's plaintext handle, which stays valid.
        concurrency.socket_io.tlsFreeSession(session);
        request.reason = reason;
        return null;
    }
    request.reason = .ok;
    // The pool thread's FINAL act before re-attach: park the established
    // session where the process's teardown sees it, so a kill that skips the
    // continuation still frees it (the socket sweep).
    request.established_session_slot.* = session;
    return null;
}

/// Take the session an offloaded handshake parked in the process's
/// teardown-visible slot (`socketPendingTlsSessionSlot`), clearing the slot:
/// from here the continuation owns it and binds it to its socket (or frees it
/// on an invariant breach) in straight-line on-core code, with no yield in
/// between, so no kill can find it in neither place. Called only after a
/// successful handshake, which always parks one.
fn takeEstablishedSession(established_session_slot: *?*anyopaque) *anyopaque {
    const session = established_session_slot.*.?;
    established_session_slot.* = null;
    return session;
}

/// Run the offloaded verification handshake over the fd of the owned handle,
/// storing the outcome in `request`. Shared by the fresh-connect (`attachTls`)
/// and STARTTLS (`upgradeToTls`) exports. Returns the resolved fd or null on a
/// stale/foreign handle (the caller turns that into `-1`/`0`).
fn runTlsHandshake(
    context: *concurrency.ProcessContext,
    handle: concurrency.SocketHandle,
    identity: concurrency.socket_io.TlsIdentity,
    anchors_pem: ?[]const u8,
    timeout_ms: i64,
    insecure: bool,
    request: *SocketTlsHandshakeRequest,
) bool {
    const fd = runtime_state.socket_domain.fd(handle) orelse return false;
    request.* = .{
        .fd = fd,
        .identity = identity,
        .anchors_pem = anchors_pem,
        .timeout_ms = timeout_ms,
        // Captured on-core so the poll-quantum handshake stays kill-responsive.
        .kill_flag = context.pendingKillFlag(),
        .insecure = insecure,
        .established_session_slot = context.socketPendingTlsSessionSlot(),
        .reason = .ok,
    };
    _ = context.blocking(socketTlsHandshakeBlockingTrampoline, request);
    // The handshake was the deepest call this process makes, and its frames
    // hold key-derived values: discard them now that it has returned, on
    // success and failure alike, rather than leave them resident for the
    // connection's whole life. An established session stays in the
    // teardown-visible slot across this yield.
    context.discardDeadStack();
    return true;
}

/// Establish TLS over an OWNED plaintext socket (the `Tls.connect` fresh-connect
/// path): run the verification handshake off-core, and on success BIND the
/// session to the SAME handle (`attachTls`, no generation bump — the handle was
/// never used for plaintext I/O). Returns `0` on success (the handle is now a
/// TLS socket, same bits), a positive `Reason` code on handshake failure (also
/// recorded in the process last-error), or `-1` when the caller does not own a
/// live handle (a use-after-close / foreign-handle bug → panic at the surface).
///
/// The reference identity is the TYPED wire form (P0-16): `identity_kind`
/// `0` = DNS (`identity_payload` is the name), `1` = IPv4 (4 payload bytes),
/// `2` = IPv6 (16 payload bytes). An unknown tag or wrong-length IP payload
/// is `invalid_argument` — never a guessed identity. `anchors_*` carries the
/// caller's custom-anchor PEM (empty = the OS system trust store); custom
/// anchors never broaden system trust.
export fn zap_socket_tls_handshake(
    process: *anyopaque,
    handle_bits: u64,
    identity_kind: u8,
    identity_payload_ptr: [*]const u8,
    identity_payload_len: usize,
    anchors_ptr: [*]const u8,
    anchors_len: usize,
    timeout_ms: i64,
) callconv(.c) i32 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const identity = concurrency.socket_io.tlsIdentityFromWire(identity_kind, identity_payload_ptr[0..identity_payload_len]) orelse {
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.invalid_argument);
        return @intFromEnum(concurrency.socket_io.Reason.invalid_argument);
    };
    const anchors_pem: ?[]const u8 = if (anchors_len == 0) null else anchors_ptr[0..anchors_len];
    return tlsHandshakeBind(process, handle_bits, identity, anchors_pem, timeout_ms, false);
}

/// ⚠ The INSECURE (verification-disabled, testing-only) twin of
/// `zap_socket_tls_handshake`: identical control flow but runs the handshake
/// with BOTH hostname and CA verification OFF (`insecure = true`), producing an
/// UNAUTHENTICATED tunnel a MITM can impersonate. A SEPARATE export precisely so
/// the default verified path shares no code with it and cannot be weakened; it
/// is reached only through the loudly-named `Tls.connect_host_insecure` surface.
export fn zap_socket_tls_handshake_insecure(
    process: *anyopaque,
    handle_bits: u64,
    host_ptr: [*]const u8,
    host_len: usize,
    timeout_ms: i64,
) callconv(.c) i32 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    // The host is only a label here (verification is OFF) — the insecure
    // branch inside `tlsHandshake` ignores the identity entirely.
    return tlsHandshakeBind(process, handle_bits, .{ .dns = host_ptr[0..host_len] }, null, timeout_ms, true);
}

/// The shared body of the fresh-connect handshake exports: run the offloaded
/// handshake (verified when `insecure == false`, verification-disabled when
/// `true`) and, on success, bind the session to the SAME handle (`attachTls`,
/// no generation bump). Returns `0` on success, a positive `Reason` on failure,
/// or `-1` on a foreign/stale handle. The ledger membership was validated by
/// the caller. A socket that already carries TLS state (a session, a listener
/// config, a pending server connection) is refused with `invalid_argument`
/// BEFORE any handshake byte is written over its fd — TLS state binds once,
/// onto a plaintext socket (socket_table.zig module doc).
fn tlsHandshakeBind(
    process: *anyopaque,
    handle_bits: u64,
    identity: concurrency.socket_io.TlsIdentity,
    anchors_pem: ?[]const u8,
    timeout_ms: i64,
    insecure: bool,
) i32 {
    const context = contextFromHandle(process);
    const handle = concurrency.SocketHandle.fromBits(handle_bits);
    if (runtime_state.socket_domain.kind(handle) != .plain) {
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.invalid_argument);
        return @intFromEnum(concurrency.socket_io.Reason.invalid_argument);
    }
    var request: SocketTlsHandshakeRequest = undefined;
    if (!runTlsHandshake(context, handle, identity, anchors_pem, timeout_ms, insecure, &request)) return -1;
    if (request.reason != .ok) {
        context.socketLedger().last_error = @intFromEnum(request.reason);
        return @intFromEnum(request.reason);
    }
    const session = takeEstablishedSession(request.established_session_slot);
    // Bind the session to the handle. Ownership was validated on-core and this
    // path does not park between, so a failure would be a kernel invariant
    // breach — free the orphaned session (the fd stays with the plaintext
    // handle) and surface it rather than leak.
    if (!runtime_state.socket_domain.attachTls(handle, context.selfPid().toBits(), session)) {
        concurrency.socket_io.tlsFreeSession(session);
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.other);
        return @intFromEnum(concurrency.socket_io.Reason.other);
    }
    return 0;
}

/// Upgrade an OWNED plaintext socket to TLS in place (STARTTLS — the
/// `Tls.upgrade` path): run the verification handshake off-core, and on success
/// CONSUME the plaintext handle via `upgradeToTls` (gen-bump — the old handle
/// goes stale everywhere, so no accidental plaintext I/O over the now-encrypted
/// socket) and re-record the SUCCESSOR in the ledger. Returns the successor
/// handle bits (never `0`) on success, or `0` on failure with the reason in the
/// process last-error; returns the invalid handle (`0`) likewise when the
/// caller does not own the handle. The fd is preserved across the upgrade.
/// The identity wire form is identical to `zap_socket_tls_handshake`. Only a
/// PLAINTEXT socket upgrades: one that already carries TLS state (an
/// established session, a listener's config, a pending server connection) is
/// refused with `invalid_argument` before any handshake byte, so its state is
/// never overwritten (and a pending connection's config reference never
/// leaked).
export fn zap_socket_tls_upgrade(
    process: *anyopaque,
    handle_bits: u64,
    identity_kind: u8,
    identity_payload_ptr: [*]const u8,
    identity_payload_len: usize,
    anchors_ptr: [*]const u8,
    anchors_len: usize,
    timeout_ms: i64,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return socketConnectFailed(context, .invalid_argument);
    const handle = concurrency.SocketHandle.fromBits(handle_bits);
    if (runtime_state.socket_domain.kind(handle) != .plain) return socketConnectFailed(context, .invalid_argument);
    const identity = concurrency.socket_io.tlsIdentityFromWire(identity_kind, identity_payload_ptr[0..identity_payload_len]) orelse
        return socketConnectFailed(context, .invalid_argument);
    const anchors_pem: ?[]const u8 = if (anchors_len == 0) null else anchors_ptr[0..anchors_len];
    var request: SocketTlsHandshakeRequest = undefined;
    if (!runTlsHandshake(context, handle, identity, anchors_pem, timeout_ms, false, &request))
        return socketConnectFailed(context, .invalid_argument);
    if (request.reason != .ok) return socketConnectFailed(context, request.reason);
    const session = takeEstablishedSession(request.established_session_slot);
    // Consume the plaintext handle → TLS successor (same slot/fd, gen bumped).
    const successor = runtime_state.socket_domain.upgradeToTls(handle, context.selfPid().toBits(), session) orelse {
        concurrency.socket_io.tlsFreeSession(session);
        return socketConnectFailed(context, .other);
    };
    // Re-home the ledger: the old handle is consumed, the successor owns the
    // fd + session now. On OOM the successor is owned by nobody — close it
    // (which frees the session) and report failure.
    _ = context.socketLedger().removeOne(handle_bits);
    context.socketLedger().append(successor.toBits()) catch {
        if (runtime_state.socket_domain.close(successor)) |closed| closeResolvedSocket(closed);
        return socketConnectFailed(context, .out_of_memory);
    };
    return successor.toBits();
}

// ---------------------------------------------------------------------------
// TLS SERVER surface (Phase S5) — `Tls.listen` / `Tls.transport_accept` /
// `Tls.handshake` / `Tls.upgrade_server`.
//
// A listener holds one reference to a shared `*TlsServerConfig` (its cert
// chain + private key + ALPN list, parsed ONCE at listen). Accepting and
// handshaking are SEPARATE steps, so the process that accepts never waits on
// a client's handshake (Erlang's `ssl:transport_accept`/`ssl:handshake`
// split, which Ranch's TLS transport uses for the same reason):
//
//   * `zap_socket_tls_transport_accept` accepts a plaintext connection
//     (reusing `socketAcceptImpl`), gives it its own reference to the
//     listener's config and the ABSOLUTE deadline its handshake must meet,
//     and returns it as a `.tls_server_pending` socket, which refuses recv
//     and send;
//   * `zap_socket_tls_server_handshake`, run by whichever process owns the
//     connection by then (its handler, after a `send_move`), runs the server
//     handshake off-core under that deadline and the SAME kill discipline as
//     the client, then swaps the config reference for the established
//     `.server` session in place (`completeServerHandshake`, no gen bump — a
//     pending socket never did I/O) and releases the reference.
//
// Closing a listener while connections it accepted are pending, or mid-
// handshake on a blocking-pool thread, drops only the listener's reference:
// each pending connection's own reference keeps the config alive until its
// handshake ends, and the last release scrubs the key. Mirrors the client
// bridge with the roles swapped.
// ---------------------------------------------------------------------------

/// A server handshake's blocking request: the raw fd, the erased
/// `*TlsServerConfig` (cert chain + private key + ALPN) — the reference the
/// requester's PENDING socket slot holds for the whole offload (an accepted
/// connection's, or a server STARTTLS's one-shot config), so a kill that skips
/// the continuation still releases it with the socket — the ABSOLUTE deadline
/// (monotonic ms, `0` = none) the
/// whole handshake must finish by, and the captured kill flag. The pool thread
/// allocates + populates the session box off-core and PARKS it in the
/// process's teardown-visible `established_session_slot`, or records the
/// failure `reason`.
const SocketTlsServerHandshakeRequest = struct {
    fd: concurrency.socket_io.Fd,
    config: *anyopaque,
    deadline_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    /// The process's in-flight-handshake session slot (captured on-core):
    /// the established session's custody from the pool thread's last act
    /// until the continuation binds it (`takeEstablishedSession`).
    established_session_slot: *?*anyopaque,
    reason: concurrency.socket_io.Reason,
};

fn socketTlsServerHandshakeBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketTlsServerHandshakeRequest = @ptrCast(@alignCast(operation_argument.?));
    // Allocate the heap-stable session box over the accepted fd (its adapter's
    // deadline is set by the handshake below), then run the WHOLE server
    // handshake with the config's cert chain + private key.
    const session = concurrency.socket_io.tlsSessionCreate(request.fd, 0, request.kill_flag) orelse {
        request.reason = .out_of_memory;
        return null;
    };
    const reason = concurrency.socket_io.tlsServerHandshake(session, request.config, request.deadline_ms, request.kill_flag);
    if (reason != .ok) {
        // Handshake failed (bad ClientHello, timeout, kill, no usable cert):
        // scrub + free the session here (no key residue). The fd is untouched —
        // still owned by the accepted handle, closed by the caller on this path.
        concurrency.socket_io.tlsFreeSession(session);
        request.reason = reason;
        return null;
    }
    request.reason = .ok;
    // The pool thread's FINAL act before re-attach: park the established
    // session where the process's teardown sees it (the socket sweep frees it
    // if a kill skips the continuation).
    request.established_session_slot.* = session;
    return null;
}

/// Establish a TLS SERVER listener (`Tls.listen`): parse the certificate chain
/// + private key + ALPN list up front into a config holding ONE reference (a
/// bad cert/key → `tls_config_invalid` BEFORE any fd is bound), then bind +
/// listen exactly like `zap_socket_listen`, then hand that reference to the
/// listener slot (`attachServerConfig`, no gen bump — the fd becomes a
/// `.tls_listener`). Returns the listener handle bits on success (a live
/// handle is never `0`), or `0` on failure with the reason in the process
/// last-error. Closing the listener (or its owner's death) releases the
/// listener's reference through the shared close funnel; connections it
/// accepted that are still pending keep the config alive with their own.
export fn zap_socket_tls_listen(
    process: *anyopaque,
    ip0: u8,
    ip1: u8,
    ip2: u8,
    ip3: u8,
    port: u16,
    backlog: u32,
    cert_ptr: [*]const u8,
    cert_len: usize,
    key_ptr: [*]const u8,
    key_len: usize,
    alpn_ptr: [*]const u8,
    alpn_len: usize,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    // The key is parsed ON-CORE, on this process's stack, and the parse leaves
    // copies of it in frames that are dead once it returns: discard them on
    // every exit. Each exit has already put the config where teardown finds
    // it (attached to the ledgered listener) or released it, so a kill at
    // this yield leaks nothing.
    defer context.discardDeadStack();
    // Parse + own the config FIRST, so a bad cert/key fails at listen time with
    // no fd allocated.
    const config_outcome = concurrency.socket_io.tlsServerConfigCreate(
        cert_ptr[0..cert_len],
        key_ptr[0..key_len],
        alpn_ptr[0..alpn_len],
    );
    if (config_outcome.reason != .ok) return socketConnectFailed(context, config_outcome.reason);
    const config = config_outcome.config.?;

    const outcome = concurrency.socket_io.listenIp4(.{ ip0, ip1, ip2, ip3 }, port, @intCast(backlog));
    if (outcome.reason != .ok) {
        concurrency.socket_io.tlsServerConfigRelease(config);
        return socketConnectFailed(context, outcome.reason);
    }
    const handle = runtime_state.socket_domain.open(
        outcome.fd,
        context.selfPid().toBits(),
        outcome.bound_port,
        .plain,
    ) catch {
        concurrency.socket_io.closeFd(outcome.fd);
        concurrency.socket_io.tlsServerConfigRelease(config);
        return socketConnectFailed(context, .out_of_memory);
    };
    context.socketLedger().append(handle.toBits()) catch {
        // The config is not yet attached (slot is `.plain`), so `close` will NOT
        // release it — release it explicitly alongside closing the fd.
        if (runtime_state.socket_domain.close(handle)) |closed| closeResolvedSocket(closed);
        concurrency.socket_io.tlsServerConfigRelease(config);
        return socketConnectFailed(context, .out_of_memory);
    };
    context.ensureSocketSweep(socketSweepDestructor);
    // Bind the config → the listener is now a `.tls_listener`; every close path
    // now releases its reference. Ownership was validated on-core and nothing
    // parks between open and here, so a failure is a kernel invariant breach:
    // release the (un-attached) config, close the fd, drop the ledger entry,
    // surface it.
    if (!runtime_state.socket_domain.attachServerConfig(handle, context.selfPid().toBits(), config)) {
        concurrency.socket_io.tlsServerConfigRelease(config);
        if (runtime_state.socket_domain.close(handle)) |closed| closeResolvedSocket(closed);
        _ = context.socketLedger().removeOne(handle.toBits());
        return socketConnectFailed(context, .other);
    }
    return handle.toBits();
}

/// Accept the next connection on a TLS listener WITHOUT running its handshake
/// (`Tls.transport_accept`). The plaintext accept is `socketAcceptImpl`'s
/// (bounded by `accept_timeout_ms`, kill-responsive, crash-safe fd lifetime);
/// the accepted socket then takes ITS OWN reference to the listener's
/// `*TlsServerConfig` and the ABSOLUTE deadline `handshake_timeout_ms` after
/// the accept (`0` = none), becoming a `.tls_server_pending` socket
/// (`attachServerPending`, no gen bump) that refuses recv/send until
/// `zap_socket_tls_server_handshake` completes it — in this process or, after a
/// `send_move`, in another. Returns the accepted handle bits (a live handle is
/// never `0`), or `0` with the reason in the process last-error: the accept's
/// own failure (`timed_out` on a quiet poll, a transport error), or
/// `tls_config_invalid` for a listener that is not a TLS listener; a listener
/// this process does not own records `other`, which `Tls.transport_accept`
/// reports as `:unknown` (gate-OFF, `SocketRuntime.tls_transport_accept`
/// panics on it instead, as gate-OFF `Socket.accept` does). A zero or negative
/// `handshake_timeout_ms` means no handshake deadline. The accept reads no byte from
/// the client, so a slow or silent client can never hold the caller.
export fn zap_socket_tls_transport_accept(
    process: *anyopaque,
    listener_bits: u64,
    accept_timeout_ms: i64,
    handshake_timeout_ms: i64,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(listener_bits)) {
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.other);
        return concurrency.SocketHandle.invalid.toBits();
    }
    const listener_handle = concurrency.SocketHandle.fromBits(listener_bits);
    if (runtime_state.socket_domain.kind(listener_handle) != .tls_listener)
        return socketConnectFailed(context, .tls_config_invalid);

    // The plaintext accept (reused verbatim): opens the accepted fd as a `.plain`
    // handle owned by this process, appended to its ledger. Failure (timeout or
    // error) already recorded the reason.
    const accepted_bits = socketAcceptImpl(process, listener_bits, accept_timeout_ms);
    if (accepted_bits == concurrency.SocketHandle.invalid.toBits()) return accepted_bits;
    // The handshake budget starts now, at the accept — not when some process
    // later gets around to running the handshake.
    const handshake_deadline_ms = concurrency.socket_io.absoluteDeadline(handshake_timeout_ms);

    // The listener is this process's own and the process was parked in the
    // accept, so nothing closed it meanwhile: it still holds its reference, and
    // the accepted connection takes one of its own from it. Every step from
    // here is non-parking straight-line code, so a kill cannot land in between.
    const accepted_handle = concurrency.SocketHandle.fromBits(accepted_bits);
    const config = runtime_state.socket_domain.tlsState(listener_handle) orelse {
        if (runtime_state.socket_domain.close(accepted_handle)) |closed| closeResolvedSocket(closed);
        _ = context.socketLedger().removeOne(accepted_bits);
        return socketConnectFailed(context, .other);
    };
    concurrency.socket_io.tlsServerConfigRetain(config);
    if (!runtime_state.socket_domain.attachServerPending(accepted_handle, context.selfPid().toBits(), config, handshake_deadline_ms)) {
        // A just-accepted handle this process owns refusing the attach is a
        // kernel invariant breach: drop the new reference, close the socket.
        concurrency.socket_io.tlsServerConfigRelease(config);
        if (runtime_state.socket_domain.close(accepted_handle)) |closed| closeResolvedSocket(closed);
        _ = context.socketLedger().removeOne(accepted_bits);
        return socketConnectFailed(context, .other);
    }
    return accepted_bits;
}

/// How a pending connection's offloaded server handshake ended
/// (`runPendingServerHandshake`).
const PendingServerHandshake = union(enum) {
    /// The handshake succeeded: the established session, taken from the
    /// teardown-visible custody slot, for the caller to bind.
    established: *anyopaque,
    /// The handshake failed: the session was scrubbed and freed on the pool
    /// thread, and the socket stays pending, still holding its reference, for
    /// the caller to close.
    failed: concurrency.socket_io.Reason,
};

/// Run the server handshake of a PENDING connection this process owns,
/// off-core over its `fd`: its slot's own `config` reference (which keeps the
/// config alive across the offload, however its listener fares meanwhile),
/// the absolute `deadline_ms` the slot carries, and this process's kill flag.
/// Only this process can close the socket and it is parked in the handshake,
/// so a kill is deferred until the offload returns and then tears the process
/// down without the caller's continuation: the sweep then releases the slot's
/// reference with the socket and frees a session the pool thread parked.
fn runPendingServerHandshake(
    context: *concurrency.ProcessContext,
    fd: concurrency.socket_io.Fd,
    config: *anyopaque,
    deadline_ms: i64,
) PendingServerHandshake {
    var request = SocketTlsServerHandshakeRequest{
        .fd = fd,
        .config = config,
        .deadline_ms = deadline_ms,
        // Captured on-core so the poll-quantum handshake stays kill-responsive.
        .kill_flag = context.pendingKillFlag(),
        .established_session_slot = context.socketPendingTlsSessionSlot(),
        .reason = .ok,
    };
    _ = context.blocking(socketTlsServerHandshakeBlockingTrampoline, &request);
    // `tls.Server.init`'s ~544 KiB of probed frames, with whatever
    // std.crypto's signing left in them, are dead stack now: discard them,
    // on success and failure alike, rather than keep them resident for the
    // connection's whole life. An established session stays in the
    // teardown-visible slot across this yield, and the socket's slot still
    // holds the configuration reference.
    context.discardDeadStack();
    if (request.reason != .ok) return .{ .failed = request.reason };
    return .{ .established = takeEstablishedSession(request.established_session_slot) };
}

/// Complete a PENDING TLS server connection's handshake (`Tls.handshake`), in
/// whichever process owns it now: run the server handshake off-core with the
/// connection's own config reference, under its own absolute deadline (fixed at
/// the accept) and this process's kill flag (`runPendingServerHandshake`); on
/// success swap the config reference for the established `.server` session in
/// place (`completeServerHandshake`, no gen bump — the SAME handle now names a
/// TLS session) and release the reference. Returns `0` on success, a positive
/// `Reason` on failure (also recorded in the process last-error), or `-1` when
/// the caller does not own the handle (the runtime panics). A socket that is not
/// pending is refused with `invalid_argument` before anything runs. On failure
/// the socket stays pending, still holding its reference, for the caller to
/// close (`Tls.handshake` does): the close funnel releases the reference, so a
/// failed or timed-out handshake leaks neither the fd nor the key.
export fn zap_socket_tls_server_handshake(process: *anyopaque, handle_bits: u64) callconv(.c) i32 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const handle = concurrency.SocketHandle.fromBits(handle_bits);
    if (runtime_state.socket_domain.kind(handle) != .tls_server_pending) {
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.invalid_argument);
        return @intFromEnum(concurrency.socket_io.Reason.invalid_argument);
    }
    const config = runtime_state.socket_domain.tlsState(handle) orelse return -1;
    const handshake_deadline_ms = runtime_state.socket_domain.handshakeDeadline(handle) orelse return -1;
    const fd = runtime_state.socket_domain.fd(handle) orelse return -1;
    const session = switch (runPendingServerHandshake(context, fd, config, handshake_deadline_ms)) {
        .established => |established_session| established_session,
        .failed => |reason| {
            context.socketLedger().last_error = @intFromEnum(reason);
            return @intFromEnum(reason);
        },
    };
    const released_config = runtime_state.socket_domain.completeServerHandshake(handle, context.selfPid().toBits(), session) orelse {
        // An owned pending socket refusing completion is a kernel invariant
        // breach (only this process could have changed it, and it was parked):
        // free the session; the socket stays pending for the caller's close.
        concurrency.socket_io.tlsFreeSession(session);
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.other);
        return @intFromEnum(concurrency.socket_io.Reason.other);
    };
    concurrency.socket_io.tlsServerConfigRelease(released_config);
    return 0;
}

/// The number of TLS server configurations alive in the runtime (each holds a
/// private key) — `Tls.server_config_live_count`, the private-key leak oracle:
/// it returns to its baseline once every TLS listener has closed and every
/// connection one accepted has completed its handshake or closed.
export fn zap_socket_tls_server_config_live_count() callconv(.c) i64 {
    return concurrency.socket_io.tlsServerConfigLiveCount();
}

/// Upgrade an OWNED plaintext socket to a TLS SERVER session in place (server
/// STARTTLS — `Tls.upgrade_server`): parse a one-shot `*TlsServerConfig` from the
/// supplied cert/key/ALPN, make the socket PENDING with that config's only
/// reference and the absolute deadline `timeout_ms` from now
/// (`attachServerPending`, no gen bump), run the server handshake off-core
/// (`runPendingServerHandshake`), and on success CONSUME the pending handle via
/// `completeServerUpgrade` (gen-bump — the handle that named the plaintext
/// socket goes stale everywhere, so no accidental plaintext I/O over the
/// now-encrypted socket), release the reference, and re-record the SUCCESSOR in
/// the ledger. Binding the reference to the slot BEFORE the offload is what
/// keeps the private key from leaking: a kill during the handshake is deferred
/// until the offload returns and then tears the process down without this
/// continuation, and the teardown sweep releases the reference with the
/// socket; on the normal path it is released the moment the handshake ends
/// (the session keeps only the ephemeral/derived secrets). Only a PLAINTEXT
/// socket upgrades: one that already carries TLS state (a session, a listener
/// config, a pending server connection) is refused with `invalid_argument`
/// before any config is parsed, so its state is never overwritten. Returns the
/// successor handle bits (never `0`) on success, or `0` on failure with the
/// reason in the process last-error; after a failed handshake the socket stays
/// pending, holding the reference, for the caller to close (`Tls.upgrade_server`
/// does), which releases it. The fd is preserved.
export fn zap_socket_tls_server_upgrade(
    process: *anyopaque,
    handle_bits: u64,
    cert_ptr: [*]const u8,
    cert_len: usize,
    key_ptr: [*]const u8,
    key_len: usize,
    alpn_ptr: [*]const u8,
    alpn_len: usize,
    timeout_ms: i64,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return socketConnectFailed(context, .invalid_argument);
    const handle = concurrency.SocketHandle.fromBits(handle_bits);
    if (runtime_state.socket_domain.kind(handle) != .plain) return socketConnectFailed(context, .invalid_argument);
    const fd = runtime_state.socket_domain.fd(handle) orelse return socketConnectFailed(context, .invalid_argument);
    // The key is parsed ON-CORE, on this process's stack: whenever no
    // handshake follows to discard the dead stack (`runPendingServerHandshake`
    // does), discard it here before returning, so the parse's copies of the
    // key do not outlive the call.
    const config_outcome = concurrency.socket_io.tlsServerConfigCreate(
        cert_ptr[0..cert_len],
        key_ptr[0..key_len],
        alpn_ptr[0..alpn_len],
    );
    if (config_outcome.reason != .ok) {
        context.discardDeadStack();
        return socketConnectFailed(context, config_outcome.reason);
    }
    const config = config_outcome.config.?;
    // The handshake budget starts now, and from here every close path owns
    // the reference together with the socket.
    const handshake_deadline_ms = concurrency.socket_io.absoluteDeadline(timeout_ms);
    if (!runtime_state.socket_domain.attachServerPending(handle, context.selfPid().toBits(), config, handshake_deadline_ms)) {
        // An owned plaintext socket refusing the attach is a kernel invariant
        // breach (nothing parked since the kind check): drop the reference.
        concurrency.socket_io.tlsServerConfigRelease(config);
        context.discardDeadStack();
        return socketConnectFailed(context, .other);
    }
    const session = switch (runPendingServerHandshake(context, fd, config, handshake_deadline_ms)) {
        .established => |established_session| established_session,
        .failed => |reason| return socketConnectFailed(context, reason),
    };

    // Consume the pending handle → TLS successor (same slot/fd, gen bumped).
    const completed = runtime_state.socket_domain.completeServerUpgrade(handle, context.selfPid().toBits(), session) orelse {
        // An owned pending socket refusing completion is a kernel invariant
        // breach, or the retire-edge carve failed: free the session; the
        // socket stays pending for the caller's close.
        concurrency.socket_io.tlsFreeSession(session);
        return socketConnectFailed(context, .other);
    };
    concurrency.socket_io.tlsServerConfigRelease(completed.released_server_config);
    _ = context.socketLedger().removeOne(handle_bits);
    context.socketLedger().append(completed.successor.toBits()) catch {
        if (runtime_state.socket_domain.close(completed.successor)) |closed| closeResolvedSocket(closed);
        return socketConnectFailed(context, .out_of_memory);
    };
    return completed.successor.toBits();
}

/// Apply a curated socket option (`option_code` → `socket_io.SocketOption`) to
/// a socket the caller owns via `setsockopt` (`Socket.set_options`). Runs INLINE
/// — a `setsockopt` on an owned fd is a synchronous non-blocking syscall, so no
/// blocking-pool offload is needed (unlike connect/recv/send). Ownership-gated
/// against the caller's ledger exactly like `shutdown`/`endpoint`. Returns `0`
/// on success, a positive `Reason` code on a syscall failure (e.g. an
/// unsupported option → `invalid_argument`), or `-1` when the caller does not
/// own the handle — which `lib/socket.zap` turns into a typed `SocketError`
/// (NOT a panic: configuring a stale handle is a recoverable caller error).
/// `option_code` crosses the C ABI as the caller's unnarrowed Zap `i64`;
/// `socket_io.optionFromCode` judges it over the whole domain (any code that
/// names no option is `invalid_argument`).
export fn zap_socket_set_option(process: *anyopaque, handle_bits: u64, option_code: i64, value: i64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const fd = runtime_state.socket_domain.fd(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return -1;
    const option = concurrency.socket_io.optionFromCode(option_code) orelse
        return @intFromEnum(concurrency.socket_io.Reason.invalid_argument);
    const reason = concurrency.socket_io.setOption(fd, option, value);
    if (reason != .ok) return @intFromEnum(reason);
    return 0;
}

/// Read back a curated socket option from a socket the caller owns via
/// `getsockopt` — the runtime side of the read-back proof (`Socket.get_option`).
/// Returns the decoded option value on success (the int for the int/bool
/// options; milliseconds for `linger`), or `-1` when the caller does not own
/// the handle, the option code is out of range, or the `getsockopt` failed.
/// Ownership-gated; inline (a fast leaf syscall). `option_code` crosses the C
/// ABI as the caller's unnarrowed Zap `i64`, judged by
/// `socket_io.optionFromCode` over the whole domain.
export fn zap_socket_get_option(process: *anyopaque, handle_bits: u64, option_code: i64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const fd = runtime_state.socket_domain.fd(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return -1;
    const option = concurrency.socket_io.optionFromCode(option_code) orelse return -1;
    const outcome = concurrency.socket_io.getOption(fd, option);
    if (outcome.reason != .ok) return -1;
    return outcome.value;
}

/// An `accept`'s blocking request.
const SocketAcceptRequest = struct {
    fd: concurrency.socket_io.Fd,
    kill_flag: ?*std.atomic.Value(bool),
    /// The accept deadline in ms (`0` = infinite — the `accept/1` behavior;
    /// `> 0` = bounded, Job 2). A bounded accept that expires returns
    /// `.timed_out` having produced NO fd (nothing to reclaim).
    timeout_ms: i64,
    /// The process's teardown-visible pending-fd slot (HIGH-1) — see
    /// `SocketConnectRequest.pending_fd_slot`.
    pending_fd_slot: *concurrency.socket_io.Fd,
    outcome: concurrency.socket_io.AcceptOutcome,
};

fn socketAcceptBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketAcceptRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.acceptTimeout(request.fd, request.kill_flag, request.timeout_ms);
    // HIGH-1: park a just-accepted fd in the process's teardown-visible slot
    // before re-attach, so a kill skipping the continuation still reclaims it
    // via the socket-sweep. Only a successful accept yields a live fd (accept's
    // own post-accept kill check already closed the fd on the pool thread when
    // it observed the kill, returning a non-`.ok` reason; a timed-out accept
    // never produced one).
    if (request.outcome.reason == .ok) request.pending_fd_slot.* = request.outcome.fd;
    return null;
}

/// The shared accept implementation behind `zap_socket_accept` (`timeout_ms ==
/// 0`, infinite) and `zap_socket_accept_timeout` (`timeout_ms > 0`, bounded).
/// One body → the pending-fd reclamation discipline (HIGH-1) cannot drift
/// between the two exports. Offloads the blocking accept off-core
/// (kill-responsive). Registers the accepted fd as a NEW handle owned by the
/// caller (appended to its ledger, sweep node ensured — the accepted socket
/// inherits crash-safe fd lifetime), and returns its handle bits. On failure
/// (including a bounded timeout) returns the invalid handle with the reason
/// recorded in the caller's ledger `last_error`; a non-owned/stale listener is
/// surfaced the same way (the runtime turns its sentinel reason into a panic —
/// a program bug, not a recoverable error).
fn socketAcceptImpl(process: *anyopaque, listener_bits: u64, timeout_ms: i64) u64 {
    const context = contextFromHandle(process);
    // A non-owned / stale listener is a program bug: surface it as the invalid
    // handle with a sentinel reason the runtime turns into a panic.
    if (!context.socketLedger().contains(listener_bits)) {
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.other);
        return concurrency.SocketHandle.invalid.toBits();
    }
    const listener_fd = runtime_state.socket_domain.fd(concurrency.SocketHandle.fromBits(listener_bits)) orelse {
        context.socketLedger().last_error = @intFromEnum(concurrency.socket_io.Reason.other);
        return concurrency.SocketHandle.invalid.toBits();
    };
    var request = SocketAcceptRequest{
        .fd = listener_fd,
        .kill_flag = context.pendingKillFlag(),
        .timeout_ms = timeout_ms,
        // Teardown-visible pending-fd slot (HIGH-1); see `zap_socket_connect`.
        .pending_fd_slot = context.socketPendingFdSlot(),
        .outcome = undefined,
    };
    // Register the socket-sweep drop-node BEFORE the offload (HIGH-1) so a kill
    // during the accept reclaims a just-accepted fd parked in the pending slot.
    context.ensureSocketSweep(socketSweepDestructor);
    _ = context.blocking(socketAcceptBlockingTrampoline, &request);
    if (request.outcome.reason != .ok) return socketConnectFailed(context, request.outcome.reason);

    // Promotion (the continuation a kill teardown skips): clear the pending slot
    // FIRST so the fd is not double-closed once it lives in the ledger.
    request.pending_fd_slot.* = concurrency.socket_table.no_pending_socket_fd;
    const handle = runtime_state.socket_domain.open(
        request.outcome.fd,
        context.selfPid().toBits(),
        request.outcome.peer.port,
        .plain,
    ) catch {
        concurrency.socket_io.closeFd(request.outcome.fd);
        return socketConnectFailed(context, .out_of_memory);
    };
    context.socketLedger().append(handle.toBits()) catch {
        if (runtime_state.socket_domain.close(handle)) |closed| closeResolvedSocket(closed);
        return socketConnectFailed(context, .out_of_memory);
    };
    return handle.toBits();
}

/// Accept a connection from a listening socket, parking indefinitely until one
/// arrives (the `Socket.accept/1` surface). Thin wrapper over `socketAcceptImpl`
/// with an infinite deadline.
export fn zap_socket_accept(process: *anyopaque, listener_bits: u64) callconv(.c) u64 {
    return socketAcceptImpl(process, listener_bits, 0);
}

/// Accept a connection bounded by `timeout_ms` (Job 2 — the `Socket.accept/2`
/// surface). Returns the invalid handle with `last_error == timed_out` (Reason
/// code 2) when the deadline expires before a connection arrives — the primitive
/// a TRAPPING acceptor needs so a cooperative `:shutdown` is observed within a
/// poll quantum instead of never (a parked infinite accept sees no trapped
/// signal). A timed-out accept produced no fd, so nothing leaks; a kill
/// mid-accept reclaims via the same pending-fd slot as `zap_socket_accept`.
export fn zap_socket_accept_timeout(process: *anyopaque, listener_bits: u64, timeout_ms: i64) callconv(.c) u64 {
    return socketAcceptImpl(process, listener_bits, timeout_ms);
}

/// The peer (`kind != 0`) or local (`kind == 0`) IPv4 endpoint of a socket the
/// caller owns, packed as `((((a*256+b)*256+c)*256+d)*65536)+port` (an
/// i64-safe ≤ 2^48 value), or `-1` when unavailable (unbound/unconnected,
/// non-IPv4, or a handle the caller does not own). The runtime unpacks it into
/// a `SocketAddress` with plain integer division (no bitwise ops in Zap).
export fn zap_socket_endpoint(process: *anyopaque, handle_bits: u64, kind: i64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    const address = ownedEndpoint(context, handle_bits, kind) orelse return -1;
    return packEndpoint(address);
}

/// The 32-bit big-endian word (`word_index` `0..3`) of the v6 endpoint (`kind ==
/// 0` local, else peer) of a socket the caller OWNS, or `-1` when the endpoint
/// is not IPv6 (IPv4/unavailable) or the handle is not owned. The IPv6 twin of
/// `zap_socket_endpoint`: a 16-byte v6 address cannot fit one `i64`, so the Zap
/// `SocketAddress` reconstructs it from the four words (see `endpointV6Word`).
/// The v4 packed path on `zap_socket_endpoint` is untouched and byte-identical.
/// `word_index` crosses as the caller's unnarrowed Zap `i64`; `endpointV6Word`
/// validates it over the whole `i64` domain (any index outside `0..3` is `-1`).
export fn zap_socket_endpoint_v6_word(process: *anyopaque, handle_bits: u64, kind: i64, word_index: i64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    const address = ownedEndpoint(context, handle_bits, kind) orelse return -1;
    return concurrency.socket_io.endpointV6Word(address, word_index);
}

/// The port of the endpoint (`kind == 0` local, else peer) of a socket the
/// caller OWNS, or `-1` when not owned — the v6 decode's port source (the v4
/// path reads the port out of the packed `zap_socket_endpoint` code instead).
export fn zap_socket_endpoint_port(process: *anyopaque, handle_bits: u64, kind: i64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    const address = ownedEndpoint(context, handle_bits, kind) orelse return -1;
    return concurrency.socket_io.endpointPortValue(address);
}

/// The IPv6 zone/scope id of the endpoint (`kind == 0` local, else peer) of a
/// socket the caller OWNS, or `-1` when not owned (`0` = no scope).
export fn zap_socket_endpoint_scope(process: *anyopaque, handle_bits: u64, kind: i64) callconv(.c) i64 {
    const context = contextFromHandle(process);
    const address = ownedEndpoint(context, handle_bits, kind) orelse return -1;
    return concurrency.socket_io.endpointScopeValue(address);
}

/// The resolved `SocketEndpoint` (local for `kind == 0`, else peer) of a socket
/// the caller OWNS, or `null` when the handle is not this process's or has no
/// backing fd — the shared ownership-and-resolve gate behind
/// `zap_socket_endpoint` and its v6 accessor family (one gate, one `getsockname`
/// per call). An owned-but-unbound socket resolves to `SocketEndpoint.none`
/// (family `unavailable`), NOT `null`, so the accessors report `:unavailable`
/// rather than a not-owned `-1` — the ownership gate and the availability state
/// stay distinct. `kind` crosses the C ABI as the caller's unnarrowed Zap
/// `i64`; `socket_io.endpointOfKind` judges it over the whole domain.
fn ownedEndpoint(context: *concurrency.ProcessContext, handle_bits: u64, kind: i64) ?concurrency.socket_io.SocketEndpoint {
    if (!context.socketLedger().contains(handle_bits)) return null;
    const fd = runtime_state.socket_domain.fd(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return null;
    return concurrency.socket_io.endpointOfKind(fd, kind);
}

/// Pack a `SocketEndpoint` as `((((a*256+b)*256+c)*256+d)*65536)+port` or `-1`.
/// The v4 endpoint encoding — a single i64 the Zap `SocketAddress.from_packed`
/// decodes with integer division. A v6 (or unavailable) endpoint packs as `-1`
/// (a 16-byte v6 address cannot fit one i64); a v6 endpoint is surfaced through
/// the `zap_socket_endpoint_v6_word`/`_port`/`_scope` accessors instead.
fn packEndpoint(endpoint: concurrency.socket_io.SocketEndpoint) i64 {
    if (endpoint.family != .ip4) return -1;
    const host: i64 = (((@as(i64, endpoint.v4[0]) * 256 + endpoint.v4[1]) * 256 + endpoint.v4[2]) * 256 + endpoint.v4[3]);
    return host * 65536 + @as(i64, endpoint.port);
}

/// Copy a Unix-domain `path` (≤ `max_unix_path`) into the caller's PRIVATE recv
/// arena and surface it through the recv byte channel — the datagram-peer /
/// endpoint PATH readback (Phase S2 follow-up b). Writes the backing pointer to
/// `out_chunk_ptr` (null for an empty path) and returns the byte length. The
/// path rides the SAME per-process recv arena the datagram bytes do, so the
/// resulting Zap String is valid until the owning process tears down / the arena
/// resets when unaliased (a `[]const u8` is a zero-copy String, so a transient
/// buffer would be a use-after-free). An empty path (an unnamed/unbound Unix
/// endpoint, or a non-Unix endpoint) or an arena OOM returns `0` (→
/// `:unavailable` in the Zap layer) — a path readback never fails the caller.
fn surfaceUnixPath(context: *concurrency.ProcessContext, path: []const u8, out_chunk_ptr: *?[*]const u8) i64 {
    out_chunk_ptr.* = null;
    if (path.len == 0) return 0;
    const copy = context.socketRecvArena().allocator().alloc(u8, path.len) catch return 0;
    @memcpy(copy, path);
    out_chunk_ptr.* = copy.ptr;
    return @intCast(copy.len);
}

/// The Unix-domain PATH of the endpoint (`kind == 0` local/`getsockname`, else
/// peer/`getpeername`) of a socket the caller OWNS, surfaced through the recv
/// byte channel (`out_chunk_ptr` + returned length). Returns `-1` when the
/// handle is not owned; `0` (empty path) for a non-Unix or unnamed endpoint (→
/// `:unavailable`). The Unix twin of `zap_socket_endpoint`'s v4/v6 accessors —
/// a `sun_path` is a byte string, not a packable integer, so it crosses as
/// bytes → a Zap String → `SocketAddress.unix`.
export fn zap_socket_endpoint_unix_path(process: *anyopaque, handle_bits: u64, kind: i64, out_chunk_ptr: *?[*]const u8) callconv(.c) i64 {
    const context = contextFromHandle(process);
    out_chunk_ptr.* = null;
    const address = ownedEndpoint(context, handle_bits, kind) orelse return -1;
    return surfaceUnixPath(context, concurrency.socket_io.endpointUnixPath(&address), out_chunk_ptr);
}

// ---------------------------------------------------------------------------
// Phase S2 — Datagram (UDP) + Unix-domain bridge. UDP bind/connect and Unix
// stream listen are non-blocking leaf ops (bind/connect on a datagram socket,
// and bind/listen, complete immediately), so they run INLINE and promote
// through the SAME `promoteListener`/`promoteConnectedFd` tails as S1. The
// BLOCKING leaves — `send_to`, `recv_from`, and the Unix stream `connect` —
// offload onto the pool exactly like S1 `send`/`recv`/`connect`: kill-flag
// captured on-core, ownership-gated, pending-fd reclamation for a produced fd.
// ---------------------------------------------------------------------------

/// Bind a UDP (`SOCK_DGRAM`) socket on `ip0.ip1.ip2.ip3:port` (port 0 → an
/// ephemeral port, discoverable via `zap_socket_local_port`). Returns the
/// handle bits (ownership + bound port recorded, sweep node ensured) or `0`
/// with the reason in the process last-error. Inline (bind is a leaf syscall).
export fn zap_socket_bind_udp(
    process: *anyopaque,
    ip0: u8,
    ip1: u8,
    ip2: u8,
    ip3: u8,
    port: u16,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    const outcome = concurrency.socket_io.bindUdp(.{ ip0, ip1, ip2, ip3 }, port);
    return promoteListener(context, outcome);
}

/// Bind a Unix-domain DATAGRAM socket on `path_ptr[0..path_len]`. Returns the
/// handle bits or `0` (reason in the process last-error — a too-long/`@`-on-
/// non-Linux path is `invalid_argument`). Inline.
export fn zap_socket_bind_udp_unix(
    process: *anyopaque,
    path_ptr: [*]const u8,
    path_len: usize,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    const outcome = concurrency.socket_io.bindUnixDatagram(path_ptr[0..path_len]);
    return promoteListener(context, outcome);
}

/// Bind a UDP (`SOCK_DGRAM`) socket of the IPv6 family on the eight hextets
/// `h0`..`h7` (`scope_id` zone, `port` — port 0 → ephemeral). The IPv6 twin of
/// `zap_socket_bind_udp`; the hextets become the 16 seam address bytes via
/// `v6BytesFromHextets`. Returns the handle bits or `0`. Inline (bind is a leaf).
export fn zap_socket_bind_udp6(
    process: *anyopaque,
    h0: u16,
    h1: u16,
    h2: u16,
    h3: u16,
    h4: u16,
    h5: u16,
    h6: u16,
    h7: u16,
    scope_id: u32,
    port: u16,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    const addr = concurrency.socket_io.v6BytesFromHextets(.{ h0, h1, h2, h3, h4, h5, h6, h7 });
    const outcome = concurrency.socket_io.bindUdp6(addr, port, scope_id, 0);
    return promoteListener(context, outcome);
}

/// Connect a UDP socket to `ip0.ip1.ip2.ip3:port` (`connect(2)` on a datagram
/// socket completes immediately — the kernel then FILTERS inbound datagrams to
/// that peer and `send`/`recv` address it). Returns the handle bits or `0`.
/// Inline (no handshake, no poll loop).
export fn zap_socket_connect_udp(
    process: *anyopaque,
    ip0: u8,
    ip1: u8,
    ip2: u8,
    ip3: u8,
    port: u16,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    context.ensureSocketSweep(socketSweepDestructor);
    const outcome = concurrency.socket_io.connectUdpIp4(.{ ip0, ip1, ip2, ip3 }, port);
    if (outcome.reason != .ok) return socketConnectFailed(context, outcome.reason);
    return promoteConnectedFd(context, outcome.fd);
}

/// Connect a UDP socket to the IPv6 endpoint on the eight hextets `h0`..`h7`
/// (`scope_id` zone, `port`) — the IPv6 twin of `zap_socket_connect_udp`
/// (immediate, no poll loop). Returns the handle bits or `0`.
export fn zap_socket_connect_udp6(
    process: *anyopaque,
    h0: u16,
    h1: u16,
    h2: u16,
    h3: u16,
    h4: u16,
    h5: u16,
    h6: u16,
    h7: u16,
    scope_id: u32,
    port: u16,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    context.ensureSocketSweep(socketSweepDestructor);
    const addr = concurrency.socket_io.v6BytesFromHextets(.{ h0, h1, h2, h3, h4, h5, h6, h7 });
    const outcome = concurrency.socket_io.connectUdpIp6(addr, port, scope_id, 0);
    if (outcome.reason != .ok) return socketConnectFailed(context, outcome.reason);
    return promoteConnectedFd(context, outcome.fd);
}

/// Bind + `listen` a Unix-domain STREAM socket on `path_ptr[0..path_len]` with
/// `backlog`. Returns the listener handle bits or `0`. Inline (bind/listen are
/// leaf syscalls). The accepted connections come through the SAME
/// `zap_socket_accept` (which probes the listener family and routes a Unix
/// listener to the raw-accept path).
export fn zap_socket_listen_unix(
    process: *anyopaque,
    path_ptr: [*]const u8,
    path_len: usize,
    backlog: u32,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    const outcome = concurrency.socket_io.listenUnix(path_ptr[0..path_len], @intCast(backlog));
    return promoteListener(context, outcome);
}

/// The blocking request for an offloaded Unix-domain STREAM connect (mirrors
/// `SocketConnectRequest`: the produced fd is parked in the teardown-visible
/// pending slot for kill-safe reclamation).
const SocketConnectUnixRequest = struct {
    path: []const u8,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    pending_fd_slot: *concurrency.socket_io.Fd,
    outcome: concurrency.socket_io.ConnectOutcome,
};

fn socketConnectUnixBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketConnectUnixRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.connectUnix(request.path, request.timeout_ms, request.kill_flag);
    if (request.outcome.reason == .ok) request.pending_fd_slot.* = request.outcome.fd;
    return null;
}

/// Connect a Unix-domain STREAM socket to `path_ptr[0..path_len]`, offloading
/// the poll-quantum connect off-core (Decision D). Returns the socket handle
/// bits or `0` with the reason in the process last-error. Registers the socket-
/// sweep before the offload (HIGH-1) so a kill during the connect reclaims a
/// just-produced fd parked in the pending slot.
export fn zap_socket_connect_unix(
    process: *anyopaque,
    path_ptr: [*]const u8,
    path_len: usize,
    timeout_ms: i64,
) callconv(.c) u64 {
    const context = contextFromHandle(process);
    var request = SocketConnectUnixRequest{
        .path = path_ptr[0..path_len],
        .timeout_ms = timeout_ms,
        .kill_flag = context.pendingKillFlag(),
        .pending_fd_slot = context.socketPendingFdSlot(),
        .outcome = undefined,
    };
    context.ensureSocketSweep(socketSweepDestructor);
    _ = context.blocking(socketConnectUnixBlockingTrampoline, &request);
    if (request.outcome.reason != .ok) return socketConnectFailed(context, request.outcome.reason);
    request.pending_fd_slot.* = concurrency.socket_table.no_pending_socket_fd;
    return promoteConnectedFd(context, request.outcome.fd);
}

/// The destination of a `send_to`, tagged per family (the ONE atomic datagram
/// address). Built on-core in each `zap_socket_send_to_*` and passed across the
/// offload; a Unix path slice points into the caller's String, valid while the
/// fiber is parked `.blocking` (the same lifetime as the `bytes` slice).
const SendToDest = union(enum) {
    ip4: struct { ip: [4]u8, port: u16 },
    ip6: struct { addr: [16]u8, port: u16, scope_id: u32, flow: u32 },
    unix: []const u8,
};

/// A `send_to`'s blocking request: the fd, the caller-owned payload, the tagged
/// destination, the per-call timeout, and the kill flag.
const SocketSendToRequest = struct {
    fd: concurrency.socket_io.Fd,
    bytes: []const u8,
    dest: SendToDest,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    outcome: concurrency.socket_io.SendOutcome,
};

fn socketSendToBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketSendToRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = switch (request.dest) {
        .ip4 => |d| concurrency.socket_io.sendToIp4(request.fd, d.ip, d.port, request.bytes, request.timeout_ms, request.kill_flag),
        .ip6 => |d| concurrency.socket_io.sendToIp6(request.fd, d.addr, d.port, d.scope_id, d.flow, request.bytes, request.timeout_ms, request.kill_flag),
        .unix => |path| concurrency.socket_io.sendToUnix(request.fd, path, request.bytes, request.timeout_ms, request.kill_flag),
    };
    return null;
}

/// Send `bytes_ptr[0..bytes_len]` as ONE datagram to `dest`, offloading the
/// atomic `sendto` off-core (Decision D). Ownership-gated; records the failure
/// reason in the caller's ledger and returns the bytes sent (`>= 0`) or `-1`
/// when the caller does not own a live handle (panic at the surface). The
/// shared tail of the per-family `zap_socket_send_to_*` exports.
fn sendToCommon(context: *concurrency.ProcessContext, handle_bits: u64, bytes: []const u8, dest: SendToDest, timeout_ms: i64) i64 {
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const fd = runtime_state.socket_domain.fd(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return -1;
    var request = SocketSendToRequest{
        .fd = fd,
        .bytes = bytes,
        .dest = dest,
        .timeout_ms = timeout_ms,
        .kill_flag = context.pendingKillFlag(),
        .outcome = undefined,
    };
    _ = context.blocking(socketSendToBlockingTrampoline, &request);
    if (request.outcome.reason != .ok)
        context.socketLedger().last_error = @intFromEnum(request.outcome.reason);
    return @intCast(request.outcome.bytes_sent);
}

/// Send one datagram to the IPv4 `ip0.ip1.ip2.ip3:port`.
export fn zap_socket_send_to_ip4(
    process: *anyopaque,
    handle_bits: u64,
    ip0: u8,
    ip1: u8,
    ip2: u8,
    ip3: u8,
    port: u16,
    bytes_ptr: [*]const u8,
    bytes_len: usize,
    timeout_ms: i64,
) callconv(.c) i64 {
    const context = contextFromHandle(process);
    return sendToCommon(context, handle_bits, bytes_ptr[0..bytes_len], .{ .ip4 = .{ .ip = .{ ip0, ip1, ip2, ip3 }, .port = port } }, timeout_ms);
}

/// Send one datagram to the IPv6 endpoint on the eight hextets `h0`..`h7`
/// (`scope_id` zone, `port`). The IPv6 twin of `zap_socket_send_to_ip4`; the
/// hextets become the 16 seam address bytes via `v6BytesFromHextets`.
export fn zap_socket_send_to_ip6(
    process: *anyopaque,
    handle_bits: u64,
    h0: u16,
    h1: u16,
    h2: u16,
    h3: u16,
    h4: u16,
    h5: u16,
    h6: u16,
    h7: u16,
    scope_id: u32,
    port: u16,
    bytes_ptr: [*]const u8,
    bytes_len: usize,
    timeout_ms: i64,
) callconv(.c) i64 {
    const context = contextFromHandle(process);
    const addr = concurrency.socket_io.v6BytesFromHextets(.{ h0, h1, h2, h3, h4, h5, h6, h7 });
    return sendToCommon(context, handle_bits, bytes_ptr[0..bytes_len], .{ .ip6 = .{ .addr = addr, .port = port, .scope_id = scope_id, .flow = 0 } }, timeout_ms);
}

/// Send one Unix-domain datagram to `path_ptr[0..path_len]`.
export fn zap_socket_send_to_unix(
    process: *anyopaque,
    handle_bits: u64,
    path_ptr: [*]const u8,
    path_len: usize,
    bytes_ptr: [*]const u8,
    bytes_len: usize,
    timeout_ms: i64,
) callconv(.c) i64 {
    const context = contextFromHandle(process);
    return sendToCommon(context, handle_bits, bytes_ptr[0..bytes_len], .{ .unix = path_ptr[0..path_len] }, timeout_ms);
}

/// A `recv_from`'s blocking request (the datagram twin of `SocketRecvRequest`):
/// the per-process recv-arena allocator, the fd, the (clamped) buffer cap, the
/// timeout, and the kill flag. `outcome` is `null` iff the allocation failed.
const SocketRecvFromRequest = struct {
    allocator: std.mem.Allocator,
    fd: concurrency.socket_io.Fd,
    max_bytes: usize,
    timeout_ms: i64,
    kill_flag: ?*std.atomic.Value(bool),
    outcome: ?concurrency.socket_io.RecvFromOutcome,
};

fn socketRecvFromBlockingTrampoline(operation_argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const request: *SocketRecvFromRequest = @ptrCast(@alignCast(operation_argument.?));
    request.outcome = concurrency.socket_io.recvFrom(
        request.allocator,
        request.fd,
        request.max_bytes,
        request.timeout_ms,
        request.kill_flag,
    ) catch null;
    return null;
}

/// Receive ONE datagram into the caller's PRIVATE recv arena (the same HIGH-4
/// lifetime binding as `zap_socket_recv`), offloading the poll-quantum recvmsg
/// off-core (Decision D). Records the CHUNK/timeout/failed status in the
/// caller's ledger (`zap_socket_recv_status`) and the sender endpoint +
/// truncation flag + true datagram length in the PCB datagram slots (read by
/// `zap_socket_recv_peer*`/`_truncated`/`_datagram_len`), writes the chunk's
/// backing pointer to `out_chunk_ptr` (null when zero bytes), and returns the
/// captured byte count (`>= 0`) or `-1` when the caller does not own a live
/// handle. NEVER closes the socket — a timeout leaves it usable (Decision E).
export fn zap_socket_recv_from(
    process: *anyopaque,
    handle_bits: u64,
    max_bytes: i64,
    timeout_ms: i64,
    out_chunk_ptr: *?[*]const u8,
) callconv(.c) i64 {
    const context = contextFromHandle(process);
    out_chunk_ptr.* = null;
    if (!context.socketLedger().contains(handle_bits)) return -1;
    const fd = runtime_state.socket_domain.fd(concurrency.SocketHandle.fromBits(handle_bits)) orelse
        return -1;
    var request = SocketRecvFromRequest{
        .allocator = context.socketRecvArena().allocator(),
        .fd = fd,
        .max_bytes = if (max_bytes > 0) @intCast(max_bytes) else concurrency.socket_io.max_datagram_bytes,
        .timeout_ms = timeout_ms,
        .kill_flag = context.pendingKillFlag(),
        .outcome = null,
    };
    _ = context.blocking(socketRecvFromBlockingTrampoline, &request);
    if (request.outcome) |outcome| {
        context.socketLedger().last_recv_status = outcome.status;
        context.socketLastRecvPeer().* = outcome.peer;
        context.socketLastRecvTruncated().* = if (outcome.truncated) 1 else 0;
        context.socketLastRecvDatagramLen().* = @intCast(outcome.datagram_len);
        out_chunk_ptr.* = if (outcome.bytes_filled == 0) null else outcome.buffer.ptr;
        return @intCast(outcome.bytes_filled);
    }
    // OOM allocating the datagram buffer off-core: a failed recv (no peer).
    context.socketLedger().last_recv_status = @intFromEnum(concurrency.socket_io.Reason.out_of_memory);
    context.socketLastRecvPeer().* = concurrency.socket_io.SocketEndpoint.none;
    context.socketLastRecvTruncated().* = 0;
    context.socketLastRecvDatagramLen().* = 0;
    return 0;
}

/// Whether the caller's most recent `recv_from` datagram was TRUNCATED (`1`) or
/// not (`0`) — the distinct truncation channel (`SocketDatagramRecv.Truncated`).
export fn zap_socket_recv_truncated(process: *anyopaque) callconv(.c) i32 {
    return contextFromHandle(process).socketLastRecvTruncated().*;
}

/// The true length of the caller's most recent `recv_from` datagram (exact on
/// Linux, the captured floor on macOS) — `SocketDatagramData.datagram_size`.
export fn zap_socket_recv_datagram_len(process: *anyopaque) callconv(.c) i64 {
    return contextFromHandle(process).socketLastRecvDatagramLen().*;
}

/// The packed IPv4 sender endpoint of the caller's most recent `recv_from`
/// (`((((a*256+b)*256+c)*256+d)*65536)+port`) or `-1` when the peer is not IPv4
/// (IPv6/Unix/unavailable). The datagram-peer twin of `zap_socket_endpoint`.
export fn zap_socket_recv_peer(process: *anyopaque) callconv(.c) i64 {
    return packEndpoint(contextFromHandle(process).socketLastRecvPeer().*);
}

/// The 32-bit big-endian word (`word_index` `0..3`) of the IPv6 sender endpoint
/// of the caller's most recent `recv_from`, or `-1` when the peer is not IPv6 or
/// `word_index` (the caller's unnarrowed Zap `i64`) is outside `0..3`.
export fn zap_socket_recv_peer_v6_word(process: *anyopaque, word_index: i64) callconv(.c) i64 {
    return concurrency.socket_io.endpointV6Word(contextFromHandle(process).socketLastRecvPeer().*, word_index);
}

/// The port of the sender endpoint of the caller's most recent `recv_from`.
export fn zap_socket_recv_peer_port(process: *anyopaque) callconv(.c) i64 {
    return concurrency.socket_io.endpointPortValue(contextFromHandle(process).socketLastRecvPeer().*);
}

/// The IPv6 zone/scope id of the sender endpoint of the caller's most recent
/// `recv_from` (`0` = none).
export fn zap_socket_recv_peer_scope(process: *anyopaque) callconv(.c) i64 {
    return concurrency.socket_io.endpointScopeValue(contextFromHandle(process).socketLastRecvPeer().*);
}

/// The Unix-domain PATH of the sender endpoint of the caller's most recent
/// `recv_from`, surfaced through the recv byte channel (`out_chunk_ptr` +
/// returned length) — a bound Unix datagram sender's reply address. `0` (empty)
/// for a non-Unix or UNBOUND sender (→ `:unavailable` in the Zap layer). The
/// datagram-peer twin of `zap_socket_endpoint_unix_path`.
export fn zap_socket_recv_peer_path(process: *anyopaque, out_chunk_ptr: *?[*]const u8) callconv(.c) i64 {
    const context = contextFromHandle(process);
    return surfaceUnixPath(context, concurrency.socket_io.endpointUnixPath(context.socketLastRecvPeer()), out_chunk_ptr);
}

/// Terminate the calling process NORMALLY (reason `normal`, P5-J1): the same
/// clean exit as returning from its entry. A linked non-trapping process is NOT
/// killed; a trapping linked/monitoring process receives `{'EXIT', Self, normal}`
/// / a `DOWN`. Never returns. (For an abnormal self-exit, see
/// `zap_proc_exit_reason`.)
export fn zap_proc_exit(process: *anyopaque) callconv(.c) noreturn {
    const context = contextFromHandle(process);
    // Record the `normal` reason, mark, then yield at a safepoint: the scheduler
    // observes `pending_kill` when the quantum ends and tears the process down
    // with the recorded reason instead of resuming it — the yield cannot return.
    context.exitSelf(.normal, runtime_state.signal_runtime.reason_atoms.normalTerm());
    unreachable;
}

/// The preemption safepoint (plan decision 6 / item 2.5): decrement the
/// quantum budget and yield when it is exhausted, when the watchdog flag
/// is set, or when a kill is pending (in which case the call never
/// returns). P2-J2's safepoint emission lowers alloc-piggyback and
/// back-edge polls onto this intrinsic.
export fn zap_proc_yield_check(process: *anyopaque) callconv(.c) void {
    contextFromHandle(process).yieldCheck();
}

/// `Process.blocking` (P4-J3, plan item 4.3): run `operation` on the blocking /
/// dirty-scheduler pool, evacuating THIS process's fiber off its core for the
/// duration so the core is freed to run its other processes. Returns the
/// operation's opaque result once the process has re-attached onto a core. See
/// `ProcessContext.blocking` for the full detach/re-attach mechanism and the
/// blocking-op contract (a leaf native call that must not re-enter the
/// scheduler). `operation` and its result are opaque pointer-sized values; the
/// `lib/process.zap` `Process.blocking` surface boxes/unboxes a typed result
/// (e.g. `i64`) around this ABI. On a runtime with no blocking pool the call
/// degrades to running the operation inline (documented single-core fallback).
export fn zap_proc_blocking(
    process: *anyopaque,
    operation: concurrency.BlockingOperation,
    operation_argument: ?*anyopaque,
) callconv(.c) ?*anyopaque {
    return contextFromHandle(process).blocking(operation, operation_argument);
}

/// Slow path of the compiler-emitted three-layer preemption safepoints
/// (plan item 2.5, P2-J6). The ZIR-emitted layer-2 bare back-edge poll
/// and the runtime's layer-1 alloc piggyback both call this — with NO
/// process handle — when their reduction counter reaches zero, i.e. a
/// quantum's worth of reductions has elapsed. It first refreshes the
/// layer-1 running counter (`refreshReductionCounter`) so allocations made
/// before the root process is scheduled do not re-enter the slow path on
/// every call, then, when a process is current, runs the yield-if-warranted
/// safepoint (`ProcessContext.reductionSafepoint`: yields on kill / watchdog
/// / a co-runnable peer, else returns switch-free). Unlike
/// `zap_proc_yield_check`, it resolves the current process itself (the
/// ambient-lookup companion to the parameter-threaded discipline, matching
/// `zap_proc_current`) because the emitted safepoint sites cannot thread a
/// handle through every Zap call frame in Phase 2.
export fn zap_proc_safepoint_slow() callconv(.c) void {
    process_module.refreshReductionCounter();
    if (!runtime_initialized) return;
    const core = concurrency.Scheduler.currentThreadScheduler() orelse return;
    const context = core.currentProcessContext() orelse return;
    context.reductionSafepoint();
}

/// C-ABI result of `zap_proc_receive_wait_timeout` (mirrored by the
/// runtime-side `wait_for_message`). Non-negative domain outcomes.
pub const ZapProcWaitOutcome = struct {
    /// A message is at the mailbox head (a following receive pops it).
    pub const message_available: i32 = 0;
    /// The `after` timeout elapsed with no message.
    pub const timed_out: i32 = 1;
};

/// Park the calling process until a USER message is queued or
/// `timeout_nanoseconds` elapses — the `receive … after` timeout
/// mechanism (plan item 2.3, P2-J3). Queued signal envelopes do NOT
/// satisfy the wait (P5-R1): the receive would skip them, so reporting
/// one available would park the receive past its deadline. Returns
/// `ZapProcWaitOutcome.message_available` (a following
/// `zap_proc_receive_park` then takes it WITHOUT blocking) or `.timed_out`.
/// `timeout_nanoseconds == 0` probes once WITHOUT parking (`after 0`). The
/// wait is NON-consuming; a message that races the deadline wins. If the
/// process is killed while parked, the call never returns.
export fn zap_proc_receive_wait_timeout(
    process: *anyopaque,
    timeout_nanoseconds: u64,
) callconv(.c) i32 {
    const context = contextFromHandle(process);
    return switch (context.receiveWaitTimeout(timeout_nanoseconds)) {
        .message_available => ZapProcWaitOutcome.message_available,
        .timed_out => ZapProcWaitOutcome.timed_out,
    };
}

/// Route a mailbox message that matched no `receive` arm to the
/// non-crashing dead-letter path: record unexpected-message telemetry
/// (`Scheduler.unexpected_message_total` — never a silent drop) and
/// terminate the calling process through the kill path (never the
/// scheduler). Never returns. The keep-alive dead-letter sink is Phase 5.
export fn zap_proc_dead_letter_unexpected(process: *anyopaque) callconv(.c) noreturn {
    contextFromHandle(process).deadLetterUnexpected();
}

// ---------------------------------------------------------------------------
// Kernel signal primitives (P5-J1, `signal.zig`): the minimal intrinsic surface
// J2 (`spawn_link`/`spawn_monitor`) and J3 (supervisors) lower onto. Links,
// monitors, exit signals, and `trap_exit` — the MECHANISM only; all supervision
// POLICY is pure Zap stdlib. Reason atoms (`normal`/`killed`/`noproc`) are
// registered by the Zap surface (`zap_proc_set_reason_atoms`), so no Zap atom
// name is ever hardcoded here.
// ---------------------------------------------------------------------------

/// Register the three well-known reason atom ids the kernel must synthesize
/// (`normal` for a clean exit, `killed` for a kill, `noproc` for addressing a
/// dead process). Idempotent; the Zap signal wrappers call it before first use.
export fn zap_proc_set_reason_atoms(normal_term: u64, killed_term: u64, noproc_term: u64) callconv(.c) void {
    if (!runtime_initialized) return;
    runtime_state.signal_runtime.reason_atoms.set(normal_term, killed_term, noproc_term);
}

/// `link(pid)`: establish a bidirectional link (idempotent, one-per-pair). A
/// link to an already-dead process delivers a `noproc` exit to the caller.
/// Returns whether the link was established (false ⇒ the target was dead).
export fn zap_proc_link(process: *anyopaque, target_pid_bits: u64) callconv(.c) bool {
    return contextFromHandle(process).link(concurrency.Pid.fromBits(target_pid_bits));
}

/// `unlink(pid)`: break a bidirectional link (idempotent). Returns whether a
/// link existed.
export fn zap_proc_unlink(process: *anyopaque, target_pid_bits: u64) callconv(.c) bool {
    return contextFromHandle(process).unlink(concurrency.Pid.fromBits(target_pid_bits));
}

/// `monitor(pid) -> Ref`: install a unidirectional, stackable monitor and
/// return its fresh unique reference. Monitoring an already-dead process fires
/// a `noproc` `DOWN` to the caller immediately and still returns a ref.
export fn zap_proc_monitor(process: *anyopaque, target_pid_bits: u64) callconv(.c) u64 {
    return contextFromHandle(process).monitor(concurrency.Pid.fromBits(target_pid_bits));
}

/// `demonitor(Ref)`: drop a monitor this process holds. Returns whether the ref
/// named a live outgoing monitor.
export fn zap_proc_demonitor(process: *anyopaque, ref: u64) callconv(.c) bool {
    return contextFromHandle(process).demonitor(ref);
}

/// `exit(pid, reason)`: send a TRAPPABLE exit signal. `reason_kind` is the
/// Zap-classified category: 0 = `normal` (never kills a non-trapping target),
/// non-zero = `abnormal`. `reason_term` is the reason atom carried to a trapping
/// target / delivered as `{'EXIT', From, Reason}`. Returns `ZapProcStatus.ok`
/// (delivered) or `dead_lettered` (target dead — a silent no-op, Erlang).
export fn zap_proc_exit_signal(
    process: *anyopaque,
    target_pid_bits: u64,
    reason_kind: u8,
    reason_term: u64,
) callconv(.c) i32 {
    const category: concurrency.ReasonCategory = if (reason_kind == 0) .normal else .abnormal;
    return switch (contextFromHandle(process).exitSignal(concurrency.Pid.fromBits(target_pid_bits), category, reason_term)) {
        .delivered => ZapProcStatus.ok,
        .dead_lettered => ZapProcStatus.dead_lettered,
    };
}

/// `exit(pid, kill)`: the UNTRAPPABLE kill. The target dies with reason `killed`
/// regardless of `trap_exit`. Returns `ok` (delivered) or `dead_lettered`.
export fn zap_proc_kill(process: *anyopaque, target_pid_bits: u64) callconv(.c) i32 {
    return switch (contextFromHandle(process).killUntrappable(concurrency.Pid.fromBits(target_pid_bits))) {
        .delivered => ZapProcStatus.ok,
        .dead_lettered => ZapProcStatus.dead_lettered,
    };
}

/// Set this process's `trap_exit` flag (Erlang `process_flag(trap_exit, _)`),
/// returning the previous value.
export fn zap_proc_set_trap_exit(process: *anyopaque, value: bool) callconv(.c) bool {
    return contextFromHandle(process).setTrapExit(value);
}

/// Whether this process traps exits.
export fn zap_proc_trap_exit(process: *anyopaque) callconv(.c) bool {
    return contextFromHandle(process).trapsExits();
}

/// Self-terminate with an explicit reason. `reason_kind`: 0 = `normal`,
/// non-zero = `abnormal`. Never returns.
export fn zap_proc_exit_reason(process: *anyopaque, reason_kind: u8, reason_term: u64) callconv(.c) noreturn {
    const context = contextFromHandle(process);
    const category: concurrency.ReasonCategory = if (reason_kind == 0) .normal else .abnormal;
    context.exitSelf(category, reason_term);
    unreachable;
}

/// End the calling process at a classified fault (P0-01 / CD-05): the
/// runtime's fault terminus — a failed match, a `panic`, a nil access or a
/// receive kind/domain fault in a non-root process — has rendered the report
/// and ends only this process, abnormally, with `reason_term` (the fault's
/// kind atom). Links and monitors are told exactly once, frames are abandoned
/// without unwinding, and teardown reclaims everything the process held,
/// including an envelope a faulted decode still holds. Never returns.
export fn zap_proc_fault_exit(process: *anyopaque, reason_term: u64) callconv(.c) noreturn {
    contextFromHandle(process).exitFaulted(reason_term);
    unreachable;
}

// ---------------------------------------------------------------------------
// The raise record transport (P0-01; `process.zig` `RaiseRecord`)
//
// The runtime's raise functions (`runtime.zig`) reach the CURRENT process's
// raise record only through these intrinsics, which resolve it here
// (`currentRaiseRecord`) — never through thread state. No process handle is
// passed: on a blocking pool thread the running blocking operation's process
// is not a core's current process, and the record must still resolve.
// ---------------------------------------------------------------------------

/// A raised `Error` box across the C ABI (`runtime.zig` passes and receives
/// its layout-identical `ProtocolBox`).
pub const ZapRaisedBox = process_module.RaisedBox;

/// The diagnostic of a raise-transport call with no current process.
pub const raise_transport_outside_process_panic_message =
    "kernel invariant: raise transport outside a process (no running process and no blocking phase on this thread)";

/// The raise record of the process this thread is running, and that
/// process's identity as a raise origin.
const CurrentRaiseRecord = struct {
    record: *process_module.RaiseRecord,
    origin: process_module.RaiseOrigin,
};

/// Resolve the current process's raise record through the calling thread's
/// execution context (P0-09, `process.zig` `current_execution`): the process
/// a core is running a quantum of, or the process whose blocking operation a
/// pool thread is running. Null on the driver and on any other thread.
fn currentRaiseRecord() ?CurrentRaiseRecord {
    if (!runtime_initialized) return null;
    const pcb = process_module.current_execution.process orelse return null;
    return .{
        .record = &pcb.raise_record,
        .origin = .{ .pid_bits = pcb.pid.toBits(), .manager = pcb.manager.manager_state },
    };
}

/// `currentRaiseRecord`, where a missing current process is a kernel
/// invariant fault (every raise runs inside a process).
fn requireCurrentRaiseRecord() CurrentRaiseRecord {
    return currentRaiseRecord() orelse @panic(raise_transport_outside_process_panic_message);
}

/// Bring the runtime's raise state up for a fresh runtime cycle: an empty
/// trace pool and no root exit observed yet.
fn initializeRaiseState() void {
    runtime_state.raise_trace_pool = process_module.RaiseTracePool.init(
        std.heap.page_allocator,
        process_module.RaiseTracePool.default_capacity,
    );
    runtime_state.root_exit_category = ZapRootExitCategory.unjoined;
}

/// Stash a raise into the current process's record: the raised box, and the
/// origin trace (`trace_len` return addresses captured at the raise site,
/// copied into a pooled buffer). A capture with no frames takes no buffer; a
/// capture the exhausted pool cannot keep is recorded as unavailable
/// (`zap_proc_raise_trace_unavailable`). The record must be empty (a second
/// pending raise is a kernel invariant fault).
export fn zap_proc_raise_stash(
    box_data: ?*anyopaque,
    box_vtable: ?*const anyopaque,
    trace_addresses: ?[*]const usize,
    trace_len: usize,
) callconv(.c) void {
    const current = requireCurrentRaiseRecord();
    const trace: process_module.RaiseTrace = trace: {
        // A capture with no frames has nothing to keep: take no buffer.
        const addresses = trace_addresses orelse break :trace .absent;
        if (trace_len == 0) break :trace .absent;
        const buffer = runtime_state.raise_trace_pool.acquireWith(addresses[0..trace_len]) orelse
            break :trace .unavailable;
        break :trace .{ .buffered = buffer };
    };
    current.record.stash(.{ .data_ptr = box_data, .vtable = box_vtable }, current.origin, trace);
}

/// Take the current process's pending raise for the catching frame: the
/// record is cleared and its trace buffer returned; the box is handed over.
/// The record must be pending and stashed by this process.
export fn zap_proc_raise_take() callconv(.c) ZapRaisedBox {
    const current = requireCurrentRaiseRecord();
    return current.record.take(current.origin, &runtime_state.raise_trace_pool);
}

/// Whether the current process has a raise pending.
export fn zap_proc_raise_pending() callconv(.c) bool {
    return requireCurrentRaiseRecord().record.pending;
}

/// The current process's pending box, left in place for the unhandled-raise
/// report. The record must be pending.
export fn zap_proc_raise_peek() callconv(.c) ZapRaisedBox {
    return requireCurrentRaiseRecord().record.peek();
}

/// The current process's pending origin trace: writes the address array to
/// `out_addresses` and returns its length. Total — 0 (and null) when no raise
/// is pending, the raise carries no trace, or no process is current — because
/// the crash renderer calls it on every report path.
export fn zap_proc_raise_trace(out_addresses: *?[*]const usize) callconv(.c) usize {
    out_addresses.* = null;
    const current = currentRaiseRecord() orelse return 0;
    const view = current.record.traceView();
    if (view.len == 0) return 0;
    out_addresses.* = view.ptr;
    return view.len;
}

/// Whether the current process's pending raise captured an origin trace that
/// the bounded trace pool had no buffer for: the report then says the trace is
/// unavailable instead of omitting the section. Total — false when no raise is
/// pending or no process is current — like `zap_proc_raise_trace`.
export fn zap_proc_raise_trace_unavailable() callconv(.c) bool {
    const current = currentRaiseRecord() orelse return false;
    return current.record.traceUnavailable();
}

/// Blocking receive of the next SIGNAL message (raw J1 surface): extracts the
/// oldest exit/`DOWN` envelope — ordinary user messages are SKIPPED and stay
/// queued, in order, for the steady-state receive (P5-R1) — caches its fields,
/// frees it, and returns the reason term. `zap_proc_last_signal_*` read the
/// other fields.
/// NON-CONSUMING blocking peek of the next mailbox event's kind (plan item
/// 5.5): parks until any envelope is queued, then returns the OLDEST
/// envelope's kind — `0` user message, `1` trapped exit, `2` monitor DOWN —
/// leaving it queued for the matching consume surface (`receive` /
/// `await_signal`). The stream-order dispatcher for loops that handle user
/// messages and signals together.
export fn zap_proc_next_event_kind(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).nextEventKind();
}

export fn zap_proc_await_signal(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).awaitSignal();
}

/// C-ABI outcomes of `zap_proc_await_signal_timeout`.
pub const ZapProcSignalWaitOutcome = struct {
    /// A signal was consumed and cached (read via `zap_proc_last_signal_*`).
    pub const signal_consumed: i32 = 0;
    /// The deadline elapsed with no signal.
    pub const timed_out: i32 = 1;
};

/// `zap_proc_await_signal` bounded by a deadline — the timed signal wait the
/// supervisor `:timeout` shutdown protocol stands on (P5-R1). Blocks until a
/// signal envelope is queued (user messages skipped, left queued) or
/// `timeout_nanoseconds` elapses; `0` probes once without parking. On
/// `signal_consumed` the fields are cached exactly like `zap_proc_await_signal`
/// (read the reason via `zap_proc_last_signal_reason`). If the process is
/// killed while waiting, the call never returns.
export fn zap_proc_await_signal_timeout(
    process: *anyopaque,
    timeout_nanoseconds: u64,
) callconv(.c) i32 {
    if (contextFromHandle(process).awaitSignalTimeout(timeout_nanoseconds)) |_| {
        return ZapProcSignalWaitOutcome.signal_consumed;
    }
    return ZapProcSignalWaitOutcome.timed_out;
}

/// Discard every envelope currently queued in the calling process's mailbox —
/// user messages and signal envelopes alike — and reset the receive-mark.
/// Each envelope is freed through the ordinary receiver free
/// (`zap_proc_envelope_free`), so the flush is leak-exact IMMEDIATELY:
/// copied user payloads and signal payloads return their ledger blocks now,
/// an unadopted moved graph is reclaimed now. Returns the number discarded.
///
/// The per-test-case isolation primitive: Zest runs every case of a run
/// sequentially in the ONE root process, so a finished case's
/// legitimately-unconsumed mail (e.g. a monitor `DOWN` nobody awaited) must
/// never be consumed by a later case's `receive`/`await_signal` — the seeded
/// shuffle's order-independence contract demands each case start with clean
/// mailbox state.
export fn zap_proc_mailbox_flush(process: *anyopaque) callconv(.c) u64 {
    const context = contextFromHandle(process);
    var discarded: u64 = 0;
    while (context.flushMailboxPop()) |envelope| {
        freeReceivedEnvelope(envelope);
        discarded += 1;
    }
    return discarded;
}

/// The inter-case isolation BARRIER: sever the calling process's links, send
/// the untrappable kill to every other live process, and yield until the
/// caller is the sole registered process — every victim's teardown (and its
/// `DOWN`/exit deliveries into the caller's mailbox) fully completed. Pair
/// with a following `zap_proc_mailbox_flush` to discard the wave's own mail.
/// Returns the number of kill signals delivered (advisory). See
/// `ProcessContext.reapOtherProcesses` for the full contract; Zest's
/// per-case boundary is the caller — a finished shuffled case's leftover
/// processes are garbage by the order-independence contract, and one of them
/// delivering a straggler signal mid-case is exactly the pollution the
/// barrier exists to prevent.
export fn zap_proc_reap_other_processes(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).reapOtherProcesses();
}

/// The `from` pid bits of the most recently `zap_proc_await_signal`-consumed
/// signal (the exiting process for an exit, the monitored process for a `DOWN`).
export fn zap_proc_last_signal_from(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).lastSignalFrom();
}

/// The monitor ref of the most recently consumed signal (`DOWN` only; 0 else).
export fn zap_proc_last_signal_ref(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).lastSignalRef();
}

/// The kind of the most recently consumed signal (1 = exit, 2 = down).
export fn zap_proc_last_signal_kind(process: *anyopaque) callconv(.c) i64 {
    return contextFromHandle(process).lastSignalKind();
}

/// The reason term of the most recently consumed signal (`zap_proc_await_signal`
/// or a down-consumed `zap_proc_receive_correlated`) — the field
/// `await_signal` returns directly, exposed for the correlated path where the
/// outcome code and the reason must both be readable.
export fn zap_proc_last_signal_reason(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).lastSignalReason();
}

// ---------------------------------------------------------------------------
// The correlated receive (P5-J4): the INTERNAL `call`/`Task.await` machinery —
// research §6.2's ref-trick receive-mark, zap-concurrency-research §5.2's
// resolved "internal correlation-token skip" (decision 7). Never surface
// syntax; the steady-state exhaustive `receive` above is untouched. See
// `mailbox.zig` ("The correlated receive + receive-mark") for the mark/skip
// semantics and `scheduler.zig` (`receiveCorrelated`) for the wait.
// ---------------------------------------------------------------------------

/// Capture the receive-mark at the calling process's current mailbox
/// position. MUST be called BEFORE the correlation ref is minted (a monitor
/// on a dead target fires its `noproc` `DOWN` during minting, and that
/// `DOWN` has to land after the mark); pair with `zap_proc_recv_mark_bind`.
export fn zap_proc_recv_mark_prepare(process: *anyopaque) callconv(.c) void {
    contextFromHandle(process).prepareReceiveMark();
}

/// Bind the prepared receive-mark to the freshly-minted `ref` it serves.
export fn zap_proc_recv_mark_bind(process: *anyopaque, ref: u64) callconv(.c) void {
    contextFromHandle(process).bindReceiveMark(ref);
}

/// Send `payload_len` opaque bytes to `target_pid_bits` stamped with the
/// correlation `ref` — the reply half of the `call`/`Task` protocol. The
/// stamp lives in the envelope HEADER (`Fragment.correlation_ref`), so the
/// receiver's correlated receive matches it without interpreting payload
/// bytes. Everything else is `zap_proc_send` exactly (copy transport,
/// dead-letter semantics, status codes).
export fn zap_proc_send_correlated(
    process: *anyopaque,
    target_pid_bits: u64,
    ref: u64,
    payload_pointer: ?[*]const u8,
    payload_len: usize,
) callconv(.c) i32 {
    const context = contextFromHandle(process);
    const target = concurrency.Pid.fromBits(target_pid_bits);

    var fragment = mailbox_module.Fragment{ .correlation_ref = ref };
    var payload_block: ?*LedgerBlock = null;
    if (payload_len > 0) {
        const block = runtime_state.ledger.allocate(payload_len) catch
            return ZapProcStatus.out_of_memory;
        @memcpy(block.bodyPointer()[0..payload_len], payload_pointer.?[0..payload_len]);
        fragment.payload_pointer = block.bodyPointer();
        fragment.payload_byte_length = payload_len;
        payload_block = block;
    }

    const outcome = context.send(target, fragment) catch {
        if (payload_block) |block| runtime_state.ledger.free(block);
        return ZapProcStatus.out_of_memory;
    };
    return switch (outcome) {
        .delivered => ZapProcStatus.ok,
        .dead_lettered => blk: {
            if (payload_block) |block| runtime_state.ledger.free(block);
            break :blk ZapProcStatus.dead_lettered;
        },
    };
}

/// C-ABI outcomes of `zap_proc_receive_correlated` (the tag values of
/// `scheduler.AwaitCorrelatedOutcome`).
pub const ZapProcCorrelatedOutcome = struct {
    /// A correlated user REPLY arrived and is stashed; decode it with
    /// `zap_proc_take_correlated`.
    pub const reply_ready: i32 = 0;
    /// The monitor `DOWN` carrying the ref arrived instead; its fields are
    /// cached (`zap_proc_last_signal_from`/`_reason`), the envelope freed.
    pub const down_consumed: i32 = 1;
    /// The timeout elapsed with no correlated message.
    pub const timed_out: i32 = 2;
};

/// Block until the message correlated with `ref` arrives — a user reply
/// stamped by `zap_proc_send_correlated`, or the monitor `DOWN` carrying
/// `ref` — or until `timeout_nanoseconds` elapses. Skipped messages remain
/// queued, in order, for the steady-state receive. Scanning starts at the
/// receive-mark when it is armed for `ref` (the O(1) skip past any older
/// backlog); a reply outcome is stashed for the immediately-following
/// `zap_proc_take_correlated`. If the process is killed while waiting, the
/// call never returns.
export fn zap_proc_receive_correlated(
    process: *anyopaque,
    ref: u64,
    timeout_nanoseconds: u64,
) callconv(.c) i32 {
    const context = contextFromHandle(process);
    return @intFromEnum(context.awaitCorrelated(ref, timeout_nanoseconds));
}

/// Take the reply envelope stashed by the last `reply_ready`
/// `zap_proc_receive_correlated`, returning it as the same opaque
/// borrowed-payload reference `zap_proc_receive_park` yields (release it
/// with `zap_proc_envelope_free`; a moved payload is claimed with
/// `zap_proc_envelope_begin_region_adopt`/`..._commit_region_adopt` or
/// `zap_proc_envelope_take_flight`). Aborts if nothing is stashed — the
/// call/await machinery always pairs the two calls.
export fn zap_proc_take_correlated(
    process: *anyopaque,
    out_payload_pointer: *?[*]const u8,
    out_payload_len: *usize,
) callconv(.c) *anyopaque {
    const context = contextFromHandle(process);
    const envelope = context.takeCorrelatedStash();
    out_payload_pointer.* = envelope.fragment.payload_pointer;
    out_payload_len.* = envelope.fragment.payload_byte_length;
    return @ptrCast(envelope);
}

/// `demonitor(ref)` + FLUSH (Elixir `Process.demonitor(ref, [:flush])`):
/// drop the monitor and guarantee no `DOWN` for `ref` is ever observed by
/// the calling process afterwards — the cleanup the call/await reply and
/// timeout paths run so a late `DOWN` can never poison a later steady-state
/// receive. Returns whether `ref` named a live outgoing monitor. See
/// `Scheduler.signalDemonitorFlush` for the three-case race analysis.
export fn zap_proc_demonitor_flush(process: *anyopaque, ref: u64) callconv(.c) bool {
    return contextFromHandle(process).demonitorFlush(ref);
}

/// Cumulative count of envelopes examined by the calling process's
/// correlated receives — the R8 operation-count telemetry that PROVES the
/// O(1)-from-mark skip (a correlated receive over a 10k-message backlog
/// examines a handful of envelopes when the mark is armed, 10k+ when not).
export fn zap_proc_correlated_scan_visits(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).correlatedScanVisits();
}

/// The current MONOTONIC time in nanoseconds, read through the scheduler's clock
/// seam (the same clock as `receive … after`). The `lib/process.zap`
/// `Process.monotonic_millis` surface divides to milliseconds; supervisors
/// (`lib/supervisor.zap`) use it for the restart-intensity window. Seeded-mode:
/// reads the virtual clock, so timed policy stays reproducible under a seed.
export fn zap_proc_monotonic_nanos(process: *anyopaque) callconv(.c) u64 {
    return contextFromHandle(process).monotonicNanos();
}

// ---------------------------------------------------------------------------
// Local process registry (P5-J2, `registry.zig`): the atomic name→pid table the
// Zap `Process.register`/`whereis`/`unregister` and send-by-name surface stand
// on. A name is an atom id (`u64`); the registry validates pid liveness through
// the pid table, so a name resolving to a dead/reused pid is a lookup MISS.
// ---------------------------------------------------------------------------

/// `register(name)`: register the CALLING process under `name` (an atom id).
/// Returns false when the name is held by another live process, or when this
/// process already holds a name (Erlang one-name-per-process). The name is
/// released automatically at this process's teardown.
export fn zap_proc_register(process: *anyopaque, name: u64) callconv(.c) bool {
    return contextFromHandle(process).registerName(name);
}

/// `unregister(name)`: release `name` if the calling process holds it
/// (idempotent). Returns whether an entry was removed.
export fn zap_proc_unregister(process: *anyopaque, name: u64) callconv(.c) bool {
    return contextFromHandle(process).unregisterName(name);
}

/// `whereis(name) -> pid bits`: resolve `name` to the raw pid bits of its LIVE
/// registrant, or `0` (the invalid pid) when unregistered or resolving to a
/// dead pid (generation-validated). The lock-free lookup path (send-by-name and
/// `Process.whereis` ride it).
export fn zap_proc_whereis(process: *anyopaque, name: u64) callconv(.c) u64 {
    return contextFromHandle(process).whereisName(name);
}

// Per-envelope signal accessors (the J2/J3 receive-lowering surface): given an
// envelope from `zap_proc_receive_park`, tell a signal from a user message and
// read its fields, so `receive` can build `{'EXIT', …}` / `{'DOWN', …}` tuples.

/// The signal kind of a parked envelope (0 = ordinary user message, 1 = exit,
/// 2 = down).
export fn zap_proc_envelope_signal_kind(envelope_handle: *anyopaque) callconv(.c) u8 {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    return @intFromEnum(envelope.fragment.signal_kind);
}

/// The `from` pid bits of a signal envelope.
export fn zap_proc_envelope_signal_from(envelope_handle: *anyopaque) callconv(.c) u64 {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    const payload: *const concurrency.SignalPayload = @ptrCast(@alignCast(envelope.fragment.payload_pointer.?));
    return payload.from_bits;
}

/// The monitor ref of a signal envelope (`down` only).
export fn zap_proc_envelope_signal_ref(envelope_handle: *anyopaque) callconv(.c) u64 {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    const payload: *const concurrency.SignalPayload = @ptrCast(@alignCast(envelope.fragment.payload_pointer.?));
    return payload.ref;
}

/// The reason term of a signal envelope.
export fn zap_proc_envelope_signal_reason(envelope_handle: *anyopaque) callconv(.c) u64 {
    const envelope: *mailbox_module.Envelope = @ptrCast(@alignCast(envelope_handle));
    const payload: *const concurrency.SignalPayload = @ptrCast(@alignCast(envelope.fragment.payload_pointer.?));
    return payload.reason_term;
}

// ---------------------------------------------------------------------------
// Tests — the kernel-side E2E proof of the intrinsic surface. The
// runtime-side smoke hook (`src/runtime.zig`, `ZAP_CONCURRENCY_SMOKE`)
// exercises the same round-trip through the extern mirror in a real
// gated-on binary.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Test-only manifest-manager FACTORY double for the kernel's OWN standalone
/// test binary. The PRODUCTION binding is the real `Memory.ARC` manager,
/// handed in by `src/runtime.zig`'s bootstrap; the kernel test binary has no
/// access to that fork-compiled object, so it drives the
/// `ManifestManagerBinding` adapter with this page-allocator core double
/// (clearly test-scoped, per the deliverable's "test-only double where a
/// std-allocator manager is genuinely needed" carve-out).
///
/// Unlike the Phase-2 shared-context double, this is a REAL per-instance
/// FACTORY: every `init` mints a fresh private `Context` (an arena over the
/// backing allocator) and every `deinit` wholesale-frees it — the exact
/// shape the production ARC manager has (`arcInit`/`arcDeinit`), so the
/// per-process-instance tests below exercise the same create/allocate/
/// wholesale-free lifecycle the real manager runs. Factory-wide accounting
/// (`init_total`/`deinit_total`/`live_context_count`/`live_bytes_total`) is
/// the leak-exactness oracle: a process that dies with still-live bytes must
/// see them reclaimed by ITS context's `deinit`, driving `live_bytes_total`
/// back to zero across spawn/die cycles.
const TestManagerCore = struct {
    /// One process's private heap: an arena plus its own live-byte count.
    const Context = struct {
        arena: std.heap.ArenaAllocator,
        live_bytes: usize,
    };

    // Factory-wide accounting across every context this double mints. ATOMIC
    // (P4-J1): under the M:N pool a wave's processes are minted and torn down on
    // DIFFERENT cores concurrently, so these shared counters are cross-thread —
    // a per-process context's OWN `live_bytes` stays non-atomic (touched only by
    // the one core running that process). The counters are test instrumentation;
    // the production per-process contexts are private and unaffected.
    var init_total: std.atomic.Value(usize) = .init(0);
    var deinit_total: std.atomic.Value(usize) = .init(0);
    var live_context_count: std.atomic.Value(usize) = .init(0);
    var live_bytes_total: std.atomic.Value(usize) = .init(0);

    /// Zero the factory accounting at the start of a per-instance test so its
    /// assertions start from a known baseline (called before any spawn — no
    /// concurrent core, so a plain store is fine).
    fn resetAccounting() void {
        init_total.store(0, .monotonic);
        deinit_total.store(0, .monotonic);
        live_context_count.store(0, .monotonic);
        live_bytes_total.store(0, .monotonic);
    }

    const core = ZapMemoryManagerCoreV1{
        .abi_major = 1,
        .abi_minor = 0,
        .size = @sizeOf(ZapMemoryManagerCoreV1),
        .declared_caps = 0,
        .init = initThunk,
        .deinit = deinitThunk,
        .allocate = allocateThunk,
        .deallocate = deallocateThunk,
        .get_capability_desc = nullCapabilityLookup,
    };

    /// Typed null capability lookup: `createProcessBinding` probes every
    /// spawned process's core for the descriptor-only `ARSR`/`STAT`
    /// capabilities (P6-J4), so a test core's slot must be CALLABLE with the
    /// real signature — an opaque placeholder would be undefined behavior at
    /// the first spawn. Answering null means "no capabilities" (spec §5.5).
    fn nullCapabilityLookup(context: *anyopaque, id: u32) callconv(.c) ?*const ZapCapabilityDescV1 {
        _ = context;
        _ = id;
        return null;
    }

    fn initThunk(options: ?*const anyopaque) callconv(.c) ?*anyopaque {
        _ = options;
        const context = backing_allocator.create(Context) catch return null;
        context.* = .{ .arena = std.heap.ArenaAllocator.init(backing_allocator), .live_bytes = 0 };
        _ = init_total.fetchAdd(1, .monotonic);
        _ = live_context_count.fetchAdd(1, .monotonic);
        return @ptrCast(context);
    }

    fn deinitThunk(context_pointer: *anyopaque) callconv(.c) void {
        const context: *Context = @ptrCast(@alignCast(context_pointer));
        // Wholesale free: the arena releases every still-live allocation in
        // one call — the leak-exact per-process teardown this double proves.
        std.debug.assert(live_bytes_total.load(.monotonic) >= context.live_bytes);
        _ = live_bytes_total.fetchSub(context.live_bytes, .monotonic);
        context.arena.deinit();
        backing_allocator.destroy(context);
        _ = deinit_total.fetchAdd(1, .monotonic);
        std.debug.assert(live_context_count.load(.monotonic) > 0);
        _ = live_context_count.fetchSub(1, .monotonic);
    }

    fn allocateThunk(context_pointer: *anyopaque, byte_length: usize, alignment: u32) callconv(.c) ?[*]u8 {
        const context: *Context = @ptrCast(@alignCast(context_pointer));
        const memory = context.arena.allocator().rawAlloc(
            byte_length,
            std.mem.Alignment.fromByteUnits(alignment),
            @returnAddress(),
        ) orelse return null;
        context.live_bytes += byte_length;
        _ = live_bytes_total.fetchAdd(byte_length, .monotonic);
        return memory;
    }

    fn deallocateThunk(context_pointer: *anyopaque, memory: [*]u8, byte_length: usize, alignment: u32) callconv(.c) void {
        const context: *Context = @ptrCast(@alignCast(context_pointer));
        context.arena.allocator().rawFree(memory[0..byte_length], std.mem.Alignment.fromByteUnits(alignment), @returnAddress());
        std.debug.assert(context.live_bytes >= byte_length);
        context.live_bytes -= byte_length;
        std.debug.assert(live_bytes_total.load(.monotonic) >= byte_length);
        _ = live_bytes_total.fetchSub(byte_length, .monotonic);
    }
};

/// Bind the kernel test double factory as the manifest manager — the
/// test-suite mirror of what `src/runtime.zig`'s bootstrap does with the
/// real ARC manager. Call after `zap_proc_runtime_init` in any test that
/// spawns.
fn bindTestManager() void {
    _ = zap_proc_bind_manager(@ptrCast(&TestManagerCore.core));
}

test "abi: per-process binding mints a fresh private context and wholesale-frees it at teardown" {
    // The section under test needs the runtime live so `createProcessBinding`
    // can allocate the per-process `ProcessManagerBinding` and the ledger is
    // available for the teardown path.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_bind_manager(@ptrCast(&TestManagerCore.core)));

    // Two spawns get two DISTINCT private contexts (the per-process model,
    // not a shared instance) — distinct bindings, each over its own context.
    const first = createProcessBinding(&TestManagerCore.core) orelse return error.TestUnexpectedResult;
    const second = createProcessBinding(&TestManagerCore.core) orelse return error.TestUnexpectedResult;
    try testing.expect(first.manager_state.? != second.manager_state.?);
    try testing.expect(processBinding(first.manager_state).context != processBinding(second.manager_state).context);
    try testing.expectEqual(@as(usize, 2), TestManagerCore.init_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 2), TestManagerCore.live_context_count.load(.monotonic));

    // Allocate into the first context and DELIBERATELY do not free it — the
    // killed-process shape whose live cells must be reclaimed wholesale.
    const block = first.allocate(48, .of(u64)) orelse return error.TestUnexpectedResult;
    block[0] = 0x5A;
    block[47] = 0xA5;
    try testing.expectEqual(@as(usize, 48), TestManagerCore.live_bytes_total.load(.monotonic));

    // heapByteCount is advisory 0 (no per-context query on the v1.0 core).
    try testing.expectEqual(@as(usize, 0), first.heapByteCount());

    // teardown is a REAL wholesale free (Phase 3): it reclaims the still-live
    // block and destroys the private context — no per-cell free needed.
    first.teardown();
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_bytes_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), TestManagerCore.deinit_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), TestManagerCore.live_context_count.load(.monotonic));

    // The second context is independent — untouched by the first's teardown.
    second.teardown();
    try testing.expectEqual(@as(usize, 2), TestManagerCore.deinit_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_context_count.load(.monotonic));
}

test "abi: per-process manager bindings pack densely, never one OS page per spawn" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();
    bindTestManager();

    // Every spawn mints one binding (`spawnAtWith`); 64 live ones are what 64
    // live processes hold.
    const binding_count = 64;
    var bindings: [binding_count]process_module.ManagerContext = undefined;
    var created_count: usize = 0;
    defer {
        for (bindings[0..created_count]) |binding| binding.teardown();
    }
    while (created_count < binding_count) : (created_count += 1) {
        bindings[created_count] = createProcessBinding(&TestManagerCore.core) orelse return error.TestUnexpectedResult;
    }

    const page_size = std.heap.pageSize();
    var distinct_pages: [binding_count]usize = undefined;
    var distinct_page_count: usize = 0;
    for (bindings) |binding| {
        const page_number = @intFromPtr(binding.manager_state.?) / page_size;
        if (std.mem.findScalar(usize, distinct_pages[0..distinct_page_count], page_number) == null) {
            distinct_pages[distinct_page_count] = page_number;
            distinct_page_count += 1;
        }
    }
    // 64 bindings of under 100 bytes each fit in a page or two. A page per
    // binding (an OS mapping per spawn, the D1 shape) spans 64.
    try testing.expect(distinct_page_count <= binding_count / 8);
}

test "abi: zap_proc_bind_manager validates the core ABI and gates spawn (no fallback arena)" {
    // Binding before init reports not_initialized.
    try testing.expectEqual(
        ZapProcStatus.not_initialized,
        zap_proc_bind_manager(@ptrCast(&TestManagerCore.core)),
    );

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();

    // A non-1 ABI major is rejected.
    const bad_core = ZapMemoryManagerCoreV1{
        .abi_major = 2,
        .abi_minor = 0,
        .size = @sizeOf(ZapMemoryManagerCoreV1),
        .declared_caps = 0,
        .init = TestManagerCore.initThunk,
        .deinit = TestManagerCore.deinitThunk,
        .allocate = TestManagerCore.allocateThunk,
        .deallocate = TestManagerCore.deallocateThunk,
        .get_capability_desc = TestManagerCore.nullCapabilityLookup,
    };
    try testing.expectEqual(
        ZapProcStatus.manager_abi_unsupported,
        zap_proc_bind_manager(@ptrCast(&bad_core)),
    );

    // Spawn is gated until a valid manager is bound.
    try testing.expectEqual(concurrency.Pid.invalid.toBits(), zap_proc_spawn(smokeReceiverEntry, null));
    bindTestManager();
    const pid_bits = zap_proc_spawn(smokeReceiverEntry, null);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    // The parked receiver is torn down by deinit (shutdownAllProcesses).
}

// -- per-spawn manager registry (plan item 3.1/3.3, P3-J3) ----------------------

/// A second test manager core reusing `TestManagerCore`'s per-instance factory
/// thunks + accounting but advertising REFCOUNTED capabilities (`declared_caps
/// = 0x1`). The registry/model-bit tests register two DISTINCT-MODEL managers
/// into one runtime and prove `zap_proc_spawn_at` selects the right one and
/// stamps each pid with its manager's reclamation model.
const test_refcounted_core = ZapMemoryManagerCoreV1{
    .abi_major = 1,
    .abi_minor = 0,
    .size = @sizeOf(ZapMemoryManagerCoreV1),
    .declared_caps = 0x1, // REFCOUNT_V1 → refcounted
    .init = TestManagerCore.initThunk,
    .deinit = TestManagerCore.deinitThunk,
    .allocate = TestManagerCore.allocateThunk,
    .deallocate = TestManagerCore.deallocateThunk,
    .get_capability_desc = TestManagerCore.nullCapabilityLookup,
};

test "abi: reclamationModelForCaps decodes the declared_caps axis encoding (pid model bits)" {
    // Name-for-name equivalent to `src/memory/elision.zig`'s `reclamationModel`
    // and the `src/memory/abi.zig` axis encoding — the plan item 3.3
    // correspondence seam the `pid_table` module doc reserves.
    try testing.expectEqual(pid_table.ReclamationModel.refcounted, reclamationModelForCaps(0x1)); // ARC
    try testing.expectEqual(pid_table.ReclamationModel.bulk_or_never, reclamationModelForCaps(0x0)); // Arena/NoOp/Leak
    try testing.expectEqual(pid_table.ReclamationModel.individual_no_refcount, reclamationModelForCaps(0x2)); // Tracking
    try testing.expectEqual(pid_table.ReclamationModel.traced, reclamationModelForCaps(0x4)); // GC
    // Reserved Axis-A code (0b11 << 1 = 0x6) maps conservatively to bulk_or_never.
    try testing.expectEqual(pid_table.ReclamationModel.bulk_or_never, reclamationModelForCaps(0x6));
    // Bit 0 dominates: a refcount manager decodes refcounted regardless of the field.
    try testing.expectEqual(pid_table.ReclamationModel.refcounted, reclamationModelForCaps(0x1 | 0x4));
}

test "abi: zap_proc_register_manager validates index range and core ABI" {
    try testing.expectEqual(
        ZapProcStatus.not_initialized,
        zap_proc_register_manager(1, @ptrCast(&TestManagerCore.core)),
    );
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();

    try testing.expectEqual(
        ZapProcStatus.manager_index_out_of_range,
        zap_proc_register_manager(MAX_MANAGER_SLOTS, @ptrCast(&TestManagerCore.core)),
    );

    const bad_core = ZapMemoryManagerCoreV1{
        .abi_major = 2,
        .abi_minor = 0,
        .size = @sizeOf(ZapMemoryManagerCoreV1),
        .declared_caps = 0,
        .init = TestManagerCore.initThunk,
        .deinit = TestManagerCore.deinitThunk,
        .allocate = TestManagerCore.allocateThunk,
        .deallocate = TestManagerCore.deallocateThunk,
        .get_capability_desc = TestManagerCore.nullCapabilityLookup,
    };
    try testing.expectEqual(
        ZapProcStatus.manager_abi_unsupported,
        zap_proc_register_manager(1, @ptrCast(&bad_core)),
    );
    // A newer minor than the kernel's own may rely on fields it does not have
    // (manager ABI §2.1).
    var newest_core = TestManagerCore.core;
    newest_core.abi_minor = 3;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&newest_core)));
    var newer_core = TestManagerCore.core;
    for ([_]u16{ 4, 99 }) |newer_minor| {
        newer_core.abi_minor = newer_minor;
        try testing.expectEqual(ZapProcStatus.manager_abi_unsupported, zap_proc_register_manager(1, @ptrCast(&newer_core)));
        try testing.expectEqual(ZapProcStatus.manager_abi_unsupported, zap_proc_bind_manager(@ptrCast(&newer_core)));
    }
    try testing.expectEqual(
        ZapProcStatus.ok,
        zap_proc_register_manager(1, @ptrCast(&TestManagerCore.core)),
    );
}

test "abi: zap_proc_spawn_at selects the registry manager and stamps the pid model bits" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();

    // Two DISTINCT-model managers in one runtime: slot 0 = manifest default
    // (bulk_or_never, caps=0x0), slot 1 = a refcounted manager (caps=0x1) —
    // the ARC-process + Arena-process shape a real 2-manager binary carries.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_bind_manager(@ptrCast(&TestManagerCore.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&test_refcounted_core)));

    var probe = PerProcessAllocProbe{ .byte_length = 32 };

    // Spawn under each manager; the pid carries the SELECTED manager's model.
    const bulk_pid_bits = zap_proc_spawn_at(perProcessAllocatingEntry, &probe, 0);
    try testing.expect(bulk_pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(pid_table.ReclamationModel.bulk_or_never, concurrency.Pid.fromBits(bulk_pid_bits).model);

    const refcounted_pid_bits = zap_proc_spawn_at(perProcessAllocatingEntry, &probe, 1);
    try testing.expect(refcounted_pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(pid_table.ReclamationModel.refcounted, concurrency.Pid.fromBits(refcounted_pid_bits).model);

    // An UNREGISTERED slot and an out-of-range index both fail the spawn (no
    // fallback — the no-fallbacks spawn gate).
    try testing.expectEqual(concurrency.Pid.invalid.toBits(), zap_proc_spawn_at(perProcessAllocatingEntry, &probe, 2));
    try testing.expectEqual(concurrency.Pid.invalid.toBits(), zap_proc_spawn_at(perProcessAllocatingEntry, &probe, MAX_MANAGER_SLOTS));

    // Drive both processes to completion; each allocated into its OWN private
    // context and was wholesale-freed leak-exact at teardown.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expectEqual(@as(usize, 2), probe.processes_run.load(.monotonic));
    try testing.expectEqual(@as(usize, 2), TestManagerCore.init_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 2), TestManagerCore.deinit_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_context_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_bytes_total.load(.monotonic));
}

// -- per-process private instances (plan item 3.1, P3-J1) -----------------------

/// Probe for the per-process-instance tests: each process body allocates
/// `byte_length` bytes into ITS OWN private manager context and deliberately
/// never frees it — the still-live-at-death shape the wholesale teardown must
/// reclaim. `processes_run` counts bodies that reached the allocation.
const PerProcessAllocProbe = struct {
    byte_length: usize,
    /// Bodies that reached the allocation. ATOMIC (P4-J1): the soak's wave of
    /// processes runs on different cores concurrently, so this shared counter is
    /// cross-thread.
    processes_run: std.atomic.Value(usize) = .init(0),
};

/// Allocate into this process's own private heap (through the PCB manager
/// context reached from the entry handle), then return — the normal-exit
/// path whose teardown wholesale-frees the never-freed block.
fn perProcessAllocatingEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PerProcessAllocProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    const block = context.record.pcb.manager.allocate(probe.byte_length, .of(u64)) orelse return;
    block[0] = 0x11;
    _ = probe.processes_run.fetchAdd(1, .monotonic);
}

/// Allocate into this process's own private heap, then park forever — the
/// killed-with-live-allocations shape torn down by `shutdownAllProcesses`.
fn allocateThenParkEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PerProcessAllocProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    const block = context.record.pcb.manager.allocate(probe.byte_length, .of(u64)) orelse return;
    block[0] = 0x22;
    _ = probe.processes_run.fetchAdd(1, .monotonic);
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    @panic("the allocating straggler must never receive a message");
}

/// Return on the first quantum — a driver process whose exit lets
/// `zap_proc_run_until_exit` return while a straggler stays parked.
fn immediateExitEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    _ = argument;
}

test "abi: each spawned process gets its own private context, wholesale-freed leak-exact at exit" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();
    bindTestManager();

    var probe = PerProcessAllocProbe{ .byte_length = 64 };
    const process_count: usize = 8;
    var index: usize = 0;
    while (index < process_count) : (index += 1) {
        const pid_bits = zap_proc_spawn(perProcessAllocatingEntry, &probe);
        try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    }
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Every process ran and allocated into its OWN private context — one
    // context minted per spawn (NOT a shared instance).
    try testing.expectEqual(process_count, probe.processes_run.load(.monotonic));
    try testing.expectEqual(process_count, TestManagerCore.init_total.load(.monotonic));
    // Every process's context was wholesale-freed at its teardown, reclaiming
    // the never-freed 64-byte block — leak-exact, zero residue.
    try testing.expectEqual(process_count, TestManagerCore.deinit_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_context_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_bytes_total.load(.monotonic));
}

// -- socket fd lifecycle: the offloaded-op kill-orphan (HIGH-1) ---------------
//
// These use OS-level fd accounting — not `Socket.live_count` — because the leak
// they guard is INVISIBLE to the domain: an fd produced by an offloaded
// connect/accept but killed BEFORE the fiber continuation registers it into the
// domain (`domain.open` never ran) is an orphaned OS fd the domain never
// counted. `fcntl(F_GETFD)` sees the raw OS fd directly.

/// Count currently-open fds in the low fd range (posix). `fcntl(F_GETFD)`
/// succeeds for an open fd, fails `EBADF` for a closed one — an exact open-fd
/// count for before/after leak accounting.
fn abiCountOpenFds() usize {
    switch (comptime builtin.os.tag) {
        .windows, .wasi => return 0,
        else => {
            var count: usize = 0;
            var fd: std.posix.fd_t = 0;
            while (fd < 4096) : (fd += 1) {
                const rc = std.posix.system.fcntl(fd, std.posix.F.GETFD, @as(usize, 0));
                if (std.posix.errno(rc) == .SUCCESS) count += 1;
            }
            return count;
        },
    }
}

/// Whether a specific fd is currently open in the OS (posix).
fn abiFdIsOpen(fd: concurrency.socket_io.Fd) bool {
    switch (comptime builtin.os.tag) {
        .windows, .wasi => return false,
        else => {
            const rc = std.posix.system.fcntl(@intCast(fd), std.posix.F.GETFD, @as(usize, 0));
            return std.posix.errno(rc) == .SUCCESS;
        },
    }
}

const SocketPendingProbe = struct {
    /// The real fd the parker opened and parked in its PCB pending slot, or
    /// `-1` when the listen failed. Written before the parker parks.
    fd: std.atomic.Value(concurrency.socket_io.Fd) = .init(-2),
    /// Bumped once the parker has opened + stashed + is about to park.
    opened: std.atomic.Value(usize) = .init(0),
};

/// Simulates the state a kill-during-offload leaves: a process that produced a
/// real socket fd on the (would-be) pool thread and recorded it in its PCB
/// pending slot (exactly what `socket*BlockingTrampoline` does before
/// re-attach), registered the socket-sweep node (as the on-core pre-offload
/// step does), but was torn down BEFORE the fiber continuation could promote
/// the fd into the domain+ledger. Only the teardown socket-sweep can reclaim
/// the fd. Parks so the test can kill it in that exact state.
fn socketPendingParkerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SocketPendingProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    const listen_outcome = concurrency.socket_io.listenIp4(.{ 127, 0, 0, 1 }, 0, 1);
    if (listen_outcome.reason == .ok) {
        // Park the produced fd in the teardown-visible slot WITHOUT promoting it
        // into the domain (no `domain.open`) — invisible to `live_count`.
        context.socketPendingFdSlot().* = listen_outcome.fd;
        probe.fd.store(listen_outcome.fd, .release);
    } else {
        probe.fd.store(-1, .release);
    }
    // The socket-sweep node is registered before the (would-be) offload.
    context.ensureSocketSweep(socketSweepDestructor);
    _ = probe.opened.fetchAdd(1, .release);
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    @panic("the parked socket-pending worker must never receive a message");
}

test "abi: a killed process reclaims its in-flight (un-promoted) socket fd — HIGH-1 offload-orphan fix" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;

    var probe = SocketPendingProbe{};
    const parker_bits = zap_proc_spawn(socketPendingParkerEntry, &probe);
    try testing.expect(parker_bits != concurrency.Pid.invalid.toBits());
    const driver_bits = zap_proc_spawn(immediateExitEntry, null);
    try testing.expect(driver_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(driver_bits));

    // The parker opened a REAL fd and parked it in its PCB pending slot without
    // promoting it into the domain (HIGH-1's window). It is OPEN in the OS…
    try testing.expectEqual(@as(usize, 1), probe.opened.load(.acquire));
    const pending_fd = probe.fd.load(.acquire);
    try testing.expect(pending_fd >= 0);
    try testing.expect(abiFdIsOpen(pending_fd));
    // …the OS sees exactly one more fd…
    try testing.expectEqual(fd_baseline + 1, abiCountOpenFds());
    // …yet `live_count` is UNCHANGED — the leak is invisible to the domain,
    // which is exactly why OS-level accounting is required to catch it.
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);

    // Program shutdown KILLS the parker. Its teardown drop-list runs the
    // socket-sweep, which MUST close the un-promoted pending fd — the HIGH-1
    // reclamation. (Without the sweep closing the pending slot the fd stays
    // open here and this test fails.)
    zap_proc_runtime_deinit();
    runtime_live = false;

    try testing.expect(!abiFdIsOpen(pending_fd)); // fcntl → EBADF: reclaimed
    try testing.expectEqual(fd_baseline, abiCountOpenFds()); // back to baseline
}

test "abi: repeated kill-during-offload cycles never accumulate fds (no fd-exhaustion DoS)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;

    // Many cycles of "produce an in-flight fd, then KILL before promotion". If
    // any cycle orphaned its fd, the OS fd count would climb monotonically — a
    // supervisor/attacker-driven kill loop exhausting the process's fds. The
    // fd count instead returns to a fixed baseline every cycle.
    const cycles: usize = 40;
    var baseline: usize = 0;
    var cycle: usize = 0;
    while (cycle < cycles) : (cycle += 1) {
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
        bindTestManager();

        var probe = SocketPendingProbe{};
        const parker_bits = zap_proc_spawn(socketPendingParkerEntry, &probe);
        try testing.expect(parker_bits != concurrency.Pid.invalid.toBits());
        const driver_bits = zap_proc_spawn(immediateExitEntry, null);
        try testing.expect(driver_bits != concurrency.Pid.invalid.toBits());
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(driver_bits));
        try testing.expect(probe.fd.load(.acquire) >= 0);

        // Deinit kills the parked worker; the socket-sweep closes its pending fd.
        zap_proc_runtime_deinit();

        // Capture the baseline after the first full cycle (any one-time runtime
        // fd is now accounted); every later cycle must return to it — no
        // accumulation.
        if (cycle == 0) baseline = abiCountOpenFds();
        try testing.expectEqual(baseline, abiCountOpenFds());
    }
}

/// The observations a bounded-accept worker records: the handle
/// `zap_socket_accept_timeout` returned (invalid on timeout), the resulting
/// `last_error`, and whether the worker completed.
const SocketAcceptTimeoutProbe = struct {
    accept_bits: u64 = 0xdead_beef,
    last_error: i32 = std.math.minInt(i32),
    ran: bool = false,
};

/// Worker: open a loopback listener, then `accept` it with a SHORT deadline and
/// NOTHING connecting. The bounded accept must return the invalid handle with
/// `last_error == timed_out` (never park forever), and — having produced no fd —
/// leak nothing. Closes the listener so the only surviving fd would be a leaked
/// accept.
fn socketAcceptTimeoutProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SocketAcceptTimeoutProbe = @ptrCast(@alignCast(argument.?));
    const listen_bits = zap_socket_listen(process, 127, 0, 0, 1, 0, 4);
    if (listen_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.accept_bits = zap_socket_accept_timeout(process, listen_bits, 150);
    probe.last_error = zap_socket_last_error(process);
    _ = zap_socket_close(process, listen_bits);
    probe.ran = true;
}

test "abi: zap_socket_accept_timeout with no connection TIMES OUT (invalid handle, etimedout), leaking no fd" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;

    var probe = SocketAcceptTimeoutProbe{};
    const worker_bits = zap_proc_spawn(socketAcceptTimeoutProbeEntry, &probe);
    try testing.expect(worker_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(worker_bits));

    // It ran to completion (never parked forever), returned the invalid handle,
    // and recorded the timed_out reason (Reason code 2 → Zap `:etimedout`).
    try testing.expect(probe.ran);
    try testing.expectEqual(concurrency.SocketHandle.invalid.toBits(), probe.accept_bits);
    try testing.expectEqual(@as(i32, @intFromEnum(concurrency.socket_io.Reason.timed_out)), probe.last_error);
    // No fd was ever accepted; both oracles are back at baseline — a bounded
    // accept that times out cannot leak an fd (no DoS surface).
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

// ---------------------------------------------------------------------------
// Cross-process socket handoff (Phase S3) — the crash matrix at the kernel
// level. These are the socket twin of the Blob moved-envelope reclaim tests
// (`send_flight to a dead pid`, `drained at receiver teardown`, `delivered +
// taken`), driving the REAL `zap_socket_handoff_send`/`zap_socket_adopt`
// pair over real loopback listener fds. Every window asserts EXACTLY-ONCE fd
// close through two independent oracles: `zap_socket_live_count` (the domain
// slot) returning to baseline AND `abiCountOpenFds()` (the OS) staying flat.
// A leak leaves both above baseline; a double-close is structurally excluded
// (the generation bump makes the second `domain.close` a no-op).
// ---------------------------------------------------------------------------

/// Shared state threaded between a handoff sender and receiver (single-
/// scheduler tests, driver-thread only — plain fields, no atomics, exactly
/// like `MovedAdoptProbe`).
const SocketHandoffProbe = struct {
    receiver_pid_bits: u64 = 0,
    /// The sender's ORIGINAL handle bits (pre-move; stale after the handoff).
    sender_old_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
    /// The receiver's post-move `zap_socket_close` on the sender's OLD bits —
    /// must be `socket_not_owned` (the sender relinquished + generation bumped).
    sender_stale_close_status: i32 = std.math.minInt(i32),
    /// The SUCCESSOR bits the receiver adopted (0 until adopted).
    receiver_adopted_bits: u64 = 0,
    /// The receiver's `zap_socket_is_live` on the adopted handle (1 = it owns a
    /// live socket — it "uses" the socket).
    receiver_is_live: i32 = -1,
    receiver_ran: bool = false,
};

/// Sender: open a loopback listener (a real fd + domain slot it owns), hand it
/// off to the receiver, then observe that its OLD handle is stale.
fn handoffSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SocketHandoffProbe = @ptrCast(@alignCast(argument.?));
    const listen_bits = zap_socket_listen(process, 127, 0, 0, 1, 0, 4);
    probe.sender_old_bits = listen_bits;
    if (listen_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.send_status = zap_socket_handoff_send(process, probe.receiver_pid_bits, listen_bits);
    probe.sender_stale_close_status = zap_socket_close(process, listen_bits);
}

/// Receiver: park, take the moved flight cell, ADOPT it (re-parent into this
/// process's ledger), confirm it now owns a live socket, then CLOSE it (so the
/// delivered+adopted variant is leak-exact without relying on teardown).
fn handoffAdoptReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SocketHandoffProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    const moved_root = zap_proc_envelope_take_flight(envelope) orelse
        @panic("handoff receiver expected a socket FLIGHT envelope, got another payload");
    const adopted = zap_socket_adopt(process, moved_root);
    probe.receiver_adopted_bits = adopted;
    probe.receiver_is_live = zap_socket_is_live(process, adopted);
    zap_proc_envelope_free(process, envelope);
    _ = zap_socket_close(process, adopted);
    probe.receiver_ran = true;
}

test "abi: a socket handed off is DELIVERED and ADOPTED — the receiver's ledger owns it, the sender's old handle is stale, leak-exact" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;

    var probe = SocketHandoffProbe{};
    const receiver_bits = zap_proc_spawn(handoffAdoptReceiverEntry, &probe);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(handoffSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Delivered, adopted, and the receiver observed it owns a LIVE socket.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.receiver_ran);
    try testing.expect(probe.sender_old_bits != concurrency.SocketHandle.invalid.toBits());
    try testing.expect(probe.receiver_adopted_bits != concurrency.SocketHandle.invalid.toBits());
    try testing.expectEqual(@as(i32, 1), probe.receiver_is_live);
    // The SUCCESSOR differs from the sender's old bits (the generation bumped).
    try testing.expect(probe.receiver_adopted_bits != probe.sender_old_bits);
    // The sender's post-move op on the OLD handle is rejected — stale everywhere.
    try testing.expectEqual(ZapProcStatus.socket_not_owned, probe.sender_stale_close_status);
    // Exactly-once close: the receiver closed the (one) socket → both oracles
    // back to baseline (one fd opened by the sender, closed by the receiver).
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

/// Receiver that receives exactly ONE plain marker then exits — leaving a
/// later-queued moved socket envelope for the teardown mailbox drain.
fn handoffDrainReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
}

/// Sender for the teardown-drain window: send a plain marker FIRST (pairwise
/// FIFO — the receiver consumes it and exits), then hand off the socket, which
/// stays queued at the receiver's death.
fn handoffDrainSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SocketHandoffProbe = @ptrCast(@alignCast(argument.?));
    const listen_bits = zap_socket_listen(process, 127, 0, 0, 1, 0, 4);
    probe.sender_old_bits = listen_bits;
    if (listen_bits == concurrency.SocketHandle.invalid.toBits()) return;
    _ = zap_proc_send(process, probe.receiver_pid_bits, "m", 1);
    probe.send_status = zap_socket_handoff_send(process, probe.receiver_pid_bits, listen_bits);
}

test "abi: an in-flight handoff whose receiver DIES before adopting is reclaimed EXACTLY ONCE by the teardown mailbox drain" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;

    var probe = SocketHandoffProbe{};
    const receiver_bits = zap_proc_spawn(handoffDrainReceiverEntry, null);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(handoffDrainSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Delivered; the receiver exited before adopting, so the moved socket
    // envelope was drained at its teardown → `socketFlightReclaim` closed the
    // fd exactly once. The sender relinquished BEFORE the enqueue, so its own
    // sweep closed nothing (disjoint windows). Both oracles at baseline: no
    // leak, and (generation bump) no double-close.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

/// Sender that hands the socket to a DEAD (forged) pid — the dead-letter undo
/// must close the fd.
fn handoffDeadLetterSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SocketHandoffProbe = @ptrCast(@alignCast(argument.?));
    const listen_bits = zap_socket_listen(process, 127, 0, 0, 1, 0, 4);
    probe.sender_old_bits = listen_bits;
    if (listen_bits == concurrency.SocketHandle.invalid.toBits()) return;
    const forged = concurrency.Pid{ .slot = 7, .generation = 999, .model = .refcounted, .node = 0 };
    probe.send_status = zap_socket_handoff_send(process, forged.toBits(), listen_bits);
    probe.sender_stale_close_status = zap_socket_close(process, listen_bits);
}

test "abi: a socket handed off to a DEAD pid dead-letters and the sender undo CLOSES the fd (a dead-lettered socket is not leaked)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;

    var probe = SocketHandoffProbe{};
    const sender_bits = zap_proc_spawn(handoffDeadLetterSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Nothing consumed the flight cell (dead pid) → the sender undo closed the
    // domain slot AND the fd. The old handle is stale (relinquished + closed).
    try testing.expectEqual(ZapProcStatus.dead_lettered, probe.send_status);
    try testing.expectEqual(ZapProcStatus.socket_not_owned, probe.sender_stale_close_status);
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

test "abi: a handoff survives the SENDER's death — the receiver adopts and uses the socket after the sender has exited (in-flight A-dies window)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;

    var probe = SocketHandoffProbe{};
    const receiver_bits = zap_proc_spawn(handoffAdoptReceiverEntry, &probe);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(handoffSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    // Drive the SENDER to full exit FIRST — it opens the socket, hands it off
    // (relinquish-before-enqueue), and dies. The moved envelope is already in
    // the receiver's mailbox and must survive the sender's teardown (which
    // drains only the SENDER's mailbox + its now-empty ledger).
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(sender_bits));
    // Now let the receiver run: it adopts from the dead sender's envelope, uses
    // the socket (is_live), and closes it.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.receiver_ran);
    try testing.expectEqual(@as(i32, 1), probe.receiver_is_live);
    // Leak-exact: the fd survived the sender's death (its sweep skipped the
    // relinquished handle) and the receiver closed it exactly once.
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

// ---------------------------------------------------------------------------
// Pending TLS server connections across processes — `zap_socket_tls_transport_
// accept` in an acceptor, `zap_socket_tls_server_handshake` in the handler the
// pending socket was moved to. These pin the shared configuration's lifetime
// where it is hardest to get right: the LISTENER is closed by its own process
// while a connection it accepted is mid-handshake on a blocking-pool thread in
// another process. Evidence is the live-configuration counter plus the
// production allocator itself: a configuration freed early is UNMAPPED (page
// allocator), so a handshake still reading it would fault.
// ---------------------------------------------------------------------------

/// Observations shared by the acceptor process, the handler process (whose
/// handshake runs on a blocking-pool thread), the plain TLS client thread and
/// the test thread — atomics, since all four touch it concurrently.
const PendingHandshakeProbe = struct {
    handler_pid_bits: std.atomic.Value(u64) = .init(0),
    acceptor_pid_bits: std.atomic.Value(u64) = .init(0),
    listener_port: std.atomic.Value(u16) = .init(0),
    /// Set by the acceptor once it has closed the listener.
    listener_closed: std.atomic.Value(bool) = .init(false),
    configs_live_before_listener_close: std.atomic.Value(i64) = .init(-1),
    configs_live_after_listener_close: std.atomic.Value(i64) = .init(-1),
    /// The handler's `recv` on the still-pending socket (the refusal status).
    pending_recv_status: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
    handshake_status: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
    configs_live_after_handshake: std.atomic.Value(i64) = .init(-1),
    client_reason: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
};

/// The acceptor: bind the fixture TLS listener, accept ONE connection pending,
/// move it to the handler, wait for the handler's word that its handshake is
/// starting, then close the listener — while that handshake waits, on a
/// blocking-pool thread, for a ClientHello the client holds back.
fn pendingHandshakeAcceptorEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PendingHandshakeProbe = @ptrCast(@alignCast(argument.?));
    probe.acceptor_pid_bits.store(zap_proc_self(process), .release);
    const cert_pem = concurrency.socket_io.test_ec_cert_pem;
    const key_pem = concurrency.socket_io.test_ec_key_pem;
    const no_alpn: []const u8 = "";
    const listener_bits = zap_socket_tls_listen(process, 127, 0, 0, 1, 0, 4, cert_pem.ptr, cert_pem.len, key_pem.ptr, key_pem.len, no_alpn.ptr, no_alpn.len);
    if (listener_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.listener_port.store(@intCast(zap_socket_local_port(process, listener_bits)), .release);
    const pending_bits = zap_socket_tls_transport_accept(process, listener_bits, 5000, 5000);
    if (pending_bits == concurrency.SocketHandle.invalid.toBits()) {
        _ = zap_socket_close(process, listener_bits);
        return;
    }
    _ = zap_socket_handoff_send(process, probe.handler_pid_bits.load(.acquire), pending_bits);
    // The handler's "handshake starting" message: after it, the handler's next
    // act is the offloaded handshake.
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    zap_proc_envelope_free(process, zap_proc_receive_park(process, &payload_pointer, &payload_len));
    probe.configs_live_before_listener_close.store(concurrency.socket_io.tlsServerConfigLiveCount(), .release);
    _ = zap_socket_close(process, listener_bits);
    probe.configs_live_after_listener_close.store(concurrency.socket_io.tlsServerConfigLiveCount(), .release);
    probe.listener_closed.store(true, .release);
}

/// The handler: adopt the pending socket, check that a `recv` on it is refused,
/// tell the acceptor the handshake is starting, run it (offloaded), and record
/// the outcome and the live-configuration count after it.
fn pendingHandshakeHandlerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PendingHandshakeProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    const moved_root = zap_proc_envelope_take_flight(envelope) orelse
        @panic("pending-handshake handler expected a socket FLIGHT envelope");
    const adopted = zap_socket_adopt(process, moved_root);
    zap_proc_envelope_free(process, envelope);

    var chunk_pointer: ?[*]const u8 = null;
    _ = zap_socket_recv(process, adopted, 0, 100, &chunk_pointer);
    probe.pending_recv_status.store(zap_socket_recv_status(process), .release);

    const handshake_starting: u8 = 1;
    _ = zap_proc_send(process, probe.acceptor_pid_bits.load(.acquire), @ptrCast(&handshake_starting), 1);
    probe.handshake_status.store(zap_socket_tls_server_handshake(process, adopted), .release);
    probe.configs_live_after_handshake.store(concurrency.socket_io.tlsServerConfigLiveCount(), .release);
    _ = zap_socket_close(process, adopted);
}

/// The client (a plain thread): connect, hold the ClientHello back until the
/// acceptor has closed the listener and the handler's handshake has had time to
/// park on its pool thread, then complete a TLS handshake (verification off —
/// the self-signed fixture) and close.
fn pendingHandshakeClient(probe: *PendingHandshakeProbe) void {
    var port = probe.listener_port.load(.acquire);
    while (port == 0) : (port = probe.listener_port.load(.acquire)) abiSleepNanoseconds(std.time.ns_per_ms);
    const connected = concurrency.socket_io.connectIp4(.{ 127, 0, 0, 1 }, port, 5000, null);
    if (connected.reason != .ok) {
        probe.client_reason.store(@intFromEnum(connected.reason), .release);
        return;
    }
    defer concurrency.socket_io.closeFd(connected.fd);
    while (!probe.listener_closed.load(.acquire)) abiSleepNanoseconds(std.time.ns_per_ms);
    abiSleepNanoseconds(100 * std.time.ns_per_ms);
    const session = concurrency.socket_io.tlsSessionCreate(connected.fd, 5000, null) orelse {
        probe.client_reason.store(@intFromEnum(concurrency.socket_io.Reason.out_of_memory), .release);
        return;
    };
    defer concurrency.socket_io.tlsFreeSession(session);
    const reason = concurrency.socket_io.tlsHandshake(session, .{ .dns = "localhost" }, null, 5000, null, true);
    probe.client_reason.store(@intFromEnum(reason), .release);
}

test "abi: a TLS listener closed while a connection it accepted is mid-handshake on a blocking-pool thread keeps the shared configuration alive for that handshake, which completes; the last release frees it" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;
    const configs_baseline = concurrency.socket_io.tlsServerConfigLiveCount();

    var probe = PendingHandshakeProbe{};
    const handler_bits = zap_proc_spawn(pendingHandshakeHandlerEntry, &probe);
    try testing.expect(handler_bits != concurrency.Pid.invalid.toBits());
    probe.handler_pid_bits.store(handler_bits, .release);
    const acceptor_bits = zap_proc_spawn(pendingHandshakeAcceptorEntry, &probe);
    try testing.expect(acceptor_bits != concurrency.Pid.invalid.toBits());
    const client = try std.Thread.spawn(.{}, pendingHandshakeClient, .{&probe});
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    client.join();

    // A recv on the pending socket was refused (no session, no byte read).
    try testing.expectEqual(@as(i32, @intFromEnum(concurrency.socket_io.Reason.tls_handshake_pending)), probe.pending_recv_status.load(.acquire));
    // One configuration, shared by the listener and the pending connection;
    // closing the listener dropped only the listener's reference.
    try testing.expectEqual(configs_baseline + 1, probe.configs_live_before_listener_close.load(.acquire));
    try testing.expectEqual(configs_baseline + 1, probe.configs_live_after_listener_close.load(.acquire));
    // The handshake ran AFTER the listener closed (the ClientHello was held back
    // until then) against the still-live configuration, and completed on both
    // ends; completing released the last reference.
    try testing.expectEqual(@as(i32, 0), probe.handshake_status.load(.acquire));
    try testing.expectEqual(@as(i32, @intFromEnum(concurrency.socket_io.Reason.ok)), probe.client_reason.load(.acquire));
    try testing.expectEqual(configs_baseline, probe.configs_live_after_handshake.load(.acquire));
    try testing.expectEqual(configs_baseline, concurrency.socket_io.tlsServerConfigLiveCount());
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

/// A handler that adopts a pending socket and exits WITHOUT completing or
/// closing it: its teardown's socket sweep must close it and release its
/// configuration reference.
fn pendingDropperEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    const moved_root = zap_proc_envelope_take_flight(envelope) orelse
        @panic("pending dropper expected a socket FLIGHT envelope");
    _ = zap_socket_adopt(process, moved_root);
    zap_proc_envelope_free(process, envelope);
}

/// The acceptor of the sweep cell: listen, accept one connection pending, move
/// it to the dropper, close the listener, and record the live-configuration
/// count once the listener is gone.
fn pendingSweepAcceptorEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PendingHandshakeProbe = @ptrCast(@alignCast(argument.?));
    const cert_pem = concurrency.socket_io.test_ec_cert_pem;
    const key_pem = concurrency.socket_io.test_ec_key_pem;
    const no_alpn: []const u8 = "";
    const listener_bits = zap_socket_tls_listen(process, 127, 0, 0, 1, 0, 4, cert_pem.ptr, cert_pem.len, key_pem.ptr, key_pem.len, no_alpn.ptr, no_alpn.len);
    if (listener_bits == concurrency.SocketHandle.invalid.toBits()) return;
    const port: u16 = @intCast(zap_socket_local_port(process, listener_bits));
    // Connect from this process (the backlog completes it), then accept pending.
    const client_bits = zap_socket_connect(process, 127, 0, 0, 1, port, 5000);
    const pending_bits = zap_socket_tls_transport_accept(process, listener_bits, 5000, 5000);
    _ = zap_socket_handoff_send(process, probe.handler_pid_bits.load(.acquire), pending_bits);
    _ = zap_socket_close(process, listener_bits);
    probe.configs_live_after_listener_close.store(concurrency.socket_io.tlsServerConfigLiveCount(), .release);
    _ = zap_socket_close(process, client_bits);
}

test "abi: a pending TLS server connection whose owner dies without completing it is closed by the owner's teardown, releasing the configuration's last reference" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;
    const configs_baseline = concurrency.socket_io.tlsServerConfigLiveCount();

    var probe = PendingHandshakeProbe{};
    const dropper_bits = zap_proc_spawn(pendingDropperEntry, null);
    try testing.expect(dropper_bits != concurrency.Pid.invalid.toBits());
    probe.handler_pid_bits.store(dropper_bits, .release);
    const acceptor_bits = zap_proc_spawn(pendingSweepAcceptorEntry, &probe);
    try testing.expect(acceptor_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // The listener closed while the dropper still held the pending socket, so
    // the configuration was still alive then; the dropper's teardown sweep
    // closed the socket and released the last reference.
    try testing.expectEqual(configs_baseline + 1, probe.configs_live_after_listener_close.load(.acquire));
    try testing.expectEqual(configs_baseline, concurrency.socket_io.tlsServerConfigLiveCount());
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

// ---------------------------------------------------------------------------
// What a TLS handshake leaves on its process's fiber stack. The server
// handshake is the deepest call a process makes (`tls.Server.init`'s frame is
// ~544 KiB, every page of it touched by stack probing) and std.crypto's
// signing routines leave key-derived values in their frames. Once the
// handshake returns, all of that is dead stack below the process's stack
// pointer: it must neither stay resident for the connection's whole life nor
// keep a copy of the private key.
// ---------------------------------------------------------------------------

/// Observations of the handshake-residue cells, shared by the TLS server
/// process and the plain TLS client thread.
const HandshakeStackResidueProbe = struct {
    listener_port: std.atomic.Value(u16) = .init(0),
    handshake_status: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
    client_reason: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
    /// How many bytes of dead stack the server process scanned below its
    /// stack pointer after its handshake.
    scanned_bytes: std.atomic.Value(usize) = .init(0),
    /// How many of those bytes were resident.
    resident_bytes: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    /// How many copies of the private key's secret scalar they held.
    key_copies: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
};

/// The P-256 secret scalar of the fixture key (`socket_io.test_ec_key_pem`;
/// bytes 7..39 of its SEC1 DER): the bytes a scan of dead stack looks for.
const fixture_private_key_scalar = [32]u8{
    0xb1, 0x4e, 0x79, 0x23, 0x4f, 0x2b, 0x35, 0x06, 0x1a, 0xd6, 0x41, 0xd7, 0x10, 0x61, 0xc2, 0x22,
    0x9d, 0x8f, 0x9a, 0x1f, 0x59, 0x9f, 0x1e, 0xaa, 0x9a, 0x2e, 0xcb, 0xed, 0xc8, 0xfe, 0x1e, 0xb4,
};

/// How far below the measuring frame the RESIDENCY check stops: the pages the
/// discard keeps mapped (the SP page and a cushion page) plus the shallow
/// frames the handshake's caller and the measurement itself still use — far
/// less than the handshake's depth. The key scan needs no such margin: the
/// discard zeroes the cushion's dead bytes too, so it searches right up to
/// its own frame (`countKeyCopiesBelowOwnFrame`).
const dead_stack_scan_margin: usize = 128 * 1024;

/// Count the copies of the fixture key's secret scalar in the calling
/// process's dead stack, from the bottom of its usable range up to just
/// below this function's own (tiny) frame — every byte no live frame holds.
/// The comparison is an explicit loop against the global scalar, calling
/// nothing: a search routine's frame would sit inside the region being
/// searched, and a Debug build's routine spills the needle into it, so the
/// scan would find its own copy.
noinline fn countKeyCopiesBelowOwnFrame(usable_start: usize) usize {
    const own_frame_allowance: usize = 1024;
    const region_end = @frameAddress() - own_frame_allowance;
    if (region_end <= usable_start) return 0;
    const region_start: [*]const u8 = @ptrFromInt(usable_start);
    const region = region_start[0 .. region_end - usable_start];
    const needle_length = fixture_private_key_scalar.len;
    var copies: usize = 0;
    var offset: usize = 0;
    while (offset + needle_length <= region.len) : (offset += 1) {
        var matched: usize = 0;
        while (matched < needle_length and region[offset + matched] == fixture_private_key_scalar[matched]) : (matched += 1) {}
        if (matched == needle_length) copies += 1;
    }
    return copies;
}

/// Measure the dead stack below the CALLING process's current frame, as the
/// process itself sees it right after a key operation returned: first how
/// much of it is resident (`mincore`, which faults nothing in), then how many
/// copies of the fixture key's secret scalar it holds (the read faults
/// untouched pages in as zero pages, so it runs second).
noinline fn measureDeadStackForTest(process: *anyopaque, probe: *HandshakeStackResidueProbe) void {
    const usable = contextFromHandle(process).record.pcb.fiber.stack.usable();
    const page = std.heap.pageSize();
    const usable_start = @intFromPtr(usable.ptr);
    const region_end = std.mem.alignBackward(usize, @frameAddress(), page) - dead_stack_scan_margin;
    if (region_end <= usable_start) return;
    const region = usable[0 .. region_end - usable_start];
    probe.scanned_bytes.store(region.len, .release);

    var residency: [1024]u8 = undefined;
    const page_count = region.len / page;
    if (page_count > residency.len) return;
    const mincore_status = switch (builtin.os.tag) {
        .linux => std.os.linux.mincore(@ptrCast(@alignCast(region.ptr)), region.len, &residency),
        else => @as(usize, @bitCast(@as(isize, std.c.mincore(@ptrCast(@alignCast(region.ptr)), region.len, &residency)))),
    };
    if (mincore_status != 0) return;
    var resident_pages: usize = 0;
    for (residency[0..page_count]) |page_state| resident_pages += page_state & 1;
    probe.resident_bytes.store(resident_pages * page, .release);
    probe.key_copies.store(countKeyCopiesBelowOwnFrame(usable_start), .release);
}

/// The listener process: bind the fixture TLS listener — its private key is
/// parsed on-core, on this process's stack — then measure the dead stack the
/// parse left, and close.
fn listenKeyResidueEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HandshakeStackResidueProbe = @ptrCast(@alignCast(argument.?));
    const cert_pem = concurrency.socket_io.test_ec_cert_pem;
    const key_pem = concurrency.socket_io.test_ec_key_pem;
    const no_alpn: []const u8 = "";
    const listener_bits = zap_socket_tls_listen(process, 127, 0, 0, 1, 0, 4, cert_pem.ptr, cert_pem.len, key_pem.ptr, key_pem.len, no_alpn.ptr, no_alpn.len);
    if (listener_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.handshake_status.store(0, .release);
    measureDeadStackForTest(process, probe);
    _ = zap_socket_close(process, listener_bits);
}

test "abi: Tls.listen's on-core key parse leaves no copy of the private key in its process's dead stack" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = HandshakeStackResidueProbe{};
    const listener_bits = zap_proc_spawn(listenKeyResidueEntry, &probe);
    try testing.expect(listener_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(@as(i32, 0), probe.handshake_status.load(.acquire));
    try testing.expectEqual(@as(usize, 0), probe.key_copies.load(.acquire));
}

/// The server process: bind the fixture TLS listener, accept one connection
/// pending, complete its handshake HERE, then measure the dead stack it left.
fn handshakeStackResidueServerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HandshakeStackResidueProbe = @ptrCast(@alignCast(argument.?));
    const cert_pem = concurrency.socket_io.test_ec_cert_pem;
    const key_pem = concurrency.socket_io.test_ec_key_pem;
    const no_alpn: []const u8 = "";
    const listener_bits = zap_socket_tls_listen(process, 127, 0, 0, 1, 0, 4, cert_pem.ptr, cert_pem.len, key_pem.ptr, key_pem.len, no_alpn.ptr, no_alpn.len);
    if (listener_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.listener_port.store(@intCast(zap_socket_local_port(process, listener_bits)), .release);
    const pending_bits = zap_socket_tls_transport_accept(process, listener_bits, 5000, 5000);
    if (pending_bits != concurrency.SocketHandle.invalid.toBits()) {
        probe.handshake_status.store(zap_socket_tls_server_handshake(process, pending_bits), .release);
        measureDeadStackForTest(process, probe);
        _ = zap_socket_close(process, pending_bits);
    }
    _ = zap_socket_close(process, listener_bits);
}

/// The client (a plain thread): connect and complete a TLS handshake
/// (verification off — the self-signed fixture), then close.
fn handshakeStackResidueClient(probe: *HandshakeStackResidueProbe) void {
    var port = probe.listener_port.load(.acquire);
    while (port == 0) : (port = probe.listener_port.load(.acquire)) abiSleepNanoseconds(std.time.ns_per_ms);
    const connected = concurrency.socket_io.connectIp4(.{ 127, 0, 0, 1 }, port, 5000, null);
    if (connected.reason != .ok) {
        probe.client_reason.store(@intFromEnum(connected.reason), .release);
        return;
    }
    defer concurrency.socket_io.closeFd(connected.fd);
    const session = concurrency.socket_io.tlsSessionCreate(connected.fd, 5000, null) orelse {
        probe.client_reason.store(@intFromEnum(concurrency.socket_io.Reason.out_of_memory), .release);
        return;
    };
    defer concurrency.socket_io.tlsFreeSession(session);
    probe.client_reason.store(@intFromEnum(concurrency.socket_io.tlsHandshake(session, .{ .dns = "localhost" }, null, 5000, null, true)), .release);
}

test "abi: a TLS server handshake leaves its process's dead stack neither resident nor holding a copy of the private key" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = HandshakeStackResidueProbe{};
    const server_bits = zap_proc_spawn(handshakeStackResidueServerEntry, &probe);
    try testing.expect(server_bits != concurrency.Pid.invalid.toBits());
    const client = try std.Thread.spawn(.{}, handshakeStackResidueClient, .{&probe});
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    client.join();

    try testing.expectEqual(@as(i32, 0), probe.handshake_status.load(.acquire));
    try testing.expectEqual(@as(i32, @intFromEnum(concurrency.socket_io.Reason.ok)), probe.client_reason.load(.acquire));
    // The scan reached well into the handshake's ~544 KiB of frames.
    try testing.expect(probe.scanned_bytes.load(.acquire) >= 256 * 1024);
    try testing.expectEqual(@as(usize, 0), probe.resident_bytes.load(.acquire));
    try testing.expectEqual(@as(usize, 0), probe.key_copies.load(.acquire));
}

// ---------------------------------------------------------------------------
// Closing a TLS connection: the session's `close_notify` must leave over THIS
// connection's fd, before the fd is closed. Once closed, the fd number is the
// lowest free one, so the next socket any thread opens receives it — a
// `close_notify` written after the close never reaches the peer, and lands in
// that unrelated connection instead.
// ---------------------------------------------------------------------------

/// Observations of the close_notify cells, shared by the TLS server process
/// and the plain TLS client thread.
const CloseNotifyProbe = struct {
    /// Whether the server process closes the connection itself (`Socket.close`)
    /// or exits still owning it (its teardown sweep closes it).
    close_explicitly: bool,
    listener_port: std.atomic.Value(u16) = .init(0),
    handshake_status: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
    client_reason: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
    /// How the client's read saw the server end the connection
    /// (`socket_io.PeerCloseObservation`).
    peer_observation: std.atomic.Value(u8) = .init(std.math.maxInt(u8)),
};

/// The TLS server process: listen, accept one connection, complete its
/// handshake, then close it (or exit still owning it).
fn closeNotifyServerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *CloseNotifyProbe = @ptrCast(@alignCast(argument.?));
    const cert_pem = concurrency.socket_io.test_ec_cert_pem;
    const key_pem = concurrency.socket_io.test_ec_key_pem;
    const no_alpn: []const u8 = "";
    const listener_bits = zap_socket_tls_listen(process, 127, 0, 0, 1, 0, 4, cert_pem.ptr, cert_pem.len, key_pem.ptr, key_pem.len, no_alpn.ptr, no_alpn.len);
    if (listener_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.listener_port.store(@intCast(zap_socket_local_port(process, listener_bits)), .release);
    const pending_bits = zap_socket_tls_transport_accept(process, listener_bits, 5000, 5000);
    _ = zap_socket_close(process, listener_bits);
    if (pending_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.handshake_status.store(zap_socket_tls_server_handshake(process, pending_bits), .release);
    if (probe.close_explicitly) _ = zap_socket_close(process, pending_bits);
}

/// The client (a plain thread): connect, complete the handshake, then read
/// until the server ends the connection and record how it ended.
fn closeNotifyClient(probe: *CloseNotifyProbe) void {
    const fd = closeNotifyClientConnect(probe) orelse return;
    defer concurrency.socket_io.closeFd(fd);
    closeNotifyClientSession(probe, fd);
}

/// Connect to the server process once it listens. Null, with the reason
/// recorded, when that failed.
fn closeNotifyClientConnect(probe: *CloseNotifyProbe) ?concurrency.socket_io.Fd {
    var port = probe.listener_port.load(.acquire);
    while (port == 0) : (port = probe.listener_port.load(.acquire)) abiSleepNanoseconds(std.time.ns_per_ms);
    const connected = concurrency.socket_io.connectIp4(.{ 127, 0, 0, 1 }, port, 5000, null);
    if (connected.reason != .ok) {
        probe.client_reason.store(@intFromEnum(connected.reason), .release);
        return null;
    }
    return connected.fd;
}

/// Complete the handshake over `fd` (verification off — the self-signed
/// fixture), then read until the server ends the connection and record how it
/// ended.
fn closeNotifyClientSession(probe: *CloseNotifyProbe, fd: concurrency.socket_io.Fd) void {
    const session = concurrency.socket_io.tlsSessionCreate(fd, 5000, null) orelse {
        probe.client_reason.store(@intFromEnum(concurrency.socket_io.Reason.out_of_memory), .release);
        return;
    };
    defer concurrency.socket_io.tlsFreeSession(session);
    const reason = concurrency.socket_io.tlsHandshake(session, .{ .dns = "localhost" }, null, 5000, null, true);
    probe.client_reason.store(@intFromEnum(reason), .release);
    if (reason != .ok) return;
    probe.peer_observation.store(@intFromEnum(concurrency.socket_io.observePeerCloseForTest(session, 5000)), .release);
}

fn expectPeerObservesCloseNotify(close_explicitly: bool) !void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;
    const configs_baseline = concurrency.socket_io.tlsServerConfigLiveCount();

    var probe = CloseNotifyProbe{ .close_explicitly = close_explicitly };
    try testing.expect(zap_proc_spawn(closeNotifyServerEntry, &probe) != concurrency.Pid.invalid.toBits());
    const client = try std.Thread.spawn(.{}, closeNotifyClient, .{&probe});
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    client.join();

    try testing.expectEqual(@as(i32, 0), probe.handshake_status.load(.acquire));
    try testing.expectEqual(@as(i32, @intFromEnum(concurrency.socket_io.Reason.ok)), probe.client_reason.load(.acquire));
    try testing.expectEqual(
        @as(u8, @intFromEnum(concurrency.socket_io.PeerCloseObservation.close_notify)),
        probe.peer_observation.load(.acquire),
    );
    try testing.expectEqual(configs_baseline, concurrency.socket_io.tlsServerConfigLiveCount());
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

test "abi: an explicitly closed TLS connection sends its close_notify to the peer before its fd closes" {
    try expectPeerObservesCloseNotify(true);
}

test "abi: a TLS connection closed by its owner's teardown sweep sends its close_notify to the peer before its fd closes" {
    try expectPeerObservesCloseNotify(false);
}

/// The racing thread of the fd-reuse stress cell: open socket pairs as fast as
/// it can, so each fd number the closer frees is handed straight back here,
/// and count every byte that arrives on one of them — none ever should, since
/// nothing writes to these pairs.
const FdReuseRace = struct {
    stop: std.atomic.Value(bool) = .init(false),
    /// The fd number the closer closed last (`-1` before the first close).
    closing_fd: std.atomic.Value(concurrency.socket_io.Fd) = .init(-1),
    /// How many racer pairs received the number the closer had just freed.
    reused_fd_count: std.atomic.Value(usize) = .init(0),
    /// Bytes that arrived on a racer pair: a stray write into a reused fd.
    stray_byte_count: std.atomic.Value(usize) = .init(0),

    fn run(race: *FdReuseRace) void {
        while (!race.stop.load(.acquire)) {
            var pair_fds: [2]std.posix.fd_t = undefined;
            if (std.posix.errno(std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair_fds)) != .SUCCESS) continue;
            const closing_fd = race.closing_fd.load(.acquire);
            if (pair_fds[0] == closing_fd or pair_fds[1] == closing_fd) _ = race.reused_fd_count.fetchAdd(1, .monotonic);
            // Hold the pair briefly, so a write into a reused number has time
            // to land, then look for bytes on both ends.
            var spin: usize = 0;
            while (spin < 256) : (spin += 1) std.atomic.spinLoopHint();
            for (pair_fds) |pair_fd| {
                var received: [64]u8 = undefined;
                const rc = std.posix.system.recv(pair_fd, &received, received.len, std.posix.MSG.DONTWAIT);
                if (std.posix.errno(rc) == .SUCCESS and rc > 0) _ = race.stray_byte_count.fetchAdd(@intCast(rc), .monotonic);
            }
            _ = std.posix.system.close(pair_fds[0]);
            _ = std.posix.system.close(pair_fds[1]);
        }
    }
};

test "abi: closing TLS connections while another thread reuses each freed fd number at once delivers every close_notify to its own peer and never writes a TLS record into the new socket" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const close_count: usize = 120;
    var race = FdReuseRace{};
    const racer = try std.Thread.spawn(.{}, FdReuseRace.run, .{&race});
    var close_notify_count: usize = 0;
    var connection_index: usize = 0;
    while (connection_index < close_count) : (connection_index += 1) {
        const established = concurrency.socket_io.establishTlsPairForTest() catch |err| {
            race.stop.store(true, .release);
            racer.join();
            return err;
        };
        // The real close funnel every gate-ON close path goes through.
        race.closing_fd.store(established.server_fd, .release);
        closeResolvedSocket(.{ .fd = established.server_fd, .tls_state = established.server_session, .kind = .tls_session });
        if (concurrency.socket_io.observePeerCloseForTest(established.client_session, 2000) == .close_notify) close_notify_count += 1;
        concurrency.socket_io.tlsFreeSession(established.client_session);
        concurrency.socket_io.closeFd(established.client_fd);
    }
    race.stop.store(true, .release);
    racer.join();

    // The racer did take freed numbers (the cell exercised reuse), yet no byte
    // ever reached one of its sockets, and every close_notify reached its own
    // connection's peer.
    try testing.expect(race.reused_fd_count.load(.acquire) > 0);
    try testing.expectEqual(@as(usize, 0), race.stray_byte_count.load(.acquire));
    try testing.expectEqual(close_count, close_notify_count);
}

// ---------------------------------------------------------------------------
// A process killed while its TLS handshake is offloaded. The kill is deferred
// while the process is `.blocking`; when the pool thread re-attaches it,
// `runNext` tears it down WITHOUT resuming the continuation that would have
// bound the handshake's outcome to its socket. So whatever that continuation
// would have bound or released must already be visible to the teardown:
//   * a session the handshake established (the kill landed after the
//     handshake's last kill-flag check) — a heap box holding live traffic
//     secrets — must be scrubbed and freed, its close_notify sent;
//   * the one-shot configuration `Tls.upgrade_server` parsed (whenever the
//     kill lands) holds the private key, and must be released.
//
// To land a kill exactly where a cell wants it, the runtime runs ONE production
// scheduler core and a "window holder" process on it. The holder yields until
// the victim has parked in its handshake offload, then (for a kill after the
// handshake) holds the core until the pool thread has pushed the victim onto
// the core's re-attach stack: the handshake is complete, and its continuation
// cannot run while the holder holds the only core. Then it kills the victim.
// The peer answers the handshake only once the holder has the core. Otherwise
// a handshake that finished while the operating system kept the core's thread
// waiting would let the victim continue before the holder saw it park.
// ---------------------------------------------------------------------------

/// Where a window holder kills its victim, and what it saw.
const HandshakeKillWindow = struct {
    victim_pid_bits: std.atomic.Value(u64) = .init(0),
    /// Set by the victim immediately before it calls the handshake export, so
    /// the holder tells the handshake offload from an earlier one (an accept
    /// or a connect).
    victim_entering_handshake: std.atomic.Value(bool) = .init(false),
    /// Set by the holder once it has the core and the victim is parked in the
    /// handshake offload.
    holder_has_core: std.atomic.Value(bool) = .init(false),
    /// `true`: kill once the handshake is complete and the victim re-attached,
    /// before its continuation. `false`: kill as soon as the victim parks in
    /// the handshake offload, which the kill flag then aborts.
    kill_after_handshake: bool,
    kill_status: std.atomic.Value(i32) = .init(std.math.minInt(i32)),
    /// Set by the victim if its handshake export returned: the kill missed
    /// the window and the cell proves nothing.
    victim_continued: std.atomic.Value(bool) = .init(false),

    /// Called by the peer (a plain thread) before its part of the handshake. A
    /// victim whose export returned without the peer's answer ends the wait
    /// too, so the cell fails instead of hanging.
    fn awaitHolder(window: *const HandshakeKillWindow) void {
        while (!window.holder_has_core.load(.acquire) and !window.victim_continued.load(.acquire)) abiSleepNanoseconds(std.time.ns_per_ms);
    }
};

fn handshakeKillWindowHolderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const window: *HandshakeKillWindow = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    const victim_pid = concurrency.Pid.fromBits(window.victim_pid_bits.load(.acquire));
    while (true) {
        if (window.victim_entering_handshake.load(.acquire)) {
            const victim_pcb = runtime_state.pid_table.lookupSilent(victim_pid) orelse return;
            if (victim_pcb.currentState() == .blocking) break;
        }
        context.yieldNow();
    }
    window.holder_has_core.store(true, .release);
    if (window.kill_after_handshake) {
        // Hold the only core: the pool thread pushes the victim onto THIS
        // core's re-attach stack when its blocking phase ends, and only this
        // core drains it.
        while (context.scheduler.reattach_stack_head.load(.acquire) == null) abiSleepNanoseconds(std.time.ns_per_ms);
    }
    window.kill_status.store(zap_proc_kill(process, victim_pid.toBits()), .release);
}

/// The shared state of a killed-handshake cell: the kill window and the peer
/// end of the connection (a plain thread).
const KilledHandshakeProbe = struct {
    window: HandshakeKillWindow,
    /// The TLS client peer of the server-role victims (`closeNotifyClient`).
    peer: CloseNotifyProbe = .{ .close_explicitly = false },
    /// The client-role victims' STARTTLS form (`Tls.upgrade`, verified against
    /// the fixture as its own anchor) instead of `Tls.connect`'s handshake.
    client_starttls: bool = false,
};

/// Server-role victim, `Tls.transport_accept` + `Tls.handshake`.
fn killedPendingHandshakeVictimEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *KilledHandshakeProbe = @ptrCast(@alignCast(argument.?));
    const cert_pem = concurrency.socket_io.test_ec_cert_pem;
    const key_pem = concurrency.socket_io.test_ec_key_pem;
    const no_alpn: []const u8 = "";
    const listener_bits = zap_socket_tls_listen(process, 127, 0, 0, 1, 0, 4, cert_pem.ptr, cert_pem.len, key_pem.ptr, key_pem.len, no_alpn.ptr, no_alpn.len);
    if (listener_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.peer.listener_port.store(@intCast(zap_socket_local_port(process, listener_bits)), .release);
    const pending_bits = zap_socket_tls_transport_accept(process, listener_bits, 5000, 5000);
    _ = zap_socket_close(process, listener_bits);
    if (pending_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.window.victim_entering_handshake.store(true, .release);
    _ = zap_socket_tls_server_handshake(process, pending_bits);
    probe.window.victim_continued.store(true, .release);
}

/// Server-role victim, `Tls.upgrade_server` over an accepted plaintext
/// connection (its one-shot configuration parsed in the call).
fn killedServerUpgradeVictimEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *KilledHandshakeProbe = @ptrCast(@alignCast(argument.?));
    const listener_bits = zap_socket_listen(process, 127, 0, 0, 1, 0, 4);
    if (listener_bits == concurrency.SocketHandle.invalid.toBits()) return;
    probe.peer.listener_port.store(@intCast(zap_socket_local_port(process, listener_bits)), .release);
    const accepted_bits = zap_socket_accept_timeout(process, listener_bits, 5000);
    _ = zap_socket_close(process, listener_bits);
    if (accepted_bits == concurrency.SocketHandle.invalid.toBits()) return;
    const cert_pem = concurrency.socket_io.test_ec_cert_pem;
    const key_pem = concurrency.socket_io.test_ec_key_pem;
    const no_alpn: []const u8 = "";
    probe.window.victim_entering_handshake.store(true, .release);
    _ = zap_socket_tls_server_upgrade(process, accepted_bits, cert_pem.ptr, cert_pem.len, key_pem.ptr, key_pem.len, no_alpn.ptr, no_alpn.len, 5000);
    probe.window.victim_continued.store(true, .release);
}

/// Client-role victim: connect to the plain-thread TLS server, then
/// `Tls.connect`'s handshake (or, with `client_starttls`, `Tls.upgrade`).
fn killedClientHandshakeVictimEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *KilledHandshakeProbe = @ptrCast(@alignCast(argument.?));
    var port = probe.peer.listener_port.load(.acquire);
    while (port == 0) : (port = probe.peer.listener_port.load(.acquire)) contextFromHandle(process).yieldNow();
    const socket_bits = zap_socket_connect(process, 127, 0, 0, 1, port, 5000);
    if (socket_bits == concurrency.SocketHandle.invalid.toBits()) return;
    const host: []const u8 = "localhost";
    probe.window.victim_entering_handshake.store(true, .release);
    if (probe.client_starttls) {
        const anchors_pem = concurrency.socket_io.test_ec_cert_pem;
        _ = zap_socket_tls_upgrade(process, socket_bits, 0, host.ptr, host.len, anchors_pem.ptr, anchors_pem.len, 5000);
    } else {
        _ = zap_socket_tls_handshake_insecure(process, socket_bits, host.ptr, host.len, 5000);
    }
    probe.window.victim_continued.store(true, .release);
}

/// The plain-thread TLS SERVER peer of the client-role victims: accept one
/// connection, complete the server handshake once the holder has the core,
/// then read until the victim's end closes and record how it ended.
fn killedHandshakeServerPeer(probe: *KilledHandshakeProbe) void {
    const listened = concurrency.socket_io.listenIp4(.{ 127, 0, 0, 1 }, 0, 4);
    if (listened.reason != .ok) {
        probe.peer.client_reason.store(@intFromEnum(listened.reason), .release);
        return;
    }
    defer concurrency.socket_io.closeFd(listened.fd);
    probe.peer.listener_port.store(listened.bound_port, .release);
    const accepted = concurrency.socket_io.acceptTimeout(listened.fd, null, 5000);
    if (accepted.reason != .ok) {
        probe.peer.client_reason.store(@intFromEnum(accepted.reason), .release);
        return;
    }
    defer concurrency.socket_io.closeFd(accepted.fd);
    const config_outcome = concurrency.socket_io.tlsServerConfigCreate(concurrency.socket_io.test_ec_cert_pem, concurrency.socket_io.test_ec_key_pem, "");
    const config = config_outcome.config orelse {
        probe.peer.client_reason.store(@intFromEnum(config_outcome.reason), .release);
        return;
    };
    defer concurrency.socket_io.tlsServerConfigRelease(config);
    const session = concurrency.socket_io.tlsSessionCreate(accepted.fd, 5000, null) orelse {
        probe.peer.client_reason.store(@intFromEnum(concurrency.socket_io.Reason.out_of_memory), .release);
        return;
    };
    defer concurrency.socket_io.tlsFreeSession(session);
    probe.window.awaitHolder();
    const reason = concurrency.socket_io.tlsServerHandshake(session, config, concurrency.socket_io.absoluteDeadline(5000), null);
    probe.peer.client_reason.store(@intFromEnum(reason), .release);
    if (reason != .ok) return;
    probe.peer.peer_observation.store(@intFromEnum(concurrency.socket_io.observePeerCloseForTest(session, 5000)), .release);
}

/// The TLS CLIENT peer of the server-role victims: `closeNotifyClient`, with
/// its handshake held back until the holder has the core.
fn killedHandshakeClientPeer(probe: *KilledHandshakeProbe) void {
    const fd = closeNotifyClientConnect(&probe.peer) orelse return;
    defer concurrency.socket_io.closeFd(fd);
    probe.window.awaitHolder();
    closeNotifyClientSession(&probe.peer, fd);
}

/// The silent peer of a kill DURING an upgrade's handshake: connect plainly,
/// never send a byte, and wait (bounded) for the victim's end to close.
fn killedHandshakeSilentPeer(probe: *KilledHandshakeProbe) void {
    const fd = closeNotifyClientConnect(&probe.peer) orelse return;
    defer concurrency.socket_io.closeFd(fd);
    probe.peer.client_reason.store(@intFromEnum(concurrency.socket_io.Reason.ok), .release);
    const received = concurrency.socket_io.recv(testing.allocator, fd, 0, 1024, 10_000, null) catch return;
    testing.allocator.free(received.buffer);
}

/// Run one killed-handshake cell on a single production core, then check that
/// the victim died in the intended window and that nothing it held outlived
/// it: no TLS session, no server configuration, no socket, no fd.
fn runKilledHandshakeCell(
    victim_entry: ZapProcEntry,
    probe: *KilledHandshakeProbe,
    comptime peer: fn (*KilledHandshakeProbe) void,
) !void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitProductionForTest(.{
        .scheduler_count = 1,
        .core_options = .{ .stack_usable_size = production_fiber_stack_size },
    }));
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const fd_baseline = abiCountOpenFds();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;
    const configs_baseline = concurrency.socket_io.tlsServerConfigLiveCount();
    const sessions_baseline = concurrency.socket_io.tlsSessionLiveCount();

    const victim_bits = zap_proc_spawn(victim_entry, probe);
    try testing.expect(victim_bits != concurrency.Pid.invalid.toBits());
    probe.window.victim_pid_bits.store(victim_bits, .release);
    try testing.expect(zap_proc_spawn(handshakeKillWindowHolderEntry, &probe.window) != concurrency.Pid.invalid.toBits());
    const peer_thread = try std.Thread.spawn(.{}, peer, .{probe});
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    peer_thread.join();

    try testing.expectEqual(ZapProcStatus.ok, probe.window.kill_status.load(.acquire));
    try testing.expect(!probe.window.victim_continued.load(.acquire));
    try testing.expectEqual(@as(i32, @intFromEnum(concurrency.socket_io.Reason.ok)), probe.peer.client_reason.load(.acquire));
    try testing.expectEqual(sessions_baseline, concurrency.socket_io.tlsSessionLiveCount());
    try testing.expectEqual(configs_baseline, concurrency.socket_io.tlsServerConfigLiveCount());
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);
    try testing.expectEqual(fd_baseline, abiCountOpenFds());
}

test "abi: a TLS server connection killed after its handshake succeeded but before it resumed frees its session, which sends close_notify (Tls.handshake)" {
    var probe = KilledHandshakeProbe{ .window = .{ .kill_after_handshake = true } };
    try runKilledHandshakeCell(killedPendingHandshakeVictimEntry, &probe, killedHandshakeClientPeer);
    try testing.expectEqual(@as(u8, @intFromEnum(concurrency.socket_io.PeerCloseObservation.close_notify)), probe.peer.peer_observation.load(.acquire));
}

test "abi: a TLS server STARTTLS killed after its handshake succeeded but before it resumed frees its session and its one-shot configuration (Tls.upgrade_server)" {
    var probe = KilledHandshakeProbe{ .window = .{ .kill_after_handshake = true } };
    try runKilledHandshakeCell(killedServerUpgradeVictimEntry, &probe, killedHandshakeClientPeer);
    try testing.expectEqual(@as(u8, @intFromEnum(concurrency.socket_io.PeerCloseObservation.close_notify)), probe.peer.peer_observation.load(.acquire));
}

test "abi: a TLS client killed after its handshake succeeded but before it resumed frees its session, which sends close_notify (Tls.connect)" {
    var probe = KilledHandshakeProbe{ .window = .{ .kill_after_handshake = true } };
    try runKilledHandshakeCell(killedClientHandshakeVictimEntry, &probe, killedHandshakeServerPeer);
    try testing.expectEqual(@as(u8, @intFromEnum(concurrency.socket_io.PeerCloseObservation.close_notify)), probe.peer.peer_observation.load(.acquire));
}

test "abi: a TLS client STARTTLS killed after its handshake succeeded but before it resumed frees its session, which sends close_notify (Tls.upgrade)" {
    var probe = KilledHandshakeProbe{ .window = .{ .kill_after_handshake = true }, .client_starttls = true };
    try runKilledHandshakeCell(killedClientHandshakeVictimEntry, &probe, killedHandshakeServerPeer);
    try testing.expectEqual(@as(u8, @intFromEnum(concurrency.socket_io.PeerCloseObservation.close_notify)), probe.peer.peer_observation.load(.acquire));
}

test "abi: a TLS server STARTTLS killed DURING its handshake releases its one-shot configuration (Tls.upgrade_server, silent client)" {
    var probe = KilledHandshakeProbe{ .window = .{ .kill_after_handshake = false } };
    try runKilledHandshakeCell(killedServerUpgradeVictimEntry, &probe, killedHandshakeSilentPeer);
}

// ---------------------------------------------------------------------------
// Two-stage `connect_host` — the DNS-DoS isolation fix (`resolver_pool.zig`).
// These drive the REAL gate-ON `zap_socket_connect_host` through the production
// pool; a deterministic stub resolve (injected via `SchedulerPool.Options
// .resolver_resolve`) stands in for a slow/black-hole `getaddrinfo` so the tests
// need no live network.
// ---------------------------------------------------------------------------

fn abiNowMillis() i64 {
    var now: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(.MONOTONIC, &now);
    return @as(i64, @intCast(now.sec)) * 1000 + @divTrunc(@as(i64, @intCast(now.nsec)), std.time.ns_per_ms);
}

/// Real (non-busy) sleep for a test stub resolve — a posix `nanosleep`, retried
/// through EINTR so a signal does not cut the simulated resolve short.
fn abiSleepNanoseconds(nanoseconds: u64) void {
    var request: std.c.timespec = .{
        .sec = @intCast(nanoseconds / std.time.ns_per_s),
        .nsec = @intCast(nanoseconds % std.time.ns_per_s),
    };
    var remaining: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    while (std.c.nanosleep(&request, &remaining) != 0) : (request = remaining) {}
}

/// A deterministic stub resolve simulating a SLOW `getaddrinfo`: it sleeps
/// `sleep_ns` (pinning ONLY its resolver thread), then writes a canned loopback
/// address. Injected as `SchedulerPool.Options.resolver_resolve`.
const StubSlowResolve = struct {
    sleep_ns: u64,
    ran_total: std.atomic.Value(u64) = .init(0),

    fn resolve(resolve_context: ?*anyopaque, slot: *concurrency.ResolveRequest) void {
        const self: *StubSlowResolve = @ptrCast(@alignCast(resolve_context.?));
        _ = self.ran_total.fetchAdd(1, .monotonic);
        abiSleepNanoseconds(self.sleep_ns);
        slot.result.count = 1;
        slot.result.reason = .ok;
        slot.result.addresses[0] = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = slot.port } };
    }
};

/// Shared host name for the storm attackers (syntactically valid; the stub
/// resolve handles it, so no real DNS is consulted).
const storm_host_name = "slow.black-hole.storm.test";

const ResolveStormProbe = struct {
    timed_out: std.atomic.Value(u64) = .init(0),
    unexpected: std.atomic.Value(u64) = .init(0),
    max_elapsed_ms: std.atomic.Value(i64) = .init(0),
};

/// One storm attacker: `connect_host` to the slow-resolving name with a SHORT
/// timeout (`< sleep_ns`). It must return `:etimedout` at its deadline, NOT
/// after the (much longer) resolve — and it must never have touched an I/O
/// thread.
fn resolveStormAttackerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ResolveStormProbe = @ptrCast(@alignCast(argument.?));
    const start_ms = abiNowMillis();
    const handle = zap_socket_connect_host(process, storm_host_name.ptr, storm_host_name.len, 9, 50);
    const elapsed_ms = abiNowMillis() - start_ms;
    var observed = probe.max_elapsed_ms.load(.monotonic);
    while (elapsed_ms > observed) {
        observed = probe.max_elapsed_ms.cmpxchgWeak(observed, elapsed_ms, .monotonic, .monotonic) orelse break;
    }
    if (handle == concurrency.SocketHandle.invalid.toBits()) {
        if (zap_socket_last_error(process) == @intFromEnum(concurrency.socket_io.Reason.timed_out)) {
            _ = probe.timed_out.fetchAdd(1, .monotonic);
        } else {
            _ = probe.unexpected.fetchAdd(1, .monotonic);
        }
    } else {
        _ = probe.unexpected.fetchAdd(1, .monotonic);
    }
}

const HealthyLoopbackProbe = struct {
    connected: std.atomic.Value(usize) = .init(0),
};

/// A HEALTHY I/O operation running concurrently with the resolve storm: it
/// listens on loopback and `connect`s (an IP connect — the I/O/blocking pool),
/// which must succeed PROMPTLY because the storm only pins resolver threads.
/// This is the "I/O NOT starved" leg of the DoS regression.
fn healthyLoopbackEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HealthyLoopbackProbe = @ptrCast(@alignCast(argument.?));
    const listen_handle = zap_socket_listen(process, 127, 0, 0, 1, 0, 4);
    if (listen_handle == concurrency.SocketHandle.invalid.toBits()) return;
    const port_i64 = zap_socket_local_port(process, listen_handle);
    if (port_i64 < 0) {
        _ = zap_socket_close(process, listen_handle);
        return;
    }
    const connect_handle = zap_socket_connect(process, 127, 0, 0, 1, @intCast(port_i64), 5000);
    if (connect_handle != concurrency.SocketHandle.invalid.toBits()) {
        probe.connected.store(1, .release);
        _ = zap_socket_close(process, connect_handle);
    }
    _ = zap_socket_close(process, listen_handle);
}

test "abi: a resolve storm saturates ONLY resolver threads — I/O is not starved (the DNS-DoS regression)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;

    // Small, known pool sizes: 2 resolver threads, 2 I/O threads. The stub
    // resolve sleeps 400 ms; the attackers time out at 50 ms — a wide margin so
    // the deadline reliably fires before the resolve could complete (otherwise a
    // late-firing wheel would let the resolve win and the attacker would connect
    // to the discard port instead of timing out).
    var stub = StubSlowResolve{ .sleep_ns = 400 * std.time.ns_per_ms };
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitProductionForTest(.{
        .scheduler_count = 2,
        .blocking_pool_options = .{ .max_thread_count = 2 },
        .resolver_pool_options = .{ .initial_thread_count = 1, .max_thread_count = 2, .slab_capacity = 64 },
        .resolver_resolve = StubSlowResolve.resolve,
        .resolver_resolve_context = &stub,
    }));
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();

    const attacker_count: usize = 6;
    var storm = ResolveStormProbe{};
    var i: usize = 0;
    while (i < attacker_count) : (i += 1) {
        try testing.expect(zap_proc_spawn(resolveStormAttackerEntry, &storm) != concurrency.Pid.invalid.toBits());
    }
    var healthy = HealthyLoopbackProbe{};
    try testing.expect(zap_proc_spawn(healthyLoopbackEntry, &healthy) != concurrency.Pid.invalid.toBits());

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // The healthy loopback connect completed while the storm raged — I/O was
    // NOT starved (on HEAD it would queue behind the storm on the shared pool).
    try testing.expectEqual(@as(usize, 1), healthy.connected.load(.acquire));
    // EVERY attacker got :etimedout at its ~50 ms deadline — NOT after the 400 ms
    // resolve (the caller's timeout bounds the on-core wait, never the resolve).
    try testing.expectEqual(@as(u64, attacker_count), storm.timed_out.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), storm.unexpected.load(.monotonic));
    try testing.expect(storm.max_elapsed_ms.load(.monotonic) < 300); // beat the 400 ms resolve

    switch (runtime_state.backend) {
        .production_pool => |*pool| {
            const resolver_stats = pool.resolverPoolStatistics();
            const blocking_stats = pool.blockingPoolStatistics();
            // The resolves ALL offloaded onto the resolver pool …
            try testing.expectEqual(@as(u64, attacker_count), resolver_stats.submit_total);
            // … and NONE of them touched the I/O pool: its only submit is the
            // healthy IP connect (on HEAD the pool would see all 6 storms + 1).
            try testing.expectEqual(@as(u64, 1), blocking_stats.submit_total);
            try testing.expect(resolver_stats.reject_total == 0);
        },
        else => return error.TestUnexpectedResult,
    }

    // Deinit quiesces the still-sleeping resolver workers (draining every
    // abandoned slot) and ASSERTS the slab is fully returned — leak-exactness.
    zap_proc_runtime_deinit();
    runtime_live = false;
}

const ConnectHostHappyProbe = struct {
    connected: std.atomic.Value(usize) = .init(0),
    resolver_used: std.atomic.Value(usize) = .init(0),
};

/// Happy path through the REAL resolver: listen on loopback, then
/// `connect_host("localhost", port)` — the resolver pool resolves localhost and
/// Stage 2 races the addresses, connecting to the live listener.
fn connectHostLocalhostEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ConnectHostHappyProbe = @ptrCast(@alignCast(argument.?));
    const listen_handle = zap_socket_listen(process, 127, 0, 0, 1, 0, 4);
    if (listen_handle == concurrency.SocketHandle.invalid.toBits()) return;
    const port_i64 = zap_socket_local_port(process, listen_handle);
    if (port_i64 >= 0) {
        const host = "localhost";
        const connect_handle = zap_socket_connect_host(process, host.ptr, host.len, @intCast(port_i64), 5000);
        if (connect_handle != concurrency.SocketHandle.invalid.toBits()) {
            probe.connected.store(1, .release);
            _ = zap_socket_close(process, connect_handle);
        }
    }
    _ = zap_socket_close(process, listen_handle);
}

test "abi: gate-ON connect_host resolves localhost through the resolver pool and connects (two-stage happy path)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;

    // The REAL resolver (default `resolver_resolve`) — proves the end-to-end
    // two-stage path, not a stub.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();
    const live_baseline = runtime_state.socket_domain.statistics().live_socket_count;

    var probe = ConnectHostHappyProbe{};
    const connector_bits = zap_proc_spawn(connectHostLocalhostEntry, &probe);
    try testing.expect(connector_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(connector_bits));

    try testing.expectEqual(@as(usize, 1), probe.connected.load(.acquire));
    switch (runtime_state.backend) {
        .production_pool => |*pool| try testing.expect(pool.resolverPoolStatistics().submit_total >= 1),
        else => return error.TestUnexpectedResult,
    }
    // Both sockets closed by the connector — leak-exact (no fd/handle residue).
    try testing.expectEqual(live_baseline, runtime_state.socket_domain.statistics().live_socket_count);

    zap_proc_runtime_deinit();
    runtime_live = false;
}

/// Parks in Stage 1 forever (the stub resolve sleeps far longer than the test
/// runs) with NO deadline, so the process is still parked in
/// `.waiting_for_resolve_deadline`'s no-timer sibling when it is killed at
/// teardown — the state the socket-sweep's `pending_resolve` abandon clause
/// reclaims.
fn connectHostParkForeverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const opened: *std.atomic.Value(usize) = @ptrCast(@alignCast(argument.?));
    _ = opened.fetchAdd(1, .release);
    // `timeout_ms = 0` → an indefinite resolve park; the stub never completes in
    // the test window, so this call never returns (the process is killed parked).
    _ = zap_socket_connect_host(process, storm_host_name.ptr, storm_host_name.len, 9, 0);
    @panic("the parked resolve worker must never return (killed while parked)");
}

test "abi: a process killed while parked on a Stage-1 resolve abandons its slab slot (no leak)" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;

    // A stub that sleeps far longer (1 s) than the test's run window — the
    // killed process's resolve is still in flight at teardown (the worker is
    // drained at quiesce, so the test blocks there ~1 s; native code is never
    // interrupted).
    var stub = StubSlowResolve{ .sleep_ns = std.time.ns_per_s };
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitProductionForTest(.{
        .blocking_pool_options = .{ .max_thread_count = 2 },
        .resolver_pool_options = .{ .initial_thread_count = 1, .max_thread_count = 2, .slab_capacity = 32 },
        .resolver_resolve = StubSlowResolve.resolve,
        .resolver_resolve_context = &stub,
    }));
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();

    var opened = std.atomic.Value(usize).init(0);
    const parker_bits = zap_proc_spawn(connectHostParkForeverEntry, &opened);
    try testing.expect(parker_bits != concurrency.Pid.invalid.toBits());
    const driver_bits = zap_proc_spawn(immediateExitEntry, null);
    try testing.expect(driver_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(driver_bits));
    try testing.expectEqual(@as(usize, 1), opened.load(.acquire));

    // One resolve is outstanding (the parked process holds a slab slot; the
    // worker is mid-sleep holding the other ref).
    switch (runtime_state.backend) {
        .production_pool => |*pool| {
            const stats = pool.resolverPoolStatistics();
            try testing.expectEqual(stats.slab_capacity - 1, stats.free_count);
        },
        else => return error.TestUnexpectedResult,
    }

    // Shutdown KILLS the parked process: the socket-sweep's `pending_resolve`
    // clause abandons the slot (drops the fiber ref), the sleeping worker later
    // drains and drops the last ref, and `resolver_pool.deinit`'s assert (slab
    // fully returned) proves no slot leaked. (The 1 s sleep is drained at
    // quiesce — the test blocks there; native code is never interrupted.)
    zap_proc_runtime_deinit();
    runtime_live = false;
}

test "abi: a killed process's live allocations are wholesale-freed at teardown (crash-teardown leak-exactness)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    // The trailing deinit below is itself under test (teardown wholesale-free
    // assertions follow it), so it cannot be a plain `defer` — but a failed
    // expectation mid-test must still deinit, or the live runtime cascades
    // `already_initialized` through every later abi test (the P6 round-2
    // flake). The guard flag gives both: explicit deinit on the pass path,
    // guaranteed cleanup on every error path.
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();
    bindTestManager();

    // The allocating straggler parks forever; a driver process exits so
    // `run_until_exit` returns after the straggler has taken its quantum
    // (allocated into its private heap, then parked).
    var probe = PerProcessAllocProbe{ .byte_length = 128 };
    const straggler_bits = zap_proc_spawn(allocateThenParkEntry, &probe);
    try testing.expect(straggler_bits != concurrency.Pid.invalid.toBits());
    const driver_bits = zap_proc_spawn(immediateExitEntry, null);
    try testing.expect(driver_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(driver_bits));

    // The straggler is parked with a live 128-byte allocation in its context.
    try testing.expectEqual(@as(usize, 1), probe.processes_run.load(.monotonic));
    try testing.expect(TestManagerCore.live_bytes_total.load(.monotonic) >= 128);
    try testing.expect(TestManagerCore.live_context_count.load(.monotonic) >= 1);

    // Program shutdown kills the straggler; its teardown wholesale-frees the
    // live allocation — every minted context deinit'd, zero residue.
    zap_proc_runtime_deinit();
    runtime_live = false;
    try testing.expectEqual(TestManagerCore.init_total.load(.monotonic), TestManagerCore.deinit_total.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_context_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_bytes_total.load(.monotonic));
}

/// Committed default spawn/die cycles for the per-process ARC teardown soak
/// (CI-sanity sizing). Overridden by `ZAP_PROC_ARC_TEARDOWN_CYCLES` for a long
/// soak — the per-process-instance analog of `teardown_stress.zig`'s knob.
const default_proc_arc_teardown_cycles: usize = 600;

fn procArcTeardownCyclesFromEnvironment() usize {
    const raw_value = std.c.getenv("ZAP_PROC_ARC_TEARDOWN_CYCLES") orelse
        return default_proc_arc_teardown_cycles;
    return std.fmt.parseInt(usize, std.mem.span(raw_value), 10) catch default_proc_arc_teardown_cycles;
}

test "abi: per-process ARC teardown soak — spawn/die cycles stay leak-exact (teardown_stress-style)" {
    // The per-process-instance analog of the Phase-1 teardown-stress campaign
    // (`teardown_stress.zig`), extended to the REAL per-process manager
    // factory: many waves of allocating processes spawn, run, and exit through
    // `zap_proc_spawn`/wholesale teardown, each never freeing its allocation —
    // so every wave's contexts must be wholesale-freed leak-exact, driving the
    // factory accounting back to zero every wave.
    const total_cycles = procArcTeardownCyclesFromEnvironment();
    const processes_per_wave: usize = 6;
    const wave_count = @max(total_cycles / processes_per_wave, 1);

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();
    bindTestManager();

    var probe = PerProcessAllocProbe{ .byte_length = 48 };
    var wave: usize = 0;
    var spawned_total: usize = 0;
    while (wave < wave_count) : (wave += 1) {
        var index: usize = 0;
        while (index < processes_per_wave) : (index += 1) {
            const pid_bits = zap_proc_spawn(perProcessAllocatingEntry, &probe);
            try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
        }
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
        spawned_total += processes_per_wave;

        // Exact per-wave accounting: every context minted so far has been
        // wholesale-freed (its never-freed cell reclaimed), no context or byte
        // outlives its process — the leak-exact invariant, checked every wave.
        try testing.expectEqual(spawned_total, TestManagerCore.init_total.load(.monotonic));
        try testing.expectEqual(spawned_total, TestManagerCore.deinit_total.load(.monotonic));
        try testing.expectEqual(@as(usize, 0), TestManagerCore.live_context_count.load(.monotonic));
        try testing.expectEqual(@as(usize, 0), TestManagerCore.live_bytes_total.load(.monotonic));
    }
    try testing.expectEqual(spawned_total, probe.processes_run.load(.monotonic));
}

test "abi: runtime init/deinit lifecycle guards double-init and supports re-init" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    try testing.expect(runtimeIsInitialized());
    try testing.expectEqual(ZapProcStatus.already_initialized, zap_proc_runtime_init());

    zap_proc_runtime_deinit();
    try testing.expect(!runtimeIsInitialized());
    // Deinit is idempotent.
    zap_proc_runtime_deinit();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    try testing.expect(runtimeIsInitialized());
}

test "abi: intrinsics without a live runtime fail with documented sentinels" {
    try testing.expect(!runtimeIsInitialized());
    try testing.expectEqual(
        concurrency.Pid.invalid.toBits(),
        zap_proc_spawn(smokeReceiverEntry, null),
    );
    try testing.expectEqual(ZapProcStatus.not_initialized, zap_proc_run_until_quiescent());
}

/// Shared state for the E2E round-trip test, threaded as the opaque
/// process arguments.
const RoundTripProbe = struct {
    receiver_pid_bits: u64 = 0,
    receiver_observed_self: u64 = 0,
    sender_observed_self: u64 = 0,
    received_payload_matches: bool = false,
    received_payload_len: usize = 0,
    receiver_finished: bool = false,
    sender_finished: bool = false,

    const payload = "P2-J1 round-trip payload";
};

fn smokeReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RoundTripProbe = @ptrCast(@alignCast(argument.?));
    probe.receiver_observed_self = zap_proc_self(process);

    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.received_payload_len = payload_len;
    if (payload_pointer) |pointer| {
        probe.received_payload_matches =
            std.mem.eql(u8, pointer[0..payload_len], RoundTripProbe.payload);
    }
    zap_proc_envelope_free(process, envelope);
    probe.receiver_finished = true;
    // Returning is the normal-exit path.
}

fn smokeSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RoundTripProbe = @ptrCast(@alignCast(argument.?));
    probe.sender_observed_self = zap_proc_self(process);
    zap_proc_yield_check(process);
    const send_status = zap_proc_send(
        process,
        probe.receiver_pid_bits,
        RoundTripProbe.payload.ptr,
        RoundTripProbe.payload.len,
    );
    std.debug.assert(send_status == ZapProcStatus.ok);
    probe.sender_finished = true;
    zap_proc_exit(process);
}

test "abi: init → spawn → send → receive → exit round-trip through the C-ABI surface" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = RoundTripProbe{};
    const receiver_pid_bits = zap_proc_spawn(smokeReceiverEntry, &probe);
    try testing.expect(receiver_pid_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_pid_bits;
    const sender_pid_bits = zap_proc_spawn(smokeSenderEntry, &probe);
    try testing.expect(sender_pid_bits != concurrency.Pid.invalid.toBits());

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.receiver_finished);
    try testing.expect(probe.sender_finished);
    try testing.expectEqual(receiver_pid_bits, probe.receiver_observed_self);
    try testing.expectEqual(sender_pid_bits, probe.sender_observed_self);
    try testing.expectEqual(RoundTripProbe.payload.len, probe.received_payload_len);
    try testing.expect(probe.received_payload_matches);

    // Exactness: every payload and closure ledger block was consumed.
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
    const stats = runtime_state.backend.production_pool.statistics();
    try testing.expectEqual(@as(i64, 0), stats.live_process_count);
    try testing.expectEqual(@as(u64, 2), stats.spawn_total);
    // Both exit normally: the receiver returned from its entry, and the sender
    // called `zap_proc_exit` — which since P5-J1 is a NORMAL self-exit (reason
    // `normal`), NOT the old Phase-2 kill-path exit. So `normal_exit_total` is 2
    // and no teardown is classified as a kill.
    try testing.expectEqual(@as(u64, 2), stats.normal_exit_total);
    try testing.expectEqual(@as(u64, 0), stats.kill_total);
    const envelope_stats = runtime_state.envelope_pool.statistics();
    try testing.expectEqual(@as(u32, 0), envelope_stats.live_page_count);
    try testing.expectEqual(@as(u32, 0), envelope_stats.abandoned_page_count);
}

/// Observations of the mailbox-flush test's in-process flow, threaded as the
/// opaque process argument.
const MailboxFlushProbe = struct {
    /// The flusher's pid bits — the parked leftover's reply address for its
    /// started-handshake (it must RUN before the reap: a process killed while
    /// still QUEUED never runs its spawn trampoline, so its `SpawnClosure`
    /// ledger block is swept only at deinit — the documented kill-while-queued
    /// discipline — which would fail this test's leak-exactness probes).
    flusher_bits: u64 = 0,
    /// The kind of the oldest queued (unconsumed) envelope before the flush —
    /// must be 2 (`DOWN`): the stale signal a finished Zest case leaves behind.
    first_event_kind: u64 = 0,
    /// Envelope count the flush discarded (the stale `DOWN` + one user message).
    discarded: u64 = 0,
    /// A second flush right after must be an exact no-op.
    discarded_after: u64 = 0,
    /// Reason of a FRESH `DOWN` consumed after the flush — the flushed mailbox
    /// must keep delivering (registered `normal` term expected).
    post_flush_reason: u64 = 0,
    /// Kill signals the reap barrier delivered (the parked-forever leftover).
    reaped: u64 = 0,
    /// Envelopes the post-reap flush discarded (the reaped victim's `DOWN`,
    /// guaranteed queued BEFORE the barrier returns).
    discarded_after_reap: u64 = 0,
    /// Ledger observability at each step (leak bisection).
    ledger_after_queueing: usize = 0,
    ledger_after_flush: usize = 0,
    ledger_after_await: usize = 0,
    ledger_after_reap_flush: usize = 0,
    finished: bool = false,
};

fn mailboxFlushFodderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    _ = argument;
    // Exits immediately — its normal-exit `DOWN` is the stale signal.
}

fn mailboxFlushParkedEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *MailboxFlushProbe = @ptrCast(@alignCast(argument.?));
    // Started-handshake: prove this process RAN (its spawn trampoline freed
    // the `SpawnClosure` ledger block) before the flusher reaps it.
    const started: []const u8 = "parked-started";
    std.debug.assert(zap_proc_send(process, probe.flusher_bits, started.ptr, started.len) == ZapProcStatus.ok);
    // Park forever on a receive that never completes — the leftover-process
    // straggler shape the reap barrier exists for. Only the barrier's kill
    // ends it (the parked receive never returns).
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    unreachable; // nothing is ever sent — only the kill ends the park
}

fn mailboxFlushFlusherEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *MailboxFlushProbe = @ptrCast(@alignCast(argument.?));
    const self_bits = zap_proc_self(process);
    probe.flusher_bits = self_bits;
    // Queue a SIGNAL envelope: monitor a fodder child that dies at once; its
    // `DOWN` lands in this mailbox and is deliberately never consumed — the
    // exact stale-mail shape of the Server.CoreTest "monitor fodder" case.
    var fodder_ref: u64 = 0;
    _ = zap_proc_spawn_monitor(mailboxFlushFodderEntry, null, &fodder_ref);
    // Park until the `DOWN` is QUEUED, without consuming it.
    probe.first_event_kind = zap_proc_next_event_kind(process);
    // Queue a USER envelope behind it (a ledger-backed copied payload).
    const stale_mail: []const u8 = "stale-user-mail";
    std.debug.assert(zap_proc_send(process, self_bits, stale_mail.ptr, stale_mail.len) == ZapProcStatus.ok);
    probe.ledger_after_queueing = payloadLedgerLiveBlockCount();

    probe.discarded = zap_proc_mailbox_flush(process);
    probe.discarded_after = zap_proc_mailbox_flush(process);
    probe.ledger_after_flush = payloadLedgerLiveBlockCount();

    // The flushed mailbox still delivers: a fresh monitor `DOWN` arrives and
    // is consumed normally.
    var second_ref: u64 = 0;
    _ = zap_proc_spawn_monitor(mailboxFlushFodderEntry, null, &second_ref);
    probe.post_flush_reason = zap_proc_await_signal(process);
    probe.ledger_after_await = payloadLedgerLiveBlockCount();

    // The BARRIER: a parked-forever leftover (the straggler shape) is
    // reaped, its teardown completes before the barrier returns, and the
    // following flush discards its started-handshake message plus its
    // `DOWN`. The handshake (`next_event_kind` park until its message is
    // queued) guarantees the leftover RAN before the kill — a
    // killed-while-queued process never runs its spawn trampoline and its
    // `SpawnClosure` ledger block would (by documented design) survive
    // until deinit, which is not what this test measures.
    var parked_ref: u64 = 0;
    _ = zap_proc_spawn_monitor(mailboxFlushParkedEntry, probe, &parked_ref);
    _ = zap_proc_next_event_kind(process);
    probe.reaped = zap_proc_reap_other_processes(process);
    probe.discarded_after_reap = zap_proc_mailbox_flush(process);
    probe.ledger_after_reap_flush = payloadLedgerLiveBlockCount();
    probe.finished = true;
}

test "abi: per-case isolation — mailbox flush discards queued signal + user mail leak-exactly, reap barrier ends a parked leftover" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    var probe = MailboxFlushProbe{};
    const flusher_bits = zap_proc_spawn(mailboxFlushFlusherEntry, &probe);
    try testing.expect(flusher_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    // The stale envelope was a queued-but-unconsumed monitor DOWN (kind 2).
    try testing.expectEqual(@as(u64, 2), probe.first_event_kind);
    // Exactly the stale DOWN + the stale user message were discarded, and
    // exactly their two payload ledger blocks were live before the flush.
    try testing.expectEqual(@as(usize, 2), probe.ledger_after_queueing);
    try testing.expectEqual(@as(u64, 2), probe.discarded);
    try testing.expectEqual(@as(u64, 0), probe.discarded_after);
    // Post-flush signal delivery: the fresh DOWN carried the registered
    // `normal` reason term.
    try testing.expectEqual(@as(u64, 0xA1), probe.post_flush_reason);
    // The reap barrier killed exactly the parked leftover, its teardown
    // completed before the barrier returned, and the following flush
    // discarded exactly its started-handshake message + its DOWN.
    try testing.expectEqual(@as(u64, 1), probe.reaped);
    try testing.expectEqual(@as(u64, 2), probe.discarded_after_reap);
    // Leak-exact NOW at every step, not deferred to ledger teardown: every
    // flushed payload (signal payloads + copied user payloads) returned its
    // ledger block, and every envelope page retired.
    try testing.expectEqual(@as(usize, 0), probe.ledger_after_flush);
    try testing.expectEqual(@as(usize, 0), probe.ledger_after_await);
    try testing.expectEqual(@as(usize, 0), probe.ledger_after_reap_flush);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
    const envelope_stats = runtime_state.envelope_pool.statistics();
    try testing.expectEqual(@as(u32, 0), envelope_stats.live_page_count);
    try testing.expectEqual(@as(u32, 0), envelope_stats.abandoned_page_count);
}

// -- P0-14 ROUND 8: the reap barrier's RETURN is a completed-teardown edge -----
//
// The single-shot cell above asserts the barrier's post-condition once per
// test-binary run, which is exactly the sampling rate at which a racy barrier
// looks green: the round-7 defect reproduced at 2/300 ReleaseFast runs. The
// barrier's contract is a per-wave invariant, so it is asserted per wave —
// `reap_barrier_wave_count` waves inside ONE runtime instance, every wave
// checked. A barrier keyed on an observable that moves BEFORE the victim's
// `DOWN` is pushed fails this cell essentially every run; a barrier keyed on
// completed teardown passes it every run.

/// Waves of the reap-barrier scenario the stress cell drives. Sized so a
/// per-wave failure probability as low as the round-7 defect's (~0.7%) is
/// caught with probability ~1 - (1 - 0.007)^512 ≈ 97%, while each wave is a
/// single spawn + kill (the whole cell is milliseconds).
const reap_barrier_wave_count: usize = 512;

/// Per-wave observations of the reap barrier — the FIRST wave that violates
/// the barrier's post-condition is recorded, so a failure names the wave and
/// the two counts instead of collapsing to a bare inequality.
const ReapBarrierStressProbe = struct {
    /// The stress driver's own pid — the parked leftovers' handshake address.
    driver_bits: u64 = 0,
    /// Waves actually driven (must equal `reap_barrier_wave_count`).
    waves_completed: usize = 0,
    /// Index of the first wave whose barrier post-condition was violated, or
    /// `reap_barrier_wave_count` when every wave held.
    first_violation_wave: usize = reap_barrier_wave_count,
    /// The offending wave's kill count (must be exactly 1: one leftover).
    violation_reaped: u64 = 0,
    /// The offending wave's discard count (must be exactly 2: the leftover's
    /// started-handshake message + its `DOWN`, both queued BEFORE the barrier
    /// returned).
    violation_discarded: u64 = 0,
    /// Payload-ledger live blocks after the final wave's flush — leak
    /// exactness must hold across every wave, not just the first.
    ledger_after_final_wave: usize = 0,
    finished: bool = false,
};

fn reapBarrierStressLeftoverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ReapBarrierStressProbe = @ptrCast(@alignCast(argument.?));
    // Same started-handshake as the single-shot cell: prove this process RAN
    // (its spawn trampoline freed the `SpawnClosure` ledger block) before the
    // barrier reaps it, so the wave measures a live straggler's teardown and
    // not the documented kill-while-queued deferral.
    const started: []const u8 = "wave-started";
    std.debug.assert(zap_proc_send(process, probe.driver_bits, started.ptr, started.len) == ZapProcStatus.ok);
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    unreachable; // nothing is ever sent — only the barrier's kill ends the park
}

fn reapBarrierStressDriverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ReapBarrierStressProbe = @ptrCast(@alignCast(argument.?));
    probe.driver_bits = zap_proc_self(process);

    for (0..reap_barrier_wave_count) |wave| {
        var leftover_ref: u64 = 0;
        _ = zap_proc_spawn_monitor(reapBarrierStressLeftoverEntry, probe, &leftover_ref);
        // Park until the leftover's handshake message is QUEUED (it ran).
        _ = zap_proc_next_event_kind(process);

        const reaped = zap_proc_reap_other_processes(process);
        const discarded = zap_proc_mailbox_flush(process);

        // The barrier ended exactly one leftover, and its teardown — through
        // the `DOWN` push — completed before the barrier returned, so the
        // flush that follows sees BOTH the handshake message and the `DOWN`.
        if ((reaped != 1 or discarded != 2) and probe.first_violation_wave == reap_barrier_wave_count) {
            probe.first_violation_wave = wave;
            probe.violation_reaped = reaped;
            probe.violation_discarded = discarded;
        }
        probe.waves_completed = wave + 1;
    }

    probe.ledger_after_final_wave = payloadLedgerLiveBlockCount();
    probe.finished = true;
}

test "abi: the reap barrier's return is a COMPLETED-teardown edge — every wave's DOWN is queued before the barrier returns" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    var probe = ReapBarrierStressProbe{};
    const driver_bits = zap_proc_spawn(reapBarrierStressDriverEntry, &probe);
    try testing.expect(driver_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expectEqual(reap_barrier_wave_count, probe.waves_completed);
    // Name the offending wave's counts when the invariant broke, so the
    // failure reads as "wave N reaped R / discarded D" rather than a bare
    // index mismatch.
    if (probe.first_violation_wave != reap_barrier_wave_count) {
        std.debug.print(
            "reap-barrier violation at wave {d}: reaped={d} (expected 1), discarded={d} (expected 2)\n",
            .{ probe.first_violation_wave, probe.violation_reaped, probe.violation_discarded },
        );
    }
    try testing.expectEqual(reap_barrier_wave_count, probe.first_violation_wave);
    // Leak-exact across every wave, not merely the first.
    try testing.expectEqual(@as(usize, 0), probe.ledger_after_final_wave);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
    const envelope_stats = runtime_state.envelope_pool.statistics();
    try testing.expectEqual(@as(u32, 0), envelope_stats.live_page_count);
    try testing.expectEqual(@as(u32, 0), envelope_stats.abandoned_page_count);
}

// -- P4-J4: the seeded deterministic M:N backend drives the real intrinsics
//    reproducibly (the plan-4.4 Zap-layer payoff, validated end-to-end) --------

const seeded_producer_count = 3;
const seeded_messages_per_producer = 4;
const seeded_message_total = seeded_producer_count * seeded_messages_per_producer;

/// A fan-in probe recording the ARRIVAL ORDER of producer tags at the consumer
/// — the observable whose reproducibility proves the seeded backend replays an
/// exact M:N interleaving THROUGH THE ABI (not just inside the kernel harness).
const SeededReproProbe = struct {
    consumer_pid_bits: u64 = 0,
    arrival_order: [seeded_message_total]u8 = @splat(0),
    received: usize = 0,
    pairwise_fifo_violation: bool = false,
    per_producer_next: [seeded_producer_count]u8 = @splat(0),
};

const SeededProducerArg = struct {
    probe: *SeededReproProbe,
    index: u8,
};

fn seededProducerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const arg: *SeededProducerArg = @ptrCast(@alignCast(argument.?));
    var sequence: u8 = 0;
    while (sequence < seeded_messages_per_producer) : (sequence += 1) {
        const payload = [2]u8{ arg.index, sequence }; // copied by the ABI (stack-safe)
        const status = zap_proc_send(process, arg.probe.consumer_pid_bits, &payload, payload.len);
        std.debug.assert(status == ZapProcStatus.ok);
        // Safepoint so seeded per-quantum budgets interleave sibling producers.
        zap_proc_yield_check(process);
    }
}

fn seededConsumerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SeededReproProbe = @ptrCast(@alignCast(argument.?));
    while (probe.received < seeded_message_total) {
        var payload_pointer: ?[*]const u8 = null;
        var payload_len: usize = 0;
        const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
        const bytes = payload_pointer.?[0..payload_len];
        const producer_index = bytes[0];
        const sequence = bytes[1];
        zap_proc_envelope_free(process, envelope);
        probe.arrival_order[probe.received] = producer_index;
        if (sequence != probe.per_producer_next[producer_index]) probe.pairwise_fifo_violation = true;
        probe.per_producer_next[producer_index] += 1;
        probe.received += 1;
    }
}

fn runSeededFanIn(seed: u64, probe: *SeededReproProbe, arguments: *[seeded_producer_count]SeededProducerArg) !void {
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(seed, 3));
    defer zap_proc_runtime_deinit();
    bindTestManager();

    const consumer_pid_bits = zap_proc_spawn(seededConsumerEntry, probe);
    try testing.expect(consumer_pid_bits != concurrency.Pid.invalid.toBits());
    probe.consumer_pid_bits = consumer_pid_bits;

    for (arguments, 0..) |*argument, producer_index| {
        argument.* = .{ .probe = probe, .index = @intCast(producer_index) };
        const producer_pid_bits = zap_proc_spawn(seededProducerEntry, argument);
        try testing.expect(producer_pid_bits != concurrency.Pid.invalid.toBits());
    }

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
}

test "abi: the seeded deterministic M:N backend replays an identical interleaving through the C-ABI intrinsics" {
    // Two runs under the SAME seed must produce a byte-identical arrival
    // interleaving at the consumer — the plan-4.4 payoff proved end-to-end
    // through `zap_proc_runtime_init`(seeded) / `spawn` / `send` /
    // `receive_park` / `run_until_quiescent`, not just inside the kernel harness.
    var first_probe = SeededReproProbe{};
    var first_arguments: [seeded_producer_count]SeededProducerArg = undefined;
    try runSeededFanIn(0x5EED_D06, &first_probe, &first_arguments);
    try testing.expectEqual(@as(usize, seeded_message_total), first_probe.received);
    try testing.expect(!first_probe.pairwise_fifo_violation);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());

    var second_probe = SeededReproProbe{};
    var second_arguments: [seeded_producer_count]SeededProducerArg = undefined;
    try runSeededFanIn(0x5EED_D06, &second_probe, &second_arguments);
    try testing.expectEqual(@as(usize, seeded_message_total), second_probe.received);
    try testing.expect(!second_probe.pairwise_fifo_violation);

    // Same seed ⇒ identical M:N arrival order through the ABI.
    try testing.expectEqualSlices(u8, &first_probe.arrival_order, &second_probe.arrival_order);
}

/// Probe for the ambient-handle and root-join intrinsics: the "root"
/// process records whether `zap_proc_current` matched its
/// entry-delivered handle, receives one message, and exits; a straggler
/// parks forever to prove the join returns before quiescence.
const AmbientJoinProbe = struct {
    root_pid_bits: u64 = 0,
    current_matched_entry_handle: bool = false,
    current_matched_after_park: bool = false,
    received_payload_len: usize = 0,
};

fn ambientRootEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *AmbientJoinProbe = @ptrCast(@alignCast(argument.?));
    probe.current_matched_entry_handle = zap_proc_current() == process;

    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.received_payload_len = payload_len;
    zap_proc_envelope_free(process, envelope);
    // The park suspended and resumed the fiber: the ambient handle must
    // still resolve to this process's own context.
    probe.current_matched_after_park = zap_proc_current() == process;
}

fn ambientSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *AmbientJoinProbe = @ptrCast(@alignCast(argument.?));
    const send_status = zap_proc_send(process, probe.root_pid_bits, "join", 4);
    std.debug.assert(send_status == ZapProcStatus.ok);
}

fn parkForeverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    @panic("the straggler must never receive a message");
}

test "abi: zap_proc_current is null on the driver thread and matches the entry handle inside a process" {
    try testing.expectEqual(@as(?*anyopaque, null), zap_proc_current());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    try testing.expectEqual(@as(?*anyopaque, null), zap_proc_current());

    var probe = AmbientJoinProbe{};
    const root_pid_bits = zap_proc_spawn(ambientRootEntry, &probe);
    try testing.expect(root_pid_bits != concurrency.Pid.invalid.toBits());
    probe.root_pid_bits = root_pid_bits;
    const sender_pid_bits = zap_proc_spawn(ambientSenderEntry, &probe);
    try testing.expect(sender_pid_bits != concurrency.Pid.invalid.toBits());

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.current_matched_entry_handle);
    try testing.expect(probe.current_matched_after_park);
    try testing.expectEqual(@as(usize, 4), probe.received_payload_len);
    // Back on the driver thread between/after quanta: null again.
    try testing.expectEqual(@as(?*anyopaque, null), zap_proc_current());
}

test "abi: zap_proc_run_until_exit joins the target and leaves stragglers for deinit" {
    try testing.expectEqual(ZapProcStatus.not_initialized, zap_proc_run_until_exit(0));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    // Deinit-then-assert is under test; the guard flag keeps failure paths
    // from leaking a live runtime into later tests (see the crash-teardown
    // test above for the rationale).
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();

    const straggler_pid_bits = zap_proc_spawn(parkForeverEntry, null);
    try testing.expect(straggler_pid_bits != concurrency.Pid.invalid.toBits());

    var probe = AmbientJoinProbe{};
    const root_pid_bits = zap_proc_spawn(ambientRootEntry, &probe);
    try testing.expect(root_pid_bits != concurrency.Pid.invalid.toBits());
    probe.root_pid_bits = root_pid_bits;
    const sender_pid_bits = zap_proc_spawn(ambientSenderEntry, &probe);
    try testing.expect(sender_pid_bits != concurrency.Pid.invalid.toBits());

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(root_pid_bits));

    // The root is gone; the parked straggler is still live (reaped at deinit).
    try testing.expectEqual(@as(usize, 4), probe.received_payload_len);
    try testing.expectEqual(@as(i64, 1), runtime_state.backend.production_pool.liveProcessCount());

    // Joining a dead pid returns immediately.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(root_pid_bits));

    // Program-shutdown semantics: deinit tears the straggler down.
    zap_proc_runtime_deinit();
    runtime_live = false;
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

test "abi: observability — process listing, scheduler surfaces, and the trace-OFF read API (P6-J6)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    // Deinit-then-assert is under test (the straggler reap + ledger check at
    // the end); the guard flag keeps any failed expectation above it from
    // leaking a live runtime into the ~19 later abi tests (the P6 round-2
    // `already_initialized` cascade).
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();

    // Stale-handle and never-captured behavior is total (no traps): the
    // all-zero handle misses generation validation typed.
    try testing.expectEqual(@as(i64, -1), zap_introspect_count(0));
    try testing.expectEqual(@as(u64, 0), zap_introspect_pid(0, 0));
    try testing.expectEqual(@as(i64, -1), zap_introspect_state(0, 0));

    // Two parked stragglers to list, and a root whose exit stops the run.
    const first_pid_bits = zap_proc_spawn(parkForeverEntry, null);
    const second_pid_bits = zap_proc_spawn(parkForeverEntry, null);
    const root_pid_bits = zap_proc_spawn(immediateExitEntry, null);
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(root_pid_bits));

    // Process listing: exactly the two live stragglers, both named. Each is
    // `.waiting` (parked) or — if the root exited before a core gave it a
    // quantum — still `.runnable`; the listing is point-in-time, never a
    // stop-the-world (introspection.zig's consistency contract). Every
    // violation prints its observed state: a bare `expect` here once failed
    // "without output" in-suite, which made the flake undiagnosable.
    // P0-12: the capture returns an opaque snapshot HANDLE (detached — the
    // driver thread owns the release); the getters read that one retained,
    // immutable generation.
    const snapshot = zap_introspect_capture(null);
    try testing.expect(snapshot != 0);
    const captured = zap_introspect_count(snapshot);
    try testing.expectEqual(@as(i64, 2), captured);
    var found_first = false;
    var found_second = false;
    var index: u64 = 0;
    while (index < @as(u64, @intCast(captured))) : (index += 1) {
        const pid_bits = zap_introspect_pid(snapshot, index);
        if (pid_bits == first_pid_bits) found_first = true;
        if (pid_bits == second_pid_bits) found_second = true;
        const state_code = zap_introspect_state(snapshot, index);
        if (!(state_code == 1 or state_code == 3)) { // runnable | waiting
            std.debug.print(
                "captured process {d} (pid 0x{x}) in unexpected state code {d} (want runnable=1 or waiting=3)\n",
                .{ index, pid_bits, state_code },
            );
            return error.TestUnexpectedResult;
        }
        try testing.expectEqual(@as(u64, 0), zap_introspect_mailbox_depth(snapshot, index));
    }
    if (!found_first or !found_second) {
        std.debug.print(
            "straggler listing mismatch: want pids 0x{x} and 0x{x}, captured 0x{x} and 0x{x}\n",
            .{ first_pid_bits, second_pid_bits, zap_introspect_pid(snapshot, 0), zap_introspect_pid(snapshot, 1) },
        );
        return error.TestUnexpectedResult;
    }
    // Past-the-count getters are total (against the LIVE handle — distinct
    // from the stale-handle sentinels above).
    try testing.expectEqual(@as(u64, 0), zap_introspect_pid(snapshot, @intCast(captured)));
    try testing.expectEqual(@as(i64, -1), zap_introspect_state(snapshot, @intCast(captured)));
    // The detached handle releases cleanly; the store reclaims its
    // generation when the publication moves on.
    try testing.expect(zap_introspect_release(null, snapshot));
    try testing.expect(!zap_introspect_release(null, snapshot));

    // Scheduler surfaces. The run has returned (workers joined), so every
    // utilization window is CLOSED and the busy/parked split is frozen and
    // exact: busy + parked == window, per core.
    const core_count = zap_sched_core_count();
    try testing.expect(core_count >= 1);
    var total_window_nanos: u64 = 0;
    var core_index: u64 = 0;
    while (core_index < core_count) : (core_index += 1) {
        const window = zap_sched_window_nanos(core_index);
        const parked = zap_sched_parked_nanos(core_index);
        const busy = zap_sched_busy_nanos(core_index);
        total_window_nanos += window;
        if (window != busy + parked) {
            std.debug.print(
                "core {d} utilization split broken: window={d} busy={d} parked={d}\n",
                .{ core_index, window, busy, parked },
            );
            return error.TestUnexpectedResult;
        }
    }
    // The root provably ran a quantum SOMEWHERE, so at least one core
    // measured a nonzero window. Deliberately NOT asserted per-core: under
    // work stealing a worker can steal and finish the whole run before the
    // driver's (core 0) loop observes its first `stopping` check, leaving
    // core 0 an episode shorter than one CLOCK_UPTIME_RAW tick (~42 ns on
    // Apple Silicon) that quantizes to a zero-span window — the pre-P7-J1
    // in-suite ReleaseFast flake, which asserted core 0 specifically.
    if (total_window_nanos == 0) {
        std.debug.print(
            "no core measured a utilization window (core_count={d})\n",
            .{core_count},
        );
        return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(u64, 0), zap_sched_global_queue_depth());
    // Out-of-range core indexes are total.
    try testing.expectEqual(@as(u64, 0), zap_sched_run_queue_depth(core_count + 7));
    try testing.expectEqual(@as(u64, 0), zap_sched_window_nanos(core_count + 7));

    // The trace read surface in a trace-OFF kernel build (this test binary):
    // disabled and permanently empty but TOTAL — capture still mints an
    // owned snapshot handle over the empty generation (I9), every getter
    // reports empty/out-of-range, and close is typed.
    try testing.expect(!zap_trace_enabled());
    const trace_snapshot = zap_trace_capture(null);
    try testing.expect(trace_snapshot != 0);
    try testing.expectEqual(@as(i64, 0), zap_trace_count(trace_snapshot));
    try testing.expectEqual(@as(i64, 0), zap_trace_kind(trace_snapshot, 0));
    try testing.expectEqual(@as(u64, 0), zap_trace_pid(trace_snapshot, 0));
    try testing.expectEqual(@as(u64, 0), zap_trace_sequence(trace_snapshot, 0));
    try testing.expect(zap_trace_release(null, trace_snapshot));
    zap_trace_reset();

    // Deinit reaps the stragglers and revokes the observability stores
    // (no handle outlives its release, so they self-free synchronously).
    zap_proc_runtime_deinit();
    runtime_live = false;
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
    try testing.expectEqual(@as(u64, 0), zap_observability_live_generation_count());
}

// ---------------------------------------------------------------------------
// P0-12 tests — the handle-based observability ABI (immutable snapshot
// generations). These pin the implemented export surface (the count/index
// exports they replaced could not express retention, typed stale handles,
// or teardown drains):
//
//   export fn zap_introspect_capture(process: ?*anyopaque) callconv(.c) u64;
//     — returns an opaque SNAPSHOT HANDLE (0 = typed failure: uninitialized,
//       shut down, or OOM; never a count). A null process captures DETACHED
//       (no per-process ledger entry; explicit release required).
//   export fn zap_introspect_count(snapshot: u64) callconv(.c) i64;
//     — the snapshot's immutable record count (-1 = stale/revoked handle).
//   export fn zap_introspect_pid/state/mailbox_depth/heap_bytes(snapshot,
//     index) — whole-record field copies out of the RETAINED generation
//     (0 / -1 = out of range OR invalid handle; never a deref).
//   export fn zap_introspect_release(process: ?*anyopaque, snapshot: u64)
//     callconv(.c) bool — explicit close (false = stale handle, no fault).
//   export fn zap_trace_capture/trace_sequence/trace_timestamp_nanos/
//     trace_kind/trace_pid/trace_peer/trace_detail/trace_release — the same
//     handle discipline for the trace ring.
//   export fn zap_observability_live_generation_count() callconv(.c) u64;
//     — test/diagnostic live-generation counter across both stores.
// ---------------------------------------------------------------------------

/// The observations a retained-snapshot probe records inside a process.
const ObservabilityRetainProbe = struct {
    captured_count: i64 = -1,
    first_pid_bits: u64 = 0,
    first_state: i64 = -2,
    second_count: i64 = -1,
    re_read_pid_bits: u64 = 0,
    re_read_state: i64 = -2,
    release_ok: bool = false,
    stale_count: i64 = -2,
    stale_pid_bits: u64 = 0xdead_beef,
    double_release_ok: bool = true,
};

fn observabilityRetainProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ObservabilityRetainProbe = @ptrCast(@alignCast(argument.?));
    const snapshot = zap_introspect_capture(process);
    probe.captured_count = zap_introspect_count(snapshot);
    probe.first_pid_bits = zap_introspect_pid(snapshot, 0);
    probe.first_state = zap_introspect_state(snapshot, 0);
    // A SECOND capture publishes a NEW generation; the retained handle MUST
    // keep reading ITS OWN immutable generation (P0-12 I1/I3 — the D1/D2/D4
    // defect shape: the old shared storage was overwritten by this call).
    const second = zap_introspect_capture(process);
    probe.second_count = zap_introspect_count(second);
    probe.re_read_pid_bits = zap_introspect_pid(snapshot, 0);
    probe.re_read_state = zap_introspect_state(snapshot, 0);
    probe.release_ok = zap_introspect_release(process, snapshot);
    // Stale handle: typed invalid-class sentinels, never a deref (I8).
    probe.stale_count = zap_introspect_count(snapshot);
    probe.stale_pid_bits = zap_introspect_pid(snapshot, 0);
    probe.double_release_ok = zap_introspect_release(process, snapshot);
    _ = zap_introspect_release(process, second);
}

test "abi: a retained introspection snapshot is immutable across later captures and fails typed after release (P0-12)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();

    var probe = ObservabilityRetainProbe{};
    const root_bits = zap_proc_spawn(observabilityRetainProbeEntry, &probe);
    try testing.expect(root_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(root_bits));

    // The probing process was the only live process: it captured exactly
    // itself, running, at index 0.
    try testing.expectEqual(@as(i64, 1), probe.captured_count);
    try testing.expectEqual(root_bits, probe.first_pid_bits);
    try testing.expectEqual(@as(i64, 2), probe.first_state); // running
    // The second capture did not disturb the retained generation's bytes.
    try testing.expect(probe.second_count >= 1);
    try testing.expectEqual(probe.first_pid_bits, probe.re_read_pid_bits);
    try testing.expectEqual(probe.first_state, probe.re_read_state);
    // Release is typed; the stale handle fails with the documented
    // invalid-class sentinels and a double release never faults.
    try testing.expect(probe.release_ok);
    try testing.expectEqual(@as(i64, -1), probe.stale_count);
    try testing.expectEqual(@as(u64, 0), probe.stale_pid_bits);
    try testing.expect(!probe.double_release_ok);

    zap_proc_runtime_deinit();
    runtime_live = false;
}

/// Shared state for the independent-observer-lifetimes drain test.
const ObservabilityDrainProbe = struct {
    holder_holding: std.atomic.Value(u32) = .init(0),
    leaver_ran: std.atomic.Value(u32) = .init(0),
    baseline: u64 = 0,
    mid_count: u64 = 0,
    timed_out: bool = false,
};

/// Captures a snapshot and parks FOREVER with the handle still open — the
/// killed-at-teardown observer whose ledger drain runtime deinit must run.
fn observabilityHolderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ObservabilityDrainProbe = @ptrCast(@alignCast(argument.?));
    const snapshot = zap_introspect_capture(process);
    std.debug.assert(snapshot != 0);
    probe.holder_holding.store(1, .release);
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    @panic("the holder must never receive a message");
}

/// Captures a snapshot and exits NORMALLY without releasing — the
/// exited-mid-observation observer whose teardown drain must fire while a
/// concurrent observer's generation survives (P0-12 I6).
fn observabilityLeaverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ObservabilityDrainProbe = @ptrCast(@alignCast(argument.?));
    const snapshot = zap_introspect_capture(process);
    std.debug.assert(snapshot != 0);
    _ = zap_introspect_count(snapshot);
    probe.leaver_ran.store(1, .release);
}

/// Root: polls (bounded) until the holder is parked with its handle open
/// AND the leaver's exit drained exactly its own generation — the live
/// count returning to baseline+1 (holder's retain only) is the INDEPENDENT
/// LIFETIMES proof (I6): one observer's teardown never touches another's.
fn observabilityDrainRootEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ObservabilityDrainProbe = @ptrCast(@alignCast(argument.?));
    var polls: usize = 0;
    while (polls < 2000) : (polls += 1) {
        const holding = probe.holder_holding.load(.acquire) == 1;
        const leaver_done = probe.leaver_ran.load(.acquire) == 1;
        const count = zap_observability_live_generation_count();
        if (holding and leaver_done and count == probe.baseline + 1) {
            probe.mid_count = count;
            return;
        }
        _ = zap_proc_receive_wait_timeout(process, 1_000_000); // 1 ms
    }
    probe.timed_out = true;
}

test "abi: observer teardown drains snapshot handles independently — exit and kill never disturb another observer (P0-12)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();

    var probe = ObservabilityDrainProbe{};
    probe.baseline = zap_observability_live_generation_count();

    const holder_bits = zap_proc_spawn(observabilityHolderEntry, &probe);
    try testing.expect(holder_bits != concurrency.Pid.invalid.toBits());
    const leaver_bits = zap_proc_spawn(observabilityLeaverEntry, &probe);
    try testing.expect(leaver_bits != concurrency.Pid.invalid.toBits());
    const root_bits = zap_proc_spawn(observabilityDrainRootEntry, &probe);
    try testing.expect(root_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(root_bits));

    // The leaver's generation was drained at ITS teardown (normal exit,
    // handle never released) while the holder's retained generation
    // survived untouched: exactly baseline + 1 (the holder) was live.
    try testing.expect(!probe.timed_out);
    try testing.expectEqual(probe.baseline + 1, probe.mid_count);

    // Deinit KILLS the parked holder mid-observation (a non-cooperative
    // teardown point): its ledger drain releases its handle, and the
    // publication revocation frees the stores' own generations — nothing
    // observability-owned outlives the runtime without a live reader (D6).
    zap_proc_runtime_deinit();
    runtime_live = false;
    try testing.expectEqual(@as(u64, 0), zap_observability_live_generation_count());
}

test "abi: a detached snapshot retained across runtime deinit stays valid until release; capture after deinit fails typed (P0-12 I7/I8)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    var runtime_live = true;
    defer if (runtime_live) zap_proc_runtime_deinit();
    bindTestManager();

    // One parked straggler so the capture lists a real process.
    const straggler_bits = zap_proc_spawn(parkForeverEntry, null);
    try testing.expect(straggler_bits != concurrency.Pid.invalid.toBits());
    const driver_bits = zap_proc_spawn(immediateExitEntry, null);
    try testing.expect(driver_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(driver_bits));

    // Driver-thread capture (null process = detached owner, no ledger).
    const snapshot = zap_introspect_capture(null);
    try testing.expect(snapshot != 0);
    const captured_count = zap_introspect_count(snapshot);
    try testing.expect(captured_count >= 1);
    const first_pid_bits = zap_introspect_pid(snapshot, 0);
    try testing.expect(first_pid_bits != 0);

    // Runtime deinit kills the straggler and revokes the publications, but
    // the DETACHED retain keeps its generation fully valid (I7): every read
    // through the retained handle returns the generation's original bytes.
    zap_proc_runtime_deinit();
    runtime_live = false;
    try testing.expectEqual(captured_count, zap_introspect_count(snapshot));
    try testing.expectEqual(first_pid_bits, zap_introspect_pid(snapshot, 0));
    try testing.expect(zap_introspect_state(snapshot, 0) >= 0);

    // NEW captures after deinit fail typed (0 handle — never aliased to a
    // success), never publishing anything partial (I7/I11).
    try testing.expectEqual(@as(u64, 0), zap_introspect_capture(null));

    // The last release reclaims the generation; the handle is then
    // stale-typed forever (I8) and the live counter reaches zero.
    try testing.expect(zap_introspect_release(null, snapshot));
    try testing.expectEqual(@as(i64, -1), zap_introspect_count(snapshot));
    try testing.expectEqual(@as(u64, 0), zap_introspect_pid(snapshot, 0));
    try testing.expect(!zap_introspect_release(null, snapshot));
    try testing.expectEqual(@as(u64, 0), zap_observability_live_generation_count());
}

fn deadLetterSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const status_out: *i32 = @ptrCast(@alignCast(argument.?));
    // A never-issued pid: slot 7, generation 1 was released by no one —
    // any stale/forged pid dead-letters through the table lookup.
    const forged = concurrency.Pid{
        .slot = 7,
        .generation = 999,
        .model = .refcounted,
        .node = 0,
    };
    status_out.* = zap_proc_send(process, forged.toBits(), "x", 1);
}

test "abi: send to a dead pid dead-letters and reclaims the payload block" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var observed_status: i32 = std.math.minInt(i32);
    const pid_bits = zap_proc_spawn(deadLetterSenderEntry, &observed_status);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.dead_lettered, observed_status);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

// ---------------------------------------------------------------------------
// Flight reclaim discipline (Blob/Socket flights; P6-J2, S3, P1-PROG-03a).
//
// The kernel is payload-agnostic — a flight is an opaque root pointer plus
// the caller's reclaim hook (`zap_proc_send_flight`). These tests pin the
// contract's three legs at the kernel level with a counting hook (the region
// legs — reclaim through the kernel-stamped witness — are the
// `abi: relocation` cells K4, K7, K8, K11):
//
//   * dead-letter  → the payload was never enqueued; the kernel must NOT
//                    invoke the reclaim (the CALLER re-owns the reference);
//   * teardown-drain → a delivered-but-never-received flight envelope drained
//                    by the receiver's teardown must reclaim EXACTLY ONCE;
//   * delivered+taken → `zap_proc_envelope_take_flight` transfers ownership
//                    and clears the fragment, so the following envelope free
//                    must NOT reclaim.
// ---------------------------------------------------------------------------

/// Counting stand-in for a runtime flight-reclaim hook (`blobFlightReclaim`):
/// the kernel only ever INVOKES the hook (never interprets the payload), so
/// the invocation count is the whole contract under test. The payload is a
/// static buffer — nothing to free.
var moved_reclaim_invocations: usize = 0;
var moved_payload_storage: [64]u8 = [_]u8{0xAB} ** 64;

fn countingMovedReclaim(payload_pointer: [*]const u8) callconv(.c) void {
    _ = payload_pointer;
    moved_reclaim_invocations += 1;
}

fn movedDeadLetterSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const status_out: *i32 = @ptrCast(@alignCast(argument.?));
    const forged = concurrency.Pid{
        .slot = 7,
        .generation = 999,
        .model = .refcounted,
        .node = 0,
    };
    status_out.* = zap_proc_send_flight(
        process,
        forged.toBits(),
        &moved_payload_storage,
        moved_payload_storage.len,
        countingMovedReclaim,
    );
}

test "abi: send_flight to a dead pid dead-letters WITHOUT invoking the flight reclaim (the caller re-owns the reference)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    moved_reclaim_invocations = 0;

    var observed_status: i32 = std.math.minInt(i32);
    const pid_bits = zap_proc_spawn(movedDeadLetterSenderEntry, &observed_status);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Nothing was enqueued and nothing was consumed: the kernel must leave
    // the orphan to the caller (the runtime re-adopts + releases it), so the
    // reclaim hook fires ZERO times.
    try testing.expectEqual(ZapProcStatus.dead_lettered, observed_status);
    try testing.expectEqual(@as(usize, 0), moved_reclaim_invocations);
}

/// Probe threading the receive-once receiver's pid to the moved-payload
/// sender.
const MovedTeardownProbe = struct {
    receiver_pid_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
};

/// Receives exactly ONE message (the plain marker), then exits — leaving
/// whatever else is in its mailbox for the exit-teardown drain.
fn movedTeardownReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
}

fn movedTeardownSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *MovedTeardownProbe = @ptrCast(@alignCast(argument.?));
    // Pairwise FIFO: the plain marker is received first; the moved envelope
    // is still queued when the receiver exits after its single receive.
    _ = zap_proc_send(process, probe.receiver_pid_bits, "m", 1);
    probe.send_status = zap_proc_send_flight(
        process,
        probe.receiver_pid_bits,
        &moved_payload_storage,
        moved_payload_storage.len,
        countingMovedReclaim,
    );
}

test "abi: a flight envelope drained at receiver teardown runs the flight reclaim exactly once" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    moved_reclaim_invocations = 0;

    // The receiver receives ONE plain marker then exits, so the moved
    // envelope (sent after the marker — pairwise FIFO) is still in its
    // mailbox at exit: the receiver dies before adopting, and the teardown
    // drain (`reclaimUndeliveredEnvelope`) must run the moved reclaim
    // exactly once.
    var probe = MovedTeardownProbe{};
    const receiver_bits = zap_proc_spawn(movedTeardownReceiverEntry, null);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(movedTeardownSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Delivered, receiver exited without adopting → drained exactly once.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expectEqual(@as(usize, 1), moved_reclaim_invocations);
}

/// Probe for the delivered+adopted leg: the receiver records the moved root
/// it took ownership of.
const MovedAdoptProbe = struct {
    receiver_pid_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
    taken_root: ?[*]const u8 = null,
};

fn movedAdoptReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *MovedAdoptProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    // Take ownership of the moved graph (clears the fragment), then free the
    // envelope header — which must NOT invoke the reclaim.
    probe.taken_root = zap_proc_envelope_take_flight(envelope);
    zap_proc_envelope_free(process, envelope);
}

fn movedAdoptSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *MovedAdoptProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send_flight(
        process,
        probe.receiver_pid_bits,
        &moved_payload_storage,
        moved_payload_storage.len,
        countingMovedReclaim,
    );
}

test "abi: a delivered flight envelope whose payload is TAKEN is never reclaimed by envelope_free" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    moved_reclaim_invocations = 0;

    var probe = MovedAdoptProbe{};
    const receiver_bits = zap_proc_spawn(movedAdoptReceiverEntry, &probe);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(movedAdoptSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Ownership transferred BY POINTER (zero copy — the exact root crossed),
    // and the ordinary envelope free ran with a cleared fragment: no reclaim.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.taken_root != null);
    try testing.expectEqual(@intFromPtr(&moved_payload_storage), @intFromPtr(probe.taken_root.?));
    try testing.expectEqual(@as(usize, 0), moved_reclaim_invocations);
}

/// Probe for the cross-model stale-pid dead-letter test (P3-J4 §2.4): a sender
/// records the `zap_proc_send` status of a message aimed at a STALE pid whose
/// pid-table slot has been recycled by a DIFFERENT-model process.
const StaleCrossModelProbe = struct {
    stale_target_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
    finished: bool = false,
};

fn staleCrossModelSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *StaleCrossModelProbe = @ptrCast(@alignCast(argument.?));
    // Aim a payload at the stale ARC pid whose slot an Arena process recycled.
    // `zap_proc_send` → `context.send` → `pid_table.lookup`, which validates
    // {model, generation} as one atomic unit (generation first), so this must
    // dead-letter rather than deliver ARC-shaped bytes into the Arena process.
    probe.send_status = zap_proc_send(process, probe.stale_target_bits, "x", 1);
    probe.finished = true;
}

test "abi: send to a stale cross-model pid (slot recycled ARC→Arena) dead-letters (P3-J4 §2.4 invariant)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();

    // Slot 0 = manifest bulk (Arena model, caps=0x0); slot 1 = refcounted
    // (ARC model, caps=0x1) — the real ARC+Arena two-manager binary shape.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_bind_manager(@ptrCast(&TestManagerCore.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&test_refcounted_core)));

    // Batch 1: spawn an ARC (refcounted) process, capture its pid, and run it
    // to exit so its pid-table slot is released (generation bumped) — the
    // precondition for a same-slot recycle under a different model.
    var alloc_probe = PerProcessAllocProbe{ .byte_length = 8 };
    const arc_pid_bits = zap_proc_spawn_at(perProcessAllocatingEntry, &alloc_probe, 1);
    try testing.expect(arc_pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(pid_table.ReclamationModel.refcounted, concurrency.Pid.fromBits(arc_pid_bits).model);
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Batch 2: spawn an Arena (bulk) process that RECYCLES the freed slot, and
    // a sender aimed at the STALE ARC pid. The Arena process reuses the slot
    // with a bumped generation and NEW (bulk_or_never) model bits.
    const arena_pid_bits = zap_proc_spawn_at(perProcessAllocatingEntry, &alloc_probe, 0);
    try testing.expect(arena_pid_bits != concurrency.Pid.invalid.toBits());
    const arc_pid = concurrency.Pid.fromBits(arc_pid_bits);
    const arena_pid = concurrency.Pid.fromBits(arena_pid_bits);
    // The Arena process recycled the ARC process's slot (same slot, bumped
    // generation, different model) — the exact stale-model-bit hazard §2.4
    // closes.
    try testing.expectEqual(arc_pid.slot, arena_pid.slot);
    try testing.expect(arc_pid.generation != arena_pid.generation);
    try testing.expectEqual(pid_table.ReclamationModel.bulk_or_never, arena_pid.model);

    var stale_probe = StaleCrossModelProbe{ .stale_target_bits = arc_pid_bits };
    const sender_bits = zap_proc_spawn(staleCrossModelSenderEntry, &stale_probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // The stale ARC pid resolved to a GENERATION mismatch — never to the live
    // Arena process on its recycled slot — so the send dead-lettered. A stale
    // sender can NEVER mis-emit an ARC-shaped layout into an arena heap: the
    // §2.4 cross-model pid invariant, proven end-to-end through the send path.
    try testing.expect(stale_probe.finished);
    try testing.expectEqual(ZapProcStatus.dead_lettered, stale_probe.send_status);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

fn oneShotReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    // Exit after ONE receive: a second pending message stays in the
    // mailbox and is dead-lettered by teardown.
}

fn doubleSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const target_bits: *const u64 = @ptrCast(@alignCast(argument.?));
    std.debug.assert(zap_proc_send(process, target_bits.*, "first", 5) == ZapProcStatus.ok);
    std.debug.assert(zap_proc_send(process, target_bits.*, "second", 6) == ZapProcStatus.ok);
}

test "abi: a copied payload still queued when its receiver ends is freed by the receiver's teardown" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var receiver_pid_bits = zap_proc_spawn(oneShotReceiverEntry, null);
    try testing.expect(receiver_pid_bits != concurrency.Pid.invalid.toBits());
    const sender_pid_bits = zap_proc_spawn(doubleSenderEntry, &receiver_pid_bits);
    try testing.expect(sender_pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // The receiver ended with the second payload still queued. Its teardown
    // drain freed that payload's ledger block with the envelope, so nothing
    // is left for the deinit sweep.
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

// -- Copied-payload retention at receiver teardown ------------------------------
//
// A receiver that ends with copied payloads queued in its mailbox, or with one
// held in its envelope custody (P0-01), frees every one of their ledger blocks
// in its own teardown, before `DOWN` reaches a monitor. Otherwise a sender pins
// memory until runtime deinit just by sending to processes that die.

/// The body length of every copied payload the retention cells send to the
/// receiver that dies. No spawn closure, signal payload or dead-letter forward
/// has this length, so the observing allocator can tell these blocks apart.
const retention_payload_length: usize = 41;
/// Payloads still queued when the receiver ends (one more is held in custody).
const retention_queued_payload_count: usize = 8;
var retention_payload_bytes: [retention_payload_length]u8 = @splat(0x41);

/// A thread-safe backing allocator for the ledger that forwards to `child` and
/// watches the frees of retention-payload blocks: each one is counted, and one
/// freed while the monitor's mailbox already holds `DOWN` is recorded. The
/// monitor queues nothing else in its own mailbox, so a non-zero depth there
/// means the dying process's `DOWN` came first.
const DownOrderObservingAllocator = struct {
    child: std.mem.Allocator,
    monitor_mailbox: std.atomic.Value(?*mailbox_module.Mailbox) = .init(null),
    retention_block_free_count: std.atomic.Value(usize) = .init(0),
    retention_block_freed_after_down: std.atomic.Value(bool) = .init(false),

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocate,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator(observer: *DownOrderObservingAllocator) std.mem.Allocator {
        return .{ .ptr = observer, .vtable = &vtable };
    }

    fn fromContext(context: *anyopaque) *DownOrderObservingAllocator {
        return @ptrCast(@alignCast(context));
    }

    fn allocate(context: *anyopaque, length: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        return fromContext(context).child.rawAlloc(length, alignment, return_address);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_length: usize, return_address: usize) bool {
        return fromContext(context).child.rawResize(memory, alignment, new_length, return_address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_length: usize, return_address: usize) ?[*]u8 {
        return fromContext(context).child.rawRemap(memory, alignment, new_length, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const observer = fromContext(context);
        if (memory.len == @sizeOf(LedgerBlock) + retention_payload_length) {
            if (observer.monitor_mailbox.load(.acquire)) |monitor_mailbox| {
                if (monitor_mailbox.depth() != 0) observer.retention_block_freed_after_down.store(true, .release);
            }
            _ = observer.retention_block_free_count.fetchAdd(1, .acq_rel);
        }
        observer.child.rawFree(memory, alignment, return_address);
    }
};

var retention_observer: ?*DownOrderObservingAllocator = null;

const PayloadRetentionAtTeardownProbe = struct {
    exit_shape: HeldEnvelopeExit,
    sent_count: usize = 0,
    victim_holding: std.atomic.Value(bool) = .init(false),
    victim_release: std.atomic.Value(bool) = .init(false),
    down_kind: i64 = -1,
    ledger_blocks_at_down: usize = std.math.maxInt(usize),
    retention_frees_at_down: usize = std.math.maxInt(usize),
    finished: bool = false,
};

/// Take the first payload into custody and keep it there, then wait while the
/// monitor queues the rest. End by the probe's shape: a self-exit or a fault
/// once released, or the monitor's kill at a yield.
fn retentionVictimEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PayloadRetentionAtTeardownProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.victim_holding.store(true, .release);
    const context = contextFromHandle(process);
    while (!probe.victim_release.load(.acquire)) context.yieldNow();
    switch (probe.exit_shape) {
        .self_exit => zap_proc_exit(process),
        .faulted => zap_proc_fault_exit(process, raise_cell_fault_reason_term),
        .killed => unreachable,
    }
}

fn retentionMonitorEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PayloadRetentionAtTeardownProbe = @ptrCast(@alignCast(argument.?));
    const observer = retention_observer.?;
    const context = contextFromHandle(process);
    observer.monitor_mailbox.store(&context.record.pcb.mailbox, .release);
    var monitor_ref: u64 = 0;
    const victim_bits = zap_proc_spawn_monitor(retentionVictimEntry, probe, &monitor_ref);
    if (zap_proc_send(process, victim_bits, &retention_payload_bytes, retention_payload_length) == ZapProcStatus.ok) {
        probe.sent_count += 1;
    }
    while (!probe.victim_holding.load(.acquire)) context.yieldNow();
    for (0..retention_queued_payload_count) |_| {
        if (zap_proc_send(process, victim_bits, &retention_payload_bytes, retention_payload_length) == ZapProcStatus.ok) {
            probe.sent_count += 1;
        }
    }
    switch (probe.exit_shape) {
        .killed => _ = zap_proc_kill(process, victim_bits),
        .self_exit, .faulted => probe.victim_release.store(true, .release),
    }
    _ = zap_proc_await_signal(process);
    probe.down_kind = zap_proc_last_signal_kind(process);
    // `await_signal` freed the `DOWN` payload, so every block still live here
    // belongs to the dead process.
    probe.ledger_blocks_at_down = payloadLedgerLiveBlockCount();
    probe.retention_frees_at_down = observer.retention_block_free_count.load(.acquire);
    observer.monitor_mailbox.store(null, .release);
    probe.finished = true;
}

fn expectRetainedPayloadsFreedBeforeDown(exit_shape: HeldEnvelopeExit) !void {
    // The production pool on two real cores: the monitor and the dying process
    // may run on different threads, which is where the ordering is observable.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitProductionForTest(.{ .scheduler_count = 2 }));
    defer zap_proc_runtime_deinit();
    var observer = DownOrderObservingAllocator{ .child = runtime_state.ledger.backing_allocator };
    runtime_state.ledger.backing_allocator = observer.allocator();
    retention_observer = &observer;
    defer retention_observer = null;
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    var probe = PayloadRetentionAtTeardownProbe{ .exit_shape = exit_shape };
    try testing.expect(zap_proc_spawn(retentionMonitorEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expectEqual(retention_queued_payload_count + 1, probe.sent_count);
    try testing.expectEqual(@as(i64, 2), probe.down_kind);
    // The held payload and every queued one were freed by the teardown, all
    // before `DOWN` was queued for the monitor.
    try testing.expect(!observer.retention_block_freed_after_down.load(.acquire));
    try testing.expectEqual(retention_queued_payload_count + 1, probe.retention_frees_at_down);
    try testing.expectEqual(@as(usize, 0), probe.ledger_blocks_at_down);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

test "teardown: copied payloads queued at and held by a receiver are freed before DOWN reaches a monitor on another core (exit)" {
    try expectRetainedPayloadsFreedBeforeDown(.self_exit);
}

test "teardown: copied payloads queued at and held by a receiver are freed before DOWN reaches a monitor on another core (fault)" {
    try expectRetainedPayloadsFreedBeforeDown(.faulted);
}

test "teardown: copied payloads queued at and held by a receiver are freed before DOWN reaches a monitor on another core (kill)" {
    try expectRetainedPayloadsFreedBeforeDown(.killed);
}

const UnstartedSpawnProbe = struct {
    victim_ran: bool = false,
    kill_status: i32 = std.math.minInt(i32),
    down_kind: i64 = -1,
    ledger_blocks_at_down: usize = std.math.maxInt(usize),
    finished: bool = false,
};

fn unstartedVictimEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    const probe: *UnstartedSpawnProbe = @ptrCast(@alignCast(argument.?));
    probe.victim_ran = true;
}

/// Spawn a monitored child and kill it before this process yields, so the
/// child is torn down without ever having run: its spawn closure never reached
/// the trampoline that frees it.
fn unstartedSpawnKillerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *UnstartedSpawnProbe = @ptrCast(@alignCast(argument.?));
    var monitor_ref: u64 = 0;
    const victim_bits = zap_proc_spawn_monitor(unstartedVictimEntry, probe, &monitor_ref);
    probe.kill_status = zap_proc_kill(process, victim_bits);
    _ = zap_proc_await_signal(process);
    probe.down_kind = zap_proc_last_signal_kind(process);
    // `await_signal` freed the `DOWN` payload, so a block still live here is
    // the dead child's spawn closure.
    probe.ledger_blocks_at_down = payloadLedgerLiveBlockCount();
    probe.finished = true;
}

test "teardown: a process killed before its first quantum frees its spawn closure before DOWN" {
    // Single seeded core: the killer runs until it parks, so the child cannot
    // run before the kill.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x1A4E_B002, 1));
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    var probe = UnstartedSpawnProbe{};
    try testing.expect(zap_proc_spawn(unstartedSpawnKillerEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expect(!probe.victim_ran);
    try testing.expectEqual(ZapProcStatus.ok, probe.kill_status);
    try testing.expectEqual(@as(i64, 2), probe.down_kind);
    try testing.expectEqual(@as(usize, 0), probe.ledger_blocks_at_down);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

/// Copied payloads a receiver still has queued when it ends.
const dead_letter_retention_queued_count: usize = 5;
/// Sends to the dead receiver, each forwarded to the sink.
const dead_letter_retention_forward_count: usize = 4;
const dead_letter_retention_reason_atoms = [6]u32{ 601, 602, 603, 604, 605, 606 };

const DeadLetterRetentionProbe = struct {
    receiver_bits: u64 = 0,
    sink_bits: u64 = 0,
    receiver_release: bool = false,
    sink_installed: bool = false,
    sink_holding: bool = false,
    queued_send_ok_count: usize = 0,
    dead_letter_count: usize = 0,
    finished: bool = false,
};

/// The receiver: wait until the sender has queued its payloads, then return
/// with all of them still in the mailbox.
fn deadLetterRetentionReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *DeadLetterRetentionProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    while (!probe.receiver_release) context.yieldNow();
}

/// The dead-letter sink: install itself, take the first forward into custody
/// and keep it there, then wait for the sender's kill with the other forwards
/// still queued.
fn deadLetterRetentionSinkEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *DeadLetterRetentionProbe = @ptrCast(@alignCast(argument.?));
    _ = zap_proc_install_dead_letter_sink(process, &dead_letter_retention_reason_atoms, dead_letter_retention_reason_atoms.len);
    probe.sink_installed = true;
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.sink_holding = true;
    const context = contextFromHandle(process);
    while (true) context.yieldNow();
}

/// The sender: queue payloads at the receiver and let it end with them; send
/// more to the dead receiver, each dead-lettered and forwarded to the sink;
/// then kill the sink while it holds one forward and has the rest queued.
fn deadLetterRetentionSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *DeadLetterRetentionProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    _ = zap_proc_monitor(process, probe.receiver_bits);
    for (0..dead_letter_retention_queued_count) |_| {
        if (zap_proc_send(process, probe.receiver_bits, &retention_payload_bytes, retention_payload_length) == ZapProcStatus.ok) {
            probe.queued_send_ok_count += 1;
        }
    }
    probe.receiver_release = true;
    _ = zap_proc_await_signal(process);

    while (!probe.sink_installed) context.yieldNow();
    for (0..dead_letter_retention_forward_count) |_| {
        if (zap_proc_send(process, probe.receiver_bits, &retention_payload_bytes, retention_payload_length) == ZapProcStatus.dead_lettered) {
            probe.dead_letter_count += 1;
        }
    }
    while (!probe.sink_holding) context.yieldNow();
    _ = zap_proc_monitor(process, probe.sink_bits);
    _ = zap_proc_kill(process, probe.sink_bits);
    _ = zap_proc_await_signal(process);
    probe.finished = true;
}

test "abi: payloads freed by receiver teardown and dead-letter forwards to a dying sink are each freed exactly once" {
    // Single-core seeded backend: the counting wrapper is not thread-safe.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x1A4E_B001, 1));
    defer zap_proc_runtime_deinit();
    var counting_backing = std.testing.FailingAllocator.init(runtime_state.ledger.backing_allocator, .{});
    runtime_state.ledger.backing_allocator = counting_backing.allocator();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    var probe = DeadLetterRetentionProbe{};
    probe.sink_bits = zap_proc_spawn(deadLetterRetentionSinkEntry, &probe);
    try testing.expect(probe.sink_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_bits = zap_proc_spawn(deadLetterRetentionReceiverEntry, &probe);
    try testing.expect(probe.receiver_bits != concurrency.Pid.invalid.toBits());
    try testing.expect(zap_proc_spawn(deadLetterRetentionSenderEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expectEqual(dead_letter_retention_queued_count, probe.queued_send_ok_count);
    try testing.expectEqual(dead_letter_retention_forward_count, probe.dead_letter_count);
    // Before deinit: every block is already back with the backing allocator,
    // each freed once. Three spawn closures, the receiver's queued payloads,
    // each dead-lettered payload and its forward, and two `DOWN` payloads.
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
    const expected_block_count = 3 + dead_letter_retention_queued_count + 2 * dead_letter_retention_forward_count + 2;
    try testing.expectEqual(expected_block_count, counting_backing.allocations);
    try testing.expectEqual(counting_backing.allocations, counting_backing.deallocations);
    try testing.expectEqual(counting_backing.allocated_bytes, counting_backing.freed_bytes);
}

// ---------------------------------------------------------------------------
// Payload-block allocation (P1-PROG-03a CP5 finding D1).
//
// Every ledger block — a copied send's payload, a spawn closure, a signal
// payload, a dead-letter forward, a socket flight cell — takes its bytes from
// the ledger's backing allocator. Until D1 that was the page allocator: one OS
// mapping per copied send and one unmapping per free, which made an 8-byte
// round trip cost 8-13 us against ~200 ns for the kernel ping-pong. These cells
// pin the contract of the replacement at the ledger seam: small blocks share
// pages, the ledger keeps no memory of its own once a block is consumed, an
// allocation failure is a clean `out_of_memory` with nothing enqueued, and a
// block allocated on one thread is freed on another.
// ---------------------------------------------------------------------------

test "abi: payload ledger — small blocks pack densely, never one OS page per block (D1)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();

    const block_count = 64;
    var blocks: [block_count]*LedgerBlock = undefined;
    for (&blocks) |*slot| slot.* = try runtime_state.ledger.allocate(@sizeOf(u64));
    defer {
        for (blocks) |block| runtime_state.ledger.free(block);
    }
    try testing.expectEqual(@as(usize, block_count), payloadLedgerLiveBlockCount());

    const page_size = std.heap.pageSize();
    var distinct_pages: [block_count]usize = undefined;
    var distinct_page_count: usize = 0;
    for (blocks) |block| {
        const page_number = @intFromPtr(block) / page_size;
        if (std.mem.findScalar(usize, distinct_pages[0..distinct_page_count], page_number) == null) {
            distinct_pages[distinct_page_count] = page_number;
            distinct_page_count += 1;
        }
    }
    // 64 live 8-byte payloads are about 2 KiB of header and body together, so
    // they occupy a page or two. A page per block (the D1 shape) spans 64.
    try testing.expect(distinct_page_count <= block_count / 8);
}

/// D1 OOM cell probe.
const PayloadBlockOomProbe = struct {
    failed_send_status: i32 = std.math.minInt(i32),
    ledger_blocks_before_failure: usize = std.math.maxInt(usize),
    ledger_blocks_after_failure: usize = std.math.maxInt(usize),
    poll_after_failure: i32 = std.math.minInt(i32),
    recovered_send_status: i32 = std.math.minInt(i32),
    recovered_payload_matches: bool = false,
};

const payload_block_oom_message = [_]u8{ 0xD1, 0x0A, 0x11, 0x0C, 0x5E, 0x4D, 0x00, 0x01 };

/// D1 OOM sender: with the ledger's backing allocator unable to allocate,
/// a copied self-send must fail with `out_of_memory`, take no ledger block and
/// enqueue nothing; with the allocator restored, the same send delivers.
fn payloadBlockOomSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PayloadBlockOomProbe = @ptrCast(@alignCast(argument.?));
    const self_bits = zap_proc_self(process);
    const ledger = &runtime_state.ledger;
    probe.ledger_blocks_before_failure = ledger.live_block_count;
    {
        const working_backing = ledger.backing_allocator;
        var exhausted_backing = std.testing.FailingAllocator.init(working_backing, .{ .fail_index = 0 });
        ledger.backing_allocator = exhausted_backing.allocator();
        defer ledger.backing_allocator = working_backing;
        probe.failed_send_status = zap_proc_send(
            process,
            self_bits,
            &payload_block_oom_message,
            payload_block_oom_message.len,
        );
    }
    probe.ledger_blocks_after_failure = ledger.live_block_count;
    probe.poll_after_failure = zap_proc_receive_wait_timeout(process, 0);

    probe.recovered_send_status = zap_proc_send(
        process,
        self_bits,
        &payload_block_oom_message,
        payload_block_oom_message.len,
    );
    var received_pointer: ?[*]const u8 = null;
    var received_length: usize = 0;
    const envelope = zap_proc_receive_park(process, &received_pointer, &received_length);
    if (received_pointer) |pointer| {
        probe.recovered_payload_matches = std.mem.eql(u8, pointer[0..received_length], &payload_block_oom_message);
    }
    zap_proc_envelope_free(process, envelope);
}

test "abi: payload ledger — a copied send whose block cannot be allocated returns out_of_memory and enqueues nothing (D1)" {
    // Single-core seeded backend: the backing-allocator injection above must
    // not race another core's ledger traffic.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0xD1_0001, 1));
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = PayloadBlockOomProbe{};
    const sender_bits = zap_proc_spawn(payloadBlockOomSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.out_of_memory, probe.failed_send_status);
    try testing.expectEqual(probe.ledger_blocks_before_failure, probe.ledger_blocks_after_failure);
    try testing.expectEqual(ZapProcWaitOutcome.timed_out, probe.poll_after_failure);
    try testing.expectEqual(ZapProcStatus.ok, probe.recovered_send_status);
    try testing.expect(probe.recovered_payload_matches);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

/// Payload sizes the retention cell cycles through: sub-word, word, the
/// common small-message range, page-sized, and multi-page blocks.
const payload_retention_sizes = [_]usize{ 1, 7, 8, 24, 100, 1000, 4096, 16 * 1024, 64 * 1024, 256 * 1024 };
const payload_retention_message_count: usize = 4 * payload_retention_sizes.len;
var payload_retention_source: [256 * 1024]u8 = undefined;

fn payloadRetentionByte(index: usize) u8 {
    return @truncate(index *% 31 +% 7);
}

/// D1 retention cell probe.
const PayloadRetentionProbe = struct {
    receiver_bits: u64 = 0,
    sent_count: usize = 0,
    verified_count: usize = 0,
};

fn payloadRetentionReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PayloadRetentionProbe = @ptrCast(@alignCast(argument.?));
    for (0..payload_retention_message_count) |message_index| {
        var received_pointer: ?[*]const u8 = null;
        var received_length: usize = 0;
        const envelope = zap_proc_receive_park(process, &received_pointer, &received_length);
        const expected_length = payload_retention_sizes[message_index % payload_retention_sizes.len];
        if (received_pointer) |pointer| {
            if (received_length == expected_length and
                std.mem.eql(u8, pointer[0..received_length], payload_retention_source[0..expected_length]))
            {
                probe.verified_count += 1;
            }
        }
        zap_proc_envelope_free(process, envelope);
    }
}

fn payloadRetentionSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *PayloadRetentionProbe = @ptrCast(@alignCast(argument.?));
    for (0..payload_retention_message_count) |message_index| {
        const length = payload_retention_sizes[message_index % payload_retention_sizes.len];
        if (zap_proc_send(process, probe.receiver_bits, &payload_retention_source, length) == ZapProcStatus.ok) {
            probe.sent_count += 1;
        }
    }
}

test "abi: payload ledger — every consumed block goes back to the backing allocator; the ledger retains nothing (D1)" {
    for (&payload_retention_source, 0..) |*byte, index| byte.* = payloadRetentionByte(index);

    // Single-core seeded backend: the counting wrapper is not thread-safe.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0xD1_0002, 1));
    defer zap_proc_runtime_deinit();
    var counting_backing = std.testing.FailingAllocator.init(runtime_state.ledger.backing_allocator, .{});
    runtime_state.ledger.backing_allocator = counting_backing.allocator();
    bindTestManager();

    var probe = PayloadRetentionProbe{};
    probe.receiver_bits = zap_proc_spawn(payloadRetentionReceiverEntry, &probe);
    try testing.expect(probe.receiver_bits != concurrency.Pid.invalid.toBits());
    const sender_bits = zap_proc_spawn(payloadRetentionSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(payload_retention_message_count, probe.sent_count);
    try testing.expectEqual(payload_retention_message_count, probe.verified_count);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
    // Two spawn closures plus one block per message, each returned the moment
    // it was consumed: whatever memory stays cached afterwards is the backing
    // allocator's own bounded policy, never the ledger's.
    try testing.expectEqual(payload_retention_message_count + 2, counting_backing.allocations);
    try testing.expectEqual(counting_backing.allocations, counting_backing.deallocations);
    try testing.expectEqual(counting_backing.allocated_bytes, counting_backing.freed_bytes);
}

/// Blocks per batch in the cross-thread free cell.
const cross_thread_block_count: usize = 512;

fn crossThreadBlockLength(index: usize) usize {
    return 1 + (index * 37) % 2048;
}

fn crossThreadBlockByte(index: usize) u8 {
    return @truncate(index *% 13 +% 5);
}

fn allocateCrossThreadBatch(blocks: []*LedgerBlock) !void {
    for (blocks, 0..) |*slot, index| {
        const length = crossThreadBlockLength(index);
        const block = try runtime_state.ledger.allocate(length);
        @memset(block.bodyPointer()[0..length], crossThreadBlockByte(index));
        slot.* = block;
    }
}

/// Free a batch another thread allocated, checking every byte it wrote first.
fn freeCrossThreadBatch(blocks: []const *LedgerBlock, intact_count: *usize) void {
    for (blocks, 0..) |block, index| {
        const length = crossThreadBlockLength(index);
        const body = block.bodyPointer()[0..length];
        if (block.body_byte_length == length and
            std.mem.allEqual(u8, body, crossThreadBlockByte(index)))
        {
            intact_count.* += 1;
        }
        runtime_state.ledger.free(block);
    }
}

test "abi: payload ledger — blocks allocated on one thread are freed on another while it keeps allocating (D1)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();

    var first_batch: [cross_thread_block_count]*LedgerBlock = undefined;
    var second_batch: [cross_thread_block_count]*LedgerBlock = undefined;
    try allocateCrossThreadBatch(&first_batch);

    // The freeing thread returns the first batch while this thread allocates
    // the second: concurrent allocate and cross-thread free on the ledger.
    var first_batch_intact: usize = 0;
    const freeing_thread = try std.Thread.spawn(.{}, freeCrossThreadBatch, .{ @as([]const *LedgerBlock, &first_batch), &first_batch_intact });
    const second_allocation = allocateCrossThreadBatch(&second_batch);
    freeing_thread.join();
    try second_allocation;
    try testing.expectEqual(cross_thread_block_count, first_batch_intact);
    try testing.expectEqual(cross_thread_block_count, payloadLedgerLiveBlockCount());

    var second_batch_intact: usize = 0;
    const second_freeing_thread = try std.Thread.spawn(.{}, freeCrossThreadBatch, .{ @as([]const *LedgerBlock, &second_batch), &second_batch_intact });
    second_freeing_thread.join();
    try testing.expectEqual(cross_thread_block_count, second_batch_intact);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

// -- receive … after timeout + dead-letter (plan item 2.3, P2-J3) ---------------

/// Probe for the `zap_proc_receive_wait_timeout` integration tests.
const WaitTimeoutProbe = struct {
    timeout_nanoseconds: u64 = 0,
    wait_outcome: i32 = std.math.minInt(i32),
    finished: bool = false,
};

fn waitTimeoutNoSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *WaitTimeoutProbe = @ptrCast(@alignCast(argument.?));
    // No sender: the deadline elapses and the wait reports timed_out.
    probe.wait_outcome = zap_proc_receive_wait_timeout(process, probe.timeout_nanoseconds);
    probe.finished = true;
}

test "abi: zap_proc_receive_wait_timeout with an empty mailbox and after 0 polls without blocking" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = WaitTimeoutProbe{ .timeout_nanoseconds = 0 };
    const pid_bits = zap_proc_spawn(waitTimeoutNoSenderEntry, &probe);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    // `after 0` polls without SUSPENDING the calling process — proven by the
    // immediate `.timed_out` outcome. (Under M:N the pool's OTHER idle cores do
    // park on their futexes, so a total park count is not a poll-vs-block
    // signal the way it was for the single Phase-2 scheduler.)
    try testing.expectEqual(ZapProcWaitOutcome.timed_out, probe.wait_outcome);
}

test "abi: zap_proc_receive_wait_timeout fires the deadline under the production futex park" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    // A small real-time deadline: the single scheduler idle-parks bounded
    // by it, wakes on timeout, and fires the waiter.
    var probe = WaitTimeoutProbe{ .timeout_nanoseconds = 2 * std.time.ns_per_ms };
    const pid_bits = zap_proc_spawn(waitTimeoutNoSenderEntry, &probe);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expectEqual(ZapProcWaitOutcome.timed_out, probe.wait_outcome);
}

/// Probe for the unexpected-message dead-letter path.
const DeadLetterProbe = struct {
    target_bits: u64 = 0,
    received: bool = false,
};

fn deadLetterReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *DeadLetterProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    probe.received = true;
    // The message matched no arm: dead-letter it (telemetry) and terminate
    // THIS process — the scheduler and any other process survive.
    zap_proc_dead_letter_unexpected(process);
}

fn deadLetterSenderToEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *DeadLetterProbe = @ptrCast(@alignCast(argument.?));
    std.debug.assert(zap_proc_send(process, probe.target_bits, "x", 1) == ZapProcStatus.ok);
}

test "abi: an unexpected message dead-letters with telemetry and does not crash the scheduler" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = DeadLetterProbe{};
    const receiver_bits = zap_proc_spawn(deadLetterReceiverEntry, &probe);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.target_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(deadLetterSenderToEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());

    // The scheduler runs to quiescence — the dead-letter terminates only
    // the offending process, never the run loop.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.received);
    const stats = runtime_state.backend.production_pool.statistics();
    // Non-silent: exactly one unexpected-message dead letter recorded.
    try testing.expectEqual(@as(u64, 1), stats.unexpected_message_total);
    // Both processes are gone; the offending one via the kill path.
    try testing.expectEqual(@as(i64, 0), stats.live_process_count);
    try testing.expect(stats.kill_total >= 1);
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

// ---------------------------------------------------------------------------
// Zap.Blob share tier — kernel-level lifecycle proofs (P6-J2).
//
// The Zap-visible behavior is covered by `test_concurrency/blob_test.zap`;
// these tests pin the KERNEL contract underneath it, in particular the two
// legs that need surgical process-lifecycle control:
//
//   * sender-dies-receiver-survives — THE point of the tier: the sender's
//     teardown drains its blob ledger (one atomic decrement), and the
//     receiver's adopted reference keeps the payload alive, byte-identical
//     and at the SAME address (zero copy);
//   * receiver-dies-with-queued-blob — the flight reference is released by
//     the teardown drain's flight reclaim (`zap_blob_flight_release`),
//     leak-exactly.
// ---------------------------------------------------------------------------

/// Probe for the sender-dies-receiver-survives proof.
const BlobShareProbe = struct {
    receiver_pid_bits: u64 = 0,
    /// Identity token (payload address bits) the SENDER observed.
    sender_identity: u64 = 0,
    /// Identity token the RECEIVER observed after the sender died.
    receiver_identity: u64 = 0,
    /// Share count the receiver observed AFTER the sender's death (must be
    /// exactly 1 — the receiver is the sole remaining holder).
    receiver_observed_share_count: i64 = -99,
    /// Whether the receiver's post-death byte read matched the payload.
    receiver_bytes_match: bool = false,
    send_status: i32 = std.math.minInt(i32),
};

const blob_share_payload = "the sender is dead; long live the bytes";

fn blobShareSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlobShareProbe = @ptrCast(@alignCast(argument.?));

    // Hand the receiver our pid (so it can monitor our death) as a plain
    // copied message — pairwise FIFO puts it ahead of the blob envelope.
    var self_bits = zap_proc_self(process);
    _ = zap_proc_send(process, probe.receiver_pid_bits, @ptrCast(&self_bits), @sizeOf(u64));

    // Create the blob (share 1, ours) and record its payload identity.
    const handle_bits = zap_blob_create(process, blob_share_payload.ptr, blob_share_payload.len);
    std.debug.assert(handle_bits != 0);
    probe.sender_identity = zap_blob_identity(process, handle_bits);

    // Share it: flight-retain (+1) and send the pointer through a moved
    // envelope. No byte is copied anywhere on this path.
    var flight_byte_length: usize = 0;
    const flight = zap_blob_flight_retain(process, handle_bits, &flight_byte_length).?;
    std.debug.assert(flight_byte_length == blob_share_payload.len);
    probe.send_status = zap_proc_send_flight(
        process,
        probe.receiver_pid_bits,
        flight,
        flight_byte_length,
        zap_blob_flight_release,
    );

    // Die WITHOUT releasing: the teardown ledger drain performs our
    // release — the crash-safety leg (a process dying with blob handles
    // releases them).
}

fn blobShareReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlobShareProbe = @ptrCast(@alignCast(argument.?));

    // (1) The sender's pid.
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    var envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    std.debug.assert(payload_len == @sizeOf(u64));
    var sender_bits: u64 = undefined;
    @memcpy(std.mem.asBytes(&sender_bits), payload_pointer.?[0..@sizeOf(u64)]);
    zap_proc_envelope_free(process, envelope);

    // (2) The blob envelope: adopt the flight reference as our own.
    envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    const moved_root = zap_proc_envelope_take_flight(envelope).?;
    const handle_bits = zap_blob_adopt(process, moved_root);
    std.debug.assert(handle_bits != 0);
    zap_proc_envelope_free(process, envelope);

    // (3) Wait for the sender to be FULLY dead (its teardown drains its
    // blob ledger BEFORE exit signals propagate — scheduler.zig steps 4b
    // and 5b — so the DOWN observation orders our reads after its
    // release; a monitor on an already-dead pid fires `noproc`
    // immediately, covering both interleavings).
    _ = zap_proc_monitor(process, sender_bits);
    _ = zap_proc_await_signal(process);

    // (4) THE tier's point: the dead sender's payload is alive, byte-
    // identical, at the SAME address, and we are its sole holder.
    probe.receiver_identity = zap_blob_identity(process, handle_bits);
    probe.receiver_observed_share_count = zap_blob_share_count(process, handle_bits);
    var view_pointer: ?[*]const u8 = null;
    const view_length = zap_blob_bytes_view(process, handle_bits, &view_pointer);
    probe.receiver_bytes_match = view_length == blob_share_payload.len and
        std.mem.eql(u8, view_pointer.?[0..blob_share_payload.len], blob_share_payload);

    // Die without releasing: OUR teardown drain is the last release —
    // the "both die → freed, count 0" leg, asserted by the test body's
    // live count and the runtime deinit's leak gate.
}

test "abi: blob share — sender dies, receiver's blob survives at the same address; both die, freed leak-exactly" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = BlobShareProbe{};
    const receiver_bits = zap_proc_spawn(blobShareReceiverEntry, &probe);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(blobShareSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    // Zero copy: the receiver read the SAME payload address the sender
    // created (pointer identity across the process boundary and across
    // the sender's death).
    try testing.expect(probe.sender_identity != 0);
    try testing.expectEqual(probe.sender_identity, probe.receiver_identity);
    // After the sender's death the receiver was the SOLE holder.
    try testing.expectEqual(@as(i64, 1), probe.receiver_observed_share_count);
    try testing.expect(probe.receiver_bytes_match);
    // Both holders are dead: the payload was freed by the receiver's
    // teardown ledger drain — leak-exact (the deferred runtime deinit
    // re-asserts this domain-wide).
    try testing.expectEqual(@as(u64, 0), zap_blob_live_count());
}

/// Probe for the receiver-dies-with-queued-blob proof.
const BlobTeardownProbe = struct {
    receiver_pid_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
    release_status: i32 = std.math.minInt(i32),
};

fn blobTeardownSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlobTeardownProbe = @ptrCast(@alignCast(argument.?));

    const handle_bits = zap_blob_create(process, "queued at death", 15);
    std.debug.assert(handle_bits != 0);

    // Pairwise FIFO: the plain marker is received first; the blob envelope
    // is still queued when the receiver exits after its single receive.
    _ = zap_proc_send(process, probe.receiver_pid_bits, "m", 1);
    var flight_byte_length: usize = 0;
    const flight = zap_blob_flight_retain(process, handle_bits, &flight_byte_length).?;
    probe.send_status = zap_proc_send_flight(
        process,
        probe.receiver_pid_bits,
        flight,
        flight_byte_length,
        zap_blob_flight_release,
    );

    // Release our own reference EXPLICITLY (the early-release path): the
    // flight reference is now the blob's only tether, held by the queued
    // envelope the receiver will never adopt.
    probe.release_status = zap_blob_release_owned(process, handle_bits);
}

test "abi: a blob envelope drained at receiver teardown releases the flight reference leak-exactly" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    // Reuses the moved-teardown receiver shape: ONE plain receive, then
    // exit with the blob envelope still queued.
    var probe = BlobTeardownProbe{};
    const receiver_bits = zap_proc_spawn(movedTeardownReceiverEntry, null);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(blobTeardownSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expectEqual(ZapProcStatus.ok, probe.release_status);
    // The teardown drain ran `zap_blob_flight_release` on the undelivered
    // envelope: nothing lives.
    try testing.expectEqual(@as(u64, 0), zap_blob_live_count());
}

/// Probe for the dead-letter undo proof.
const BlobDeadLetterProbe = struct {
    send_status: i32 = std.math.minInt(i32),
    share_count_after_undo: i64 = -99,
    release_status: i32 = std.math.minInt(i32),
};

fn blobDeadLetterSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlobDeadLetterProbe = @ptrCast(@alignCast(argument.?));

    const handle_bits = zap_blob_create(process, "undeliverable", 13);
    std.debug.assert(handle_bits != 0);

    const forged = concurrency.Pid{ .slot = 7, .generation = 999, .model = .refcounted, .node = 0 };
    var flight_byte_length: usize = 0;
    const flight = zap_blob_flight_retain(process, handle_bits, &flight_byte_length).?;
    probe.send_status = zap_proc_send_flight(
        process,
        forged.toBits(),
        flight,
        flight_byte_length,
        zap_blob_flight_release,
    );
    // Dead-letter: nothing was enqueued and nothing consumed the flight
    // reference — the sender undoes it (the runtime's send path does
    // exactly this on a non-ok status).
    zap_blob_flight_release(flight);
    probe.share_count_after_undo = zap_blob_share_count(process, handle_bits);
    probe.release_status = zap_blob_release_owned(process, handle_bits);
}

test "abi: a dead-lettered blob send undoes the flight reference — Erlang semantics, no leak" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = BlobDeadLetterProbe{};
    const sender_bits = zap_proc_spawn(blobDeadLetterSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.dead_lettered, probe.send_status);
    try testing.expectEqual(@as(i64, 1), probe.share_count_after_undo);
    try testing.expectEqual(ZapProcStatus.ok, probe.release_status);
    try testing.expectEqual(@as(u64, 0), zap_blob_live_count());
}

/// Probes for the registry-survives-process-churn proof.
const BlobRegistryPutProbe = struct {
    put_status: i32 = std.math.minInt(i32),
};

const BlobRegistryGetProbe = struct {
    got_bytes_match: bool = false,
    missing_key_is_zero: bool = false,
};

const blob_registry_test_key: u64 = 0xC0FF33;

fn blobRegistryPublisherEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlobRegistryPutProbe = @ptrCast(@alignCast(argument.?));
    const handle_bits = zap_blob_create(process, "global config", 13);
    std.debug.assert(handle_bits != 0);
    probe.put_status = zap_blob_registry_put(process, blob_registry_test_key, handle_bits);
    // Die: the registry's own reference — NOT ours — keeps the value
    // alive across our death (persistent-term survives process churn).
}

fn blobRegistryConsumerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlobRegistryGetProbe = @ptrCast(@alignCast(argument.?));
    probe.missing_key_is_zero = zap_blob_registry_get(process, 0xDEAD_BEEF) == 0;
    const handle_bits = zap_blob_registry_get(process, blob_registry_test_key);
    std.debug.assert(handle_bits != 0);
    var view_pointer: ?[*]const u8 = null;
    const view_length = zap_blob_bytes_view(process, handle_bits, &view_pointer);
    probe.got_bytes_match = view_length == 13 and
        std.mem.eql(u8, view_pointer.?[0..13], "global config");
    // Die without releasing the get-granted reference: the teardown drain
    // returns it, leaving the registry's own reference as the sole holder.
}

test "abi: the blob registry survives the publisher's death; get grants a teardown-drained reference; deinit sweeps leak-exactly" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    // The publisher runs to completion (and death) FIRST — the consumer is
    // spawned into a world where the publisher no longer exists.
    var put_probe = BlobRegistryPutProbe{};
    const publisher_bits = zap_proc_spawn(blobRegistryPublisherEntry, &put_probe);
    try testing.expect(publisher_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expectEqual(ZapProcStatus.ok, put_probe.put_status);
    try testing.expectEqual(@as(u64, 1), zap_blob_live_count());

    var get_probe = BlobRegistryGetProbe{};
    const consumer_bits = zap_proc_spawn(blobRegistryConsumerEntry, &get_probe);
    try testing.expect(consumer_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expect(get_probe.missing_key_is_zero);
    try testing.expect(get_probe.got_bytes_match);

    // The registry's reference is the one remaining holder; the deferred
    // runtime deinit releases it and asserts zero live blobs (the
    // shutdown leak-exactness gate).
    try testing.expectEqual(@as(u64, 1), zap_blob_live_count());
}

// ---------------------------------------------------------------------------
// Blob-backed String tier — kernel-level lifecycle proofs (P6-J3).
//
// The Zap-visible behavior is covered by
// `test_concurrency/string_blob_test.zap`; these tests pin the
// `zap_blob_string_*` ABI contract underneath it: promotion at the send
// boundary (create_flight), layout recognition + the ledger ownership gate
// (string_flight_retain / string_concat decline anything that is not the
// CALLING process's whole-blob view), the rc==1 in-place append vs the
// copy-on-shared re-promotion, and the sender-dies-receiver-survives +
// teardown leak-exactness legs.
// ---------------------------------------------------------------------------

/// Probe for the single-process string-tier semantics proof.
const StringTierSemanticsProbe = struct {
    promoted_payload_nonnull: bool = false,
    adopt_handle_nonzero: bool = false,
    whole_view_retains: bool = false,
    stale_frontier_declines: bool = false,
    append_status: i32 = std.math.minInt(i32),
    append_in_place: bool = false,
    appended_bytes_match: bool = false,
    shared_append_status: i32 = std.math.minInt(i32),
    shared_append_copied: bool = false,
    shared_base_frozen: bool = false,
    foreign_base_declines: bool = false,
    live_count_inside: u64 = 0,
};

fn stringTierSemanticsEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *StringTierSemanticsProbe = @ptrCast(@alignCast(argument.?));
    const original = "promoted string payload";

    // Promote (the send-boundary copy) and adopt the flight reference into
    // our own ledger — the exact pair a self-send performs.
    const payload = zap_blob_string_create_flight(original.ptr, original.len) orelse return;
    probe.promoted_payload_nonnull = true;
    probe.adopt_handle_nonzero = zap_blob_adopt(process, payload) != 0;

    // The whole-blob view retains (the zero-copy forward half)...
    if (zap_blob_string_flight_retain(process, payload, original.len)) |retained| {
        probe.whole_view_retains = retained == payload;
        zap_blob_flight_release(retained);
    }

    // rc==1 in-place append: same pointer out, frontier grows.
    var out_payload: ?[*]const u8 = null;
    probe.append_status = zap_blob_string_concat(
        process,
        payload,
        original.len,
        "!",
        1,
        &out_payload,
    );
    const grown_length = original.len + 1;
    probe.append_in_place = out_payload == payload;
    probe.appended_bytes_match =
        std.mem.eql(u8, payload[0..grown_length], "promoted string payload!");

    // ...after which the STALE frontier view no longer resolves (a shorter
    // alias never rides the share tier or clobbers the longer one).
    probe.stale_frontier_declines =
        zap_blob_string_flight_retain(process, payload, original.len) == null;

    // Shared → frozen: with a second (flight) reference outstanding, the
    // append must COPY into a fresh blob and leave the base untouched.
    const held = zap_blob_string_flight_retain(process, payload, grown_length).?;
    var shared_out: ?[*]const u8 = null;
    probe.shared_append_status = zap_blob_string_concat(
        process,
        payload,
        grown_length,
        "?",
        1,
        &shared_out,
    );
    probe.shared_append_copied = shared_out != null and shared_out != payload;
    probe.shared_base_frozen =
        std.mem.eql(u8, payload[0..grown_length], "promoted string payload!") and
        shared_out != null and
        std.mem.eql(u8, shared_out.?[0 .. grown_length + 1], "promoted string payload!?");
    zap_blob_flight_release(held);

    // A base that is not blob-backed declines — the runtime keeps its
    // ordinary string path. (Deterministic: even if the stack buffer lands
    // at the payload page offset by chance, no live slot's header can sit
    // on this stack page, so the address round-trip rejects it.)
    var foreign_buffer: [64]u8 = @splat('f');
    var foreign_out: ?[*]const u8 = null;
    probe.foreign_base_declines = zap_blob_string_concat(
        process,
        &foreign_buffer,
        foreign_buffer.len,
        "x",
        1,
        &foreign_out,
    ) == ZapProcStatus.string_not_blob_backed and foreign_out == null;

    // Two blobs live: the appended original + the shared-append copy, both
    // ledger-owned. Die WITHOUT releasing — the teardown drain frees both
    // (asserted by the test body and the runtime deinit's zero-live gate).
    probe.live_count_inside = zap_blob_live_count();
}

test "abi: string tier — promote/adopt, rc==1 in-place append, freeze-on-share copy, decline gates, teardown drain" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = StringTierSemanticsProbe{};
    const process_bits = zap_proc_spawn(stringTierSemanticsEntry, &probe);
    try testing.expect(process_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.promoted_payload_nonnull);
    try testing.expect(probe.adopt_handle_nonzero);
    try testing.expect(probe.whole_view_retains);
    try testing.expectEqual(ZapProcStatus.ok, probe.append_status);
    try testing.expect(probe.append_in_place);
    try testing.expect(probe.appended_bytes_match);
    try testing.expect(probe.stale_frontier_declines);
    try testing.expectEqual(ZapProcStatus.ok, probe.shared_append_status);
    try testing.expect(probe.shared_append_copied);
    try testing.expect(probe.shared_base_frozen);
    try testing.expect(probe.foreign_base_declines);
    try testing.expectEqual(@as(u64, 2), probe.live_count_inside);
    // The teardown ledger drain released both blobs.
    try testing.expectEqual(@as(u64, 0), zap_blob_live_count());
}

/// Probe for the promoted-string send / sender-dies proof.
const StringSendProbe = struct {
    receiver_pid_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
    /// Payload identity the SENDER observed at promotion.
    sender_identity: u64 = 0,
    /// The sender does NOT own the flight blob (promotion is flight-only):
    /// the ownership gate must decline its own probe of the payload.
    sender_probe_declined: bool = false,
    /// What the RECEIVER observed after the sender died.
    receiver_payload_len: usize = 0,
    receiver_identity: u64 = 0,
    receiver_bytes_match: bool = false,
    receiver_share_count: i64 = -99,
    receiver_append_in_place: bool = false,
    receiver_appended_bytes_match: bool = false,
};

const string_send_payload = "the string outlives its sender by riding the share tier";

fn stringSendSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *StringSendProbe = @ptrCast(@alignCast(argument.?));

    // Hand the receiver our pid first (pairwise FIFO — it arrives ahead of
    // the string envelope) so it can monitor our death.
    var self_bits = zap_proc_self(process);
    _ = zap_proc_send(process, probe.receiver_pid_bits, @ptrCast(&self_bits), @sizeOf(u64));

    // Promote at the send boundary — the runtime's large-string send: one
    // copy into the blob domain, the single reference riding as flight.
    const payload = zap_blob_string_create_flight(
        string_send_payload.ptr,
        string_send_payload.len,
    ).?;
    probe.sender_identity = @intFromPtr(payload);

    // The ownership gate: this process holds NO ledger reference to the
    // flight blob, so probing it declines (flight references belong to the
    // envelope, never to a ledger).
    probe.sender_probe_declined =
        zap_blob_string_flight_retain(process, payload, string_send_payload.len) == null;

    probe.send_status = zap_proc_send_flight(
        process,
        probe.receiver_pid_bits,
        payload,
        string_send_payload.len, // the STRING length rides the envelope
        zap_blob_flight_release,
    );
    // Die immediately: nothing of the string tethers to this process.
}

fn stringSendReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *StringSendProbe = @ptrCast(@alignCast(argument.?));

    // (1) The sender's pid.
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    var envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    std.debug.assert(payload_len == @sizeOf(u64));
    var sender_bits: u64 = undefined;
    @memcpy(std.mem.asBytes(&sender_bits), payload_pointer.?[0..@sizeOf(u64)]);
    zap_proc_envelope_free(process, envelope);

    // (2) The string envelope: adopt the flight reference; the received
    // string is the payload view itself — zero bytes copied.
    envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    const moved_root = zap_proc_envelope_take_flight(envelope).?;
    std.debug.assert(zap_blob_adopt(process, moved_root) != 0);
    zap_proc_envelope_free(process, envelope);
    const received: []const u8 = moved_root[0..payload_len];

    // (3) Wait for the sender to be FULLY dead.
    _ = zap_proc_monitor(process, sender_bits);
    _ = zap_proc_await_signal(process);

    // (4) The dead sender's bytes: alive, byte-identical, SAME address.
    probe.receiver_payload_len = received.len;
    probe.receiver_identity = @intFromPtr(received.ptr);
    probe.receiver_bytes_match = std.mem.eql(u8, received, string_send_payload);

    // (5) Sole holder after the sender's death → the in-place append works
    // on the received string directly (the accumulate-received-chunks
    // pattern), pointer unchanged.
    const handle_bits = concurrency.BlobDomain.handleForPayloadPointer(received.ptr).toBits();
    probe.receiver_share_count = zap_blob_share_count(process, handle_bits);
    var out_payload: ?[*]const u8 = null;
    const append_status = zap_blob_string_concat(
        process,
        received.ptr,
        received.len,
        " -- appended by the receiver",
        28,
        &out_payload,
    );
    probe.receiver_append_in_place = append_status == ZapProcStatus.ok and
        out_payload == received.ptr;
    probe.receiver_appended_bytes_match = std.mem.eql(
        u8,
        received.ptr[0 .. received.len + 28],
        string_send_payload ++ " -- appended by the receiver",
    );
    // Die without releasing: the teardown drain is the last release.
}

test "abi: string tier — a promoted string send survives its sender at the same address; the receiver appends in place" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = StringSendProbe{};
    const receiver_bits = zap_proc_spawn(stringSendReceiverEntry, &probe);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(stringSendSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.sender_probe_declined);
    // Zero copy: the receiver's STRING is the sender's promoted payload —
    // pointer identity across the process boundary and the sender's death.
    try testing.expectEqual(string_send_payload.len, probe.receiver_payload_len);
    try testing.expect(probe.sender_identity != 0);
    try testing.expectEqual(probe.sender_identity, probe.receiver_identity);
    try testing.expect(probe.receiver_bytes_match);
    // After the sender's death the receiver was the SOLE holder, so the
    // append ran in place on the shared-tier buffer.
    try testing.expectEqual(@as(i64, 1), probe.receiver_share_count);
    try testing.expect(probe.receiver_append_in_place);
    try testing.expect(probe.receiver_appended_bytes_match);
    // Both processes are dead; the teardown drains freed the blob.
    try testing.expectEqual(@as(u64, 0), zap_blob_live_count());
}

// -- P6-J4: `ARSR`/`STAT` discovery, the receive-back-edge iteration reset,
// -- heap-bytes observability, and `hibernate` ---------------------------------

/// A test manager exposing the descriptor-only `ARSR` + `STAT` capabilities
/// over a single-buffer bump heap — the kernel-level double of the
/// first-party Arena manager's capability surface (the real Arena is
/// exercised end-to-end by the gate-ON Zap suite,
/// `test_concurrency/arena_server_test.zap`; the kernel tree is
/// self-contained and cannot import `src/memory/arena/manager.zig`).
const ArsrTestManager = struct {
    const buffer_capacity: usize = 256 * 1024;

    const Context = struct {
        buffer: [*]u8,
        cursor: usize,
        /// Mirrors `cursor` for the `STAT` read (atomic, like the real
        /// Arena's reserved-byte counter — introspection may read it
        /// cross-thread).
        used_bytes: std.atomic.Value(usize),
    };

    fn initThunk(options: ?*const anyopaque) callconv(.c) ?*anyopaque {
        _ = options;
        const context = backing_allocator.create(Context) catch return null;
        const buffer = backing_allocator.alloc(u8, buffer_capacity) catch {
            backing_allocator.destroy(context);
            return null;
        };
        context.* = .{ .buffer = buffer.ptr, .cursor = 0, .used_bytes = .init(0) };
        return @ptrCast(context);
    }

    fn deinitThunk(raw_context: *anyopaque) callconv(.c) void {
        const context: *Context = @ptrCast(@alignCast(raw_context));
        // Comptime-length slicing of a many-item pointer yields `*[N]u8`;
        // coerce to a runtime slice for `free`.
        const whole_buffer: []u8 = context.buffer[0..buffer_capacity];
        backing_allocator.free(whole_buffer);
        backing_allocator.destroy(context);
    }

    fn allocateThunk(raw_context: *anyopaque, byte_length: usize, alignment: u32) callconv(.c) ?[*]u8 {
        const context: *Context = @ptrCast(@alignCast(raw_context));
        const base = @intFromPtr(context.buffer);
        const aligned = std.mem.alignForward(usize, base + context.cursor, alignment) - base;
        if (aligned + byte_length > buffer_capacity) return null;
        context.cursor = aligned + byte_length;
        context.used_bytes.store(context.cursor, .monotonic);
        return context.buffer + aligned;
    }

    fn deallocateThunk(raw_context: *anyopaque, memory: [*]u8, byte_length: usize, alignment: u32) callconv(.c) void {
        _ = raw_context;
        _ = memory;
        _ = byte_length;
        _ = alignment;
    }

    fn watermarkThunk(raw_context: *anyopaque, out_watermark: *ZapArenaWatermarkV1) callconv(.c) void {
        const context: *Context = @ptrCast(@alignCast(raw_context));
        out_watermark.* = .{
            .chunk = null,
            .bump_cursor = context.cursor,
            .chunk_end = 0,
            .next_chunk_size = 0,
        };
    }

    fn resetToWatermarkThunk(raw_context: *anyopaque, watermark: *const ZapArenaWatermarkV1) callconv(.c) void {
        const context: *Context = @ptrCast(@alignCast(raw_context));
        std.debug.assert(watermark.bump_cursor <= context.cursor);
        context.cursor = watermark.bump_cursor;
        context.used_bytes.store(context.cursor, .monotonic);
    }

    fn heapByteCountThunk(raw_context: *anyopaque) callconv(.c) usize {
        const context: *Context = @ptrCast(@alignCast(raw_context));
        return context.used_bytes.load(.monotonic);
    }

    const reset_capability = ZapArenaResetCapabilityV1{
        .watermark = watermarkThunk,
        .reset_to_watermark = resetToWatermarkThunk,
    };

    const reset_descriptor = ZapCapabilityDescV1{
        .id = ARSR_TAG,
        .version = 1,
        .size = @sizeOf(ZapArenaResetCapabilityV1),
        .flags = 0,
        .vtable = @ptrCast(&reset_capability),
    };

    const stats_capability = ZapStatsCapabilityV1{
        .heap_byte_count = heapByteCountThunk,
    };

    const stats_descriptor = ZapCapabilityDescV1{
        .id = STAT_TAG,
        .version = 1,
        .size = @sizeOf(ZapStatsCapabilityV1),
        .flags = 0,
        .vtable = @ptrCast(&stats_capability),
    };

    fn capabilityLookup(raw_context: *anyopaque, id: u32) callconv(.c) ?*const ZapCapabilityDescV1 {
        _ = raw_context;
        if (id == ARSR_TAG) return &reset_descriptor;
        if (id == STAT_TAG) return &stats_descriptor;
        return null;
    }

    const core = ZapMemoryManagerCoreV1{
        .abi_major = 1,
        .abi_minor = 0,
        .size = @sizeOf(ZapMemoryManagerCoreV1),
        .declared_caps = 0, // BULK_OR_NEVER, like the real Arena.
        .init = initThunk,
        .deinit = deinitThunk,
        .allocate = allocateThunk,
        .deallocate = deallocateThunk,
        .get_capability_desc = capabilityLookup,
    };
};

/// Probe for the iteration-reset semantics test: the entry samples its own
/// heap bytes around allocations and `zap_proc_receive_iteration_reset`
/// calls, exercising the watermark capture/reset protocol exactly as a
/// proven receive loop would.
const IterationResetProbe = struct {
    heap_after_spawn_era_alloc: usize = 0,
    heap_after_watermark_capture: usize = 0,
    heap_after_iteration_allocs: usize = 0,
    heap_after_first_reset: usize = 0,
    steady_state_held: bool = false,
    completed: bool = false,
};

fn iterationResetEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *IterationResetProbe = @ptrCast(@alignCast(argument.?));
    const manager = contextFromHandle(process).record.pcb.manager;

    // Spawn-era allocation: lives BELOW the watermark, never reclaimed by
    // iteration resets.
    _ = manager.allocate(1024, .of(u64)) orelse return;
    probe.heap_after_spawn_era_alloc = zap_proc_heap_byte_count(process);

    // The FIRST reset call captures the watermark and frees nothing.
    zap_proc_receive_iteration_reset(process);
    probe.heap_after_watermark_capture = zap_proc_heap_byte_count(process);

    // Iteration-era garbage.
    for (0..16) |_| _ = manager.allocate(512, .of(u64)) orelse return;
    probe.heap_after_iteration_allocs = zap_proc_heap_byte_count(process);

    // The SECOND call bulk-frees back to the watermark.
    zap_proc_receive_iteration_reset(process);
    probe.heap_after_first_reset = zap_proc_heap_byte_count(process);

    // Steady state across many iterations: allocate, reset, always back to
    // the watermark level — the bounded-server invariant in miniature.
    var held = true;
    for (0..32) |_| {
        for (0..16) |_| _ = manager.allocate(512, .of(u64)) orelse return;
        zap_proc_receive_iteration_reset(process);
        if (zap_proc_heap_byte_count(process) != probe.heap_after_first_reset) held = false;
    }
    probe.steady_state_held = held;
    probe.completed = true;
}

test "abi: iteration reset — ARSR watermark capture, bulk free, and steady state through the process binding" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&ArsrTestManager.core)));

    var probe = IterationResetProbe{};
    const pid_bits = zap_proc_spawn_at(iterationResetEntry, &probe, 1);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    // BULK_OR_NEVER model bits, like the real Arena.
    try testing.expectEqual(pid_table.ReclamationModel.bulk_or_never, concurrency.Pid.fromBits(pid_bits).model);
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.completed);
    // STAT observability is live: spawn-era allocation is visible…
    try testing.expect(probe.heap_after_spawn_era_alloc >= 1024);
    // …the first reset call captured the watermark WITHOUT freeing…
    try testing.expectEqual(probe.heap_after_spawn_era_alloc, probe.heap_after_watermark_capture);
    // …iteration garbage grew the heap…
    try testing.expect(probe.heap_after_iteration_allocs > probe.heap_after_watermark_capture);
    // …and the reset bulk-freed EXACTLY back to the watermark.
    try testing.expectEqual(probe.heap_after_watermark_capture, probe.heap_after_first_reset);
    try testing.expect(probe.steady_state_held);
}

/// Probe for the no-`ARSR` conservative path: the same call shape under a
/// manager without the capability must no-op (never crash, never free).
const NoArsrResetProbe = struct {
    heap_byte_count_answer: usize = std.math.maxInt(usize),
    completed: bool = false,
};

fn noArsrResetEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *NoArsrResetProbe = @ptrCast(@alignCast(argument.?));
    const manager = contextFromHandle(process).record.pcb.manager;
    _ = manager.allocate(2048, .of(u64)) orelse return;
    zap_proc_receive_iteration_reset(process);
    _ = manager.allocate(2048, .of(u64)) orelse return;
    zap_proc_receive_iteration_reset(process);
    // No STAT capability → the heap-bytes query answers 0.
    probe.heap_byte_count_answer = zap_proc_heap_byte_count(process);
    probe.completed = true;
}

test "abi: iteration reset and heap-bytes are conservative no-ops under a manager without ARSR/STAT" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();
    bindTestManager();

    var probe = NoArsrResetProbe{};
    const pid_bits = zap_proc_spawn(noArsrResetEntry, &probe);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.completed);
    try testing.expectEqual(@as(usize, 0), probe.heap_byte_count_answer);
    // The no-op reset freed nothing: both allocations were still live at
    // teardown and the wholesale free reclaimed them (exact accounting).
    try testing.expectEqual(@as(usize, 0), TestManagerCore.live_bytes_total.load(.monotonic));
}

/// Deep stack excursion for the hibernate tests: `depth` frames, each
/// touching a 2 KiB buffer, checksummed so the compiler cannot elide the
/// stack traffic. Marked never-inline so every level is a real frame.
fn hibernateDeepTouch(depth: usize, seed: usize) usize {
    var frame_buffer: [2048]u8 = undefined;
    for (&frame_buffer, 0..) |*byte, index| byte.* = @truncate(seed +% index);
    var checksum: usize = 0;
    for (frame_buffer) |byte| checksum +%= byte;
    if (depth == 0) return checksum;
    return checksum +% @call(.never_inline, hibernateDeepTouch, .{ depth - 1, seed +% 1 });
}

/// Probe for the hibernate round trip. Phasing: `run_until_quiescent`
/// returns only at live-count ZERO, so a parked hibernator would hang it —
/// the parked phase is driven in ROOT mode instead (`zap_proc_run_until_exit`
/// on a marker process the hibernator handshakes with just before parking).
const HibernateProbe = struct {
    receiver_pid_bits: u64 = 0,
    marker_pid_bits: u64 = 0,
    first_deep_checksum: usize = 0,
    woke: std.atomic.Value(bool) = .init(false),
    payload_matches: bool = false,
    resumed_deep_matches: bool = false,
    completed: bool = false,

    const payload = "hibernate-wake";
    const handshake = "about-to-hibernate";
};

/// Phase marker: waits for the hibernator's "about to hibernate" handshake,
/// then yields the scheduler a bounded number of times so the hibernator's
/// park commits, then exits — ending the root-mode drive with the hibernator
/// PARKED but alive.
fn hibernateMarkerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    for (0..64) |_| zap_proc_yield_check(process);
}

fn hibernateWakerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HibernateProbe = @ptrCast(@alignCast(argument.?));
    std.debug.assert(zap_proc_send(
        process,
        probe.receiver_pid_bits,
        HibernateProbe.payload.ptr,
        HibernateProbe.payload.len,
    ) == ZapProcStatus.ok);
}

fn hibernateEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HibernateProbe = @ptrCast(@alignCast(argument.?));

    // Commit a deep stack region (≈32 × 2 KiB ≈ 64 KiB touched; Debug frames
    // are fatter, still well inside the 256 KiB usable stack) BEFORE
    // hibernating — the committed pages the shrink must release.
    probe.first_deep_checksum = @call(.never_inline, hibernateDeepTouch, .{ 32, 7 });

    // Handshake: tell the phase marker the park is imminent.
    std.debug.assert(zap_proc_send(
        process,
        probe.marker_pid_bits,
        HibernateProbe.handshake.ptr,
        HibernateProbe.handshake.len,
    ) == ZapProcStatus.ok);

    zap_proc_hibernate(process);
    probe.woke.store(true, .release);

    // The message that woke us is queued, NOT consumed — consume it now.
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    if (payload_pointer) |pointer| {
        probe.payload_matches = std.mem.eql(u8, pointer[0..payload_len], HibernateProbe.payload);
    }
    zap_proc_envelope_free(process, envelope);

    // Recommit-by-fault integrity: the same deep excursion after the shrink
    // must work and compute the same checksum.
    const second = @call(.never_inline, hibernateDeepTouch, .{ 32, 7 });
    probe.resumed_deep_matches = second == probe.first_deep_checksum;
    probe.completed = true;
}

test "abi: hibernate parks non-consuming, shrinks the committed stack, and wakes on the next message" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = HibernateProbe{};
    const marker_bits = zap_proc_spawn(hibernateMarkerEntry, &probe);
    try testing.expect(marker_bits != concurrency.Pid.invalid.toBits());
    probe.marker_pid_bits = marker_bits;
    const pid_bits = zap_proc_spawn(hibernateEntry, &probe);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());

    // Phase 1 (root mode on the marker): the hibernator deep-touches,
    // handshakes, and PARKS; the marker's exit ends the drive with the
    // hibernator still alive and hibernated.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(marker_bits));
    try testing.expect(!probe.woke.load(.acquire));
    const stats_parked = runtime_state.backend.production_pool.statistics();
    try testing.expect(stats_parked.hibernate_park_total >= 1);
    // The deep excursion committed ≥64 KiB; the shrink released the pages
    // below the parked frame (at least half that, conservatively — the
    // parked frame chain sits near the stack top).
    try testing.expect(stats_parked.hibernate_stack_bytes_released >= 32 * 1024);

    // Phase 2: a user message wakes it (sent from a waker process — sends
    // are process-scoped intrinsics); hibernate returns WITHOUT consuming,
    // the following receive consumes, and the recommitted stack works.
    probe.receiver_pid_bits = pid_bits;
    const waker_bits = zap_proc_spawn(hibernateWakerEntry, &probe);
    try testing.expect(waker_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expect(probe.woke.load(.acquire));
    try testing.expect(probe.payload_matches);
    try testing.expect(probe.resumed_deep_matches);
    try testing.expect(probe.completed);
}

test "abi: a hibernated process is torn down cleanly at runtime deinit (no wake ever arrives)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    bindTestManager();

    var probe = HibernateProbe{};
    const marker_bits = zap_proc_spawn(hibernateMarkerEntry, &probe);
    try testing.expect(marker_bits != concurrency.Pid.invalid.toBits());
    probe.marker_pid_bits = marker_bits;
    const pid_bits = zap_proc_spawn(hibernateEntry, &probe);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(marker_bits));
    try testing.expect(!probe.woke.load(.acquire));

    // Deinit with the process still hibernated: the parked-kill teardown
    // path reclaims it leak-exactly (the deinit-side ledgers assert).
    zap_proc_runtime_deinit();
    try testing.expect(!probe.completed);
}

// ---------------------------------------------------------------------------
// P1-PROG-03a — relocation-domain and manager-binding authority (CP1 reds).
//
// A region (a manager-allocated container block moved between processes by
// pointer) is interchangeable only between managers that write the SAME block
// format — a relocation domain. These cells pin the kernel half of that
// contract (P1-PROG-03a spec §3, §4.1):
//
//   * the per-process binding mints a relocation admission only from REFC
//     v1.2 plus an `RLOC` attestation with a non-zero domain (K1);
//   * the authoritative enqueue refuses a region whose sender domain differs
//     from the receiver's, and a zero domain never matches (K2, K3); it
//     compares the LIVE target's admitted domain, never the pid's model bits
//     (K8 generation, K10 domain);
//   * the publish is the region move's only target resolution, so a move
//     send to a dead pid is exactly one dead letter (K13);
//   * a same-domain region still delivers and the receive-side commit clears
//     the obligation (K4, guard);
//   * the region receive refuses a flight fragment or a foreign-domain witness
//     and KEEPS the reclaim obligation (K5, K6). K6 builds the foreign-domain
//     envelope by hand because no program can deliver one once the enqueue
//     check exists: it (with the runtime renderer test) is the only coverage
//     of that defense-in-depth refusal;
//   * an orphan is reclaimed by the DETACHING manager's static free function,
//     never by a caller-chosen (manifest) hook (K7);
//   * the publish OOM path still rolls back with no reclaim (K9, guard).
//
// The cells publish through `zap_proc_send_region` / `zap_proc_send_flight`
// and receive regions through `zap_proc_envelope_begin_region_adopt` +
// `..._commit_region_adopt` (flights through
// `zap_proc_envelope_take_flight`); the test cores attest
// through the kernel's own `RLOC`/`REFC` declarations, and K1 reads the
// `ManagerAdmission` `createProcessBinding` minted into the PCB.
// ---------------------------------------------------------------------------

/// REFC descriptor size of a v1.1 manager (six slots, no relocate slots).
const test_refcount_v1_1_size: u16 = @intCast(6 * @sizeOf(usize));
/// REFC descriptor size of a v1.2 manager (all nine slots).
const test_refcount_v1_2_size: u16 = @intCast(@sizeOf(ZapRefcountCapabilityV1));

const test_relocation_domain_a = ZapRelocationDomainIdV1{ .high = 0x6a1f_3c58_d0e2_4b97, .low = 0x91c4_7e05_b38d_2fa6 };
const test_relocation_domain_b = ZapRelocationDomainIdV1{ .high = 0x2d84_b9e1_57ca_06f3, .low = 0xe46b_0f92_ad35_c718 };

/// What a relocation test core advertises through `get_capability_desc`.
const RelocationTestCoreShape = struct {
    /// Distinguishes two cores with otherwise identical shapes, so each
    /// instantiation owns its own counters (K7's A versus A′).
    label: []const u8,
    declared_caps: u64,
    /// REFC descriptor size to advertise, or null for "no REFC descriptor".
    refcount_descriptor_size: ?u16,
    /// RLOC domain to attest, or null for "no RLOC descriptor".
    relocation_domain: ?ZapRelocationDomainIdV1,
};

/// A per-instance factory core (reusing `TestManagerCore`'s heap thunks)
/// whose capability lookup answers REFC and/or RLOC per `shape`, and whose
/// static `free_detached_region` counts its invocations — the detaching
/// manager's reclaim authority K7 observes.
fn RelocationTestCore(comptime shape: RelocationTestCoreShape) type {
    return struct {
        var free_detached_region_count: std.atomic.Value(usize) = .init(0);

        fn resetCounters() void {
            free_detached_region_count.store(0, .monotonic);
        }

        fn countingFreeDetachedRegion(object: *anyopaque) callconv(.c) void {
            _ = object;
            _ = free_detached_region_count.fetchAdd(1, .monotonic);
        }

        fn trapRetain(context: *anyopaque, object: *anyopaque) callconv(.c) void {
            _ = context;
            _ = object;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches retain");
        }

        fn trapRelease(context: *anyopaque, object: *anyopaque, deep_walk: ?ZapDeepWalkFn) callconv(.c) void {
            _ = context;
            _ = object;
            _ = deep_walk;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches release");
        }

        fn trapRetainSized(context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void {
            _ = context;
            _ = object;
            _ = size;
            _ = alignment;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches retain_sized");
        }

        fn trapReleaseSized(context: *anyopaque, object: *anyopaque, size: usize, alignment: u32, deep_walk: ?ZapDeepWalkFn) callconv(.c) void {
            _ = context;
            _ = object;
            _ = size;
            _ = alignment;
            _ = deep_walk;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches release_sized");
        }

        fn trapAllocateRefcounted(context: *anyopaque, size: usize, alignment: u32) callconv(.c) ?[*]u8 {
            _ = context;
            _ = size;
            _ = alignment;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches allocate_refcounted");
        }

        fn trapRefcountSized(context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) u32 {
            _ = context;
            _ = object;
            _ = size;
            _ = alignment;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches refcount_sized");
        }

        fn trapDetachRegion(context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) bool {
            _ = context;
            _ = object;
            _ = size;
            _ = alignment;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches detach_region");
        }

        fn trapAdoptRegion(context: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void {
            _ = context;
            _ = object;
            _ = size;
            _ = alignment;
            @panic("relocation test core (" ++ shape.label ++ "): the kernel never dispatches adopt_region");
        }

        const refcount_vtable = ZapRefcountCapabilityV1{
            .retain = trapRetain,
            .release = trapRelease,
            .retain_sized = trapRetainSized,
            .release_sized = trapReleaseSized,
            .allocate_refcounted = trapAllocateRefcounted,
            .refcount_sized = trapRefcountSized,
            .detach_region = trapDetachRegion,
            .adopt_region = trapAdoptRegion,
            .free_detached_region = countingFreeDetachedRegion,
        };

        const refcount_descriptor = ZapCapabilityDescV1{
            .id = REFC_TAG,
            .version = 1,
            .size = shape.refcount_descriptor_size orelse 0,
            .flags = 0,
            .vtable = @ptrCast(&refcount_vtable),
        };

        const relocation_vtable = ZapRelocationCapabilityV1{
            .domain = shape.relocation_domain orelse .{ .high = 0, .low = 0 },
        };

        const relocation_descriptor = ZapCapabilityDescV1{
            .id = RLOC_TAG,
            .version = 1,
            .size = @sizeOf(ZapRelocationCapabilityV1),
            .flags = 0,
            .vtable = @ptrCast(&relocation_vtable),
        };

        fn capabilityLookup(context: *anyopaque, id: u32) callconv(.c) ?*const ZapCapabilityDescV1 {
            _ = context;
            if (shape.refcount_descriptor_size != null and id == REFC_TAG) return &refcount_descriptor;
            if (shape.relocation_domain != null and id == RLOC_TAG) return &relocation_descriptor;
            return null;
        }

        const core = ZapMemoryManagerCoreV1{
            .abi_major = 1,
            .abi_minor = 0,
            .size = @sizeOf(ZapMemoryManagerCoreV1),
            .declared_caps = shape.declared_caps,
            .init = TestManagerCore.initThunk,
            .deinit = TestManagerCore.deinitThunk,
            .allocate = TestManagerCore.allocateThunk,
            .deallocate = TestManagerCore.deallocateThunk,
            .get_capability_desc = capabilityLookup,
        };
    };
}

/// REFC v1.2 + RLOC domain A: the only shape K1 expects to be admitted.
const RelocationCoreDomainA = RelocationTestCore(.{
    .label = "domain A",
    .declared_caps = 0x1,
    .refcount_descriptor_size = test_refcount_v1_2_size,
    .relocation_domain = test_relocation_domain_a,
});
/// A second, distinct manager attesting the SAME domain A (K7's A′).
const RelocationCoreDomainAPrime = RelocationTestCore(.{
    .label = "domain A prime",
    .declared_caps = 0x1,
    .refcount_descriptor_size = test_refcount_v1_2_size,
    .relocation_domain = test_relocation_domain_a,
});
/// REFC v1.2 + RLOC domain B.
const RelocationCoreDomainB = RelocationTestCore(.{
    .label = "domain B",
    .declared_caps = 0x1,
    .refcount_descriptor_size = test_refcount_v1_2_size,
    .relocation_domain = test_relocation_domain_b,
});
/// REFC v1.2 with NO RLOC attestation: refcounted, not relocation-admitted.
const RelocationCoreWithoutAttestation = RelocationTestCore(.{
    .label = "no RLOC",
    .declared_caps = 0x1,
    .refcount_descriptor_size = test_refcount_v1_2_size,
    .relocation_domain = null,
});
/// REFC v1.1 (no relocate slots) that nevertheless attests RLOC domain A.
const RelocationCoreRefcountV1_1 = RelocationTestCore(.{
    .label = "REFC v1.1",
    .declared_caps = 0x1,
    .refcount_descriptor_size = test_refcount_v1_1_size,
    .relocation_domain = test_relocation_domain_a,
});
/// Arena-like (bulk, no REFC) that attests RLOC domain A: RLOC alone must
/// never admit relocation.
const RelocationCoreWithoutRefcount = RelocationTestCore(.{
    .label = "no REFC",
    .declared_caps = 0x0,
    .refcount_descriptor_size = null,
    .relocation_domain = test_relocation_domain_a,
});

fn resetRelocationCounters() void {
    RelocationCoreDomainA.resetCounters();
    RelocationCoreDomainAPrime.resetCounters();
    RelocationCoreDomainB.resetCounters();
    RelocationCoreWithoutAttestation.resetCounters();
    RelocationCoreRefcountV1_1.resetCounters();
    RelocationCoreWithoutRefcount.resetCounters();
    relocation_caller_hook_count.store(0, .monotonic);
}

/// The payload a relocation test "detaches". The kernel never interprets a
/// moved payload, so a static buffer stands in for the region.
var relocation_payload_storage: [64]u8 = [_]u8{0xC3} ** 64;

/// Counts a caller-supplied FLIGHT reclaim hook (K5). A region never carries
/// a caller hook: its reclaim is the kernel-stamped witness, so every region
/// cell asserts this stays 0.
var relocation_caller_hook_count: std.atomic.Value(usize) = .init(0);

fn countingRelocationCallerHook(payload_pointer: [*]const u8) callconv(.c) void {
    _ = payload_pointer;
    _ = relocation_caller_hook_count.fetchAdd(1, .monotonic);
}

const relocation_marker_payload = "relocation-marker";

/// Shared probe for the K2–K7 two-process cells.
const RelocationSendProbe = struct {
    receiver_pid_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
    /// Whether the FIRST envelope the receiver took was the plain marker
    /// (true) or the region (false). Null until the receiver ran.
    first_envelope_was_marker: ?bool = null,
    /// The root the receiver's region take returned, if any.
    taken_root: ?[*]const u8 = null,
    /// The receiver's `zap_proc_envelope_begin_region_adopt` status and view,
    /// when it ran one.
    begin_status: ?i32 = null,
    begin_view: ?ZapRegionAdoptView = null,
    receiver_finished: bool = false,
};

/// The receive side of a region move as the runtime runs it: begin, and only
/// on `ready` commit (validation and the manager adopt sit between the two in
/// the runtime; the test cores' payload needs neither).
fn relocationBeginAndCommitRegion(process: *anyopaque, envelope: *anyopaque, probe: *RelocationSendProbe) void {
    var view: ZapRegionAdoptView = undefined;
    const status = zap_proc_envelope_begin_region_adopt(process, envelope, &view);
    probe.begin_status = status;
    probe.begin_view = view;
    if (status == ZapRegionAdoptStatus.ready) {
        zap_proc_envelope_commit_region_adopt(envelope);
        probe.taken_root = view.root;
    }
}

/// Sender for K2/K3/K4: publish the region, THEN a plain marker (pairwise
/// FIFO), so the receiver's first envelope tells whether the region was
/// enqueued at all.
fn relocationRegionThenMarkerSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send_region(
        process,
        probe.receiver_pid_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
    _ = zap_proc_send(process, probe.receiver_pid_bits, relocation_marker_payload.ptr, relocation_marker_payload.len);
}

/// Receiver for K2/K3/K4: take exactly one envelope, record whether it was
/// the marker or the region (taking the region when it is one), free it, and
/// exit — anything still queued is drained by teardown.
fn relocationFirstEnvelopeReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    const is_region = payload_pointer != null and
        @intFromPtr(payload_pointer.?) == @intFromPtr(&relocation_payload_storage);
    probe.first_envelope_was_marker = !is_region and payload_len == relocation_marker_payload.len and
        std.mem.eql(u8, payload_pointer.?[0..payload_len], relocation_marker_payload);
    if (is_region) relocationBeginAndCommitRegion(process, envelope, probe);
    zap_proc_envelope_free(process, envelope);
    probe.receiver_finished = true;
}

/// Register `sender_core` in slot 1 and `receiver_core` in slot 2 over the
/// default manifest, spawn the receiver then the sender, and run to quiescence.
fn runRelocationRegionSend(
    sender_core: *const ZapMemoryManagerCoreV1,
    receiver_core: *const ZapMemoryManagerCoreV1,
    probe: *RelocationSendProbe,
) !void {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(sender_core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(receiver_core)));
    const receiver_bits = zap_proc_spawn_at(relocationFirstEnvelopeReceiverEntry, probe, 2);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn_at(relocationRegionThenMarkerSenderEntry, probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expect(probe.receiver_finished);
}

/// K1 probe: what one spawned process observes about its own binding.
const RelocationAdmissionProbe = struct {
    observed: bool = false,
    /// The admission `createProcessBinding` minted into this process's PCB.
    admission: ?process_module.ManagerAdmission = null,
    pid_model: pid_table.ReclamationModel = .bulk_or_never,
};

fn relocationAdmissionObserverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationAdmissionProbe = @ptrCast(@alignCast(argument.?));
    probe.admission = contextFromHandle(process).record.pcb.manager.admission;
    probe.pid_model = concurrency.Pid.fromBits(zap_proc_self(process)).model;
    probe.observed = true;
}

test "abi: relocation — spawn mints a relocation admission only from REFC v1.2 + RLOC" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(&RelocationCoreWithoutAttestation.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(3, @ptrCast(&RelocationCoreRefcountV1_1.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(4, @ptrCast(&RelocationCoreWithoutRefcount.core)));

    var probes = [_]RelocationAdmissionProbe{ .{}, .{}, .{}, .{} };
    for (&probes, 1..) |*probe, manager_index| {
        const pid_bits = zap_proc_spawn_at(relocationAdmissionObserverEntry, probe, @intCast(manager_index));
        try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    }
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    for (probes) |probe| {
        try testing.expect(probe.observed);
        // Every binding carries an admission, and the pid model bits come
        // from it (one mint point for the per-process manager facts).
        const admission = probe.admission orelse return error.BindingCarriesNoManagerAdmission;
        try testing.expectEqual(process_module.ManagerAdmission.current_version, admission.version);
        try testing.expectEqual(probe.pid_model, admission.model);
    }
    // Only REFC v1.2 + a non-zero RLOC domain is relocation-admitted, and the
    // admission carries that manager's own static reclaim function.
    const admitted = probes[0].admission.?.relocation orelse return error.RefcountV1_2WithRelocationNotAdmitted;
    try testing.expectEqual(test_relocation_domain_a, admitted.domain);
    try testing.expectEqual(
        @as(mailbox_module.RegionReclaimFn, RelocationCoreDomainA.countingFreeDetachedRegion),
        admitted.free_detached_region,
    );
    try testing.expectEqual(@as(?process_module.RelocationAdmission, null), probes[1].admission.?.relocation);
    try testing.expectEqual(@as(?process_module.RelocationAdmission, null), probes[2].admission.?.relocation);
    try testing.expectEqual(@as(?process_module.RelocationAdmission, null), probes[3].admission.?.relocation);
    try testing.expectEqual(pid_table.ReclamationModel.refcounted, probes[2].pid_model);
    try testing.expectEqual(pid_table.ReclamationModel.bulk_or_never, probes[3].pid_model);
}

test "abi: relocation — a region is never delivered across domains" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    var probe = RelocationSendProbe{};
    try runRelocationRegionSend(&RelocationCoreDomainA.core, &RelocationCoreDomainB.core, &probe);

    // The authoritative enqueue refuses the cross-domain region with nothing
    // allocated: the receiver's first (and only) envelope is the marker, and
    // no reclaim ran anywhere (the sender still owns the region).
    try testing.expectEqual(ZapProcStatus.relocation_domain_mismatch, probe.send_status);
    try testing.expectEqual(@as(?bool, true), probe.first_envelope_was_marker);
    try testing.expectEqual(@as(?[*]const u8, null), probe.taken_root);
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
}

test "abi: relocation — a sender without relocation admission cannot publish a region" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    // Both ends are refcounted v1.2 managers WITHOUT an RLOC attestation:
    // both domains are zero, and a zero domain never matches (I6), not even
    // another zero domain.
    var probe = RelocationSendProbe{};
    try runRelocationRegionSend(&RelocationCoreWithoutAttestation.core, &RelocationCoreWithoutAttestation.core, &probe);

    try testing.expectEqual(ZapProcStatus.relocation_domain_mismatch, probe.send_status);
    try testing.expectEqual(@as(?bool, true), probe.first_envelope_was_marker);
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreWithoutAttestation.free_detached_region_count.load(.monotonic));
}

test "abi: relocation — same-domain region delivers and adopt-commit clears the witness" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    var probe = RelocationSendProbe{};
    try runRelocationRegionSend(&RelocationCoreDomainA.core, &RelocationCoreDomainAPrime.core, &probe);

    // Regression guard: two distinct managers attesting the same domain trade
    // the region by pointer, and the committed take leaves nothing for
    // `zap_proc_envelope_free` to reclaim.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expectEqual(@as(?bool, false), probe.first_envelope_was_marker);
    try testing.expectEqual(@intFromPtr(&relocation_payload_storage), @intFromPtr(probe.taken_root.?));
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainAPrime.free_detached_region_count.load(.monotonic));
}

/// K5 sender: publish a FLIGHT (a Blob/Socket-style moved reference, not a
/// manager region) with its own reclaim hook.
fn relocationFlightSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send_flight(
        process,
        probe.receiver_pid_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
        countingRelocationCallerHook,
    );
}

/// K5 receiver: a REGION receive (a `receive [i64]`-shaped arm) applied to
/// whatever arrives, then the ordinary envelope free.
fn relocationRegionTakeReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    relocationBeginAndCommitRegion(process, envelope, probe);
    zap_proc_envelope_free(process, envelope);
    probe.receiver_finished = true;
}

test "abi: relocation — region take refuses a flight fragment and keeps its reclaim obligation" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    var probe = RelocationSendProbe{};
    const receiver_bits = zap_proc_spawn(relocationRegionTakeReceiverEntry, &probe);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn(relocationFlightSenderEntry, &probe);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // The region take must refuse a flight (a Blob payload is not a manager
    // region) WITHOUT clearing the fragment, so the envelope free still runs
    // the flight's own reclaim exactly once.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.receiver_finished);
    try testing.expectEqual(@as(?[*]const u8, null), probe.taken_root);
    try testing.expectEqual(@as(?i32, ZapRegionAdoptStatus.not_a_region), probe.begin_status);
    try testing.expectEqual(@as(usize, 1), relocation_caller_hook_count.load(.monotonic));
}

/// K6 receiver (domain A): build a region envelope in this process's own
/// envelope page — bypassing the enqueue check, which is the only way a
/// foreign-domain witness can reach a receive — then run the region take.
fn relocationForeignWitnessReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    const envelope = context.record.envelope_handle.allocate() catch {
        probe.receiver_finished = true;
        return;
    };
    // A domain-B witness, exactly as a domain-B sender's publish stamps it.
    envelope.fragment = .{
        .payload_pointer = &relocation_payload_storage,
        .payload_byte_length = relocation_payload_storage.len,
        .payload_origin_page = null,
        .transfer = .{ .region = .{
            .domain = test_relocation_domain_b,
            .reclaim = RelocationCoreDomainB.countingFreeDetachedRegion,
        } },
    };
    // The forged envelope stands in for a received one, so it enters this
    // process's envelope custody exactly as a receive's pop puts it there.
    context.holdEnvelope(envelope);
    relocationBeginAndCommitRegion(process, @ptrCast(envelope), probe);
    zap_proc_envelope_free(process, @ptrCast(envelope));
    probe.receiver_finished = true;
}

test "abi: relocation — receive-side domain mismatch keeps the obligation" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    var probe = RelocationSendProbe{};
    const receiver_bits = zap_proc_spawn_at(relocationForeignWitnessReceiverEntry, &probe, 1);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // A domain-B witness reaching a domain-A receive is refused before the
    // obligation is touched, and the free reclaims exactly once — through the
    // witness (B's free function), not the receiving manager's. The view names
    // both domains for the located fault.
    try testing.expect(probe.receiver_finished);
    try testing.expectEqual(@as(?[*]const u8, null), probe.taken_root);
    try testing.expectEqual(@as(?i32, ZapRegionAdoptStatus.relocation_domain_mismatch), probe.begin_status);
    try testing.expectEqual(test_relocation_domain_b, probe.begin_view.?.witness_domain);
    try testing.expectEqual(test_relocation_domain_a, probe.begin_view.?.receiver_domain);
    try testing.expectEqual(@as(usize, 1), RelocationCoreDomainB.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
}

/// K7 receiver: take exactly one envelope (the marker sent FIRST), then exit
/// with the region still queued — the receiver-dies-first orphan.
fn relocationMarkerOnlyReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.first_envelope_was_marker = payload_pointer != null and payload_len == relocation_marker_payload.len and
        std.mem.eql(u8, payload_pointer.?[0..payload_len], relocation_marker_payload);
    zap_proc_envelope_free(process, envelope);
    probe.receiver_finished = true;
}

/// K7 sender: marker first, then the region (the kernel stamps the sender
/// admission's `free_detached_region` as the reclaim authority).
fn relocationMarkerThenRegionSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    _ = zap_proc_send(process, probe.receiver_pid_bits, relocation_marker_payload.ptr, relocation_marker_payload.len);
    probe.send_status = zap_proc_send_region(
        process,
        probe.receiver_pid_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
}

test "abi: relocation — an orphan is reclaimed by the detaching manager" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(&RelocationCoreDomainAPrime.core)));
    var probe = RelocationSendProbe{};
    const receiver_bits = zap_proc_spawn_at(relocationMarkerOnlyReceiverEntry, &probe, 2);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn_at(relocationMarkerThenRegionSenderEntry, &probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // The region was delivered, the receiver died holding it, and the
    // teardown drain reclaimed it through the DETACHING manager (A) — not the
    // adopting-side manager (A′), and not a caller-chosen manifest hook.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expectEqual(@as(?bool, true), probe.first_envelope_was_marker);
    try testing.expectEqual(@as(usize, 1), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainAPrime.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
}

/// K8 probe: the sender's view of a stale target whose slot was recycled.
const RelocationStaleTargetProbe = struct {
    stale_target_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
};

fn relocationStaleTargetSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationStaleTargetProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send_region(
        process,
        probe.stale_target_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
}

test "abi: relocation — the region publish tracks the target generation" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    TestManagerCore.resetAccounting();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(&RelocationCoreDomainB.core)));

    // A domain-A target runs to exit, releasing its slot...
    var alloc_probe = PerProcessAllocProbe{ .byte_length = 8 };
    const stale_bits = zap_proc_spawn_at(perProcessAllocatingEntry, &alloc_probe, 1);
    try testing.expect(stale_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // ...and a domain-B process recycles it. Both are refcounted, so the pid
    // model bits alone cannot tell the two generations apart.
    const recycled_bits = zap_proc_spawn_at(perProcessAllocatingEntry, &alloc_probe, 2);
    try testing.expect(recycled_bits != concurrency.Pid.invalid.toBits());
    const stale_pid = concurrency.Pid.fromBits(stale_bits);
    const recycled_pid = concurrency.Pid.fromBits(recycled_bits);
    try testing.expectEqual(stale_pid.slot, recycled_pid.slot);
    try testing.expect(stale_pid.generation != recycled_pid.generation);
    try testing.expectEqual(stale_pid.model, recycled_pid.model);

    var probe = RelocationStaleTargetProbe{ .stale_target_bits = stale_bits };
    const sender_bits = zap_proc_spawn_at(relocationStaleTargetSenderEntry, &probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // The publish resolves the generation instead of trusting the claimed
    // model bits: the stale pid dead-letters (it is never compared against the
    // recycled domain-B occupant, which would answer
    // `relocation_domain_mismatch`), with nothing reclaimed.
    try testing.expectEqual(ZapProcStatus.dead_lettered, probe.send_status);
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
}

/// K9 probe.
const RelocationPublishOomProbe = struct {
    send_status: i32 = std.math.minInt(i32),
    filled_page: bool = false,
};

/// K9 sender: fill this process's envelope page with self-addressed messages
/// (nobody frees them, so no slot recycles), make the reservoir unable to
/// grow, then publish a region to itself. The publish must fail with
/// `out_of_memory` and run no reclaim; the caller still owns the region.
fn relocationPublishOomSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationPublishOomProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    const self_bits = zap_proc_self(process);
    while (true) {
        if (context.record.envelope_handle.owned_pages) |head_page| {
            if (head_page.bump_cursor == head_page.capacity and head_page.recycled_slots.load(.acquire) == null) break;
        }
        if (zap_proc_send(process, self_bits, null, 0) != ZapProcStatus.ok) return;
    }
    probe.filled_page = true;

    const pool = &runtime_state.envelope_pool;
    const backing = pool.backing_allocator;
    pool.trim();
    pool.backing_allocator = std.testing.failing_allocator;
    defer pool.backing_allocator = backing;
    probe.send_status = zap_proc_send_region(
        process,
        self_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
}

test "abi: relocation — send_region OOM rolls back with no reclaim" {
    // Single-core seeded backend: the reservoir fault injection above must not
    // race another core's page traffic.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x03A_0009, 1));
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    var probe = RelocationPublishOomProbe{};
    const sender_bits = zap_proc_spawn_at(relocationPublishOomSenderEntry, &probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.filled_page);
    try testing.expectEqual(ZapProcStatus.out_of_memory, probe.send_status);
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
}

/// K10 probe: one admitted sender's region publish to three LIVE targets
/// (same domain, other domain, unattested), each followed by a marker.
const RelocationAdmissibilityProbe = struct {
    target_bits: [3]u64 = .{ 0, 0, 0 },
    publish_status: [3]i32 = .{ std.math.minInt(i32), std.math.minInt(i32), std.math.minInt(i32) },
};

fn relocationAdmissibilitySenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationAdmissibilityProbe = @ptrCast(@alignCast(argument.?));
    for (probe.target_bits, &probe.publish_status) |target_bits, *status| {
        status.* = zap_proc_send_region(
            process,
            target_bits,
            &relocation_payload_storage,
            relocation_payload_storage.len,
        );
    }
    // Release the parked targets (each takes exactly one envelope and exits);
    // a target that was refused the region takes this marker first.
    for (probe.target_bits) |target_bits| {
        _ = zap_proc_send(process, target_bits, relocation_marker_payload.ptr, relocation_marker_payload.len);
    }
}

test "abi: relocation — the region publish admits only a live same-domain target" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(&RelocationCoreDomainAPrime.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(3, @ptrCast(&RelocationCoreDomainB.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(4, @ptrCast(&RelocationCoreWithoutAttestation.core)));

    var target_probes = [_]RelocationSendProbe{ .{}, .{}, .{} };
    var probe = RelocationAdmissibilityProbe{};
    for (&target_probes, &probe.target_bits, 2..) |*target_probe, *target_bits, manager_index| {
        target_bits.* = zap_proc_spawn_at(relocationMarkerOnlyReceiverEntry, target_probe, @intCast(manager_index));
        try testing.expect(target_bits.* != concurrency.Pid.invalid.toBits());
    }
    const sender_bits = zap_proc_spawn_at(relocationAdmissibilitySenderEntry, &probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // All three targets are refcounted, so model bits cannot separate them;
    // only the admitted domains can: A′ shares domain A and is enqueued the
    // region (its first envelope), B does not and an unattested manager's zero
    // domain never matches, so both are refused with nothing enqueued (their
    // first envelope is the marker).
    try testing.expectEqual(ZapProcStatus.ok, probe.publish_status[0]);
    try testing.expectEqual(ZapProcStatus.relocation_domain_mismatch, probe.publish_status[1]);
    try testing.expectEqual(ZapProcStatus.relocation_domain_mismatch, probe.publish_status[2]);
    try testing.expectEqual(@as(?bool, false), target_probes[0].first_envelope_was_marker);
    try testing.expectEqual(@as(?bool, true), target_probes[1].first_envelope_was_marker);
    try testing.expectEqual(@as(?bool, true), target_probes[2].first_envelope_was_marker);
    for (target_probes) |target_probe| try testing.expect(target_probe.receiver_finished);
    // A′ freed the one delivered region without adopting it: reclaimed once,
    // through the witness (A's free function).
    try testing.expectEqual(@as(usize, 1), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
}

/// K11 receiver: take the region envelope and free it WITHOUT adopting it —
/// the receive-side orphan (a receive that declined the payload).
fn relocationFreeWithoutAdoptReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.first_envelope_was_marker = false;
    zap_proc_envelope_free(process, envelope);
    probe.receiver_finished = true;
}

/// K11 sender: publish one region.
fn relocationRegionOnlySenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send_region(
        process,
        probe.receiver_pid_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
}

test "abi: relocation — an unadopted region freed by its receiver is reclaimed through the witness" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(&RelocationCoreDomainAPrime.core)));
    var probe = RelocationSendProbe{};
    const receiver_bits = zap_proc_spawn_at(relocationFreeWithoutAdoptReceiverEntry, &probe, 2);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn_at(relocationRegionOnlySenderEntry, &probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // `zap_proc_envelope_free` reclaims the unadopted region exactly once,
    // through the DETACHING manager's (A's) static free function stamped in
    // the witness — never the receiver's (A′) and never a caller-chosen hook.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.receiver_finished);
    try testing.expectEqual(@as(usize, 1), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainAPrime.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
}

/// K12 receiver: a FLIGHT take (the Blob/String/Socket arm) applied to a
/// region envelope, then the ordinary free.
fn relocationFlightTakeReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.taken_root = zap_proc_envelope_take_flight(envelope);
    zap_proc_envelope_free(process, envelope);
    probe.receiver_finished = true;
}

test "abi: relocation — flight take refuses a region and keeps its reclaim obligation" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(&RelocationCoreDomainAPrime.core)));
    var probe = RelocationSendProbe{};
    const receiver_bits = zap_proc_spawn_at(relocationFlightTakeReceiverEntry, &probe, 2);
    try testing.expect(receiver_bits != concurrency.Pid.invalid.toBits());
    probe.receiver_pid_bits = receiver_bits;
    const sender_bits = zap_proc_spawn_at(relocationRegionOnlySenderEntry, &probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // A region is never a flight: the flight take hands nothing out and leaves
    // the obligation, so the free reclaims through the witness exactly once.
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.receiver_finished);
    try testing.expectEqual(@as(?[*]const u8, null), probe.taken_root);
    try testing.expectEqual(@as(usize, 1), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
}

/// The region-move send exactly as the runtime runs it for a move-eligible
/// container (`ProcessRuntime.attemptRegionMoveSend` plus `send_message_moved`'s
/// copy fallback), minus the manager detach/re-adopt the kernel never sees —
/// the test payload is a static buffer. Returns the status the runtime's send
/// reports. K13 drives it at a dead target. The publish is the only kernel
/// call before the copy fallback: it is the move's one authority.
fn relocationMoveSendAsTheRuntimeRunsIt(process: *anyopaque, target_pid_bits: u64) i32 {
    const status = zap_proc_send_region(
        process,
        target_pid_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
    if (status != ZapProcStatus.relocation_domain_mismatch) return status;
    return zap_proc_send(process, target_pid_bits, relocation_marker_payload.ptr, relocation_marker_payload.len);
}

/// K13 probe: one move-eligible send to a target that has already exited.
const RelocationDeadTargetProbe = struct {
    dead_target_bits: u64 = 0,
    send_status: i32 = std.math.minInt(i32),
};

/// Counts pid-table dead-letter hook invocations (K13): one failed send must
/// be one dead letter, however many protocol steps the send has.
var relocation_dead_letter_hook_count: std.atomic.Value(usize) = .init(0);

fn countingRelocationDeadLetterHook(context: ?*anyopaque, stale_pid: pid_table.Pid, reason: pid_table.DeadLetterReason) void {
    _ = context;
    _ = stale_pid;
    _ = reason;
    _ = relocation_dead_letter_hook_count.fetchAdd(1, .monotonic);
}

fn relocationDeadTargetMoveSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationDeadTargetProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = relocationMoveSendAsTheRuntimeRunsIt(process, probe.dead_target_bits);
}

test "abi: relocation — a move-eligible send to a dead pid dead-letters exactly once" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    // A domain-A target runs to exit, so its pid is stale.
    var alloc_probe = PerProcessAllocProbe{ .byte_length = 8 };
    const dead_bits = zap_proc_spawn_at(perProcessAllocatingEntry, &alloc_probe, 1);
    try testing.expect(dead_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    runtime_state.pid_table.dead_letter_hook = countingRelocationDeadLetterHook;
    relocation_dead_letter_hook_count.store(0, .monotonic);
    const dead_letters_before = runtime_state.pid_table.statistics().dead_letter_count;

    var probe = RelocationDeadTargetProbe{ .dead_target_bits = dead_bits };
    const sender_bits = zap_proc_spawn_at(relocationDeadTargetMoveSenderEntry, &probe, 1);
    try testing.expect(sender_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // One send, one dead letter: the target is resolved once, so the counter
    // and the hook (the sink forwarding and debug log ride on it) move by
    // exactly one, and the kernel reclaimed nothing (the sender re-owns).
    try testing.expectEqual(ZapProcStatus.dead_lettered, probe.send_status);
    try testing.expectEqual(@as(u64, 1), runtime_state.pid_table.statistics().dead_letter_count - dead_letters_before);
    try testing.expectEqual(@as(usize, 1), relocation_dead_letter_hook_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
}

// ---------------------------------------------------------------------------
// Dead-letter sink forwarding for the moved publishes (plan item 5.3). Every
// user send that dead-letters forwards one `{target, reason}` record to the
// installed sink: the region and flight publishes exactly as the copy send.
// ---------------------------------------------------------------------------

/// The reason atoms the sink cell installs, in `pid_table.DeadLetterReason`
/// order plus the trailing teardown-race slot.
const sink_forwarding_reason_atoms = [6]u32{ 501, 502, 503, 504, 505, 506 };

const SinkForwardingProbe = struct {
    sender_pid_bits: u64 = 0,
    dead_target_bits: u64 = 0,
    region_status: i32 = std.math.minInt(i32),
    flight_status: i32 = std.math.minInt(i32),
    forwarded_count: usize = 0,
    forwarded_targets: [2]u64 = .{ 0, 0 },
    forwarded_reason_atoms: [2]u32 = .{ 0, 0 },
    sink_finished: bool = false,
};

/// The sink: install itself, release the parked sender by sending it the
/// sink's own pid, then record every forwarded dead letter until the sender's
/// marker (pairwise FIFO: the sender's forwards precede its marker).
fn sinkForwardingSinkEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SinkForwardingProbe = @ptrCast(@alignCast(argument.?));
    _ = zap_proc_install_dead_letter_sink(process, &sink_forwarding_reason_atoms, sink_forwarding_reason_atoms.len);
    var self_bits = zap_proc_self(process);
    _ = zap_proc_send(process, probe.sender_pid_bits, @ptrCast(&self_bits), @sizeOf(u64));
    while (true) {
        var payload_pointer: ?[*]const u8 = null;
        var payload_len: usize = 0;
        const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
        defer zap_proc_envelope_free(process, envelope);
        if (payload_len != @sizeOf(u64) + @sizeOf(u32)) break;
        if (probe.forwarded_count < probe.forwarded_targets.len) {
            probe.forwarded_targets[probe.forwarded_count] = std.mem.readInt(u64, payload_pointer.?[0..8], .little);
            probe.forwarded_reason_atoms[probe.forwarded_count] = std.mem.readInt(u32, payload_pointer.?[8..12], .little);
        }
        probe.forwarded_count += 1;
    }
    _ = zap_proc_release_dead_letter_sink(process);
    probe.sink_finished = true;
}

/// The sender (domain A, so the region publish reaches the target lookup):
/// wait for the sink's pid, publish a region and a flight to the dead target,
/// then mark the end for the sink.
fn sinkForwardingSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *SinkForwardingProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    var sink_bits: u64 = 0;
    @memcpy(std.mem.asBytes(&sink_bits), payload_pointer.?[0..@sizeOf(u64)]);
    zap_proc_envelope_free(process, envelope);
    probe.region_status = zap_proc_send_region(
        process,
        probe.dead_target_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
    probe.flight_status = zap_proc_send_flight(
        process,
        probe.dead_target_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
        countingRelocationCallerHook,
    );
    _ = zap_proc_send(process, sink_bits, relocation_marker_payload.ptr, relocation_marker_payload.len);
}

test "abi: dead-lettered region and flight publishes are forwarded to the dead-letter sink" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    var alloc_probe = PerProcessAllocProbe{ .byte_length = 8 };
    const dead_bits = zap_proc_spawn(perProcessAllocatingEntry, &alloc_probe);
    try testing.expect(dead_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    var probe = SinkForwardingProbe{ .dead_target_bits = dead_bits };
    probe.sender_pid_bits = zap_proc_spawn_at(sinkForwardingSenderEntry, &probe, 1);
    try testing.expect(probe.sender_pid_bits != concurrency.Pid.invalid.toBits());
    const sink_bits = zap_proc_spawn(sinkForwardingSinkEntry, &probe);
    try testing.expect(sink_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    // Both publishes dead-lettered (nothing enqueued, nothing reclaimed by the
    // kernel), and each one reached the sink once, naming the dead target and
    // the precise reason.
    try testing.expect(probe.sink_finished);
    try testing.expectEqual(ZapProcStatus.dead_lettered, probe.region_status);
    try testing.expectEqual(ZapProcStatus.dead_lettered, probe.flight_status);
    try testing.expectEqual(@as(usize, 2), probe.forwarded_count);
    const generation_mismatch_atom = sink_forwarding_reason_atoms[@intFromEnum(pid_table.DeadLetterReason.generation_mismatch)];
    for (probe.forwarded_targets, probe.forwarded_reason_atoms) |target_bits, reason_atom| {
        try testing.expectEqual(dead_bits, target_bits);
        try testing.expectEqual(generation_mismatch_atom, reason_atom);
    }
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
}

// ---------------------------------------------------------------------------
// P0-01 — the process-owned raise record, envelope custody, the fault exit
// and the root exit category (spec `tmp/lane-handoff/p0-01-spec.md` §7.3:
// K3-K8 and the kernel half of R2; K1, K2 and R1 are child-process guards in
// `panic_guards.zig`).
//
// The raise record carries a raised `Error` box (and its origin trace) from
// the raising frame's abnormal return to the frame that catches it. It lives
// in the PCB, never in thread state, so it follows its process across yields
// and core migrations and starts empty in every incarnation. The cells below
// drive it through the C ABI the runtime uses (`zap_proc_raise_*`).
// ---------------------------------------------------------------------------

/// Distinct static markers standing in for raised `Error` boxes: the kernel
/// never dereferences a box, so a record cell compares pointers only.
var raise_cell_box_a_data: u8 = 0xA1;
var raise_cell_box_a_vtable: u8 = 0xA2;
var raise_cell_box_b_data: u8 = 0xB1;
var raise_cell_box_b_vtable: u8 = 0xB2;

// -- K3: independence across a yield on one core ------------------------------

const RaiseIndependenceProbe = struct {
    peer_pid_bits: u64 = 0,
    first_pending_after_resume: bool = false,
    first_taken_data: ?*anyopaque = null,
    first_pending_after_take: bool = true,
    second_pending_on_entry: bool = true,
    second_taken_data: ?*anyopaque = null,
    first_finished: bool = false,
    second_finished: bool = false,
};

fn raiseIndependenceFirstEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RaiseIndependenceProbe = @ptrCast(@alignCast(argument.?));
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, null, 0);
    // Hand the core to the second process while this raise is pending: the
    // send wakes it, the park yields.
    const stashed: []const u8 = "stashed";
    std.debug.assert(zap_proc_send(process, probe.peer_pid_bits, stashed.ptr, stashed.len) == ZapProcStatus.ok);
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.first_pending_after_resume = zap_proc_raise_pending();
    probe.first_taken_data = zap_proc_raise_take().data_ptr;
    probe.first_pending_after_take = zap_proc_raise_pending();
    zap_proc_envelope_free(process, envelope);
    probe.first_finished = true;
}

fn raiseIndependenceSecondEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RaiseIndependenceProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    // The first process is parked with ITS raise pending; this process's
    // record must be empty.
    probe.second_pending_on_entry = zap_proc_raise_pending();
    zap_proc_raise_stash(&raise_cell_box_b_data, &raise_cell_box_b_vtable, null, 0);
    probe.second_taken_data = zap_proc_raise_take().data_ptr;
    const done: []const u8 = "done";
    std.debug.assert(zap_proc_send(process, probe.peer_pid_bits, done.ptr, done.len) == ZapProcStatus.ok);
    probe.second_finished = true;
}

fn expectRaiseRecordsIndependentAcrossYield() !void {
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x0101_0003, 1));
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var first_probe = RaiseIndependenceProbe{};
    var second_probe = RaiseIndependenceProbe{};
    const first_bits = zap_proc_spawn(raiseIndependenceFirstEntry, &first_probe);
    const second_bits = zap_proc_spawn(raiseIndependenceSecondEntry, &second_probe);
    try testing.expect(first_bits != concurrency.Pid.invalid.toBits());
    try testing.expect(second_bits != concurrency.Pid.invalid.toBits());
    first_probe.peer_pid_bits = second_bits;
    second_probe.peer_pid_bits = first_bits;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(first_probe.first_finished);
    try testing.expect(second_probe.second_finished);
    // The second process never saw the first one's pending raise, and caught
    // exactly its own box.
    try testing.expect(!second_probe.second_pending_on_entry);
    try testing.expectEqual(@as(?*anyopaque, &raise_cell_box_b_data), second_probe.second_taken_data);
    // The first process resumed with its own raise still pending and took it.
    try testing.expect(first_probe.first_pending_after_resume);
    try testing.expectEqual(@as(?*anyopaque, &raise_cell_box_a_data), first_probe.first_taken_data);
    try testing.expect(!first_probe.first_pending_after_take);
}

test "raise state: two processes on one core keep independent records across a yield" {
    return expectRaiseRecordsIndependentAcrossYield();
}

// -- K4: migration ------------------------------------------------------------

const RaiseMigrationProbe = struct {
    migrated: bool = false,
    pending_after_yields: bool = false,
    taken_data: ?*anyopaque = null,
    finished: bool = false,
};

/// Upper bound on the safepoint yields the raising process makes while
/// waiting to be stolen; the busy peers keep its core co-runnable.
const raise_migration_yield_limit: usize = 512;
const raise_migration_busy_peer_count: usize = 6;

fn raiseMigrationRaiserEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    const probe: *RaiseMigrationProbe = @ptrCast(@alignCast(argument.?));
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, null, 0);
    const starting_core = concurrency.Scheduler.currentThreadScheduler();
    var yields: usize = 0;
    while (yields < raise_migration_yield_limit) : (yields += 1) {
        zap_proc_safepoint_slow();
        if (concurrency.Scheduler.currentThreadScheduler() != starting_core) {
            probe.migrated = true;
            break;
        }
    }
    probe.pending_after_yields = zap_proc_raise_pending();
    probe.taken_data = zap_proc_raise_take().data_ptr;
    probe.finished = true;
}

fn raiseMigrationBusyPeerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    _ = argument;
    var yields: usize = 0;
    while (yields < raise_migration_yield_limit) : (yields += 1) zap_proc_safepoint_slow();
}

fn expectRaiseRecordFollowsMigration() !void {
    // A seed sweep on two seeded cores: every run must find the raise still
    // pending and the same box after the yields, and at least one run must
    // actually migrate the raising process (otherwise the cell proves nothing
    // about migration).
    var migrated_runs: usize = 0;
    var seed: u64 = 1;
    while (seed <= 16) : (seed += 1) {
        try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x0101_0004_0000 + seed, 2));
        defer zap_proc_runtime_deinit();
        bindTestManager();

        var probe = RaiseMigrationProbe{};
        try testing.expect(zap_proc_spawn(raiseMigrationRaiserEntry, &probe) != concurrency.Pid.invalid.toBits());
        var peer_index: usize = 0;
        while (peer_index < raise_migration_busy_peer_count) : (peer_index += 1) {
            try testing.expect(zap_proc_spawn(raiseMigrationBusyPeerEntry, null) != concurrency.Pid.invalid.toBits());
        }
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

        try testing.expect(probe.finished);
        try testing.expect(probe.pending_after_yields);
        try testing.expectEqual(@as(?*anyopaque, &raise_cell_box_a_data), probe.taken_data);
        if (probe.migrated) migrated_runs += 1;
    }
    try testing.expect(migrated_runs > 0);
}

test "raise state: a record follows its process across a core migration" {
    return expectRaiseRecordFollowsMigration();
}

// -- K5: recycle --------------------------------------------------------------

const RaiseRecycleProbe = struct {
    record_address: usize = 0,
    pending_on_entry: bool = true,
    finished: bool = false,
};

fn raiseRecycleAbandoningEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RaiseRecycleProbe = @ptrCast(@alignCast(argument.?));
    probe.record_address = @intFromPtr(contextFromHandle(process).record);
    probe.pending_on_entry = zap_proc_raise_pending();
    // Exit with the raise still pending: the stash a process leaves behind
    // must never reach the next incarnation of its record.
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, null, 0);
    probe.finished = true;
}

fn expectRecycledRecordStartsEmpty() !void {
    // One seeded core: the second spawn takes the record the first one
    // recycled into that core's cache.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x0101_0005, 1));
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var first_probe = RaiseRecycleProbe{};
    try testing.expect(zap_proc_spawn(raiseRecycleAbandoningEntry, &first_probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    var second_probe = RaiseRecycleProbe{};
    try testing.expect(zap_proc_spawn(raiseRecycleAbandoningEntry, &second_probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(first_probe.finished and second_probe.finished);
    try testing.expectEqual(first_probe.record_address, second_probe.record_address);
    try testing.expect(!first_probe.pending_on_entry);
    try testing.expect(!second_probe.pending_on_entry);
}

test "raise state: a recycled PCB starts with an empty record" {
    return expectRecycledRecordStartsEmpty();
}

// -- the blocking-phase publication (P0-01 CP2 `currentRaiseRecord`) ---------

const BlockingRaiseProbe = struct {
    ran_off_core: bool = false,
    pending_inside_blocking: bool = false,
    taken_inside_blocking: ?*anyopaque = null,
    rescued_inside_blocking: ?*anyopaque = null,
    pending_after_blocking: bool = true,
    finished: bool = false,
};

/// The blocking operation: runs on a blocking pool thread, where no core is
/// running the process, yet its raise record must still resolve.
fn blockingRaiseOperation(argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const probe: *BlockingRaiseProbe = @ptrCast(@alignCast(argument.?));
    probe.ran_off_core = concurrency.Scheduler.currentThreadScheduler() == null;
    // The raise stashed on the core before the offload is this record's.
    probe.pending_inside_blocking = zap_proc_raise_pending();
    probe.taken_inside_blocking = zap_proc_raise_take().data_ptr;
    // A raise rescued entirely inside the blocking operation uses it too.
    zap_proc_raise_stash(&raise_cell_box_b_data, &raise_cell_box_b_vtable, null, 0);
    probe.rescued_inside_blocking = zap_proc_raise_take().data_ptr;
    return null;
}

fn blockingRaiseEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlockingRaiseProbe = @ptrCast(@alignCast(argument.?));
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, null, 0);
    _ = zap_proc_blocking(process, blockingRaiseOperation, probe);
    probe.pending_after_blocking = zap_proc_raise_pending();
    probe.finished = true;
}

test "raise state: a blocking operation resolves its process's record on the pool thread" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = BlockingRaiseProbe{};
    try testing.expect(zap_proc_spawn(blockingRaiseEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expect(probe.ran_off_core);
    try testing.expect(probe.pending_inside_blocking);
    try testing.expectEqual(@as(?*anyopaque, &raise_cell_box_a_data), probe.taken_inside_blocking);
    try testing.expectEqual(@as(?*anyopaque, &raise_cell_box_b_data), probe.rescued_inside_blocking);
    // The take on the pool thread emptied the process's own record.
    try testing.expect(!probe.pending_after_blocking);
}

// -- R2 (kernel half): the origin trace buffer --------------------------------

const RaiseTraceProbe = struct {
    outstanding_after_stash: usize = 0,
    trace_length: usize = 0,
    trace_matches: bool = false,
    outstanding_after_take: usize = std.math.maxInt(usize),
    finished: bool = false,
};

const raise_cell_trace = [_]usize{ 0x1111, 0x2222, 0x3333 };

fn raiseTraceTakingEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    const probe: *RaiseTraceProbe = @ptrCast(@alignCast(argument.?));
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, &raise_cell_trace, raise_cell_trace.len);
    probe.outstanding_after_stash = runtime_state.raise_trace_pool.outstandingCount();
    var trace_addresses: ?[*]const usize = null;
    probe.trace_length = zap_proc_raise_trace(&trace_addresses);
    probe.trace_matches = trace_addresses != null and probe.trace_length == raise_cell_trace.len and
        std.mem.eql(usize, trace_addresses.?[0..probe.trace_length], &raise_cell_trace);
    _ = zap_proc_raise_take();
    probe.outstanding_after_take = runtime_state.raise_trace_pool.outstandingCount();
    probe.finished = true;
}

fn raiseTraceAbandoningEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    const probe: *RaiseTraceProbe = @ptrCast(@alignCast(argument.?));
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, &raise_cell_trace, raise_cell_trace.len);
    probe.outstanding_after_stash = runtime_state.raise_trace_pool.outstandingCount();
    probe.finished = true;
}

fn expectRaiseTraceReleasedAtTakeAndTeardown() !void {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var taking_probe = RaiseTraceProbe{};
    try testing.expect(zap_proc_spawn(raiseTraceTakingEntry, &taking_probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expect(taking_probe.finished);
    try testing.expectEqual(@as(usize, 1), taking_probe.outstanding_after_stash);
    try testing.expect(taking_probe.trace_matches);
    try testing.expectEqual(@as(usize, 0), taking_probe.outstanding_after_take);

    var abandoning_probe = RaiseTraceProbe{};
    try testing.expect(zap_proc_spawn(raiseTraceAbandoningEntry, &abandoning_probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expect(abandoning_probe.finished);
    try testing.expectEqual(@as(usize, 1), abandoning_probe.outstanding_after_stash);
    // Teardown returned the abandoned record's trace buffer.
    try testing.expectEqual(@as(usize, 0), runtime_state.raise_trace_pool.outstandingCount());
}

test "raise transport: the origin trace is released at take and at teardown" {
    return expectRaiseTraceReleasedAtTakeAndTeardown();
}

// -- the trace pool at the edges: an empty capture and exhaustion -------------

const RaiseTraceEdgeProbe = struct {
    outstanding_after_empty_stash: usize = std.math.maxInt(usize),
    unavailable_after_empty_stash: bool = true,
    held_buffer_count: usize = 0,
    unavailable_while_pending: bool = false,
    trace_length_while_pending: usize = std.math.maxInt(usize),
    unavailable_after_take: bool = true,
    finished: bool = false,
};

fn raiseTraceEdgeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    const probe: *RaiseTraceEdgeProbe = @ptrCast(@alignCast(argument.?));
    const pool = &runtime_state.raise_trace_pool;

    // A raise whose capture recorded no frames needs no pooled buffer, and its
    // trace is absent rather than unavailable.
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, &raise_cell_trace, 0);
    probe.outstanding_after_empty_stash = pool.outstandingCount();
    probe.unavailable_after_empty_stash = zap_proc_raise_trace_unavailable();
    _ = zap_proc_raise_take();

    // Fault injection: hold every buffer the bounded pool can hand out, so the
    // next stash finds it exhausted.
    var held_buffers: [process_module.RaiseTracePool.default_capacity]*process_module.RaiseTraceBuffer = undefined;
    while (probe.held_buffer_count < held_buffers.len) {
        held_buffers[probe.held_buffer_count] = pool.acquireWith(&.{}) orelse break;
        probe.held_buffer_count += 1;
    }
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, &raise_cell_trace, raise_cell_trace.len);
    probe.unavailable_while_pending = zap_proc_raise_trace_unavailable();
    var trace_addresses: ?[*]const usize = null;
    probe.trace_length_while_pending = zap_proc_raise_trace(&trace_addresses);
    _ = zap_proc_raise_take();
    probe.unavailable_after_take = zap_proc_raise_trace_unavailable();
    for (held_buffers[0..probe.held_buffer_count]) |buffer| pool.release(buffer);
    probe.finished = true;
}

test "raise transport: an empty capture takes no trace buffer; an exhausted pool marks the trace unavailable" {
    // One seeded core: the fault injection holds the shared pool's buffers.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x0101_0009, 1));
    defer zap_proc_runtime_deinit();
    bindTestManager();

    var probe = RaiseTraceEdgeProbe{};
    try testing.expect(zap_proc_spawn(raiseTraceEdgeEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expectEqual(@as(usize, 0), probe.outstanding_after_empty_stash);
    try testing.expect(!probe.unavailable_after_empty_stash);
    try testing.expectEqual(process_module.RaiseTracePool.default_capacity, probe.held_buffer_count);
    try testing.expect(probe.unavailable_while_pending);
    try testing.expectEqual(@as(usize, 0), probe.trace_length_while_pending);
    try testing.expect(!probe.unavailable_after_take);
    try testing.expectEqual(@as(usize, 0), runtime_state.raise_trace_pool.outstandingCount());
}

// -- K6: envelope custody (ABI §10.7 duty) ------------------------------------

/// How a K6 receiver ends while it still holds a popped envelope.
const HeldEnvelopeExit = enum { self_exit, killed, faulted };

const HeldEnvelopeProbe = struct {
    receiver_pid_bits: u64 = 0,
    killer_pid_bits: u64 = 0,
    exit_shape: HeldEnvelopeExit = .self_exit,
    send_status: i32 = std.math.minInt(i32),
    holding: bool = false,
};

/// The reason term a K6/K7 cell faults with.
const raise_cell_fault_reason_term: u64 = 0xFA17;

/// Pop one envelope and end the process WITHOUT freeing it: the shape of a
/// receive whose decode is abandoned by a fault, an exit or a kill observed at
/// a walker safepoint. The envelope has left the mailbox, so only the PCB's
/// custody slot can reclaim it.
fn heldEnvelopeReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HeldEnvelopeProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.holding = true;
    switch (probe.exit_shape) {
        .self_exit => zap_proc_exit(process),
        .faulted => zap_proc_fault_exit(process, raise_cell_fault_reason_term),
        .killed => {
            const holding: []const u8 = "holding";
            std.debug.assert(zap_proc_send(process, probe.killer_pid_bits, holding.ptr, holding.len) == ZapProcStatus.ok);
            // Park again; only the kill ends this process.
            _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
            unreachable;
        },
    }
}

fn heldEnvelopeFlightSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HeldEnvelopeProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send_flight(
        process,
        probe.receiver_pid_bits,
        &moved_payload_storage,
        moved_payload_storage.len,
        countingMovedReclaim,
    );
}

fn heldEnvelopeKillerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HeldEnvelopeProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    _ = zap_proc_kill(process, probe.receiver_pid_bits);
}

fn runHeldFlightEnvelope(exit_shape: HeldEnvelopeExit) !HeldEnvelopeProbe {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);
    moved_reclaim_invocations = 0;

    var probe = HeldEnvelopeProbe{ .exit_shape = exit_shape };
    probe.receiver_pid_bits = zap_proc_spawn(heldEnvelopeReceiverEntry, &probe);
    try testing.expect(probe.receiver_pid_bits != concurrency.Pid.invalid.toBits());
    if (exit_shape == .killed) {
        probe.killer_pid_bits = zap_proc_spawn(heldEnvelopeKillerEntry, &probe);
        try testing.expect(probe.killer_pid_bits != concurrency.Pid.invalid.toBits());
    }
    try testing.expect(zap_proc_spawn(heldEnvelopeFlightSenderEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    return probe;
}

test "teardown: an envelope held mid-decode is reclaimed when the process exits (flight hook)" {
    const probe = try runHeldFlightEnvelope(.self_exit);
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.holding);
    try testing.expectEqual(@as(usize, 1), moved_reclaim_invocations);
}

test "teardown: an envelope held mid-decode is reclaimed when the process is killed (flight hook)" {
    const probe = try runHeldFlightEnvelope(.killed);
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.holding);
    try testing.expectEqual(@as(usize, 1), moved_reclaim_invocations);
}

fn expectHeldFlightReclaimedOnFault() !void {
    const probe = try runHeldFlightEnvelope(.faulted);
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.holding);
    try testing.expectEqual(@as(usize, 1), moved_reclaim_invocations);
}

test "teardown: an envelope held mid-decode is reclaimed when the process faults (flight hook)" {
    return expectHeldFlightReclaimedOnFault();
}

/// K6 copied variant: the held envelope carries a COPIED payload, whose ledger
/// block the teardown frees through the payload seam, not the deinit sweep.
fn heldEnvelopeCopiedSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HeldEnvelopeProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send(process, probe.receiver_pid_bits, &retention_payload_bytes, retention_payload_length);
}

fn expectHeldCopiedEnvelopeFreed(exit_shape: HeldEnvelopeExit) !void {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    var probe = HeldEnvelopeProbe{ .exit_shape = exit_shape };
    probe.receiver_pid_bits = zap_proc_spawn(heldEnvelopeReceiverEntry, &probe);
    try testing.expect(probe.receiver_pid_bits != concurrency.Pid.invalid.toBits());
    if (exit_shape == .killed) {
        probe.killer_pid_bits = zap_proc_spawn(heldEnvelopeKillerEntry, &probe);
        try testing.expect(probe.killer_pid_bits != concurrency.Pid.invalid.toBits());
    }
    try testing.expect(zap_proc_spawn(heldEnvelopeCopiedSenderEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.holding);
    // Before deinit: the held payload's block went back with the envelope.
    try testing.expectEqual(@as(usize, 0), payloadLedgerLiveBlockCount());
}

test "teardown: an envelope held mid-decode is reclaimed when the process exits (copied payload)" {
    try expectHeldCopiedEnvelopeFreed(.self_exit);
}

test "teardown: an envelope held mid-decode is reclaimed when the process is killed (copied payload)" {
    try expectHeldCopiedEnvelopeFreed(.killed);
}

test "teardown: an envelope held mid-decode is reclaimed when the process faults (copied payload)" {
    try expectHeldCopiedEnvelopeFreed(.faulted);
}

/// K6 region variant: the held envelope carries a REGION, so the reclaim runs
/// through the kernel-stamped witness (the detaching manager), never a hook.
fn heldRegionReceiverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.receiver_finished = true;
    zap_proc_exit(process);
}

fn heldRegionSenderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RelocationSendProbe = @ptrCast(@alignCast(argument.?));
    probe.send_status = zap_proc_send_region(
        process,
        probe.receiver_pid_bits,
        &relocation_payload_storage,
        relocation_payload_storage.len,
    );
}

test "teardown: an envelope held mid-decode is reclaimed when the process exits (region witness)" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    resetRelocationCounters();

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(1, @ptrCast(&RelocationCoreDomainA.core)));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_register_manager(2, @ptrCast(&RelocationCoreDomainAPrime.core)));
    var probe = RelocationSendProbe{};
    probe.receiver_pid_bits = zap_proc_spawn_at(heldRegionReceiverEntry, &probe, 2);
    try testing.expect(probe.receiver_pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expect(zap_proc_spawn_at(heldRegionSenderEntry, &probe, 1) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expect(probe.receiver_finished);
    try testing.expectEqual(@as(usize, 1), RelocationCoreDomainA.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), RelocationCoreDomainAPrime.free_detached_region_count.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), relocation_caller_hook_count.load(.monotonic));
}

// -- K6 ordering (P0-01 CP2 critic B1): reclaimed before DOWN -----------------
//
// A monitor that observes `DOWN` must observe a fully dead process: every
// reference the process held is already released, the held envelope included.
// Otherwise a monitor woken on another core reads `Blob.live_count()` (or any
// reclaim-observable state) before the dying core has reclaimed the envelope.

/// The monitor's mailbox, published so the flight reclaim hook (which runs on
/// the dying process's core) can tell whether `DOWN` was already queued.
var held_reclaim_order_monitor_mailbox: ?*mailbox_module.Mailbox = null;
/// Flight reclaims observed by `orderingFlightReclaim`.
var held_reclaim_order_reclaim_count: std.atomic.Value(usize) = .init(0);
/// Whether a reclaim ran after `DOWN` reached the monitor's mailbox.
var held_reclaim_order_down_preceded_reclaim: std.atomic.Value(bool) = .init(false);

fn orderingFlightReclaim(payload_pointer: [*]const u8) callconv(.c) void {
    _ = payload_pointer;
    if (held_reclaim_order_monitor_mailbox) |monitor_mailbox| {
        if (monitor_mailbox.depth() != 0) held_reclaim_order_down_preceded_reclaim.store(true, .release);
    }
    _ = held_reclaim_order_reclaim_count.fetchAdd(1, .acq_rel);
}

const HeldReclaimOrderProbe = struct {
    exit_shape: HeldEnvelopeExit,
    send_status: i32 = std.math.minInt(i32),
    down_kind: i64 = -1,
    reclaim_count_at_down: usize = std.math.maxInt(usize),
    finished: bool = false,
};

/// Pop the flight and end while still holding it (`self_exit` or `faulted`).
fn heldReclaimOrderVictimEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HeldReclaimOrderProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    switch (probe.exit_shape) {
        .self_exit => zap_proc_exit(process),
        .faulted => zap_proc_fault_exit(process, raise_cell_fault_reason_term),
        .killed => unreachable,
    }
}

fn heldReclaimOrderMonitorEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *HeldReclaimOrderProbe = @ptrCast(@alignCast(argument.?));
    held_reclaim_order_monitor_mailbox = &contextFromHandle(process).record.pcb.mailbox;
    var monitor_ref: u64 = 0;
    const victim_bits = zap_proc_spawn_monitor(heldReclaimOrderVictimEntry, probe, &monitor_ref);
    probe.send_status = zap_proc_send_flight(
        process,
        victim_bits,
        &moved_payload_storage,
        moved_payload_storage.len,
        orderingFlightReclaim,
    );
    _ = zap_proc_await_signal(process);
    probe.reclaim_count_at_down = held_reclaim_order_reclaim_count.load(.acquire);
    probe.down_kind = zap_proc_last_signal_kind(process);
    held_reclaim_order_monitor_mailbox = null;
    probe.finished = true;
}

fn expectHeldEnvelopeReclaimedBeforeDown(exit_shape: HeldEnvelopeExit) !void {
    // The production pool on two real cores: the monitor and the dying process
    // may run on different threads, which is where the ordering is observable.
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitProductionForTest(.{ .scheduler_count = 2 }));
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);
    held_reclaim_order_reclaim_count.store(0, .monotonic);
    held_reclaim_order_down_preceded_reclaim.store(false, .monotonic);

    var probe = HeldReclaimOrderProbe{ .exit_shape = exit_shape };
    try testing.expect(zap_proc_spawn(heldReclaimOrderMonitorEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expectEqual(ZapProcStatus.ok, probe.send_status);
    try testing.expectEqual(@as(i64, 2), probe.down_kind);
    // The reclaim ran before `DOWN` was queued, so the monitor saw it done.
    try testing.expect(!held_reclaim_order_down_preceded_reclaim.load(.acquire));
    try testing.expectEqual(@as(usize, 1), probe.reclaim_count_at_down);
    try testing.expectEqual(@as(usize, 1), held_reclaim_order_reclaim_count.load(.acquire));
}

test "teardown: a held envelope is reclaimed before DOWN reaches a monitor on another core (exit)" {
    try expectHeldEnvelopeReclaimedBeforeDown(.self_exit);
}

test "teardown: a held envelope is reclaimed before DOWN reaches a monitor on another core (fault)" {
    try expectHeldEnvelopeReclaimedBeforeDown(.faulted);
}

// -- K7: the fault exit (CD-05) -----------------------------------------------

const FaultExitProbe = struct {
    watcher_pid_bits: u64 = 0,
    faulting_pid_bits: u64 = 0,
    sibling_pid_bits: u64 = 0,
    exit_reason: u64 = 0,
    exit_kind: i64 = -1,
    down_reason: u64 = 0,
    down_kind: i64 = -1,
    extra_signal_outcome: i32 = std.math.minInt(i32),
    sibling_reply_len: usize = 0,
    finished: bool = false,
};

fn faultingChildEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    // Wait for the go: the watcher has its link and monitor in place.
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    zap_proc_fault_exit(process, raise_cell_fault_reason_term);
}

fn faultSiblingEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *FaultExitProbe = @ptrCast(@alignCast(argument.?));
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    const pong: []const u8 = "pong";
    std.debug.assert(zap_proc_send(process, probe.watcher_pid_bits, pong.ptr, pong.len) == ZapProcStatus.ok);
}

fn faultWatcherEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *FaultExitProbe = @ptrCast(@alignCast(argument.?));
    probe.watcher_pid_bits = zap_proc_self(process);
    _ = zap_proc_set_trap_exit(process, true);
    probe.faulting_pid_bits = zap_proc_spawn_link(faultingChildEntry, probe);
    _ = zap_proc_monitor(process, probe.faulting_pid_bits);
    probe.sibling_pid_bits = zap_proc_spawn(faultSiblingEntry, probe);
    const go: []const u8 = "go";
    std.debug.assert(zap_proc_send(process, probe.faulting_pid_bits, go.ptr, go.len) == ZapProcStatus.ok);

    // Links propagate before monitors (same sender FIFO): EXIT, then DOWN.
    probe.exit_reason = zap_proc_await_signal(process);
    probe.exit_kind = zap_proc_last_signal_kind(process);
    probe.down_reason = zap_proc_await_signal(process);
    probe.down_kind = zap_proc_last_signal_kind(process);
    // Exactly once each: nothing further arrives.
    probe.extra_signal_outcome = zap_proc_await_signal_timeout(process, 20 * std.time.ns_per_ms);

    // A sibling of the faulted process still runs.
    const ping: []const u8 = "ping";
    std.debug.assert(zap_proc_send(process, probe.sibling_pid_bits, ping.ptr, ping.len) == ZapProcStatus.ok);
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    probe.sibling_reply_len = payload_len;
    zap_proc_envelope_free(process, envelope);
    probe.finished = true;
}

fn expectFaultedProcessExitsAbnormallyAlone() !void {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    var probe = FaultExitProbe{};
    try testing.expect(zap_proc_spawn(faultWatcherEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.finished);
    try testing.expectEqual(raise_cell_fault_reason_term, probe.exit_reason);
    try testing.expectEqual(@as(i64, 1), probe.exit_kind);
    try testing.expectEqual(raise_cell_fault_reason_term, probe.down_reason);
    try testing.expectEqual(@as(i64, 2), probe.down_kind);
    try testing.expectEqual(ZapProcSignalWaitOutcome.timed_out, probe.extra_signal_outcome);
    try testing.expectEqual(@as(usize, 4), probe.sibling_reply_len);
    // The teardown classified the exit as a fault, not a kill.
    try testing.expectEqual(@as(u64, 1), runtime_state.backend.production_pool.statistics().faulted_exit_total);
}

test "teardown: a faulted process exits abnormally; links and monitors fire once; siblings run" {
    return expectFaultedProcessExitsAbnormallyAlone();
}

// -- K8: the root exit category (T8) ------------------------------------------

fn abnormallyExitingLinkedChildEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    zap_proc_exit_reason(process, 1, 0xBAD);
}

/// A non-trapping root linked to a child that exits abnormally: the
/// propagated exit signal kills the root.
fn signalKilledRootEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    _ = zap_proc_spawn_link(abnormallyExitingLinkedChildEntry, null);
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    _ = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    unreachable; // only the propagated exit signal ends the root
}

fn expectAbnormalRootReportsAbnormalCategory() !void {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    zap_proc_set_reason_atoms(0xA1, 0xA2, 0xA3);

    // A root that returns normally reports the normal category.
    const normal_root_bits = zap_proc_spawn(immediateExitEntry, null);
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(normal_root_bits));
    try testing.expectEqual(ZapRootExitCategory.normal, zap_proc_root_exit_category());

    // A root killed by a linked child's abnormal exit reports abnormal.
    const killed_root_bits = zap_proc_spawn(signalKilledRootEntry, null);
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(killed_root_bits));
    try testing.expectEqual(ZapRootExitCategory.abnormal, zap_proc_root_exit_category());
}

test "root: an abnormally ended root yields a non-zero image status" {
    return expectAbnormalRootReportsAbnormalCategory();
}

// ---------------------------------------------------------------------------
// P0-09 — traced-heap admission in the kernel (spec `p0-09-spec.md` §5.1,
// §7.3 K8/K9; user decision Q1).
//
// A traced heap is sound only when every root class has a provider for the
// process's execution context. Process fibers have no execution-stack
// provider until P0-09 CP4 admits the published fiber segment with the
// collector that consumes it, so the kernel refuses every TRACED core: at
// registration (which runs at startup, before user code) and when minting a
// process binding.
// ---------------------------------------------------------------------------

/// A TRACED (`declared_caps` Axis A = `0b10`) core at core ABI 1.0, reusing
/// `TestManagerCore`'s factory thunks so `init_total` observes every heap the
/// kernel would create for it.
const p009_traced_core = ZapMemoryManagerCoreV1{
    .abi_major = 1,
    .abi_minor = 0,
    .size = @sizeOf(ZapMemoryManagerCoreV1),
    .declared_caps = 0x4,
    .init = TestManagerCore.initThunk,
    .deinit = TestManagerCore.deinitThunk,
    .allocate = TestManagerCore.allocateThunk,
    .deallocate = TestManagerCore.deallocateThunk,
    .get_capability_desc = TestManagerCore.nullCapabilityLookup,
};

test "P0-09 admission: a TRACED core never gets a heap and its registration fails while process fibers have no execution-stack provider" {
    const refused_status = ZapProcStatus.manager_root_classes_missing;
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    TestManagerCore.resetAccounting();

    // Registration runs at startup, before user code: a refused slot stops the
    // image there. Slot 0 (the manifest default) and a per-spawn slot alike.
    try testing.expectEqual(refused_status, zap_proc_bind_manager(@ptrCast(&p009_traced_core)));
    try testing.expectEqual(refused_status, zap_proc_register_manager(1, @ptrCast(&p009_traced_core)));

    // Neither slot holds the core, so a spawn under it fails without a heap.
    try testing.expectEqual(concurrency.Pid.invalid.toBits(), zap_proc_spawn_at(smokeReceiverEntry, null, 0));
    try testing.expectEqual(concurrency.Pid.invalid.toBits(), zap_proc_spawn_at(smokeReceiverEntry, null, 1));

    // The single binding mint point refuses the core too, before `init`.
    try testing.expect(createProcessBinding(&p009_traced_core) == null);
    try testing.expectEqual(@as(usize, 0), TestManagerCore.init_total.load(.monotonic));
}

test "P0-09 admission: the kernel's class set for process_fibers equals the canonical table" {
    const admission = traced_root_admission;
    // The kernel is built only for its supported targets (aarch64/x86_64 on
    // darwin/linux). There the canonical `process_fibers` row provides the
    // registers (the manager's spill), the image globals and the runtime
    // roots, and no execution stack until CP4 admits the fiber segment.
    const classes = admission.processFiberRootSupport(builtin.target.cpu.arch, builtin.target.os.tag, builtin.target.abi);
    try testing.expect(!classes.contains(.execution_stack));
    try testing.expect(classes.contains(.registers));
    try testing.expect(classes.contains(.image_globals));
    try testing.expect(classes.contains(.runtime_roots));
    try testing.expect(!admission.tracedHeapAdmittedForProcessFibers(builtin.target.cpu.arch, builtin.target.os.tag, builtin.target.abi));
}

// ---------------------------------------------------------------------------
// P0-09 — execution-context publication (spec `p0-09-spec.md` §5.3, §7.3
// K1, K4, K5). A collector bounds its stack scan by the exact segment of the
// stack its execution context runs on, so every context publishes that
// segment in `process.zig`'s `current_execution`: a core quantum the running
// fiber's usable stack, a foreign thread nothing.
// ---------------------------------------------------------------------------

/// What a probe observed of `current_execution` on some thread.
const ExecutionObservation = struct {
    kind_is_core_quantum: bool = false,
    kind_is_none: bool = false,
    segment_low: usize = 0,
    segment_high: usize = 0,
    stack_pointer: usize = 0,
    binding: ?*anyopaque = null,
    kind_is_blocking_phase: bool = false,
    kind_is_driver: bool = false,
    process: ?*anyopaque = null,
    /// The allocation hot path's TLS read, which must equal `binding`.
    active_arc_context: ?*anyopaque = null,
    thread_id: std.Thread.Id = 0,
};

fn observeCurrentExecution(observation: *ExecutionObservation) void {
    var stack_marker: usize = 0;
    observation.stack_pointer = @intFromPtr(&stack_marker);
    std.mem.doNotOptimizeAway(&stack_marker);
    observation.thread_id = std.Thread.getCurrentId();
    observation.active_arc_context = process_module.zap_proc_active_arc_context;
    const execution = process_module.current_execution;
    observation.kind_is_core_quantum = execution.kind == .core_quantum;
    observation.kind_is_none = execution.kind == .none;
    observation.kind_is_blocking_phase = execution.kind == .blocking_phase;
    observation.kind_is_driver = execution.kind == .driver;
    observation.segment_low = execution.segment.low;
    observation.segment_high = execution.segment.high;
    observation.binding = execution.binding;
    observation.process = execution.process;
}

const CoreQuantumExecutionProbe = struct {
    during_quantum: ExecutionObservation = .{},
    fiber_low: usize = 0,
    fiber_high: usize = 0,
};

fn coreQuantumExecutionProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *CoreQuantumExecutionProbe = @ptrCast(@alignCast(argument.?));
    const pcb = contextFromHandle(process).record.pcb;
    probe.fiber_low = @intFromPtr(pcb.fiber.stack.usable().ptr);
    probe.fiber_high = pcb.fiber.stack.top();
    observeCurrentExecution(&probe.during_quantum);
}

test "P0-09 execution: a core quantum publishes the running fiber's exact usable segment" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    var probe = CoreQuantumExecutionProbe{};
    const pid_bits = zap_proc_spawn(coreQuantumExecutionProbeEntry, &probe);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(pid_bits));

    const observed = probe.during_quantum;
    try testing.expect(observed.kind_is_core_quantum);
    // The segment is exactly the fiber's usable stack, and it holds the SP.
    try testing.expectEqual(probe.fiber_low, observed.segment_low);
    try testing.expectEqual(probe.fiber_high, observed.segment_high);
    try testing.expect(observed.segment_low <= observed.stack_pointer and observed.stack_pointer < observed.segment_high);
    // The binding is the process's own heap, the one the allocation hot path reads.
    try testing.expect(observed.binding != null);
}

const ForeignThreadExecutionProbe = struct {
    observation: ExecutionObservation = .{},
    /// What `zap_proc_execution_roots` answered on the foreign thread.
    roots_answer: u32 = root_provider_abi.execution_roots_resolved,

    fn run(probe: *ForeignThreadExecutionProbe) void {
        observeCurrentExecution(&probe.observation);
        var heap_marker: u8 = 0;
        var roots = p009UsedRootSet();
        probe.roots_answer = zap_proc_execution_roots(&heap_marker, &roots);
    }
};

test "P0-09 execution: a foreign thread has no execution context" {
    var probe = ForeignThreadExecutionProbe{};
    const thread = try std.Thread.spawn(.{}, ForeignThreadExecutionProbe.run, .{&probe});
    thread.join();
    try testing.expect(probe.observation.kind_is_none);
    try testing.expect(probe.observation.binding == null);
    // The provider half: a thread that executes no context owns no heap, so
    // the kernel answers the refusal the provider then raises.
    try testing.expectEqual(@intFromEnum(root_provider_abi.ZapRootRefusal.foreign_execution_context), probe.roots_answer);
}

const RestoredExecutionProbe = struct {
    first_quantum: ExecutionObservation = .{},
    second_quantum: ExecutionObservation = .{},
};

/// Sends one message to the parent whose pid bits are its argument.
fn restoredExecutionWakerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const parent_pid_bits: u64 = @intFromPtr(argument.?);
    const wake: []const u8 = "wake";
    std.debug.assert(zap_proc_send(process, parent_pid_bits, wake.ptr, wake.len) == ZapProcStatus.ok);
}

fn restoredExecutionProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RestoredExecutionProbe = @ptrCast(@alignCast(argument.?));
    observeCurrentExecution(&probe.first_quantum);
    // End the quantum: park on an empty mailbox until a child wakes us, so
    // the core runs the child and resumes this process in a new quantum.
    const self_pid_bits = zap_proc_self(process);
    std.debug.assert(zap_proc_spawn(restoredExecutionWakerEntry, @ptrFromInt(self_pid_bits)) != concurrency.Pid.invalid.toBits());
    var payload_pointer: ?[*]const u8 = null;
    var payload_len: usize = 0;
    const envelope = zap_proc_receive_park(process, &payload_pointer, &payload_len);
    zap_proc_envelope_free(process, envelope);
    observeCurrentExecution(&probe.second_quantum);
}

test "P0-09 execution: the previous context is restored after a quantum and a park" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    var outside_before = ExecutionObservation{};
    observeCurrentExecution(&outside_before);
    var probe = RestoredExecutionProbe{};
    const pid_bits = zap_proc_spawn(restoredExecutionProbeEntry, &probe);
    try testing.expect(pid_bits != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_exit(pid_bits));
    var outside_after = ExecutionObservation{};
    observeCurrentExecution(&outside_after);

    // Each quantum of the process publishes the same fiber segment ...
    try testing.expect(probe.first_quantum.kind_is_core_quantum and probe.second_quantum.kind_is_core_quantum);
    try testing.expectEqual(probe.first_quantum.segment_low, probe.second_quantum.segment_low);
    try testing.expectEqual(probe.first_quantum.segment_high, probe.second_quantum.segment_high);
    // ... and the thread that ran the quanta has its own context back.
    try testing.expectEqual(outside_before.kind_is_none, outside_after.kind_is_none);
    try testing.expectEqual(outside_before.kind_is_core_quantum, outside_after.kind_is_core_quantum);
    try testing.expectEqual(outside_before.segment_low, outside_after.segment_low);
    try testing.expectEqual(outside_before.segment_high, outside_after.segment_high);
    try testing.expectEqual(outside_before.binding, outside_after.binding);
}

// K5, the migration half: a migration changes the core, never the segment.
// A process another core steals publishes the same context there, and no
// quantum on either core sees a context left over from another process. The
// seeded M:N simulator (`deterministic_mn.zig`) runs its cores on one OS
// thread, so this cell pins the per-quantum publication across a core
// change; the next cell moves a process between two threads.

const MigratedExecutionProbe = struct {
    before_migration: ExecutionObservation = .{},
    after_migration: ExecutionObservation = .{},
    pcb: ?*anyopaque = null,
    migrated: bool = false,
    finished: bool = false,
};

/// Set when a busy peer's quantum observes a context that is not its own.
var migrated_execution_peer_saw_foreign_context = std.atomic.Value(bool).init(false);

/// Whether `observation` is a core quantum of `pcb` owning its own heap, as
/// the allocation hot path reads it too.
fn observedOwnCoreQuantum(observation: ExecutionObservation, pcb: *const process_module.ProcessControlBlock) bool {
    return observation.kind_is_core_quantum and
        observation.process == @as(?*anyopaque, @constCast(pcb)) and
        observation.binding == pcb.manager.manager_state and
        observation.active_arc_context == observation.binding;
}

fn migratedExecutionProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *MigratedExecutionProbe = @ptrCast(@alignCast(argument.?));
    const pcb = &contextFromHandle(process).record.pcb;
    probe.pcb = pcb;
    observeCurrentExecution(&probe.before_migration);
    const starting_core = concurrency.Scheduler.currentThreadScheduler();
    var yields: usize = 0;
    while (yields < raise_migration_yield_limit) : (yields += 1) {
        zap_proc_safepoint_slow();
        if (concurrency.Scheduler.currentThreadScheduler() != starting_core) {
            probe.migrated = true;
            break;
        }
    }
    observeCurrentExecution(&probe.after_migration);
    probe.finished = true;
}

fn migratedExecutionBusyPeerEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = argument;
    const pcb = &contextFromHandle(process).record.pcb;
    var yields: usize = 0;
    while (yields < raise_migration_yield_limit) : (yields += 1) {
        zap_proc_safepoint_slow();
        var observation = ExecutionObservation{};
        observeCurrentExecution(&observation);
        if (!observedOwnCoreQuantum(observation, pcb)) migrated_execution_peer_saw_foreign_context.store(true, .monotonic);
    }
}

test "P0-09 execution: after a migration every core publishes the running process's context, never a stale one" {
    // A seed sweep on two seeded cores, as the raise-record migration cell
    // does: at least one run must actually migrate the probe to the other
    // core, otherwise the cell proves nothing about migration.
    var migrated_runs: usize = 0;
    var seed: u64 = 1;
    while (seed <= 16) : (seed += 1) {
        try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x0909_0005_0000 + seed, 2));
        defer zap_proc_runtime_deinit();
        bindTestManager();
        migrated_execution_peer_saw_foreign_context.store(false, .monotonic);

        var probe = MigratedExecutionProbe{};
        try testing.expect(zap_proc_spawn(migratedExecutionProbeEntry, &probe) != concurrency.Pid.invalid.toBits());
        var peer_index: usize = 0;
        while (peer_index < raise_migration_busy_peer_count) : (peer_index += 1) {
            try testing.expect(zap_proc_spawn(migratedExecutionBusyPeerEntry, null) != concurrency.Pid.invalid.toBits());
        }
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

        try testing.expect(probe.finished);
        try testing.expect(!migrated_execution_peer_saw_foreign_context.load(.monotonic));
        const pcb: *const process_module.ProcessControlBlock = @ptrCast(@alignCast(probe.pcb.?));
        try testing.expect(observedOwnCoreQuantum(probe.before_migration, pcb));
        try testing.expect(observedOwnCoreQuantum(probe.after_migration, pcb));
        // The same segment on whichever core runs the process, holding its SP.
        const after = probe.after_migration;
        try testing.expectEqual(probe.before_migration.segment_low, after.segment_low);
        try testing.expectEqual(probe.before_migration.segment_high, after.segment_high);
        try testing.expect(after.segment_low <= after.stack_pointer and after.stack_pointer < after.segment_high);
        if (probe.migrated) migrated_runs += 1;
    }
    try testing.expect(migrated_runs > 0);
}

// K5 on the production pool, where each core is an OS thread of its own. The
// execution context is a thread-local, so after a move only the new thread's
// instance is right. The mover reads it directly before and after the switch,
// in one function. A pointer kept across the switch, or a compiler which
// computes the address of a thread-local only once (#445), leads the second
// read to the first thread's instance, and that one names the holder by then.

const ThreadMoveProbe = struct {
    /// When the mover and the holders stop trying (`abiNowMillis`).
    give_up_at_millis: i64,
    /// The thread the mover runs on until it moves; 0 until it runs.
    first_thread: std.atomic.Value(usize) = .init(0),
    /// Set by the mover after its last read.
    mover_done: std.atomic.Value(bool) = .init(false),
    /// Set by a holder that found another process's context published on the
    /// thread it runs on.
    holder_saw_foreign_context: std.atomic.Value(bool) = .init(false),
    second_thread: usize = 0,
    pcb: ?*process_module.ProcessControlBlock = null,
    binding: ?*anyopaque = null,
    fiber: root_provider_abi.ZapRootRangeV1 = .empty,
    before_move: process_module.ExecutionContext = .none,
    after_move: process_module.ExecutionContext = .none,
    active_arc_context_after_move: ?*anyopaque = null,
    roots_after_move: ExecutionRootsObservation = .{},
    raise_taken_after_move: ?*anyopaque = null,

    fn expectOwnQuantum(probe: *const ThreadMoveProbe, execution: process_module.ExecutionContext) !void {
        try testing.expectEqual(process_module.ExecutionKind.core_quantum, execution.kind);
        try testing.expectEqual(probe.pcb, execution.process);
        try testing.expectEqual(probe.binding, execution.binding);
        try testing.expectEqual(probe.fiber, execution.segment);
    }
};

/// The calling OS thread, asked of libc each time: the thread id which std
/// keeps is itself a thread-local.
fn currentOsThread() usize {
    return @intFromPtr(std.c.pthread_self());
}

/// Keeps the mover's first thread busy until the mover has moved, so that only
/// the other thread can resume the mover. A holder which the other thread took
/// returns at once and leaves that thread free.
fn threadHolderEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ThreadMoveProbe = @ptrCast(@alignCast(argument.?));
    if (currentOsThread() != probe.first_thread.load(.acquire)) return;
    while (!probe.mover_done.load(.acquire) and abiNowMillis() < probe.give_up_at_millis) {
        abiSleepNanoseconds(50 * std.time.ns_per_us);
    }
    if (process_module.current_execution.process != &contextFromHandle(process).record.pcb) {
        probe.holder_saw_foreign_context.store(true, .release);
    }
}

fn threadMoverEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ThreadMoveProbe = @ptrCast(@alignCast(argument.?));
    const context = contextFromHandle(process);
    const pcb = &context.record.pcb;
    probe.pcb = pcb;
    probe.binding = pcb.manager.manager_state;
    probe.fiber = .{ .low = @intFromPtr(pcb.fiber.stack.usable().ptr), .high = pcb.fiber.stack.top() };
    const first_thread = currentOsThread();
    probe.first_thread.store(first_thread, .release);
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, null, 0);

    while (currentOsThread() == first_thread and abiNowMillis() < probe.give_up_at_millis) {
        std.debug.assert(zap_proc_spawn(threadHolderEntry, probe) != concurrency.Pid.invalid.toBits());
        probe.before_move = process_module.current_execution;
        context.yieldNow();
        probe.after_move = process_module.current_execution;
        probe.active_arc_context_after_move = process_module.zap_proc_active_arc_context;
    }

    observeExecutionRoots(&probe.roots_after_move, p009OwnHeap(process));
    probe.raise_taken_after_move = zap_proc_raise_take().data_ptr;
    probe.second_thread = currentOsThread();
    probe.mover_done.store(true, .release);
}

test "P0-09 execution: a process that moved to another thread reads that thread's context" {
    try testing.expectEqual(ZapProcStatus.ok, runtimeInitProductionForTest(.{ .scheduler_count = 2 }));
    defer zap_proc_runtime_deinit();
    bindTestManager();
    var probe = ThreadMoveProbe{ .give_up_at_millis = abiNowMillis() + 10_000 };
    try testing.expect(zap_proc_spawn(threadMoverEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    try testing.expect(probe.mover_done.load(.acquire));
    try testing.expect(probe.second_thread != probe.first_thread.load(.acquire));
    try probe.expectOwnQuantum(probe.before_move);
    try probe.expectOwnQuantum(probe.after_move);
    try testing.expectEqual(probe.binding, probe.active_arc_context_after_move);
    // The provider and the raise transport resolve the process on the new thread.
    try expectResolvedOnSegment(probe.roots_after_move, probe.fiber.low, probe.fiber.high);
    try testing.expectEqual(@as(?*anyopaque, &raise_cell_box_a_data), probe.raise_taken_after_move);
    // Meanwhile the first thread published the process it ran.
    try testing.expect(!probe.holder_saw_foreign_context.load(.acquire));
}

// ---------------------------------------------------------------------------
// P0-09 CP3 — the root provider's kernel half (spec `p0-09-spec.md` §5.2,
// §5.3; §7.3 K2, K3, K4's provider half, K6, K7, K10). The runtime installs
// its root provider once (`zap_proc_install_root_provider`); every process
// heap is created with init options carrying it; the driver thread publishes
// its own segment and the bootstrap binding
// (`zap_proc_publish_driver_execution`); and `zap_proc_execution_roots`
// answers a collection's execution stack and runtime roots for the current
// execution context, refusing a context that does not own the heap. K7's
// forced-collection half needs a collector that consumes the provider
// (P0-09 CP4).
// ---------------------------------------------------------------------------

/// A root set that a collector uses again: it still claims every class.
fn p009UsedRootSet() root_provider_abi.ZapRootSetV1 {
    const no_ranges = [0]root_provider_abi.ZapRootRangeV1{};
    return .{
        .size = @sizeOf(root_provider_abi.ZapRootSetV1),
        .provided = std.math.maxInt(u32),
        .execution_stack = .empty,
        .image_globals = &no_ranges,
        .image_global_count = 0,
        .runtime_roots = &no_ranges,
        .runtime_root_count = 0,
    };
}

fn p009TestResolveRoots(manager_context: *anyopaque, roots: *root_provider_abi.ZapRootSetV1) callconv(.c) void {
    _ = manager_context;
    _ = roots;
    @panic("P0-09 test root provider: the kernel never resolves through the provider");
}

fn p009TestRefuse(manager_context: *anyopaque, reason: root_provider_abi.ZapRootRefusal) callconv(.c) noreturn {
    _ = manager_context;
    _ = reason;
    @panic("P0-09 test root provider: no collection runs in these cells");
}

/// A root provider the kernel only stores and forwards.
const p009_test_root_provider = root_provider_abi.ZapRootProviderV1{
    .size = @sizeOf(root_provider_abi.ZapRootProviderV1),
    .version = root_provider_abi.root_provider_version,
    ._reserved = 0,
    .resolve_roots = p009TestResolveRoots,
    .refuse = p009TestRefuse,
};

/// The heap a process's binding owns: the context the collector would ask
/// about.
fn p009OwnHeap(process: *anyopaque) *anyopaque {
    return processBinding(contextFromHandle(process).record.pcb.manager.manager_state).context;
}

/// What a process observed of `zap_proc_execution_roots` for one heap.
const ExecutionRootsObservation = struct {
    answer: u32 = std.math.maxInt(u32),
    roots: root_provider_abi.ZapRootSetV1 = undefined,
};

fn observeExecutionRoots(observation: *ExecutionRootsObservation, manager_context: *anyopaque) void {
    observation.roots = p009UsedRootSet();
    observation.answer = zap_proc_execution_roots(manager_context, &observation.roots);
}

fn expectResolvedOnSegment(observation: ExecutionRootsObservation, segment_low: usize, segment_high: usize) !void {
    try testing.expectEqual(root_provider_abi.execution_roots_resolved, observation.answer);
    // Exactly the two classes that the kernel provides: none that the runtime
    // or the manager provides, and none that was in the set before.
    try testing.expectEqual(
        root_provider_abi.rootClassBit(.execution_stack) | root_provider_abi.rootClassBit(.runtime_roots),
        observation.roots.provided,
    );
    try testing.expectEqual(segment_low, observation.roots.execution_stack.low);
    try testing.expectEqual(segment_high, observation.roots.execution_stack.high);
}

/// A heap no execution context owns.
var p009_foreign_heap_marker: u8 = 0;

// -- K2: a blocking phase -----------------------------------------------------

const BlockingExecutionProbe = struct {
    before_blocking: ExecutionObservation = .{},
    inside_blocking: ExecutionObservation = .{},
    after_blocking: ExecutionObservation = .{},
    inside_off_core: bool = false,
    inside_own_roots: ExecutionRootsObservation = .{},
    inside_foreign_roots: ExecutionRootsObservation = .{},
    own_heap: ?*anyopaque = null,
    pcb: ?*anyopaque = null,
    binding: ?*anyopaque = null,
    fiber_low: usize = 0,
    fiber_high: usize = 0,
    finished: bool = false,
};

fn blockingExecutionOperation(argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const probe: *BlockingExecutionProbe = @ptrCast(@alignCast(argument.?));
    probe.inside_off_core = concurrency.Scheduler.currentThreadScheduler() == null;
    observeCurrentExecution(&probe.inside_blocking);
    observeExecutionRoots(&probe.inside_own_roots, probe.own_heap.?);
    observeExecutionRoots(&probe.inside_foreign_roots, &p009_foreign_heap_marker);
    return null;
}

fn blockingExecutionProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *BlockingExecutionProbe = @ptrCast(@alignCast(argument.?));
    const pcb = &contextFromHandle(process).record.pcb;
    probe.pcb = pcb;
    probe.binding = pcb.manager.manager_state;
    probe.own_heap = p009OwnHeap(process);
    probe.fiber_low = @intFromPtr(pcb.fiber.stack.usable().ptr);
    probe.fiber_high = pcb.fiber.stack.top();
    observeCurrentExecution(&probe.before_blocking);
    _ = zap_proc_blocking(process, blockingExecutionOperation, probe);
    observeCurrentExecution(&probe.after_blocking);
    probe.finished = true;
}

test "P0-09 execution: a blocking phase publishes the offloaded process's fiber segment on the pool thread" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    var probe = BlockingExecutionProbe{};
    try testing.expect(zap_proc_spawn(blockingExecutionProbeEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expect(probe.finished);

    const inside = probe.inside_blocking;
    try testing.expect(probe.inside_off_core);
    try testing.expect(inside.kind_is_blocking_phase);
    // The same fiber segment the core quantum ran on, on the pool thread.
    try testing.expectEqual(probe.fiber_low, inside.segment_low);
    try testing.expectEqual(probe.fiber_high, inside.segment_high);
    try testing.expect(inside.segment_low <= inside.stack_pointer and inside.stack_pointer < inside.segment_high);
    try testing.expectEqual(probe.pcb, inside.process);
    try testing.expectEqual(probe.binding, inside.binding);
    try testing.expectEqual(inside.binding, inside.active_arc_context);
    // The core quanta around the phase run the same process on the same segment.
    try testing.expect(probe.before_blocking.kind_is_core_quantum and probe.after_blocking.kind_is_core_quantum);
    try testing.expectEqual(probe.fiber_low, probe.after_blocking.segment_low);

    try expectResolvedOnSegment(probe.inside_own_roots, probe.fiber_low, probe.fiber_high);
    try testing.expectEqual(@intFromEnum(root_provider_abi.ZapRootRefusal.foreign_execution_context), probe.inside_foreign_roots.answer);
}

// -- K3: the driver thread ----------------------------------------------------

const DriverExecutionProbe = struct {
    bootstrap_heap_marker: u8 = 0,
    bootstrap_binding: ProcessManagerBinding = undefined,
    driver_thread_id: std.Thread.Id = 0,
    segment: root_provider_abi.ZapRootRangeV1 = .empty,
    published: ExecutionObservation = .{},
    after_quanta: ExecutionObservation = .{},
    inside_quantum: ExecutionObservation = .{},
    own_roots: ExecutionRootsObservation = .{},
    foreign_roots: ExecutionRootsObservation = .{},
    failure: ?anyerror = null,

    fn quantumEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
        _ = process;
        const probe: *DriverExecutionProbe = @ptrCast(@alignCast(argument.?));
        observeCurrentExecution(&probe.inside_quantum);
    }

    fn run(probe: *DriverExecutionProbe) void {
        probe.runChecked() catch |err| {
            probe.failure = err;
        };
    }

    fn runChecked(probe: *DriverExecutionProbe) !void {
        // One seeded core, so every quantum runs on this (the driver) thread.
        try testing.expectEqual(ZapProcStatus.ok, runtimeInitSeededForTest(0x0909_0003, 1));
        defer zap_proc_runtime_deinit();
        bindTestManager();
        probe.driver_thread_id = std.Thread.getCurrentId();
        var stack_marker: u8 = 0;
        std.mem.doNotOptimizeAway(&stack_marker);
        const stack_pointer = @intFromPtr(&stack_marker);
        probe.segment = .{ .low = stack_pointer - 64 * 1024, .high = stack_pointer + 4096 };
        probe.bootstrap_binding = .{
            .core = &TestManagerCore.core,
            .context = &probe.bootstrap_heap_marker,
            .arena_reset = null,
            .stats = null,
            .iteration_watermark = .{ .chunk = null, .bump_cursor = 0, .chunk_end = 0, .next_chunk_size = 0 },
            .iteration_watermark_captured = false,
        };
        zap_proc_publish_driver_execution(probe.segment, &probe.bootstrap_binding);
        observeCurrentExecution(&probe.published);
        observeExecutionRoots(&probe.own_roots, &probe.bootstrap_heap_marker);
        observeExecutionRoots(&probe.foreign_roots, &p009_foreign_heap_marker);
        try testing.expect(zap_proc_spawn(quantumEntry, probe) != concurrency.Pid.invalid.toBits());
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
        observeCurrentExecution(&probe.after_quanta);
    }
};

test "P0-09 execution: the driver thread outside a quantum publishes its OS thread segment and the bootstrap binding" {
    var probe = DriverExecutionProbe{};
    const thread = try std.Thread.spawn(.{}, DriverExecutionProbe.run, .{&probe});
    thread.join();
    if (probe.failure) |failure| return failure;

    const published = probe.published;
    try testing.expect(published.kind_is_driver);
    try testing.expectEqual(probe.segment.low, published.segment_low);
    try testing.expectEqual(probe.segment.high, published.segment_high);
    try testing.expectEqual(@as(?*anyopaque, &probe.bootstrap_binding), published.binding);
    try testing.expectEqual(published.binding, published.active_arc_context);
    try testing.expect(published.process == null);
    // The bootstrap heap's roots on the driver: its segment, and no runtime
    // root ranges (no raise record lives outside a process).
    try expectResolvedOnSegment(probe.own_roots, probe.segment.low, probe.segment.high);
    try testing.expectEqual(@as(usize, 0), probe.own_roots.roots.runtime_root_count);
    try testing.expectEqual(@intFromEnum(root_provider_abi.ZapRootRefusal.foreign_execution_context), probe.foreign_roots.answer);
    // A quantum ran on the driver thread, as a core quantum, and the driver's
    // own context came back after it.
    try testing.expect(probe.inside_quantum.kind_is_core_quantum);
    try testing.expectEqual(probe.driver_thread_id, probe.inside_quantum.thread_id);
    try testing.expect(probe.after_quanta.kind_is_driver);
    try testing.expectEqual(published.binding, probe.after_quanta.binding);
    try testing.expectEqual(published.binding, probe.after_quanta.active_arc_context);
    try testing.expectEqual(probe.segment.low, probe.after_quanta.segment_low);
}

const UndiscoveredDriverProbe = struct {
    bootstrap_heap_marker: u8 = 0,
    bootstrap_binding: ProcessManagerBinding = undefined,
    own_roots: ExecutionRootsObservation = .{},

    fn run(probe: *UndiscoveredDriverProbe) void {
        probe.bootstrap_binding = .{
            .core = &TestManagerCore.core,
            .context = &probe.bootstrap_heap_marker,
            .arena_reset = null,
            .stats = null,
            .iteration_watermark = .{ .chunk = null, .bump_cursor = 0, .chunk_end = 0, .next_chunk_size = 0 },
            .iteration_watermark_captured = false,
        };
        zap_proc_publish_driver_execution(.empty, &probe.bootstrap_binding);
        observeExecutionRoots(&probe.own_roots, &probe.bootstrap_heap_marker);
    }
};

test "P0-09 execution: a driver whose stack segment was not discovered provides no execution stack" {
    // The runtime publishes an empty segment when it had no reason to look for
    // one, or did not find it. A collection must then find the class missing.
    var probe = UndiscoveredDriverProbe{};
    const thread = try std.Thread.spawn(.{}, UndiscoveredDriverProbe.run, .{&probe});
    thread.join();
    try testing.expectEqual(root_provider_abi.execution_roots_resolved, probe.own_roots.answer);
    try testing.expectEqual(root_provider_abi.rootClassBit(.runtime_roots), probe.own_roots.roots.provided);
}

// -- K6: ownership ------------------------------------------------------------

const OwnershipRootsProbe = struct {
    own: ExecutionRootsObservation = .{},
    foreign: ExecutionRootsObservation = .{},
    fiber_low: usize = 0,
    fiber_high: usize = 0,
};

fn ownershipRootsProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *OwnershipRootsProbe = @ptrCast(@alignCast(argument.?));
    const pcb = &contextFromHandle(process).record.pcb;
    probe.fiber_low = @intFromPtr(pcb.fiber.stack.usable().ptr);
    probe.fiber_high = pcb.fiber.stack.top();
    observeExecutionRoots(&probe.own, p009OwnHeap(process));
    observeExecutionRoots(&probe.foreign, &p009_foreign_heap_marker);
}

test "P0-09 roots: the provider refuses a manager context the current execution does not own" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    // Two processes: each owns only its own heap.
    var first = OwnershipRootsProbe{};
    var second = OwnershipRootsProbe{};
    try testing.expect(zap_proc_spawn(ownershipRootsProbeEntry, &first) != concurrency.Pid.invalid.toBits());
    try testing.expect(zap_proc_spawn(ownershipRootsProbeEntry, &second) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());

    for ([_]*const OwnershipRootsProbe{ &first, &second }) |probe| {
        try expectResolvedOnSegment(probe.own, probe.fiber_low, probe.fiber_high);
        try testing.expectEqual(@intFromEnum(root_provider_abi.ZapRootRefusal.foreign_execution_context), probe.foreign.answer);
    }
    // Distinct processes, distinct segments.
    try testing.expect(first.fiber_low != second.fiber_low);
}

// -- K7: the raise record is a runtime root -----------------------------------

const RaiseRecordRootProbe = struct {
    roots: ExecutionRootsObservation = .{},
    record_low: usize = 0,
    record_high: usize = 0,
    record_covered: bool = false,
    box_word_found: bool = false,
    taken_data: ?*anyopaque = null,
};

fn raiseRecordRootProbeEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *RaiseRecordRootProbe = @ptrCast(@alignCast(argument.?));
    const pcb = &contextFromHandle(process).record.pcb;
    probe.record_low = @intFromPtr(&pcb.raise_record);
    probe.record_high = probe.record_low + @sizeOf(process_module.RaiseRecord);
    // Between stash and take the box is referenced only from the PCB.
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, null, 0);
    observeExecutionRoots(&probe.roots, p009OwnHeap(process));
    if (probe.roots.answer == root_provider_abi.execution_roots_resolved) {
        const ranges = probe.roots.roots.runtime_roots[0..probe.roots.roots.runtime_root_count];
        for (ranges) |range| {
            if (range.low <= probe.record_low and probe.record_high <= range.high) probe.record_covered = true;
            // A conservative scan of the range reads the box's data pointer.
            var word_address = std.mem.alignForward(usize, range.low, @alignOf(usize));
            while (word_address + @sizeOf(usize) <= range.high) : (word_address += @sizeOf(usize)) {
                const word = @as(*const usize, @ptrFromInt(word_address)).*;
                if (word == @intFromPtr(&raise_cell_box_a_data)) probe.box_word_found = true;
            }
        }
    }
    probe.taken_data = zap_proc_raise_take().data_ptr;
}

test "P0-09 roots: a process's runtime root ranges cover its raise record" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    var probe = RaiseRecordRootProbe{};
    try testing.expect(zap_proc_spawn(raiseRecordRootProbeEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expectEqual(@as(?*anyopaque, &raise_cell_box_a_data), probe.taken_data);

    try testing.expectEqual(root_provider_abi.execution_roots_resolved, probe.roots.answer);
    try testing.expect(probe.roots.roots.runtime_root_count > 0);
    try testing.expect(probe.record_covered);
    try testing.expect(probe.box_word_found);
}

// -- K10: the raise record resolves through the execution context ------------

const ExecutionRaiseProbe = struct {
    core_record_matches: bool = false,
    blocking_record_matches: bool = false,
    blocking_off_core: bool = false,
    finished: bool = false,
};

/// Whether the raise the transport reports pending is the one in the record
/// of the process `current_execution` names.
fn raiseResolvesThroughExecution() bool {
    const process = process_module.current_execution.process orelse return false;
    if (!zap_proc_raise_pending()) return false;
    return process.raise_record.pending and process.raise_record.box.data_ptr == zap_proc_raise_peek().data_ptr;
}

fn executionRaiseOperation(argument: ?*anyopaque) callconv(.c) ?*anyopaque {
    const probe: *ExecutionRaiseProbe = @ptrCast(@alignCast(argument.?));
    probe.blocking_off_core = concurrency.Scheduler.currentThreadScheduler() == null;
    zap_proc_raise_stash(&raise_cell_box_b_data, &raise_cell_box_b_vtable, null, 0);
    probe.blocking_record_matches = raiseResolvesThroughExecution();
    _ = zap_proc_raise_take();
    return null;
}

fn executionRaiseEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    const probe: *ExecutionRaiseProbe = @ptrCast(@alignCast(argument.?));
    zap_proc_raise_stash(&raise_cell_box_a_data, &raise_cell_box_a_vtable, null, 0);
    probe.core_record_matches = raiseResolvesThroughExecution();
    _ = zap_proc_raise_take();
    _ = zap_proc_blocking(process, executionRaiseOperation, probe);
    probe.finished = true;
}

test "P0-09 raise: currentRaiseRecord resolves through the execution context on a core and on a pool thread" {
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    bindTestManager();
    var probe = ExecutionRaiseProbe{};
    try testing.expect(zap_proc_spawn(executionRaiseEntry, &probe) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
    try testing.expect(probe.finished);
    try testing.expect(probe.blocking_off_core);
    try testing.expect(probe.core_record_matches);
    try testing.expect(probe.blocking_record_matches);
}

// -- the provider's installation and the kernel's init site -------------------

/// A process that returns at once: the normal exit.
fn p009ReturningEntry(process: *anyopaque, argument: ?*anyopaque) callconv(.c) void {
    _ = process;
    _ = argument;
}

/// A core whose `init` records the options it was handed, then delegates to
/// `TestManagerCore`.
const OptionsRecordingCore = struct {
    var recorded_size: u32 = 0;
    var recorded_root_provider: ?*const root_provider_abi.ZapRootProviderV1 = null;
    var recorded_count: usize = 0;

    fn reset() void {
        recorded_size = 0;
        recorded_root_provider = null;
        recorded_count = 0;
    }

    fn initThunk(options: ?*const anyopaque) callconv(.c) ?*anyopaque {
        if (options) |options_pointer| {
            const init_options: *const root_provider_abi.ZapInitOptions = @ptrCast(@alignCast(options_pointer));
            recorded_size = init_options.size;
            recorded_root_provider = if (init_options.size >= @sizeOf(root_provider_abi.ZapInitOptions)) init_options.root_provider else null;
        } else {
            recorded_size = 0;
            recorded_root_provider = null;
        }
        recorded_count += 1;
        return TestManagerCore.initThunk(options);
    }

    const core = ZapMemoryManagerCoreV1{
        .abi_major = 1,
        .abi_minor = 0,
        .size = @sizeOf(ZapMemoryManagerCoreV1),
        .declared_caps = 0,
        .init = initThunk,
        .deinit = TestManagerCore.deinitThunk,
        .allocate = TestManagerCore.allocateThunk,
        .deallocate = TestManagerCore.deallocateThunk,
        .get_capability_desc = TestManagerCore.nullCapabilityLookup,
    };
};

test "P0-09 roots: every process heap is created with init options carrying the installed root provider" {
    // Installation needs a live runtime.
    try testing.expectEqual(ZapProcStatus.not_initialized, zap_proc_install_root_provider(&p009_test_root_provider));

    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    OptionsRecordingCore.reset();
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_bind_manager(@ptrCast(&OptionsRecordingCore.core)));

    // Before installation: the 1.3 options, with no provider.
    try testing.expect(zap_proc_spawn(p009ReturningEntry, null) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(@as(usize, 1), OptionsRecordingCore.recorded_count);
    try testing.expectEqual(@as(u32, @sizeOf(root_provider_abi.ZapInitOptions)), OptionsRecordingCore.recorded_size);
    try testing.expect(OptionsRecordingCore.recorded_root_provider == null);

    // A provider of an unknown version, or one too small, is refused.
    var future_provider = p009_test_root_provider;
    future_provider.version = root_provider_abi.root_provider_version + 1;
    try testing.expectEqual(ZapProcStatus.root_provider_unsupported, zap_proc_install_root_provider(&future_provider));
    var truncated_provider = p009_test_root_provider;
    truncated_provider.size = @sizeOf(root_provider_abi.ZapRootProviderV1) - 1;
    try testing.expectEqual(ZapProcStatus.root_provider_unsupported, zap_proc_install_root_provider(&truncated_provider));

    // Installed once; a second installation is refused.
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_install_root_provider(&p009_test_root_provider));
    try testing.expectEqual(ZapProcStatus.root_provider_already_installed, zap_proc_install_root_provider(&p009_test_root_provider));
    try testing.expect(zap_proc_spawn(p009ReturningEntry, null) != concurrency.Pid.invalid.toBits());
    try testing.expectEqual(@as(usize, 2), OptionsRecordingCore.recorded_count);
    try testing.expectEqual(@as(?*const root_provider_abi.ZapRootProviderV1, &p009_test_root_provider), OptionsRecordingCore.recorded_root_provider);
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
}

test "P0-09 roots: a new runtime cycle starts with no root provider installed" {
    {
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
        defer zap_proc_runtime_deinit();
        try testing.expectEqual(ZapProcStatus.ok, zap_proc_install_root_provider(&p009_test_root_provider));
    }
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_runtime_init());
    defer zap_proc_runtime_deinit();
    OptionsRecordingCore.reset();
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_bind_manager(@ptrCast(&OptionsRecordingCore.core)));
    try testing.expect(zap_proc_spawn(p009ReturningEntry, null) != concurrency.Pid.invalid.toBits());
    try testing.expect(OptionsRecordingCore.recorded_root_provider == null);
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_install_root_provider(&p009_test_root_provider));
    try testing.expectEqual(ZapProcStatus.ok, zap_proc_run_until_quiescent());
}
