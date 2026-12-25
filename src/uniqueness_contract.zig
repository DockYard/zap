//! What a caller may rely on when it calls a function, as far as `uniqueness`
//! is concerned.
//!
//! A list or map may be changed in place only while exactly one reference to
//! it exists; it is `unique` then. A call can end that in two ways: the
//! function keeps its argument (it returns it, stores it, captures it, sends
//! it, or hands it to another function that does), or it returns a value that
//! something else refers to as well. A `Contract` answers both questions for
//! one function. `uniqueness_interprocedural` derives the contract of every
//! function of the program from its body; the contracts of the runtime's
//! functions are written down here, and tests hold them against the runtime.
//!
//! Whatever is not known counts as kept, and as shared.

const std = @import("std");
const arc_liveness = @import("arc_liveness.zig");

/// Parameters of one function, by position. A function can have more
/// parameters than fit; nothing good is ever assumed about the others.
pub const ParameterSet = std.StaticBitSet(64);

/// When a value is unique. `null`: it may be shared. A set: it is unique if
/// the values of these parameters were unique when the function was entered,
/// so the empty set means always.
pub const Condition = ?ParameterSet;

pub const always: Condition = ParameterSet.initEmpty();

/// The condition under which both `left` and `right` hold.
pub fn both(left: Condition, right: Condition) Condition {
    const left_set = left orelse return null;
    const right_set = right orelse return null;
    return left_set.unionWith(right_set);
}

pub const Contract = struct {
    /// Parameters that the function may keep: when it returns, something
    /// other than the caller's own references may refer to the value, or to a
    /// part of it.
    keeps: ParameterSet = ParameterSet.initFull(),
    /// When the result is unique.
    result: Condition = null,
    /// When the components of a tuple that the function returns are unique.
    components: Components = .{ .known = &.{} },

    pub const Components = union(enum) {
        /// No `return` has been analyzed yet, so nothing speaks against them.
        unseen,
        known: []const Condition,
    };

    /// Nothing is known about the function.
    pub const unknown: Contract = .{};

    /// Where the search for the contract of a function starts: with the best
    /// one, which every instruction of its body can only make worse.
    pub const unrefuted: Contract = .{
        .keeps = ParameterSet.initEmpty(),
        .result = always,
        .components = .unseen,
    };

    pub fn mayKeep(self: *const Contract, position: usize) bool {
        return position >= ParameterSet.bit_length or self.keeps.isSet(position);
    }

    pub fn component(self: *const Contract, index: usize) Condition {
        return switch (self.components) {
            .unseen => always,
            .known => |conditions| if (index < conditions.len) conditions[index] else null,
        };
    }

    /// The contract that is true of a function with contract `self` and of one
    /// with contract `other`.
    pub fn join(self: Contract, other: Contract, allocator: std.mem.Allocator) std.mem.Allocator.Error!Contract {
        return .{
            .keeps = self.keeps.unionWith(other.keeps),
            .result = both(self.result, other.result),
            .components = switch (self.components) {
                .unseen => other.components,
                .known => |mine| switch (other.components) {
                    .unseen => self.components,
                    .known => |theirs| known: {
                        const joined = try allocator.alloc(Condition, @min(mine.len, theirs.len));
                        for (joined, mine[0..joined.len], theirs[0..joined.len]) |*slot, left, right| {
                            slot.* = both(left, right);
                        }
                        break :known .{ .known = joined };
                    },
                },
            },
        };
    }

    pub fn eql(self: Contract, other: Contract) bool {
        if (!self.keeps.eql(other.keeps)) return false;
        if (!conditionsEqual(self.result, other.result)) return false;
        return switch (self.components) {
            .unseen => other.components == .unseen,
            .known => |mine| switch (other.components) {
                .unseen => false,
                .known => |theirs| equal: {
                    if (mine.len != theirs.len) break :equal false;
                    for (mine, theirs) |left, right| {
                        if (!conditionsEqual(left, right)) break :equal false;
                    }
                    break :equal true;
                },
            },
        };
    }

    fn conditionsEqual(left: Condition, right: Condition) bool {
        const left_set = left orelse return right == null;
        const right_set = right orelse return false;
        return left_set.eql(right_set);
    }
};

// ============================================================
// The functions of the runtime
// ============================================================

/// The contract of a function of the runtime. The functions named here are the
/// ones that take or return a list or map; for a name that is not here nothing
/// is known.
pub fn runtimeFunction(name: []const u8) Contract {
    const method = arc_liveness.collectionMethod(name) orelse
        // `String.join`, the one function outside of `List` and `Map` that the
        // library gives a list to.
        return if (std.mem.eql(u8, name, "String.string_join")) onlyReads(&.{ 0, 1 }, null) else .unknown;
    const methods = switch (method.collection) {
        .list => &list_methods,
        .map => &map_methods,
    };
    for (methods) |entry| {
        if (std.mem.eql(u8, entry.name, method.name)) return onlyReads(entry.reads, entry.result);
    }
    return .unknown;
}

const RuntimeMethod = struct {
    name: []const u8,
    /// The arguments that nothing refers to afterwards that did not before.
    reads: []const usize,
    /// When the result is unique, by the positions that have to be.
    result: ?[]const usize = null,
};

const list_methods = [_]RuntimeMethod{
    .{ .name = "length", .reads = &.{0} },
    .{ .name = "capacity", .reads = &.{0} },
    .{ .name = "isEmpty", .reads = &.{0} },
    .{ .name = "get", .reads = &.{0} },
    .{ .name = "getHead", .reads = &.{0} },
    .{ .name = "last", .reads = &.{0} },
    .{ .name = "contains", .reads = &.{ 0, 1 } },
    .{ .name = "sum", .reads = &.{0} },
    .{ .name = "getTail", .reads = &.{0} },
    .{ .name = "take", .reads = &.{0} },
    .{ .name = "drop", .reads = &.{0} },
    .{ .name = "reverse", .reads = &.{0} },
    .{ .name = "uniq", .reads = &.{0} },
    .{ .name = "new_empty", .reads = &.{}, .result = &.{} },
    .{ .name = "new_filled", .reads = &.{}, .result = &.{} },
    // These change their first argument in place if it is unique and a copy of
    // it otherwise.
    .{ .name = "set", .reads = &.{}, .result = &.{} },
    .{ .name = "push", .reads = &.{}, .result = &.{} },
    .{ .name = "pop", .reads = &.{}, .result = &.{} },
    .{ .name = "cons", .reads = &.{}, .result = &.{} },
    // Returns the first list as it is when there is nothing to append.
    .{ .name = "append", .reads = &.{1}, .result = &.{0} },
};

const map_methods = [_]RuntimeMethod{
    .{ .name = "size", .reads = &.{0} },
    .{ .name = "isEmpty", .reads = &.{0} },
    .{ .name = "hasKey", .reads = &.{ 0, 1 } },
    // Returns the default, its third argument, when there is no such key.
    .{ .name = "get", .reads = &.{ 0, 1 } },
    .{ .name = "keys", .reads = &.{0} },
    .{ .name = "values", .reads = &.{0} },
    .{ .name = "put", .reads = &.{}, .result = &.{} },
    .{ .name = "delete", .reads = &.{1}, .result = &.{} },
    // Returns one map as it is when the other one is empty.
    .{ .name = "merge", .reads = &.{}, .result = &.{ 0, 1 } },
};

fn onlyReads(positions: []const usize, unique_if: ?[]const usize) Contract {
    var contract: Contract = .unknown;
    for (positions) |position| contract.keeps.unset(position);
    if (unique_if) |needed| {
        var condition = ParameterSet.initEmpty();
        for (needed) |position| condition.set(position);
        contract.result = condition;
    }
    return contract;
}

const testing = std.testing;
const test_child_process = @import("test_child_process.zig");

test "uniqueness_contract: joining keeps what is true of both functions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var first = ParameterSet.initEmpty();
    first.set(0);
    var second = ParameterSet.initEmpty();
    second.set(2);
    const left: Contract = .{ .keeps = first, .result = always, .components = .{ .known = &.{ always, first, null } } };
    const right: Contract = .{ .keeps = second, .result = second, .components = .{ .known = &.{ second, second } } };
    const joined = try left.join(right, arena.allocator());
    try testing.expect(joined.mayKeep(0) and !joined.mayKeep(1) and joined.mayKeep(2) and joined.mayKeep(64));
    try testing.expect(joined.result.?.eql(second));
    try testing.expect(joined.component(0).?.eql(second));
    try testing.expect(joined.component(1).?.eql(first.unionWith(second)));
    try testing.expect(joined.component(2) == null and joined.component(3) == null);
    try testing.expect(joined.eql(try right.join(left, arena.allocator())));

    try testing.expect((try Contract.unrefuted.join(left, arena.allocator())).eql(left));
    try testing.expect(!(try Contract.unknown.join(left, arena.allocator())).eql(left));
    try testing.expect((try left.join(.unknown, arena.allocator())).eql(.unknown));
}

test "uniqueness_contract: names of runtime functions" {
    try testing.expect(!runtimeFunction("List.get").mayKeep(0));
    try testing.expect(!runtimeFunction("ListNested:i64.get").mayKeep(0));
    try testing.expect(!runtimeFunction("Map:str:i64.get").mayKeep(1));
    try testing.expect(runtimeFunction("Map:str:i64.get").mayKeep(2));
    try testing.expect(!runtimeFunction("String.string_join").mayKeep(0));
    try testing.expect(runtimeFunction("Map:i64:i64.put_owned_unchecked").result.?.eql(ParameterSet.initEmpty()));
    for ([_][]const u8{ "", "get", "Lists.get", "List.unheard_of", "Set.get", "Process.send" }) |name| {
        try testing.expect(runtimeFunction(name).eql(.unknown));
    }
}

/// Calls every function in `methods` with collections that the test refers to
/// as well, and holds the table against what it does.
fn checkMethods(
    comptime Collection: type,
    comptime methods: []const RuntimeMethod,
    comptime functionOf: fn (comptime name: []const u8) type,
    comptime make: fn () ?*const Collection,
) !void {
    inline for (methods) |method| {
        errdefer std.debug.print("{s}\n", .{method.name});
        const function = functionOf(method.name).function;
        const parameters = @typeInfo(@TypeOf(function)).@"fn".params;
        var held: [parameters.len]?*const Collection = @splat(null);
        const Arguments = std.meta.Tuple(&argumentTypes(Collection, parameters));
        var arguments: Arguments = undefined;
        inline for (&held, 0..) |*slot, position| {
            if (@TypeOf(arguments[position]) == ?*const Collection) {
                slot.* = Collection.retain(make());
                arguments[position] = slot.*;
            } else {
                arguments[position] = 1;
            }
        }
        const result = @call(.auto, function, arguments);
        for (held, 0..) |argument, position| {
            const collection = argument orelse continue;
            const only_reads = std.mem.indexOfScalar(usize, method.reads, position) != null;
            // What it does not only read, it has consumed.
            try testing.expectEqual(@as(u32, if (only_reads) 2 else 1), collection.header.count());
            if (@TypeOf(result) == ?*const Collection) try testing.expect(result != collection);
        }
        if (method.result != null) try testing.expectEqual(@as(u32, 1), result.?.header.count());
    }
}

fn argumentTypes(comptime Collection: type, comptime parameters: []const std.builtin.Type.Fn.Param) [parameters.len]type {
    var types: [parameters.len]type = undefined;
    for (&types, parameters, 0..) |*argument, parameter, position| {
        argument.* = parameter.type orelse if (position == 0) ?*const Collection else i64;
    }
    return types;
}

test "uniqueness_contract: what the runtime's list functions do" {
    const List = @import("runtime.zig").List(i64);
    const Lists = struct {
        fn make() ?*const List {
            return List.push(List.push(null, 1), 2);
        }

        fn functionOf(comptime name: []const u8) type {
            return struct {
                const function = @field(List, name);
            };
        }
    };
    try checkMethods(List, &list_methods, Lists.functionOf, Lists.make);
    // Why the result of `append` depends on its first argument.
    const held = List.retain(Lists.make());
    try testing.expectEqual(held, List.append(held, null));
}

test "uniqueness_contract: what the runtime's map functions do" {
    const Map = @import("runtime.zig").Map(i64, i64);
    const Maps = struct {
        fn make() ?*const Map {
            return Map.put(Map.put(null, 1, 10), 2, 20);
        }

        fn functionOf(comptime name: []const u8) type {
            return struct {
                const function = @field(Map, name);
            };
        }
    };
    try checkMethods(Map, &map_methods, Maps.functionOf, Maps.make);
    const held = Map.retain(Maps.make());
    try testing.expectEqual(held, Map.merge(held, null));
    try testing.expectEqual(held, Map.merge(null, Map.retain(held)));
}

/// The runtime functions that change a collection in place because the compiler
/// says that nothing else refers to it.
const UncheckedChange = enum { list_set, list_push, list_pop, list_append, list_slice, map_put, map_delete, map_merge };

const broken_promise_key = "ZAP_TEST_BROKEN_PROMISE";
const broken_promise_label = "uniqueness_contract: a change in place of a collection with two owners, in a child process";
const broken_promise_name = test_child_process.exactTestName(@This(), broken_promise_label);

test "uniqueness_contract: a change in place of a collection with two owners, in a child process" {
    try test_child_process.requireExactChild(broken_promise_name);
    const runtime = @import("runtime.zig");
    const List = runtime.List(i64);
    const Map = runtime.Map(i64, i64);
    var environment = try testing.environ.createMap(testing.allocator);
    defer environment.deinit();
    const list = List.retain(List.push(List.push(null, 1), 2));
    const map = Map.retain(Map.put(Map.put(null, 1, 10), 2, 20));
    switch (std.meta.stringToEnum(UncheckedChange, environment.get(broken_promise_key).?).?) {
        .list_set => _ = List.set_owned_unchecked(list, 0, 9),
        .list_push => _ = List.push_owned_unchecked(list, 9),
        .list_pop => _ = List.pop_owned_unchecked(list),
        .list_append => _ = List.append_owned_unchecked(list, null),
        .list_slice => _ = List.slice_owned_unchecked(list, 1),
        .map_put => _ = Map.put_owned_unchecked(map, 1, 9),
        .map_delete => _ = Map.delete_owned_unchecked(map, 1),
        .map_merge => _ = Map.merge_owned_unchecked(map, null),
    }
}

test "uniqueness_contract: a binary with safety checks stops when the compiler was wrong" {
    if (comptime !test_child_process.supported) return error.SkipZigTest;
    for (std.enums.values(UncheckedChange)) |change| {
        errdefer std.debug.print("{t}\n", .{change});
        var environment = try testing.environ.createMap(testing.allocator);
        defer environment.deinit();
        try environment.put(broken_promise_key, @tagName(change));
        var result = try test_child_process.runExact(testing.allocator, broken_promise_name, .{ .environ_map = &environment });
        defer result.deinit(testing.allocator);
        try testing.expect(result.outcome == .abnormal);
        try testing.expect(std.mem.indexOf(u8, result.stderr, "something else refers to") != null);
    }
}
