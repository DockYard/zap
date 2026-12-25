//! Which lists and maps does nothing else refer to?
//!
//! `List.set`, `Map.put` and the other functions that change a collection
//! consume the collection they are given. If theirs is the only reference to
//! it, they change it in place; otherwise they change a copy. At run time that
//! takes a look at the reference count. This analysis finds the calls at which
//! the answer is known: there the collection is `unique`, which means that
//! exactly one reference to it exists. `arc_ownership` rewrites those calls to
//! the `_owned_unchecked` functions, which change the collection in place
//! without looking, and `arc_verifier` repeats the analysis on the result.
//!
//! A wrong "unique" changes a value that something else still refers to. A
//! wrong "maybe shared" costs one look at a reference count. So everything
//! that this file does not know counts as shared, every instruction of the IR
//! has its own case below, and there is no `else`.
//!
//! The analysis walks a function forward and keeps the names that hold the
//! only reference to their value:
//!
//!   * A new list or map is unique, and a move hands that on to the new name.
//!   * It ends for every name of a value (see `ValueNames`) when a second
//!     reference comes into being: when the value is shared or copied, stored
//!     in an aggregate, captured by a closure, or given to a function that
//!     consumes it or may keep it. A borrow is a name, not a reference.
//!   * A tuple holds the references to its components. A component is taken out
//!     by reading and retaining it, and from the end of the tuple on the name
//!     that took it holds the only reference again.
//!   * After a branch only that is unique which was unique at the end of every
//!     way through it.
//!
//! What a called function does with its arguments and when its result is
//! unique, `uniqueness_contract` says. Uniqueness of a parameter depends on
//! the callers, so the analysis computes under which condition a value is
//! unique: `uniqueness_interprocedural` puts the conditions of all functions
//! together.

const std = @import("std");
const ir = @import("ir.zig");
const arc_liveness = @import("arc_liveness.zig");
const uniqueness_contract = @import("uniqueness_contract.zig");
const uniqueness_interprocedural = @import("uniqueness_interprocedural.zig");

const Condition = uniqueness_contract.Condition;
const Contract = uniqueness_contract.Contract;
const ParameterSet = uniqueness_contract.ParameterSet;
const ProgramUniqueness = uniqueness_interprocedural.ProgramUniqueness;
const Error = std.mem.Allocator.Error;

// ============================================================
// Results
// ============================================================

/// The call sites of a function that may change a collection in place, by the
/// `InstructionId` that `arc_liveness` gives to an instruction.
pub const Uniqueness = struct {
    /// Every call that consumes a collection to change it, and every
    /// `list_tail`: is the collection unique there?
    sites: std.AutoHashMapUnmanaged(arc_liveness.InstructionId, bool) = .empty,

    pub fn deinit(self: *Uniqueness, allocator: std.mem.Allocator) void {
        self.sites.deinit(allocator);
    }

    pub fn isUnique(self: *const Uniqueness, instruction_id: arc_liveness.InstructionId) bool {
        return self.sites.get(instruction_id) orelse false;
    }
};

/// The arguments of one call, and when each of them is unique at the call.
pub const CallArguments = struct {
    callee: uniqueness_interprocedural.Callee,
    conditions: []const Condition,
};

/// What `uniqueness_interprocedural` wants to know about one function.
pub const Summary = struct {
    contract: Contract,
    calls: []const CallArguments,
};

/// Finds the calls in `function` that may change a collection in place.
/// Without `facts` nothing is known about the callers or the functions that it
/// calls.
pub fn analyzeUniqueness(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    facts: ?*const ProgramUniqueness,
) Error!Uniqueness {
    return analyzeUniquenessWithOwnership(allocator, function, facts, null);
}

/// The same with the last uses of the locals of `function`, which must have
/// been computed for the function as it is now. They tell when a tuple ends
/// that is used in more than one arm of a branch.
pub fn analyzeUniquenessWithOwnership(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    facts: ?*const ProgramUniqueness,
    ownership: ?*const arc_liveness.ArcOwnership,
) Error!Uniqueness {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var result: Uniqueness = .{};
    errdefer result.deinit(allocator);

    var analyzer = try Analyzer.init(arena.allocator(), function, facts, ownership);
    analyzer.sites = &result;
    analyzer.sites_allocator = allocator;
    if (facts) |known| analyzer.unique_on_entry = known.uniqueOnEntry(function.id);
    try analyzer.run();
    return result;
}

/// Computes the contract of `function` and the conditions of the arguments
/// that it passes on. The result lives in `arena`.
pub fn summarize(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    function: *const ir.Function,
    facts: *const ProgramUniqueness,
    ownership: ?*const arc_liveness.ArcOwnership,
) Error!Summary {
    var calls: std.ArrayListUnmanaged(CallArguments) = .empty;
    var analyzer = try Analyzer.init(scratch, function, facts, ownership);
    analyzer.calls = &calls;
    analyzer.calls_allocator = arena;
    try analyzer.run();
    var contract = analyzer.contract;
    if (contract.components == .known) {
        contract.components = .{ .known = try arena.dupe(Condition, contract.components.known) };
    }
    return .{ .contract = contract, .calls = try calls.toOwnedSlice(arena) };
}

/// What a call by name can call.
fn calleeNamed(facts: ?*const ProgramUniqueness, name: []const u8) uniqueness_interprocedural.Callee {
    if (facts) |known| return known.functions.named(name);
    return .{ .runtime = name };
}

fn calleeWithId(facts: ?*const ProgramUniqueness, id: ir.FunctionId) uniqueness_interprocedural.Callee {
    if (facts) |known| return known.functions.withId(id);
    return .unknown;
}

// ============================================================
// Names
// ============================================================

/// What a function can call a value by: a local, a parameter, or a component
/// of a tuple.
const Name = u64;

fn localName(local: ir.LocalId) Name {
    return local;
}

fn parameterName(index: u32) Name {
    return (1 << 62) | @as(Name, index);
}

/// The component `index` of the tuples that go by `tuple` (`ValueNames.tupleOf`).
fn componentName(tuple: ir.LocalId, index: u32) Name {
    return (1 << 63) | (@as(Name, tuple) << 24) | @as(Name, index);
}

const max_component_index: u32 = (1 << 24) - 1;

/// The names of a function in groups: names that can stand for the same value
/// are in one group. A reference that comes into being through one name of a
/// value is a reference to the value of all of them.
///
/// The groups ignore control flow. Names that share a value on one path are in
/// one group everywhere, which can only make the analysis more careful.
///
/// Everything here lives in the arena that it is built with.
pub const ValueNames = struct {
    arena: std.mem.Allocator,
    /// Leads from a name to the one that represents its group. A name without
    /// an entry represents its group itself.
    parents: std.AutoHashMapUnmanaged(Name, Name) = .empty,
    /// All names of a group, by its representative. Missing for a group of one.
    members: std.AutoHashMapUnmanaged(Name, std.ArrayListUnmanaged(Name)) = .empty,
    /// Locals that a tuple can come into being in, and the reads of components.
    tuple_makers: std.ArrayListUnmanaged(ir.LocalId) = .empty,
    component_reads: std.ArrayListUnmanaged(ir.IndexGet) = .empty,
    /// How many components of a tuple matter, by the local that it is made in.
    component_counts: std.AutoHashMapUnmanaged(ir.LocalId, u32) = .empty,
    /// The first of the locals that the tuples of a group are made in, by
    /// representative. All tuples of a group go by this one: component `index`
    /// of each of them has the name that it gives.
    tuples: std.AutoHashMapUnmanaged(Name, ir.LocalId) = .empty,
    /// A group that can stand for a part of the value of another one.
    parts: std.ArrayListUnmanaged(Part) = .empty,
    /// The parameters that a group can stand for, or for a part of them.
    parameters: std.AutoHashMapUnmanaged(Name, ParameterSet) = .empty,
    /// The position of the last instruction that uses a local.
    last_uses: std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId) = .empty,
    /// A block can be entered again from a later one.
    has_backward_jump: bool = false,

    const Part = struct { part: Name, whole: Name };

    /// `facts` say how many components the results of the called functions
    /// have, which matters to nobody but the analysis below.
    pub fn build(arena: std.mem.Allocator, function: *const ir.Function, facts: ?*const ProgramUniqueness) Error!ValueNames {
        var names = ValueNames{ .arena = arena };
        var builder = Builder{ .names = &names, .function = function, .facts = facts };
        for (function.body, 0..) |block, block_index| {
            builder.block_index = block_index;
            try builder.addStream(block.instructions, null);
        }
        while (try names.joinComponents()) {}
        try names.findParameters(function);
        return names;
    }

    fn representative(self: *const ValueNames, name: Name) Name {
        var current = name;
        while (self.parents.get(current)) |parent| current = parent;
        return current;
    }

    /// Can the two locals stand for the same value?
    pub fn sameValue(self: *const ValueNames, left: ir.LocalId, right: ir.LocalId) bool {
        return self.representative(localName(left)) == self.representative(localName(right));
    }

    /// The local that the tuples which `name` can stand for go by.
    fn tupleOf(self: *const ValueNames, name: Name) ?ir.LocalId {
        return self.tuples.get(self.representative(name));
    }

    fn componentCount(self: *const ValueNames, tuple: ir.LocalId) u32 {
        return self.component_counts.get(tuple) orelse 0;
    }

    /// Puts two names in one group. Says whether they were in different ones.
    fn join(self: *ValueNames, left: Name, right: Name) Error!bool {
        const left_representative = self.representative(left);
        const right_representative = self.representative(right);
        if (left_representative == right_representative) return false;
        for ([_]Name{ left_representative, right_representative }) |name| {
            const group = try self.members.getOrPut(self.arena, name);
            if (!group.found_existing) {
                group.value_ptr.* = .empty;
                try group.value_ptr.append(self.arena, name);
            }
        }
        const left_is_larger = self.members.get(left_representative).?.items.len >=
            self.members.get(right_representative).?.items.len;
        const larger = if (left_is_larger) left_representative else right_representative;
        const smaller = if (left_is_larger) right_representative else left_representative;
        const moved = self.members.fetchRemove(smaller).?.value;
        try self.members.getPtr(larger).?.appendSlice(self.arena, moved.items);
        try self.parents.put(self.arena, smaller, larger);
        return true;
    }

    fn countComponents(self: *ValueNames, tuple: ir.LocalId, count: u32) Error!void {
        const entry = try self.component_counts.getOrPutValue(self.arena, tuple, 0);
        entry.value_ptr.* = @max(entry.value_ptr.*, count);
    }

    /// Puts the components of the tuples of a group together, and every name
    /// that a component is read into. That can bring more tuples together, so
    /// it is repeated until nothing changes.
    fn joinComponents(self: *ValueNames) Error!bool {
        self.tuples.clearRetainingCapacity();
        var changed = false;
        for (self.tuple_makers.items) |maker| {
            const tuple = (try self.tuples.getOrPutValue(self.arena, self.representative(localName(maker)), maker)).value_ptr.*;
            if (tuple == maker) continue;
            const count = self.componentCount(maker);
            try self.countComponents(tuple, count);
            for (0..count) |index| {
                if (try self.join(componentName(tuple, @intCast(index)), componentName(maker, @intCast(index)))) changed = true;
            }
        }
        for (self.component_reads.items) |read| {
            const tuple = self.tupleOf(localName(read.object)) orelse continue;
            if (read.index > max_component_index) continue;
            try self.countComponents(tuple, read.index + 1);
            if (try self.join(localName(read.dest), componentName(tuple, read.index))) changed = true;
        }
        return changed;
    }

    fn findParameters(self: *ValueNames, function: *const ir.Function) Error!void {
        for (0..@min(function.param_conventions.len, ParameterSet.bit_length)) |index| {
            const behind = try self.parametersOf(self.representative(parameterName(@intCast(index))));
            behind.set(index);
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (self.parts.items) |part| {
                const whole = self.parameters.get(self.representative(part.whole)) orelse continue;
                const behind = try self.parametersOf(self.representative(part.part));
                if (whole.subsetOf(behind.*)) continue;
                behind.setUnion(whole);
                changed = true;
            }
        }
    }

    fn parametersOf(self: *ValueNames, group: Name) Error!*ParameterSet {
        const entry = try self.parameters.getOrPutValue(self.arena, group, ParameterSet.initEmpty());
        return entry.value_ptr;
    }

    const Builder = struct {
        names: *ValueNames,
        function: *const ir.Function,
        facts: ?*const ProgramUniqueness,
        block_index: usize = 0,
        next_id: arc_liveness.InstructionId = 0,

        /// `case_dest` is the local that the innermost enclosing `case_block`
        /// leaves its value in, which is where a `case_break` puts its value.
        fn addStream(self: *Builder, stream: []const ir.Instruction, case_dest: ?ir.LocalId) Error!void {
            for (stream) |*instruction| {
                self.next_id += 1;
                try self.addInstruction(instruction, case_dest);

                const Children = struct {
                    builder: *Builder,
                    case_dest: ?ir.LocalId,
                    failure: ?Error = null,

                    fn visit(children: *@This(), child: ir.ChildStream) void {
                        if (children.failure != null) return;
                        children.builder.addStream(child.stream, children.case_dest) catch |err| {
                            children.failure = err;
                        };
                    }
                };
                var children = Children{
                    .builder = self,
                    .case_dest = if (instruction.* == .case_block) instruction.case_block.dest else case_dest,
                };
                ir.forEachChildStream(instruction, &children, Children.visit);
                if (children.failure) |err| return err;

                // A structured instruction uses the results of its arms when
                // they have run.
                try self.addUses(instruction, self.next_id - 1);
            }
        }

        fn addUses(self: *Builder, instruction: *const ir.Instruction, position: arc_liveness.InstructionId) Error!void {
            const arena = self.names.arena;
            var uses: arc_liveness.UseList = .{};
            defer uses.deinit(arena);
            try arc_liveness.collectUses(arena, instruction.*, &uses);
            for (uses.slice()) |used| {
                const last = try self.names.last_uses.getOrPutValue(arena, used, position);
                last.value_ptr.* = @max(last.value_ptr.*, position);
            }
        }

        fn same(self: *Builder, left: ir.LocalId, right: ir.LocalId) Error!void {
            _ = try self.names.join(localName(left), localName(right));
        }

        fn sameIfAny(self: *Builder, left: ir.LocalId, right: ?ir.LocalId) Error!void {
            if (right) |local| try self.same(left, local);
        }

        fn partOf(self: *Builder, part: ir.LocalId, whole: ir.LocalId) Error!void {
            try self.names.parts.append(self.names.arena, .{ .part = localName(part), .whole = localName(whole) });
        }

        fn addTupleMaker(self: *Builder, local: ir.LocalId) Error!void {
            try self.names.tuple_makers.append(self.names.arena, local);
        }

        fn addResult(self: *Builder, dest: ir.LocalId, callee: uniqueness_interprocedural.Callee) Error!void {
            try self.addTupleMaker(dest);
            const contract = try callee.contract(self.names.arena, self.facts);
            switch (contract.components) {
                .unseen => {},
                .known => |components| try self.names.countComponents(dest, @intCast(@min(components.len, max_component_index))),
            }
        }

        fn addJump(self: *Builder, target: ir.LabelId) void {
            for (self.function.body[0 .. self.block_index + 1]) |block| {
                if (block.label == target) self.names.has_backward_jump = true;
            }
        }

        fn addInstruction(self: *Builder, instruction: *const ir.Instruction, case_dest: ?ir.LocalId) Error!void {
            switch (instruction.*) {
                // Another name for the same value.
                .local_get => |alias| try self.same(alias.dest, alias.source),
                .local_set => |alias| try self.same(alias.dest, alias.value),
                .move_value => |alias| try self.same(alias.dest, alias.source),
                .share_value => |alias| try self.same(alias.dest, alias.source),
                .copy_value => |alias| try self.same(alias.dest, alias.source),
                .borrow_value => |alias| try self.same(alias.dest, alias.source),
                .optional_unwrap => |alias| try self.same(alias.dest, alias.source),
                .unwrap_error_union => |alias| try self.same(alias.dest, alias.source),
                .param_get => |parameter| _ = try self.names.join(localName(parameter.dest), parameterName(parameter.index)),

                // One of several values.
                .error_catch => |either| {
                    try self.same(either.dest, either.source);
                    try self.same(either.dest, either.catch_value);
                },
                .phi => |phi| for (phi.sources) |source| try self.same(phi.dest, source.value),
                .if_expr => |branch| {
                    try self.sameIfAny(branch.dest, branch.then_result);
                    try self.sameIfAny(branch.dest, branch.else_result);
                },
                .case_block => |case_block| {
                    for (case_block.arms) |arm| try self.sameIfAny(case_block.dest, arm.result);
                    try self.sameIfAny(case_block.dest, case_block.default_result);
                },
                .switch_literal => |switch_literal| {
                    for (switch_literal.cases) |case| try self.sameIfAny(switch_literal.dest, case.result);
                    try self.sameIfAny(switch_literal.dest, switch_literal.default_result);
                },
                .union_switch => |union_switch| {
                    for (union_switch.cases) |case| {
                        for (case.field_bindings) |binding| try self.partOf(binding.local_index, union_switch.scrutinee);
                    }
                    try self.sameIfAny(union_switch.dest, union_switch.else_result);
                },
                .try_call_named => |call| {
                    try self.sameIfAny(call.dest, call.handler_result);
                    try self.sameIfAny(call.dest, call.success_result orelse call.payload_local);
                },
                .case_break => |case_break| {
                    if (case_dest) |dest| try self.sameIfAny(dest, case_break.value);
                },
                .jump => |jump| {
                    self.addJump(jump.target);
                    if (jump.bind_dest) |dest| try self.sameIfAny(dest, jump.value);
                },

                // A part that is read without taking it out of the whole.
                .index_get => |read| {
                    try self.partOf(read.dest, read.object);
                    try self.names.component_reads.append(self.names.arena, read);
                },
                .field_get => |read| try self.partOf(read.dest, read.object),
                .variant_payload_get => |read| try self.partOf(read.dest, read.scrutinee),
                .protocol_box_unbox => |read| try self.partOf(read.dest, read.box),

                // Where tuples come from.
                .tuple_init => |init| {
                    try self.addTupleMaker(init.dest);
                    for (init.elements, 0..) |element, index| {
                        if (index > max_component_index) break;
                        _ = try self.names.join(localName(element), componentName(init.dest, @intCast(index)));
                    }
                    try self.names.countComponents(init.dest, @intCast(@min(init.elements.len, max_component_index)));
                },
                .call_direct => |call| try self.addResult(call.dest, calleeWithId(self.facts, call.function)),
                .call_named => |call| try self.addResult(call.dest, calleeNamed(self.facts, call.name)),
                .call_builtin => |call| try self.addResult(call.dest, .{ .runtime = call.name }),
                .call_closure => |call| try self.addTupleMaker(call.dest),
                .call_dispatch => |call| try self.addTupleMaker(call.dest),
                .protocol_dispatch => |call| try self.addTupleMaker(call.dest),

                .branch => |branch| self.addJump(branch.target),
                .cond_branch => |branch| {
                    self.addJump(branch.then_target);
                    self.addJump(branch.else_target);
                },
                .switch_tag => |switch_tag| {
                    for (switch_tag.cases) |case| self.addJump(case.target);
                    self.addJump(switch_tag.default);
                },

                // These give a value no second name. What stores a value holds
                // a reference of its own, and so does an element that is read
                // from a list or map.
                .const_int,
                .const_float,
                .const_string,
                .const_bool,
                .const_atom,
                .const_nil,
                .list_init,
                .list_cons,
                .map_init,
                .struct_init,
                .union_init,
                .box_as_protocol,
                .protocol_box_vtable_eq,
                .enum_literal,
                .field_set,
                .list_len_check,
                .list_get,
                .list_is_not_empty,
                .list_head,
                .list_tail,
                .map_has_key,
                .map_get,
                .binary_op,
                .unary_op,
                .tail_call,
                .set_safety,
                .guard_block,
                .switch_return,
                .union_switch_return,
                .optional_dispatch,
                .match_atom,
                .match_variant_tag,
                .match_int,
                .match_float,
                .match_string,
                .match_type,
                .match_fail,
                .match_error_return,
                .ret_raise,
                .ret,
                .cond_return,
                .make_closure,
                .capture_get,
                .bin_len_check,
                .bin_read_int,
                .bin_read_float,
                .bin_slice,
                .bin_read_utf8,
                .bin_match_prefix,
                .retain,
                .release,
                .reset,
                .reuse_alloc,
                .int_widen,
                .float_widen,
                .typed_undef,
                .dbg_stmt,
                .dbg_var,
                => {},
            }
        }
    };
};

// ============================================================
// The walk through a function
// ============================================================

/// What holds at one point of a function.
const State = struct {
    /// Control can get here.
    reachable: bool = true,
    /// The names that hold the only reference to their value.
    unique: std.AutoHashMapUnmanaged(Name, Holder) = .empty,
    /// Names of tuples that will be used again.
    live_tuples: std.AutoHashMapUnmanaged(Name, Tuple) = .empty,
    /// Components that were read and not retained yet. The first retain is the
    /// reference that the new name holds, not one more.
    unretained: std.AutoHashMapUnmanaged(Name, void) = .empty,

    const Holder = struct {
        condition: ParameterSet,
        /// For a component of a tuple: the name that has taken it out. While
        /// the tuple exists both hold a reference.
        taken_by: ?Name = null,
    };

    /// What is known of the tuple that a name stands for. What comes later is
    /// true on more ways to a point.
    const Tuple = enum {
        /// It is the result of a function for which no `return` has been
        /// analyzed yet.
        unseen,
        /// It was made here, or it is the result of another function.
        known,
        /// The name can stand for something else.
        uncertain,

        fn meet(self: Tuple, other: ?Tuple) Tuple {
            return @enumFromInt(@max(@intFromEnum(self), @intFromEnum(other orelse .uncertain)));
        }
    };

    const never: State = .{ .reachable = false };

    fn clone(self: *const State, arena: std.mem.Allocator) Error!State {
        return .{
            .reachable = self.reachable,
            .unique = try self.unique.clone(arena),
            .live_tuples = try self.live_tuples.clone(arena),
            .unretained = try self.unretained.clone(arena),
        };
    }

    /// Control gets here in this state and in `other`: keeps what both say.
    fn merge(self: *State, arena: std.mem.Allocator, other: *const State) Error!void {
        if (!other.reachable) return;
        if (!self.reachable) {
            self.* = try other.clone(arena);
            return;
        }
        var ended: std.ArrayListUnmanaged(Name) = .empty;
        var holders = self.unique.iterator();
        while (holders.next()) |entry| {
            const there = other.unique.get(entry.key_ptr.*);
            if (there == null or there.?.taken_by != entry.value_ptr.taken_by) {
                try ended.append(arena, entry.key_ptr.*);
                continue;
            }
            entry.value_ptr.condition.setUnion(there.?.condition);
        }
        for (ended.items) |name| _ = self.unique.remove(name);

        var tuples = self.live_tuples.iterator();
        while (tuples.next()) |entry| entry.value_ptr.* = entry.value_ptr.meet(other.live_tuples.get(entry.key_ptr.*));
        tuples = other.live_tuples.iterator();
        while (tuples.next()) |entry| _ = try self.live_tuples.getOrPutValue(arena, entry.key_ptr.*, .uncertain);

        ended.clearRetainingCapacity();
        var reads = self.unretained.keyIterator();
        while (reads.next()) |name| {
            if (!other.unretained.contains(name.*)) try ended.append(arena, name.*);
        }
        for (ended.items) |name| _ = self.unretained.remove(name);
    }
};

const Analyzer = struct {
    /// Everything that the analysis allocates for itself.
    arena: std.mem.Allocator,
    function: *const ir.Function,
    facts: ?*const ProgramUniqueness,
    ownership: ?*const arc_liveness.ArcOwnership,
    names: ValueNames,
    state: State = .{},
    /// Numbers the instructions as `arc_liveness` does: an instruction before
    /// its children, the children in the order of `ir.forEachChildStream`.
    next_id: arc_liveness.InstructionId = 0,
    /// The enclosing `case_block`s, innermost last.
    enclosing_cases: std.ArrayListUnmanaged(EnclosingCase) = .empty,
    /// What holds when control jumps to a block.
    block_entries: std.AutoHashMapUnmanaged(ir.LabelId, State) = .empty,
    /// Used by `handOver`.
    groups: std.ArrayListUnmanaged(Name) = .empty,

    /// The parameters that are unique whenever the function is called.
    unique_on_entry: ParameterSet = ParameterSet.initEmpty(),
    contract: Contract = .unrefuted,
    sites: ?*Uniqueness = null,
    sites_allocator: std.mem.Allocator = undefined,
    calls: ?*std.ArrayListUnmanaged(CallArguments) = null,
    calls_allocator: std.mem.Allocator = undefined,

    const EnclosingCase = struct {
        dest: ir.LocalId,
        /// What holds after the arms that have been walked.
        after: State = .never,
    };

    const Call = struct {
        contract: Contract,
        arguments: []const Condition,

        /// When a value is unique that the called function calls unique under
        /// `condition`, which speaks about the function's parameters.
        fn resolve(self: *const Call, condition: Condition) Condition {
            const needed = condition orelse return null;
            var total = ParameterSet.initEmpty();
            var positions = needed.iterator(.{});
            while (positions.next()) |position| {
                if (position >= self.arguments.len) return null;
                total.setUnion(self.arguments[position] orelse return null);
            }
            return total;
        }
    };

    fn init(
        arena: std.mem.Allocator,
        function: *const ir.Function,
        facts: ?*const ProgramUniqueness,
        ownership: ?*const arc_liveness.ArcOwnership,
    ) Error!Analyzer {
        return .{
            .arena = arena,
            .function = function,
            .facts = facts,
            .ownership = ownership,
            .names = try ValueNames.build(arena, function, facts),
        };
    }

    fn run(self: *Analyzer) Error!void {
        if (self.ownership) |ownership| {
            // Last uses are looked up by instruction number, so the table must
            // be about the function as it is now.
            arc_liveness.assertConsumerWalkMatches(ownership, try arc_liveness.countInstructionRecords(self.arena, self.function));
        }
        for (self.function.body, 0..) |block, block_index| {
            try self.enterBlock(block.label, block_index == 0);
            try self.walkStream(block.instructions);
        }
    }

    fn enterBlock(self: *Analyzer, label: ir.LabelId, is_first: bool) Error!void {
        if (self.names.has_backward_jump) {
            // A later block can lead here, and what holds there is not known.
            self.state = .{};
        } else if (is_first) {
            for (self.function.param_conventions, 0..) |convention, index| {
                if (convention != .owned or index >= ParameterSet.bit_length) continue;
                var itself = ParameterSet.initEmpty();
                itself.set(index);
                try self.state.unique.put(self.arena, parameterName(@intCast(index)), .{ .condition = itself });
            }
        } else {
            if (self.block_entries.getPtr(label)) |jumped| try self.state.merge(self.arena, jumped);
            if (!self.state.reachable) self.state = .{};
        }
    }

    fn walkStream(self: *Analyzer, stream: []const ir.Instruction) Error!void {
        for (stream) |*instruction| {
            const id = self.next_id;
            self.next_id += 1;
            try self.apply(instruction, id);
            try self.endTuples(instruction, id);
        }
    }

    // ---- what the instructions are made of -------------------

    fn conditionOf(self: *const Analyzer, local: ir.LocalId) Condition {
        const holder = self.state.unique.get(localName(local)) orelse return null;
        return holder.condition;
    }

    /// The tuple that `local` stands for on every way to here, if there is one.
    fn tupleIn(self: *const Analyzer, local: ir.LocalId) ?State.Tuple {
        const tuple = self.state.live_tuples.get(localName(local)) orelse return null;
        return if (tuple == .uncertain) null else tuple;
    }

    /// Will one of the names in a group be used again as a tuple?
    fn isLive(self: *const Analyzer, group: Name) bool {
        if (self.state.live_tuples.count() == 0) return false;
        const members = self.names.members.getPtr(group) orelse return self.state.live_tuples.contains(group);
        return for (members.items) |name| {
            if (self.state.live_tuples.contains(name)) break true;
        } else false;
    }

    /// `dest` gets a value, which is unique if `condition` is not null.
    fn define(self: *Analyzer, dest: ir.LocalId, condition: Condition) Error!void {
        const name = localName(dest);
        _ = self.state.unretained.remove(name);
        _ = self.state.live_tuples.remove(name);
        _ = self.state.unique.remove(name);
        const set = condition orelse return;
        if (!self.state.reachable) return;
        try self.state.unique.put(self.arena, name, .{ .condition = set });
    }

    /// `dest` gets a tuple whose components are unique under `conditions`.
    fn defineTuple(self: *Analyzer, dest: ir.LocalId, conditions: []const Condition, kind: State.Tuple) Error!void {
        if (!self.state.reachable) return;
        const group = self.names.representative(localName(dest));
        const tuple = self.names.tupleOf(group) orelse return;
        // The components of two tuples of a group go by the same names, so
        // they can be followed only while there is one.
        const is_followed = !self.isLive(group);
        try self.state.live_tuples.put(self.arena, localName(dest), kind);
        for (0..self.names.componentCount(tuple)) |index| {
            const component = componentName(tuple, @intCast(index));
            _ = self.state.unique.remove(component);
            const condition = if (is_followed and index < conditions.len) conditions[index] else null;
            if (condition) |set| try self.state.unique.put(self.arena, component, .{ .condition = set });
        }
    }

    /// No name of the group holds the only reference any more.
    fn forgetGroup(self: *Analyzer, group: Name) void {
        if (self.names.members.getPtr(group)) |members| {
            for (members.items) |name| _ = self.state.unique.remove(name);
        } else {
            _ = self.state.unique.remove(group);
        }
    }

    /// Something else may refer to the value of `local` from now on, or
    /// `local` gives its reference away. What refers to a tuple refers to its
    /// components as well.
    fn handOver(self: *Analyzer, local: ir.LocalId) Error!void {
        if (!self.state.reachable) return;
        self.groups.clearRetainingCapacity();
        try self.groups.append(self.arena, self.names.representative(localName(local)));
        var next: usize = 0;
        while (next < self.groups.items.len) : (next += 1) {
            const group = self.groups.items[next];
            if (self.names.parameters.get(group)) |parameters| self.contract.keeps.setUnion(parameters);
            self.forgetGroup(group);
            const tuple = self.names.tupleOf(group) orelse continue;
            for (0..self.names.componentCount(tuple)) |index| {
                const component = self.names.representative(componentName(tuple, @intCast(index)));
                if (std.mem.indexOfScalar(Name, self.groups.items, component) != null) continue;
                try self.groups.append(self.arena, component);
            }
        }
    }

    /// `dest` takes the place of `source`, with the reference that it holds.
    fn move(self: *Analyzer, dest: ir.LocalId, source: ir.LocalId) Error!void {
        if (!self.state.reachable) return;
        const from = localName(source);
        const to = localName(dest);
        const group = self.names.representative(from);
        const condition = self.conditionOf(source);
        const unretained = self.state.unretained.contains(from);
        if (condition != null) {
            self.forgetGroup(group);
        } else if (self.names.members.getPtr(group)) |members| {
            // The name that has taken a component out of a tuple can move on
            // before the tuple ends.
            for (members.items) |name| {
                const holder = self.state.unique.getPtr(name) orelse continue;
                if (holder.taken_by == from) holder.taken_by = to;
            }
        }
        try self.define(dest, condition);
        if (unretained) {
            _ = self.state.unretained.remove(from);
            try self.state.unretained.put(self.arena, to, {});
        }
        if (self.state.live_tuples.get(from)) |tuple| try self.state.live_tuples.put(self.arena, to, tuple);
    }

    /// `dest` is one more name for the value of `source`, without a reference
    /// of its own.
    fn borrow(self: *Analyzer, dest: ir.LocalId, source: ir.LocalId) Error!void {
        try self.define(dest, null);
        if (self.state.live_tuples.get(localName(source))) |tuple| try self.state.live_tuples.put(self.arena, localName(dest), tuple);
    }

    /// An arm of a branch ends, and `value` goes to the local that the branch
    /// leaves its value in.
    fn yield(self: *Analyzer, dest: ir.LocalId, value: ?ir.LocalId) Error!void {
        const result = value orelse return self.define(dest, null);
        if (self.conditionOf(result) == null and self.tupleIn(result) == null) try self.handOver(result);
        try self.move(dest, result);
    }

    /// Ends the tuples whose last name `instruction` used for the last time.
    /// The names that have taken a component out hold the only reference then.
    fn endTuples(self: *Analyzer, instruction: *const ir.Instruction, id: arc_liveness.InstructionId) Error!void {
        if (self.state.live_tuples.count() == 0) return;
        var uses: arc_liveness.UseList = .{};
        defer uses.deinit(self.arena);
        try arc_liveness.collectUses(self.arena, instruction.*, &uses);
        for (uses.slice()) |used| {
            const name = localName(used);
            if (!self.state.live_tuples.contains(name) or !self.isLastUse(used, id)) continue;
            _ = self.state.live_tuples.remove(name);
            if (self.isLive(self.names.representative(name))) continue;
            const tuple = self.names.tupleOf(name) orelse continue;
            for (0..self.names.componentCount(tuple)) |index| {
                const ended = self.state.unique.fetchRemove(componentName(tuple, @intCast(index))) orelse continue;
                const taker = ended.value.taken_by orelse continue;
                try self.state.unique.put(self.arena, taker, .{ .condition = ended.value.condition });
            }
        }
    }

    /// The instruction with number `id`, which has just been walked with its
    /// children, uses `local` for the last time.
    fn isLastUse(self: *const Analyzer, local: ir.LocalId, id: arc_liveness.InstructionId) bool {
        if (self.ownership) |ownership| {
            if (ownership.isLastUseAt(local, id)) return true;
        }
        const last = self.names.last_uses.get(local) orelse return true;
        return last < self.next_id;
    }

    fn recordSite(self: *Analyzer, id: arc_liveness.InstructionId, condition: Condition) Error!void {
        const uniqueness = self.sites orelse return;
        const is_unique = if (condition) |needed| needed.subsetOf(self.unique_on_entry) else false;
        try uniqueness.sites.put(self.sites_allocator, id, is_unique);
    }

    /// Does to the arguments what a call does, and says what its result is.
    fn call(
        self: *Analyzer,
        id: arc_liveness.InstructionId,
        callee: uniqueness_interprocedural.Callee,
        arguments: []const ir.LocalId,
    ) Error!Call {
        const conditions = try (if (self.calls == null) self.arena else self.calls_allocator).alloc(Condition, arguments.len);
        for (conditions, arguments, 0..) |*condition, argument, position| {
            condition.* = self.conditionOf(argument);
            for (arguments, 0..) |other, other_position| {
                // The function gets at the value through the other argument too.
                if (other_position != position and self.names.sameValue(argument, other)) condition.* = null;
            }
        }
        if (self.calls) |calls| try calls.append(self.calls_allocator, .{ .callee = callee, .conditions = conditions });
        if (callee.changedPosition()) |position| {
            if (position < arguments.len) try self.recordSite(id, conditions[position]);
        }
        const contract = try callee.contract(self.arena, self.facts);
        for (arguments, 0..) |argument, position| {
            if (callee.consumes(position) or contract.mayKeep(position)) try self.handOver(argument);
        }
        return .{ .contract = contract, .arguments = conditions };
    }

    /// `dest` gets the result of a call.
    fn defineResult(self: *Analyzer, dest: ir.LocalId, made: *const Call) Error!void {
        try self.define(dest, made.resolve(made.contract.result));
        const kind: State.Tuple = if (made.contract.components == .unseen) .unseen else .known;
        const tuple = self.names.tupleOf(localName(dest)) orelse return;
        const count = self.names.componentCount(tuple);
        if (count == 0 and kind == .known) return;
        const conditions = try self.arena.alloc(Condition, count);
        for (conditions, 0..) |*condition, index| condition.* = made.resolve(made.contract.component(index));
        try self.defineTuple(dest, conditions, kind);
    }

    /// The function returns `value`.
    fn returnValue(self: *Analyzer, value: ?ir.LocalId) Error!void {
        if (!self.state.reachable) return;
        const returned = value orelse return;
        try self.returnResult(self.conditionOf(returned), try self.returnedComponents(returned));
        try self.handOver(returned);
    }

    fn returnedComponents(self: *Analyzer, returned: ir.LocalId) Error!Contract.Components {
        const nothing: Contract.Components = .{ .known = &.{} };
        const kind = self.tupleIn(returned) orelse return nothing;
        const tuple = self.names.tupleOf(localName(returned)) orelse return nothing;
        const conditions = try self.arena.alloc(Condition, self.names.componentCount(tuple));
        var all_unique = true;
        for (conditions, 0..) |*condition, index| {
            const holder = self.state.unique.get(componentName(tuple, @intCast(index)));
            condition.* = if (holder != null and holder.?.taken_by == null) holder.?.condition else null;
            if (condition.* == null) all_unique = false;
        }
        // The result of a function that is not known to return yet: how many
        // components it has is not known either.
        if (all_unique and kind == .unseen) return .unseen;
        return .{ .known = conditions };
    }

    fn returnResult(self: *Analyzer, result: Condition, components: Contract.Components) Error!void {
        self.contract = try self.contract.join(.{
            .keeps = ParameterSet.initEmpty(),
            .result = result,
            .components = components,
        }, self.arena);
    }

    /// Control goes on in the block `target`.
    fn jumpTo(self: *Analyzer, target: ir.LabelId) Error!void {
        const entry = try self.block_entries.getOrPutValue(self.arena, target, .never);
        try entry.value_ptr.merge(self.arena, &self.state);
    }

    /// Walks an arm of a branch from `before` on, leaves its value in `dest`,
    /// and adds the state at its end to `after`.
    fn walkArm(
        self: *Analyzer,
        before: State,
        stream: []const ir.Instruction,
        dest: ?ir.LocalId,
        value: ?ir.LocalId,
        after: *State,
    ) Error!void {
        self.state = before;
        try self.walkStream(stream);
        if (dest) |local| try self.yield(local, value);
        try after.merge(self.arena, &self.state);
    }

    fn walkReturningArm(
        self: *Analyzer,
        before: State,
        stream: []const ir.Instruction,
        value: ?ir.LocalId,
        after: *State,
    ) Error!void {
        self.state = before;
        try self.walkStream(stream);
        if (value) |returned| {
            try self.returnValue(returned);
            self.state = .never;
        }
        try after.merge(self.arena, &self.state);
    }

    /// What `instruction` does to the state. Every instruction has a case, and
    /// a new one must get one: what is forgotten here corrupts values.
    fn apply(self: *Analyzer, instruction: *const ir.Instruction, id: arc_liveness.InstructionId) Error!void {
        switch (instruction.*) {
            // ---- new collections, which nothing else can refer to yet ----
            .list_init => |init_list| {
                for (init_list.elements) |element| try self.handOver(element);
                try self.define(init_list.dest, uniqueness_contract.always);
            },
            .map_init => |init_map| {
                for (init_map.entries) |entry| {
                    try self.handOver(entry.key);
                    try self.handOver(entry.value);
                }
                try self.define(init_map.dest, uniqueness_contract.always);
            },
            .list_cons => |cons| {
                // `List.cons` works in the tail if the tail is unique, and
                // makes a new list otherwise.
                try self.handOver(cons.head);
                try self.handOver(cons.tail);
                try self.define(cons.dest, uniqueness_contract.always);
            },
            .list_tail => |tail| {
                try self.recordSite(id, self.conditionOf(tail.list));
                if (tail.consume_source) try self.handOver(tail.list);
                try self.define(tail.dest, uniqueness_contract.always);
            },
            // There is no cell behind `nil`.
            .const_nil => |nil| try self.define(nil.dest, uniqueness_contract.always),

            // ---- tuples, which hold the references to their components ----
            .tuple_init => |init_tuple| try self.makeTuple(init_tuple.dest, init_tuple.elements),
            .index_get => |read| {
                try self.define(read.dest, null);
                if (!self.state.reachable) return;
                try self.state.unretained.put(self.arena, localName(read.dest), {});
                if (read.index > max_component_index) return;
                const tuple = self.names.tupleOf(localName(read.object)) orelse return;
                const component = componentName(tuple, read.index);
                const holder = self.state.unique.getPtr(component) orelse return;
                if (holder.taken_by == null and self.tupleIn(read.object) != null) {
                    holder.taken_by = localName(read.dest);
                } else {
                    // Two names have taken it out, so there will be two
                    // references when the tuple is gone. Or it is not certain
                    // that this name has taken it out of this tuple.
                    _ = self.state.unique.remove(component);
                }
            },

            // ---- other names for the same value ----
            .local_get => |alias| try self.move(alias.dest, alias.source),
            .local_set => |alias| try self.move(alias.dest, alias.value),
            .move_value => |alias| try self.move(alias.dest, alias.source),
            .optional_unwrap => |alias| try self.move(alias.dest, alias.source),
            .unwrap_error_union => |alias| try self.move(alias.dest, alias.source),
            .borrow_value => |alias| try self.borrow(alias.dest, alias.source),
            .param_get => |parameter| {
                const holder = self.state.unique.get(parameterName(parameter.index));
                try self.define(parameter.dest, if (holder) |known| known.condition else null);
            },
            .share_value => |alias| {
                try self.handOver(alias.source);
                try self.define(alias.dest, null);
            },
            .copy_value => |alias| {
                try self.handOver(alias.source);
                try self.define(alias.dest, null);
            },
            .retain => |retained| {
                if (!self.state.unretained.remove(localName(retained.value))) try self.handOver(retained.value);
            },
            .error_catch => |either| {
                try self.handOver(either.source);
                try self.handOver(either.catch_value);
                try self.define(either.dest, null);
            },
            .phi => |phi| {
                for (phi.sources) |source| try self.handOver(source.value);
                try self.define(phi.dest, null);
            },

            // ---- places that keep a value ----
            .struct_init => |init_struct| {
                for (init_struct.fields) |field| try self.handOver(field.value);
                try self.define(init_struct.dest, null);
            },
            .union_init => |init_union| {
                try self.handOver(init_union.value);
                try self.define(init_union.dest, null);
            },
            .box_as_protocol => |box| {
                try self.handOver(box.value);
                try self.define(box.dest, null);
            },
            .make_closure => |closure| {
                for (closure.captures) |captured| try self.handOver(captured);
                try self.define(closure.dest, null);
            },
            .field_set => |field| try self.handOver(field.value),
            .reset => |reset| {
                try self.handOver(reset.source);
                try self.define(reset.dest, null);
            },
            .map_get => |read| {
                // The result can be the default.
                if (read.default) |default| try self.handOver(default);
                try self.define(read.dest, null);
            },

            // ---- calls ----
            .call_builtin => |builtin| {
                const made = try self.call(id, .{ .runtime = builtin.name }, builtin.args);
                try self.defineResult(builtin.dest, &made);
            },
            .call_named => |named| {
                const made = try self.call(id, calleeNamed(self.facts, named.name), named.args);
                try self.defineResult(named.dest, &made);
            },
            .call_direct => |direct| {
                const made = try self.call(id, calleeWithId(self.facts, direct.function), direct.args);
                try self.defineResult(direct.dest, &made);
            },
            .tail_call => |tail| {
                const made = try self.call(id, calleeNamed(self.facts, tail.name), tail.args);
                if (!self.state.reachable) return;
                const components: Contract.Components = switch (made.contract.components) {
                    .unseen => .unseen,
                    .known => |known| resolved: {
                        const conditions = try self.arena.alloc(Condition, known.len);
                        for (conditions, known) |*condition, component| condition.* = made.resolve(component);
                        break :resolved .{ .known = conditions };
                    },
                };
                try self.returnResult(made.resolve(made.contract.result), components);
                self.state = .never;
            },
            // Any function can be behind these.
            .call_closure => |closure| {
                for (closure.args) |argument| try self.handOver(argument);
                try self.define(closure.dest, null);
            },
            .call_dispatch => |dispatch| {
                for (dispatch.args) |argument| try self.handOver(argument);
                try self.define(dispatch.dest, null);
            },
            .protocol_dispatch => |dispatch| {
                try self.handOver(dispatch.receiver);
                for (dispatch.args) |argument| try self.handOver(argument);
                try self.define(dispatch.dest, null);
            },

            // ---- branches ----
            .if_expr => |branch| {
                var after: State = .never;
                const otherwise = try self.state.clone(self.arena);
                var lost: State = .never;
                try self.walkArm(self.state, branch.then_instrs, branch.dest, branch.then_result, if (branch.then_is_noreturn) &lost else &after);
                try self.walkArm(otherwise, branch.else_instrs, branch.dest, branch.else_result, if (branch.else_is_noreturn) &lost else &after);
                self.state = after;
            },
            .case_block => |case_block| {
                try self.enclosing_cases.append(self.arena, .{ .dest = case_block.dest });
                try self.walkStream(case_block.pre_instrs);
                for (case_block.arms) |arm| {
                    try self.walkStream(arm.cond_instrs);
                    const otherwise = try self.state.clone(self.arena);
                    try self.walkCaseArm(arm.body_instrs, arm.result);
                    self.state = otherwise;
                }
                try self.walkCaseArm(case_block.default_instrs, case_block.default_result);
                self.state = self.enclosing_cases.pop().?.after;
            },
            .case_break => |case_break| {
                if (self.enclosing_cases.items.len != 0) try self.leaveCase(case_break.value);
                self.state = .never;
            },
            .switch_literal => |switch_literal| {
                var after: State = .never;
                const before = self.state;
                for (switch_literal.cases) |case| {
                    try self.walkArm(try before.clone(self.arena), case.body_instrs, switch_literal.dest, case.result, &after);
                }
                try self.walkArm(before, switch_literal.default_instrs, switch_literal.dest, switch_literal.default_result, &after);
                self.state = after;
            },
            .switch_return => |switch_return| {
                var after: State = .never;
                const before = self.state;
                for (switch_return.cases) |case| {
                    try self.walkReturningArm(try before.clone(self.arena), case.body_instrs, case.return_value, &after);
                }
                try self.walkReturningArm(before, switch_return.default_instrs, switch_return.default_result, &after);
                self.state = after;
            },
            .union_switch => |union_switch| {
                var after: State = .never;
                const before = self.state;
                for (union_switch.cases) |case| {
                    self.state = try before.clone(self.arena);
                    for (case.field_bindings) |binding| try self.define(binding.local_index, null);
                    try self.walkArm(self.state, case.body_instrs, union_switch.dest, null, &after);
                }
                if (union_switch.has_else) {
                    try self.walkArm(before, union_switch.else_instrs, union_switch.dest, union_switch.else_result, &after);
                }
                self.state = after;
            },
            .union_switch_return => |union_switch| {
                var after: State = .never;
                const before = self.state;
                for (union_switch.cases) |case| {
                    try self.walkArm(try before.clone(self.arena), case.body_instrs, null, null, &after);
                }
                self.state = after;
            },
            .optional_dispatch => |dispatch| {
                var after: State = .never;
                const otherwise = try self.state.clone(self.arena);
                try self.walkArm(self.state, dispatch.nil_instrs, null, null, &after);
                try self.walkArm(otherwise, dispatch.struct_instrs, null, null, &after);
                self.state = after;
            },
            .guard_block => |guard| {
                var after = try self.state.clone(self.arena);
                try self.walkArm(self.state, guard.body, null, null, &after);
                self.state = after;
            },
            .try_call_named => |named| {
                const made = try self.call(id, calleeNamed(self.facts, named.name), named.args);
                var after: State = .never;
                const succeeded = try self.state.clone(self.arena);
                try self.walkArm(self.state, named.handler_instrs, named.dest, named.handler_result, &after);
                self.state = succeeded;
                const payload = named.payload_local orelse named.dest;
                try self.define(payload, made.resolve(made.contract.result));
                try self.walkStream(named.success_instrs);
                if (named.success_result orelse named.payload_local) |value| try self.yield(named.dest, value);
                try after.merge(self.arena, &self.state);
                self.state = after;
            },

            // ---- the end of the function, or of a block ----
            .ret => |returned| {
                try self.returnValue(returned.value);
                self.state = .never;
            },
            .cond_return => |returned| try self.returnValue(returned.value),
            .ret_raise, .match_error_return => self.state = .never,
            .match_fail => |failure| {
                if (failure.message_local) |message| try self.handOver(message);
                self.state = .never;
            },
            .jump => |jump| {
                if (jump.bind_dest) |dest| try self.yield(dest, jump.value);
                try self.jumpTo(jump.target);
                self.state = .never;
            },
            .branch => |branch| {
                try self.jumpTo(branch.target);
                self.state = .never;
            },
            .cond_branch => |branch| {
                try self.jumpTo(branch.then_target);
                try self.jumpTo(branch.else_target);
                self.state = .never;
            },
            .switch_tag => |switch_tag| {
                for (switch_tag.cases) |case| try self.jumpTo(case.target);
                try self.jumpTo(switch_tag.default);
                self.state = .never;
            },

            // ---- instructions that only read their operands ----
            .const_int => |value| try self.define(value.dest, null),
            .const_float => |value| try self.define(value.dest, null),
            .const_string => |value| try self.define(value.dest, null),
            .const_bool => |value| try self.define(value.dest, null),
            .const_atom => |value| try self.define(value.dest, null),
            .enum_literal => |value| try self.define(value.dest, null),
            .typed_undef => |value| try self.define(value.dest, null),
            .field_get => |read| try self.define(read.dest, null),
            .variant_payload_get => |read| try self.define(read.dest, null),
            .protocol_box_unbox => |read| try self.define(read.dest, null),
            .capture_get => |read| try self.define(read.dest, null),
            .list_get => |read| try self.define(read.dest, null),
            .list_head => |read| try self.define(read.dest, null),
            .list_len_check => |check| try self.define(check.dest, null),
            .list_is_not_empty => |check| try self.define(check.dest, null),
            .map_has_key => |check| try self.define(check.dest, null),
            .protocol_box_vtable_eq => |check| try self.define(check.dest, null),
            .match_atom => |check| try self.define(check.dest, null),
            .match_variant_tag => |check| try self.define(check.dest, null),
            .match_int => |check| try self.define(check.dest, null),
            .match_float => |check| try self.define(check.dest, null),
            .match_string => |check| try self.define(check.dest, null),
            .match_type => |check| try self.define(check.dest, null),
            .binary_op => |operation| try self.define(operation.dest, null),
            .unary_op => |operation| try self.define(operation.dest, null),
            .int_widen => |operation| try self.define(operation.dest, null),
            .float_widen => |operation| try self.define(operation.dest, null),
            .bin_len_check => |read| try self.define(read.dest, null),
            .bin_read_float => |read| try self.define(read.dest, null),
            .bin_slice => |read| try self.define(read.dest, null),
            .bin_match_prefix => |read| try self.define(read.dest, null),
            .reuse_alloc => |cell| try self.define(cell.dest, null),
            // Integers and strings, which are never changed in place.
            .bin_read_int, .bin_read_utf8 => {},
            // A name gives its reference back. The value is no longer used
            // through this name; through another one it can still be shared.
            .release => {},
            .set_safety, .dbg_stmt, .dbg_var => {},
        }
    }

    fn walkCaseArm(self: *Analyzer, stream: []const ir.Instruction, value: ?ir.LocalId) Error!void {
        try self.walkStream(stream);
        if (self.state.reachable) try self.leaveCase(value);
    }

    /// Control leaves the innermost `case_block` with `value`.
    fn leaveCase(self: *Analyzer, value: ?ir.LocalId) Error!void {
        const enclosing = &self.enclosing_cases.items[self.enclosing_cases.items.len - 1];
        try self.yield(enclosing.dest, value);
        try enclosing.after.merge(self.arena, &self.state);
    }

    fn makeTuple(self: *Analyzer, dest: ir.LocalId, elements: []const ir.LocalId) Error!void {
        const conditions = try self.arena.alloc(Condition, elements.len);
        for (conditions, elements, 0..) |*condition, element, index| {
            condition.* = self.conditionOf(element);
            for (elements, 0..) |other, other_index| {
                if (other_index != index and self.names.sameValue(element, other)) condition.* = null;
            }
        }
        for (conditions, elements) |condition, element| {
            if (condition == null) {
                try self.handOver(element);
            } else {
                self.forgetGroup(self.names.representative(localName(element)));
            }
        }
        try self.define(dest, null);
        try self.defineTuple(dest, conditions, .known);
    }
};

// ============================================================
// Tests
// ============================================================

const testing = std.testing;
const testing_program = @import("test_uniqueness_program.zig");
const TestProgram = testing_program.TestProgram;
const borrowFrom = testing_program.borrowFrom;
const callTo = testing_program.callTo;
const callToMethod = testing_program.callToMethod;
const changeList = testing_program.changeList;
const changesUniqueList = testing_program.changesUniqueList;
const readComponent = testing_program.readComponent;
const copyOf = testing_program.copyOf;
const eitherOf = testing_program.eitherOf;
const moveTo = testing_program.moveTo;
const newList = testing_program.newList;
const readParameter = testing_program.readParameter;
const retainOf = testing_program.retainOf;
const returnOf = testing_program.returnOf;
const runtimeCall = testing_program.runtimeCall;
const tupleOfLocals = testing_program.tupleOfLocals;

test "uniqueness: a list that nothing else refers to" {
    try testing.expect(try changesUniqueList(&.{ newList(0), moveTo(1, 0), changeList(2, &.{1}) }));
    // A borrow is a name, not a reference, and these functions only read.
    try testing.expect(try changesUniqueList(&.{
        newList(0),
        borrowFrom(1, 0),
        borrowFrom(2, 1),
        runtimeCall(3, "List.get", &.{2}),
        runtimeCall(4, "List:i64.length", &.{2}),
        changeList(5, &.{0}),
    }));
    // What a change returns is unique again.
    try testing.expect(try changesUniqueList(&.{
        newList(0),
        runtimeCall(1, "List.push", &.{ 0, 9 }),
        moveTo(2, 1),
        changeList(3, &.{2}),
    }));
    try testing.expect(try changesUniqueList(&.{
        runtimeCall(0, "List.new_filled", &.{ 8, 9 }),
        .{ .list_cons = .{ .dest = 1, .head = 9, .tail = 0 } },
        .{ .list_tail = .{ .dest = 2, .list = 1 } },
        changeList(3, &.{2}),
    }));
}

test "uniqueness: a second reference ends it, whichever name it comes through" {
    // Each of these keeps the value that local 1 stands for.
    const keepers = [_]ir.Instruction{
        .{ .share_value = .{ .dest = 2, .source = 1 } },
        copyOf(2, 1),
        retainOf(1),
        .{ .list_init = .{ .dest = 2, .elements = &.{1} } },
        .{ .list_cons = .{ .dest = 2, .head = 1, .tail = 9 } },
        .{ .map_init = .{ .dest = 2, .entries = &.{.{ .key = 1, .value = 9 }} } },
        .{ .map_init = .{ .dest = 2, .entries = &.{.{ .key = 9, .value = 1 }} } },
        tupleOfLocals(2, &.{ 9, 1 }),
        .{ .struct_init = .{ .dest = 2, .type_name = "Holder", .fields = &.{.{ .name = "items", .value = 1 }} } },
        .{ .union_init = .{ .dest = 2, .union_type = "Either", .variant_name = "Left", .value = 1 } },
        .{ .box_as_protocol = .{ .dest = 2, .value = 1, .protocol_name = "Show", .target_type_name = "List", .value_zig_type = .any } },
        .{ .make_closure = .{ .dest = 2, .function = 7, .captures = &.{1} } },
        .{ .field_set = .{ .object = 8, .field = "items", .value = 1 } },
        .{ .map_get = .{ .dest = 2, .map = 9, .key = 8, .default = 1 } },
        // Functions that keep the argument, or of which nothing is known.
        runtimeCall(2, "List.push", &.{ 9, 1 }),
        runtimeCall(2, "Map.put", &.{ 9, 8, 1 }),
        runtimeCall(2, "Map.put", &.{ 9, 1, 8 }),
        runtimeCall(2, "Map:i64:list.get", &.{ 9, 8, 1 }),
        runtimeCall(2, "Unheard.of", &.{1}),
        callTo(2, "unheard_of", &.{1}),
        .{ .call_direct = .{ .dest = 2, .function = 99, .args = &.{1}, .arg_modes = &.{} } },
        .{ .call_closure = .{ .dest = 2, .callee = 9, .args = &.{1}, .arg_modes = &.{}, .return_type = .any } },
        .{ .call_dispatch = .{ .dest = 2, .group_id = 3, .args = &.{1}, .arg_modes = &.{} } },
        callToMethod(2, 1, &.{9}),
        callToMethod(2, 9, &.{1}),
    };
    for (keepers) |keeper| {
        errdefer std.debug.print("kept by {s}\n", .{@tagName(keeper)});
        const through_a_borrow = [_]ir.Instruction{ newList(0), borrowFrom(1, 0), keeper, moveTo(3, 0), changeList(4, &.{3}) };
        try testing.expect(!try changesUniqueList(&through_a_borrow));
        const through_a_binding = [_]ir.Instruction{
            newList(5),
            .{ .local_set = .{ .dest = 0, .value = 5 } },
            borrowFrom(6, 0),
            borrowFrom(1, 6),
            keeper,
            moveTo(3, 0),
            changeList(4, &.{3}),
        };
        try testing.expect(!try changesUniqueList(&through_a_binding));
        // The owner has moved on in the meantime.
        const after_a_move = [_]ir.Instruction{ newList(0), borrowFrom(1, 0), moveTo(3, 0), keeper, changeList(4, &.{3}) };
        try testing.expect(!try changesUniqueList(&after_a_move));
    }
}

test "uniqueness: two names of one parameter are names of one value" {
    var functions = TestProgram.init();
    defer functions.deinit();
    try functions.add("tested", &.{.owned}, &.{ readParameter(0, 0), copyOf(1, 0), readParameter(2, 0), changeList(3, &.{2}) });
    try functions.add("caller", &.{}, &.{ newList(0), callTo(1, "tested", &.{0}), newList(2), changeList(3, &.{2}) });
    const program = functions.program();
    var facts = try uniqueness_interprocedural.analyzeProgram(testing.allocator, &program, null);
    defer facts.deinit(testing.allocator);
    try testing.expect(facts.isUniqueOnEntry(0, 0));
    var uniqueness = try analyzeUniqueness(testing.allocator, &functions.functions.items[0], &facts);
    defer uniqueness.deinit(testing.allocator);
    try testing.expect(!uniqueness.isUnique(3));
}

test "uniqueness: a branch keeps only what holds at the end of every way through it" {
    const keeps = [_]ir.Instruction{copyOf(1, 0)};
    const reads = [_]ir.Instruction{ borrowFrom(2, 0), runtimeCall(3, "List.length", &.{2}) };
    const keeps_and_breaks = [_]ir.Instruction{ copyOf(1, 0), .{ .case_break = .{ .value = 1 } } };
    const reads_and_breaks = [_]ir.Instruction{ borrowFrom(2, 0), .{ .case_break = .{ .value = 9 } } };
    const keeps_and_returns = [_]ir.Instruction{ copyOf(1, 0), returnOf(1) };

    const Case = struct { branch: ir.Instruction, unique: bool };
    const cases = [_]Case{
        .{ .branch = .{ .if_expr = .{ .dest = 5, .condition = 9, .then_instrs = &keeps, .then_result = 1, .else_instrs = &.{}, .else_result = null } }, .unique = false },
        .{ .branch = .{ .if_expr = .{ .dest = 5, .condition = 9, .then_instrs = &.{}, .then_result = null, .else_instrs = &keeps, .else_result = 1 } }, .unique = false },
        .{ .branch = .{ .if_expr = .{ .dest = 5, .condition = 9, .then_instrs = &reads, .then_result = 3, .else_instrs = &.{}, .else_result = null } }, .unique = true },
        // The arm that keeps the list leaves the function.
        .{ .branch = .{ .if_expr = .{ .dest = 5, .condition = 9, .then_instrs = &keeps_and_returns, .then_result = null, .else_instrs = &reads, .else_result = 3 } }, .unique = true },
        .{ .branch = .{ .guard_block = .{ .condition = 9, .body = &keeps } }, .unique = false },
        .{ .branch = .{ .guard_block = .{ .condition = 9, .body = &reads } }, .unique = true },
        .{ .branch = .{ .switch_literal = .{ .dest = 5, .scrutinee = 9, .cases = &.{
            .{ .value = .{ .int = 1 }, .body_instrs = &reads, .result = 3 },
            .{ .value = .{ .int = 2 }, .body_instrs = &keeps, .result = 1 },
        }, .default_instrs = &.{}, .default_result = null } }, .unique = false },
        .{ .branch = .{ .case_block = .{ .dest = 5, .pre_instrs = &.{
            .{ .guard_block = .{ .condition = 9, .body = &keeps_and_breaks } },
        }, .arms = &.{}, .default_instrs = &reads, .default_result = 3 } }, .unique = false },
        .{ .branch = .{ .case_block = .{ .dest = 5, .pre_instrs = &.{
            .{ .guard_block = .{ .condition = 9, .body = &reads_and_breaks } },
        }, .arms = &.{}, .default_instrs = &reads, .default_result = 3 } }, .unique = true },
        .{ .branch = .{ .case_block = .{ .dest = 5, .pre_instrs = &.{}, .arms = &.{
            .{ .cond_instrs = &.{}, .condition = 9, .body_instrs = &keeps, .result = 1 },
        }, .default_instrs = &.{}, .default_result = null } }, .unique = false },
        .{ .branch = .{ .union_switch = .{ .dest = 5, .scrutinee = 9, .cases = &.{
            .{ .variant_name = "Some", .field_bindings = &.{}, .body_instrs = &keeps },
            .{ .variant_name = "None", .field_bindings = &.{}, .body_instrs = &.{} },
        } } }, .unique = false },
        .{ .branch = .{ .try_call_named = .{ .dest = 5, .name = "List.length", .args = &.{}, .arg_modes = &.{}, .input_local = 9, .handler_instrs = &keeps, .handler_result = 1 } }, .unique = false },
        .{ .branch = .{ .try_call_named = .{ .dest = 5, .name = "List.length", .args = &.{}, .arg_modes = &.{}, .input_local = 9, .handler_instrs = &reads, .handler_result = 3, .success_instrs = &keeps, .success_result = 1 } }, .unique = false },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}, {s}\n", .{ index, @tagName(case.branch) });
        const instructions = [_]ir.Instruction{ newList(0), case.branch, moveTo(6, 0), changeList(7, &.{6}) };
        try testing.expectEqual(case.unique, try changesUniqueList(&instructions));
    }
}

test "uniqueness: the value of a branch is unique if the value of every arm is" {
    const new = [_]ir.Instruction{newList(1)};
    const also_new = [_]ir.Instruction{ newList(2), runtimeCall(3, "List.push", &.{ 2, 9 }) };
    const kept = [_]ir.Instruction{copyOf(4, 0)};
    const borrowed = [_]ir.Instruction{borrowFrom(4, 0)};
    const Case = struct { other: []const ir.Instruction, result: ir.LocalId, unique: bool };
    for ([_]Case{
        .{ .other = &also_new, .result = 3, .unique = true },
        .{ .other = &.{}, .result = 0, .unique = true },
        .{ .other = &kept, .result = 4, .unique = false },
        .{ .other = &borrowed, .result = 4, .unique = false },
    }) |case| {
        const branch: ir.Instruction = .{ .if_expr = .{ .dest = 5, .condition = 9, .then_instrs = &new, .then_result = 1, .else_instrs = case.other, .else_result = case.result } };
        try testing.expectEqual(case.unique, try changesUniqueList(&.{ newList(0), branch, changeList(6, &.{5}) }));
        const call: ir.Instruction = .{ .try_call_named = .{ .dest = 5, .name = "List.new_empty", .args = &.{}, .arg_modes = &.{}, .input_local = 9, .handler_instrs = case.other, .handler_result = case.result } };
        try testing.expectEqual(case.unique, try changesUniqueList(&.{ newList(0), call, changeList(6, &.{5}) }));
    }
}

test "uniqueness: jumps between blocks" {
    var functions = TestProgram.init();
    defer functions.deinit();
    try functions.add("tested", &.{}, &.{ newList(0), .{ .jump = .{ .target = 1, .value = 0, .bind_dest = 1 } } });
    const function = &functions.functions.items[0];
    const first = function.body[0].instructions;
    const kept = [_]ir.Instruction{ newList(0), copyOf(5, 0), .{ .jump = .{ .target = 1, .value = 0, .bind_dest = 1 } } };
    const second = [_]ir.Instruction{changeList(2, &.{1})};
    const third = [_]ir.Instruction{ newList(0), .{ .jump = .{ .target = 0 } } };
    function.body = &.{ .{ .label = 0, .instructions = first }, .{ .label = 1, .instructions = &second } };
    try testing.expect(try functions.changesUniqueList());
    function.body = &.{ .{ .label = 0, .instructions = &kept }, .{ .label = 1, .instructions = &second } };
    try testing.expect(!try functions.changesUniqueList());
    // With a way back nothing is known at the start of any block.
    function.body = &.{ .{ .label = 0, .instructions = first }, .{ .label = 1, .instructions = &second }, .{ .label = 2, .instructions = &third } };
    try testing.expect(!try functions.changesUniqueList());
}

test "uniqueness: a component of a tuple is unique when the tuple is gone" {
    const Case = struct { instructions: []const ir.Instruction, unique: bool };
    const cases = [_]Case{
        // Taken out at the last use of the tuple.
        .{ .unique = true, .instructions = &.{ newList(0), tupleOfLocals(1, &.{ 0, 9 }), readComponent(2, 1, 0), retainOf(2), changeList(3, &.{2}) } },
        // Taken out before the last use, and bound to another name.
        .{ .unique = true, .instructions = &.{
            newList(0),
            tupleOfLocals(1, &.{ 0, 9 }),
            borrowFrom(4, 1),
            readComponent(2, 4, 0),
            retainOf(2),
            .{ .local_set = .{ .dest = 5, .value = 2 } },
            readComponent(6, 4, 1),
            moveTo(7, 5),
            changeList(3, &.{7}),
        } },
        // The tuple is still used after the change, under its own name or
        // under another one.
        .{ .unique = false, .instructions = &.{ newList(0), tupleOfLocals(1, &.{ 0, 9 }), readComponent(2, 1, 0), retainOf(2), changeList(3, &.{2}), readComponent(4, 1, 0) } },
        .{ .unique = false, .instructions = &.{ newList(0), tupleOfLocals(1, &.{ 0, 9 }), borrowFrom(5, 1), readComponent(2, 5, 0), retainOf(2), changeList(3, &.{2}), readComponent(4, 1, 1) } },
        // Taken out twice.
        .{ .unique = false, .instructions = &.{ newList(0), tupleOfLocals(1, &.{ 0, 9 }), readComponent(2, 1, 0), retainOf(2), readComponent(4, 1, 0), retainOf(4), changeList(3, &.{2}) } },
        // Shared before it went into the tuple, or in there twice.
        .{ .unique = false, .instructions = &.{ newList(0), copyOf(5, 0), tupleOfLocals(1, &.{ 0, 9 }), readComponent(2, 1, 0), retainOf(2), changeList(3, &.{2}) } },
        .{ .unique = false, .instructions = &.{ newList(0), tupleOfLocals(1, &.{ 0, 0 }), readComponent(2, 1, 0), retainOf(2), changeList(3, &.{2}) } },
        // Something keeps the tuple, or the component.
        .{ .unique = false, .instructions = &.{ newList(0), tupleOfLocals(1, &.{ 0, 9 }), .{ .list_init = .{ .dest = 5, .elements = &.{1} } }, readComponent(2, 1, 0), retainOf(2), changeList(3, &.{2}) } },
        .{ .unique = false, .instructions = &.{ newList(0), tupleOfLocals(1, &.{ 0, 9 }), readComponent(2, 1, 0), retainOf(2), copyOf(5, 2), changeList(3, &.{2}) } },
        .{ .unique = false, .instructions = &.{ newList(0), borrowFrom(5, 0), tupleOfLocals(1, &.{ 0, 9 }), readComponent(2, 1, 0), retainOf(2), copyOf(6, 5), changeList(3, &.{2}) } },
        // One of two tuples.
        .{ .unique = true, .instructions = &.{
            newList(0),
            eitherOf(1, &.{ newList(4), tupleOfLocals(5, &.{ 4, 9 }) }, 5, &.{tupleOfLocals(6, &.{ 0, 9 })}, 6),
            readComponent(2, 1, 0),
            retainOf(2),
            changeList(3, &.{2}),
        } },
        .{ .unique = false, .instructions = &.{
            newList(0),
            copyOf(8, 0),
            eitherOf(1, &.{ newList(4), tupleOfLocals(5, &.{ 4, 9 }) }, 5, &.{tupleOfLocals(6, &.{ 8, 9 })}, 6),
            readComponent(2, 1, 0),
            retainOf(2),
            changeList(3, &.{2}),
        } },
        // Both exist, and something else refers to what the first one holds.
        .{ .unique = false, .instructions = &.{
            newList(0),
            copyOf(8, 0),
            tupleOfLocals(6, &.{ 8, 9 }),
            newList(4),
            tupleOfLocals(5, &.{ 4, 9 }),
            eitherOf(1, &.{}, 5, &.{}, 6),
            readComponent(2, 1, 0),
            retainOf(2),
            changeList(3, &.{2}),
        } },
        // A tuple that this function did not make, or the one that it did.
        .{ .unique = false, .instructions = &.{
            newList(0),
            tupleOfLocals(1, &.{ 0, 9 }),
            readParameter(5, 0),
            eitherOf(90, &.{.{ .local_set = .{ .dest = 6, .value = 5 } }}, null, &.{.{ .local_set = .{ .dest = 6, .value = 1 } }}, null),
            readComponent(2, 6, 0),
            retainOf(2),
            readComponent(4, 1, 1),
            changeList(3, &.{2}),
        } },
        .{ .unique = false, .instructions = &.{
            newList(0),
            tupleOfLocals(1, &.{ 0, 9 }),
            readParameter(5, 0),
            eitherOf(90, &.{.{ .local_set = .{ .dest = 6, .value = 1 } }}, null, &.{.{ .local_set = .{ .dest = 6, .value = 5 } }}, null),
            readComponent(2, 6, 0),
            retainOf(2),
            readComponent(4, 1, 1),
            changeList(3, &.{2}),
        } },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        try testing.expectEqual(case.unique, try changesUniqueList(case.instructions));
    }
}
