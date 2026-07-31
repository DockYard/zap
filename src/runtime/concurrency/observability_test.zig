//! P0-12 red tests — the contract for the immutable-generation RuntimeInfo
//! observability store (`src/runtime/concurrency/observability.zig`).
//!
//! These tests are written AGAINST THE REQUIRED NEW API in the sibling module
//! `observability.zig`, which does not exist yet. The red state for P0-12 is
//! therefore a COMPILE failure of the kernel test binary: the current
//! capture/index surface in `abi.zig` (`introspect_snapshot_storage` +
//! `trace_snapshot_storage`, mutated under `observability_lock` while every
//! getter reads unlocked) cannot express a single one of these guarantees:
//!
//!   * D1/D3 — unsynchronized readers over mutable global snapshot storage:
//!     the getters read the same `ArrayListUnmanaged`/array the capturer
//!     overwrites. The new store publishes ONE immutable generation per
//!     capture (single allocation: refcount header + trailing records) with a
//!     single release-store to the publication slot; readers retain through
//!     an opaque generation-validated SNAPSHOT HANDLE and copy whole records
//!     out by value (I1, I2, I5).
//!   * D2 — UAF/read-after-realloc on capacity growth: a retained handle pins
//!     its generation by refcount; a later capture allocates a FRESH
//!     generation and can never free storage a reader still holds (I3, I4).
//!   * D4 — cross-record field mixing within one logical observation: every
//!     read resolves (handle → generation) once and copies the COMPLETE
//!     record while retained, so all fields of one observation come from one
//!     generation (I2, I5).
//!   * D5 — the advisory one-observer discipline becomes unenforceable
//!     behavior: every capture mints an independent retained generation;
//!     concurrent observers can never disturb each other (I6).
//!   * D6 — shutdown invalidating live readers: `shutdown` revokes the
//!     publication slot and reclaims only unretained generations; a retained
//!     generation stays fully valid until its last release (I7), and stale
//!     or revoked handles fail TYPED — never UAF, never aliasing a recycled
//!     slot's new generation (I8).
//!
//! Invariants pinned here (from the P0-12 specification): one capture = one
//! immutable generation (I1), retain before read (I2), writers never mutate
//! published storage (I3), reclaim at zero only (I4), no raw record pointer
//! crosses the public seam (I5), independent observer lifetimes via
//! per-owner ledgers (I6), shutdown safety (I7), typed stale handles (I8),
//! permanently-empty disabled behavior (I9), gate-off identical path (I10 —
//! these same tests run the code uncontended), transactional OOM (I11), and
//! TSan-clean concurrent capture/read/reset (I12).
//!
//! Aggregated into `src/runtime/concurrency/concurrency.zig`'s `test {}`
//! block per the test-aggregation guard
//! (`tools/test_aggregation_guard_test.zig` — the concurrency kernel subtree
//! answers to its own aggregator, never to `src/root.zig`).

const std = @import("std");
const testing = std.testing;

const introspection = @import("introspection.zig");
const trace_module = @import("trace.zig");
const process_module = @import("process.zig");
const pid_table_module = @import("pid_table.zig");

const observability = @import("observability.zig");
const ProcessListingStore = observability.ProcessListingStore;
const TraceStore = observability.TraceStore;
const SnapshotHandle = observability.SnapshotHandle;
const SnapshotLedger = observability.SnapshotLedger;

// ---------------------------------------------------------------------------
// Record factories — every field of a record derives from (marker, index),
// so a read that strays into ANOTHER generation (or tears two records) is
// detected by a plain whole-record equality check.
// ---------------------------------------------------------------------------

const states = [_]process_module.ProcessState{
    .embryo, .runnable, .running, .waiting, .blocking, .exiting,
};

fn listingRecord(marker: u64, index: usize) introspection.ProcessSnapshot {
    return .{
        .pid = .{
            .slot = @truncate(marker +% index),
            .generation = @truncate((marker >> 24) +% index),
            .model = .refcounted,
            .node = @truncate(marker >> 54),
        },
        .state = states[index % states.len],
        .mailbox_depth = index * 3 + 1,
        .heap_byte_count = @as(usize, @truncate(marker)) +% index,
        .last_suspend = null,
    };
}

fn traceRecord(marker: u64, index: usize) trace_module.TraceEventRecord {
    return .{
        .sequence = marker *% 8 +% index,
        .timestamp_nanoseconds = marker +% index,
        .kind = @enumFromInt(@as(u8, @truncate(index % 5)) + 1),
        .detail = @truncate(index),
        .pid_bits = marker,
        .peer_pid_bits = marker ^ 0xdead_beef_cafe_f00d,
    };
}

fn listingRecords(marker: u64, buffer: []introspection.ProcessSnapshot) []const introspection.ProcessSnapshot {
    for (buffer, 0..) |*record, index| record.* = listingRecord(marker, index);
    return buffer;
}

fn traceRecords(marker: u64, buffer: []trace_module.TraceEventRecord) []const trace_module.TraceEventRecord {
    for (buffer, 0..) |*record, index| record.* = traceRecord(marker, index);
    return buffer;
}

// ---------------------------------------------------------------------------
// I1/I5/I9 — round-trip, immutability of ONE capture, and totality.
// ---------------------------------------------------------------------------

test "publish then read: one capture is one immutable generation; out-of-range is typed-distinct from an invalid handle" {
    const store = try ProcessListingStore.create(testing.allocator);
    // A fresh store publishes the permanent EMPTY generation (I9): the
    // publication slot is never dangling.
    try testing.expectEqual(@as(usize, 1), store.liveGenerationCount());
    try testing.expectEqual(@as(usize, 0), store.openHandleCount());

    var buffer: [4]introspection.ProcessSnapshot = undefined;
    const records = listingRecords(0x1111_2222_3333_4444, &buffer);
    const handle = try store.publish(records);
    try testing.expect(handle.toBits() != SnapshotHandle.invalid.toBits());
    try testing.expectEqual(@as(usize, 1), store.openHandleCount());
    // The new generation replaced the empty publication: no accumulation.
    try testing.expectEqual(@as(usize, 1), store.liveGenerationCount());

    // Every record reads back EXACTLY as published — one capture, one
    // generation, whole-record copies by value (I1, I5).
    try testing.expectEqual(records.len, try store.recordCount(handle));
    for (records, 0..) |expected, index| {
        const observed = try store.recordAt(handle, index);
        try testing.expect(observed != null);
        try testing.expect(std.meta.eql(expected, observed.?));
    }
    // Past the immutable count: total null (T9), DISTINCT from an invalid
    // handle's typed failure (I8).
    try testing.expectEqual(@as(?introspection.ProcessSnapshot, null), try store.recordAt(handle, records.len));
    try testing.expectError(error.InvalidHandle, store.recordAt(SnapshotHandle.invalid, 0));
    try testing.expectError(error.InvalidHandle, store.recordCount(SnapshotHandle.invalid));

    try testing.expectEqual(.released, store.release(handle));
    try testing.expectEqual(@as(usize, 0), store.openHandleCount());
    // The publication slot still holds the generation (its own reference).
    try testing.expectEqual(@as(usize, 1), store.liveGenerationCount());
    store.shutdown();
}

test "an empty generation is first-class and total (I9)" {
    const store = try TraceStore.create(testing.allocator);
    const handle = try store.publish(&.{});
    try testing.expectEqual(@as(usize, 0), try store.recordCount(handle));
    try testing.expectEqual(@as(?trace_module.TraceEventRecord, null), try store.recordAt(handle, 0));
    try testing.expectEqual(.released, store.release(handle));
    store.shutdown();
}

// ---------------------------------------------------------------------------
// I3 — writers never mutate (or free) published storage: a retained
// generation is byte-stable across arbitrarily many later captures,
// INCLUDING captures that change the record count (the D2 realloc shape).
// ---------------------------------------------------------------------------

test "a retained generation is immutable across later publications, including count-changing ones" {
    const store = try ProcessListingStore.create(testing.allocator);

    var small_buffer: [2]introspection.ProcessSnapshot = undefined;
    const small = listingRecords(0xaaaa_0000_0000_0001, &small_buffer);
    const retained = try store.publish(small);

    // Force the "capacity growth" shape the old ArrayList storage UAF'd on:
    // publish many LARGER generations after the retain.
    var round: u64 = 0;
    while (round < 64) : (round += 1) {
        var big_buffer: [37]introspection.ProcessSnapshot = undefined;
        const big = listingRecords(0xbbbb_0000_0000_0000 +% round, &big_buffer);
        const handle = try store.publish(big);
        try testing.expectEqual(.released, store.release(handle));
    }

    // The retained generation answers with ITS OWN original bytes (I3).
    try testing.expectEqual(small.len, try store.recordCount(retained));
    for (small, 0..) |expected, index| {
        const observed = try store.recordAt(retained, index);
        try testing.expect(std.meta.eql(expected, observed.?));
    }
    try testing.expectEqual(.released, store.release(retained));
    store.shutdown();
}

// ---------------------------------------------------------------------------
// I8 — stale, released, and fabricated handles fail typed and NEVER alias a
// recycled slot's new generation (generational validation, the pid-table
// discipline).
// ---------------------------------------------------------------------------

test "stale, released, and fabricated handles fail typed and never alias a recycled slot's new generation" {
    const store = try TraceStore.create(testing.allocator);

    var first_buffer: [3]trace_module.TraceEventRecord = undefined;
    const first = traceRecords(0x1000, &first_buffer);
    const stale = try store.publish(first);
    try testing.expectEqual(.released, store.release(stale));

    // Released: typed failure on every read path, and double-release is
    // typed as well (never a fault, never a second free).
    try testing.expectError(error.InvalidHandle, store.recordCount(stale));
    try testing.expectError(error.InvalidHandle, store.recordAt(stale, 0));
    try testing.expectEqual(.invalid_handle, store.release(stale));

    // Cycle the table hard enough to reuse the same slot many times over;
    // the stale handle must NEVER resolve to any newer generation.
    var cycle: u64 = 0;
    while (cycle < 4096) : (cycle += 1) {
        var buffer: [1]trace_module.TraceEventRecord = undefined;
        const records = traceRecords(0x2000 +% cycle, &buffer);
        const handle = try store.publish(records);
        try testing.expectEqual(records[0], (try store.recordAt(handle, 0)).?);
        try testing.expectEqual(.released, store.release(handle));
    }
    try testing.expectError(error.InvalidHandle, store.recordCount(stale));
    try testing.expectError(error.InvalidHandle, store.recordAt(stale, 0));

    // Fabricated bits: the all-zero invalid handle and garbage words both
    // miss typed.
    try testing.expectError(error.InvalidHandle, store.recordCount(.fromBits(0)));
    try testing.expectError(error.InvalidHandle, store.recordCount(.fromBits(std.math.maxInt(u64))));
    try testing.expectError(error.InvalidHandle, store.recordAt(.fromBits(0xffff_ffff_0000_0001), 0));

    store.shutdown();
}

// ---------------------------------------------------------------------------
// I11 — transactional OOM: a failed publish leaves the previously published
// generation intact and observable; nothing partial is ever published.
// ---------------------------------------------------------------------------

test "transactional OOM: a failed publish leaves the previously published generation intact and observable" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    const allocator = failing.allocator();

    // create itself is transactional: immediate OOM yields no store at all.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, ProcessListingStore.create(allocator));
    failing.fail_index = std.math.maxInt(usize);

    const store = try ProcessListingStore.create(allocator);
    var first_buffer: [2]introspection.ProcessSnapshot = undefined;
    const first = listingRecords(0x5000, &first_buffer);
    const retained = try store.publish(first);
    const generations_before = store.liveGenerationCount();

    // Fail the very next allocation (the new generation block): the publish
    // fails TYPED and the previously published generation stays published.
    failing.fail_index = failing.alloc_index;
    var second_buffer: [5]introspection.ProcessSnapshot = undefined;
    const second = listingRecords(0x6000, &second_buffer);
    try testing.expectError(error.OutOfMemory, store.publish(second));
    failing.fail_index = std.math.maxInt(usize);

    // No partial publication: generation accounting is untouched, the
    // retained handle still reads the first generation's exact bytes, and
    // the store recovers fully once the allocator does.
    try testing.expectEqual(generations_before, store.liveGenerationCount());
    try testing.expectEqual(first.len, try store.recordCount(retained));
    for (first, 0..) |expected, index| {
        try testing.expect(std.meta.eql(expected, (try store.recordAt(retained, index)).?));
    }
    const recovered = try store.publish(second);
    try testing.expectEqual(second.len, try store.recordCount(recovered));
    try testing.expectEqual(.released, store.release(recovered));
    try testing.expectEqual(.released, store.release(retained));
    store.shutdown();
}

// ---------------------------------------------------------------------------
// Bounded publication (writer never blocks behind readers): a long-lived
// retain adds EXACTLY one live generation no matter how many captures race
// past it; writers complete without waiting on the reader.
// ---------------------------------------------------------------------------

test "publication is bounded: a held handle never accumulates generations and never blocks the writer" {
    const store = try ProcessListingStore.create(testing.allocator);

    var held_buffer: [3]introspection.ProcessSnapshot = undefined;
    const held = try store.publish(listingRecords(0x7000, &held_buffer));

    var round: u64 = 0;
    while (round < 1000) : (round += 1) {
        var buffer: [6]introspection.ProcessSnapshot = undefined;
        const handle = try store.publish(listingRecords(0x8000 +% round, &buffer));
        try testing.expectEqual(.released, store.release(handle));
        // Exactly: the held generation + the current publication. The
        // superseded publication was reclaimed at refcount zero (I4) with
        // no writer ever waiting on the held reader.
        try testing.expectEqual(@as(usize, 2), store.liveGenerationCount());
        try testing.expectEqual(@as(usize, 1), store.openHandleCount());
    }

    try testing.expectEqual(.released, store.release(held));
    try testing.expectEqual(@as(usize, 1), store.liveGenerationCount());
    store.shutdown();
}

// ---------------------------------------------------------------------------
// I7 — shutdown safety: shutdown revokes the publication slot and reclaims
// only unretained generations; a retained handle stays FULLY valid until
// its last release, after which the store's storage self-frees (the
// generation header carries its allocator).
// ---------------------------------------------------------------------------

test "shutdown revokes the publication; a retained handle stays valid until its last release" {
    const store = try ProcessListingStore.create(testing.allocator);

    var buffer: [4]introspection.ProcessSnapshot = undefined;
    const records = listingRecords(0x9000, &buffer);
    const retained = try store.publish(records);
    try testing.expectEqual(@as(usize, 1), store.liveGenerationCount());

    store.shutdown();

    // Retained across shutdown: every read still returns the generation's
    // original bytes (I7) — while NEW captures fail typed (I7/I11) and
    // publish nothing partial.
    try testing.expectEqual(@as(usize, 1), store.liveGenerationCount());
    try testing.expectEqual(records.len, try store.recordCount(retained));
    for (records, 0..) |expected, index| {
        try testing.expect(std.meta.eql(expected, (try store.recordAt(retained, index)).?));
    }
    try testing.expectError(error.Shutdown, store.publish(records));
    try testing.expectError(error.Shutdown, store.resetPublication());
    try testing.expectEqual(@as(usize, 1), store.liveGenerationCount());

    // The last release reclaims the generation AND the store's own storage
    // (testing.allocator's leak check proves the self-free happened).
    try testing.expectEqual(.released, store.release(retained));
}

test "shutdown with no open handles reclaims everything immediately" {
    const store = try TraceStore.create(testing.allocator);
    var buffer: [2]trace_module.TraceEventRecord = undefined;
    const handle = try store.publish(traceRecords(0xa000, &buffer));
    try testing.expectEqual(.released, store.release(handle));
    // Only the publication slot's reference remains; shutdown drops it and
    // the store self-frees (leak check on testing.allocator).
    store.shutdown();
}

// ---------------------------------------------------------------------------
// I6 — independent observer lifetimes: per-owner ledgers (the PCB teardown
// drain hook, mirroring the blob ledger) release exactly the drained
// owner's handles; a concurrent observer's generation is untouched.
// ---------------------------------------------------------------------------

test "per-owner snapshot ledgers drain independently: one observer's teardown never invalidates another's generation" {
    const store = try ProcessListingStore.create(testing.allocator);
    var victim_ledger: SnapshotLedger = .empty;
    var survivor_ledger: SnapshotLedger = .empty;

    var victim_buffer: [3]introspection.ProcessSnapshot = undefined;
    const victim_records = listingRecords(0xb000, &victim_buffer);
    const victim_handle = try store.publish(victim_records);
    try victim_ledger.append(testing.allocator, victim_handle.toBits());

    var survivor_buffer: [2]introspection.ProcessSnapshot = undefined;
    const survivor_records = listingRecords(0xc000, &survivor_buffer);
    const survivor_handle = try store.publish(survivor_records);
    try survivor_ledger.append(testing.allocator, survivor_handle.toBits());

    // PCB teardown of the "victim" process: its — and ONLY its — retained
    // generation is released (I6).
    store.releaseAllOwned(&victim_ledger);
    try testing.expectEqual(@as(u32, 0), victim_ledger.ownedCount());
    try testing.expectError(error.InvalidHandle, store.recordCount(victim_handle));

    // The survivor's generation is fully intact, byte-exact.
    try testing.expectEqual(survivor_records.len, try store.recordCount(survivor_handle));
    for (survivor_records, 0..) |expected, index| {
        try testing.expect(std.meta.eql(expected, (try store.recordAt(survivor_handle, index)).?));
    }
    try testing.expectEqual(@as(usize, 1), store.openHandleCount());

    store.releaseAllOwned(&survivor_ledger);
    try testing.expectEqual(@as(usize, 0), store.openHandleCount());
    store.shutdown();
}

// ---------------------------------------------------------------------------
// Trace reset semantics: reset installs a fresh EMPTY generation as the
// publication; retained readers keep their old generation untouched.
// ---------------------------------------------------------------------------

test "trace reset installs an empty generation; retained readers keep their old generation" {
    const store = try TraceStore.create(testing.allocator);

    var buffer: [6]trace_module.TraceEventRecord = undefined;
    const records = traceRecords(0xd000, &buffer);
    const retained = try store.publish(records);

    try store.resetPublication();
    // The superseded publication was reclaimed except for the retained
    // reference; the new publication is the empty generation.
    try testing.expectEqual(@as(usize, 2), store.liveGenerationCount());

    // The retained reader still sees the PRE-reset generation: complete,
    // byte-exact, sequences strictly monotone within it.
    try testing.expectEqual(records.len, try store.recordCount(retained));
    var previous_sequence: u64 = 0;
    for (records, 0..) |expected, index| {
        const observed = (try store.recordAt(retained, index)).?;
        try testing.expect(std.meta.eql(expected, observed));
        if (index > 0) try testing.expect(previous_sequence < observed.sequence);
        previous_sequence = observed.sequence;
    }

    // A post-reset capture observes only the fresh window.
    var fresh_buffer: [2]trace_module.TraceEventRecord = undefined;
    const fresh = traceRecords(0xe000, &fresh_buffer);
    const fresh_handle = try store.publish(fresh);
    try testing.expectEqual(fresh.len, try store.recordCount(fresh_handle));

    try testing.expectEqual(.released, store.release(fresh_handle));
    try testing.expectEqual(.released, store.release(retained));
    store.shutdown();
}

// ---------------------------------------------------------------------------
// I2/I5/I12 — concurrent capture/read/reset stress (TSan cell): readers
// must only ever observe whole, single-generation records. Each worker
// publishes generations whose every field derives from a per-iteration
// marker, then reads its own handle back and asserts whole-record equality
// with EXACTLY what it published — any torn read, mixed-generation record,
// or stale-generation alias increments the shared failure count.
// ---------------------------------------------------------------------------

const stress_iterations: usize = 200;
const stress_record_count: usize = 8;

fn listingStressWorker(store: *ProcessListingStore, seed: u64, failures: *std.atomic.Value(u32)) void {
    var marker = seed *% 0x9E37_79B9_7F4A_7C15;
    var iteration: usize = 0;
    while (iteration < stress_iterations) : (iteration += 1) {
        marker +%= 0x9E37_79B9_7F4A_7C15;
        var buffer: [stress_record_count]introspection.ProcessSnapshot = undefined;
        const records = listingRecords(marker, &buffer);
        const handle = store.publish(records) catch {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        const count = store.recordCount(handle) catch {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        if (count != stress_record_count) _ = failures.fetchAdd(1, .monotonic);
        for (0..stress_record_count) |index| {
            const observed = store.recordAt(handle, index) catch {
                _ = failures.fetchAdd(1, .monotonic);
                break;
            } orelse {
                _ = failures.fetchAdd(1, .monotonic);
                break;
            };
            if (!std.meta.eql(records[index], observed)) _ = failures.fetchAdd(1, .monotonic);
        }
        if (store.release(handle) != .released) _ = failures.fetchAdd(1, .monotonic);
    }
}

fn traceStressWorker(store: *TraceStore, seed: u64, failures: *std.atomic.Value(u32)) void {
    var marker = seed *% 0xC2B2_AE3D_27D4_EB4F;
    var iteration: usize = 0;
    while (iteration < stress_iterations) : (iteration += 1) {
        marker +%= 0xC2B2_AE3D_27D4_EB4F;
        var buffer: [stress_record_count]trace_module.TraceEventRecord = undefined;
        const records = traceRecords(marker, &buffer);
        const handle = store.publish(records) catch {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        var previous_sequence: u64 = 0;
        for (0..stress_record_count) |index| {
            const observed = store.recordAt(handle, index) catch {
                _ = failures.fetchAdd(1, .monotonic);
                break;
            } orelse {
                _ = failures.fetchAdd(1, .monotonic);
                break;
            };
            if (!std.meta.eql(records[index], observed)) _ = failures.fetchAdd(1, .monotonic);
            // Sequence numbers are strictly monotone WITHIN one retained
            // trace generation (the T5 invariant).
            if (index > 0 and previous_sequence >= observed.sequence) _ = failures.fetchAdd(1, .monotonic);
            previous_sequence = observed.sequence;
        }
        if (store.release(handle) != .released) _ = failures.fetchAdd(1, .monotonic);
    }
}

fn traceResetWorker(store: *TraceStore, rounds: usize, failures: *std.atomic.Value(u32)) void {
    var round: usize = 0;
    while (round < rounds) : (round += 1) {
        store.resetPublication() catch {
            _ = failures.fetchAdd(1, .monotonic);
        };
    }
}

test "concurrent publish/read/reset stress: readers observe only whole single-generation records" {
    const listing_store = try ProcessListingStore.create(testing.allocator);
    const trace_store = try TraceStore.create(testing.allocator);
    var failures = std.atomic.Value(u32).init(0);

    var listing_threads: [3]std.Thread = undefined;
    for (&listing_threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, listingStressWorker, .{ listing_store, 0x10 + index, &failures });
    }
    var trace_threads: [3]std.Thread = undefined;
    for (&trace_threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, traceStressWorker, .{ trace_store, 0x20 + index, &failures });
    }
    const reset_thread = try std.Thread.spawn(.{}, traceResetWorker, .{ trace_store, 60, &failures });

    for (listing_threads) |thread| thread.join();
    for (trace_threads) |thread| thread.join();
    reset_thread.join();

    try testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    // Every handle was released; only the publication slots' generations
    // remain (reclaim at zero only, I4 — under cross-thread churn).
    try testing.expectEqual(@as(usize, 0), listing_store.openHandleCount());
    try testing.expectEqual(@as(usize, 0), trace_store.openHandleCount());
    try testing.expectEqual(@as(usize, 1), listing_store.liveGenerationCount());
    try testing.expectEqual(@as(usize, 1), trace_store.liveGenerationCount());
    listing_store.shutdown();
    trace_store.shutdown();
}
