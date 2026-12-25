//! Puts together what `uniqueness` finds out about the single functions.
//!
//! Two things need the whole program. The first is the contract of every
//! function (`uniqueness_contract`): which arguments it may keep, and when its
//! result is unique. A function hands its arguments on to other functions, so
//! contracts depend on contracts. The search starts with the best contract for
//! every function and analyzes a function again whenever the contract of one
//! that it calls has become worse. It ends, because a contract can only become
//! worse, and when it ends every contract agrees with the body of its function
//! and with the contracts of the functions that it calls.
//!
//! The second is which parameters are unique at every call. That is true of a
//! parameter that a function owns if every call passes a unique value. `calls`
//! holds, for every argument of every call, under which condition on the
//! caller's own parameters it is unique, so this takes no second analysis of
//! any function. A function that can be called in ways that are not in the
//! program's calls (through a closure, a dispatch, a protocol, or as the entry
//! point) can get a shared value from there.

const std = @import("std");
const ir = @import("ir.zig");
const arc_liveness = @import("arc_liveness.zig");
const uniqueness = @import("uniqueness.zig");
const uniqueness_contract = @import("uniqueness_contract.zig");
const uniqueness_decision = @import("uniqueness_decision.zig");
const uniqueness_fixpoint = @import("uniqueness_fixpoint.zig");

const Condition = uniqueness_contract.Condition;
const Contract = uniqueness_contract.Contract;
const ParameterSet = uniqueness_contract.ParameterSet;
const Error = std.mem.Allocator.Error;

/// The functions of a program, by the ways in which a call names them.
pub const FunctionIndex = struct {
    by_id: std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function) = .empty,
    by_name: Names = .empty,
    /// Names without their struct, and as they are written in the source. A
    /// call that comes from a macro can use them.
    by_local_name: Names = .empty,
    by_source_name: Names = .empty,

    const Names = std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const ir.Function));

    fn build(arena: std.mem.Allocator, program: *const ir.Program) Error!FunctionIndex {
        var index: FunctionIndex = .{};
        for (program.functions) |*function| {
            try index.by_id.put(arena, function.id, function);
            try add(&index.by_name, arena, function.name, function);
            try add(&index.by_local_name, arena, function.local_name, function);
            try add(&index.by_source_name, arena, function.source_name, function);
        }
        return index;
    }

    fn add(names: *Names, arena: std.mem.Allocator, name: []const u8, function: *const ir.Function) Error!void {
        if (name.len == 0) return;
        const functions = try names.getOrPutValue(arena, name, .empty);
        try functions.value_ptr.append(arena, function);
    }

    /// What a call to `name` calls. Several functions can have a name; then
    /// the call can mean each of them.
    ///
    /// A function that still has captures is taken as a value somewhere
    /// (`ir.passCapturesAsParameters`). A direct call passes what it captured
    /// in front of the arguments, so they are not where its parameters are:
    /// no more is known of such a call than of one through the closure.
    pub fn named(self: *const FunctionIndex, name: []const u8) Callee {
        for ([_]*const Names{ &self.by_name, &self.by_local_name, &self.by_source_name }) |names| {
            const functions = names.getPtr(name) orelse continue;
            for (functions.items) |function| {
                if (function.captures.len != 0) return .unknown;
            }
            return .{ .program = functions.items };
        }
        return .{ .runtime = name };
    }

    pub fn withId(self: *const FunctionIndex, id: ir.FunctionId) Callee {
        const function = self.by_id.get(id) orelse return .unknown;
        return self.named(function.name);
    }
};

/// What a call can call.
pub const Callee = union(enum) {
    /// A function of the runtime, or a name that means nothing here.
    runtime: []const u8,
    /// One of these functions.
    program: []const *const ir.Function,

    /// Any function.
    pub const unknown: Callee = .{ .program = &.{} };

    /// The functions of the program that the call can mean.
    pub fn functions(self: Callee) []const *const ir.Function {
        return switch (self) {
            .runtime => &.{},
            .program => |candidates| candidates,
        };
    }

    pub fn contract(self: Callee, arena: std.mem.Allocator, facts: ?*const ProgramUniqueness) Error!Contract {
        const candidates = switch (self) {
            .runtime => |name| return uniqueness_contract.runtimeFunction(name),
            .program => |candidates| candidates,
        };
        const known = facts orelse return .unknown;
        if (candidates.len == 0) return .unknown;
        var joined = known.contractOf(candidates[0].id);
        for (candidates[1..]) |function| joined = try joined.join(known.contractOf(function.id), arena);
        return joined;
    }

    /// The call gives the argument at `position` away. (What a function of the
    /// runtime does not only read, its contract says that it keeps.)
    pub fn consumes(self: Callee, position: usize) bool {
        for (self.functions()) |function| {
            if (position < function.param_conventions.len and function.param_conventions[position] == .owned) return true;
        }
        return false;
    }

    /// The position of the collection that the call changes, if it is one of
    /// the calls that change it in place when they can.
    pub fn changedPosition(self: Callee) ?usize {
        const candidates = switch (self) {
            .runtime => |name| return arc_liveness.ownedMutatingBuiltinSlot(name),
            .program => |candidates| candidates,
        };
        if (candidates.len == 0) return null;
        const position = changedPositionOf(candidates[0]) orelse return null;
        for (candidates[1..]) |function| {
            if (changedPositionOf(function) != position) return null;
        }
        return position;
    }

    fn changedPositionOf(function: *const ir.Function) ?usize {
        return arc_liveness.ownedMutatingBuiltinSlot(function.name) orelse uniqueness_decision.ownedReceiverSlot(function);
    }
};

/// What is known about the functions of a program.
pub const ProgramUniqueness = struct {
    /// For each function and each of its parameters: does it own the
    /// parameter, and is the value unique at every call?
    by_function: std.AutoHashMapUnmanaged(ir.FunctionId, []bool) = .empty,
    /// Owns everything below.
    arena: std.heap.ArenaAllocator.State = .init,
    functions: FunctionIndex = .{},
    contracts: std.AutoHashMapUnmanaged(ir.FunctionId, Contract) = .empty,

    pub fn deinit(self: *ProgramUniqueness, allocator: std.mem.Allocator) void {
        var parameters = self.by_function.valueIterator();
        while (parameters.next()) |unique| allocator.free(unique.*);
        self.by_function.deinit(allocator);
        self.arena.promote(allocator).deinit();
    }

    pub fn contractOf(self: *const ProgramUniqueness, function_id: ir.FunctionId) Contract {
        return self.contracts.get(function_id) orelse .unknown;
    }

    pub fn isUniqueOnEntry(self: *const ProgramUniqueness, function_id: ir.FunctionId, position: usize) bool {
        const unique = self.by_function.get(function_id) orelse return false;
        return position < unique.len and unique[position];
    }

    pub fn uniqueOnEntry(self: *const ProgramUniqueness, function_id: ir.FunctionId) ParameterSet {
        var set = ParameterSet.initEmpty();
        const unique = self.by_function.get(function_id) orelse return set;
        for (unique, 0..) |is_unique, position| {
            if (is_unique and position < ParameterSet.bit_length) set.set(position);
        }
        return set;
    }
};

/// Analyzes the program. `ownerships`, if given, must have been computed for
/// the functions as they are now.
pub fn analyzeProgram(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    ownerships: ?*const arc_liveness.ProgramArcOwnership,
) Error!ProgramUniqueness {
    var arena = std.heap.ArenaAllocator.init(allocator);
    var facts: ProgramUniqueness = .{};
    errdefer {
        facts.arena = arena.state;
        facts.deinit(allocator);
    }
    facts.functions = try FunctionIndex.build(arena.allocator(), program);
    var search = Search{
        .allocator = allocator,
        .arena = arena.allocator(),
        .scratch = std.heap.ArenaAllocator.init(allocator),
        .program = program,
        .facts = &facts,
        .ownerships = ownerships,
    };
    defer search.scratch.deinit();
    try search.findContracts();
    try search.findUniqueParameters();
    facts.arena = arena.state;
    return facts;
}

const Search = struct {
    allocator: std.mem.Allocator,
    /// Lives as long as the facts.
    arena: std.mem.Allocator,
    /// Lives as long as the search.
    scratch: std.heap.ArenaAllocator,
    program: *const ir.Program,
    facts: *ProgramUniqueness,
    ownerships: ?*const arc_liveness.ProgramArcOwnership,
    /// The calls in each function, as it was analyzed last.
    calls: std.AutoHashMapUnmanaged(ir.FunctionId, []const uniqueness.CallArguments) = .empty,
    /// The functions that call a function.
    callers: std.AutoHashMapUnmanaged(ir.FunctionId, std.ArrayListUnmanaged(ir.FunctionId)) = .empty,

    fn findContracts(self: *Search) Error!void {
        for (self.program.functions) |*function| {
            try self.facts.contracts.put(self.arena, function.id, .unrefuted);
        }
        var analysis_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer analysis_arena.deinit();
        const scratch = self.scratch.allocator();
        var pending = Pending{ .allocator = scratch };
        for (try uniqueness_fixpoint.calleesFirst(scratch, self.program)) |function_id| try pending.add(function_id);
        while (pending.next()) |function_id| {
            const function = self.facts.functions.by_id.get(function_id) orelse continue;
            defer _ = analysis_arena.reset(.retain_capacity);
            const summary = try uniqueness.summarize(
                scratch,
                analysis_arena.allocator(),
                function,
                self.facts,
                if (self.ownerships) |ownerships| ownerships.get(function_id) else null,
            );
            const analyzed_before = try self.calls.fetchPut(scratch, function_id, summary.calls) != null;
            if (!analyzed_before) try self.addCaller(function_id, summary.calls);

            const contract = self.facts.contracts.getPtr(function_id).?;
            var joined = try contract.join(summary.contract, scratch);
            if (joined.eql(contract.*)) continue;
            if (joined.components == .known) {
                joined.components = .{ .known = try self.arena.dupe(Condition, joined.components.known) };
            }
            contract.* = joined;
            const callers = self.callers.getPtr(function_id) orelse continue;
            for (callers.items) |caller| try pending.add(caller);
        }
    }

    fn addCaller(self: *Search, caller: ir.FunctionId, calls: []const uniqueness.CallArguments) Error!void {
        const scratch = self.scratch.allocator();
        for (calls) |call| {
            for (call.callee.functions()) |callee| {
                const callers = try self.callers.getOrPutValue(scratch, callee.id, .empty);
                if (std.mem.indexOfScalar(ir.FunctionId, callers.value_ptr.items, caller) != null) continue;
                try callers.value_ptr.append(scratch, caller);
            }
        }
    }

    fn findUniqueParameters(self: *Search) Error!void {
        const scratch = self.scratch.allocator();
        const called_from_elsewhere = try self.calledFromElsewhere();
        var pending = Pending{ .allocator = scratch };
        for (self.program.functions) |*function| {
            const unique = try self.allocator.alloc(bool, function.param_conventions.len);
            for (unique, function.param_conventions) |*is_unique, convention| {
                is_unique.* = convention == .owned and function.captures.len == 0 and !called_from_elsewhere.contains(function.id);
            }
            errdefer self.allocator.free(unique);
            try self.facts.by_function.put(self.allocator, function.id, unique);
            try pending.add(function.id);
        }
        while (pending.next()) |caller| {
            const unique_in_caller = self.facts.uniqueOnEntry(caller);
            for (self.calls.get(caller) orelse &.{}) |call| {
                for (call.callee.functions()) |callee| {
                    const unique = self.facts.by_function.get(callee.id) orelse continue;
                    var changed = false;
                    for (unique, 0..) |*is_unique, position| {
                        if (!is_unique.*) continue;
                        const condition = if (position < call.conditions.len) call.conditions[position] else null;
                        if (condition) |needed| if (needed.subsetOf(unique_in_caller)) continue;
                        is_unique.* = false;
                        changed = true;
                    }
                    if (changed) try pending.add(callee.id);
                }
            }
        }
    }

    /// The functions that can be called in ways that `calls` does not show.
    fn calledFromElsewhere(self: *Search) Error!ir.ValueEscapingFunctions {
        const scratch = self.scratch.allocator();
        var functions = try ir.collectValueEscapingFunctions(scratch, self.program);
        for (self.program.type_defs) |type_def| {
            const vtable = switch (type_def.kind) {
                .protocol_vtable_instance_def => |instance| instance,
                else => continue,
            };
            if (!vtable.boxed) continue;
            const module = vtable.impl_module orelse continue;
            for (vtable.methods) |method| {
                const symbol = method.impl_local_symbol orelse try ir.qualifiedFunctionSymbol(scratch, .{
                    .function_name = method.method_name,
                    .arity = method.arity,
                });
                const candidates = self.facts.functions.by_local_name.get(symbol) orelse continue;
                for (candidates.items) |function| {
                    const struct_name = function.struct_name orelse continue;
                    if (std.mem.eql(u8, struct_name, module)) try functions.set.put(scratch, function.id, {});
                }
            }
        }
        return functions;
    }
};

/// Functions that have to be looked at, each once, first in first out.
const Pending = struct {
    allocator: std.mem.Allocator,
    queue: std.ArrayListUnmanaged(ir.FunctionId) = .empty,
    first: usize = 0,
    waiting: std.AutoHashMapUnmanaged(ir.FunctionId, void) = .empty,

    fn add(self: *Pending, function_id: ir.FunctionId) Error!void {
        if (self.waiting.contains(function_id)) return;
        try self.waiting.put(self.allocator, function_id, {});
        try self.queue.append(self.allocator, function_id);
    }

    fn next(self: *Pending) ?ir.FunctionId {
        if (self.first == self.queue.items.len) return null;
        const function_id = self.queue.items[self.first];
        self.first += 1;
        _ = self.waiting.remove(function_id);
        return function_id;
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
const changeList = testing_program.changeList;
const copyOf = testing_program.copyOf;
const eitherOf = testing_program.eitherOf;
const listOf = testing_program.listOf;
const moveTo = testing_program.moveTo;
const newList = testing_program.newList;
const readComponent = testing_program.readComponent;
const readParameter = testing_program.readParameter;
const retainOf = testing_program.retainOf;
const returnOf = testing_program.returnOf;
const runtimeCall = testing_program.runtimeCall;
const tupleOfLocals = testing_program.tupleOfLocals;

/// `callee`, which takes one list or map that it only borrows, and functions
/// that it may call.
fn addHelpers(functions: *TestProgram) !void {
    try functions.add("reads", &.{.borrowed}, &.{ readParameter(0, 0), runtimeCall(1, "List.length", &.{0}), returnOf(1) });
    try functions.add("returns", &.{.borrowed}, &.{ readParameter(0, 0), copyOf(1, 0), returnOf(1) });
    try functions.add("returns_in_tuple", &.{.borrowed}, &.{ readParameter(0, 0), copyOf(1, 0), tupleOfLocals(2, &.{ 1, 9 }), returnOf(2) });
}

fn branch(then_instrs: []const ir.Instruction, else_instrs: []const ir.Instruction) ir.Instruction {
    return eitherOf(90, then_instrs, null, else_instrs, null);
}

fn tailCallTo(name: []const u8, args: []const ir.LocalId) ir.Instruction {
    return .{ .tail_call = .{ .name = name, .args = args } };
}

test "uniqueness: a function that keeps its argument, and one that does not" {
    const Case = struct { keeps: bool, callee: []const ir.Instruction };
    const cases = [_]Case{
        .{ .keeps = false, .callee = &.{ readParameter(0, 0), runtimeCall(1, "List.get", &.{0}), returnOf(1) } },
        .{ .keeps = false, .callee = &.{ readParameter(0, 0), borrowFrom(1, 0), callTo(2, "reads", &.{1}), returnOf(2) } },
        .{ .keeps = false, .callee = &.{ readParameter(0, 0), newList(1), runtimeCall(2, "List.append", &.{ 1, 0 }), returnOf(2) } },
        // Returns it.
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), copyOf(1, 0), returnOf(1) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), returnOf(0) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), copyOf(1, 0), tupleOfLocals(2, &.{ 1, 9 }), returnOf(2) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), tupleOfLocals(2, &.{ 0, 9 }), returnOf(2) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), tupleOfLocals(2, &.{ 0, 9 }), tupleOfLocals(3, &.{ 8, 2 }), returnOf(3) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), copyOf(1, 0), listOf(2, &.{1}), returnOf(2) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), runtimeCall(1, "Map.get", &.{ 8, 9, 0 }), returnOf(1) } },
        // Returns a part of it.
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), readComponent(1, 0, 0), retainOf(1), returnOf(1) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), .{ .field_get = .{ .dest = 1, .object = 0, .field = "items" } }, copyOf(2, 1), returnOf(2) } },
        // On one path only.
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), branch(&.{ copyOf(1, 0), returnOf(1) }, &.{}), returnOf(9) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), .{ .switch_return = .{ .scrutinee_param = 0, .cases = &.{
            .{ .value = .{ .int = 1 }, .body_instrs = &.{}, .return_value = 9 },
            .{ .value = .{ .int = 2 }, .body_instrs = &.{copyOf(1, 0)}, .return_value = 1 },
        }, .default_instrs = &.{}, .default_result = 9 } } } },
        // Gives it to something that is not known, or known to keep it.
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), .{ .call_closure = .{ .dest = 1, .callee = 9, .args = &.{0}, .arg_modes = &.{}, .return_type = .any } }, returnOf(9) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), callTo(1, "returns", &.{0}), returnOf(9) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), callTo(1, "returns_in_tuple", &.{0}), returnOf(9) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), callTo(1, "not_in_this_program", &.{0}), returnOf(9) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), tailCallTo("returns", &.{0}) } },
        // Recursion.
        .{ .keeps = false, .callee = &.{ readParameter(0, 0), branch(&.{returnOf(9)}, &.{}), callTo(1, "callee", &.{0}), returnOf(1) } },
        .{ .keeps = false, .callee = &.{ readParameter(0, 0), branch(&.{returnOf(9)}, &.{}), tailCallTo("callee", &.{0}) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), branch(&.{ copyOf(1, 0), returnOf(1) }, &.{}), tailCallTo("callee", &.{0}) } },
        .{ .keeps = true, .callee = &.{ readParameter(0, 0), branch(&.{returnOf(9)}, &.{}), callTo(1, "calls_callee_back", &.{0}), returnOf(9) } },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        // The order of the functions must not matter.
        for ([_]bool{ false, true }) |callee_first| {
            var functions = TestProgram.init();
            defer functions.deinit();
            if (callee_first) try functions.add("callee", &.{.borrowed}, case.callee);
            try addHelpers(&functions);
            try functions.add("calls_callee_back", &.{.borrowed}, &.{ readParameter(0, 0), copyOf(1, 0), callTo(2, "callee", &.{1}), returnOf(1) });
            if (!callee_first) try functions.add("callee", &.{.borrowed}, case.callee);
            try functions.add("caller", &.{}, &.{ newList(0), borrowFrom(1, 0), callTo(2, "callee", &.{1}), moveTo(3, 0), changeList(4, &.{3}) });
            try testing.expectEqual(!case.keeps, try functions.changesUniqueList());
        }
    }
}

test "uniqueness: a function whose result nothing else refers to" {
    // `callee` owns its first parameter and borrows its second one.
    const Case = struct {
        callee: []const ir.Instruction,
        /// Is the result unique if the first argument is, and if it is not?
        unique: bool,
        unique_if_shared: bool,
    };
    const changed = runtimeCall(2, "List.push", &.{ 0, 9 });
    const cases = [_]Case{
        .{ .unique = true, .unique_if_shared = true, .callee = &.{ newList(0), returnOf(0) } },
        .{ .unique = true, .unique_if_shared = true, .callee = &.{ readParameter(0, 0), changed, returnOf(2) } },
        .{ .unique = true, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), returnOf(0) } },
        .{ .unique = true, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), runtimeCall(1, "List.append", &.{ 0, 9 }), returnOf(1) } },
        .{ .unique = false, .unique_if_shared = false, .callee = &.{ readParameter(0, 1), copyOf(1, 0), returnOf(1) } },
        .{ .unique = false, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), copyOf(1, 0), .{ .make_closure = .{ .dest = 3, .function = 9, .captures = &.{1} } }, returnOf(0) } },
        // Two ways to return.
        .{ .unique = true, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), branch(&.{returnOf(0)}, &.{}), newList(1), returnOf(1) } },
        .{ .unique = false, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), readParameter(1, 1), branch(&.{ copyOf(3, 1), returnOf(3) }, &.{}), changed, returnOf(2) } },
        .{ .unique = false, .unique_if_shared = false, .callee = &.{ readParameter(1, 1), branch(&.{ newList(3), returnOf(3) }, &.{}), copyOf(4, 1), returnOf(4) } },
        // Recursion.
        .{ .unique = true, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), branch(&.{returnOf(0)}, &.{}), changed, tailCallTo("callee", &.{ 2, 9 }) } },
        .{ .unique = true, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), branch(&.{returnOf(0)}, &.{}), changed, callTo(3, "callee", &.{ 2, 9 }), returnOf(3) } },
        .{ .unique = false, .unique_if_shared = false, .callee = &.{ readParameter(0, 0), readParameter(1, 1), branch(&.{ copyOf(3, 1), returnOf(3) }, &.{}), changed, callTo(4, "callee", &.{ 2, 1 }), returnOf(4) } },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        for ([_]bool{ true, false }) |argument_is_unique| {
            var functions = TestProgram.init();
            defer functions.deinit();
            try functions.add("callee", &.{ .owned, .borrowed }, case.callee);
            const prepare = if (argument_is_unique) newList(5) else copyOf(5, 0);
            try functions.add("caller", &.{}, &.{ newList(0), prepare, newList(6), borrowFrom(7, 6), callTo(2, "callee", &.{ 5, 7 }), changeList(4, &.{2}) });
            try testing.expectEqual(if (argument_is_unique) case.unique else case.unique_if_shared, try functions.changesUniqueList());
        }
    }
}

test "uniqueness: a function that returns a tuple" {
    const Case = struct { callee: []const ir.Instruction, unique: bool };
    const pair = [_]ir.Instruction{ readParameter(0, 0), readParameter(1, 1) };
    const cases = [_]Case{
        .{ .unique = true, .callee = &(pair ++ .{ tupleOfLocals(2, &.{ 0, 1 }), returnOf(2) }) },
        .{ .unique = true, .callee = &(pair ++ .{ runtimeCall(3, "List.push", &.{ 0, 9 }), tupleOfLocals(2, &.{ 3, 1 }), returnOf(2) }) },
        .{ .unique = false, .callee = &(pair ++ .{ copyOf(3, 0), tupleOfLocals(2, &.{ 0, 3 }), returnOf(2) }) },
        // The component comes from somewhere else on the other path.
        .{ .unique = true, .callee = &(pair ++ .{ branch(&.{ tupleOfLocals(2, &.{ 1, 0 }), returnOf(2) }, &.{}), tupleOfLocals(3, &.{ 0, 1 }), returnOf(3) }) },
        .{ .unique = false, .callee = &(pair ++ .{ branch(&.{ tupleOfLocals(2, &.{ 0, 1 }), returnOf(2) }, &.{}), readParameter(5, 2), copyOf(4, 5), tupleOfLocals(3, &.{ 4, 1 }), returnOf(3) }) },
        // One of two tuples, whatever the callers of the other function get.
        .{ .unique = true, .callee = &(pair ++ .{ eitherOf(4, &.{tupleOfLocals(2, &.{ 0, 1 })}, 2, &.{ runtimeCall(5, "List.push", &.{ 0, 9 }), tupleOfLocals(3, &.{ 5, 1 }) }, 3), returnOf(4) }) },
        .{ .unique = false, .callee = &(pair ++ .{ eitherOf(4, &.{tupleOfLocals(2, &.{ 0, 1 })}, 2, &.{ copyOf(5, 1), tupleOfLocals(3, &.{ 5, 0 }) }, 3), returnOf(4) }) },
        .{ .unique = true, .callee = &(pair ++ .{ eitherOf(4, &.{callTo(2, "makes_pair", &.{ 0, 1 })}, 2, &.{callTo(3, "callee", &.{ 0, 1, 9 })}, 3), returnOf(4) }) },
        .{ .unique = false, .callee = &(pair ++ .{ eitherOf(4, &.{callTo(2, "makes_half", &.{ 0, 1 })}, 2, &.{callTo(3, "callee", &.{ 0, 1, 9 })}, 3), returnOf(4) }) },
        .{ .unique = false, .callee = &(pair ++ .{ eitherOf(4, &.{runtimeCall(2, "Unheard.of", &.{ 0, 1 })}, 2, &.{callTo(3, "callee", &.{ 0, 1, 9 })}, 3), returnOf(4) }) },
        // Handed on from another function, and from itself.
        .{ .unique = true, .callee = &(pair ++ .{ callTo(2, "makes_pair", &.{ 0, 1 }), returnOf(2) }) },
        .{ .unique = true, .callee = &(pair ++ .{ branch(&.{ tupleOfLocals(2, &.{ 0, 1 }), returnOf(2) }, &.{}), callTo(3, "callee", &.{ 0, 1, 9 }), returnOf(3) }) },
        .{ .unique = true, .callee = &(pair ++ .{ branch(&.{ tupleOfLocals(2, &.{ 0, 1 }), returnOf(2) }, &.{}), tailCallTo("callee", &.{ 0, 1, 9 }) }) },
        .{ .unique = false, .callee = &(pair ++ .{ callTo(2, "makes_pair", &.{ 0, 1 }), listOf(6, &.{2}), returnOf(2) }) },
        .{ .unique = false, .callee = &(pair ++ .{ listOf(2, &.{ 0, 1 }), returnOf(2) }) },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var functions = TestProgram.init();
        defer functions.deinit();
        try functions.add("callee", &.{ .owned, .owned, .borrowed }, case.callee);
        try functions.add("makes_pair", &.{ .owned, .owned }, &.{ readParameter(0, 0), readParameter(1, 1), tupleOfLocals(2, &.{ 0, 1 }), returnOf(2) });
        try functions.add("makes_half", &.{ .owned, .owned }, &.{ readParameter(0, 0), readParameter(1, 1), copyOf(3, 0), tupleOfLocals(2, &.{ 3, 1 }), listOf(4, &.{0}), returnOf(2) });
        try functions.add("caller", &.{}, &.{
            newList(0),
            newList(1),
            newList(2),
            callTo(3, "callee", &.{ 0, 1, 2 }),
            readComponent(4, 3, 0),
            retainOf(4),
            readComponent(5, 3, 1),
            changeList(6, &.{4}),
        });
        try testing.expectEqual(case.unique, try functions.changesUniqueList());
    }
}

/// Analyzes a program in which `callee`, the first function, owns one
/// parameter, and says whether it is unique at every call.
fn parameterIsUnique(program: *const ir.Program) !bool {
    var facts = try analyzeProgram(testing.allocator, program, null);
    defer facts.deinit(testing.allocator);
    return facts.isUniqueOnEntry(0, 0);
}

test "uniqueness: a parameter that every call passes a unique value to" {
    const Case = struct { callers: []const []const ir.Instruction, unique: bool };
    const passes_new = [_]ir.Instruction{ newList(0), moveTo(1, 0), callTo(2, "callee", &.{1}) };
    const passes_changed = [_]ir.Instruction{ readParameter(0, 0), runtimeCall(1, "List.push", &.{ 0, 9 }), tailCallTo("callee", &.{1}) };
    const passes_shared = [_]ir.Instruction{ newList(0), copyOf(1, 0), callTo(2, "callee", &.{1}) };
    const passes_nothing = [_]ir.Instruction{callTo(2, "callee", &.{})};
    const passes_on = [_]ir.Instruction{ readParameter(0, 0), moveTo(1, 0), callTo(2, "callee", &.{1}) };
    const cases = [_]Case{
        .{ .unique = true, .callers = &.{} },
        .{ .unique = true, .callers = &.{&passes_new} },
        .{ .unique = true, .callers = &.{ &passes_new, &passes_changed } },
        .{ .unique = false, .callers = &.{ &passes_new, &passes_shared } },
        .{ .unique = false, .callers = &.{&passes_nothing} },
        // The caller's own parameter, which nothing passes a shared value to,
        .{ .unique = true, .callers = &.{ &passes_on, &.{ newList(0), callTo(1, "caller", &.{0}) } } },
        // or something does.
        .{ .unique = false, .callers = &.{ &passes_on, &.{ newList(0), copyOf(1, 0), callTo(2, "caller", &.{1}) } } },
        // The function can be called from elsewhere.
        .{ .unique = false, .callers = &.{ &passes_new, &.{.{ .make_closure = .{ .dest = 0, .function = 0, .captures = &.{} } }} } },
        .{ .unique = false, .callers = &.{ &passes_new, &.{.{ .call_dispatch = .{ .dest = 0, .group_id = 0, .args = &.{}, .arg_modes = &.{} } }} } },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var functions = TestProgram.init();
        defer functions.deinit();
        try functions.add("callee", &.{.owned}, &.{ readParameter(0, 0), changeList(1, &.{0}), returnOf(1) });
        for (case.callers) |caller| {
            const is_first = functions.functions.items.len == 1;
            try functions.add(if (is_first) "caller" else "other_caller", &.{.owned}, caller);
        }
        const program = functions.program();
        try testing.expectEqual(case.unique, try parameterIsUnique(&program));
    }
}

test "uniqueness: a call that gets one value twice" {
    // The value is unique, but the callee reads and changes the same list.
    const callee = [_]ir.Instruction{ readParameter(0, 0), readParameter(1, 1), changeList(2, &.{1}), runtimeCall(3, "List.length", &.{0}), returnOf(2) };
    for ([_]bool{ true, false }) |gets_it_twice| {
        errdefer std.debug.print("gets it twice: {}\n", .{gets_it_twice});
        var functions = TestProgram.init();
        defer functions.deinit();
        const other: ir.LocalId = if (gets_it_twice) 0 else 1;
        try functions.add("caller", &.{}, &.{ newList(0), newList(1), borrowFrom(2, other), moveTo(3, 0), callTo(4, "callee", &.{ 2, 3 }) });
        try functions.add("callee", &.{ .borrowed, .owned }, &callee);
        try testing.expectEqual(!gets_it_twice, try functions.changesUniqueList());
        try functions.add("asked", &.{}, &.{ newList(0), newList(1), borrowFrom(2, other), moveTo(3, 0), runtimeCall(4, "List.set", &.{ 3, 9, 2 }) });
        try testing.expectEqual(!gets_it_twice, try functions.changesUniqueList());
    }
}

test "uniqueness: a function that captured something may keep everything" {
    // Its captured values come in front of the arguments, so the arguments are
    // not where its parameters are.
    const shared: ir.Instruction = copyOf(1, 0);
    const Case = struct { callee: []const ir.Instruction, call: []const ir.Instruction };
    const cases = [_]Case{
        // Returns what it captured, and what it was given.
        .{
            .callee = &.{ .{ .capture_get = .{ .dest = 0, .index = 0 } }, shared, returnOf(1) },
            .call = &.{ newList(0), borrowFrom(1, 0), callTo(2, "callee", &.{ 1, 9 }), moveTo(3, 0), changeList(4, &.{3}) },
        },
        .{
            .callee = &.{ readParameter(0, 0), shared, returnOf(1) },
            .call = &.{ newList(0), borrowFrom(1, 0), callTo(2, "callee", &.{ 9, 1 }), moveTo(3, 0), changeList(4, &.{3}) },
        },
        // Its result is what it captured.
        .{
            .callee = &.{ .{ .capture_get = .{ .dest = 0, .index = 0 } }, shared, returnOf(1) },
            .call = &.{ newList(0), borrowFrom(1, 0), callTo(2, "callee", &.{ 1, 9 }), changeList(4, &.{2}) },
        },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var functions = TestProgram.init();
        defer functions.deinit();
        try functions.add("callee", &.{.borrowed}, case.callee);
        functions.functions.items[0].captures = &.{.{ .name = "captured", .type_expr = .any, .ownership = .borrowed }};
        try functions.add("caller", &.{}, case.call);
        try testing.expect(!try functions.changesUniqueList());
    }
    // The first argument is unique here, but the parameter gets the second one.
    var functions = TestProgram.init();
    defer functions.deinit();
    try functions.add("callee", &.{.owned}, &.{ readParameter(0, 0), changeList(1, &.{0}), returnOf(1) });
    functions.functions.items[0].captures = &.{.{ .name = "captured", .type_expr = .any, .ownership = .borrowed }};
    try functions.add("caller", &.{}, &.{ newList(0), newList(1), copyOf(2, 1), callTo(3, "callee", &.{ 0, 2 }) });
    const program = functions.program();
    try testing.expect(!try parameterIsUnique(&program));
}

test "uniqueness: what a local function does with each value that it captured, and with its argument" {
    // The function `local` captures two values and takes a third one, and does
    // something with one of the three. Its caller lends it three new lists and
    // changes one of them afterwards.
    const Use = enum { reads, returns, stores };
    inline for ([_]Use{ .reads, .returns, .stores }) |use| for (0..3) |used| for (0..3) |changed| {
        errdefer std.debug.print("local {t} value {d}, value {d} changes\n", .{ use, used, changed });
        const value = [_]ir.LocalId{@intCast(used)};
        const held = [_]ir.LocalId{3};
        const values = [_]ir.Instruction{
            .{ .capture_get = .{ .dest = 0, .index = 0 } },
            .{ .capture_get = .{ .dest = 1, .index = 1 } },
            readParameter(2, 0),
        };
        const use_and_return = switch (use) {
            .reads => [_]ir.Instruction{ runtimeCall(3, "List.length", &value), returnOf(3) },
            .returns => [_]ir.Instruction{ copyOf(3, value[0]), returnOf(3) },
            .stores => [_]ir.Instruction{ copyOf(3, value[0]), listOf(4, &held), returnOf(4) },
        };
        var functions = TestProgram.init();
        defer functions.deinit();
        try functions.add("local", &.{.borrowed}, &(values ++ use_and_return));
        const local = &functions.functions.items[0];
        local.captures = &.{
            .{ .name = "first", .type_expr = .any, .ownership = .borrowed },
            .{ .name = "second", .type_expr = .any, .ownership = .borrowed },
        };
        @memset(local.local_ownership[0..values.len], .borrowed);
        try functions.add("caller", &.{}, &.{
            newList(0),
            newList(1),
            newList(2),
            borrowFrom(3, 0),
            borrowFrom(4, 1),
            borrowFrom(5, 2),
            callTo(6, "local", &.{ 3, 4, 5 }),
            moveTo(7, @intCast(changed)),
            changeList(8, &.{7}),
        });
        var program = functions.program();
        try ir.passCapturesAsParameters(functions.arena.allocator(), &program);
        try testing.expectEqual(use == .reads or used != changed, try functions.changesUniqueList());
    };
}

test "uniqueness: a parameter of the entry point, or of a function in a vtable" {
    var functions = TestProgram.init();
    defer functions.deinit();
    try functions.add("Changer.Of_Lists__change_it__1", &.{.owned}, &.{ readParameter(0, 0), changeList(1, &.{0}), returnOf(1) });
    const callee = &functions.functions.items[0];
    callee.struct_name = "Changer.Of__Lists";
    callee.local_name = "change__it__1";
    var program = functions.program();
    try testing.expect(try parameterIsUnique(&program));
    program.entry = 0;
    try testing.expect(!try parameterIsUnique(&program));
    program.entry = null;

    const methods = [_]ir.ProtocolVTableInstanceMethod{
        .{ .method_name = "change_it", .arity = 1, .extra_param_types = &.{}, .return_type = .any },
    };
    var vtable: ir.ProtocolVTableInstanceDef = .{ .protocol_name = "Change", .target_type_name = "Changer.Of_Lists", .impl_module = "Changer.Of__Lists", .methods = &methods };
    program.type_defs = &.{.{ .name = "ChangeVTable_for_Changer", .kind = .{ .protocol_vtable_instance_def = vtable } }};
    try testing.expect(!try parameterIsUnique(&program));
    // No box has the vtable, so nothing calls the function through it.
    vtable.boxed = false;
    program.type_defs = &.{.{ .name = "ChangeVTable_for_Changer", .kind = .{ .protocol_vtable_instance_def = vtable } }};
    try testing.expect(try parameterIsUnique(&program));
    vtable.boxed = true;
    // The function of another struct with the same name.
    vtable.impl_module = "Changer.Of.Lists";
    program.type_defs = &.{.{ .name = "ChangeVTable_for_Changer", .kind = .{ .protocol_vtable_instance_def = vtable } }};
    try testing.expect(try parameterIsUnique(&program));
}

test "uniqueness: a call by a name that several functions have can mean each of them" {
    var functions = TestProgram.init();
    defer functions.deinit();
    try functions.add("First__keep__1", &.{.borrowed}, &.{ readParameter(0, 0), runtimeCall(1, "List.length", &.{0}), returnOf(1) });
    try functions.add("Second__keep__1", &.{.borrowed}, &.{ readParameter(0, 0), copyOf(1, 0), returnOf(1) });
    try functions.add("caller", &.{}, &.{ newList(0), borrowFrom(1, 0), callTo(2, "keep__1", &.{1}), moveTo(3, 0), changeList(4, &.{3}) });
    functions.functions.items[0].local_name = "keep__1";
    try testing.expect(try functions.changesUniqueList());
    functions.functions.items[1].local_name = "keep__1";
    try testing.expect(!try functions.changesUniqueList());
    // The full name comes first.
    functions.functions.items[0].name = "keep__1";
    try testing.expect(try functions.changesUniqueList());
}

test "uniqueness: more parameters than a set holds" {
    var functions = TestProgram.init();
    defer functions.deinit();
    const conventions: [66]ir.ParamConvention = @splat(.owned);
    try functions.add("callee", &conventions, &.{ readParameter(0, 65), changeList(1, &.{0}), returnOf(1) });
    const program = functions.program();
    var facts = try analyzeProgram(testing.allocator, &program, null);
    defer facts.deinit(testing.allocator);
    try testing.expect(facts.uniqueOnEntry(0).count() == ParameterSet.bit_length);
    try testing.expect(facts.contractOf(0).mayKeep(65));
    try testing.expect(!try functions.changesUniqueList());
}
