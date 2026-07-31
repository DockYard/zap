//! P0-11 — the ONE authoritative atom interner.
//!
//! Atoms form a permanent process-wide bijection between immutable name
//! bytes and stable `u32` ids: one name maps to exactly one id and one id
//! to exactly one name for the process lifetime. This module replaces the
//! former unsynchronized global `ArrayListUnmanaged` in `runtime.zig`
//! (data race + bijection break under the M:N scheduler, OOM aliased to
//! `:nil`, forgeable `0xFFFFFFFF` not-found sentinel, unbounded
//! open-cardinality admission, O(n) scan per intern) and the divergent
//! duplicate `AtomTable` struct. It is the SINGLE authority for atom
//! identity; the builtin byte strings below are a runtime ABI contract
//! (emitted code and `runtime.zig`'s `Atom` constants depend on ids
//! 0..7), not Zap-struct policy.
//!
//! Guarantees (the P0-11 invariants):
//!
//!   * Linearizability — lookup+insert is ONE transaction under a single
//!     correctness-first lock (`std.atomic.Mutex`, the runtime/kernel
//!     spin convention): hash lookup, duplicate recheck, quota check,
//!     name duplication, id assignment, index append, hash put. N
//!     concurrent threads interning the same new name all observe the
//!     same single id — no duplicate insert, no lost update, no torn
//!     read of the index. Concurrency-off builds run the identical code
//!     path with the lock uncontended: identical identity, ordering,
//!     quota, and failure semantics.
//!   * Transactional insert — failure injection at name duplication,
//!     id-table growth, or hash growth leaves the interner in exactly
//!     its prior state (the appended slot is rolled back and the duped
//!     name freed): no leaked half-registered name, no phantom id, no
//!     retained-bytes drift.
//!   * Bounded dynamic admission — checked `Quota` on per-name byte
//!     length, total dynamic atom count, retained name bytes, and id
//!     space. Every quota or id-space exhaustion is a distinct typed
//!     failure — never a valid atom, never id 0 (`:nil`), never the
//!     reserved `not_found_id`.
//!   * Stable storage — every name (builtin or dynamic) is duplicated
//!     into interner-owned storage exactly once, never individually
//!     freed, and never moved after publication: slices returned by
//!     `name` stay valid and byte-identical while the table keeps
//!     growing (the id->name index may reallocate its slice headers,
//!     but only under the lock; the name BYTES are stable allocations).
//!   * Stable builtin prefix — ids 0..7 (nil, true, false, ok, error,
//!     cont, halt, done) are assigned in exactly the documented order by
//!     `init`, complete and unique, in every instance.
//!   * Freeze before admission — `bootstrapGlobal` commits the complete
//!     builtin prefix and publishes readiness with an atomic release
//!     store; every global entry acquire-reads the ready flag. A
//!     bootstrap failure publishes NOTHING (no partial table is ever
//!     observable) and leaves the global interner bootstrappable. The
//!     runtime startup prologue (`runtime.zig`'s
//!     `memoryStartupForEntry`) runs the bootstrap BEFORE the
//!     memory-manager bind and BEFORE the concurrency kernel's init
//!     entry (`zap_proc_runtime_init`) is called, so the root process
//!     and every scheduler worker are admitted only behind the frozen
//!     table; a bootstrap failure prevents user execution entirely. The
//!     kernel itself compiles no copy of this module — the
//!     `src/runtime/concurrency/` unit is self-contained and
//!     trace-staged flat, so the barrier lives at the single call-order
//!     point that admits user code.

const std = @import("std");

/// Typed failure channel for every interning operation. No failure path
/// produces a valid atom identity: OOM, quota exhaustion, publication
/// failure, and id-space exhaustion are all distinct typed errors —
/// never id 0 (`:nil`) and never `not_found_id`.
pub const Error = error{
    OutOfMemory,
    NameTooLong,
    CountExceeded,
    RetainedBytesExceeded,
    IdSpaceExhausted,
};

// Well-known atom ids — the frozen runtime ABI contract. `init` installs
// the builtin byte strings in EXACTLY this order; `runtime.zig`'s `Atom`
// constants and emitted code rely on the assignment unconditionally.
pub const nil_id: u32 = 0;
pub const true_id: u32 = 1;
pub const false_id: u32 = 2;
pub const ok_id: u32 = 3;
pub const error_id: u32 = 4;
pub const cont_id: u32 = 5;
pub const halt_id: u32 = 6;
pub const done_id: u32 = 7;

/// Number of builtin atoms — the first dynamic id is `builtin_count`.
pub const builtin_count: u32 = builtin_names.len;

/// Reserved internal not-found marker: the top of the u32 id space. It
/// can NEVER be issued (`Quota.max_ids` is bounded above by it and ids
/// are admitted strictly below `max_ids`), so an existing-only lookup
/// miss can never alias any issuable id.
pub const not_found_id: u32 = std.math.maxInt(u32);

/// The builtin prefix, in id order. This is the ONLY builtin-name list
/// in the runtime — the divergent `AtomTable` copy is deleted.
const builtin_names = [_][]const u8{ "nil", "true", "false", "ok", "error", "cont", "halt", "done" };

/// Checked bounds on dynamic atom admission. The builtin prefix is the
/// frozen ABI contract and is exempt from every quota; quotas bound
/// DYNAMIC admission only (`String.to_atom` policy lives in Zap source).
pub const Quota = struct {
    /// Maximum byte length of one dynamically admitted name.
    max_name_bytes: usize,
    /// Maximum number of dynamically admitted atoms (builtins excluded).
    max_dynamic_count: u32,
    /// Maximum total retained bytes of dynamically admitted names.
    max_retained_bytes: usize,
    /// Exclusive upper bound on issuable ids. Must be `>= builtin_count`
    /// and is bounded above by `not_found_id`, so the reserved not-found
    /// marker is never issued.
    max_ids: u32,

    /// Production bounds: Erlang-style 255-byte name cap, a 2^20 dynamic
    /// atom cap (the BEAM default atom table size), and a 256 MiB
    /// retained-bytes ceiling (a DoS bound, not a target — the count cap
    /// trips first for typical name sizes).
    pub const default: Quota = .{
        .max_name_bytes = 255,
        .max_dynamic_count = 1 << 20,
        .max_retained_bytes = 1 << 28,
        .max_ids = not_found_id,
    };
};

/// A bounded, linearizable atom interner. All public methods take the
/// internal mutex, so every operation is a single linearizable critical
/// section; readers receive slices into name storage that never moves.
pub const AtomInterner = struct {
    allocator: std.mem.Allocator,
    quota: Quota,
    /// The ONE linearization lock (correctness-first). The fork's
    /// `std.atomic.Mutex` exposes only `tryLock`/`unlock`, so a blocking
    /// acquire is a `tryLock` spin — the runtime/kernel convention (no
    /// libc-coupled threading primitive in the struct-source runtime).
    /// Critical sections are O(1) hash operations plus rare bounded
    /// growth, so contention is brief; concurrency-off builds run the
    /// identical code path with the lock uncontended.
    mutex: std.atomic.Mutex = .unlocked,
    /// id-ordered index: `names.items[id]` is the name for `id`. Every
    /// entry is interner-owned (duped exactly once at admission, builtin
    /// or dynamic) and never individually freed before `deinit`.
    names: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Collision-resilient name -> id hash index: O(1) lookup replacing
    /// the former O(n) whole-table byte-compare scan per intern.
    index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Retained bytes of DYNAMICALLY admitted names (builtin prefix
    /// excluded — quotas bound dynamic admission only).
    retained_bytes: usize = 0,

    /// Create an interner with the complete frozen builtin prefix
    /// installed (ids 0..7 in the documented order). Fails closed: a
    /// mid-prefix allocation failure tears the partial instance down
    /// completely — no partial table is ever observable by the caller.
    pub fn init(allocator: std.mem.Allocator, quota: Quota) Error!AtomInterner {
        if (quota.max_ids < builtin_count) return error.IdSpaceExhausted;
        var interner: AtomInterner = .{
            .allocator = allocator,
            .quota = quota,
        };
        errdefer interner.deinit();
        try interner.names.ensureTotalCapacity(allocator, builtin_count);
        try interner.index.ensureTotalCapacity(allocator, builtin_count);
        for (builtin_names, 0..) |builtin_name, id| {
            // Every name in the table is interner-owned — builtins are
            // duped too, so `deinit` teardown is uniform and a leaked or
            // double-freed builtin is impossible by construction.
            const owned = try allocator.dupe(u8, builtin_name);
            interner.names.appendAssumeCapacity(owned);
            interner.index.putAssumeCapacity(owned, @intCast(id));
        }
        return interner;
    }

    /// Tear the interner down, freeing every interner-owned name and the
    /// index storage. Safe on a partially initialized instance (the
    /// `init` errdefer path): every appended name is owned.
    pub fn deinit(self: *AtomInterner) void {
        for (self.names.items) |owned| self.allocator.free(owned);
        self.names.deinit(self.allocator);
        self.index.deinit(self.allocator);
        self.* = undefined;
    }

    /// Spin-acquire the linearization lock (`std.atomic.Mutex` exposes
    /// only `tryLock`; blocking_pool.zig's `lockState` convention).
    inline fn lock(self: *AtomInterner) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    inline fn unlock(self: *AtomInterner) void {
        self.mutex.unlock();
    }

    /// Intern `atom_name`, returning its stable id. Lookup+insert is ONE
    /// linearizable transaction under the lock; the insert is
    /// transactional — any allocation failure after mutation rolls the
    /// mutation back, leaving the interner byte-identical to before the
    /// call (no phantom id, no retained-bytes drift, no half-registered
    /// name). Quota and id-space exhaustion are distinct typed failures;
    /// no failure path returns a valid atom identity.
    pub fn intern(self: *AtomInterner, atom_name: []const u8) Error!u32 {
        self.lock();
        defer self.unlock();

        if (self.index.get(atom_name)) |existing_id| return existing_id;

        // Quota checks — typed, allocation-free, mutation-free. Order is
        // fixed so each rejection is deterministic: name length, dynamic
        // count, retained bytes, then id space.
        if (atom_name.len > self.quota.max_name_bytes) return error.NameTooLong;
        const next_id: u32 = @intCast(self.names.items.len);
        const dynamic_count = next_id - builtin_count;
        if (dynamic_count >= self.quota.max_dynamic_count) return error.CountExceeded;
        if (self.retained_bytes + atom_name.len > self.quota.max_retained_bytes)
            return error.RetainedBytesExceeded;
        if (next_id >= self.quota.max_ids) return error.IdSpaceExhausted;

        // Transactional insert: dupe -> id-table append -> hash put, with
        // LIFO rollback of every mutation on failure.
        const owned = try self.allocator.dupe(u8, atom_name);
        errdefer self.allocator.free(owned);
        try self.names.append(self.allocator, owned);
        errdefer _ = self.names.pop();
        try self.index.put(self.allocator, owned, next_id);
        self.retained_bytes += atom_name.len;
        return next_id;
    }

    /// Existing-only lookup: returns the id for `atom_name`, or null when
    /// the name has not been interned. NEVER inserts and never disturbs
    /// accounting — the open-cardinality discipline for protocol
    /// decoders and untrusted strings. Null is unaliasable: it can never
    /// be confused with an issuable id.
    pub fn internExisting(self: *AtomInterner, atom_name: []const u8) ?u32 {
        self.lock();
        defer self.unlock();
        return self.index.get(atom_name);
    }

    /// Resolve an id to its name, or null when the id was never issued
    /// (including the reserved `not_found_id`). The returned slice
    /// points at interner-owned storage that never moves and is never
    /// freed before `deinit` — it stays valid and byte-identical while
    /// the table keeps growing.
    pub fn name(self: *AtomInterner, id: u32) ?[]const u8 {
        self.lock();
        defer self.unlock();
        if (@as(usize, id) >= self.names.items.len) return null;
        return self.names.items[id];
    }

    /// Total atoms admitted (builtin prefix + dynamic). The next dynamic
    /// id equals `count()` when no quota trips.
    pub fn count(self: *AtomInterner) u32 {
        self.lock();
        defer self.unlock();
        return @intCast(self.names.items.len);
    }

    /// Total retained bytes of dynamically admitted names.
    pub fn retainedBytes(self: *AtomInterner) usize {
        self.lock();
        defer self.unlock();
        return self.retained_bytes;
    }
};

// ---------------------------------------------------------------------------
// Process-wide global interner — the frozen atom authority for the whole
// runtime. Bootstrapped exactly once by `bootstrapGlobal`; readiness is
// release-published only after the complete builtin prefix commits, and
// every global entry acquire-reads the flag, so no partial table is ever
// observable. The global instance is process-lifetime by design: callers
// bootstrap with a process-lifetime (arena) allocator that is deliberately
// never deinitialized.
// ---------------------------------------------------------------------------

/// Serializes concurrent `bootstrapGlobal` callers so publication is
/// exactly-once even under a racing double bootstrap (same
/// `std.atomic.Mutex` spin convention as the instance lock).
var global_bootstrap_mutex: std.atomic.Mutex = .unlocked;
/// Written ONLY under `global_bootstrap_mutex`, BEFORE the release store
/// to `global_ready`; read after an acquire load of `global_ready`.
var global_instance: ?*AtomInterner = null;
/// The readiness flag: release-stored after full commit, acquire-read by
/// every global entry.
var global_ready = std.atomic.Value(bool).init(false);

/// Install the process-wide interner with the complete frozen builtin
/// prefix and publish readiness atomically. Idempotent exactly-once:
/// once readiness is published, later calls are no-op successes (the
/// interner is process-lifetime and atom identities must stay stable
/// across concurrency-runtime deinit/re-init cycles). Fails CLOSED: on
/// error nothing is published — no partial table is observable — and the
/// global interner remains bootstrappable from exactly its prior state.
pub fn bootstrapGlobal(allocator: std.mem.Allocator, quota: Quota) Error!void {
    while (!global_bootstrap_mutex.tryLock()) std.atomic.spinLoopHint();
    defer global_bootstrap_mutex.unlock();
    if (global_ready.load(.acquire)) return;
    const interner = try allocator.create(AtomInterner);
    errdefer allocator.destroy(interner);
    interner.* = try AtomInterner.init(allocator, quota);
    global_instance = interner;
    global_ready.store(true, .release);
}

/// Whether the global interner has committed and published the frozen
/// builtin prefix. Acquire-read: observing `true` orders the observer
/// after the full commit.
pub fn isReady() bool {
    return global_ready.load(.acquire);
}

/// The published global interner, or null before readiness. The acquire
/// load of the ready flag pairs with the release store in
/// `bootstrapGlobal`, so a non-null result always points at the fully
/// committed instance.
fn publishedGlobal() ?*AtomInterner {
    if (!global_ready.load(.acquire)) return null;
    return global_instance;
}

/// Intern through the global interner. Reaching this entry before
/// readiness is a bootstrap-ordering BUG (the runtime startup prologue
/// `memoryStartupForEntry` runs the bootstrap before the memory-manager
/// bind and before the concurrency kernel's init entry is called, so no
/// user code, root process, or scheduler worker can be admitted first),
/// so it traps — fail-closed, never a forged id.
pub fn globalIntern(name: []const u8) Error!u32 {
    const interner = publishedGlobal() orelse
        @panic("zap: atom interner entry reached before bootstrap publication");
    return interner.intern(name);
}

/// Existing-only lookup through the global interner. Null before
/// readiness (nothing is observable pre-commit) and on a miss.
pub fn globalInternExisting(name: []const u8) ?u32 {
    const interner = publishedGlobal() orelse return null;
    return interner.internExisting(name);
}

/// id -> name through the global interner. Null before readiness and for
/// any id that was never issued (including `not_found_id`).
pub fn globalName(id: u32) ?[]const u8 {
    const interner = publishedGlobal() orelse return null;
    return interner.name(id);
}
