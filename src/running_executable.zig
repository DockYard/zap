//! The executable that this process runs.
//!
//! Its file can be replaced while the process runs: zap is installed again, or
//! built again by another command, and a build daemon outlives that. The path
//! then names another file, and Linux reports the path of the old one with
//! " (deleted)" behind it. So the executable is looked up once, at the start
//! of the process, and everything that depends on "this zap" (what identifies
//! the compiler, where its libraries are, what a daemon is started from) uses
//! what was found then.

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const testing = std.testing;

pub const RunningExecutable = struct {
    /// Where the executable was, without symbolic links. Another file may be
    /// there by now.
    path: [:0]const u8,
    /// The executable itself, wherever its file is by now.
    file: Io.File,

    /// The path at which the system starts this very executable once more. On
    /// Linux that works whatever has become of its file. Elsewhere a replaced
    /// executable cannot be started again, and this starts the new one.
    pub fn pathToStartAgain(executable: RunningExecutable) [:0]const u8 {
        return if (builtin.os.tag == .linux) "/proc/self/exe" else executable.path;
    }
};

pub const LookupError = std.process.OpenExecutableError || std.process.ExecutablePathError;

var path_buffer: [std.fs.max_path_bytes + 1]u8 = undefined;
var running: ?RunningExecutable = null;

/// The running executable, as it was when this was called first. `main` does
/// that before it does anything else, and before there is a second thread.
pub fn get(io: Io) LookupError!RunningExecutable {
    if (running) |executable| return executable;
    const file = try std.process.openExecutable(io, .{});
    errdefer file.close(io);
    const path_length = try std.process.executablePath(io, path_buffer[0..std.fs.max_path_bytes]);
    running = .{ .path = setPath(originalPath(io, path_buffer[0..path_length])), .file = file };
    return running.?;
}

/// For a process that another zap has started and that got `path` from it:
/// the path that the other one knows counts, even when the executable has been
/// renamed in between.
pub fn wasStartedFrom(io: Io, path: []const u8) LookupError!void {
    if (path.len > std.fs.max_path_bytes) return error.NameTooLong;
    const file = (try get(io)).file;
    running = .{ .path = setPath(path), .file = file };
}

fn setPath(path: []const u8) [:0]const u8 {
    std.mem.copyForwards(u8, path_buffer[0..path.len], path);
    path_buffer[path.len] = 0;
    return path_buffer[0..path.len :0];
}

/// The path that an executable was started from, given the one that the system
/// reports for it now.
fn originalPath(io: Io, reported_path: []const u8) []const u8 {
    if (builtin.os.tag != .linux) return reported_path;
    const deleted_mark = " (deleted)";
    if (!std.mem.endsWith(u8, reported_path, deleted_mark)) return reported_path;
    // A file may really have such a name.
    if (Io.Dir.cwd().access(io, reported_path, .{})) return reported_path else |_| {}
    return reported_path[0 .. reported_path.len - deleted_mark.len];
}

test "the running executable is a file that can be read" {
    const executable = try get(testing.io);
    try testing.expect(std.fs.path.isAbsolute(executable.path));
    try testing.expectEqual(Io.File.Kind.file, (try executable.file.stat(testing.io)).kind);
    try testing.expectEqual(
        (try Io.Dir.cwd().statFile(testing.io, executable.path, .{})).inode,
        (try executable.file.stat(testing.io)).inode,
    );
    try Io.Dir.cwd().access(testing.io, executable.pathToStartAgain(), .{});
}

test "a process that zap has started keeps the path that it was given" {
    const looked_up = try get(testing.io);
    var looked_up_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const looked_up_path = looked_up_path_buffer[0..looked_up.path.len];
    @memcpy(looked_up_path, looked_up.path);
    defer wasStartedFrom(testing.io, looked_up_path) catch unreachable;

    try wasStartedFrom(testing.io, "/opt/zap/bin/zap");
    const executable = try get(testing.io);
    try testing.expectEqualStrings("/opt/zap/bin/zap", executable.path);
    try testing.expectEqual(looked_up.file.handle, executable.file.handle);
}

test "the mark of a replaced executable is not part of its path" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var tmp_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = tmp_path_buffer[0..try tmp_dir.dir.realPath(testing.io, &tmp_path_buffer)];
    var reported_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const reported_path = try std.fmt.bufPrint(&reported_path_buffer, "{s}/zap (deleted)", .{tmp_path});
    const path = reported_path[0 .. reported_path.len - " (deleted)".len];

    try testing.expectEqualStrings(path, originalPath(testing.io, path));
    try testing.expectEqualStrings(path, originalPath(testing.io, reported_path));
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "zap (deleted)", .data = "" });
    try testing.expectEqualStrings(reported_path, originalPath(testing.io, reported_path));
}
