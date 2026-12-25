//! Objects that the Zig compiler makes from source files where those lie.
//!
//! An object is kept, and used again for as long as every file that the
//! compiler has read stays as it was. Which files those are is only known after
//! the compile, so a record says it (`build_cache.recordKeyHex`). A build that
//! finds or keeps an object here depends on these files.

const std = @import("std");
const build_cache = @import("build_cache.zig");
const build_inputs = @import("build_inputs.zig");

const testing = std.testing;

const ZigObjectCache = @This();

/// Reads for the build that needs the object.
reader: *build_inputs.Reader,
directory: []const u8,
/// Begins the name of each object.
name: []const u8,
/// Stands for all that is known before the compile: where the source file lies,
/// the target, the compiler. What the files say does not belong to it.
known_key_hex: []const u8,

/// Where the object lies that was compiled from the files as they are now. Null
/// when no build has kept such an object. The caller owns the path.
pub fn find(cache: ZigObjectCache, allocator: std.mem.Allocator) !?[]const u8 {
    const key_hex = try build_cache.recordedKeyHex(allocator, cache.reader, cache.directory, cache.known_key_hex) orelse return null;
    defer allocator.free(key_hex);
    return try cache.objectPath(allocator, key_hex);
}

/// A path that belongs to this build, to compile an object there before it is
/// kept. The caller owns it.
pub fn privatePath(cache: ZigObjectCache, allocator: std.mem.Allocator) ![]const u8 {
    var entropy: [8]u8 = undefined;
    cache.reader.io.random(&entropy);
    return cache.objectPath(allocator, "new-" ++ std.fmt.bytesToHex(entropy, .lower));
}

/// Keeps the object at `private_path`, for which the compiler has read
/// `inputs`. Returns where it lies now; the caller owns that path.
pub fn keep(
    cache: ZigObjectCache,
    allocator: std.mem.Allocator,
    private_path: []const u8,
    inputs: []const build_inputs.Dependency,
) ![]const u8 {
    for (inputs) |input| try cache.reader.recordAtCompileTime(input);
    const key_hex = try build_cache.recordKeyHex(allocator, cache.directory, cache.known_key_hex, inputs);
    defer allocator.free(key_hex);
    const object_path = try cache.objectPath(allocator, key_hex);
    errdefer allocator.free(object_path);
    try std.Io.Dir.cwd().rename(private_path, std.Io.Dir.cwd(), object_path, cache.reader.io);
    return object_path;
}

fn objectPath(cache: ZigObjectCache, allocator: std.mem.Allocator, key_hex: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}{c}{s}-{s}.o", .{ cache.directory, std.fs.path.sep, cache.name, key_hex });
}

test "an object is found while every file is as it was, and its build depends on them" {
    const allocator = testing.allocator;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(root);
    const source_path = try std.fs.path.join(allocator, &.{ root, "unit.zig" });
    defer allocator.free(source_path);

    const Step = struct { source: []const u8, has_object: bool };
    // Each build that finds no object compiles and keeps one.
    for ([_]Step{
        .{ .source = "one", .has_object = false },
        .{ .source = "one", .has_object = true },
        .{ .source = "two", .has_object = false },
        .{ .source = "two", .has_object = true },
        // The record is about the last object, so this one is compiled again.
        .{ .source = "one", .has_object = false },
    }) |step| {
        try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "unit.zig", .data = step.source });
        var reader: build_inputs.Reader = .initUnkept(allocator, testing.io);
        defer reader.deinit();
        const cache: ZigObjectCache = .{ .reader = &reader, .directory = root, .name = "unit", .known_key_hex = "abcd" };

        const maybe_found_path = try cache.find(allocator);
        defer if (maybe_found_path) |found_path| allocator.free(found_path);
        try testing.expectEqual(step.has_object, maybe_found_path != null);
        const object_path = maybe_found_path orelse kept: {
            const private_path = try cache.privatePath(allocator);
            defer allocator.free(private_path);
            try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = private_path, .data = step.source });
            _ = try reader.readFile(source_path, .unlimited);
            break :kept try cache.keep(allocator, private_path, &.{(try reader.fileDependency(source_path)).?});
        };
        defer if (maybe_found_path == null) allocator.free(object_path);

        const object = try std.Io.Dir.cwd().readFileAlloc(testing.io, object_path, allocator, .unlimited);
        defer allocator.free(object);
        try testing.expectEqualStrings(step.source, object);
        try testing.expectEqual(@as(usize, 1), reader.compile_time.items.len);
        try testing.expectEqualStrings(source_path, reader.compile_time.items[0].subject());
    }
}
