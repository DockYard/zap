//! Small IR programs for the tests of `uniqueness` and
//! `uniqueness_interprocedural`: functions written as lists of instructions.

const std = @import("std");
const ir = @import("ir.zig");
const arc_liveness = @import("arc_liveness.zig");
const uniqueness_analysis = @import("uniqueness.zig");
const uniqueness_interprocedural = @import("uniqueness_interprocedural.zig");
const testing = std.testing;

/// Functions for tests, written as lists of instructions.
pub const TestProgram = struct {
    arena: std.heap.ArenaAllocator,
    functions: std.ArrayListUnmanaged(ir.Function) = .empty,

    pub fn init() TestProgram {
        return .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    }

    pub fn deinit(self: *TestProgram) void {
        self.arena.deinit();
    }

    /// Adds a function that ends with the result that it returns, if any.
    pub fn add(
        self: *TestProgram,
        name: []const u8,
        conventions: []const ir.ParamConvention,
        instructions: []const ir.Instruction,
    ) !void {
        const arena = self.arena.allocator();
        const blocks = try arena.alloc(ir.Block, 1);
        blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, instructions) };
        const params = try arena.alloc(ir.Param, conventions.len);
        for (params) |*param| param.* = .{ .name = "parameter", .type_expr = .void };
        try self.functions.append(arena, .{
            .id = @intCast(self.functions.items.len),
            .name = name,
            .scope_id = 0,
            .arity = @intCast(conventions.len),
            .params = params,
            .return_type = .void,
            .body = blocks,
            .is_closure = false,
            .captures = &.{},
            .param_conventions = try arena.dupe(ir.ParamConvention, conventions),
            .local_ownership = try arena.dupe(ir.OwnershipClass, &@as([128]ir.OwnershipClass, @splat(.owned))),
            .result_convention = .owned,
        });
    }

    pub fn program(self: *const TestProgram) ir.Program {
        return .{ .functions = self.functions.items, .type_defs = &.{}, .entry = null };
    }

    /// Is the list unique that the one `List.set` in the last function
    /// changes?
    pub fn changesUniqueList(self: *const TestProgram) !bool {
        const analyzed = self.program();
        var facts = try uniqueness_interprocedural.analyzeProgram(testing.allocator, &analyzed, null);
        defer facts.deinit(testing.allocator);
        const function = &self.functions.items[self.functions.items.len - 1];
        var uniqueness = try uniqueness_analysis.analyzeUniqueness(testing.allocator, function, &facts);
        defer uniqueness.deinit(testing.allocator);
        return uniqueness.isUnique(try onlyChange(function));
    }

    fn onlyChange(function: *const ir.Function) !arc_liveness.InstructionId {
        const Finder = struct {
            next_id: arc_liveness.InstructionId = 0,
            found: ?arc_liveness.InstructionId = null,
            count: usize = 0,

            fn visit(finder: *@This(), instruction: *const ir.Instruction) void {
                const id = finder.next_id;
                finder.next_id += 1;
                if (instruction.* != .call_builtin) return;
                if (!std.mem.eql(u8, instruction.call_builtin.name, "List.set")) return;
                finder.found = id;
                finder.count += 1;
            }
        };
        var finder: Finder = .{};
        try ir.forEachInstruction(testing.allocator, function, &finder, Finder.visit);
        try testing.expectEqual(@as(usize, 1), finder.count);
        return finder.found.?;
    }
};

/// Analyzes one function that calls nothing of the program.
pub fn changesUniqueList(instructions: []const ir.Instruction) !bool {
    var functions = TestProgram.init();
    defer functions.deinit();
    try functions.add("tested", &.{}, instructions);
    return functions.changesUniqueList();
}

pub fn listOf(dest: ir.LocalId, elements: []const ir.LocalId) ir.Instruction {
    return .{ .list_init = .{ .dest = dest, .elements = elements } };
}

pub fn newList(dest: ir.LocalId) ir.Instruction {
    return listOf(dest, &.{});
}

pub fn moveTo(dest: ir.LocalId, source: ir.LocalId) ir.Instruction {
    return .{ .move_value = .{ .dest = dest, .source = source } };
}

pub fn borrowFrom(dest: ir.LocalId, source: ir.LocalId) ir.Instruction {
    return .{ .borrow_value = .{ .dest = dest, .source = source } };
}

pub fn copyOf(dest: ir.LocalId, source: ir.LocalId) ir.Instruction {
    return .{ .copy_value = .{ .dest = dest, .source = source } };
}

pub fn readParameter(dest: ir.LocalId, index: u32) ir.Instruction {
    return .{ .param_get = .{ .dest = dest, .index = index } };
}

pub fn runtimeCall(dest: ir.LocalId, name: []const u8, args: []const ir.LocalId) ir.Instruction {
    return .{ .call_builtin = .{ .dest = dest, .name = name, .args = args, .arg_modes = &.{} } };
}

/// The call that the tests ask about. It consumes `list`.
pub fn changeList(dest: ir.LocalId, list: *const [1]ir.LocalId) ir.Instruction {
    return runtimeCall(dest, "List.set", list);
}

pub fn callTo(dest: ir.LocalId, name: []const u8, args: []const ir.LocalId) ir.Instruction {
    return .{ .call_named = .{ .dest = dest, .name = name, .args = args, .arg_modes = &.{} } };
}

/// A call of a protocol method: any function can be behind it.
pub fn callToMethod(dest: ir.LocalId, receiver: ir.LocalId, args: []const ir.LocalId) ir.Instruction {
    return .{ .protocol_dispatch = .{
        .dest = dest,
        .receiver = receiver,
        .protocol_name = "Collection",
        .method_name = "put",
        .method_index = 0,
        .arity = @intCast(args.len + 1),
        .args = args,
        .arg_modes = &.{},
        .return_type = .any,
    } };
}

/// An `if` that leaves one of two values in `dest`.
pub fn eitherOf(
    dest: ir.LocalId,
    then_instrs: []const ir.Instruction,
    then_result: ?ir.LocalId,
    else_instrs: []const ir.Instruction,
    else_result: ?ir.LocalId,
) ir.Instruction {
    return .{ .if_expr = .{
        .dest = dest,
        .condition = 91,
        .then_instrs = then_instrs,
        .then_result = then_result,
        .else_instrs = else_instrs,
        .else_result = else_result,
    } };
}

pub fn tupleOfLocals(dest: ir.LocalId, elements: []const ir.LocalId) ir.Instruction {
    return .{ .tuple_init = .{ .dest = dest, .elements = elements } };
}

pub fn readComponent(dest: ir.LocalId, tuple: ir.LocalId, index: u32) ir.Instruction {
    return .{ .index_get = .{ .dest = dest, .object = tuple, .index = index } };
}

pub fn retainOf(local: ir.LocalId) ir.Instruction {
    return .{ .retain = .{ .value = local } };
}

pub fn returnOf(local: ir.LocalId) ir.Instruction {
    return .{ .ret = .{ .value = local } };
}
