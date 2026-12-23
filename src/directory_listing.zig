//! Directory listings in name order.
//!
//! A filesystem lists a directory in whatever order suits it: ext4 by a hash
//! of the names, tmpfs newest entry first. The same files therefore list
//! differently on two machines, or in two copies on one. Code that keeps the
//! order of what it finds, such as the list of files to compile, takes the
//! entries from here.

const std = @import("std");

/// The entries of one directory, sorted by name.
pub const SortedListing = struct {
    entries: []const std.Io.Dir.Entry,
    /// Owns `entries` and their names.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(listing: SortedListing) void {
        listing.arena.deinit();
    }
};

/// Lists `dir`, which must have been opened for iteration. The caller owns the
/// listing.
pub fn sorted(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
) (std.mem.Allocator.Error || std.Io.Dir.Iterator.Error)!SortedListing {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();

    var entries: std.ArrayListUnmanaged(std.Io.Dir.Entry) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        var owned_entry = entry;
        owned_entry.name = try arena.allocator().dupe(u8, entry.name);
        try entries.append(arena.allocator(), owned_entry);
    }
    std.mem.sort(std.Io.Dir.Entry, entries.items, {}, struct {
        fn lessThan(_: void, left: std.Io.Dir.Entry, right: std.Io.Dir.Entry) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.lessThan);
    return .{ .entries = entries.items, .arena = arena };
}

fn exerciseSortedAllocationFailures(allocator: std.mem.Allocator, dir: std.Io.Dir) !void {
    const listing = try sorted(allocator, std.testing.io, dir);
    defer listing.deinit();
    try std.testing.expectEqual(@as(usize, 6), listing.entries.len);
}

test "a directory lists in name order whatever order its entries were created in" {
    var tmp_dir = std.testing.tmpDir(.{ .iterate = true });
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDir(std.testing.io, "delta", .default_dir);
    for ([_][]const u8{ "foxtrot", "bravo", "echo", "alpha", "charlie" }) |name| {
        try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "" });
    }

    const listing = try sorted(std.testing.allocator, std.testing.io, tmp_dir.dir);
    defer listing.deinit();
    const expected_names = [_][]const u8{ "alpha", "bravo", "charlie", "delta", "echo", "foxtrot" };
    try std.testing.expectEqual(expected_names.len, listing.entries.len);
    for (expected_names, listing.entries) |expected_name, entry| {
        try std.testing.expectEqualStrings(expected_name, entry.name);
        try std.testing.expectEqual(
            @as(std.Io.File.Kind, if (std.mem.eql(u8, expected_name, "delta")) .directory else .file),
            entry.kind,
        );
    }

    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseSortedAllocationFailures, .{tmp_dir.dir});
}
