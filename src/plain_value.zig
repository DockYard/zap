//! Copies and stores values by their type.
//!
//! A plain value consists of numbers, booleans, enums and strings, and of the
//! structs, unions, optionals, slices and string maps that are made of them.
//! Code that lists the fields of such a type by hand goes wrong silently when
//! somebody adds a field. This code follows the type, so a new field is copied
//! and stored without another line.

const std = @import("std");

const Io = std.Io;
const testing = std.testing;

const StringMap = std.StringHashMapUnmanaged([]const u8);

/// A deep copy. Its parts are not made to be freed one by one, so the
/// allocator is that of an arena.
pub fn clone(arena: std.mem.Allocator, value: anytype) std.mem.Allocator.Error!@TypeOf(value) {
    const Value = @TypeOf(value);
    if (Value == StringMap) {
        var copy: StringMap = .empty;
        try copy.ensureUnusedCapacity(arena, value.count());
        var entries = value.iterator();
        while (entries.next()) |entry| {
            copy.putAssumeCapacity(try clone(arena, entry.key_ptr.*), try clone(arena, entry.value_ptr.*));
        }
        return copy;
    }
    switch (@typeInfo(Value)) {
        .bool, .int, .@"enum" => return value,
        .optional => return if (value) |present| try clone(arena, present) else null,
        .pointer => {
            const copy = try arena.alloc(std.meta.Elem(Value), value.len);
            for (copy, value) |*item, original| item.* = try clone(arena, original);
            return copy;
        },
        .@"struct" => |info| {
            var copy: Value = undefined;
            inline for (info.fields) |field| @field(copy, field.name) = try clone(arena, @field(value, field.name));
            return copy;
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| return @unionInit(Value, @tagName(tag), try clone(arena, payload)),
        },
        else => @compileError(@typeName(Value) ++ " is not a plain value"),
    }
}

/// Writes `value` in the form that `read` takes for the same type.
pub fn write(writer: *Io.Writer, value: anytype) Io.Writer.Error!void {
    const Value = @TypeOf(value);
    if (Value == StringMap) {
        try writeLength(writer, value.count());
        var entries = value.iterator();
        while (entries.next()) |entry| {
            try write(writer, entry.key_ptr.*);
            try write(writer, entry.value_ptr.*);
        }
        return;
    }
    switch (@typeInfo(Value)) {
        .bool => try writer.writeByte(@intFromBool(value)),
        .int => try writer.writeInt(Value, value, .little),
        .@"enum" => try writer.writeInt(u32, @intFromEnum(value), .little),
        .optional => {
            try write(writer, value != null);
            if (value) |present| try write(writer, present);
        },
        .pointer => {
            try writeLength(writer, value.len);
            if (std.meta.Elem(Value) == u8) return writer.writeAll(value);
            for (value) |item| try write(writer, item);
        },
        .@"struct" => |info| inline for (info.fields) |field| try write(writer, @field(value, field.name)),
        .@"union" => {
            try write(writer, std.meta.activeTag(value));
            switch (value) {
                inline else => |payload| try write(writer, payload),
            }
        },
        else => @compileError(@typeName(Value) ++ " is not a plain value"),
    }
}

fn writeLength(writer: *Io.Writer, length: usize) Io.Writer.Error!void {
    try writer.writeInt(u32, @intCast(length), .little);
}

pub const ReadError = std.mem.Allocator.Error || error{
    /// The bytes are not what `write` has written for this type.
    InvalidPlainValue,
};

/// Reads what `write` has written, from a reader that holds all of it
/// (`Io.Reader.fixed`). See `clone` for the allocator.
pub fn read(comptime Value: type, arena: std.mem.Allocator, reader: *Io.Reader) ReadError!Value {
    if (Value == StringMap) {
        var map: StringMap = .empty;
        for (0..try takeLength(reader)) |_| {
            const key = try read([]const u8, arena, reader);
            try map.put(arena, key, try read([]const u8, arena, reader));
        }
        return map;
    }
    switch (@typeInfo(Value)) {
        .bool => return switch (reader.takeByte() catch return error.InvalidPlainValue) {
            0 => false,
            1 => true,
            else => error.InvalidPlainValue,
        },
        .int => return reader.takeInt(Value, .little) catch return error.InvalidPlainValue,
        .@"enum" => return std.enums.fromInt(Value, try read(u32, arena, reader)) orelse error.InvalidPlainValue,
        .optional => |optional| return if (try read(bool, arena, reader)) try read(optional.child, arena, reader) else null,
        .pointer => {
            const length = try takeLength(reader);
            if (std.meta.Elem(Value) == u8) {
                // What is not there is not worth an allocation.
                return arena.dupe(u8, reader.take(length) catch return error.InvalidPlainValue);
            }
            var items: std.ArrayListUnmanaged(std.meta.Elem(Value)) = .empty;
            for (0..length) |_| try items.append(arena, try read(std.meta.Elem(Value), arena, reader));
            return items.toOwnedSlice(arena);
        },
        .@"struct" => |info| {
            var value: Value = undefined;
            inline for (info.fields) |field| @field(value, field.name) = try read(field.type, arena, reader);
            return value;
        },
        .@"union" => switch (try read(std.meta.Tag(Value), arena, reader)) {
            inline else => |tag| return @unionInit(Value, @tagName(tag), try read(@FieldType(Value, @tagName(tag)), arena, reader)),
        },
        else => @compileError(@typeName(Value) ++ " is not a plain value"),
    }
}

fn takeLength(reader: *Io.Reader) ReadError!u32 {
    return reader.takeInt(u32, .little) catch return error.InvalidPlainValue;
}

/// A value of this type that differs from the default in every field, for the
/// tests of code that copies or stores it. New fields are part of it.
pub fn sampleForTest(comptime Value: type, arena: std.mem.Allocator) std.mem.Allocator.Error!Value {
    if (Value == StringMap) {
        var map: StringMap = .empty;
        try map.put(arena, "key", "value");
        return map;
    }
    return switch (@typeInfo(Value)) {
        .bool => true,
        .int => 42,
        .@"enum" => std.enums.values(Value)[std.enums.values(Value).len - 1],
        .optional => |optional| try sampleForTest(optional.child, arena),
        .pointer => if (std.meta.Elem(Value) == u8) "sample" else items: {
            // One item for each kind, so that every payload of a union is in.
            const Item = std.meta.Elem(Value);
            const kinds = if (@typeInfo(Item) == .@"union") std.meta.fields(Item).len else 1;
            const items = try arena.alloc(Item, kinds);
            inline for (0..kinds) |kind| items[kind] = if (@typeInfo(Item) == .@"union")
                @unionInit(Item, std.meta.fields(Item)[kind].name, try sampleForTest(std.meta.fields(Item)[kind].type, arena))
            else
                try sampleForTest(Item, arena);
            break :items items;
        },
        .@"struct" => |info| value: {
            var value: Value = undefined;
            inline for (info.fields) |field| {
                var sample = try sampleForTest(field.type, arena);
                if (field.defaultValue()) |default| switch (@typeInfo(field.type)) {
                    .bool => sample = !default,
                    .@"enum" => if (sample == default) {
                        sample = std.enums.values(field.type)[0];
                    },
                    else => {},
                };
                @field(value, field.name) = sample;
            }
            break :value value;
        },
        .@"union" => |info| last: {
            const last = info.fields[info.fields.len - 1];
            break :last @unionInit(Value, last.name, try sampleForTest(last.type, arena));
        },
        else => @compileError(@typeName(Value) ++ " is not a plain value"),
    };
}

/// `std.testing.expectEqualDeep` for plain values, whose maps are equal when
/// their entries are.
pub fn expectEqual(expected: anytype, actual: @TypeOf(expected)) !void {
    const Value = @TypeOf(expected);
    if (Value == StringMap) {
        try testing.expectEqual(expected.count(), actual.count());
        var entries = expected.iterator();
        while (entries.next()) |entry| {
            try testing.expectEqualStrings(entry.value_ptr.*, actual.get(entry.key_ptr.*) orelse return error.TestExpectedEqual);
        }
        return;
    }
    if (@typeInfo(Value) != .@"struct") return testing.expectEqualDeep(expected, actual);
    inline for (std.meta.fields(Value)) |field| {
        errdefer std.debug.print("in the field {s}\n", .{field.name});
        try expectEqual(@field(expected, field.name), @field(actual, field.name));
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const SettingsForTest = struct {
    name: []const u8,
    count: i64 = 0,
    enabled: bool = false,
    kind: enum { small, large } = .small,
    maybe: ?[]const u8 = null,
    lists: []const []const u8 = &.{},
    parts: []const union(enum) { nothing: struct {}, path: []const u8, pair: struct { left: []const u8, right: ?bool = null } } = &.{},
    options: StringMap = .empty,
};

test "a plain value is the same when it was copied, and when it was stored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const sample = try sampleForTest(SettingsForTest, allocator);
    try testing.expectEqual(@as(usize, 3), sample.parts.len);
    for ([_]SettingsForTest{ sample, .{ .name = "" } }) |settings| {
        const copy = try clone(allocator, settings);
        try expectEqual(settings, copy);

        var stored: Io.Writer.Allocating = .init(allocator);
        try write(&stored.writer, settings);
        var reader: Io.Reader = .fixed(stored.written());
        try expectEqual(settings, try read(SettingsForTest, allocator, &reader));
        try testing.expectEqual(reader.end, reader.seek);
        for (0..stored.written().len) |length| {
            var short_reader: Io.Reader = .fixed(stored.written()[0..length]);
            try testing.expectError(error.InvalidPlainValue, read(SettingsForTest, allocator, &short_reader));
        }
    }
}

test "a copy shares no memory with the original" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var name = [_]u8{ 'o', 'l', 'd' };
    var item = [_]u8{ 'o', 'n', 'e' };
    var lists = [_][]const u8{&item};
    var options: StringMap = .empty;
    try options.put(allocator, &item, &name);
    const copy = try clone(allocator, SettingsForTest{ .name = &name, .maybe = &name, .lists = &lists, .options = options });
    @memset(&name, 'x');
    @memset(&item, 'x');
    try testing.expectEqualStrings("old", copy.name);
    try testing.expectEqualStrings("old", copy.maybe.?);
    try testing.expectEqualStrings("one", copy.lists[0]);
    try testing.expectEqualStrings("old", copy.options.get("one").?);
}

test "bytes that no value has written are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = .{
        .{ bool, "\x02" },
        .{ ?bool, "\x02\x00" },
        .{ enum { one, two }, "\x02\x00\x00\x00" },
        .{ []const u8, "\xff\xff\xff\xff" },
        .{ []const []const u8, "\xff\xff\xff\xff" },
    };
    inline for (cases) |case| {
        var reader: Io.Reader = .fixed(case[1]);
        try testing.expectError(error.InvalidPlainValue, read(case[0], arena.allocator(), &reader));
    }
}
