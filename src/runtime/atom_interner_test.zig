//! P0-11 red tests — the contract for the ONE authoritative atom interner.
//!
//! These tests are written AGAINST THE REQUIRED NEW API in the sibling module
//! `src/runtime/atom_interner.zig`, which does not exist yet. The red state
//! for P0-11 is therefore a COMPILE failure of this module: the current
//! runtime atom table (`src/runtime.zig:15364-15409` and the divergent
//! `AtomTable` at `src/runtime.zig:15299-15341`) cannot express a single one
//! of these guarantees:
//!
//!   * D3/D6 — `atomIntern` returns a BARE u32 and aliases OOM to id 0
//!     (`:nil`), `to_existing_atom` returns the forgeable 0xFFFFFFFF sentinel,
//!     and `atomToString` fabricates the literal "<unknown_atom>". The new
//!     `intern` MUST have a typed failure channel
//!     (`error{OutOfMemory, NameTooLong, CountExceeded,
//!     RetainedBytesExceeded, IdSpaceExhausted}!u32`); `internExisting` MUST
//!     return `?u32` (null = not found, unaliasable); `name` MUST return
//!     `?[]const u8`.
//!   * D1 — the global table is an unsynchronized `ArrayListUnmanaged` with a
//!     non-atomic `initialized` flag: concurrent interns duplicate ids and
//!     tear the backing storage. The new interner MUST linearize
//!     lookup+insert under one lock so N racing threads interning the same
//!     new name all observe the SAME single id (bijection).
//!   * D2 — bootstrap sets the flag BEFORE appending the builtin prefix and
//!     swallows each append failure with `catch {}`. The new bootstrap MUST
//!     fail closed: no partial table is ever observable, readiness is
//!     release-published only after full commit.
//!   * D4 — no quota on name length, count, retained bytes, or id space, and
//!     O(n) scans per intern. The new interner MUST enforce a checked
//!     `Quota` with distinct typed rejections.
//!   * D5 — two unsynchronized sources of truth for the builtin prefix. The
//!     new module is the single authority; `AtomTable` is deleted (not
//!     shimmed) by the implementation commit.
//!   * D7 — no freeze barrier before user-process admission. The new
//!     `bootstrapGlobal` MUST publish `isReady()` atomically before the abi
//!     bootstrap sets `runtime_initialized`.
//!
//! Invariants pinned here (from the P0-11 specification): bijection,
//! linearizability, bounded dynamic admission, failure distinctness, stable
//! builtin prefix (ids 0..7 = nil,true,false,ok,error,cont,halt,done),
//! freeze before admission, no partial publication, transactional insert,
//! concurrency-off equivalence, single authority, existing-only discipline.
//!
//! Aggregated into `src/root.zig`'s `test {}` block per the
//! test-aggregation guard (`tools/test_aggregation_guard_test.zig`).

const std = @import("std");

// Imported by NAME (not relatively) so the module under test is exactly
// the instance `runtime.zig`'s atom section uses — one authoritative
// module in every compilation. A relative import would make the file
// belong to two modules (host `zap` module + the `zap_atom_interner`
// sibling module registered for user binaries and the host build).
const atom_interner = @import("zap_atom_interner");
const AtomInterner = atom_interner.AtomInterner;
const Quota = atom_interner.Quota;

const builtin_names = [_][]const u8{ "nil", "true", "false", "ok", "error", "cont", "halt", "done" };

// ---------------------------------------------------------------------------
// Stable builtin prefix (invariant: ids 0..7 fixed, complete, unique).
// ---------------------------------------------------------------------------

test "builtin prefix ids are stable and complete across independent instances" {
    const expected_ids = [_]u32{
        atom_interner.nil_id,
        atom_interner.true_id,
        atom_interner.false_id,
        atom_interner.ok_id,
        atom_interner.error_id,
        atom_interner.cont_id,
        atom_interner.halt_id,
        atom_interner.done_id,
    };
    try std.testing.expectEqual(@as(u32, 0), atom_interner.nil_id);
    try std.testing.expectEqual(@as(u32, builtin_names.len), atom_interner.builtin_count);

    var first = try AtomInterner.init(std.testing.allocator, .default);
    defer first.deinit();
    var second = try AtomInterner.init(std.testing.allocator, .default);
    defer second.deinit();

    for (builtin_names, expected_ids) |builtin_name, expected_id| {
        // Existing-only lookup of a builtin must hit with the documented id
        // in EVERY independently initialized interner.
        try std.testing.expectEqual(@as(?u32, expected_id), first.internExisting(builtin_name));
        try std.testing.expectEqual(@as(?u32, expected_id), second.internExisting(builtin_name));
        // Interning a builtin name returns the builtin id — never a new one.
        try std.testing.expectEqual(expected_id, try first.intern(builtin_name));
        try std.testing.expectEqual(expected_id, try second.intern(builtin_name));
        // id -> name round-trips.
        try std.testing.expectEqualStrings(builtin_name, first.name(expected_id).?);
        try std.testing.expectEqualStrings(builtin_name, second.name(expected_id).?);
    }

    // No dynamic atoms were admitted by interning builtins.
    try std.testing.expectEqual(atom_interner.builtin_count, first.count());
    try std.testing.expectEqual(atom_interner.builtin_count, second.count());
}

// ---------------------------------------------------------------------------
// Failure distinctness (D3/D6): typed failure channel, never id 0, and the
// reserved not-found id can never be issued.
// ---------------------------------------------------------------------------

test "intern allocation failure is a typed error and never aliases atom id 0 (:nil)" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const falloc = failing.allocator();

    var interner = try AtomInterner.init(falloc, .default);
    defer interner.deinit();

    // Fail the very next allocation — the first one the dynamic intern
    // performs (name duplication).
    failing.fail_index = failing.alloc_index;
    const result = interner.intern("p0_11_oom_probe");
    failing.fail_index = std.math.maxInt(usize);

    // The failure channel is typed: an error union, NOT a bare integer that
    // could carry the forged value 0. (`try`-shaped use throughout this file
    // pins the error-union return type at compile time.)
    try std.testing.expectError(error.OutOfMemory, result);
    // Nothing was registered under any id — most importantly not under
    // `nil_id`, the old `atomIntern` OOM alias.
    try std.testing.expect(interner.internExisting("p0_11_oom_probe") == null);
    try std.testing.expectEqual(atom_interner.builtin_count, interner.count());
}

test "not-found outcomes can never alias an issuable id" {
    var interner = try AtomInterner.init(std.testing.allocator, .default);
    defer interner.deinit();

    // The reserved not-found marker exists, is the top of the u32 id space,
    // and is never produced by a successful intern or a miss.
    try std.testing.expectEqual(std.math.maxInt(u32), atom_interner.not_found_id);

    try std.testing.expect(interner.internExisting("p0_11_never_interned") == null);
    try std.testing.expect(interner.name(atom_interner.not_found_id) == null);
    try std.testing.expect(interner.name(atom_interner.builtin_count + 1000) == null);

    const dynamic_id = try interner.intern("p0_11_distinctness_probe");
    try std.testing.expect(dynamic_id != atom_interner.not_found_id);
    try std.testing.expect(dynamic_id != atom_interner.nil_id);
    try std.testing.expect(dynamic_id >= atom_interner.builtin_count);
}

// ---------------------------------------------------------------------------
// Transactional insert (D3): failure at ANY allocation point leaves the
// interner in exactly its prior state — no phantom id, no retained bytes,
// no half-registered name.
// ---------------------------------------------------------------------------

test "failed intern is transactional at every allocation failure point" {
    var saw_failure = false;

    var fail_at: usize = 0;
    while (fail_at < 8) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const falloc = failing.allocator();

        var interner = try AtomInterner.init(falloc, .default);
        defer interner.deinit();

        const baseline_count = interner.count();
        const baseline_retained = interner.retainedBytes();

        failing.fail_index = failing.alloc_index + fail_at;
        const result = interner.intern("p0_11_transactional_probe");
        failing.fail_index = std.math.maxInt(usize);

        if (result) |id| {
            // The first attempt succeeded — every failure point below
            // `fail_at` was exercised on prior iterations with a fresh
            // interner each time. The admitted id is the next sequential one.
            try std.testing.expectEqual(baseline_count, id);
            break;
        } else |err| {
            saw_failure = true;
            try std.testing.expectEqual(error.OutOfMemory, err);
            // State is byte-identical to before the call.
            try std.testing.expectEqual(baseline_count, interner.count());
            try std.testing.expectEqual(baseline_retained, interner.retainedBytes());
            try std.testing.expect(interner.internExisting("p0_11_transactional_probe") == null);
            // The failed attempt consumed NO id: the immediate retry gets
            // exactly the id the failed call would have received.
            const retry_id = try interner.intern("p0_11_transactional_probe");
            try std.testing.expectEqual(baseline_count, retry_id);
        }
    }

    try std.testing.expect(saw_failure);
}

// ---------------------------------------------------------------------------
// Bounded dynamic admission (D4): checked quotas with distinct typed
// rejections that never corrupt existing entries.
// ---------------------------------------------------------------------------

test "name length quota rejects overlong names without corrupting state" {
    const quota: Quota = .{
        .max_name_bytes = 8,
        .max_dynamic_count = 16,
        .max_retained_bytes = 4096,
        .max_ids = 4096,
    };
    var interner = try AtomInterner.init(std.testing.allocator, quota);
    defer interner.deinit();

    const baseline_count = interner.count();
    const baseline_retained = interner.retainedBytes();

    // Exactly at the bound: admitted.
    const at_bound = try interner.intern("12345678");
    try std.testing.expectEqual(baseline_count, at_bound);

    // One past the bound: typed rejection, state untouched, existing
    // entries still resolve.
    try std.testing.expectError(error.NameTooLong, interner.intern("123456789"));
    try std.testing.expectEqual(baseline_count + 1, interner.count());
    try std.testing.expectEqual(baseline_retained + 8, interner.retainedBytes());
    try std.testing.expect(interner.internExisting("123456789") == null);
    try std.testing.expectEqual(@as(?u32, at_bound), interner.internExisting("12345678"));
    try std.testing.expectEqual(@as(?u32, atom_interner.nil_id), interner.internExisting("nil"));
}

test "dynamic count quota rejects overflow and preserves existing entries" {
    const quota: Quota = .{
        .max_name_bytes = 64,
        .max_dynamic_count = 2,
        .max_retained_bytes = 4096,
        .max_ids = 4096,
    };
    var interner = try AtomInterner.init(std.testing.allocator, quota);
    defer interner.deinit();

    const first_id = try interner.intern("p0_11_count_a");
    const second_id = try interner.intern("p0_11_count_b");
    try std.testing.expect(first_id != second_id);

    try std.testing.expectError(error.CountExceeded, interner.intern("p0_11_count_c"));

    // Rejection corrupts nothing: prior entries keep their ids and names,
    // and re-interning an EXISTING name is not blocked by the quota.
    try std.testing.expectEqual(first_id, try interner.intern("p0_11_count_a"));
    try std.testing.expectEqual(@as(?u32, second_id), interner.internExisting("p0_11_count_b"));
    try std.testing.expect(interner.internExisting("p0_11_count_c") == null);
    try std.testing.expectEqualStrings("p0_11_count_a", interner.name(first_id).?);
    try std.testing.expectEqualStrings("p0_11_count_b", interner.name(second_id).?);
    try std.testing.expectEqual(atom_interner.builtin_count + 2, interner.count());
}

test "retained bytes quota rejects overflow at the exact configured bound" {
    const quota: Quota = .{
        .max_name_bytes = 64,
        .max_dynamic_count = 16,
        .max_retained_bytes = 10,
        .max_ids = 4096,
    };
    var interner = try AtomInterner.init(std.testing.allocator, quota);
    defer interner.deinit();

    _ = try interner.intern("aaaa"); // 4 retained bytes
    _ = try interner.intern("bbbbbb"); // 6 retained bytes — exactly at 10.

    // One more retained byte exceeds the bound: typed rejection.
    try std.testing.expectError(error.RetainedBytesExceeded, interner.intern("c"));
    try std.testing.expect(interner.internExisting("c") == null);
    try std.testing.expectEqual(@as(?u32, atom_interner.builtin_count), interner.internExisting("aaaa"));
}

test "id space exhaustion is typed and the reserved not-found id is never issued" {
    const quota: Quota = .{
        .max_name_bytes = 64,
        .max_dynamic_count = 16,
        .max_retained_bytes = 4096,
        .max_ids = atom_interner.builtin_count + 2,
    };
    var interner = try AtomInterner.init(std.testing.allocator, quota);
    defer interner.deinit();

    const first_id = try interner.intern("p0_11_idspace_a");
    const second_id = try interner.intern("p0_11_idspace_b");
    try std.testing.expectEqual(atom_interner.builtin_count, first_id);
    try std.testing.expectEqual(atom_interner.builtin_count + 1, second_id);

    // Exhaustion is a typed failure — never an @intCast panic, never the
    // reserved not-found value, never 0.
    try std.testing.expectError(error.IdSpaceExhausted, interner.intern("p0_11_idspace_c"));
    try std.testing.expect(interner.internExisting("p0_11_idspace_c") == null);
    try std.testing.expect(first_id != atom_interner.not_found_id);
    try std.testing.expect(second_id != atom_interner.not_found_id);
}

// ---------------------------------------------------------------------------
// Existing-only discipline: lookup must never insert.
// ---------------------------------------------------------------------------

test "existing-only lookup never inserts and never disturbs accounting" {
    var interner = try AtomInterner.init(std.testing.allocator, .default);
    defer interner.deinit();

    const baseline_count = interner.count();
    const baseline_retained = interner.retainedBytes();

    try std.testing.expect(interner.internExisting("p0_11_existing_only_miss") == null);
    try std.testing.expect(interner.internExisting("p0_11_existing_only_miss") == null);
    try std.testing.expectEqual(baseline_count, interner.count());
    try std.testing.expectEqual(baseline_retained, interner.retainedBytes());

    // A subsequent real intern still receives the first dynamic id — the
    // misses consumed nothing.
    const id = try interner.intern("p0_11_existing_only_miss");
    try std.testing.expectEqual(baseline_count, id);
    try std.testing.expectEqual(@as(?u32, id), interner.internExisting("p0_11_existing_only_miss"));
}

// ---------------------------------------------------------------------------
// Retention: each distinct name is duplicated into interner-owned storage
// EXACTLY once, however many times it is interned.
// ---------------------------------------------------------------------------

test "names are retained exactly once across repeated interning" {
    var interner = try AtomInterner.init(std.testing.allocator, .default);
    defer interner.deinit();

    const baseline_retained = interner.retainedBytes();

    const id = try interner.intern("p0_11_retention_probe");
    const after_first = interner.retainedBytes();
    try std.testing.expectEqual(baseline_retained + "p0_11_retention_probe".len, after_first);

    var repetition: usize = 0;
    while (repetition < 1000) : (repetition += 1) {
        try std.testing.expectEqual(id, try interner.intern("p0_11_retention_probe"));
    }
    try std.testing.expectEqual(after_first, interner.retainedBytes());
    try std.testing.expectEqual(atom_interner.builtin_count + 1, interner.count());

    // `deinit` (deferred above) runs against std.testing.allocator: any
    // double-retain/double-free or leaked duplicate fails the run there.
}

// ---------------------------------------------------------------------------
// Linearizability + bijection under adversarial concurrency (D1): 32 OS
// threads race interning a shared name set plus per-worker unique names.
// Every name MUST resolve to exactly one id and every id to exactly one
// name — no duplicate insert, no lost update.
// ---------------------------------------------------------------------------

const stress_worker_count = 32;
const stress_shared_count = 64;
const stress_unique_per_worker = 32;

const StressWorkerContext = struct {
    interner: *AtomInterner,
    start_gate: *std.atomic.Value(bool),
    shared_names: []const []const u8,
    unique_names: []const []const u8,
    /// Written ONLY by this worker: interned ids, shared names first.
    results: []u32,
};

fn stressWorkerMain(context: *StressWorkerContext) void {
    while (!context.start_gate.load(.acquire)) std.atomic.spinLoopHint();
    var out_index: usize = 0;
    for (context.shared_names) |shared_name| {
        context.results[out_index] = context.interner.intern(shared_name) catch
            @panic("P0-11: intern failed under default quota during stress");
        out_index += 1;
    }
    for (context.unique_names) |unique_name| {
        context.results[out_index] = context.interner.intern(unique_name) catch
            @panic("P0-11: intern failed under default quota during stress");
        out_index += 1;
    }
}

test "concurrent intern from 32 threads is linearizable and bijective" {
    const allocator = std.testing.allocator;

    var interner = try AtomInterner.init(allocator, .default);
    defer interner.deinit();

    // Two independent copies of every name: one handed to the workers (and
    // FREED before final verification, so a non-duplicating interner reads
    // poisoned memory and fails), one retained for byte comparison.
    var intern_shared: [stress_shared_count][]const u8 = undefined;
    var expect_shared: [stress_shared_count][]const u8 = undefined;
    for (0..stress_shared_count) |index| {
        intern_shared[index] = try std.fmt.allocPrint(allocator, "p0_11_shared_{d}", .{index});
        expect_shared[index] = try allocator.dupe(u8, intern_shared[index]);
    }
    defer for (expect_shared) |expected| allocator.free(expected);

    var intern_unique: [stress_worker_count][stress_unique_per_worker][]const u8 = undefined;
    var expect_unique: [stress_worker_count][stress_unique_per_worker][]const u8 = undefined;
    for (0..stress_worker_count) |worker_index| {
        for (0..stress_unique_per_worker) |name_index| {
            intern_unique[worker_index][name_index] = try std.fmt.allocPrint(
                allocator,
                "p0_11_stress_w{d}_n{d}",
                .{ worker_index, name_index },
            );
            expect_unique[worker_index][name_index] = try allocator.dupe(u8, intern_unique[worker_index][name_index]);
        }
    }
    defer for (expect_unique) |worker_names| {
        for (worker_names) |expected| allocator.free(expected);
    };

    var start_gate = std.atomic.Value(bool).init(false);
    var contexts: [stress_worker_count]StressWorkerContext = undefined;
    var threads: [stress_worker_count]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |thread| thread.join();
    // Runs BEFORE the join defer on unwind (LIFO): releases workers parked
    // on the gate so an early spawn failure can never hang the join.
    defer start_gate.store(true, .release);

    for (0..stress_worker_count) |worker_index| {
        const results = try allocator.alloc(u32, stress_shared_count + stress_unique_per_worker);
        contexts[worker_index] = .{
            .interner = &interner,
            .start_gate = &start_gate,
            .shared_names = &intern_shared,
            .unique_names = &intern_unique[worker_index],
            .results = results,
        };
        threads[worker_index] = try std.Thread.spawn(.{}, stressWorkerMain, .{&contexts[worker_index]});
        spawned += 1;
    }
    start_gate.store(true, .release);
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;

    // Free the worker-facing copies NOW: every subsequent byte comparison
    // against interner storage proves the interner retained its own copy.
    for (intern_shared) |name| allocator.free(name);
    for (intern_unique) |worker_names| {
        for (worker_names) |name| allocator.free(name);
    }
    defer for (contexts) |context| allocator.free(context.results);

    // Bijection, name -> id direction: every worker observed the SAME id
    // for each shared name, and no id is shared by two distinct names.
    var seen_names = std.StringHashMap(void).init(allocator);
    defer {
        var key_iterator = seen_names.keyIterator();
        while (key_iterator.next()) |key| allocator.free(key.*);
        seen_names.deinit();
    }
    var seen_ids = std.AutoHashMap(u32, void).init(allocator);
    defer seen_ids.deinit();

    for (0..stress_worker_count) |worker_index| {
        const results = contexts[worker_index].results;
        // Shared prefix: identical to worker 0's observation.
        for (0..stress_shared_count) |shared_index| {
            try std.testing.expectEqual(contexts[0].results[shared_index], results[shared_index]);
        }
        // Unique suffix: this name -> this id, globally exactly once.
        for (0..stress_unique_per_worker) |name_index| {
            const id = results[stress_shared_count + name_index];
            const expected_name = expect_unique[worker_index][name_index];
            const owned_name = try allocator.dupe(u8, expected_name);
            const name_gop = try seen_names.getOrPut(owned_name);
            if (name_gop.found_existing) allocator.free(owned_name);
            try std.testing.expect(!name_gop.found_existing);
            try std.testing.expect(!(try seen_ids.getOrPut(id)).found_existing);
        }
    }
    // Shared ids are distinct from every unique id and from each other.
    for (0..stress_shared_count) |shared_index| {
        const id = contexts[0].results[shared_index];
        try std.testing.expect(!(try seen_ids.getOrPut(id)).found_existing);
        try std.testing.expect(id != atom_interner.not_found_id);
        try std.testing.expect(id >= atom_interner.builtin_count);
    }

    // Exactly the expected population was admitted — no duplicate insert.
    try std.testing.expectEqual(
        atom_interner.builtin_count + stress_shared_count + stress_worker_count * stress_unique_per_worker,
        interner.count(),
    );

    // Bijection, id -> name direction, against interner-owned storage
    // (worker-facing source buffers are already freed).
    for (0..stress_shared_count) |shared_index| {
        const id = contexts[0].results[shared_index];
        try std.testing.expectEqualStrings(expect_shared[shared_index], interner.name(id).?);
        try std.testing.expectEqual(@as(?u32, id), interner.internExisting(expect_shared[shared_index]));
    }
    for (0..stress_worker_count) |worker_index| {
        for (0..stress_unique_per_worker) |name_index| {
            const id = contexts[worker_index].results[stress_shared_count + name_index];
            try std.testing.expectEqualStrings(expect_unique[worker_index][name_index], interner.name(id).?);
        }
    }
}

// ---------------------------------------------------------------------------
// Stable storage under growth (D1's torn-read half): name bytes returned to
// ANY caller MUST remain valid and byte-identical while the table keeps
// growing — arena-backed, immutable after publication, never reallocated.
// ---------------------------------------------------------------------------

const growth_name_count = 4096;
const growth_reader_count = 8;

const GrowthShared = struct {
    interner: *AtomInterner,
    expected: []const []const u8,
    published: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    reader_failed: [growth_reader_count]bool = [_]bool{false} ** growth_reader_count,
};

fn growthReaderMain(shared: *GrowthShared, reader_index: usize) void {
    while (!shared.done.load(.acquire)) {
        const published_count = shared.published.load(.acquire);
        var probe = reader_index;
        while (probe < published_count) : (probe += 64) {
            const observed = shared.interner.name(atom_interner.builtin_count + @as(u32, @intCast(probe))) orelse {
                shared.reader_failed[reader_index] = true;
                return;
            };
            if (!std.mem.eql(u8, observed, shared.expected[probe])) {
                shared.reader_failed[reader_index] = true;
                return;
            }
        }
    }
}

test "published name storage never moves or tears during concurrent growth" {
    const allocator = std.testing.allocator;

    var interner = try AtomInterner.init(allocator, .default);
    defer interner.deinit();

    var intern_names: [growth_name_count][]const u8 = undefined;
    var expected_names: [growth_name_count][]const u8 = undefined;
    for (0..growth_name_count) |index| {
        intern_names[index] = try std.fmt.allocPrint(allocator, "p0_11_stable_{d}", .{index});
        expected_names[index] = try allocator.dupe(u8, intern_names[index]);
    }
    defer for (expected_names) |expected| allocator.free(expected);

    var shared: GrowthShared = .{
        .interner = &interner,
        .expected = &expected_names,
    };

    var readers: [growth_reader_count]std.Thread = undefined;
    var readers_spawned: usize = 0;
    defer for (readers[0..readers_spawned]) |reader| reader.join();
    // Runs BEFORE the join defer on unwind (LIFO): lets parked readers exit
    // so an early spawn failure can never hang the join.
    defer shared.done.store(true, .release);
    for (0..growth_reader_count) |reader_index| {
        readers[reader_index] = try std.Thread.spawn(.{}, growthReaderMain, .{ &shared, reader_index });
        readers_spawned += 1;
    }

    // Single writer: ids are deterministic (builtin_count + index). Every
    // slice captured here points at interner-owned storage.
    var returned_slices: [growth_name_count][]const u8 = undefined;
    for (0..growth_name_count) |index| {
        const id = try interner.intern(intern_names[index]);
        try std.testing.expectEqual(atom_interner.builtin_count + @as(u32, @intCast(index)), id);
        returned_slices[index] = interner.name(id).?;
        shared.published.store(@intCast(index + 1), .release);
    }
    shared.done.store(true, .release);
    for (readers[0..readers_spawned]) |reader| reader.join();
    readers_spawned = 0;

    for (shared.reader_failed) |failed| try std.testing.expect(!failed);

    // Free the writer-facing copies, then prove every previously published
    // slice is still valid and byte-identical after ALL growth events.
    for (intern_names) |name| allocator.free(name);
    for (0..growth_name_count) |index| {
        try std.testing.expectEqualStrings(expected_names[index], returned_slices[index]);
        try std.testing.expectEqualStrings(
            expected_names[index],
            interner.name(atom_interner.builtin_count + @as(u32, @intCast(index))).?,
        );
    }
}

// ---------------------------------------------------------------------------
// Concurrency-off equivalence: the sequential path assigns byte-identical
// ids for the same intern sequence.
// ---------------------------------------------------------------------------

test "sequential intern order assigns deterministic ids across instances" {
    var first = try AtomInterner.init(std.testing.allocator, .default);
    defer first.deinit();
    var second = try AtomInterner.init(std.testing.allocator, .default);
    defer second.deinit();

    const sequence = [_][]const u8{ "alpha", "beta", "alpha", "gamma", "beta", "delta" };
    for (sequence) |name| {
        const first_id = try first.intern(name);
        const second_id = try second.intern(name);
        try std.testing.expectEqual(first_id, second_id);
    }
    // The first dynamic atom follows the builtin prefix immediately.
    try std.testing.expectEqual(@as(?u32, atom_interner.builtin_count), first.internExisting("alpha"));
    try std.testing.expectEqual(@as(?u32, atom_interner.builtin_count + 1), first.internExisting("beta"));
    try std.testing.expectEqual(@as(?u32, atom_interner.builtin_count + 2), first.internExisting("gamma"));
    try std.testing.expectEqual(@as(?u32, atom_interner.builtin_count + 3), first.internExisting("delta"));
}

// ---------------------------------------------------------------------------
// Freeze barrier (D2/D7): global bootstrap fails closed — a mid-prefix
// allocation failure publishes NOTHING and leaves the global interner
// bootstrappable; a successful bootstrap publishes readiness only after the
// complete builtin prefix is committed.
// ---------------------------------------------------------------------------

test "global bootstrap fails closed and publishes the frozen prefix exactly once" {
    // Phase 1: inject an allocation failure at builtin prefix index 3.
    // Bootstrap MUST return the typed failure, MUST NOT publish readiness,
    // and MUST leave no observable partial table (no "nil"/"true"/"false"
    // resolvable, no name behind id 0).
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{ .fail_index = 3 });
    try std.testing.expectError(
        error.OutOfMemory,
        atom_interner.bootstrapGlobal(failing.allocator(), .default),
    );
    try std.testing.expect(!atom_interner.isReady());
    for (builtin_names) |builtin_name| {
        try std.testing.expect(atom_interner.globalInternExisting(builtin_name) == null);
    }
    try std.testing.expect(atom_interner.globalName(atom_interner.nil_id) == null);

    // Phase 2: a clean bootstrap from the exact prior (empty) state
    // succeeds and publishes the complete frozen prefix. The global
    // interner is process-lifetime by design — backed by a page-allocator
    // arena that is deliberately never deinitialized.
    var process_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    try atom_interner.bootstrapGlobal(process_arena.allocator(), .default);

    try std.testing.expect(atom_interner.isReady());
    for (builtin_names, 0..) |builtin_name, index| {
        const expected_id: u32 = @intCast(index);
        try std.testing.expectEqual(@as(?u32, expected_id), atom_interner.globalInternExisting(builtin_name));
        try std.testing.expectEqualStrings(builtin_name, atom_interner.globalName(expected_id).?);
    }
    // Interning a builtin through the global entry returns the builtin id —
    // a failed bootstrap earlier did not leak half-registered names into
    // fresh ids.
    try std.testing.expectEqual(atom_interner.nil_id, try atom_interner.globalIntern("nil"));

    const dynamic_id = try atom_interner.globalIntern("p0_11_global_probe");
    try std.testing.expect(dynamic_id >= atom_interner.builtin_count);
    try std.testing.expect(dynamic_id != atom_interner.not_found_id);
    try std.testing.expectEqualStrings("p0_11_global_probe", atom_interner.globalName(dynamic_id).?);
    try std.testing.expectEqual(@as(?u32, dynamic_id), atom_interner.globalInternExisting("p0_11_global_probe"));
}
