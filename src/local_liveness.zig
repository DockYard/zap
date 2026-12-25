//! Which locals does a function read later?
//!
//! `LocalLiveness` looks at a chosen set of locals and tells, for every
//! instruction of a function, which of them something reads after it on any way
//! that control can take. An instruction that reads a local which nothing reads
//! after it is a last use of the local. A local can have one on every way.
//!
//! Control flow is nested in the instructions of the IR, and so is this pass.
//! It goes backward. What is live at the end of a stream is what is live where
//! control goes on from there:
//!
//!   * The arms of a branch go on after the branch. The branch reads the result
//!     of the arm there, so the result is live too.
//!   * `case_break` goes on after the `case_block` around it.
//!   * A guard that does not hold goes on after its `guard_block`, and so does
//!     the body of a guard that ends without leaving.
//!   * `ret`, `tail_call` and the other ways out of the function go nowhere.
//!
//! What the arms of a branch read is live before the branch.
//!
//! A last use is where a value may be given away. The way around the body of a
//! guard gives nothing away and has no place for a release, so the body may not
//! either, where the two ways meet. That is why a local that was made before a
//! guard counts as read at the end of the guard's body when the body reads it.

const std = @import("std");
const ir = @import("ir.zig");
const arc_liveness = @import("arc_liveness.zig");

const InstructionId = arc_liveness.InstructionId;
const Error = std.mem.Allocator.Error;

/// The id of every instruction of a function, as `arc_liveness` counts them: an
/// instruction comes before its child streams, and these before the next one.
pub const InstructionIds = std.AutoHashMapUnmanaged(*const ir.Instruction, InstructionId);

pub fn numberInstructions(allocator: std.mem.Allocator, function: *const ir.Function) Error!InstructionIds {
    const Numbering = struct {
        allocator: std.mem.Allocator,
        ids: InstructionIds = .empty,
        failure: ?Error = null,

        fn visit(self: *@This(), instruction: *const ir.Instruction) void {
            if (self.failure != null) return;
            self.ids.put(self.allocator, instruction, self.ids.count()) catch |err| {
                self.failure = err;
            };
        }
    };
    var numbering = Numbering{ .allocator = allocator };
    errdefer numbering.ids.deinit(allocator);
    try ir.forEachInstruction(allocator, function, &numbering, Numbering.visit);
    if (numbering.failure) |err| return err;
    return numbering.ids;
}

/// A set of the locals that an analysis looks at, by the bit of each.
pub const LocalSet = struct {
    storage: Storage,
    bit_count: u32,

    const Storage = union(enum) {
        small: u64,
        large: std.DynamicBitSetUnmanaged,
    };

    pub fn init(allocator: std.mem.Allocator, bit_count: u32) Error!LocalSet {
        if (bit_count <= 64) return .{ .storage = .{ .small = 0 }, .bit_count = bit_count };
        return .{ .storage = .{ .large = try .initEmpty(allocator, bit_count) }, .bit_count = bit_count };
    }

    pub fn deinit(self: *LocalSet, allocator: std.mem.Allocator) void {
        switch (self.storage) {
            .small => {},
            .large => |*large| large.deinit(allocator),
        }
    }

    pub fn clone(self: *const LocalSet, allocator: std.mem.Allocator) Error!LocalSet {
        var copy = try init(allocator, self.bit_count);
        copy.unionWith(self);
        return copy;
    }

    pub fn contains(self: *const LocalSet, bit: u32) bool {
        std.debug.assert(bit < self.bit_count);
        return switch (self.storage) {
            .small => |small| small & mask(bit) != 0,
            .large => |large| large.isSet(bit),
        };
    }

    pub fn set(self: *LocalSet, bit: u32) void {
        std.debug.assert(bit < self.bit_count);
        switch (self.storage) {
            .small => |*small| small.* |= mask(bit),
            .large => |*large| large.set(bit),
        }
    }

    pub fn unset(self: *LocalSet, bit: u32) void {
        std.debug.assert(bit < self.bit_count);
        switch (self.storage) {
            .small => |*small| small.* &= ~mask(bit),
            .large => |*large| large.unset(bit),
        }
    }

    pub fn isEmpty(self: *const LocalSet) bool {
        return switch (self.storage) {
            .small => |small| small == 0,
            .large => |large| large.count() == 0,
        };
    }

    pub fn clear(self: *LocalSet) void {
        switch (self.storage) {
            .small => |*small| small.* = 0,
            .large => |*large| large.unsetAll(),
        }
    }

    /// Both sets of the functions below hold the locals of one analysis.
    pub fn copyFrom(self: *LocalSet, other: *const LocalSet) void {
        self.clear();
        self.unionWith(other);
    }

    pub fn unionWith(self: *LocalSet, other: *const LocalSet) void {
        std.debug.assert(self.bit_count == other.bit_count);
        switch (self.storage) {
            .small => |*small| small.* |= other.storage.small,
            .large => |*large| large.setUnion(other.storage.large),
        }
    }

    pub fn intersectWith(self: *LocalSet, other: *const LocalSet) void {
        std.debug.assert(self.bit_count == other.bit_count);
        switch (self.storage) {
            .small => |*small| small.* &= other.storage.small,
            .large => |*large| large.setIntersection(other.storage.large),
        }
    }

    /// Leaves only what `other` does not contain.
    pub fn subtract(self: *LocalSet, other: *const LocalSet) void {
        std.debug.assert(self.bit_count == other.bit_count);
        switch (self.storage) {
            .small => |*small| small.* &= ~other.storage.small,
            .large => |*large| {
                var bits = other.storage.large.iterator(.{});
                while (bits.next()) |bit| large.unset(bit);
            },
        }
    }

    fn mask(bit: u32) u64 {
        return @as(u64, 1) << @intCast(bit);
    }
};

pub const LocalLiveness = struct {
    allocator: std.mem.Allocator,
    /// The locals that it looks at, with the bit of each in the sets.
    bits: *const std.AutoHashMapUnmanaged(ir.LocalId, u32),
    ids: *const InstructionIds,
    /// What is read after an instruction, by its id. After a branch means where
    /// its arms meet.
    live_after: []LocalSet,
    /// What is read from the arms of a branch on, by the id of the branch.
    live_into_arms: std.AutoHashMapUnmanaged(InstructionId, LocalSet) = .empty,

    pub fn compute(
        allocator: std.mem.Allocator,
        function: *const ir.Function,
        bits: *const std.AutoHashMapUnmanaged(ir.LocalId, u32),
        ids: *const InstructionIds,
    ) Error!LocalLiveness {
        var live_after: std.ArrayListUnmanaged(LocalSet) = .empty;
        errdefer {
            for (live_after.items) |*set| set.deinit(allocator);
            live_after.deinit(allocator);
        }
        try live_after.ensureTotalCapacityPrecise(allocator, ids.count());
        for (0..ids.count()) |_| live_after.appendAssumeCapacity(try .init(allocator, bits.count()));

        var liveness = LocalLiveness{ .allocator = allocator, .bits = bits, .ids = ids, .live_after = live_after.items };
        errdefer {
            var arms = liveness.live_into_arms.valueIterator();
            while (arms.next()) |set| set.deinit(allocator);
            liveness.live_into_arms.deinit(allocator);
        }
        var nothing = try LocalSet.init(allocator, bits.count());
        defer nothing.deinit(allocator);
        for (function.body) |block| {
            var live_at_entry = try liveness.liveBeforeStream(block.instructions, &nothing, &nothing);
            live_at_entry.deinit(allocator);
        }
        return liveness;
    }

    pub fn deinit(self: *LocalLiveness) void {
        for (self.live_after) |*set| set.deinit(self.allocator);
        self.allocator.free(self.live_after);
        var arms = self.live_into_arms.valueIterator();
        while (arms.next()) |set| set.deinit(self.allocator);
        self.live_into_arms.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn isLiveAfter(self: *const LocalLiveness, id: InstructionId, local: ir.LocalId) bool {
        const bit = self.bits.get(local) orelse return false;
        return self.live_after[id].contains(bit);
    }

    /// Whether the instruction, which reads `local`, reads it for the last time
    /// on every way that leads through the instruction. False for a local that
    /// this analysis does not look at.
    pub fn isLastUse(self: *const LocalLiveness, id: InstructionId, local: ir.LocalId) bool {
        const bit = self.bits.get(local) orelse return false;
        return !self.liveOnceRead(id).contains(bit);
    }

    /// What is read after an instruction has read its operands.
    pub fn liveOnceRead(self: *const LocalLiveness, id: InstructionId) *const LocalSet {
        return self.live_into_arms.getPtr(id) orelse &self.live_after[id];
    }

    /// What is read from `instruction` on. The caller owns the set.
    pub fn liveBefore(self: *const LocalLiveness, instruction: *const ir.Instruction) Error!LocalSet {
        var live = try self.liveOnceRead(self.ids.get(instruction).?).clone(self.allocator);
        errdefer live.deinit(self.allocator);
        const defined = arc_liveness.collectDefs(instruction.*);
        for (defined.slice()) |local| {
            if (self.bits.get(local)) |bit| live.unset(bit);
        }
        var read = arc_liveness.UseList{};
        defer read.deinit(self.allocator);
        try arc_liveness.collectOperands(self.allocator, instruction.*, &read);
        for (read.slice()) |local| self.add(&live, local);
        return live;
    }

    /// Records what is live after every instruction of `stream` and returns what
    /// is live before the first one. `at_end` is live where control goes on from
    /// the end of the stream, `after_case` where a `case_break` goes on.
    fn liveBeforeStream(
        self: *LocalLiveness,
        stream: []const ir.Instruction,
        at_end: *const LocalSet,
        after_case: *const LocalSet,
    ) Error!LocalSet {
        var live = try at_end.clone(self.allocator);
        errdefer live.deinit(self.allocator);
        var index = stream.len;
        while (index > 0) {
            index -= 1;
            const instruction = &stream[index];
            const live_after = &self.live_after[self.ids.get(instruction).?];
            if (instruction.* == .case_break) {
                live_after.copyFrom(after_case);
            } else if (!arc_liveness.isTerminator(instruction.*)) {
                live_after.copyFrom(&live);
            }
            try self.enterArms(instruction, live_after, after_case);
            const live_before = try self.liveBefore(instruction);
            live.deinit(self.allocator);
            live = live_before;
        }
        return live;
    }

    /// Does the same in the arms of `branch`, if it is one.
    fn enterArms(
        self: *LocalLiveness,
        branch: *const ir.Instruction,
        live_after: *const LocalSet,
        after_case: *const LocalSet,
    ) Error!void {
        switch (branch.*) {
            .if_expr,
            .switch_literal,
            .switch_return,
            .union_switch,
            .union_switch_return,
            .optional_dispatch,
            .try_call_named,
            .guard_block,
            .case_block,
            => {},
            else => return,
        }
        // What the branch defines comes into being behind its arms.
        var behind = try live_after.clone(self.allocator);
        defer behind.deinit(self.allocator);
        const defined = arc_liveness.collectDefs(branch.*);
        for (defined.slice()) |local| {
            if (self.bits.get(local)) |bit| behind.unset(bit);
        }
        var into_arms = try LocalSet.init(self.allocator, live_after.bit_count);
        errdefer into_arms.deinit(self.allocator);
        switch (branch.*) {
            .if_expr => |if_expr| {
                try self.enterArm(&into_arms, if_expr.then_instrs, if_expr.then_result, &behind, after_case);
                try self.enterArm(&into_arms, if_expr.else_instrs, if_expr.else_result, &behind, after_case);
            },
            .switch_literal => |switch_literal| {
                for (switch_literal.cases) |case| {
                    try self.enterArm(&into_arms, case.body_instrs, case.result, &behind, after_case);
                }
                try self.enterArm(&into_arms, switch_literal.default_instrs, switch_literal.default_result, &behind, after_case);
            },
            // An arm that does not leave the function itself returns its value.
            .switch_return => |switch_return| {
                for (switch_return.cases) |case| {
                    try self.enterArm(&into_arms, case.body_instrs, case.return_value, &behind, after_case);
                }
                try self.enterArm(&into_arms, switch_return.default_instrs, switch_return.default_result, &behind, after_case);
            },
            .union_switch => |union_switch| {
                for (union_switch.cases) |case| {
                    try self.enterArm(&into_arms, case.body_instrs, null, &behind, after_case);
                }
                if (union_switch.has_else) {
                    try self.enterArm(&into_arms, union_switch.else_instrs, union_switch.else_result, &behind, after_case);
                }
            },
            .union_switch_return => |union_switch_return| for (union_switch_return.cases) |case| {
                try self.enterArm(&into_arms, case.body_instrs, null, &behind, after_case);
            },
            .optional_dispatch => |optional_dispatch| {
                try self.enterArm(&into_arms, optional_dispatch.nil_instrs, null, &behind, after_case);
                try self.enterArm(&into_arms, optional_dispatch.struct_instrs, null, &behind, after_case);
            },
            .try_call_named => |try_call| {
                try self.enterArm(&into_arms, try_call.handler_instrs, try_call.handler_result, &behind, after_case);
                try self.enterArm(&into_arms, try_call.success_instrs, try_call.success_result, &behind, after_case);
            },
            .guard_block => |guard| {
                into_arms.unionWith(&behind);
                try self.addReadFromOutside(&behind, guard.body);
                try self.enterArm(&into_arms, guard.body, null, &behind, after_case);
            },
            .case_block => |case_block| {
                // The conditions of the arms run one after the other until one
                // holds, after what comes before all arms.
                try self.enterArm(&into_arms, case_block.default_instrs, case_block.default_result, &behind, &behind);
                var arm_index = case_block.arms.len;
                while (arm_index > 0) {
                    arm_index -= 1;
                    const arm = case_block.arms[arm_index];
                    try self.enterArm(&into_arms, arm.body_instrs, arm.result, &behind, &behind);
                    self.add(&into_arms, arm.condition);
                    const into_condition = try self.liveBeforeStream(arm.cond_instrs, &into_arms, &behind);
                    into_arms.deinit(self.allocator);
                    into_arms = into_condition;
                }
                const into_first = try self.liveBeforeStream(case_block.pre_instrs, &into_arms, &behind);
                into_arms.deinit(self.allocator);
                into_arms = into_first;
            },
            else => unreachable,
        }
        try self.live_into_arms.putNoClobber(self.allocator, self.ids.get(branch).?, into_arms);
    }

    /// Adds what one arm reads to `into_arms`. `behind` is live where the arms
    /// meet.
    fn enterArm(
        self: *LocalLiveness,
        into_arms: *LocalSet,
        stream: []const ir.Instruction,
        result: ?ir.LocalId,
        behind: *const LocalSet,
        after_case: *const LocalSet,
    ) Error!void {
        var at_end = try behind.clone(self.allocator);
        defer at_end.deinit(self.allocator);
        if (result) |local| self.add(&at_end, local);
        var live = try self.liveBeforeStream(stream, &at_end, after_case);
        defer live.deinit(self.allocator);
        into_arms.unionWith(&live);
    }

    /// Adds the locals that `stream` reads and does not define.
    fn addReadFromOutside(self: *const LocalLiveness, live: *LocalSet, stream: []const ir.Instruction) Error!void {
        const Reads = struct {
            liveness: *const LocalLiveness,
            read: LocalSet,
            defined: LocalSet,
            failure: ?Error = null,

            fn visit(reads: *@This(), instruction: *const ir.Instruction) void {
                if (reads.failure != null) return;
                const liveness = reads.liveness;
                var used = arc_liveness.UseList{};
                defer used.deinit(liveness.allocator);
                arc_liveness.collectUses(liveness.allocator, instruction.*, &used) catch |err| {
                    reads.failure = err;
                    return;
                };
                for (used.slice()) |local| liveness.add(&reads.read, local);
                const defined = arc_liveness.collectDefs(instruction.*);
                for (defined.slice()) |local| liveness.add(&reads.defined, local);
            }
        };
        var reads = Reads{
            .liveness = self,
            .read = try .init(self.allocator, live.bit_count),
            .defined = undefined,
        };
        defer reads.read.deinit(self.allocator);
        reads.defined = try .init(self.allocator, live.bit_count);
        defer reads.defined.deinit(self.allocator);
        try ir.forEachInstructionInStream(self.allocator, stream, &reads, Reads.visit);
        if (reads.failure) |err| return err;
        reads.read.subtract(&reads.defined);
        live.unionWith(&reads.read);
    }

    fn add(self: *const LocalLiveness, live: *LocalSet, local: ir.LocalId) void {
        if (self.bits.get(local)) |bit| live.set(bit);
    }
};

// ============================================================
// Tests
// ============================================================

/// Makes random functions out of every kind of branch that the IR has.
const RandomFunction = struct {
    arena: std.mem.Allocator,
    random: std.Random,
    /// The locals that are defined on the way to the current place.
    names: std.ArrayListUnmanaged(ir.LocalId) = .empty,
    next_local: ir.LocalId = 0,

    fn make(self: *RandomFunction) !ir.Function {
        var body: std.ArrayListUnmanaged(ir.Instruction) = .empty;
        for (0..4) |index| {
            try body.append(self.arena, .{ .param_get = .{ .dest = try self.define(), .index = @intCast(index) } });
        }
        try body.appendSlice(self.arena, try self.stream(3, false));
        try body.append(self.arena, .{ .ret = .{ .value = self.pick() } });
        const blocks = try self.arena.alloc(ir.Block, 1);
        blocks[0] = .{ .label = 0, .instructions = body.items };
        return .{
            .id = 0,
            .name = "random",
            .scope_id = 0,
            .arity = 4,
            .params = &.{},
            .return_type = .void,
            .body = blocks,
            .is_closure = false,
            .captures = &.{},
            .local_count = self.next_local,
        };
    }

    fn define(self: *RandomFunction) !ir.LocalId {
        const local = self.next_local;
        self.next_local += 1;
        try self.names.append(self.arena, local);
        return local;
    }

    fn pick(self: *RandomFunction) ir.LocalId {
        return self.names.items[self.random.uintLessThan(usize, self.names.items.len)];
    }

    fn stream(self: *RandomFunction, depth: usize, in_case: bool) std.mem.Allocator.Error![]const ir.Instruction {
        var instructions: std.ArrayListUnmanaged(ir.Instruction) = .empty;
        for (0..self.random.uintAtMost(usize, 3)) |_| {
            if (depth == 0 or self.random.boolean()) {
                try instructions.append(self.arena, try self.read());
            } else {
                try instructions.append(self.arena, try self.branch(depth - 1, in_case));
            }
        }
        if (self.random.uintLessThan(usize, 6) == 0) try instructions.append(self.arena, try self.leave(depth));
        return instructions.items;
    }

    fn read(self: *RandomFunction) !ir.Instruction {
        if (self.random.boolean()) {
            const source = self.pick();
            return .{ .local_get = .{ .dest = try self.define(), .source = source } };
        }
        const elements = try self.arena.dupe(ir.LocalId, &.{ self.pick(), self.pick() });
        return .{ .tuple_init = .{ .dest = try self.define(), .elements = elements } };
    }

    fn leave(self: *RandomFunction, depth: usize) !ir.Instruction {
        return switch (self.random.uintLessThan(usize, if (depth == 0) 2 else 5)) {
            0 => .{ .ret = .{ .value = self.pick() } },
            1 => .{ .tail_call = .{ .name = "random", .args = try self.arena.dupe(ir.LocalId, &.{self.pick()}) } },
            2 => blk: {
                const cases = try self.arena.alloc(ir.ReturnCase, 2);
                for (cases) |*case| {
                    const body = try self.armWithResult(depth - 1, false);
                    case.* = .{ .value = .{ .int = 1 }, .body_instrs = body.stream, .return_value = body.result };
                }
                const default = try self.armWithResult(depth - 1, false);
                break :blk .{ .switch_return = .{
                    .scrutinee_param = 0,
                    .cases = cases,
                    .default_instrs = default.stream,
                    .default_result = default.result,
                } };
            },
            3 => .{ .union_switch_return = .{ .scrutinee_param = 0, .cases = try self.unionCases(depth - 1, false) } },
            else => .{ .optional_dispatch = .{
                .scrutinee_param = 0,
                .nil_instrs = try self.armThatEndsWith(depth - 1, false, .{ .match_fail = .{ .message = "" } }),
                .struct_instrs = try self.armThatEndsWith(depth - 1, false, .{ .ret = .{ .value = 0 } }),
            } },
        };
    }

    fn branch(self: *RandomFunction, depth: usize, in_case: bool) !ir.Instruction {
        const condition = self.pick();
        switch (self.random.uintLessThan(usize, 7)) {
            0 => {
                const then = try self.armWithResult(depth, in_case);
                const otherwise = try self.armWithResult(depth, in_case);
                return .{ .if_expr = .{
                    .dest = try self.define(),
                    .condition = condition,
                    .then_instrs = then.stream,
                    .then_result = then.result,
                    .else_instrs = otherwise.stream,
                    .else_result = otherwise.result,
                } };
            },
            1 => {
                const cases = try self.arena.alloc(ir.LitCase, 2);
                for (cases) |*case| {
                    const body = try self.armWithResult(depth, in_case);
                    case.* = .{ .value = .{ .int = 1 }, .body_instrs = body.stream, .result = body.result };
                }
                const default = try self.armWithResult(depth, in_case);
                return .{ .switch_literal = .{
                    .dest = try self.define(),
                    .scrutinee = condition,
                    .cases = cases,
                    .default_instrs = default.stream,
                    .default_result = default.result,
                } };
            },
            2 => return .{ .guard_block = .{ .condition = condition, .body = try self.arm(depth, in_case) } },
            3 => {
                const args = try self.arena.dupe(ir.LocalId, &.{self.pick()});
                const handler = try self.armWithResult(depth, in_case);
                const count = self.names.items.len;
                const payload = try self.define();
                const success = try self.armWithResult(depth, in_case);
                self.names.shrinkRetainingCapacity(count);
                return .{ .try_call_named = .{
                    .dest = try self.define(),
                    .name = "step",
                    .args = args,
                    .arg_modes = &.{.share},
                    .input_local = condition,
                    .handler_instrs = handler.stream,
                    .handler_result = handler.result,
                    .success_instrs = success.stream,
                    .success_result = success.result,
                    .payload_local = payload,
                } };
            },
            4 => {
                const cases = try self.unionCases(depth, in_case);
                const otherwise = try self.armWithResult(depth, in_case);
                return .{ .union_switch = .{
                    .dest = try self.define(),
                    .scrutinee = condition,
                    .cases = cases,
                    .else_instrs = otherwise.stream,
                    .else_result = otherwise.result,
                    .has_else = true,
                } };
            },
            5 => {
                // The form that a decision tree takes: guards that leave the
                // case, one after the other.
                const count = self.names.items.len;
                var first: std.ArrayListUnmanaged(ir.Instruction) = .empty;
                for (0..2) |_| {
                    try first.append(self.arena, try self.read());
                    try first.append(self.arena, .{ .guard_block = .{ .condition = self.pick(), .body = try self.arm(depth, true) } });
                }
                try first.append(self.arena, .{ .case_break = .{ .value = self.pick() } });
                self.names.shrinkRetainingCapacity(count);
                return .{ .case_block = .{
                    .dest = try self.define(),
                    .pre_instrs = first.items,
                    .arms = &.{},
                    .default_instrs = &.{},
                    .default_result = null,
                } };
            },
            else => {
                const count = self.names.items.len;
                const first = try self.stream(depth, true);
                const arms = try self.arena.alloc(ir.IrCaseArm, 2);
                for (arms) |*case_arm| {
                    const condition_instructions = try self.stream(depth, true);
                    const arm_condition = self.pick();
                    const body = try self.armWithResult(depth, true);
                    case_arm.* = .{
                        .cond_instrs = condition_instructions,
                        .condition = arm_condition,
                        .body_instrs = body.stream,
                        .result = body.result,
                    };
                }
                const default = try self.armWithResult(depth, true);
                self.names.shrinkRetainingCapacity(count);
                return .{ .case_block = .{
                    .dest = try self.define(),
                    .pre_instrs = first,
                    .arms = arms,
                    .default_instrs = default.stream,
                    .default_result = default.result,
                } };
            },
        }
    }

    fn unionCases(self: *RandomFunction, depth: usize, in_case: bool) ![]const ir.UnionCase {
        const cases = try self.arena.alloc(ir.UnionCase, 2);
        for (cases) |*case| {
            const last: ir.Instruction = if (in_case) .{ .case_break = .{ .value = self.pick() } } else .{ .ret = .{ .value = self.pick() } };
            case.* = .{ .variant_name = "", .field_bindings = &.{}, .body_instrs = try self.armThatEndsWith(depth, in_case, last) };
        }
        return cases;
    }

    fn arm(self: *RandomFunction, depth: usize, in_case: bool) ![]const ir.Instruction {
        const count = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(count);
        const instructions = try self.stream(depth, in_case);
        if (!in_case or self.random.boolean()) return instructions;
        return std.mem.concat(self.arena, ir.Instruction, &.{ instructions, &.{.{ .case_break = .{ .value = self.pick() } }} });
    }

    fn armThatEndsWith(self: *RandomFunction, depth: usize, in_case: bool, last: ir.Instruction) ![]const ir.Instruction {
        return std.mem.concat(self.arena, ir.Instruction, &.{ try self.arm(depth, in_case), &.{last} });
    }

    /// An arm and the local that the branch reads at its end, which the arm
    /// makes itself.
    fn armWithResult(self: *RandomFunction, depth: usize, in_case: bool) !struct { stream: []const ir.Instruction, result: ?ir.LocalId } {
        const count = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(count);
        const instructions = try self.stream(depth, in_case);
        const source = self.pick();
        const result = try self.define();
        const last = ir.Instruction{ .local_get = .{ .dest = result, .source = source } };
        return .{ .stream = try std.mem.concat(self.arena, ir.Instruction, &.{ instructions, &.{last} }), .result = result };
    }
};

/// Runs a function without values: takes every way through it, one after the
/// other, and notes what is read and defined on the way.
const Ways = struct {
    arena: std.mem.Allocator,
    ids: *const InstructionIds,
    choices: std.ArrayListUnmanaged(Choice) = .empty,
    next_choice: usize = 0,
    trace: std.ArrayListUnmanaged(Event) = .empty,

    const Choice = struct { taken: usize, count: usize };
    /// `decide` is a read that is no operand of the instruction: of an arm's
    /// condition, and of what a guard's body reads, at the end of the body.
    const Event = struct { kind: enum { read, decide, define, done }, id: InstructionId, local: ir.LocalId = 0 };
    const Exit = enum { end, case_break, function };

    fn choose(self: *Ways, count: usize) !usize {
        if (self.next_choice == self.choices.items.len) try self.choices.append(self.arena, .{ .taken = 0, .count = count });
        defer self.next_choice += 1;
        return self.choices.items[self.next_choice].taken;
    }

    /// Goes on with the next way. False after the last one.
    fn next(self: *Ways) bool {
        self.next_choice = 0;
        self.trace.clearRetainingCapacity();
        while (self.choices.items.len > 0) {
            const last = &self.choices.items[self.choices.items.len - 1];
            last.taken += 1;
            if (last.taken < last.count) return true;
            _ = self.choices.pop();
        }
        return false;
    }

    fn note(self: *Ways, kind: @FieldType(Event, "kind"), id: InstructionId, local: ir.LocalId) !void {
        try self.trace.append(self.arena, .{ .kind = kind, .id = id, .local = local });
    }

    fn runStream(self: *Ways, stream: []const ir.Instruction) std.mem.Allocator.Error!Exit {
        for (stream) |*instruction| {
            const exit = try self.run(instruction);
            if (exit != .end) return exit;
        }
        return .end;
    }

    fn runArm(self: *Ways, id: InstructionId, stream: []const ir.Instruction, result: ?ir.LocalId) !Exit {
        const exit = try self.runStream(stream);
        if (exit == .end) if (result) |local| try self.note(.read, id, local);
        return exit;
    }

    fn run(self: *Ways, instruction: *const ir.Instruction) !Exit {
        const id = self.ids.get(instruction).?;
        var operands = arc_liveness.UseList{};
        try arc_liveness.collectOperands(self.arena, instruction.*, &operands);
        for (operands.slice()) |local| try self.note(.read, id, local);

        const exit: Exit = switch (instruction.*) {
            .if_expr => |x| if (try self.choose(2) == 0)
                try self.runArm(id, x.then_instrs, x.then_result)
            else
                try self.runArm(id, x.else_instrs, x.else_result),
            .switch_literal => |x| blk: {
                const taken = try self.choose(x.cases.len + 1);
                if (taken == x.cases.len) break :blk try self.runArm(id, x.default_instrs, x.default_result);
                break :blk try self.runArm(id, x.cases[taken].body_instrs, x.cases[taken].result);
            },
            .switch_return => |x| blk: {
                const taken = try self.choose(x.cases.len + 1);
                _ = if (taken == x.cases.len)
                    try self.runArm(id, x.default_instrs, x.default_result)
                else
                    try self.runArm(id, x.cases[taken].body_instrs, x.cases[taken].return_value);
                break :blk .function;
            },
            .union_switch => |x| blk: {
                const taken = try self.choose(x.cases.len + 1);
                if (taken == x.cases.len) break :blk try self.runArm(id, x.else_instrs, x.else_result);
                break :blk try self.runArm(id, x.cases[taken].body_instrs, null);
            },
            .union_switch_return => |x| try self.runArm(id, x.cases[try self.choose(x.cases.len)].body_instrs, null),
            .optional_dispatch => |x| try self.runArm(id, if (try self.choose(2) == 0) x.nil_instrs else x.struct_instrs, null),
            .try_call_named => |x| if (try self.choose(2) == 0)
                try self.runArm(id, x.handler_instrs, x.handler_result)
            else blk: {
                try self.note(.define, id, x.payload_local.?);
                break :blk try self.runArm(id, x.success_instrs, x.success_result);
            },
            .guard_block => |x| if (try self.choose(2) == 0) .end else blk: {
                const exit = try self.runArm(id, x.body, null);
                if (exit == .end) try self.noteReadFromOutside(id, x.body);
                break :blk exit;
            },
            .case_block => |x| blk: {
                const exit = try self.runCase(id, x);
                break :blk if (exit == .case_break) .end else exit;
            },
            .case_break => .case_break,
            else => if (arc_liveness.isTerminator(instruction.*)) .function else .end,
        };
        if (exit == .function) return .function;
        // The payload of a `try_call_named` is defined at its own place.
        const defined = arc_liveness.collectDefs(instruction.*);
        if (exit == .end) for (defined.slice()) |local| {
            if (instruction.* == .try_call_named and local == instruction.try_call_named.payload_local.?) continue;
            try self.note(.define, id, local);
        };
        if (exit == .end or instruction.* == .case_break) try self.note(.done, id, 0);
        return exit;
    }

    fn noteReadFromOutside(self: *Ways, id: InstructionId, body: []const ir.Instruction) !void {
        const Reads = struct {
            ways: *Ways,
            id: InstructionId,
            defined: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty,
            failure: ?std.mem.Allocator.Error = null,

            // A local is defined before it is read, on the way and in the walk.
            fn visit(reads: *@This(), instruction: *const ir.Instruction) void {
                reads.look(instruction) catch |err| {
                    reads.failure = err;
                };
            }

            fn look(reads: *@This(), instruction: *const ir.Instruction) !void {
                const defined = arc_liveness.collectDefs(instruction.*);
                for (defined.slice()) |local| try reads.defined.put(reads.ways.arena, local, {});
                var used = arc_liveness.UseList{};
                try arc_liveness.collectUses(reads.ways.arena, instruction.*, &used);
                for (used.slice()) |local| {
                    if (!reads.defined.contains(local) and !reads.definesLater(instruction, local)) {
                        try reads.ways.note(.decide, reads.id, local);
                    }
                }
            }

            /// The result of an arm is read by the branch, which the walk visits
            /// before the arm.
            fn definesLater(reads: *@This(), instruction: *const ir.Instruction, local: ir.LocalId) bool {
                const Search = struct {
                    local: ir.LocalId,
                    found: bool = false,

                    fn onStream(search: *@This(), child: ir.ChildStream) void {
                        ir.forEachInstructionInStream(std.testing.allocator, child.stream, search, onInstruction) catch unreachable;
                    }

                    fn onInstruction(search: *@This(), inner: *const ir.Instruction) void {
                        const defined = arc_liveness.collectDefs(inner.*);
                        for (defined.slice()) |found| {
                            if (found == search.local) search.found = true;
                        }
                    }
                };
                _ = reads;
                var search = Search{ .local = local };
                ir.forEachChildStream(instruction, &search, Search.onStream);
                return search.found;
            }
        };
        var reads = Reads{ .ways = self, .id = id };
        try ir.forEachInstructionInStream(self.arena, body, &reads, Reads.visit);
        if (reads.failure) |err| return err;
    }

    fn runCase(self: *Ways, id: InstructionId, case_block: ir.CaseBlock) !Exit {
        const before = try self.runStream(case_block.pre_instrs);
        if (before != .end) return before;
        for (case_block.arms) |arm| {
            const exit = try self.runStream(arm.cond_instrs);
            if (exit != .end) return exit;
            try self.note(.decide, id, arm.condition);
            if (try self.choose(2) == 0) return self.runArm(id, arm.body_instrs, arm.result);
        }
        return self.runArm(id, case_block.default_instrs, case_block.default_result);
    }
};

/// Prints a function with the ids, reads and definitions of its instructions.
fn showStream(ids: *const InstructionIds, stream: []const ir.Instruction, depth: usize) void {
    for (stream) |*instruction| {
        for (0..depth) |_| std.debug.print("  ", .{});
        std.debug.print("{d} {s} reads", .{ ids.get(instruction).?, @tagName(instruction.*) });
        var used = arc_liveness.UseList{};
        defer used.deinit(std.testing.allocator);
        arc_liveness.collectUses(std.testing.allocator, instruction.*, &used) catch return;
        for (used.slice()) |local| std.debug.print(" {d}", .{local});
        const defined = arc_liveness.collectDefs(instruction.*);
        std.debug.print(" defines", .{});
        for (defined.slice()) |local| std.debug.print(" {d}", .{local});
        std.debug.print("\n", .{});
        const Children = struct {
            ids: *const InstructionIds,
            depth: usize,

            fn visit(children: *@This(), child: ir.ChildStream) void {
                for (0..children.depth) |_| std.debug.print("  ", .{});
                std.debug.print("  {s}:\n", .{@tagName(child.kind)});
                showStream(children.ids, child.stream, children.depth + 2);
            }
        };
        var children = Children{ .ids = ids, .depth = depth };
        ir.forEachChildStream(instruction, &children, Children.visit);
    }
}

test "local liveness: what it says about random functions holds on every way through them, and nothing more" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var random_state = std.Random.DefaultPrng.init(550);
    var compared_uses: usize = 0;
    for (0..3000) |round| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var maker = RandomFunction{ .arena = arena, .random = random_state.random() };
        const function = try maker.make();
        const ids = try numberInstructions(arena, &function);
        errdefer {
            std.debug.print("function {d}\n", .{round});
            showStream(&ids, function.body[0].instructions, 0);
        }
        var bits: std.AutoHashMapUnmanaged(ir.LocalId, u32) = .empty;
        for (0..function.local_count) |local| try bits.put(arena, @intCast(local), @intCast(local));
        const liveness = try LocalLiveness.compute(arena, &function, &bits, &ids);

        // What is read later on some way: after an instruction, and after a
        // read of it.
        const local_count: usize = function.local_count;
        const read_after = try arena.alloc(bool, ids.count() * local_count);
        const read_again = try arena.alloc(bool, ids.count() * local_count);
        const reads = try arena.alloc(bool, ids.count() * local_count);
        const done = try arena.alloc(bool, ids.count());
        @memset(read_after, false);
        @memset(read_again, false);
        @memset(reads, false);
        @memset(done, false);

        var ways = Ways{ .arena = arena, .ids = &ids };
        for (0..20_000) |_| {
            _ = try ways.runStream(function.body[0].instructions);
            const read_later = try arena.alloc(bool, local_count);
            defer arena.free(read_later);
            @memset(read_later, false);
            var end = ways.trace.items.len;
            while (end > 0) {
                const event = ways.trace.items[end - 1];
                switch (event.kind) {
                    .define => read_later[event.local] = false,
                    .decide => read_later[event.local] = true,
                    .done => {
                        done[event.id] = true;
                        for (read_later, 0..) |later, local| {
                            if (later) read_after[event.id * local_count + local] = true;
                        }
                    },
                    .read => {
                        // An instruction reads all its operands at once.
                        var start = end - 1;
                        while (start > 0 and ways.trace.items[start - 1].kind == .read and ways.trace.items[start - 1].id == event.id) start -= 1;
                        for (ways.trace.items[start..end]) |read| {
                            reads[read.id * local_count + read.local] = true;
                            if (read_later[read.local]) read_again[read.id * local_count + read.local] = true;
                        }
                        for (ways.trace.items[start..end]) |read| read_later[read.local] = true;
                        end = start + 1;
                    },
                }
                end -= 1;
            }
            if (!ways.next()) break;
        } else continue; // Too many ways to take them all.

        for (0..ids.count()) |id| {
            for (0..local_count) |local| {
                errdefer std.debug.print("instruction {d}, local {d}\n", .{ id, local });
                if (done[id]) try std.testing.expectEqual(read_after[id * local_count + local], liveness.isLiveAfter(@intCast(id), @intCast(local)));
                if (reads[id * local_count + local]) {
                    try std.testing.expectEqual(!read_again[id * local_count + local], liveness.isLastUse(@intCast(id), @intCast(local)));
                    compared_uses += 1;
                }
            }
        }
    }
    try std.testing.expect(compared_uses > 10_000);
}

test "local liveness: a set of more locals than a word has bits works like a small one" {
    const allocator = std.testing.allocator;
    for ([_]u32{ 64, 65, 200 }) |bit_count| {
        var left = try LocalSet.init(allocator, bit_count);
        defer left.deinit(allocator);
        var right = try LocalSet.init(allocator, bit_count);
        defer right.deinit(allocator);
        for ([_]u32{ 0, 7, 63, bit_count - 1 }) |bit| left.set(bit);
        for ([_]u32{ 7, 9 }) |bit| right.set(bit);

        var both = try left.clone(allocator);
        defer both.deinit(allocator);
        both.intersectWith(&right);
        var either = try left.clone(allocator);
        defer either.deinit(allocator);
        either.unionWith(&right);
        either.unset(0);
        for (0..bit_count) |index| {
            const bit: u32 = @intCast(index);
            const in_left = bit == 0 or bit == 7 or bit == 63 or bit == bit_count - 1;
            try std.testing.expectEqual(in_left, left.contains(bit));
            try std.testing.expectEqual(bit == 7, both.contains(bit));
            try std.testing.expectEqual((in_left and bit != 0) or bit == 9, either.contains(bit));
        }
        either.copyFrom(&right);
        try std.testing.expect(either.contains(9) and !either.contains(63));
        either.clear();
        try std.testing.expect(!either.contains(9));
    }
}

test "local liveness: running out of memory leaves nothing behind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var random_state = std.Random.DefaultPrng.init(7);
    var maker = RandomFunction{ .arena = arena.allocator(), .random = random_state.random() };
    const function = try maker.make();
    // More locals than a word has bits, so that every set is on the heap.
    var bits: std.AutoHashMapUnmanaged(ir.LocalId, u32) = .empty;
    for (0..function.local_count + 65) |local| try bits.put(arena.allocator(), @intCast(local), @intCast(local));

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, tested: *const ir.Function, tested_bits: *const std.AutoHashMapUnmanaged(ir.LocalId, u32)) !void {
            var ids = try numberInstructions(allocator, tested);
            defer ids.deinit(allocator);
            var liveness = try LocalLiveness.compute(allocator, tested, tested_bits, &ids);
            liveness.deinit();
        }
    }.run, .{ &function, &bits });
}
