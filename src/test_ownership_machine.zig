//! Runs the instructions of a compiled program the way the runtime would, and
//! stops at the first mistake with a reference: a value that is read, retained
//! or released after its last reference is gone, a value that changes under one
//! of its names, and at the end a value that still has a reference.
//!
//! The ARC passes decide where each reference is retained, handed on and
//! released, and a mistake of theirs shows in a compiled program only by luck.
//! Here every program is a test of all of them (see the tests in
//! `compiler.zig`).

const std = @import("std");
const arc_liveness = @import("arc_liveness.zig");
const ir = @import("ir.zig");
const elision = @import("memory/elision.zig");

pub const Error = error{
    OutOfMemory,
    /// The program did something with a reference that it may not do. `fault`
    /// tells what.
    Fault,
    /// The program needs something that this machine does not have.
    Unsupported,
};

pub const Value = union(enum) {
    nil,
    int: i64,
    bool: bool,
    text: []const u8,
    /// A list or a map.
    counted: Reference,
    /// A tuple or a struct. It has no count of its own.
    aggregate: []const Field,
    variant: struct { name: []const u8, payload: *const Value },
    closure: struct { function: ir.FunctionId, captures: []const Value },
    /// A value of the type `target` behind a protocol. It has a cell of its own.
    box: struct { inner: Reference, target: []const u8 },

    pub const Field = struct { name: []const u8 = "", value: Value };

    /// What has a count of its own in this value, if it is no aggregate.
    fn reference(self: Value) ?Reference {
        return switch (self) {
            .counted => |counted| counted,
            .box => |box| box.inner,
            else => null,
        };
    }
};

/// One name's view of a list, a map or what is in a box.
pub const Reference = struct {
    /// Null for an empty one, which needs no memory.
    cell: ?*Cell,
    /// What the name stands for, whatever happens to the cell.
    contents: []const Value,
};

pub const Cell = struct {
    /// The instruction that made it.
    made_by: Place,
    count: usize = 1,
    /// The elements of a list, or key, value, key, value, ... of a map, or the
    /// one value in a box.
    items: []const Value,
};

/// An instruction of a function, as the machine names it in its messages.
pub const Place = struct {
    function: []const u8 = "",
    instruction: ?*const ir.Instruction = null,

    pub fn format(self: Place, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const instruction = self.instruction orelse return writer.writeAll("the test");
        switch (instruction.*) {
            .call_builtin => |call| try writer.writeAll(call.name),
            .release => |release| try writer.print("release %{d}", .{release.value}),
            .retain => |retain| try writer.print("retain %{d}", .{retain.value}),
            else => try writer.writeAll(@tagName(instruction.*)),
        }
        const defined = arc_liveness.collectDefs(instruction.*);
        for (defined.slice()) |local| try writer.print(" %{d}", .{local});
        try writer.print(" in {s}", .{self.function});
    }
};

/// What a second owner of a value gets.
pub const Sharing = enum {
    /// The same cell, whose count goes up (`Memory.ARC`, `Memory.ORC`).
    counted,
    /// A copy of its own (`Memory.Tracking`).
    copied,
};

pub const Machine = struct {
    arena: std.mem.Allocator,
    program: *const ir.Program,
    sharing: Sharing = .counted,
    cells: std.ArrayListUnmanaged(*Cell) = .empty,
    /// How often a runtime function was to change a list or a map that somebody
    /// else had, too, and changed a copy of it.
    copies_to_change: usize = 0,
    steps_left: usize = 200_000,
    depth: usize = 0,
    /// Where the program is.
    place: Place = .{},
    fault: []const u8 = "",

    /// Runs a function without counted parameters to its end and looks for
    /// what it left behind.
    pub fn run(self: *Machine, name: []const u8, args: []const Value) Error!Value {
        const function = self.functionByName(name) orelse return self.unsupported("no function {s}", .{name});
        const result = try self.call(function, args, &.{});
        self.place = .{};
        try self.release(result);
        for (self.cells.items) |cell| {
            if (cell.count != 0) return self.fail("what {f} made still has {d} references at the end", .{ cell.made_by, cell.count });
        }
        return result;
    }

    fn fail(self: *Machine, comptime format: []const u8, args: anytype) Error {
        self.fault = try std.fmt.allocPrint(self.arena, format, args);
        return error.Fault;
    }

    fn unsupported(self: *Machine, comptime format: []const u8, args: anytype) Error {
        self.fault = try std.fmt.allocPrint(self.arena, format, args);
        return error.Unsupported;
    }

    fn functionByName(self: *const Machine, name: []const u8) ?*const ir.Function {
        for (self.program.functions) |*function| {
            if (std.mem.eql(u8, function.name, name)) return function;
        }
        return null;
    }

    fn functionById(self: *const Machine, id: ir.FunctionId) ?*const ir.Function {
        for (self.program.functions) |*function| {
            if (function.id == id) return function;
        }
        return null;
    }

    /// The vtable of `target` for the protocol.
    fn vtable(self: *const Machine, protocol_name: []const u8, target: []const u8) ?ir.ProtocolVTableInstanceDef {
        for (self.program.type_defs) |type_def| {
            if (type_def.kind != .protocol_vtable_instance_def) continue;
            const instance = type_def.kind.protocol_vtable_instance_def;
            if (std.mem.eql(u8, instance.protocol_name, protocol_name) and std.mem.eql(u8, instance.target_type_name, target)) return instance;
        }
        return null;
    }

    fn vtableByName(self: *const Machine, name: []const u8) ?ir.ProtocolVTableInstanceDef {
        for (self.program.type_defs) |type_def| {
            if (type_def.kind == .protocol_vtable_instance_def and std.mem.eql(u8, type_def.name, name)) return type_def.kind.protocol_vtable_instance_def;
        }
        return null;
    }

    // ------------------------------------------------------------
    // References
    // ------------------------------------------------------------

    fn newCell(self: *Machine, items: []const Value) Error!Value {
        if (items.len == 0) return .{ .counted = .{ .cell = null, .contents = &.{} } };
        const cell = try self.arena.create(Cell);
        cell.* = .{ .made_by = self.place, .items = items };
        try self.cells.append(self.arena, cell);
        return .{ .counted = .{ .cell = cell, .contents = items } };
    }

    /// A read of `value`: it must still be there and be what it was.
    fn read(self: *Machine, value: Value) Error!void {
        try self.compare(value, value);
    }

    /// Whether `value` holds what `expected` stands for.
    fn compare(self: *Machine, value: Value, expected: Value) Error!void {
        const same = std.meta.activeTag(value) == std.meta.activeTag(expected) and switch (value) {
            .nil => true,
            .int => |int| int == expected.int,
            .bool => |boolean| boolean == expected.bool,
            .text => |text| std.mem.eql(u8, text, expected.text),
            .counted, .box => blk: {
                const contents = expected.reference().?.contents;
                const cell = value.reference().?.cell orelse break :blk contents.len == 0;
                if (cell.count == 0) return self.fail("{f} reads what {f} made after its last reference is gone", .{ self.place, cell.made_by });
                if (cell.items.len != contents.len) return self.fail("{f} reads what {f} made, which had {d} items under this name and now has {d}", .{ self.place, cell.made_by, contents.len, cell.items.len });
                for (cell.items, contents) |item, content| try self.compare(item, content);
                break :blk true;
            },
            .aggregate => |fields| blk: {
                for (fields, expected.aggregate) |field, other| try self.compare(field.value, other.value);
                break :blk true;
            },
            .variant => |variant| blk: {
                try self.compare(variant.payload.*, expected.variant.payload.*);
                break :blk true;
            },
            .closure => |closure| blk: {
                for (closure.captures, expected.closure.captures) |capture, other| try self.compare(capture, other);
                break :blk true;
            },
        };
        if (!same) return self.fail("{f} reads a value that has changed under this name", .{self.place});
    }

    fn retain(self: *Machine, value: Value) Error!void {
        switch (value) {
            .nil, .int, .bool, .text, .closure => {},
            .counted, .box => {
                const cell = value.reference().?.cell orelse return;
                if (cell.count == 0) return self.fail("{f} retains what {f} made after its last reference is gone", .{ self.place, cell.made_by });
                cell.count += 1;
            },
            .aggregate => |fields| for (fields) |field| try self.retain(field.value),
            .variant => |variant| try self.retain(variant.payload.*),
        }
    }

    fn release(self: *Machine, value: Value) Error!void {
        switch (value) {
            .nil, .int, .bool, .text, .closure => {},
            .counted, .box => {
                const cell = value.reference().?.cell orelse return;
                if (cell.count == 0) return self.fail("{f} releases what {f} made after its last reference is gone", .{ self.place, cell.made_by });
                cell.count -= 1;
                if (cell.count == 0) for (cell.items) |item| try self.release(item);
            },
            .aggregate => |fields| for (fields) |field| try self.release(field.value),
            .variant => |variant| try self.release(variant.payload.*),
        }
    }

    /// What a second owner of `value` holds.
    fn share(self: *Machine, value: Value) Error!Value {
        if (self.sharing == .counted) {
            try self.retain(value);
            return value;
        }
        return switch (value) {
            .nil, .int, .bool, .text, .closure => value,
            .counted, .box => blk: {
                const cell = value.reference().?.cell orelse break :blk value;
                if (cell.count == 0) return self.fail("{f} copies what {f} made after its last reference is gone", .{ self.place, cell.made_by });
                const copy = try self.newCell(try self.shareAll(cell.items));
                break :blk if (value == .box) .{ .box = .{ .inner = copy.counted, .target = value.box.target } } else copy;
            },
            .aggregate => |fields| blk: {
                const copies = try self.arena.dupe(Value.Field, fields);
                for (copies) |*copy| copy.value = try self.share(copy.value);
                break :blk .{ .aggregate = copies };
            },
            .variant => |variant| blk: {
                const payload = try self.arena.create(Value);
                payload.* = try self.share(variant.payload.*);
                break :blk .{ .variant = .{ .name = variant.name, .payload = payload } };
            },
        };
    }

    fn shareAll(self: *Machine, items: []const Value) Error![]const Value {
        const copies = try self.arena.dupe(Value, items);
        for (copies) |*copy| copy.* = try self.share(copy.*);
        return copies;
    }

    /// A list or map that a runtime function changes. It gives up the
    /// reference that the function got.
    const Changed = struct {
        /// Whether nobody else has the cell, so that it can be used again.
        cell: ?*Cell,
        items: []const Value,
    };

    fn takeOver(self: *Machine, value: Value, unchecked: bool) Error!Changed {
        const cell = value.counted.cell orelse return .{ .cell = null, .items = &.{} };
        try self.read(value);
        if (cell.count == 1) return .{ .cell = cell, .items = cell.items };
        if (unchecked) return self.fail("{f} changes in place what {f} made, which has {d} references", .{ self.place, cell.made_by, cell.count });
        const items = try self.shareAll(cell.items);
        cell.count -= 1;
        self.copies_to_change += 1;
        return .{ .cell = null, .items = items };
    }

    fn putBack(self: *Machine, changed: Changed, items: []const Value) Error!Value {
        const cell = changed.cell orelse return self.newCell(items);
        cell.items = items;
        return .{ .counted = .{ .cell = cell, .contents = items } };
    }

    // ------------------------------------------------------------
    // Functions
    // ------------------------------------------------------------

    const Frame = struct {
        function: *const ir.Function,
        args: []const Value,
        captures: []const Value,
        locals: std.AutoHashMapUnmanaged(ir.LocalId, Value) = .empty,
        /// The locals that share a value for one call and own nothing where
        /// sharing is copying.
        lent: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty,
    };

    /// How a stream of instructions was left.
    const Exit = union(enum) { end, case_break: Value, returned: Value, tail_call: []const Value };

    fn call(self: *Machine, function: *const ir.Function, args: []const Value, captures: []const Value) Error!Value {
        if (self.depth > 200) return self.unsupported("too deep", .{});
        self.depth += 1;
        defer self.depth -= 1;
        var frame = Frame{ .function = function, .args = args, .captures = captures };
        // A slot that the function adopts is lent by its caller.
        if (std.mem.indexOfScalar(ir.ParamConvention, function.param_conventions, .adopted) != null) {
            const own = try self.arena.dupe(Value, args);
            for (own, function.param_conventions) |*arg, convention| {
                if (convention == .adopted) arg.* = try self.share(arg.*);
            }
            frame.args = own;
        }
        again: while (true) {
            frame.locals = .empty;
            frame.lent = .empty;
            for (function.body) |block| {
                switch (try self.runStream(&frame, block.instructions)) {
                    .end => {},
                    .case_break => return self.unsupported("case_break outside of a case", .{}),
                    .returned => |value| return value,
                    .tail_call => |next| {
                        frame.args = next;
                        continue :again;
                    },
                }
            }
            return .nil;
        }
    }

    fn get(self: *Machine, frame: *const Frame, local: ir.LocalId) Error!Value {
        return frame.locals.get(local) orelse self.unsupported("%{d} in {s} has no value", .{ local, frame.function.name });
    }

    fn set(self: *Machine, frame: *Frame, local: ir.LocalId, value: Value) Error!void {
        try frame.locals.put(self.arena, local, value);
        _ = frame.lent.remove(local);
    }

    /// The operand of an instruction that looks at the value.
    fn operand(self: *Machine, frame: *const Frame, local: ir.LocalId) Error!Value {
        const value = try self.get(frame, local);
        try self.read(value);
        return value;
    }

    fn operands(self: *Machine, frame: *const Frame, locals: []const ir.LocalId) Error![]Value {
        const values = try self.arena.alloc(Value, locals.len);
        for (values, locals) |*value, local| value.* = try self.operand(frame, local);
        return values;
    }

    fn runStream(self: *Machine, frame: *Frame, stream: []const ir.Instruction) Error!Exit {
        for (stream) |*instruction| {
            if (self.steps_left == 0) return self.unsupported("too many steps", .{});
            self.steps_left -= 1;
            const exit = try self.runInstruction(frame, instruction);
            if (exit != .end) return exit;
        }
        return .end;
    }

    /// Runs one arm of a branch. When it reaches its end, the branch's local
    /// gets the arm's result.
    fn runArm(self: *Machine, frame: *Frame, branch: *const ir.Instruction, dest: ?ir.LocalId, stream: []const ir.Instruction, result: ?ir.LocalId) Error!Exit {
        const exit = try self.runStream(frame, stream);
        if (exit != .end) return exit;
        self.place = .{ .function = frame.function.name, .instruction = branch };
        if (result) |local| if (dest) |into| try self.set(frame, into, try self.operand(frame, local));
        return .end;
    }

    fn runInstruction(self: *Machine, frame: *Frame, instruction: *const ir.Instruction) Error!Exit {
        self.place = .{ .function = frame.function.name, .instruction = instruction };
        switch (instruction.*) {
            .dbg_stmt, .dbg_var, .set_safety => {},
            .const_int => |x| try self.set(frame, x.dest, .{ .int = x.value }),
            .const_bool => |x| try self.set(frame, x.dest, .{ .bool = x.value }),
            .const_string => |x| try self.set(frame, x.dest, .{ .text = x.value }),
            .const_atom => |x| try self.set(frame, x.dest, .{ .text = x.value }),
            .const_nil => |x| try self.set(frame, x.dest, .nil),
            .param_get => |x| try self.set(frame, x.dest, frame.args[x.index]),
            .capture_get => |x| try self.set(frame, x.dest, frame.captures[x.index]),
            .local_get => |x| try self.set(frame, x.dest, try self.get(frame, x.source)),
            .local_set => |x| try self.set(frame, x.dest, try self.get(frame, x.value)),
            .move_value => |x| try self.set(frame, x.dest, try self.get(frame, x.source)),
            .borrow_value => |x| try self.set(frame, x.dest, try self.get(frame, x.source)),
            .copy_value => |x| try self.lend(frame, x.dest, x.source),
            .share_value => |x| try self.lend(frame, x.dest, x.source),
            .optional_unwrap => |x| try self.set(frame, x.dest, try self.get(frame, x.source)),
            .int_widen, .float_widen => |x| try self.set(frame, x.dest, try self.get(frame, x.source)),
            .retain => |x| {
                const value = try self.get(frame, x.value);
                switch (x.kind) {
                    .normal, .protocol_box_retain => if (self.sharing == .counted) try self.retain(value),
                    .persistent, .protocol_box_share => try self.set(frame, x.value, try self.share(value)),
                }
            },
            .release => |x| {
                if (self.sharing == .copied and frame.lent.contains(x.value)) return .end;
                try self.release(try self.get(frame, x.value));
            },
            .tuple_init => |x| {
                const fields = try self.arena.alloc(Value.Field, x.elements.len);
                for (fields, x.elements) |*field, element| field.* = .{ .value = try self.operand(frame, element) };
                try self.set(frame, x.dest, .{ .aggregate = fields });
            },
            .struct_init => |x| {
                const fields = try self.arena.alloc(Value.Field, x.fields.len);
                for (fields, x.fields) |*field, init| field.* = .{ .name = init.name, .value = try self.operand(frame, init.value) };
                try self.set(frame, x.dest, .{ .aggregate = fields });
            },
            .list_init => |x| try self.set(frame, x.dest, try self.newCell(try self.operands(frame, x.elements))),
            .map_init => |x| {
                const items = try self.arena.alloc(Value, 2 * x.entries.len);
                for (x.entries, 0..) |entry, index| {
                    const key = try self.operand(frame, entry.key);
                    const value = try self.operand(frame, entry.value);
                    // A map takes a reference of its own.
                    items[2 * index] = try self.share(key);
                    items[2 * index + 1] = try self.share(value);
                }
                try self.set(frame, x.dest, try self.newCell(items));
            },
            .union_init => |x| {
                const payload = try self.arena.create(Value);
                payload.* = try self.operand(frame, x.value);
                try self.set(frame, x.dest, .{ .variant = .{ .name = x.variant_name, .payload = payload } });
            },
            .index_get => |x| {
                const object = try self.get(frame, x.object);
                if (object != .aggregate) return self.unsupported("index_get of a {s}", .{@tagName(object)});
                try self.set(frame, x.dest, object.aggregate[x.index].value);
            },
            .field_get => |x| {
                const object = try self.get(frame, x.object);
                if (object != .aggregate) return self.unsupported("field_get of a {s}", .{@tagName(object)});
                const value = for (object.aggregate) |field| {
                    if (std.mem.eql(u8, field.name, x.field)) break field.value;
                } else return self.unsupported("no field {s}", .{x.field});
                try self.set(frame, x.dest, value);
            },
            .list_len_check => |x| {
                const list = try self.operand(frame, x.scrutinee);
                const len = list.counted.contents.len;
                try self.set(frame, x.dest, .{ .bool = if (x.minimum) len >= x.expected_len else len == x.expected_len });
            },
            .list_is_not_empty => |x| {
                const list = try self.operand(frame, x.list);
                try self.set(frame, x.dest, .{ .bool = list.counted.contents.len > 0 });
            },
            .list_get => |x| {
                const list = try self.operand(frame, x.list);
                try self.set(frame, x.dest, try self.share(list.counted.contents[x.index]));
            },
            .list_head => |x| {
                const list = try self.operand(frame, x.list);
                try self.set(frame, x.dest, try self.share(list.counted.contents[0]));
            },
            .list_tail => |x| {
                const list = try self.operand(frame, x.list);
                const rest = try self.newCell(try self.shareAll(list.counted.contents[x.start_index..]));
                if (x.consume_source) try self.release(list);
                try self.set(frame, x.dest, rest);
            },
            .map_has_key => |x| {
                const map = try self.operand(frame, x.map);
                const key = try self.operand(frame, x.key);
                try self.set(frame, x.dest, .{ .bool = indexOfKey(map.counted.contents, key) != null });
            },
            .map_get => |x| {
                const map = try self.operand(frame, x.map);
                const key = try self.operand(frame, x.key);
                const found: Value = if (indexOfKey(map.counted.contents, key)) |index|
                    map.counted.contents[index + 1]
                else if (x.default) |default|
                    try self.operand(frame, default)
                else
                    return self.unsupported("a pattern for a key that is not there", .{});
                try self.set(frame, x.dest, try self.share(found));
            },
            .list_cons => |x| {
                const head = try self.operand(frame, x.head);
                const tail = try self.operand(frame, x.tail);
                try self.set(frame, x.dest, try self.cons(head, tail));
            },
            .binary_op => |x| try self.set(frame, x.dest, try self.binary(x.op, try self.operand(frame, x.lhs), try self.operand(frame, x.rhs))),
            .match_atom => |x| {
                const scrutinee = try self.get(frame, x.scrutinee);
                try self.set(frame, x.dest, .{ .bool = scrutinee == .text and std.mem.eql(u8, scrutinee.text, x.atom_name) });
            },
            .match_int => |x| {
                const scrutinee = try self.get(frame, x.scrutinee);
                try self.set(frame, x.dest, .{ .bool = scrutinee == .int and scrutinee.int == x.value });
            },
            .match_type => |x| {
                const scrutinee = try self.get(frame, x.scrutinee);
                const matches = if (x.expected_arity) |arity| scrutinee == .aggregate and scrutinee.aggregate.len == arity else true;
                try self.set(frame, x.dest, .{ .bool = matches });
            },
            .match_variant_tag => |x| {
                const scrutinee = try self.get(frame, x.scrutinee);
                if (scrutinee != .variant) return self.unsupported("match_variant_tag of a {s}", .{@tagName(scrutinee)});
                try self.set(frame, x.dest, .{ .bool = std.mem.eql(u8, scrutinee.variant.name, x.variant_name) });
            },
            .variant_payload_get => |x| {
                const scrutinee = try self.get(frame, x.scrutinee);
                if (scrutinee != .variant) return self.unsupported("variant_payload_get of a {s}", .{@tagName(scrutinee)});
                try self.set(frame, x.dest, scrutinee.variant.payload.*);
            },
            .make_closure => |x| {
                const captures = try self.arena.alloc(Value, x.captures.len);
                for (captures, x.captures) |*capture, local| capture.* = try self.get(frame, local);
                try self.set(frame, x.dest, .{ .closure = .{ .function = x.function, .captures = captures } });
            },
            .call_direct => |x| {
                const function = self.functionById(x.function) orelse return self.unsupported("no function {d}", .{x.function});
                try self.set(frame, x.dest, try self.call(function, try self.operands(frame, x.args), &.{}));
            },
            .call_named => |x| {
                const function = self.functionByName(x.name) orelse return self.unsupported("no function {s}", .{x.name});
                try self.set(frame, x.dest, try self.call(function, try self.operands(frame, x.args), &.{}));
            },
            .call_closure => |x| {
                const callee = try self.operand(frame, x.callee);
                if (callee != .closure) return self.unsupported("call of a {s}", .{@tagName(callee)});
                const function = self.functionById(callee.closure.function) orelse return self.unsupported("no function {d}", .{callee.closure.function});
                try self.set(frame, x.dest, try self.call(function, try self.operands(frame, x.args), callee.closure.captures));
            },
            .call_builtin => |x| try self.set(frame, x.dest, try self.runtimeCall(x.name, try self.operands(frame, x.args))),
            .box_as_protocol => |x| {
                try self.set(frame, x.dest, try self.newBox(try self.operand(frame, x.value), x.target_type_name));
            },
            .protocol_dispatch => |x| try self.set(frame, x.dest, try self.callThroughBox(frame, x)),
            .tail_call => |x| return .{ .tail_call = try self.operands(frame, x.args) },
            .ret => |x| return .{ .returned = if (x.value) |local| try self.operand(frame, local) else .nil },
            .case_break => |x| return .{ .case_break = if (x.value) |local| try self.operand(frame, local) else .nil },
            .if_expr => |x| return if (try self.holds(frame, x.condition))
                self.runArm(frame, instruction, x.dest, x.then_instrs, x.then_result)
            else
                self.runArm(frame, instruction, x.dest, x.else_instrs, x.else_result),
            .guard_block => |x| if (try self.holds(frame, x.condition)) return self.runStream(frame, x.body),
            .case_block => |x| {
                const exit = try self.runCase(frame, instruction, x);
                if (exit != .case_break) return exit;
                try self.set(frame, x.dest, exit.case_break);
            },
            .switch_literal => |x| {
                const scrutinee = try self.get(frame, x.scrutinee);
                for (x.cases) |case| {
                    if (equalsLiteral(scrutinee, case.value)) return self.runArm(frame, instruction, x.dest, case.body_instrs, case.result);
                }
                return self.runArm(frame, instruction, x.dest, x.default_instrs, x.default_result);
            },
            .switch_return => |x| {
                const scrutinee = frame.args[x.scrutinee_param];
                const stream, const result = for (x.cases) |case| {
                    if (equalsLiteral(scrutinee, case.value)) break .{ case.body_instrs, case.return_value };
                } else .{ x.default_instrs, x.default_result };
                const exit = try self.runStream(frame, stream);
                if (exit != .end) return exit;
                return .{ .returned = if (result) |local| try self.operand(frame, local) else .nil };
            },
            .union_switch => |x| {
                const scrutinee = try self.get(frame, x.scrutinee);
                if (scrutinee != .variant) return self.unsupported("union_switch of a {s}", .{@tagName(scrutinee)});
                for (x.cases) |case| {
                    if (!std.mem.eql(u8, case.variant_name, scrutinee.variant.name)) continue;
                    try self.bindFields(frame, case, scrutinee);
                    return self.runStream(frame, case.body_instrs);
                }
                return self.runArm(frame, instruction, x.dest, x.else_instrs, x.else_result);
            },
            .union_switch_return => |x| {
                const scrutinee = frame.args[x.scrutinee_param];
                if (scrutinee != .variant) return self.unsupported("union_switch_return of a {s}", .{@tagName(scrutinee)});
                for (x.cases) |case| {
                    if (!std.mem.eql(u8, case.variant_name, scrutinee.variant.name)) continue;
                    try self.bindFields(frame, case, scrutinee);
                    return self.runStream(frame, case.body_instrs);
                }
                return self.unsupported("no case for {s}", .{scrutinee.variant.name});
            },
            .optional_dispatch => |x| return self.runStream(frame, if (frame.args[x.scrutinee_param] == .nil) x.nil_instrs else x.struct_instrs),
            .match_fail => return self.unsupported("no clause matches", .{}),
            else => return self.unsupported("{s}", .{@tagName(instruction.*)}),
        }
        return .end;
    }

    fn newBox(self: *Machine, value: Value, target: []const u8) Error!Value {
        const inner = try self.newCell(try self.arena.dupe(Value, &.{value}));
        return .{ .box = .{ .inner = inner.counted, .target = target } };
    }

    /// Calls a method like its adapter in the vtable does
    /// (`ZirDriver.emitVTableMethodAdapter`).
    fn callThroughBox(self: *Machine, frame: *const Frame, dispatch: ir.ProtocolDispatch) Error!Value {
        const place = self.place;
        const receiver = try self.operand(frame, dispatch.receiver);
        const instance = self.vtable(dispatch.protocol_name, receiver.box.target) orelse
            return self.unsupported("no {s} for {s}", .{ dispatch.protocol_name, receiver.box.target });
        const method = instance.methods[dispatch.method_index];
        const function = try self.program.functionOfVTableMethod(self.arena, instance, method) orelse
            return self.unsupported("no {s} for {s}", .{ dispatch.method_name, receiver.box.target });
        const args = try self.arena.alloc(Value, dispatch.args.len + 1);
        @memcpy(args[1..], try self.operands(frame, dispatch.args));
        const cell = if (dispatch.receiver_consuming) try self.cellToTakeOver(receiver) else receiver.box.inner.cell.?;
        args[0] = cell.items[0];
        const result = try self.call(function, args, &.{});
        self.place = place;
        var reused = false;
        const glued = try self.glue(method.return_glue, result, .{ .cell = cell, .target = receiver.box.target }, &reused);
        if (dispatch.receiver_consuming and !reused) {
            // A method that owns its receiver has given back what was in the
            // box; the cell is left.
            if (function.param_conventions[0] != .owned) try self.release(cell.items[0]);
            cell.count -= 1;
        }
        return glued;
    }

    /// The cell that a method changes which takes `box` over: the one that the
    /// box has, or a copy if somebody else has it, too
    /// (`ArcRuntime.boxCellToTakeOver`).
    fn cellToTakeOver(self: *Machine, box: Value) Error!*Cell {
        const cell = box.box.inner.cell.?;
        if (cell.count == 1) return cell;
        const own = try self.newCell(try self.shareAll(cell.items));
        cell.count -= 1;
        return own.counted.cell.?;
    }

    /// The box that a method was called through.
    const Receiver = struct { cell: *Cell, target: []const u8 };

    /// What the caller through a box gets for the result of the method. A
    /// receiver that the method took over leaves its cell to the next one.
    fn glue(self: *Machine, plan: ir.VTableReturnGlue, result: Value, receiver: Receiver, reused: *bool) Error!Value {
        switch (plan) {
            .direct => return result,
            .box => |box| {
                if (box.reuse_receiver_cell) {
                    receiver.cell.items = try self.arena.dupe(Value, &.{result});
                    reused.* = true;
                    return .{ .box = .{ .inner = .{ .cell = receiver.cell, .contents = receiver.cell.items }, .target = receiver.target } };
                }
                const instance = self.vtableByName(box.vtable_instance_name) orelse return self.unsupported("no {s}", .{box.vtable_instance_name});
                return self.newBox(result, instance.target_type_name);
            },
            .tuple => |plans| {
                const fields = try self.arena.dupe(Value.Field, result.aggregate);
                for (fields, plans) |*field, field_plan| field.value = try self.glue(field_plan, field.value, receiver, reused);
                return .{ .aggregate = fields };
            },
        }
    }

    fn bindFields(self: *Machine, frame: *Frame, case: ir.UnionCase, scrutinee: Value) Error!void {
        for (case.field_bindings) |binding| try self.set(frame, binding.local_index, scrutinee.variant.payload.*);
    }

    fn runCase(self: *Machine, frame: *Frame, instruction: *const ir.Instruction, case_block: ir.CaseBlock) Error!Exit {
        const before = try self.runStream(frame, case_block.pre_instrs);
        if (before != .end) return before;
        for (case_block.arms) |arm| {
            const exit = try self.runStream(frame, arm.cond_instrs);
            if (exit != .end) return exit;
            if (try self.holds(frame, arm.condition)) return self.runArm(frame, instruction, case_block.dest, arm.body_instrs, arm.result);
        }
        return self.runArm(frame, instruction, case_block.dest, case_block.default_instrs, case_block.default_result);
    }

    fn holds(self: *Machine, frame: *const Frame, condition: ir.LocalId) Error!bool {
        const value = try self.get(frame, condition);
        return if (value == .bool) value.bool else self.unsupported("a condition that is a {s}", .{@tagName(value)});
    }

    /// `dest` becomes another name for `source` that owns nothing by itself; a
    /// retain that follows gives it a reference of its own.
    fn lend(self: *Machine, frame: *Frame, dest: ir.LocalId, source: ir.LocalId) Error!void {
        try self.set(frame, dest, try self.get(frame, source));
        try frame.lent.put(self.arena, dest, {});
    }

    fn equalsLiteral(value: Value, literal: ir.LiteralValue) bool {
        return switch (literal) {
            .int => |int| value == .int and value.int == int,
            .bool_val => |boolean| value == .bool and value.bool == boolean,
            .string => |text| value == .text and std.mem.eql(u8, value.text, text),
            .float => false,
        };
    }

    fn binary(self: *Machine, op: ir.BinaryOp.Op, left: Value, right: Value) Error!Value {
        if (left == .bool and right == .bool) return switch (op) {
            .bool_and => .{ .bool = left.bool and right.bool },
            .bool_or => .{ .bool = left.bool or right.bool },
            else => self.unsupported("{s} of bools", .{@tagName(op)}),
        };
        if (left == .nil or right == .nil) return switch (op) {
            .eq => .{ .bool = left == .nil and right == .nil },
            .neq => .{ .bool = left != .nil or right != .nil },
            else => self.unsupported("{s} of nil", .{@tagName(op)}),
        };
        if (left != .int or right != .int) return self.unsupported("{s} of a {s}", .{ @tagName(op), @tagName(left) });
        return switch (op) {
            .add => .{ .int = left.int +% right.int },
            .sub => .{ .int = left.int -% right.int },
            .mul => .{ .int = left.int *% right.int },
            .eq => .{ .bool = left.int == right.int },
            .neq => .{ .bool = left.int != right.int },
            .lt => .{ .bool = left.int < right.int },
            .gt => .{ .bool = left.int > right.int },
            .lte => .{ .bool = left.int <= right.int },
            .gte => .{ .bool = left.int >= right.int },
            else => self.unsupported("{s}", .{@tagName(op)}),
        };
    }

    // ------------------------------------------------------------
    // The runtime's lists and maps
    // ------------------------------------------------------------

    fn cons(self: *Machine, head: Value, tail: Value) Error!Value {
        const changed = try self.takeOver(tail, false);
        return self.putBack(changed, try std.mem.concat(self.arena, Value, &.{ &.{head}, changed.items }));
    }

    fn runtimeCall(self: *Machine, name: []const u8, args: []const Value) Error!Value {
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return self.unsupported("{s}", .{name});
        const suffix = "_owned_unchecked";
        const unchecked = std.mem.endsWith(u8, name, suffix);
        const method = if (unchecked) name[dot + 1 .. name.len - suffix.len] else name[dot + 1 ..];
        const Method = enum { length, get, push, set, append, cons, next, put, size, delete, hasKey, new_filled, other };
        const list = if (args.len > 0 and args[0] == .counted) args[0].counted.contents else &.{};
        const is_map = std.mem.startsWith(u8, name, "Map");
        switch (std.meta.stringToEnum(Method, method) orelse .other) {
            .length => return .{ .int = @intCast(list.len) },
            .size => return .{ .int = @intCast(list.len / 2) },
            .get => {
                if (is_map) return self.share(if (indexOfKey(list, args[1])) |index| list[index + 1] else args[2]);
                if (args[1].int < 0 or args[1].int >= list.len) return self.unsupported("index out of bounds", .{});
                return self.share(list[@intCast(args[1].int)]);
            },
            .push => {
                const changed = try self.takeOver(args[0], unchecked);
                return self.putBack(changed, try std.mem.concat(self.arena, Value, &.{ changed.items, &.{args[1]} }));
            },
            .set => {
                const changed = try self.takeOver(args[0], unchecked);
                const items = try self.arena.dupe(Value, changed.items);
                const index: usize = @intCast(args[1].int);
                if (index >= items.len) return self.unsupported("index out of bounds", .{});
                try self.release(items[index]);
                items[index] = args[2];
                return self.putBack(changed, items);
            },
            .new_filled => {
                // The first place takes the caller's reference over.
                const items = try self.arena.alloc(Value, @intCast(args[0].int));
                for (items, 0..) |*item, index| item.* = if (index == 0) args[1] else try self.share(args[1]);
                if (items.len == 0) try self.release(args[1]);
                return self.newCell(items);
            },
            .append => {
                // The second list stays with the caller.
                const more = try self.shareAll(args[1].counted.contents);
                const changed = try self.takeOver(args[0], unchecked);
                return self.putBack(changed, try std.mem.concat(self.arena, Value, &.{ changed.items, more }));
            },
            .cons => return self.cons(args[0], args[1]),
            .next => {
                const fields = try self.arena.alloc(Value.Field, 3);
                if (list.len == 0) {
                    fields[0..3].* = .{ .{ .value = .{ .text = "done" } }, .{ .value = .{ .int = 0 } }, .{ .value = args[0] } };
                } else {
                    const items = try self.shareAll(list);
                    try self.release(args[0]);
                    fields[0..3].* = .{ .{ .value = .{ .text = "cont" } }, .{ .value = items[0] }, .{ .value = try self.newCell(items[1..]) } };
                }
                return .{ .aggregate = fields };
            },
            .put => {
                const changed = try self.takeOver(args[0], unchecked);
                var items = try self.arena.dupe(Value, changed.items);
                const value = try self.share(args[2]);
                if (indexOfKey(items, args[1])) |index| {
                    try self.release(items[index + 1]);
                    items[index + 1] = value;
                } else {
                    items = try std.mem.concat(self.arena, Value, &.{ items, &.{ args[1], value } });
                }
                return self.putBack(changed, items);
            },
            else => return self.unsupported("{s}", .{name}),
        }
    }

    fn indexOfKey(items: []const Value, key: Value) ?usize {
        var index: usize = 0;
        while (index < items.len) : (index += 2) {
            switch (key) {
                .int => |int| if (items[index].int == int) return index,
                .text => |text| if (std.mem.eql(u8, items[index].text, text)) return index,
                else => {},
            }
        }
        return null;
    }
};

/// Writes random programs that make lists, maps, tuples, structs, unions and
/// closures, hand them around under many names, and change them. The function
/// `run` takes a number and returns what it read from them.
pub const ProgramMaker = struct {
    arena: std.mem.Allocator,
    random: std.Random,
    text: std.ArrayListUnmanaged(u8) = .empty,
    /// The struct that the program is.
    name: []const u8 = "Case",
    names: std.ArrayListUnmanaged(Name) = .empty,
    functions: std.ArrayListUnmanaged(Function) = .empty,
    next_name: usize = 0,
    /// The kinds of values that the program uses.
    kinds: []const Kind = std.enums.values(Kind),
    /// Whether a `case` takes structs apart. An arm that does may build another
    /// one, which the release modes do not compile (#510).
    takes_structs: bool = true,

    /// `crate` and `chest` hold a list and a pair in a generic struct.
    pub const Kind = enum { number, list, rows, map, pair, nest, pairs, maybe, holder, crate, chest, cargo, boxed, source, pocket, closure };
    const Name = struct {
        text: []const u8,
        kind: Kind,
        /// Whether its type is known only when a generic function is made.
        is_open: bool = false,
    };
    /// A loop has the number of its rounds as one more parameter.
    const Function = struct { name: []const u8, params: []const Kind, result: Kind, is_loop: bool = false };
    const OutOfMemory = std.mem.Allocator.Error;

    pub const Unit = struct { name: []const u8, source: []const u8 };

    /// What the programs are written with. It has the shape of the standard
    /// library's lists and maps.
    pub const library = [_]Unit{
        .{ .name = "L", .source =
        \\pub struct L {
        \\  pub fn push(list :: [i64], value :: i64) -> [i64] {
        \\    :zig.List.push(list, value)
        \\  }
        \\
        \\  pub fn append(first :: [i64], second :: [i64]) -> [i64] {
        \\    :zig.List.append(first, second)
        \\  }
        \\
        \\  pub fn length(list :: [i64]) -> i64 {
        \\    :zig.List.length(list)
        \\  }
        \\
        \\  pub fn first(list :: [i64]) -> i64 {
        \\    case list {
        \\      [] -> 0
        \\      [head | _] -> head
        \\    }
        \\  }
        \\
        \\  pub fn next(list :: [i64]) -> {Atom, i64, [i64]} {
        \\    :zig.List.next(list)
        \\  }
        \\}
        },
        .{ .name = "R", .source =
        \\pub struct R {
        \\  pub fn push(rows :: [[i64]], row :: [i64]) -> [[i64]] {
        \\    :zig.List.push(rows, row)
        \\  }
        \\
        \\  pub fn set(rows :: [[i64]], index :: i64, row :: [i64]) -> [[i64]] {
        \\    :zig.List.set(rows, index, row)
        \\  }
        \\
        \\  pub fn length(rows :: [[i64]]) -> i64 {
        \\    :zig.List.length(rows)
        \\  }
        \\
        \\  pub fn first(rows :: [[i64]]) -> [i64] {
        \\    case rows {
        \\      [] -> [0]
        \\      [row | _] -> row
        \\    }
        \\  }
        \\
        \\  pub fn at(rows :: [[i64]], index :: i64) -> [i64] {
        \\    :zig.List.get(rows, index)
        \\  }
        \\
        \\  pub fn filled(count :: i64, row :: [i64]) -> [[i64]] {
        \\    :zig.List.new_filled(count, row)
        \\  }
        \\}
        },
        .{ .name = "M", .source =
        \\pub struct M {
        \\  pub fn put(map :: %{i64 => i64}, key :: i64, value :: i64) -> %{i64 => i64} {
        \\    :zig.Map.put(map, key, value)
        \\  }
        \\
        \\  pub fn get(map :: %{i64 => i64}, key :: i64, default :: i64) -> i64 {
        \\    :zig.Map.get(map, key, default)
        \\  }
        \\
        \\  pub fn size(map :: %{i64 => i64}) -> i64 {
        \\    :zig.Map.size(map)
        \\  }
        \\}
        },
        .{ .name = "P", .source =
        \\pub struct P {
        \\  pub fn kept(items :: [i64]) -> [i64] | nil {
        \\    items
        \\  }
        \\
        \\  pub fn none() -> [i64] | nil {
        \\    nil
        \\  }
        \\}
        },
        .{ .name = "S", .source =
        \\pub struct S {
        \\  pub fn pair(value :: {[i64], i64}) -> i64 {
        \\    case value { {items, count} -> L.length(items) + count }
        \\  }
        \\
        \\  pub fn nest(value :: {{[i64], i64}, [[i64]]}) -> i64 {
        \\    case value { {{items, count}, rows} -> L.length(items) + count + R.length(rows) }
        \\  }
        \\
        \\  pub fn maybe(value :: [i64] | nil) -> i64 {
        \\    case value {
        \\      nil -> 0
        \\      items -> L.length(items)
        \\    }
        \\  }
        \\
        \\  pub fn cargo(value :: Cargo) -> i64 {
        \\    case value {
        \\      Cargo.Load(items) -> L.length(items)
        \\      Cargo.Nothing -> 0
        \\    }
        \\  }
        \\
        \\  pub fn holder(value :: Holder) -> i64 {
        \\    L.length(value.items) + value.count
        \\  }
        \\
        \\  pub fn boxed(value :: Growing) -> i64 {
        \\    Growing.amount(value)
        \\  }
        \\
        \\  pub fn source(value :: unique Source(i64)) -> i64 {
        \\    case Source.next(value) {
        \\      {:done, _, rest} -> Source.stop(rest)
        \\      {:cont, item, rest} -> item + Source.stop(rest)
        \\    }
        \\  }
        \\
        \\  pub fn pocket(value :: Pocket) -> i64 {
        \\    S.source(value.source) + value.count
        \\  }
        \\}
        },
        .{ .name = "B", .source =
        \\pub struct B {
        \\  pub fn boxed(value :: Holder) -> Growing {
        \\    value
        \\  }
        \\
        \\  pub fn items(list :: [i64]) -> Source(i64) {
        \\    %Items{list: list}
        \\  }
        \\
        \\  pub fn through(source :: Source(i64)) -> Source(i64) {
        \\    %Through{source: source}
        \\  }
        \\
        \\  pub fn filled(items :: [i64], count :: i64) -> [i64] {
        \\    case L.length(items) {
        \\      4 -> items
        \\      _ if L.length(items) > 4 -> items
        \\      _ -> B.filled(L.push(items, count), count)
        \\    }
        \\  }
        \\}
        },
        .{ .name = "Growing", .source =
        \\pub protocol Growing {
        \\  fn amount(value) -> i64
        \\  fn grown(value, items :: [i64]) -> [i64]
        \\}
        },
        .{ .name = "Callable", .source =
        \\pub protocol Callable(args, result) {
        \\  fn call(self, arguments :: args) -> result
        \\}
        },
        .{ .name = "Source", .source =
        \\pub protocol Source(element) {
        \\  fn next(value :: unique Source(element)) -> {Atom, element, Source(element)}
        \\  fn stop(value :: unique Source(element)) -> i64
        \\}
        },
        .{ .name = "Items", .source =
        \\pub struct Items {
        \\  list :: [i64]
        \\}
        \\
        \\pub impl Source(i64) for Items {
        \\  pub fn next(value :: unique Items) -> {Atom, i64, Items} {
        \\    case L.next(value.list) {
        \\      {:done, _, rest} -> {:done, 0, %Items{list: rest}}
        \\      {:cont, item, rest} -> {:cont, item, %Items{list: rest}}
        \\    }
        \\  }
        \\
        \\  pub fn stop(value :: unique Items) -> i64 {
        \\    L.length(value.list)
        \\  }
        \\}
        },
        .{ .name = "Through", .source =
        \\pub struct Through {
        \\  source :: Source(i64)
        \\}
        \\
        \\pub impl Source(i64) for Through {
        \\  pub fn next(value :: unique Through) -> {Atom, i64, Through} {
        \\    case Source.next(value.source) {
        \\      {:done, _, rest} -> {:done, 0, %Through{source: rest}}
        \\      {:cont, item, rest} -> {:cont, item, %Through{source: rest}}
        \\    }
        \\  }
        \\
        \\  pub fn stop(value :: unique Through) -> i64 {
        \\    Source.stop(value.source)
        \\  }
        \\}
        },
        .{ .name = "G", .source =
        \\pub struct G {
        \\  pub fn same(value :: t) -> t {
        \\    value
        \\  }
        \\
        \\  pub fn both(left :: a, right :: b) -> {a, b} {
        \\    {left, right}
        \\  }
        \\
        \\  pub fn none() -> [item] {
        \\    []
        \\  }
        \\
        \\  pub fn crate(size :: i64) -> Crate([item]) {
        \\    %Crate{value: [], size: size}
        \\  }
        \\}
        },
        .{ .name = "Known", .source =
        \\pub struct Known {
        \\  pub fn list(items :: [i64]) -> [i64] {
        \\    items
        \\  }
        \\
        \\  pub fn pair(pair :: {[i64], i64}) -> {[i64], i64} {
        \\    pair
        \\  }
        \\}
        },
        .{ .name = "T", .source =
        \\pub struct T {
        \\  pub fn length(pairs :: [{[i64], i64}]) -> i64 {
        \\    :zig.List.length(pairs)
        \\  }
        \\
        \\  pub fn push(pairs :: [{[i64], i64}], pair :: {[i64], i64}) -> [{[i64], i64}] {
        \\    :zig.List.push(pairs, pair)
        \\  }
        \\}
        },
        .{ .name = "Holder", .source =
        \\pub struct Holder {
        \\  items :: [i64]
        \\  count :: i64
        \\}
        \\
        \\pub impl Growing for Holder {
        \\  pub fn amount(value :: Holder) -> i64 {
        \\    L.length(value.items) + value.count
        \\  }
        \\
        \\  pub fn grown(value :: Holder, items :: [i64]) -> [i64] {
        \\    B.filled(items, value.count)
        \\  }
        \\}
        },
        .{ .name = "Pocket", .source =
        \\pub struct Pocket {
        \\  source :: Source(i64)
        \\  count :: i64
        \\}
        },
        .{ .name = "Cargo", .source =
        \\pub union Cargo {
        \\  Nothing,
        \\  Load :: [i64]
        \\}
        },
        .{ .name = "Crate", .source =
        \\pub struct Crate(item) {
        \\  value :: item
        \\  size :: i64
        \\}
        },
    };

    fn typeOf(kind: Kind) []const u8 {
        return switch (kind) {
            .number => "i64",
            .list => "[i64]",
            .rows => "[[i64]]",
            .map => "%{i64 => i64}",
            .pair => "{[i64], i64}",
            .nest => "{{[i64], i64}, [[i64]]}",
            .pairs => "[{[i64], i64}]",
            .maybe => "[i64] | nil",
            .holder => "Holder",
            .crate => "Crate([i64])",
            .chest => "Crate({[i64], i64})",
            .cargo => "Cargo",
            .boxed => "Growing",
            .source => "Source(i64)",
            .pocket => "Pocket",
            .closure => "fn(i64) -> i64",
        };
    }

    pub fn make(self: *ProgramMaker) OutOfMemory!Unit {
        try self.write("pub struct {s} {{\n", .{self.name});
        if (self.uses(.closure)) try self.write(
            \\  pub fn apply(callback :: fn(i64) -> i64, times :: i64) -> i64 {{
            \\    case times {{
            \\      0 -> 0
            \\      _ -> callback(times) + {s}.apply(callback, times - 1)
            \\    }}
            \\  }}
            \\
            \\
        , .{self.name});
        for (0..self.random.uintAtMost(usize, 3)) |index| {
            if (self.random.uintLessThan(usize, 3) == 0) try self.loop(index) else try self.function(index);
        }
        self.names.clearRetainingCapacity();
        try self.names.append(self.arena, .{ .text = "seed", .kind = .number });
        try self.write("  pub fn run(seed :: i64) -> i64 {{\n", .{});
        for (0..self.random.intRangeAtMost(usize, 2, 6)) |_| try self.statement(2);
        // Whatever still has a name must still be what it was, each time that
        // something looks at it.
        for (0..self.names.items.len) |index| {
            if (self.below(3) == 0) try self.names.append(self.arena, self.names.items[index]);
        }
        self.random.shuffle(Name, self.names.items);
        try self.write("    ", .{});
        for (self.names.items, 0..) |name, index| {
            if (index > 0) try self.write(" + ", .{});
            const looked_at_again = for (self.names.items[index + 1 ..]) |later| {
                if (std.mem.eql(u8, later.text, name.text)) break true;
            } else false;
            if (name.kind == .source and !looked_at_again) {
                try self.write("S.source({s})", .{name.text});
            } else {
                try self.look(name.text, name.kind);
            }
        }
        try self.write("\n  }}\n}}\n", .{});
        return .{ .name = self.name, .source = self.text.items };
    }

    fn uses(self: *const ProgramMaker, kind: Kind) bool {
        return std.mem.indexOfScalar(Kind, self.kinds, kind) != null;
    }

    fn write(self: *ProgramMaker, comptime format: []const u8, args: anytype) OutOfMemory!void {
        try self.text.appendSlice(self.arena, try std.fmt.allocPrint(self.arena, format, args));
    }

    fn indent(self: *ProgramMaker, depth: usize) OutOfMemory!void {
        for (0..depth) |_| try self.write("  ", .{});
    }

    fn below(self: *ProgramMaker, count: usize) usize {
        return self.random.uintLessThan(usize, count);
    }

    fn anyKind(self: *ProgramMaker) Kind {
        return self.kinds[self.below(self.kinds.len)];
    }

    fn newName(self: *ProgramMaker, kind: Kind) OutOfMemory![]const u8 {
        const text = try std.fmt.allocPrint(self.arena, "v{d}", .{self.next_name});
        self.next_name += 1;
        try self.names.append(self.arena, .{ .text = text, .kind = kind });
        return text;
    }

    /// Whether the type of the value `text` hangs on a generic function.
    fn isOpen(self: *const ProgramMaker, text: []const u8) bool {
        if (std.mem.indexOf(u8, text, "G.") != null) return true;
        for (self.names.items) |name| {
            if (!name.is_open) continue;
            var start: usize = 0;
            while (std.mem.indexOfPos(u8, text, start, name.text)) |at| : (start = at + 1) {
                const end = at + name.text.len;
                if (end == text.len or !std.ascii.isDigit(text[end])) return true;
            }
        }
        return false;
    }

    /// Marks the names since the first `count` ones, which are for a value or its parts.
    fn markNames(self: *ProgramMaker, count: usize, is_open: bool) void {
        for (self.names.items[count..]) |*name| name.is_open = is_open;
    }

    /// Two values of a list literal. Beside a value of another function the result of
    /// a generic one makes the list one of `Term`, out of which nothing with parts can
    /// be taken again (#692), so both come from functions whose types are known.
    fn listLiteral(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        const first = try self.expressionText(kind, depth);
        const second = try self.expressionText(kind, depth);
        const known = if (kind == .list) "Known.list" else "Known.pair";
        if (self.isOpen(first) or self.isOpen(second)) return self.write("[{s}({s}), {s}({s})]", .{ known, first, known, second });
        return self.write("[{s}, {s}]", .{ first, second });
    }

    fn pick(self: *ProgramMaker, kind: Kind) ?[]const u8 {
        var count: usize = 0;
        for (self.names.items) |name| {
            if (name.kind == kind) count += 1;
        }
        if (count == 0) return null;
        var index = self.below(count);
        for (self.names.items) |name| {
            if (name.kind != kind) continue;
            if (index == 0) return name.text;
            index -= 1;
        }
        unreachable;
    }

    /// A number that depends on what the value holds. Either a pattern takes
    /// the value apart, or a function gets it.
    fn look(self: *ProgramMaker, name: []const u8, kind: Kind) OutOfMemory!void {
        if (kind == .holder and self.below(4) == 0) return self.write("S.boxed({s})", .{name});
        switch (kind) {
            .pair, .nest, .maybe, .holder, .cargo, .boxed, .pocket => if (self.random.boolean()) {
                return self.write("S.{t}({s})", .{ kind, name });
            },
            else => {},
        }
        switch (kind) {
            .number => try self.write("{s}", .{name}),
            .list => try self.write("L.length({s}) + L.first({s})", .{ name, name }),
            .rows => try self.write("R.length({s}) + L.length(R.first({s}))", .{ name, name }),
            .map => try self.write("M.size({s}) + M.get({s}, 1, 0)", .{ name, name }),
            .pair => try self.write("(case {s} {{ {{items, count}} -> L.length(items) + count }})", .{name}),
            .nest => try self.write("(case {s} {{ {{{{items, count}}, rows}} -> L.length(items) + count + R.length(rows) }})", .{name}),
            .pairs => try self.write("T.length({s}) + (case {s} {{ [{{items, count}} | _] -> L.length(items) + count  _ -> 0 }})", .{ name, name }),
            .maybe => try self.write("(case {s} {{ nil -> 0  items -> L.length(items) }})", .{name}),
            .holder => try self.write("L.length({s}.items) + {s}.count", .{ name, name }),
            .crate => try self.write("L.length({s}.value) + {s}.size", .{ name, name }),
            .chest => try self.write("(case {s} {{ %Crate{{value: {{items, count}}, size: size}} -> L.length(items) + count + size }})", .{name}),
            .cargo => try self.write("(case {s} {{ Cargo.Load(items) -> L.length(items)  Cargo.Nothing -> 0 }})", .{name}),
            .boxed => try self.write("Growing.amount({s})", .{name}),
            // Its methods use a box up. So they get one that holds a copy of it.
            .source => try self.write("S.source(B.through({s}))", .{name}),
            .pocket => try self.write("S.source({s}.source) + {s}.count", .{ name, name }),
            .closure => try self.write("{s}(1)", .{name}),
        }
    }

    fn function(self: *ProgramMaker, index: usize) OutOfMemory!void {
        self.names.clearRetainingCapacity();
        const params = try self.arena.alloc(Kind, self.random.intRangeAtMost(usize, 1, 3));
        for (params) |*param| param.* = self.anyKind();
        const result = while (true) {
            const kind = self.anyKind();
            if (kind != .closure) break kind;
        } else unreachable;
        const name = try std.fmt.allocPrint(self.arena, "f{d}", .{index});
        // Some functions have a clause of their own for some of the values that
        // one parameter can have.
        const special = self.below(params.len);
        const clauses: usize = if (canTell(params[special]) and self.below(3) == 0) 2 else 1;
        for (0..clauses) |clause| {
            self.names.clearRetainingCapacity();
            try self.write("  pub fn {s}(", .{name});
            for (params, 0..) |param, position| {
                if (position > 0) try self.write(", ", .{});
                try self.parameter(param, if (position != special or clauses == 1) .all else if (clause == 0) .some else .others);
            }
            try self.write(") -> {s} {{\n", .{typeOf(result)});
            try self.blockBody(result, 2, self.below(3));
            try self.write("  }}\n\n", .{});
        }
        try self.functions.append(self.arena, .{ .name = name, .params = params, .result = result });
    }

    /// Which values of its kind a parameter takes: all of them, some, or what
    /// the clause before has left.
    const Values = enum { all, some, others };

    /// Whether a pattern can take some values of `kind` and leave others. For a
    /// closure and for a protocol value there is only a name.
    fn canTell(kind: Kind) bool {
        return switch (kind) {
            .closure, .boxed, .source => false,
            else => true,
        };
    }

    /// How far a pattern goes into a value, and how far it gives names. The head
    /// of a function names a parameter and its parts, but not the parts of these,
    /// nor what is in a union.
    const Reach = struct {
        parts: usize,
        names: usize = std.math.maxInt(usize),
        names_in_union: bool = true,

        const head: Reach = .{ .parts = 2, .names = 2, .names_in_union = false };
        const arm: Reach = .{ .parts = 2 };

        fn inside(self: Reach) Reach {
            return .{ .parts = self.parts -| 1, .names = self.names -| 1, .names_in_union = self.names_in_union };
        }

        fn insideUnion(self: Reach) Reach {
            var reach = self.inside();
            if (!self.names_in_union) reach.names = 0;
            return reach;
        }
    };

    /// A parameter in the head of a function.
    fn parameter(self: *ProgramMaker, kind: Kind, values: Values) OutOfMemory!void {
        switch (values) {
            .all => try self.pattern(kind, .all, .head),
            .some => {
                try self.pattern(kind, .some, .head);
                // Nil alone says what it is.
                if (kind == .maybe) return;
            },
            .others => {
                // Behind the clause for nil there is a list.
                const left: Kind = if (kind == .maybe) .list else kind;
                return self.write("{s} :: {s}", .{ try self.newName(left), typeOf(left) });
            },
        }
        try self.write(" :: {s}", .{typeOf(kind)});
    }

    /// A new name in a pattern, or none.
    fn patternName(self: *ProgramMaker, kind: Kind, reach: Reach) OutOfMemory!void {
        if (reach.names == 0 or self.below(5) == 0) return self.write("_", .{});
        return self.write("{s}", .{try self.newName(kind)});
    }

    /// A pattern that fits all values of `kind`, or only some of them. It gives
    /// names to parts of the value, or one more name to the value itself.
    fn pattern(self: *ProgramMaker, kind: Kind, values: Values, reach: Reach) OutOfMemory!void {
        const parts: []const Kind = switch (kind) {
            .pair => &.{ .list, .number },
            .nest => &.{ .pair, .rows },
            .holder, .crate => &.{ .list, .number },
            .chest => &.{ .pair, .number },
            .pocket => &.{ .source, .number },
            else => &.{},
        };
        if (values == .all and (reach.parts == 0 or parts.len == 0 or self.below(4) == 0)) return self.patternName(kind, reach);
        const inside = reach.inside();
        switch (kind) {
            .pair, .nest => {
                const chosen = self.below(parts.len);
                try self.write("{{", .{});
                for (parts, 0..) |part, position| {
                    if (position > 0) try self.write(", ", .{});
                    try self.pattern(part, if (values == .some and position == chosen) .some else .all, inside);
                }
                try self.write("}}", .{});
            },
            .holder, .crate, .chest, .pocket => {
                const name: []const u8, const fields: [2][]const u8 = switch (kind) {
                    .holder => .{ "Holder", .{ "items", "count" } },
                    .pocket => .{ "Pocket", .{ "source", "count" } },
                    else => .{ "Crate", .{ "value", "size" } },
                };
                const chosen = while (true) {
                    const chosen = self.below(parts.len);
                    if (canTell(parts[chosen])) break chosen;
                } else unreachable;
                try self.write("%{s}{{", .{name});
                var written: usize = 0;
                for (fields, parts, 0..) |field, part, position| {
                    // A pattern may leave fields out.
                    if (position != chosen and self.below(3) == 0) continue;
                    try self.write("{s}{s}: ", .{ if (written > 0) ", " else "", field });
                    try self.pattern(part, if (values == .some and position == chosen) .some else .all, inside);
                    written += 1;
                }
                try self.write("}}", .{});
            },
            .list, .rows, .pairs => {
                const element: Kind = switch (kind) {
                    .list => .number,
                    .rows => .list,
                    else => .pair,
                };
                const count = self.below(3);
                try self.write("[", .{});
                for (0..count) |position| {
                    if (position > 0) try self.write(", ", .{});
                    try self.pattern(element, .all, inside);
                }
                if (count > 0 and self.random.boolean()) {
                    try self.write(" | ", .{});
                    try self.patternName(kind, inside);
                }
                try self.write("]", .{});
            },
            .number => try self.write("{d}", .{self.below(4)}),
            .map => {
                try self.write("%{{{d} => ", .{self.below(3)});
                try self.patternName(.number, inside);
                try self.write("}}", .{});
            },
            .maybe => try self.write("nil", .{}),
            .cargo => if (self.below(3) == 0) try self.write("Cargo.Nothing", .{}) else {
                try self.write("Cargo.Load(", .{});
                try self.pattern(.list, if (self.random.boolean()) .all else .some, reach.insideUnion());
                try self.write(")", .{});
            },
            .closure, .boxed, .source => unreachable,
        }
    }

    /// A function that calls itself in tail position. One parameter grows
    /// with each round, the other stays.
    fn loop(self: *ProgramMaker, index: usize) OutOfMemory!void {
        self.names.clearRetainingCapacity();
        const changing = while (true) {
            const kind = self.anyKind();
            if (kind == .list or kind == .rows or kind == .map) break kind;
        } else unreachable;
        const staying = self.anyKind();
        const name = try std.fmt.allocPrint(self.arena, "f{d}", .{index});
        const first = try self.newName(changing);
        const second = try self.newName(staying);
        const times = try self.newName(.number);
        try self.write("  pub fn {s}({s} :: {s}, {s} :: {s}, {s} :: i64) -> {s} {{\n    case {s} {{\n      0 -> {s}\n      _ -> ", .{
            name, first, typeOf(changing), second, typeOf(staying), times, typeOf(changing), times, first,
        });
        const statements = self.below(3);
        if (statements > 0) try self.write("{{\n", .{});
        for (0..statements) |_| try self.statement(4);
        try self.write("        {s}.{s}(", .{ self.name, name });
        switch (changing) {
            .map => {
                try self.write("M.put({s}, {d}, ", .{ first, self.below(4) });
                try self.expression(.number, 1);
            },
            .rows => {
                try self.write("R.push({s}, ", .{first});
                try self.expression(.list, 1);
            },
            else => {
                try self.write("L.push({s}, ", .{first});
                try self.expression(.number, 1);
            },
        }
        try self.write("), {s}, {s} - 1)\n", .{ second, times });
        if (statements > 0) try self.write("      }}\n", .{});
        try self.write("    }}\n  }}\n\n", .{});
        try self.functions.append(self.arena, .{ .name = name, .params = try self.arena.dupe(Kind, &.{ changing, staying }), .result = changing, .is_loop = true });
    }

    fn blockBody(self: *ProgramMaker, kind: Kind, depth: usize, statements: usize) OutOfMemory!void {
        const count = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(count);
        for (0..statements) |_| try self.statement(depth);
        const value = try self.expressionText(kind, 2);
        try self.indent(depth);
        // A line that begins with a parenthesis would go on with the last one.
        if (value[0] == '(') try self.write("result = {s}\n", .{value});
        if (value[0] == '(') try self.indent(depth);
        try self.write("{s}\n", .{if (value[0] == '(') "result" else value});
    }

    /// Closures are made in statements of a function's own block and passed on
    /// by name. In other places many of them do not compile yet (#568).
    fn closure(self: *ProgramMaker, depth: usize) OutOfMemory!void {
        if (depth != 2) return self.write("{s} = 1\n", .{try self.newName(.number)});
        const count = self.names.items.len;
        const number = try self.newName(.number);
        const value = try self.expressionText(.number, 1);
        self.names.shrinkRetainingCapacity(count);
        try self.write("{s} = fn({s} :: i64) -> i64 {{ {s} + {s} }}\n", .{ try self.newName(.closure), number, number, value });
    }

    fn expressionText(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory![]const u8 {
        const start = self.text.items.len;
        try self.expression(kind, depth);
        defer self.text.shrinkRetainingCapacity(start);
        return self.arena.dupe(u8, self.text.items[start..]);
    }

    fn statement(self: *ProgramMaker, depth: usize) OutOfMemory!void {
        try self.indent(depth);
        if (self.below(4) == 0) {
            const kind = self.anyKind();
            switch (kind) {
                // A struct cannot stand on the left side yet (#74).
                .pair, .nest => {
                    const value = try self.expressionText(kind, 1);
                    const is_open = self.isOpen(value);
                    const known_names = self.names.items.len;
                    const start = self.text.items.len;
                    try self.pattern(kind, .all, .arm);
                    if (self.text.items[start] == '_') {
                        self.text.shrinkRetainingCapacity(start);
                        try self.write("{s}", .{try self.newName(kind)});
                    }
                    self.markNames(known_names, is_open);
                    return self.write(" = {s}\n", .{value});
                },
                else => {},
            }
        }
        const kind = self.anyKind();
        if (kind == .closure) return self.closure(depth);
        const value = try self.expressionText(kind, 2);
        const is_open = self.isOpen(value);
        const known_names = self.names.items.len;
        try self.write("{s} = {s}\n", .{ try self.newName(kind), value });
        self.markNames(known_names, is_open);
    }

    /// An argument of a generic function. A sum in it does not compile yet
    /// (#600), or a name for one, and neither does a union with a payload
    /// (#603) or a protocol value from another such call (#665).
    fn genericArgument(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        return switch (kind) {
            .number => self.leaf(kind),
            .pair, .nest, .boxed, .source => self.expression(kind, 0),
            else => self.expression(kind, depth),
        };
    }

    /// An argument of a function. A struct can stand for a protocol value there,
    /// and nil for a list that may be nil.
    fn argument(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        if (self.below(3) == 0) switch (kind) {
            .boxed => return self.expression(.holder, depth),
            .source => return self.write("%Items{{list: {s}}}", .{try self.expressionText(.list, depth)}),
            .maybe => return self.write("nil", .{}),
            else => {},
        };
        return self.expression(kind, depth);
    }

    fn expression(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        if (self.random.boolean()) if (self.pick(kind)) |name| return self.write("{s}", .{name});
        if (depth == 0) return self.leaf(kind);
        if (kind != .cargo and self.below(12) == 0) {
            try self.write("G.same(", .{});
            try self.genericArgument(kind, depth - 1);
            return self.write(")", .{});
        }
        // Only the place tells the type of what these return.
        if (kind == .list and self.below(12) == 0) return self.write("(G.none() :: [i64])", .{});
        if (kind == .crate and self.below(4) == 0) return self.write("(G.crate({d}) :: Crate([i64]))", .{self.below(9)});
        if (self.below(4) == 0) return self.branch(kind, depth - 1);
        if (self.below(4) == 0) for (self.functions.items) |callee| {
            if (callee.result != kind or self.random.boolean()) continue;
            const has_closure = std.mem.indexOfScalar(Kind, callee.params, .closure) != null;
            if (has_closure and self.pick(.closure) == null) continue;
            try self.write("{s}.{s}(", .{ self.name, callee.name });
            for (callee.params, 0..) |param, position| {
                if (position > 0) try self.write(", ", .{});
                if (param == .closure) try self.write("{s}", .{self.pick(.closure).?}) else try self.argument(param, depth - 1);
            }
            return if (callee.is_loop) self.write(", 2)", .{}) else self.write(")", .{});
        };
        switch (kind) {
            .number => switch (self.below(7)) {
                0 => try self.leaf(.number),
                6 => if (self.uses(.source)) {
                    try self.write("S.source(B.through(", .{});
                    try self.expression(.source, depth - 1);
                    try self.write("))", .{});
                } else try self.leaf(.number),
                1 => {
                    try self.expression(.number, depth - 1);
                    try self.write(" + ", .{});
                    try self.expression(.number, depth - 1);
                },
                2 => if (self.pick(.closure)) |name| try self.write("{s}.apply({s}, 2)", .{ self.name, name }) else try self.leaf(.number),
                3 => if (self.uses(.map)) {
                    try self.write("M.get(", .{});
                    try self.expression(.map, depth - 1);
                    try self.write(", 1, 0)", .{});
                } else try self.leaf(.number),
                else => {
                    try self.write("L.{s}(", .{if (self.random.boolean()) "length" else "first"});
                    try self.expression(.list, depth - 1);
                    try self.write(")", .{});
                },
            },
            .list => switch (self.below(6)) {
                0 => try self.leaf(.list),
                5 => if (self.pick(.boxed)) |name| {
                    try self.write("Growing.grown({s}, ", .{name});
                    try self.expression(.list, depth - 1);
                    try self.write(")", .{});
                } else try self.leaf(.list),
                1 => {
                    try self.write("L.append(", .{});
                    try self.expression(.list, depth - 1);
                    try self.write(", ", .{});
                    try self.expression(.list, depth - 1);
                    try self.write(")", .{});
                },
                2 => if (self.pick(.holder)) |name| try self.write("{s}.items", .{name}) else if (self.pick(.crate)) |name| try self.write("{s}.value", .{name}) else if (self.uses(.rows)) {
                    // Every list of lists has at least one.
                    try self.write("R.{s}(", .{if (self.random.boolean()) "first" else "at"});
                    const with_index = std.mem.endsWith(u8, self.text.items, "at(");
                    try self.expression(.rows, depth - 1);
                    try self.write("{s}", .{if (with_index) ", 0)" else ")"});
                } else try self.leaf(.list),
                else => {
                    try self.write("L.push(", .{});
                    try self.expression(.list, depth - 1);
                    try self.write(", ", .{});
                    try self.expression(.number, depth - 1);
                    try self.write(")", .{});
                },
            },
            .rows => switch (self.below(5)) {
                4 => {
                    try self.write("R.filled({d}, ", .{self.random.intRangeAtMost(usize, 1, 3)});
                    try self.expression(.list, depth - 1);
                    try self.write(")", .{});
                },
                0 => try self.listLiteral(.list, depth - 1),
                1 => {
                    try self.write("R.set(", .{});
                    try self.expression(.rows, depth - 1);
                    try self.write(", 0, ", .{});
                    try self.expression(.list, depth - 1);
                    try self.write(")", .{});
                },
                else => {
                    try self.write("R.push(", .{});
                    try self.expression(.rows, depth - 1);
                    try self.write(", ", .{});
                    try self.expression(.list, depth - 1);
                    try self.write(")", .{});
                },
            },
            .map => if (self.below(3) == 0) try self.leaf(.map) else {
                try self.write("M.put(", .{});
                try self.expression(.map, depth - 1);
                try self.write(", {d}, ", .{self.below(4)});
                try self.expression(.number, depth - 1);
                try self.write(")", .{});
            },
            .pair, .nest => {
                const parts: [2]Kind = if (kind == .pair) .{ .list, .number } else .{ .pair, .rows };
                const by_call = self.below(4) == 0;
                try self.write("{s}", .{if (by_call) "G.both(" else "{"});
                for (parts, 0..) |part, position| {
                    if (position > 0) try self.write(", ", .{});
                    if (by_call) try self.genericArgument(part, depth - 1) else try self.expression(part, depth - 1);
                }
                try self.write("{s}", .{if (by_call) ")" else "}"});
            },
            // As an argument or the result of a function a list is one that
            // may be nil.
            .maybe => try self.write("P.kept({s})", .{try self.expressionText(.list, depth - 1)}),
            .holder => {
                try self.write("%Holder{{items: ", .{});
                try self.expression(.list, depth - 1);
                try self.write(", count: ", .{});
                try self.expression(.number, depth - 1);
                try self.write("}}", .{});
            },
            .pairs => if (self.random.boolean()) {
                try self.write("T.push(", .{});
                try self.expression(.pairs, depth - 1);
                try self.write(", ", .{});
                try self.expression(.pair, depth - 1);
                try self.write(")", .{});
            } else try self.listLiteral(.pair, depth - 1),
            .crate, .chest => {
                try self.write("%{s}{{value: ", .{typeOf(kind)});
                try self.expression(if (kind == .crate) .list else .pair, depth - 1);
                try self.write(", size: ", .{});
                try self.expression(.number, depth - 1);
                try self.write("}}", .{});
            },
            .cargo => {
                try self.write("Cargo.Load(", .{});
                try self.expression(.list, depth - 1);
                try self.write(")", .{});
            },
            .boxed => try self.write("B.boxed({s})", .{try self.expressionText(.holder, depth - 1)}),
            .source => switch (self.below(3)) {
                0 => if (self.pick(.pocket)) |name| try self.write("{s}.source", .{name}) else try self.leaf(.source),
                1 => try self.write("B.items({s})", .{try self.expressionText(.list, depth - 1)}),
                else => try self.write("B.through({s})", .{try self.expressionText(.source, depth - 1)}),
            },
            .pocket => {
                try self.write("%Pocket{{source: ", .{});
                try self.expression(.source, depth - 1);
                try self.write(", count: ", .{});
                try self.expression(.number, depth - 1);
                try self.write("}}", .{});
            },
            .closure => unreachable,
        }
    }

    fn leaf(self: *ProgramMaker, kind: Kind) OutOfMemory!void {
        switch (kind) {
            .number => try self.write("{d}", .{self.random.intRangeAtMost(usize, 1, 9)}),
            .list => try self.write("[{d}, {d}]", .{ self.below(9), self.below(9) }),
            .rows => try self.write("[[{d}]]", .{self.below(9)}),
            .map => try self.write("%{{1 => {d}}}", .{self.below(9)}),
            .pair => try self.write("{{[{d}], {d}}}", .{ self.below(9), self.below(9) }),
            .nest => try self.write("{{{{[{d}], {d}}}, [[{d}]]}}", .{ self.below(9), self.below(9), self.below(9) }),
            .maybe => if (self.random.boolean()) try self.write("P.kept([{d}])", .{self.below(9)}) else try self.write("P.none()", .{}),
            .holder => try self.write("%Holder{{items: [{d}], count: {d}}}", .{ self.below(9), self.below(9) }),
            .pairs => try self.write("[{{[{d}], {d}}}]", .{ self.below(9), self.below(9) }),
            .crate => try self.write("%Crate([i64]){{value: [{d}], size: {d}}}", .{ self.below(9), self.below(9) }),
            .chest => try self.write("%Crate({{[i64], i64}}){{value: {{[{d}], {d}}}, size: {d}}}", .{ self.below(9), self.below(9), self.below(9) }),
            .cargo => if (self.random.boolean()) try self.write("Cargo.Nothing", .{}) else try self.write("Cargo.Load([{d}])", .{self.below(9)}),
            .boxed => try self.write("B.boxed(%Holder{{items: [{d}], count: {d}}})", .{ self.below(9), self.below(9) }),
            .source => try self.write("B.items([{d}])", .{self.below(9)}),
            .pocket => try self.write("%Pocket{{source: B.items([{d}]), count: {d}}}", .{ self.below(9), self.below(9) }),
            .closure => unreachable,
        }
    }

    fn arm(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        if (self.below(4) == 0) {
            try self.write("{{\n", .{});
            // Braces around an expression alone would make a tuple of it.
            try self.blockBody(kind, 5, 1);
            return self.write("    }}\n", .{});
        }
        try self.expression(kind, depth);
        try self.write("\n", .{});
    }

    /// What a `case` looks at. It does not begin with a parenthesis, which the
    /// language does not take there.
    fn scrutinee(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        const value = try self.expressionText(kind, depth);
        if (value[0] == '(') return self.leaf(kind);
        try self.write("{s}", .{value});
    }

    /// The first arm of a branch, and what kind of value the others make. One
    /// that is nil says for the whole branch that its value may be nil, also
    /// where the others give a list.
    fn firstArm(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!Kind {
        if (kind != .maybe or self.random.boolean()) {
            try self.arm(kind, depth);
            return kind;
        }
        try self.write("nil\n", .{});
        return if (self.random.boolean()) .list else .maybe;
    }

    /// A `case` over a value of any kind, often one that has a name already. The
    /// first arms fit some values, and the last one fits all that are left.
    fn taking(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        const count = self.names.items.len;
        const taken = while (true) {
            const taken = self.anyKind();
            switch (taken) {
                .closure => {},
                .holder, .crate, .chest, .pocket => if (self.takes_structs) break taken,
                else => break taken,
            }
        } else unreachable;
        try self.write("(case ", .{});
        const start = self.text.items.len;
        if (self.below(4) != 0 and self.pick(taken) != null)
            try self.write("{s}", .{self.pick(taken).?})
        else
            try self.scrutinee(taken, depth);
        const is_open = self.isOpen(self.text.items[start..]);
        try self.write(" {{\n", .{});
        var left = taken;
        var made = kind;
        const arms = if (canTell(taken)) self.below(3) else 0;
        for (0..arms) |index| {
            try self.write("    ", .{});
            try self.pattern(left, .some, .arm);
            self.markNames(count, is_open);
            if (self.below(5) == 0) {
                try self.write(" if ", .{});
                try self.expression(.number, 0);
                try self.write(" > ", .{});
                try self.expression(.number, 0);
            } else if (left == .maybe) left = .list;
            try self.write(" -> ", .{});
            if (index == 0) made = try self.firstArm(kind, depth) else try self.arm(made, depth);
            self.names.shrinkRetainingCapacity(count);
        }
        try self.write("    ", .{});
        try self.pattern(left, .all, .arm);
        self.markNames(count, is_open);
        try self.write(" -> ", .{});
        try self.arm(made, depth);
        self.names.shrinkRetainingCapacity(count);
        try self.write("  }})", .{});
    }

    /// A `case` whose arms all make a value of one kind.
    fn branch(self: *ProgramMaker, kind: Kind, depth: usize) OutOfMemory!void {
        const count = self.names.items.len;
        if (self.random.boolean()) return self.taking(kind, depth);
        try self.write("(case ", .{});
        const start = self.text.items.len;
        // The last forms take a tuple apart.
        switch (self.below(if (self.uses(.pair)) 6 else 4)) {
            0, 1 => {
                try self.expression(.number, 0);
                try self.write(" {{\n    1 -> ", .{});
                const others = try self.firstArm(kind, depth);
                if (self.random.boolean()) {
                    try self.write("    2 -> ", .{});
                    try self.arm(others, depth);
                }
                try self.write("    _ -> ", .{});
                try self.arm(others, depth);
            },
            2 => {
                try self.expression(.number, 0);
                const number = try self.newName(.number);
                try self.write(" {{\n    {s} if ", .{number});
                try self.expression(.number, depth);
                try self.write(" > {s} -> ", .{number});
                const others = try self.firstArm(kind, depth);
                self.names.shrinkRetainingCapacity(count);
                try self.write("    _ -> ", .{});
                try self.arm(others, depth);
            },
            3 => {
                try self.scrutinee(.list, depth);
                const is_open = self.isOpen(self.text.items[start..]);
                try self.write(" {{\n    [] -> ", .{});
                const others = try self.firstArm(kind, depth);
                try self.write("    [{s} | {s}] -> ", .{ try self.newName(.number), try self.newName(.list) });
                self.markNames(count, is_open);
                try self.arm(others, depth);
            },
            4 => {
                try self.write("{{", .{});
                try self.expression(.number, 0);
                try self.write(", ", .{});
                try self.expression(.list, depth);
                const is_open = self.isOpen(self.text.items[start..]);
                try self.write("}} {{\n    {{1, {s}}} -> ", .{try self.newName(.list)});
                self.markNames(count, is_open);
                const others = try self.firstArm(kind, depth);
                self.names.shrinkRetainingCapacity(count);
                try self.write("    {{{s}, _}} -> ", .{try self.newName(.number)});
                try self.arm(others, depth);
            },
            else => switch (self.anyKind()) {
                .pair => {
                    try self.scrutinee(.pair, depth);
                    const is_open = self.isOpen(self.text.items[start..]);
                    try self.write(" {{\n    {{{s}, {s}}} -> ", .{ try self.newName(.list), try self.newName(.number) });
                    self.markNames(count, is_open);
                    try self.arm(kind, depth);
                },
                .nest => {
                    try self.scrutinee(.nest, depth);
                    const is_open = self.isOpen(self.text.items[start..]);
                    try self.write(" {{\n    {{{{{s}, {s}}}, {s}}} -> ", .{ try self.newName(.list), try self.newName(.number), try self.newName(.rows) });
                    self.markNames(count, is_open);
                    try self.arm(kind, depth);
                },
                .maybe => {
                    try self.scrutinee(.maybe, depth);
                    const is_open = self.isOpen(self.text.items[start..]);
                    try self.write(" {{\n    nil -> ", .{});
                    const others = try self.firstArm(kind, depth);
                    try self.write("    {s} -> ", .{try self.newName(.list)});
                    self.markNames(count, is_open);
                    try self.arm(others, depth);
                },
                .cargo => {
                    try self.scrutinee(.cargo, depth);
                    try self.write(" {{\n    Cargo.Load({s}) -> ", .{try self.newName(.list)});
                    const others = try self.firstArm(kind, depth);
                    self.names.shrinkRetainingCapacity(count);
                    try self.write("    Cargo.Nothing -> ", .{});
                    try self.arm(others, depth);
                },
                else => {
                    try self.write("L.next(", .{});
                    try self.expression(.list, depth);
                    try self.write(") {{\n    {{:cont, {s}, {s}}} -> ", .{ try self.newName(.number), try self.newName(.list) });
                    const others = try self.firstArm(kind, depth);
                    self.names.shrinkRetainingCapacity(count);
                    try self.write("    {{:done, _, _}} -> ", .{});
                    try self.arm(others, depth);
                },
            },
        }
        self.names.shrinkRetainingCapacity(count);
        try self.write("  }})", .{});
    }
};

// ============================================================
// Tests
// ============================================================

const compiler = @import("compiler.zig");
const diagnostics = @import("diagnostics.zig");

test "ownership machine: it names each kind of mistake and the instructions that have to do with it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Call = struct {
        fn of(dest: ir.LocalId, name: []const u8, args: []const ir.LocalId) ir.Instruction {
            return .{ .call_builtin = .{ .dest = dest, .name = name, .args = args, .arg_modes = &.{} } };
        }
    };
    const make: [2]ir.Instruction = .{
        .{ .const_int = .{ .dest = 0, .value = 7 } },
        .{ .list_init = .{ .dest = 1, .elements = &.{0} } },
    };
    const release: ir.Instruction = .{ .release = .{ .value = 1 } };
    const retain: ir.Instruction = .{ .retain = .{ .value = 1 } };
    const second_name: ir.Instruction = .{ .borrow_value = .{ .dest = 2, .source = 1 } };
    const push: ir.Instruction = Call.of(3, "List.push", &.{ 1, 0 });
    const push_in_place: ir.Instruction = Call.of(3, "List.push_owned_unchecked", &.{ 1, 0 });
    const push_again: ir.Instruction = Call.of(4, "List.push", &.{ 1, 0 });
    const length: ir.Instruction = Call.of(5, "List.length", &.{1});
    const length_of_second_name: ir.Instruction = Call.of(5, "List.length", &.{2});
    const release_pushed: ir.Instruction = .{ .release = .{ .value = 3 } };
    for ([_]struct { instructions: []const ir.Instruction, fault: []const u8 }{
        .{ .instructions = &(make ++ .{ length, release }), .fault = "" },
        .{ .instructions = &(make ++ .{ retain, push, length, release, release_pushed }), .fault = "" },
        .{ .instructions = &(make ++ .{ push_in_place, release_pushed }), .fault = "" },
        .{ .instructions = &make, .fault = "what list_init %1 in run made still has 1 references at the end" },
        .{ .instructions = &(make ++ .{ release, release }), .fault = "release %1 in run releases what list_init %1 in run made after its last reference is gone" },
        .{ .instructions = &(make ++ .{ release, retain }), .fault = "retain %1 in run retains what list_init %1 in run made after its last reference is gone" },
        .{ .instructions = &(make ++ .{ release, length }), .fault = "List.length %5 in run reads what list_init %1 in run made after its last reference is gone" },
        .{ .instructions = &(make ++ .{ second_name, push, length_of_second_name }), .fault = "List.length %5 in run reads what list_init %1 in run made, which had 1 items under this name and now has 2" },
        .{ .instructions = &(make ++ .{ push, release_pushed, push_again }), .fault = "List.push %4 in run reads what list_init %1 in run made after its last reference is gone" },
        .{ .instructions = &(make ++ .{ retain, push_in_place }), .fault = "List.push_owned_unchecked %3 in run changes in place what list_init %1 in run made, which has 2 references" },
    }) |expected| {
        const program = ir.Program{ .functions = &.{.{
            .id = 0,
            .name = "run",
            .scope_id = 0,
            .arity = 0,
            .params = &.{},
            .return_type = .void,
            .body = &.{.{ .label = 0, .instructions = expected.instructions }},
            .is_closure = false,
            .captures = &.{},
        }}, .type_defs = &.{}, .entry = null };
        var machine = Machine{ .arena = arena, .program = &program };
        if (machine.run("run", &.{})) |_| {
            try std.testing.expectEqualStrings(expected.fault, "");
        } else |err| {
            try std.testing.expectEqual(error.Fault, err);
            try std.testing.expectEqualStrings(expected.fault, machine.fault);
        }
    }
}

/// Compiles programs with the passes that every program goes through.
fn compilePrograms(arena: std.mem.Allocator, programs: []const ProgramMaker.Unit, options: compiler.CompileOptions) !ir.Program {
    const units = try std.mem.concat(arena, ProgramMaker.Unit, &.{ &ProgramMaker.library, programs });
    const source_units = try arena.alloc(compiler.SourceUnit, units.len);
    const struct_order = try arena.alloc([]const u8, units.len);
    for (units, source_units, struct_order) |unit, *source_unit, *name| {
        source_unit.* = .{ .file_path = unit.name, .source = unit.source };
        name.* = unit.name;
    }
    var with_order = options;
    with_order.show_progress = false;
    with_order.struct_order = struct_order;
    var context = try compiler.collectAllFromUnits(arena, source_units, with_order);
    // The struct of a closure is there only now.
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    try compiler.appendStructCompileOrderNames(arena, &names, struct_order, context.struct_programs);
    const result = try compiler.compileStructByStruct(arena, &context, names.items, with_order);
    return result.ir_program;
}

const Settings = struct {
    kinds: []const ProgramMaker.Kind = std.enums.values(ProgramMaker.Kind),
    model: elision.ReclamationModel = .refcounted,
    mode: compiler.FrontendOptimizeMode = .debug,
};

/// Compiles `programs` together, runs each of them with some numbers and returns
/// how many went wrong. It prints those, with what was wrong.
fn countFailures(arena: std.mem.Allocator, programs: []const ProgramMaker.Unit, settings: Settings) !usize {
    const compiled = compilePrograms(arena, programs, .{
        .declared_caps = elision.canonicalCaps(settings.model),
        .frontend_optimize_mode = settings.mode,
    }) catch |err| {
        if (programs.len == 1) {
            std.debug.print("{s}does not compile: {t}\n\n", .{ programs[0].source, err });
            return 1;
        }
        // One by one, and with the compiler's message this time.
        diagnostics.setStderrEnabled(true);
        defer diagnostics.setStderrEnabled(false);
        var failed: usize = 0;
        for (programs) |program| failed += try countFailures(arena, &.{program}, settings);
        return if (failed == 0) err else failed;
    };
    var failed: usize = 0;
    for (programs) |program| {
        const run = try std.fmt.allocPrint(arena, "{s}__run__1", .{program.name});
        for (1..4) |argument| {
            var machine = Machine{
                .arena = arena,
                .program = &compiled,
                .sharing = if (settings.model == .individual_no_refcount) .copied else .counted,
            };
            _ = machine.run(run, &.{.{ .int = @intCast(argument) }}) catch |err| {
                failed += 1;
                std.debug.print("{s}run({d}), {t}: {s}\n\n", .{ program.source, argument, err, machine.fault });
                break;
            };
        }
    }
    return failed;
}

/// Runs a fixed set of random programs. A change in the passes deserves more of
/// them, as many as `ZAP_OWNERSHIP_PROGRAMS` says. With `ZAP_OWNERSHIP_PROGRAM`
/// it runs the program in that file instead: a struct `Case` whose function
/// `run` takes a number and returns one (`ZAP_DUMP_IR_FN` prints what became of
/// a function).
fn checkPrograms(settings: Settings) !void {
    if (std.c.getenv("ZAP_OWNERSHIP_PROGRAM")) |path| {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, std.mem.span(path), arena, .unlimited);
        diagnostics.setStderrEnabled(true);
        defer diagnostics.setStderrEnabled(false);
        return std.testing.expectEqual(@as(usize, 0), try countFailures(arena, &.{.{ .name = "Case", .source = source }}, settings));
    }
    const count = if (std.c.getenv("ZAP_OWNERSHIP_PROGRAMS")) |text| try std.fmt.parseInt(usize, std.mem.span(text), 10) else 60;
    var failed: usize = 0;
    var first: usize = 0;
    while (first < count) : (first += 10) {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var programs: [10]ProgramMaker.Unit = undefined;
        for (&programs, first..) |*program, number| {
            var random_state = std.Random.DefaultPrng.init(number);
            var maker = ProgramMaker{
                .arena = arena,
                .random = random_state.random(),
                .name = try std.fmt.allocPrint(arena, "Case{d}", .{number}),
                .kinds = settings.kinds,
                .takes_structs = settings.mode == .debug,
            };
            program.* = try maker.make();
        }
        failed += try countFailures(arena, &programs, settings);
    }
    try std.testing.expectEqual(@as(usize, 0), failed);
}

/// Programs that went wrong once and that the random ones hit too rarely.
const known_programs = [_]ProgramMaker.Unit{
    .{ .name = "ArmHandsParameterOn", .source =
    \\pub struct ArmHandsParameterOn {
    \\  pub fn pruned(history :: [i64], from :: i64, times :: i64, kept :: [i64]) -> [i64] {
    \\    case times > 0 {
    \\      true -> {
    \\        next = case L.first(history) >= from {
    \\          true -> L.push(kept, times)
    \\          false -> kept
    \\        }
    \\        ArmHandsParameterOn.pruned(history, from, times - 1, next)
    \\      }
    \\      false -> kept
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    pruned = ArmHandsParameterOn.pruned([seed, 3], 2, L.length([seed]) + 1, [0])
    \\    L.length(L.push(pruned, seed))
    \\  }
    \\}
    },
    .{ .name = "FieldOfGenericResult", .source =
    \\pub struct FieldOfGenericResult {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    holder = G.same(%Holder{items: [seed], count: 3})
    \\    _pair = {holder.items, 2}
    \\    L.length(holder.items) + holder.count
    \\  }
    \\}
    },
    .{ .name = "MethodOfAGenericResult", .source =
    \\pub struct MethodOfAGenericResult {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    one = B.items([seed, 2])
    \\    left = case Source.next(G.same(one)) {
    \\      {:cont, item, rest} -> item + Source.stop(rest)
    \\      {:done, _, rest} -> Source.stop(rest)
    \\    }
    \\    left * 10 + S.source(one)
    \\  }
    \\}
    },
    .{ .name = "NameInAnArmOfTwoWays", .source =
    \\pub struct NameInAnArmOfTwoWays {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    rows = case Cargo.Load([seed]) {
    \\      Cargo.Load(items) if seed > 9 -> [items]
    \\      Cargo.Nothing if seed > 4 -> [[1], [2]]
    \\      _ -> case P.kept([seed, 8]) {
    \\        kept -> [[6]]
    \\      }
    \\    }
    \\    R.length(rows)
    \\  }
    \\}
    },
    .{ .name = "SharedAfterPattern", .source =
    \\pub struct SharedAfterPattern {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    maybe = P.kept([seed, 2])
    \\    first = case maybe {
    \\      nil -> 0
    \\      items -> L.length(items)
    \\    }
    \\    first + S.maybe(maybe)
    \\  }
    \\}
    },
    .{ .name = "BranchAsArgument", .source =
    \\pub struct BranchAsArgument {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    M.size(M.put((case {[seed], 2} {
    \\      {_items, count} -> G.same(M.put(%{1 => 0}, 3, count))
    \\    }), 1, 5))
    \\  }
    \\}
    },
    .{ .name = "PayloadBesideGenericResult", .source =
    \\pub struct PayloadBesideGenericResult {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    other = G.both([seed], seed)
    \\    pair = case Cargo.Load([0, 7]) {
    \\      Cargo.Load(items) -> {items, 5}
    \\      Cargo.Nothing -> other
    \\    }
    \\    {items, count} = pair
    \\    L.length(items) + count
    \\  }
    \\}
    },
    .{ .name = "UnionReadTwice", .source =
    \\pub struct UnionReadTwice {
    \\  pub fn emptied(cargo :: Cargo) -> Cargo {
    \\    case cargo {
    \\      Cargo.Load(_items) -> Cargo.Nothing
    \\      Cargo.Nothing -> cargo
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    cargo = Cargo.Load([seed, 2])
    \\    other = UnionReadTwice.emptied(cargo)
    \\    first = case cargo {
    \\      Cargo.Load(items) -> L.length(L.push(items, 9))
    \\      Cargo.Nothing -> 0
    \\    }
    \\    second = case cargo {
    \\      Cargo.Load(items) -> L.length(L.push(items, 8))
    \\      Cargo.Nothing -> 0
    \\    }
    \\    third = case other {
    \\      Cargo.Load(items) -> L.length(items)
    \\      _ -> 5
    \\    }
    \\    first * 100 + second * 10 + third
    \\  }
    \\}
    },
    .{ .name = "TupleOrNil", .source =
    \\pub struct TupleOrNil {
    \\  pub fn pair(seed :: i64) -> {[i64], i64} | nil {
    \\    case seed {
    \\      2 -> nil
    \\      _ -> {[seed, 2, 3], seed}
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    maybe = TupleOrNil.pair(seed)
    \\    first = case maybe {
    \\      nil -> 0
    \\      {items, _} -> L.length(L.push(items, 9))
    \\    }
    \\    second = case maybe {
    \\      nil -> 0
    \\      {items, count} -> L.length(L.push(items, 8)) + count
    \\    }
    \\    first * 10 + second
    \\  }
    \\}
    },
    .{ .name = "ClausesTakeAStructApart", .source =
    \\pub struct ClausesTakeAStructApart {
    \\  pub fn first(%Holder{items: items, count: 3} :: Holder) -> [i64] {
    \\    items
    \\  }
    \\
    \\  pub fn first(%Holder{items: _, count: count} :: Holder) -> [i64] {
    \\    [count]
    \\  }
    \\
    \\  pub fn second(%Holder{items: _, count: 3} :: Holder) -> i64 {
    \\    1
    \\  }
    \\
    \\  pub fn second(%Holder{items: items, count: count} :: Holder) -> i64 {
    \\    L.length(items) + count
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    holder = %Holder{items: [seed, 2], count: seed + 1}
    \\    first = ClausesTakeAStructApart.first(holder)
    \\    second = ClausesTakeAStructApart.second(holder)
    \\    L.length(first) * 100 + second * 10 + L.length(holder.items)
    \\  }
    \\}
    },
    .{ .name = "BoxLendsItsArgument", .source =
    \\pub struct BoxLendsItsArgument {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    box = B.boxed(%Holder{items: [seed], count: 3})
    \\    items = [seed]
    \\    first = Growing.grown(box, items)
    \\    second = Growing.grown(box, items)
    \\    third = Growing.grown(%Holder{items: [seed], count: 2}, [seed])
    \\    L.length(first) * 1000 + L.length(second) * 100 + L.length(third) * 10 + L.length(items)
    \\  }
    \\}
    },
    .{ .name = "ClosureLeavesItsArm", .source =
    \\pub struct ClosureLeavesItsArm {
    \\  pub fn apply(callback :: fn(i64) -> i64, times :: i64) -> i64 {
    \\    case times {
    \\      0 -> 0
    \\      _ -> callback(times) + ClosureLeavesItsArm.apply(callback, times - 1)
    \\    }
    \\  }
    \\
    \\  pub fn over_box(seed :: i64) -> i64 {
    \\    reader = case {seed, 5} {
    \\      {first, second} -> {
    \\        box = B.boxed(%Holder{items: [first, second], count: 3})
    \\        fn(number :: i64) -> i64 { number + Growing.amount(box) }
    \\      }
    \\    }
    \\    ClosureLeavesItsArm.apply(reader, 2)
    \\  }
    \\
    \\  pub fn over_list(seed :: i64) -> i64 {
    \\    reader = case {seed, 5} {
    \\      {first, second} -> {
    \\        items = [first, second]
    \\        fn(number :: i64) -> i64 { number + L.length(items) }
    \\      }
    \\    }
    \\    ClosureLeavesItsArm.apply(reader, 2)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    ClosureLeavesItsArm.over_box(seed) * 10 + ClosureLeavesItsArm.over_list(seed)
    \\  }
    \\}
    },
    .{ .name = "BoxAsAccumulator", .source =
    \\pub struct BoxAsAccumulator {
    \\  pub fn reduce(items :: [i64], start :: total, callback :: fn(total, i64) -> total) -> total {
    \\    case items {
    \\      [] -> start
    \\      [first | rest] -> BoxAsAccumulator.reduce(rest, callback(start, first), callback)
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    step = fn(state :: Source(i64), _number :: i64) -> Source(i64) { B.through(state) }
    \\    made = BoxAsAccumulator.reduce([1, 2], B.items([seed, 2]), step)
    \\    named = B.items([seed, 3])
    \\    again = BoxAsAccumulator.reduce([4], named, step)
    \\    S.source(made) + S.source(again) * 10 + S.source(named) * 100
    \\  }
    \\}
    },
    .{ .name = "BoxInABox", .source =
    \\pub struct BoxInABox {
    \\  pub fn sum(source :: unique Source(i64), total :: i64) -> i64 {
    \\    case Source.next(source) {
    \\      {:done, _, rest} -> total + Source.stop(rest)
    \\      {:cont, item, rest} -> BoxInABox.sum(rest, total + item)
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    BoxInABox.sum(%Through{source: %Items{list: [seed, 2, 3]}}, 0)
    \\  }
    \\}
    },
    .{ .name = "BoxFromATuple", .source =
    \\pub struct BoxFromATuple {
    \\  pub fn boxed(items :: [i64]) -> Source(i64) {
    \\    %Through{source: %Items{list: items}}
    \\  }
    \\
    \\  pub fn first(source :: unique Source(i64)) -> i64 {
    \\    case Source.next(source) {
    \\      {:done, _, rest} -> Source.stop(rest)
    \\      {:cont, item, rest} -> item * 10 + Source.stop(rest)
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    source = BoxFromATuple.boxed([seed, 2, 3])
    \\    pair = {source, 4}
    \\    left = case pair { {again, count} -> BoxFromATuple.first(again) + count }
    \\    right = case pair { {again, count} -> BoxFromATuple.first(again) + count }
    \\    left * 1000 + right
    \\  }
    \\}
    },
    .{ .name = "BoxComesBack", .source =
    \\pub struct BoxComesBack {
    \\  pub fn same(source :: Source(i64)) -> Source(i64) {
    \\    source
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    source = B.items([seed, 2, 3])
    \\    other = BoxComesBack.same(source)
    \\    first = case Source.next(other) {
    \\      {:done, _, rest} -> Source.stop(rest)
    \\      {:cont, item, rest} -> item * 10 + Source.stop(rest)
    \\    }
    \\    first * 100 + Source.stop(source)
    \\  }
    \\}
    },
    .{ .name = "BoxFromAListAndAStruct", .source =
    \\pub struct BoxFromAListAndAStruct {
    \\  pub fn once(source :: unique Source(i64)) -> i64 {
    \\    case Source.next(source) {
    \\      {:done, _, rest} -> Source.stop(rest)
    \\      {:cont, item, rest} -> item * 10 + Source.stop(rest)
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    source = B.items([seed, 2, 3])
    \\    pocket = %Pocket{source: source, count: 1}
    \\    left = BoxFromAListAndAStruct.once(pocket.source)
    \\    right = BoxFromAListAndAStruct.once(pocket.source)
    \\    sources = [source, B.items([seed])]
    \\    third = case sources {
    \\      [head | _] -> BoxFromAListAndAStruct.once(head)
    \\      [] -> 0
    \\    }
    \\    left * 10000 + right * 100 + third + Source.stop(source)
    \\  }
    \\}
    },
    .{ .name = "BoxInALoop", .source =
    \\pub struct BoxInALoop {
    \\  pub fn walk(source :: unique Source(i64), times :: i64, sum :: i64) -> i64 {
    \\    case times {
    \\      0 -> sum + Source.stop(source)
    \\      _ -> case Source.next(source) {
    \\        {:done, _, rest} -> BoxInALoop.walk(rest, times - 1, sum)
    \\        {:cont, item, rest} -> BoxInALoop.walk(rest, times - 1, sum + item)
    \\      }
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    source = B.through(B.items([seed, 2, 3]))
    \\    first = BoxInALoop.walk(source, 2, 0)
    \\    second = BoxInALoop.walk(source, 1, 0)
    \\    first * 100 + second * 10 + Source.stop(source)
    \\  }
    \\}
    },
    .{ .name = "BoxFromABranch", .source =
    \\pub struct BoxFromABranch {
    \\  pub fn picked(seed :: i64, first :: Source(i64)) -> i64 {
    \\    fresh = case seed {
    \\      1 -> B.items([seed])
    \\      _ -> B.items([seed, 2])
    \\    }
    \\    named = case seed {
    \\      1 -> first
    \\      _ -> B.items([seed, 2])
    \\    }
    \\    around = B.through(case seed {
    \\      1 -> B.items([4])
    \\      _ -> B.items([5, 6])
    \\    })
    \\    S.source(fresh) * 100 + S.source(named) * 10 + S.source(around)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    first = B.items([seed, 7])
    \\    BoxFromABranch.picked(seed, first) * 100 + S.source(first)
    \\  }
    \\}
    },
    .{ .name = "BoxFromAField", .source =
    \\pub struct BoxFromAField {
    \\  pub fn inner(pocket :: Pocket) -> Source(i64) {
    \\    pocket.source
    \\  }
    \\
    \\  pub fn pocket(seed :: i64) -> Pocket {
    \\    %Pocket{source: B.items([seed, 2]), count: 3}
    \\  }
    \\
    \\  pub fn chosen(pocket :: Pocket, seed :: i64) -> Source(i64) {
    \\    case seed {
    \\      1 -> pocket.source
    \\      _ -> B.items([seed])
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    pocket = BoxFromAField.pocket(seed)
    \\    left = S.source(BoxFromAField.inner(pocket))
    \\    right = S.source(BoxFromAField.chosen(pocket, seed))
    \\    taken = BoxFromAField.pocket(seed + 1).source
    \\    pair = {pocket.source, 1}
    \\    third = case pair { {again, count} -> S.source(again) + count }
    \\    named = pocket.source
    \\    left * 1000 + right * 100 + third * 10 + S.source(taken) + S.source(named) + S.source(pocket.source)
    \\  }
    \\}
    },
    .{ .name = "BoxFromAPattern", .source =
    \\pub struct BoxFromAPattern {
    \\  pub fn head(%Pocket{source: source, count: count} :: Pocket) -> i64 {
    \\    S.source(source) + count
    \\  }
    \\
    \\  pub fn clause(%Pocket{source: source, count: 3} :: Pocket) -> Source(i64) {
    \\    source
    \\  }
    \\
    \\  pub fn clause(%Pocket{source: _, count: count} :: Pocket) -> Source(i64) {
    \\    B.items([count])
    \\  }
    \\
    \\  pub fn arm(pocket :: Pocket) -> Source(i64) {
    \\    case pocket {
    \\      %Pocket{source: source, count: 3} -> source
    \\      %Pocket{source: source, count: count} -> B.items([S.source(source), count])
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    pocket = %Pocket{source: B.items([seed, 2]), count: seed + 1}
    \\    first = BoxFromAPattern.head(pocket)
    \\    second = S.source(BoxFromAPattern.clause(pocket))
    \\    third = S.source(BoxFromAPattern.arm(pocket))
    \\    first * 1000 + second * 100 + third * 10 + S.source(pocket.source)
    \\  }
    \\}
    },
    .{ .name = "ClosureFromAField", .source =
    \\pub struct ClosureFromAField {
    \\  callback :: fn(i64) -> i64
    \\  count :: i64
    \\
    \\  pub fn adder(items :: [i64]) -> fn(i64) -> i64 {
    \\    fn(number :: i64) -> i64 { number + L.length(items) }
    \\  }
    \\
    \\  pub fn copied(value :: ClosureFromAField, number :: i64) -> i64 {
    \\    copy = %ClosureFromAField{callback: value.callback, count: 4}
    \\    copy.callback(number)
    \\  }
    \\
    \\  pub fn listed(value :: ClosureFromAField, number :: i64) -> i64 {
    \\    _callbacks = [value.callback, ClosureFromAField.adder([number])]
    \\    value.callback(number)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    value = %ClosureFromAField{callback: ClosureFromAField.adder([seed, 2]), count: 3}
    \\    first = ClosureFromAField.copied(value, 1)
    \\    second = ClosureFromAField.listed(value, 2)
    \\    named = value.callback
    \\    first * 100 + second * 10 + value.callback(3) + named(4)
    \\  }
    \\}
    },
    .{ .name = "BoxAsArgument", .source =
    \\pub struct BoxAsArgument {
    \\  pub fn told(first :: Growing, second :: Source(i64)) -> i64 {
    \\    Growing.amount(first) * 10 + S.source(second)
    \\  }
    \\
    \\  pub fn handed_on(holder :: Holder, items :: Items) -> i64 {
    \\    BoxAsArgument.told(holder, items)
    \\  }
    \\
    \\  pub fn lent(value :: borrowed Growing) -> i64 {
    \\    Growing.amount(value)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    holder = %Holder{items: [seed, 2], count: 1}
    \\    items = %Items{list: [seed]}
    \\    first = BoxAsArgument.told(holder, items)
    \\    second = BoxAsArgument.handed_on(holder, items)
    \\    third = S.boxed(holder) + S.boxed(holder) + BoxAsArgument.lent(holder)
    \\    first * 10000 + second * 100 + third * 10 + L.length(holder.items) + L.length(items.list)
    \\  }
    \\}
    },
    .{ .name = "NilAsArgument", .source =
    \\pub struct NilAsArgument {
    \\  pub fn longer(items :: unique [i64] | nil, count :: i64) -> [i64] | nil {
    \\    case items {
    \\      nil -> P.kept([count])
    \\      there -> P.kept(L.push(there, count))
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    nothing = nil
    \\    first = NilAsArgument.longer(nil, seed)
    \\    second = NilAsArgument.longer(first, 2)
    \\    third = NilAsArgument.longer(nothing, 3)
    \\    S.maybe(first) * 100 + S.maybe(second) * 10 + S.maybe(third)
    \\  }
    \\}
    },
    .{ .name = "LocalFunctionTakesOver", .source =
    \\pub struct LocalFunctionTakesOver {
    \\  pub fn over(captured :: [i64], first :: i64) -> [i64] {
    \\    fn grow(more :: [i64]) -> [i64] {
    \\      L.push(more, L.first(captured))
    \\    }
    \\
    \\    items = [first, 7]
    \\    grow(items)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    captured = [1, 2, 3]
    \\    one = LocalFunctionTakesOver.over(captured, seed)
    \\    L.length(one) * 10 + L.length(captured)
    \\  }
    \\}
    },
    .{ .name = "LocalLoop", .source =
    \\pub struct LocalLoop {
    \\  pub fn over(captured :: [i64], other :: %{i64 => i64}, first :: i64) -> i64 {
    \\    fn walk(items :: [i64], times :: i64) -> i64 {
    \\      case times {
    \\        0 -> L.length(items) + M.size(other)
    \\        1 -> walk(captured, 0)
    \\        _ -> walk(L.push(items, first), times - 1)
    \\      }
    \\    }
    \\
    \\    items = [first]
    \\    walk(items, 3) * 10 + L.length(items) + L.length(captured)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    captured = [1, 2, 3]
    \\    LocalLoop.over(captured, %{1 => seed}, seed) * 10 + L.length(captured)
    \\  }
    \\}
    },
    .{ .name = "FilledWithOneList", .source =
    \\pub struct FilledWithOneList {
    \\  pub fn run(seed :: i64) -> i64 {
    \\    row = [seed, 2]
    \\    rows = R.filled(3, row)
    \\    one = R.filled(1, [seed])
    \\    none = R.filled(0, [seed])
    \\    R.length(rows) * 1000 + L.length(R.first(rows)) * 100 + L.length(row) * 10 + R.length(one) + R.length(none)
    \\  }
    \\}
    },
    .{ .name = "AccumulatorUsedAgain", .source =
    \\pub struct AccumulatorUsedAgain {
    \\  pub fn grow(held :: %{i64 => i64}, times :: i64) -> %{i64 => i64} {
    \\    case times {
    \\      0 -> held
    \\      _ -> AccumulatorUsedAgain.grow(M.put(held, times, 1), times - 1)
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    first = %{9 => seed}
    \\    second = AccumulatorUsedAgain.grow(first, 2)
    \\    M.size(first) * 10 + M.size(second)
    \\  }
    \\}
    },
    .{ .name = "SlotsTradePlaces", .source =
    \\pub struct SlotsTradePlaces {
    \\  pub fn turn(left :: [i64], right :: [i64], times :: i64) -> i64 {
    \\    case times {
    \\      0 -> L.length(left) * 10 + L.length(right)
    \\      _ -> SlotsTradePlaces.turn(right, L.push(left, times), times - 1)
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    first = [seed]
    \\    second = [seed, 2]
    \\    SlotsTradePlaces.turn(first, second, 3) * 100 + L.length(first) * 10 + L.length(second)
    \\  }
    \\}
    },
    .{ .name = "OneArmPassesItOn", .source =
    \\pub struct OneArmPassesItOn {
    \\  pub fn walk(items :: [i64], other :: [i64], times :: i64) -> i64 {
    \\    case times {
    \\      0 -> L.length(items)
    \\      1 -> OneArmPassesItOn.walk(other, other, 0)
    \\      2 -> OneArmPassesItOn.walk(items, other, 1)
    \\      _ -> OneArmPassesItOn.walk(L.push(items, times), other, times - 1)
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    first = [seed]
    \\    second = [seed, 2]
    \\    OneArmPassesItOn.walk(first, second, 4) * 100 + L.length(first) * 10 + L.length(second)
    \\  }
    \\}
    },
    .{ .name = "LoopAsAValue", .source =
    \\pub struct LoopAsAValue {
    \\  pub fn grow(held :: [i64]) -> [i64] {
    \\    case L.length(held) {
    \\      4 -> held
    \\      _ -> LoopAsAValue.grow(L.push(held, 1))
    \\    }
    \\  }
    \\
    \\  pub fn both(callback :: fn([i64]) -> [i64], items :: [i64]) -> i64 {
    \\    L.length(callback(items)) * 10 + L.length(items)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    items = [seed]
    \\    first = LoopAsAValue.both(&LoopAsAValue.grow/1, items)
    \\    first * 10 + L.length(LoopAsAValue.grow(items)) + L.length(items)
    \\  }
    \\}
    },
    .{ .name = "HeadTakesAGenericStructApart", .source =
    \\pub struct HeadTakesAGenericStructApart {
    \\  pub fn opened(%Crate{value: value} :: Crate(anything)) -> anything {
    \\    value
    \\  }
    \\
    \\  pub fn longer(%Crate{value: value, size: size} :: Crate([i64])) -> [i64] {
    \\    L.push(value, size)
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    crate = %Crate([i64]){value: [seed, 2], size: 3}
    \\    first = HeadTakesAGenericStructApart.opened(crate)
    \\    second = HeadTakesAGenericStructApart.longer(crate)
    \\    L.length(first) * 100 + L.length(second) * 10 + L.length(crate.value)
    \\  }
    \\}
    },
    .{ .name = "ListOfAnExactLength", .source =
    \\pub struct ListOfAnExactLength {
    \\  pub fn pairs(values :: [{[i64], i64}]) -> i64 {
    \\    case values {
    \\      [{items, count}] -> L.length(items) + count
    \\      [{items, count}, {more, _}] -> L.length(L.append(items, more)) + count
    \\      _ -> 0
    \\    }
    \\  }
    \\
    \\  pub fn rows(values :: [[i64]]) -> i64 {
    \\    case values {
    \\      [first, second] -> L.length(L.append(first, second))
    \\      _ -> 0
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    pairs = [{[seed, 2], 1}, {[3], 2}]
    \\    rows = [[seed], [2, 3]]
    \\    first = ListOfAnExactLength.pairs(pairs) + ListOfAnExactLength.pairs([{[seed], 4}])
    \\    first * 100 + ListOfAnExactLength.rows(rows) * 10 + T.length(pairs) + R.length(rows)
    \\  }
    \\}
    },
    .{ .name = "SecondNameInAnArm", .source =
    \\pub struct SecondNameInAnArm {
    \\  pub fn list(first :: i64) -> i64 {
    \\    items = [first, 2]
    \\    case items {
    \\      same -> {
    \\        longer = L.push(items, 7)
    \\        L.length(same) * 10 + L.length(longer)
    \\      }
    \\    }
    \\  }
    \\
    \\  pub fn made_there(first :: i64) -> i64 {
    \\    case [first, 2] {
    \\      [] -> 0
    \\      items -> {
    \\        pair = {items, first}
    \\        L.length(items) * 10 + S.pair(pair)
    \\      }
    \\    }
    \\  }
    \\
    \\  pub fn map(first :: i64) -> i64 {
    \\    counts = %{1 => first}
    \\    case counts {
    \\      same -> {
    \\        more = M.put(counts, 2, 5)
    \\        M.size(same) * 10 + M.size(more)
    \\      }
    \\    }
    \\  }
    \\
    \\  pub fn run(seed :: i64) -> i64 {
    \\    SecondNameInAnArm.list(seed) * 10000 + SecondNameInAnArm.made_there(seed) * 100 + SecondNameInAnArm.map(seed)
    \\  }
    \\}
    },
};

test "ownership machine: a slot of a loop belongs to whoever can give its value back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const compiled = try compilePrograms(arena_state.allocator(), &.{.{ .name = "Slots", .source =
        \\pub struct Slots {
        \\  count :: i64
        \\
        \\  pub fn passed_on(items :: [i64], times :: i64) -> i64 {
        \\    case times {
        \\      0 -> L.length(items)
        \\      _ -> Slots.passed_on(items, times - 1)
        \\    }
        \\  }
        \\
        \\  pub fn filled(items :: [i64], other :: [i64], times :: i64) -> i64 {
        \\    case times {
        \\      0 -> L.length(items) + L.length(other)
        \\      _ -> Slots.filled(L.push(items, times), other, times - 1)
        \\    }
        \\  }
        \\
        \\  pub fn declared(items :: borrowed [i64], times :: i64) -> i64 {
        \\    case times {
        \\      0 -> L.length(items)
        \\      _ -> Slots.declared(L.push(items, times), times - 1)
        \\    }
        \\  }
        \\
        \\  pub fn boxed(count :: i64) -> Growing {
        \\    %Slots{count: count}
        \\  }
        \\
        \\  pub fn twice(callback :: fn([i64]) -> i64) -> i64 {
        \\    callback([1]) + callback([1, 2])
        \\  }
        \\
        \\  pub fn over(captured :: [i64]) -> i64 {
        \\    fn measure(items :: [i64]) -> i64 {
        \\      case L.length(items) {
        \\        3 -> 3
        \\        _ -> measure(captured)
        \\      }
        \\    }
        \\
        \\    Slots.twice(measure)
        \\  }
        \\
        \\  pub fn run(seed :: i64) -> i64 {
        \\    first = [seed]
        \\    second = [seed, 2]
        \\    sum = Slots.passed_on(first, 2) + Slots.filled(first, second, 2) + Slots.declared(first, 2)
        \\    more = Growing.grown(Slots.boxed(3), first)
        \\    sum + L.length(more) + L.length(first) + L.length(second) + Slots.over([seed, 2, 3])
        \\  }
        \\}
        \\
        \\pub impl Growing for Slots {
        \\  pub fn amount(value :: Slots) -> i64 {
        \\    value.count
        \\  }
        \\
        \\  pub fn grown(value :: Slots, items :: [i64]) -> [i64] {
        \\    case L.length(items) {
        \\      4 -> items
        \\      _ -> Growing.grown(value, L.push(items, value.count))
        \\    }
        \\  }
        \\}
    }}, .{});
    var machine = Machine{ .arena = arena_state.allocator(), .program = &compiled };
    for ([_]struct { function: []const u8, conventions: []const ir.ParamConvention }{
        // It gets nothing but what its caller has.
        .{ .function = "Slots__passed__on__2", .conventions = &.{ .borrowed, .trivial } },
        .{ .function = "Slots__filled__3", .conventions = &.{ .owned, .borrowed, .trivial } },
        // These callers cannot hand anything over.
        .{ .function = "Slots__declared__2", .conventions = &.{ .adopted, .trivial } },
        .{ .function = "Slots__grown__2", .conventions = &.{ .trivial, .adopted } },
        // The closure has what it captured as long as somebody can call it.
        .{ .function = "Slots__measure__local", .conventions = &.{.borrowed} },
    }) |expected| {
        const function = for (compiled.functions) |*function| {
            if (std.mem.startsWith(u8, function.name, expected.function)) break function;
        } else return error.MissingFunction;
        try std.testing.expectEqualSlices(ir.ParamConvention, expected.conventions, function.param_conventions);
        // A tail call of the backend has no place for the first reference.
        if (std.mem.indexOfScalar(ir.ParamConvention, expected.conventions, .adopted) != null) try std.testing.expect(function.loopify);
    }
    const sum = machine.run("Slots__run__1", &.{.{ .int = 7 }}) catch |err| {
        std.debug.print("{s}\n", .{machine.fault});
        return err;
    };
    try std.testing.expectEqual(1 + 5 + 3 + 4 + 1 + 2 + 6, sum.int);
}

test "ownership machine: a loop changes a list in place that is in its state" {
    // Each function has its state in one value, takes a list or a map out of it
    // and starts the next round with a new state. Nobody else has the list, so
    // that no round copies it.
    const program: ProgramMaker.Unit = .{ .name = "States", .source =
        \\pub struct States {
        \\  pub fn assigned(state :: {[i64], i64}) -> i64 {
        \\    {items, count} = state
        \\    case count {
        \\      0 -> L.length(items)
        \\      _ -> States.assigned({L.push(items, count), count - 1})
        \\    }
        \\  }
        \\
        \\  pub fn headed({items, count} :: {[i64], i64}) -> i64 {
        \\    case count {
        \\      0 -> L.length(items)
        \\      _ -> States.headed({L.push(items, count), count - 1})
        \\    }
        \\  }
        \\
        \\  pub fn in_arms(state :: {[i64], i64}) -> i64 {
        \\    case state {
        \\      {items, 0} -> L.length(items)
        \\      {items, count} -> States.in_arms({L.push(items, count), count - 1})
        \\    }
        \\  }
        \\
        \\  pub fn with_a_map(state :: {%{i64 => i64}, i64}) -> i64 {
        \\    {counts, count} = state
        \\    case count {
        \\      0 -> M.size(counts)
        \\      _ -> States.with_a_map({M.put(counts, count, 1), count - 1})
        \\    }
        \\  }
        \\
        \\  pub fn in_a_union(cargo :: Cargo, count :: i64) -> i64 {
        \\    case cargo {
        \\      Cargo.Load(items) -> case count {
        \\        0 -> L.length(items)
        \\        _ -> States.in_a_union(Cargo.Load(L.push(items, count)), count - 1)
        \\      }
        \\      Cargo.Nothing -> 0
        \\    }
        \\  }
        \\
        \\  pub fn beside_nil(maybe :: [i64] | nil, count :: i64) -> i64 {
        \\    case maybe {
        \\      nil -> 0
        \\      items -> case count {
        \\        0 -> L.length(items)
        \\        _ -> States.beside_nil(L.push(items, count), count - 1)
        \\      }
        \\    }
        \\  }
        \\
        \\  pub fn run(seed :: i64) -> i64 {
        \\    case seed {
        \\      1 -> States.assigned({[seed], 5})
        \\      2 -> States.headed({[seed], 5})
        \\      3 -> States.in_arms({[seed], 5})
        \\      4 -> States.with_a_map({%{9 => 9}, 5})
        \\      5 -> States.in_a_union(Cargo.Load([seed]), 5)
        \\      _ -> States.beside_nil([seed], 5)
        \\    }
        \\  }
        \\}
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_]compiler.FrontendOptimizeMode{ .debug, .release_fast }) |mode| {
        const compiled = try compilePrograms(arena_state.allocator(), &.{program}, .{
            .declared_caps = elision.canonicalCaps(.refcounted),
            .frontend_optimize_mode = mode,
        });
        for ([_][]const u8{ "assigned", "headed", "in_arms", "with_a_map", "in_a_union", "beside_nil" }, 1..) |function, seed| {
            var machine = Machine{ .arena = arena_state.allocator(), .program = &compiled };
            const length = machine.run("States__run__1", &.{.{ .int = @intCast(seed) }}) catch |err| {
                std.debug.print("{s}, {t}: {s}\n", .{ function, mode, machine.fault });
                return err;
            };
            try std.testing.expectEqual(6, length.int);
            std.testing.expectEqual(0, machine.copies_to_change) catch |err| {
                std.debug.print("{s}, {t}: copied\n", .{ function, mode });
                return err;
            };
        }
    }
}

test "ownership machine: programs that went wrong once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    for ([_]Settings{ .{}, .{ .mode = .release_fast }, .{ .model = .individual_no_refcount } }) |settings| {
        try std.testing.expectEqual(@as(usize, 0), try countFailures(arena_state.allocator(), &known_programs, settings));
    }
}

test "ownership machine: random programs give every reference back exactly once with counted references" {
    try checkPrograms(.{});
}

test "ownership machine: random programs give every reference back exactly once in the release modes" {
    try checkPrograms(.{ .mode = .release_fast });
}

test "ownership machine: random programs give every value back exactly once where sharing is copying" {
    try checkPrograms(.{ .model = .individual_no_refcount });
}
