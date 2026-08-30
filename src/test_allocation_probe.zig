//! Shared test-only allocator observation and failure-injection support.

const std = @import("std");
const test_child_process = @import("test_child_process.zig");

const Allocator = std.mem.Allocator;

/// Wraps a backing allocator with deterministic, allocation-free observation.
///
/// The probe is test-only and not thread-safe. Observation counters can be
/// reset independently of the lifetime balance so callers can inspect one
/// operation while retaining allocations created by an earlier operation.
pub const AllocationProbe = struct {
    backing_allocator: Allocator,
    policy: Policy = .{},
    allocation_attempt_count: usize = 0,
    allocation_count: usize = 0,
    allocation_request_byte_count: usize = 0,
    largest_allocation_request_bytes: usize = 0,
    resize_attempt_count: usize = 0,
    resize_count: usize = 0,
    remap_attempt_count: usize = 0,
    remap_count: usize = 0,
    free_count: usize = 0,
    forced_growth_rejection_count: usize = 0,
    decision_prefix_consumed_count: usize = 0,
    trace_recorded_entry_count: usize = 0,
    trace_dropped_entry_count: usize = 0,
    injected_failure: bool = false,
    outstanding_allocation_count: usize = 0,
    outstanding_byte_count: usize = 0,

    /// One deterministic decision for a failable allocator operation.
    pub const Decision = enum {
        pass,
        reject,
    };

    /// The allocator operation represented by one trace entry.
    pub const OperationKind = enum {
        allocation,
        resize,
        remap,
        free,
    };

    /// The semantic outcome represented by one trace entry.
    pub const OperationOutcome = enum {
        success,
        injected_rejection,
        forced_growth_rejection,
        policy_rejection,
        backing_rejection,
    };

    /// One ordered allocator operation and its semantic outcome.
    pub const TraceEntry = struct {
        kind: OperationKind,
        outcome: OperationOutcome,
    };

    /// Controls one observation interval.
    ///
    /// `decision_prefix` supplies one decision for each allocation, resize, or
    /// remap attempt until the prefix is exhausted; later attempts pass through.
    /// The probe borrows this immutable slice and optional mutable trace storage
    /// until the next `beginObservation` call. Callers must keep both alive and
    /// must not mutate the decision prefix during that interval.
    ///
    /// A decision prefix cannot be combined with broad rejection or forced
    /// relocation, and those two rejection policies cannot be combined with
    /// each other. Each already determines rejection and exposes its distinct
    /// outcome through the trace. Rejecting memory changes makes
    /// allocation, resize, and remap fail and traps if the client attempts to
    /// free existing storage. Forced relocation rejects growth through both
    /// resize and remap so the allocator client must use allocate-copy-free.
    pub const Policy = struct {
        reject_memory_changes: bool = false,
        decision_prefix: []const Decision = &.{},
        force_growth_relocation: bool = false,
        trace_storage: ?[]TraceEntry = null,
    };

    /// Exact outstanding ownership retained through the wrapped allocator.
    pub const Balance = struct {
        allocation_count: usize = 0,
        byte_count: usize = 0,
    };

    /// Immutable copy of one observation interval and the lifetime balance.
    ///
    /// Trace entries remain in caller-owned storage and are exposed separately
    /// by `operationTrace`; this value contains only copied counters and state.
    pub const Snapshot = struct {
        entry_attempt_count: usize = 0,
        failable_operation_attempt_count: usize = 0,
        allocation_attempt_count: usize = 0,
        allocation_count: usize = 0,
        allocation_request_byte_count: usize = 0,
        largest_allocation_request_bytes: usize = 0,
        resize_attempt_count: usize = 0,
        resize_count: usize = 0,
        remap_attempt_count: usize = 0,
        remap_count: usize = 0,
        free_count: usize = 0,
        forced_growth_rejection_count: usize = 0,
        decision_prefix_consumed_count: usize = 0,
        unused_decision_count: usize = 0,
        trace_recorded_entry_count: usize = 0,
        trace_dropped_entry_count: usize = 0,
        trace_truncated: bool = false,
        injected_failure: bool = false,
        balance: Balance = .{},
    };

    /// Creates an idle probe around `backing_allocator`.
    pub fn init(backing_allocator: Allocator) AllocationProbe {
        return .{ .backing_allocator = backing_allocator };
    }

    /// Returns the allocator interface whose operations the probe observes.
    pub fn allocator(self: *AllocationProbe) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    /// Starts a new observation interval while preserving owned allocations.
    pub fn beginObservation(self: *AllocationProbe, policy: Policy) void {
        if (policy.reject_memory_changes and policy.force_growth_relocation) {
            @panic("allocation probe rejection policies conflict");
        }
        if (policy.decision_prefix.len != 0 and
            (policy.reject_memory_changes or policy.force_growth_relocation))
        {
            @panic("allocation probe decision prefix conflicts with rejection policy");
        }

        self.policy = policy;
        self.allocation_attempt_count = 0;
        self.allocation_count = 0;
        self.allocation_request_byte_count = 0;
        self.largest_allocation_request_bytes = 0;
        self.resize_attempt_count = 0;
        self.resize_count = 0;
        self.remap_attempt_count = 0;
        self.remap_count = 0;
        self.free_count = 0;
        self.forced_growth_rejection_count = 0;
        self.decision_prefix_consumed_count = 0;
        self.trace_recorded_entry_count = 0;
        self.trace_dropped_entry_count = 0;
        self.injected_failure = false;
    }

    /// Returns an immutable value containing current observation counters.
    pub fn snapshot(self: *const AllocationProbe) Snapshot {
        const failable_operation_attempt_count = self.failableOperationAttemptCount();
        return .{
            .entry_attempt_count = addExact(
                failable_operation_attempt_count,
                self.free_count,
            ),
            .failable_operation_attempt_count = failable_operation_attempt_count,
            .allocation_attempt_count = self.allocation_attempt_count,
            .allocation_count = self.allocation_count,
            .allocation_request_byte_count = self.allocation_request_byte_count,
            .largest_allocation_request_bytes = self.largest_allocation_request_bytes,
            .resize_attempt_count = self.resize_attempt_count,
            .resize_count = self.resize_count,
            .remap_attempt_count = self.remap_attempt_count,
            .remap_count = self.remap_count,
            .free_count = self.free_count,
            .forced_growth_rejection_count = self.forced_growth_rejection_count,
            .decision_prefix_consumed_count = self.decision_prefix_consumed_count,
            .unused_decision_count = self.policy.decision_prefix.len -
                self.decision_prefix_consumed_count,
            .trace_recorded_entry_count = self.trace_recorded_entry_count,
            .trace_dropped_entry_count = self.trace_dropped_entry_count,
            .trace_truncated = self.trace_dropped_entry_count != 0,
            .injected_failure = self.injected_failure,
            .balance = self.balance(),
        };
    }

    /// Returns the recorded prefix in the caller-owned trace storage.
    ///
    /// This read-only view is valid only while that storage remains alive and
    /// until its owner mutates it or begins another observation interval.
    pub fn operationTrace(self: *const AllocationProbe) []const TraceEntry {
        const storage = self.policy.trace_storage orelse return &.{};
        return storage[0..self.trace_recorded_entry_count];
    }

    /// Returns exact outstanding allocation and byte counts.
    pub fn balance(self: *const AllocationProbe) Balance {
        return .{
            .allocation_count = self.outstanding_allocation_count,
            .byte_count = self.outstanding_byte_count,
        };
    }

    fn addExact(left: usize, right: usize) usize {
        return std.math.add(usize, left, right) catch
            @panic("allocation probe counter overflow");
    }

    fn increment(counter: *usize) void {
        counter.* = addExact(counter.*, 1);
    }

    fn failableOperationAttemptCount(self: *const AllocationProbe) usize {
        return addExact(
            addExact(
                self.allocation_attempt_count,
                self.resize_attempt_count,
            ),
            self.remap_attempt_count,
        );
    }

    fn recordFailableOperation(
        self: *AllocationProbe,
        operation: OperationKind,
    ) bool {
        switch (operation) {
            .allocation => increment(&self.allocation_attempt_count),
            .resize => increment(&self.resize_attempt_count),
            .remap => increment(&self.remap_attempt_count),
            .free => unreachable,
        }

        if (self.decision_prefix_consumed_count ==
            self.policy.decision_prefix.len)
        {
            return false;
        }

        const decision = self.policy.decision_prefix[
            self.decision_prefix_consumed_count
        ];
        increment(&self.decision_prefix_consumed_count);
        const should_reject = decision == .reject;
        self.injected_failure = self.injected_failure or should_reject;
        return should_reject;
    }

    fn recordTrace(
        self: *AllocationProbe,
        kind: OperationKind,
        outcome: OperationOutcome,
    ) void {
        const storage = self.policy.trace_storage orelse return;
        if (self.trace_recorded_entry_count == storage.len) {
            increment(&self.trace_dropped_entry_count);
            return;
        }

        storage[self.trace_recorded_entry_count] = .{
            .kind = kind,
            .outcome = outcome,
        };
        increment(&self.trace_recorded_entry_count);
    }

    fn recordAllocationRequest(
        self: *AllocationProbe,
        requested_byte_count: usize,
    ) void {
        self.allocation_request_byte_count = addExact(
            self.allocation_request_byte_count,
            requested_byte_count,
        );
        self.largest_allocation_request_bytes = @max(
            self.largest_allocation_request_bytes,
            requested_byte_count,
        );
    }

    fn replaceOutstandingByteCount(
        self: *AllocationProbe,
        old_byte_count: usize,
        new_byte_count: usize,
    ) void {
        if (self.outstanding_byte_count < old_byte_count) {
            @panic("allocation probe byte accounting underflow");
        }
        self.outstanding_byte_count = addExact(
            self.outstanding_byte_count - old_byte_count,
            new_byte_count,
        );
    }

    fn alloc(
        context: *anyopaque,
        length: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *AllocationProbe = @ptrCast(@alignCast(context));
        const injected_failure = self.recordFailableOperation(.allocation);
        self.recordAllocationRequest(length);
        if (injected_failure) {
            self.recordTrace(.allocation, .injected_rejection);
            return null;
        }
        if (self.policy.reject_memory_changes) {
            self.recordTrace(.allocation, .policy_rejection);
            return null;
        }

        const pointer = self.backing_allocator.rawAlloc(
            length,
            alignment,
            return_address,
        ) orelse {
            self.recordTrace(.allocation, .backing_rejection);
            return null;
        };
        increment(&self.allocation_count);
        increment(&self.outstanding_allocation_count);
        self.outstanding_byte_count = addExact(
            self.outstanding_byte_count,
            length,
        );
        self.recordTrace(.allocation, .success);
        return pointer;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_length: usize,
        return_address: usize,
    ) bool {
        const self: *AllocationProbe = @ptrCast(@alignCast(context));
        const injected_failure = self.recordFailableOperation(.resize);
        if (injected_failure) {
            self.recordTrace(.resize, .injected_rejection);
            return false;
        }
        if (self.policy.reject_memory_changes) {
            self.recordTrace(.resize, .policy_rejection);
            return false;
        }
        if (self.policy.force_growth_relocation and new_length > memory.len) {
            increment(&self.forced_growth_rejection_count);
            self.recordTrace(.resize, .forced_growth_rejection);
            return false;
        }
        if (!self.backing_allocator.rawResize(
            memory,
            alignment,
            new_length,
            return_address,
        )) {
            self.recordTrace(.resize, .backing_rejection);
            return false;
        }

        increment(&self.resize_count);
        self.replaceOutstandingByteCount(memory.len, new_length);
        self.recordTrace(.resize, .success);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_length: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *AllocationProbe = @ptrCast(@alignCast(context));
        const injected_failure = self.recordFailableOperation(.remap);
        if (injected_failure) {
            self.recordTrace(.remap, .injected_rejection);
            return null;
        }
        if (self.policy.reject_memory_changes) {
            self.recordTrace(.remap, .policy_rejection);
            return null;
        }
        if (self.policy.force_growth_relocation and new_length > memory.len) {
            increment(&self.forced_growth_rejection_count);
            self.recordTrace(.remap, .forced_growth_rejection);
            return null;
        }
        const pointer = self.backing_allocator.rawRemap(
            memory,
            alignment,
            new_length,
            return_address,
        ) orelse {
            self.recordTrace(.remap, .backing_rejection);
            return null;
        };

        increment(&self.remap_count);
        self.replaceOutstandingByteCount(memory.len, new_length);
        self.recordTrace(.remap, .success);
        return pointer;
    }

    fn free(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *AllocationProbe = @ptrCast(@alignCast(context));
        increment(&self.free_count);
        if (self.policy.reject_memory_changes) {
            self.recordTrace(.free, .policy_rejection);
            @panic("allocation probe observed a forbidden free");
        }
        if (self.outstanding_allocation_count == 0 or
            self.outstanding_byte_count < memory.len)
        {
            @panic("allocation probe free accounting underflow");
        }

        self.outstanding_allocation_count -= 1;
        self.outstanding_byte_count -= memory.len;
        self.backing_allocator.rawFree(memory, alignment, return_address);
        self.recordTrace(.free, .success);
    }
};

const byte_alignment = std.mem.Alignment.of(u8);

fn rawAllocate(allocator: Allocator, byte_count: usize) ![]u8 {
    const pointer = allocator.rawAlloc(
        byte_count,
        byte_alignment,
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    return pointer[0..byte_count];
}

test "AllocationProbe records successful allocation resize remap and free operations" {
    var backing_storage: [128]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();
    var trace_storage: [4]AllocationProbe.TraceEntry = undefined;
    probe.beginObservation(.{ .trace_storage = &trace_storage });

    var memory = try rawAllocate(allocator, 8);
    const allocation_snapshot = probe.snapshot();

    try std.testing.expectEqual(@as(usize, 1), allocation_snapshot.entry_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), allocation_snapshot.failable_operation_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), allocation_snapshot.allocation_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), allocation_snapshot.allocation_count);
    try std.testing.expectEqual(@as(usize, 8), allocation_snapshot.allocation_request_byte_count);
    try std.testing.expectEqual(@as(usize, 8), allocation_snapshot.largest_allocation_request_bytes);
    try std.testing.expectEqual(AllocationProbe.Balance{
        .allocation_count = 1,
        .byte_count = 8,
    }, allocation_snapshot.balance);

    try std.testing.expect(allocator.rawResize(
        memory,
        byte_alignment,
        16,
        @returnAddress(),
    ));
    memory = memory.ptr[0..16];

    const remapped_pointer = allocator.rawRemap(
        memory,
        byte_alignment,
        24,
        @returnAddress(),
    ) orelse return error.OutOfMemory;
    memory = remapped_pointer[0..24];

    const growth_snapshot = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 3), growth_snapshot.entry_attempt_count);
    try std.testing.expectEqual(@as(usize, 3), growth_snapshot.failable_operation_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), growth_snapshot.resize_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), growth_snapshot.resize_count);
    try std.testing.expectEqual(@as(usize, 1), growth_snapshot.remap_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), growth_snapshot.remap_count);
    try std.testing.expectEqual(AllocationProbe.Balance{
        .allocation_count = 1,
        .byte_count = 24,
    }, growth_snapshot.balance);

    // Snapshots are values and remain unchanged after later operations.
    try std.testing.expectEqual(@as(usize, 1), allocation_snapshot.entry_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), allocation_snapshot.trace_recorded_entry_count);
    try std.testing.expectEqual(@as(usize, 8), allocation_snapshot.balance.byte_count);

    allocator.rawFree(memory, byte_alignment, @returnAddress());
    const final_snapshot = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 4), final_snapshot.entry_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), final_snapshot.free_count);
    try std.testing.expectEqualSlices(
        AllocationProbe.TraceEntry,
        &.{
            .{ .kind = .allocation, .outcome = .success },
            .{ .kind = .resize, .outcome = .success },
            .{ .kind = .remap, .outcome = .success },
            .{ .kind = .free, .outcome = .success },
        },
        probe.operationTrace(),
    );
    try std.testing.expectEqual(AllocationProbe.Balance{}, final_snapshot.balance);

    probe.beginObservation(.{});
    try std.testing.expectEqual(AllocationProbe.Snapshot{}, probe.snapshot());
}

test "AllocationProbe injects failures through an ordered decision prefix" {
    var backing_storage: [128]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();

    const resize_rejection = [_]AllocationProbe.Decision{ .pass, .reject };
    probe.beginObservation(.{ .decision_prefix = &resize_rejection });
    const first = try rawAllocate(allocator, 4);
    try std.testing.expect(!allocator.rawResize(
        first,
        byte_alignment,
        8,
        @returnAddress(),
    ));
    const second = try rawAllocate(allocator, 6);

    const operation_failure = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 3), operation_failure.failable_operation_attempt_count);
    try std.testing.expectEqual(@as(usize, 2), operation_failure.allocation_attempt_count);
    try std.testing.expectEqual(@as(usize, 2), operation_failure.allocation_count);
    try std.testing.expectEqual(@as(usize, 1), operation_failure.resize_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), operation_failure.resize_count);
    try std.testing.expectEqual(resize_rejection.len, operation_failure.decision_prefix_consumed_count);
    try std.testing.expect(operation_failure.injected_failure);
    try std.testing.expectEqual(AllocationProbe.Balance{
        .allocation_count = 2,
        .byte_count = 10,
    }, operation_failure.balance);

    allocator.rawFree(second, byte_alignment, @returnAddress());
    allocator.rawFree(first, byte_alignment, @returnAddress());

    probe.beginObservation(.{});
    try std.testing.expectEqual(AllocationProbe.Snapshot{}, probe.snapshot());

    const allocation_rejection = [_]AllocationProbe.Decision{ .pass, .pass, .reject };
    var allocation_rejection_trace: [4]AllocationProbe.TraceEntry = undefined;
    probe.beginObservation(.{
        .decision_prefix = &allocation_rejection,
        .trace_storage = &allocation_rejection_trace,
    });
    const retained = try rawAllocate(allocator, 5);
    try std.testing.expect(allocator.rawResize(
        retained,
        byte_alignment,
        7,
        @returnAddress(),
    ));
    const rejected = allocator.rawAlloc(9, byte_alignment, @returnAddress());
    try std.testing.expectEqual(@as(?[*]u8, null), rejected);

    const allocation_failure = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 3), allocation_failure.failable_operation_attempt_count);
    try std.testing.expectEqual(@as(usize, 2), allocation_failure.allocation_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), allocation_failure.allocation_count);
    try std.testing.expectEqual(@as(usize, 14), allocation_failure.allocation_request_byte_count);
    try std.testing.expectEqual(@as(usize, 9), allocation_failure.largest_allocation_request_bytes);
    try std.testing.expectEqual(allocation_rejection.len, allocation_failure.decision_prefix_consumed_count);
    try std.testing.expect(allocation_failure.injected_failure);
    try std.testing.expectEqual(AllocationProbe.Balance{
        .allocation_count = 1,
        .byte_count = 7,
    }, allocation_failure.balance);

    allocator.rawFree(retained.ptr[0..7], byte_alignment, @returnAddress());
    try std.testing.expectEqualSlices(
        AllocationProbe.TraceEntry,
        &.{
            .{ .kind = .allocation, .outcome = .success },
            .{ .kind = .resize, .outcome = .success },
            .{ .kind = .allocation, .outcome = .injected_rejection },
            .{ .kind = .free, .outcome = .success },
        },
        probe.operationTrace(),
    );
    try std.testing.expectEqual(AllocationProbe.Balance{}, probe.balance());
}

test "AllocationProbe rejects memory changes without changing existing balance" {
    var backing_storage: [64]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();

    const retained = try rawAllocate(allocator, 8);
    const retained_balance = probe.balance();
    var trace_storage: [3]AllocationProbe.TraceEntry = undefined;
    probe.beginObservation(.{
        .reject_memory_changes = true,
        .trace_storage = &trace_storage,
    });

    try std.testing.expectEqual(
        @as(?[*]u8, null),
        allocator.rawAlloc(3, byte_alignment, @returnAddress()),
    );
    try std.testing.expect(!allocator.rawResize(
        retained,
        byte_alignment,
        16,
        @returnAddress(),
    ));
    try std.testing.expectEqual(
        @as(?[*]u8, null),
        allocator.rawRemap(
            retained,
            byte_alignment,
            16,
            @returnAddress(),
        ),
    );

    const snapshot = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 3), snapshot.failable_operation_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.allocation_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.allocation_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.resize_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.resize_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.remap_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.remap_count);
    try std.testing.expect(!snapshot.injected_failure);
    try std.testing.expectEqualSlices(
        AllocationProbe.TraceEntry,
        &.{
            .{ .kind = .allocation, .outcome = .policy_rejection },
            .{ .kind = .resize, .outcome = .policy_rejection },
            .{ .kind = .remap, .outcome = .policy_rejection },
        },
        probe.operationTrace(),
    );
    try std.testing.expectEqual(retained_balance, snapshot.balance);

    probe.beginObservation(.{});
    try std.testing.expectEqual(retained_balance, probe.balance());
    try std.testing.expectEqual(AllocationProbe.Snapshot{
        .balance = retained_balance,
    }, probe.snapshot());
    allocator.rawFree(retained, byte_alignment, @returnAddress());
}

const forbidden_free_child_label =
    "AllocationProbe child traps a forbidden free";

// This child must terminate inside AllocationProbe.free. The parent test below
// is the retained assertion for a branch that cannot return to this process.
test "AllocationProbe child traps a forbidden free" {
    const child_name = test_child_process.exactTestName(
        @This(),
        forbidden_free_child_label,
    );
    try test_child_process.requireExactChild(child_name);

    var backing_storage: [32]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();
    const retained = try rawAllocate(allocator, 8);

    probe.beginObservation(.{ .reject_memory_changes = true });
    allocator.rawFree(retained, byte_alignment, @returnAddress());
    return error.ForbiddenFreeDidNotTrap;
}

test "AllocationProbe contains and observes the forbidden free guard" {
    if (comptime !test_child_process.supported) return error.SkipZigTest;

    const child_name = test_child_process.exactTestName(
        @This(),
        forbidden_free_child_label,
    );
    var result = try test_child_process.runExact(
        std.testing.allocator,
        child_name,
        .{ .timeout = .fromSeconds(10) },
    );
    defer result.deinit(std.testing.allocator);

    const term = switch (result.outcome) {
        .abnormal => |abnormal| switch (abnormal) {
            .terminated => |term| term,
            else => return error.UnexpectedContainedOutcome,
        },
        .completed => return error.ForbiddenFreeDidNotTrap,
    };
    switch (term) {
        .exited => |code| try std.testing.expect(code != 0),
        .signal, .stopped, .unknown => {},
    }
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            result.stderr,
            "allocation probe observed a forbidden free",
        ) != null,
    );
}

test "AllocationProbe forces growth relocation while permitting shrink" {
    var backing_storage: [64]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();

    var retained = try rawAllocate(allocator, 8);
    var trace_storage: [3]AllocationProbe.TraceEntry = undefined;
    probe.beginObservation(.{
        .force_growth_relocation = true,
        .trace_storage = &trace_storage,
    });

    try std.testing.expect(!allocator.rawResize(
        retained,
        byte_alignment,
        16,
        @returnAddress(),
    ));
    try std.testing.expectEqual(
        @as(?[*]u8, null),
        allocator.rawRemap(
            retained,
            byte_alignment,
            16,
            @returnAddress(),
        ),
    );
    try std.testing.expect(allocator.rawResize(
        retained,
        byte_alignment,
        4,
        @returnAddress(),
    ));
    retained = retained.ptr[0..4];

    const snapshot = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 2), snapshot.resize_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.resize_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.remap_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.remap_count);
    try std.testing.expectEqual(@as(usize, 2), snapshot.forced_growth_rejection_count);
    try std.testing.expect(!snapshot.injected_failure);
    try std.testing.expectEqualSlices(
        AllocationProbe.TraceEntry,
        &.{
            .{ .kind = .resize, .outcome = .forced_growth_rejection },
            .{ .kind = .remap, .outcome = .forced_growth_rejection },
            .{ .kind = .resize, .outcome = .success },
        },
        probe.operationTrace(),
    );
    try std.testing.expectEqual(AllocationProbe.Balance{
        .allocation_count = 1,
        .byte_count = 4,
    }, snapshot.balance);

    probe.beginObservation(.{});
    try std.testing.expectEqual(AllocationProbe.Snapshot{
        .balance = .{
            .allocation_count = 1,
            .byte_count = 4,
        },
    }, probe.snapshot());
    allocator.rawFree(retained, byte_alignment, @returnAddress());
}

test "AllocationProbe preserves accounting across backing allocator failures" {
    var backing_storage: [8]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();

    const retained = try rawAllocate(allocator, 8);
    const retained_balance = probe.balance();
    var trace_storage: [3]AllocationProbe.TraceEntry = undefined;
    probe.beginObservation(.{ .trace_storage = &trace_storage });

    try std.testing.expectEqual(
        @as(?[*]u8, null),
        allocator.rawAlloc(1, byte_alignment, @returnAddress()),
    );
    try std.testing.expect(!allocator.rawResize(
        retained,
        byte_alignment,
        9,
        @returnAddress(),
    ));
    try std.testing.expectEqual(
        @as(?[*]u8, null),
        allocator.rawRemap(
            retained,
            byte_alignment,
            9,
            @returnAddress(),
        ),
    );

    const snapshot = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 3), snapshot.failable_operation_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.allocation_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.allocation_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.allocation_request_byte_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.largest_allocation_request_bytes);
    try std.testing.expectEqual(@as(usize, 1), snapshot.resize_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.resize_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.remap_attempt_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.remap_count);
    try std.testing.expect(!snapshot.injected_failure);
    try std.testing.expectEqualSlices(
        AllocationProbe.TraceEntry,
        &.{
            .{ .kind = .allocation, .outcome = .backing_rejection },
            .{ .kind = .resize, .outcome = .backing_rejection },
            .{ .kind = .remap, .outcome = .backing_rejection },
        },
        probe.operationTrace(),
    );
    try std.testing.expectEqual(retained_balance, snapshot.balance);

    probe.beginObservation(.{});
    allocator.rawFree(retained, byte_alignment, @returnAddress());
}

test "AllocationProbe follows ordered decisions through multiple rejected fallback operations" {
    var backing_storage: [128]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();

    const decisions = [_]AllocationProbe.Decision{
        .pass,
        .reject,
        .reject,
        .pass,
    };
    var trace_storage: [6]AllocationProbe.TraceEntry = undefined;
    probe.beginObservation(.{
        .decision_prefix = &decisions,
        .trace_storage = &trace_storage,
    });

    const retained = try rawAllocate(allocator, 4);
    @memcpy(retained, &[_]u8{ 0x11, 0x22, 0x33, 0x44 });
    try std.testing.expect(!allocator.rawResize(
        retained,
        byte_alignment,
        8,
        @returnAddress(),
    ));
    try std.testing.expectEqual(
        @as(?[*]u8, null),
        allocator.rawRemap(
            retained,
            byte_alignment,
            8,
            @returnAddress(),
        ),
    );
    const fallback = try rawAllocate(allocator, 8);
    @memcpy(fallback[0..retained.len], retained);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44 }, fallback[0..4]);
    allocator.rawFree(retained, byte_alignment, @returnAddress());
    allocator.rawFree(fallback, byte_alignment, @returnAddress());

    const snapshot = probe.snapshot();
    try std.testing.expectEqual(decisions.len, snapshot.decision_prefix_consumed_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.unused_decision_count);
    try std.testing.expectEqual(@as(usize, 6), snapshot.trace_recorded_entry_count);
    try std.testing.expectEqual(@as(usize, 0), snapshot.trace_dropped_entry_count);
    try std.testing.expect(!snapshot.trace_truncated);
    try std.testing.expectEqualSlices(
        AllocationProbe.TraceEntry,
        &.{
            .{ .kind = .allocation, .outcome = .success },
            .{ .kind = .resize, .outcome = .injected_rejection },
            .{ .kind = .remap, .outcome = .injected_rejection },
            .{ .kind = .allocation, .outcome = .success },
            .{ .kind = .free, .outcome = .success },
            .{ .kind = .free, .outcome = .success },
        },
        probe.operationTrace(),
    );
    try std.testing.expectEqual(AllocationProbe.Balance{}, snapshot.balance);
}

test "AllocationProbe exposes unused decisions and non-silent bounded trace truncation" {
    var backing_storage: [32]u8 = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&backing_storage);
    var probe = AllocationProbe.init(fixed_buffer.allocator());
    const allocator = probe.allocator();

    const decisions = [_]AllocationProbe.Decision{ .pass, .reject, .pass };
    var trace_storage: [1]AllocationProbe.TraceEntry = undefined;
    probe.beginObservation(.{
        .decision_prefix = &decisions,
        .trace_storage = &trace_storage,
    });

    const retained = try rawAllocate(allocator, 4);
    allocator.rawFree(retained, byte_alignment, @returnAddress());

    const snapshot = probe.snapshot();
    try std.testing.expectEqual(@as(usize, 1), snapshot.decision_prefix_consumed_count);
    try std.testing.expectEqual(@as(usize, 2), snapshot.unused_decision_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.trace_recorded_entry_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.trace_dropped_entry_count);
    try std.testing.expect(snapshot.trace_truncated);
    try std.testing.expectEqualSlices(
        AllocationProbe.TraceEntry,
        &.{.{ .kind = .allocation, .outcome = .success }},
        probe.operationTrace(),
    );

    probe.beginObservation(.{});
    try std.testing.expectEqual(AllocationProbe.Snapshot{}, probe.snapshot());
    try std.testing.expectEqual(@as(usize, 0), probe.operationTrace().len);
}

test "AllocationProbe derives aggregate attempts from independent operation counts" {
    try std.testing.expect(!@hasField(AllocationProbe, "entry_attempt_count"));
    try std.testing.expect(!@hasField(AllocationProbe, "failable_operation_attempt_count"));
}
