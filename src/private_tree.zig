//! Directories in which one process works alone, until its work is published or
//! thrown away.
//!
//! A private tree lies in `.staging/`, in a directory that its users agree on.
//! It has a random name, and beside it lies a lease file that its owner keeps
//! locked. The system drops the lock when the owner ends, however it ends. So a
//! tree whose lease can be taken is abandoned, and nobody has to guess that from
//! a process number or from how old it is.

const std = @import("std");
const file_lease = @import("file_lease.zig");

const Io = std.Io;
const testing = std.testing;

const PrivateTree = @This();

lease: file_lease.Lease,
/// `.staging/<id>`, relative to the directory that it was claimed in.
tree_path: Path,
/// `.staging/<id>.lease`, relative to the same directory.
lease_path: LeasePath,

pub const staging_dir_name = ".staging";
const lease_suffix = ".lease";
const staging_prefix = staging_dir_name ++ std.fs.path.sep_str;

const id_bytes_length = 16;
pub const Id = [id_bytes_length * 2]u8;
const Path = [staging_prefix.len + @sizeOf(Id)]u8;
const LeasePath = [@sizeOf(Path) + lease_suffix.len]u8;

pub const ClaimError = file_lease.LeaseError || Io.Dir.CreateDirPathError;
pub const ReclaimError = Io.Dir.DeleteTreeError || Io.Dir.DeleteFileError;

/// Claims a new tree in `directory`, creating `.staging/` on first use. Only
/// its lease exists afterwards; the caller creates the tree itself, or renames
/// one there.
pub fn claim(io: Io, directory: Io.Dir) ClaimError!PrivateTree {
    try directory.createDirPath(io, staging_dir_name);
    for (0..file_lease.max_attempts) |_| {
        var id_bytes: [id_bytes_length]u8 = undefined;
        io.random(&id_bytes);
        const id = std.fmt.bytesToHex(id_bytes, .lower);
        if (try claimNamed(io, directory, &id)) |tree| return tree;
    }
    return error.LeaseFileUnstable;
}

/// Claims the tree `id`, or returns null when the name is not free, so `claim`
/// draws another name instead of reusing this one.
fn claimNamed(io: Io, directory: Io.Dir, id: *const Id) file_lease.LeaseError!?PrivateTree {
    var tree = paths(id);
    switch (try file_lease.create(io, directory, &tree.lease_path, .{ .lock = .exclusive, .wait = false })) {
        .held => |lease| {
            tree.lease = lease;
            return tree;
        },
        // Another tree's lease has this name, or, where locking is a
        // separate system call, a reclaimer took the new file for an
        // abandoned tree before it was locked.
        .taken, .contended, .retired => return null,
    }
}

/// Takes over the tree `id` when its owner is gone. Returns null while the
/// owner still holds its lease, or once another process has reclaimed it.
fn adoptAbandoned(io: Io, directory: Io.Dir, id: *const Id) file_lease.LeaseError!?PrivateTree {
    var tree = paths(id);
    switch (try file_lease.open(io, directory, &tree.lease_path, .{ .lock = .exclusive, .wait = false })) {
        .held => |lease| {
            tree.lease = lease;
            return tree;
        },
        .contended, .missing, .retired => return null,
    }
}

fn paths(id: *const Id) PrivateTree {
    var tree: PrivateTree = undefined;
    _ = std.fmt.bufPrint(&tree.tree_path, "{s}{s}", .{ staging_prefix, id }) catch unreachable;
    _ = std.fmt.bufPrint(&tree.lease_path, "{s}{s}", .{ &tree.tree_path, lease_suffix }) catch unreachable;
    return tree;
}

/// Deletes whatever the tree holds, then retires its lease. If the delete
/// fails, the lease is released instead of retired, so the remainder stays an
/// abandoned tree that a later process reclaims.
pub fn reclaim(tree: *const PrivateTree, io: Io, directory: Io.Dir) ReclaimError!void {
    directory.deleteTree(io, &tree.tree_path) catch |err| {
        tree.lease.release(io);
        return err;
    };
    try tree.lease.retire(io, directory, &tree.lease_path);
}

/// Reclaims the tree once the outcome no longer depends on it: the work has
/// failed already, or is published already. A tree this cannot delete stays an
/// abandoned one with a released lease, which a later process reclaims, so
/// nothing is lost by not reporting it.
pub fn discard(tree: *const PrivateTree, io: Io, directory: Io.Dir) void {
    tree.reclaim(io, directory) catch {};
}

/// Reclaims every tree in `directory` whose owner is gone. Whatever cannot be
/// reclaimed now is left for a later process, so only running out of memory
/// fails this.
pub fn reclaimAbandoned(allocator: std.mem.Allocator, io: Io, directory: Io.Dir) error{OutOfMemory}!void {
    // Names are collected before anything is deleted, because a directory
    // must not change while it is being iterated.
    var ids: std.ArrayListUnmanaged(Id) = .empty;
    defer ids.deinit(allocator);
    try collectIds(allocator, io, directory, &ids);
    for (ids.items) |*id| {
        const tree = (adoptAbandoned(io, directory, id) catch continue) orelse continue;
        tree.discard(io, directory);
    }
}

/// Lists the trees in `.staging/` by their lease files, which outlive the
/// trees. A directory without one is not a private tree and is never touched.
/// Without `.staging/` there are none.
fn collectIds(
    allocator: std.mem.Allocator,
    io: Io,
    directory: Io.Dir,
    ids: *std.ArrayListUnmanaged(Id),
) error{OutOfMemory}!void {
    var staging_dir = directory.openDir(io, staging_dir_name, .{ .iterate = true }) catch return;
    defer staging_dir.close(io);
    var entries = staging_dir.iterate();
    while (entries.next(io) catch return) |entry| {
        try ids.append(allocator, hexNameStem(Id, entry.name, lease_suffix) orelse continue);
    }
}

/// Returns the stem of `name` when `name` is `<stem><suffix>` and the stem is
/// lowercase hexadecimal of exactly the length of `Stem`.
pub fn hexNameStem(comptime Stem: type, name: []const u8, suffix: []const u8) ?Stem {
    if (name.len != @sizeOf(Stem) + suffix.len) return null;
    if (!std.mem.endsWith(u8, name, suffix)) return null;
    const stem = name[0..@sizeOf(Stem)];
    for (stem) |character| switch (character) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return stem.*;
}

test "a private tree name already in use is skipped, not reused" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDirPath(testing.io, staging_dir_name);
    const taken_id: Id = "00112233445566778899aabbccddeeff".*;
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = staging_prefix ++ taken_id ++ lease_suffix, .data = "" });

    try testing.expect(try claimNamed(testing.io, tmp_dir.dir, &taken_id) == null);
    // The existing lease was left unlocked for whoever owns that name.
    const owner = try tmp_dir.dir.openFile(testing.io, staging_prefix ++ taken_id ++ lease_suffix, .{
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    owner.close(testing.io);
}

test "abandoned private trees are deleted, and nothing else" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try reclaimAbandoned(testing.allocator, testing.io, tmp_dir.dir);

    const live = try claim(testing.io, tmp_dir.dir);
    const abandoned = try claim(testing.io, tmp_dir.dir);
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    for ([_]PrivateTree{ live, abandoned }) |tree| {
        try tmp_dir.dir.createDirPath(testing.io, try std.fmt.bufPrint(&path_buffer, "{s}/bin", .{&tree.tree_path}));
        try tmp_dir.dir.writeFile(testing.io, .{
            .sub_path = try std.fmt.bufPrint(&path_buffer, "{s}/bin/app", .{&tree.tree_path}),
            .data = "a program",
        });
    }
    // Without a lease, nobody knows whose it is.
    try tmp_dir.dir.createDirPath(testing.io, staging_prefix ++ "4711-815-0");
    // What the system does when the owner ends.
    abandoned.lease.release(testing.io);

    for ([_]bool{ true, false }) |live_owner_works| {
        if (!live_owner_works) live.lease.release(testing.io);
        try reclaimAbandoned(testing.allocator, testing.io, tmp_dir.dir);
        for ([_]PrivateTree{ live, abandoned }, [_]bool{ live_owner_works, false }) |tree, is_present| {
            for ([_][]const u8{ &tree.tree_path, &tree.lease_path }) |path| {
                const present = if (tmp_dir.dir.access(testing.io, path, .{})) true else |_| false;
                try testing.expectEqual(is_present, present);
            }
        }
    }
    try tmp_dir.dir.access(testing.io, staging_prefix ++ "4711-815-0", .{});
}

test "a private tree that is reclaimed leaves nothing" {
    var tmp_dir = testing.tmpDir(.{ .iterate = true });
    defer tmp_dir.cleanup();
    const tree = try claim(testing.io, tmp_dir.dir);
    try tmp_dir.dir.createDirPath(testing.io, &tree.tree_path);
    try tree.reclaim(testing.io, tmp_dir.dir);

    var staging_dir = try tmp_dir.dir.openDir(testing.io, staging_dir_name, .{ .iterate = true });
    defer staging_dir.close(testing.io);
    var entries = staging_dir.iterate();
    try testing.expectEqual(null, try entries.next(testing.io));
}
