//! What a build has read, and whether that still holds.
//!
//! A cached program vouches for what it was compiled from. Each thing that a
//! build reads is a `Dependency`: a file, the names in a directory, an
//! environment variable or the matches of a pattern, together with what the
//! build found there. It is recorded in the moment of reading and stays with
//! the text that is compiled. Nothing is read a second time to say what a
//! program was compiled from. So a file that is saved while the build runs
//! differs from the dependency on it, and the next build notices.

const std = @import("std");
const builtin = @import("builtin");
const directory_listing = @import("directory_listing.zig");
const env = @import("env.zig");
const glob = @import("glob.zig");

const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const testing = std.testing;

pub const ContentDigest = [Sha256.digest_length]u8;

pub fn contentDigest(content: []const u8) ContentDigest {
    var digest: ContentDigest = undefined;
    Sha256.hash(content, &digest, .{});
    return digest;
}

/// The digest of the content of `file`, from its start, wherever it has been
/// read before.
pub fn fileContentDigest(io: Io, file: Io.File, max_bytes: u64) (Io.File.ReadPositionalError || error{StreamTooLong})!ContentDigest {
    var hasher = Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var total_bytes: u64 = 0;
    while (true) {
        const bytes_read = try file.readPositional(io, &.{&buffer}, total_bytes);
        if (bytes_read == 0) break;
        total_bytes += bytes_read;
        if (total_bytes > max_bytes) return error.StreamTooLong;
        hasher.update(buffer[0..bytes_read]);
    }
    return hasher.finalResult();
}

/// What the file system says about a file without a look at its content.
pub const FileState = struct {
    size: u64,
    inode: u64,
    mtime_nanos: i128,
    ctime_nanos: i128,

    fn of(stat: Io.File.Stat) FileState {
        return .{
            .size = stat.size,
            .inode = @intCast(stat.inode),
            .mtime_nanos = stat.mtime.nanoseconds,
            .ctime_nanos = stat.ctime.nanoseconds,
        };
    }

    /// Whether the file was saved between the two looks at it. Another name,
    /// owner or permission of the file and its attributes only move its
    /// `ctime`. So does whoever writes to it and puts its old `mtime` back,
    /// which only the content tells.
    fn wasSaved(state: FileState, later: FileState) bool {
        return state.size != later.size or state.inode != later.inode or state.mtime_nanos != later.mtime_nanos;
    }
};

/// Every Zap file is smaller.
pub const source_file_limit: Io.Limit = .limited(10 * 1024 * 1024);

/// Which Zap files belong to a source root.
pub const SourceExtent = enum(u8) {
    /// Those in its directory and in the directories below it.
    tree,
    /// Only those in its directory. The directory of a whole project holds
    /// anything else below it: caches, output, other projects.
    directory,
};

/// How something that a build has read differs now.
pub const Change = enum {
    file_missing,
    file_unexpectedly_present,
    file_not_regular,
    file_content_changed,
    directory_presence_changed,
    directory_listing_changed,
    source_files_changed,
    env_presence_changed,
    env_value_changed,
    glob_result_changed,
    /// What a program has seen of itself can only be compared while it is
    /// compiled.
    reflection_unavailable,
};

/// What it took to look at dependencies again.
pub const CheckStats = struct {
    file_stats_checked: usize = 0,
    files_hashed: usize = 0,
};

pub const CheckError = std.mem.Allocator.Error || Io.Dir.StatFileError || Io.File.OpenError ||
    Io.File.ReadPositionalError || Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.AccessError ||
    error{StreamTooLong};

/// Something that a build has read, and what it found.
pub const Dependency = union(enum) {
    file: struct {
        path: []const u8,
        /// Null when there was no such file.
        content_digest: ?ContentDigest,
        /// As long as the file is in this state, it has this content. Null
        /// when only the content can tell (`Reader.provenState`).
        state: ?FileState = null,
    },
    directory: struct {
        path: []const u8,
        /// Null when there was no such directory.
        listing_hash: ?u64,
    },
    /// Which Zap files a source root has. Its directories do not count: builds
    /// and programs leave some everywhere.
    source_files: struct {
        path: []const u8,
        extent: SourceExtent,
        /// Null when there was no such directory.
        names_hash: ?u64,
    },
    env_var: struct {
        name: []const u8,
        value_hash: u64,
        present: bool,
    },
    glob: struct {
        pattern: []const u8,
        result_hash: u64,
    },
    reflected_struct: struct {
        struct_name: []const u8,
        interface_hash: u64,
    },
    reflected_source: struct {
        paths: []const []const u8,
        graph_hash: u64,
    },

    fn ofListing(path: []const u8, entries: ?[]const Io.Dir.Entry) Dependency {
        return .{ .directory = .{
            .path = path,
            .listing_hash = if (entries) |present| hashEntries(present) else null,
        } };
    }

    pub fn ofVariable(name: []const u8, value: ?[]const u8) Dependency {
        return .{ .env_var = .{
            .name = name,
            .value_hash = if (value) |present_value| std.hash.Wyhash.hash(0, present_value) else 0,
            .present = value != null,
        } };
    }

    pub fn ofMatches(pattern: []const u8, matches: []const []const u8) Dependency {
        return .{ .glob = .{ .pattern = pattern, .result_hash = hashNames(matches) } };
    }

    /// The file, directory, variable or pattern, for a message.
    pub fn subject(dependency: Dependency) []const u8 {
        return switch (dependency) {
            .file => |file| file.path,
            .directory => |directory| directory.path,
            .source_files => |source_files| source_files.path,
            .env_var => |variable| variable.name,
            .glob => |matches| matches.pattern,
            .reflected_struct => |reflected| reflected.struct_name,
            .reflected_source => |reflected| if (reflected.paths.len > 0) reflected.paths[0] else "",
        };
    }

    /// How the thing differs now from what the build found, or null when it
    /// does not.
    pub fn change(
        dependency: Dependency,
        allocator: std.mem.Allocator,
        io: Io,
        maybe_stats: ?*CheckStats,
    ) CheckError!?Change {
        switch (dependency) {
            .file => |file| {
                // Not by opening it: that would wait for a writer if it has
                // become a FIFO.
                const stat = Io.Dir.cwd().statFile(io, file.path, .{}) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => return if (file.content_digest == null) null else .file_missing,
                    else => |stat_err| return stat_err,
                };
                if (maybe_stats) |stats| stats.file_stats_checked += 1;
                const expected_digest = file.content_digest orelse return .file_unexpectedly_present;
                if (stat.kind != .file) return .file_not_regular;
                if (file.state) |state| {
                    if (std.meta.eql(state, FileState.of(stat))) return null;
                }

                const opened_file = Io.Dir.cwd().openFile(io, file.path, .{}) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => return .file_missing,
                    else => |open_err| return open_err,
                };
                defer opened_file.close(io);
                const digest = try fileContentDigest(io, opened_file, std.math.maxInt(u64));
                if (maybe_stats) |stats| stats.files_hashed += 1;
                return if (std.mem.eql(u8, &digest, &expected_digest)) null else .file_content_changed;
            },
            .directory => |directory| {
                const listing = listNames(allocator, io, directory.path) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => return if (directory.listing_hash == null) null else .directory_presence_changed,
                    else => |list_err| return list_err,
                };
                defer listing.deinit();
                const expected_hash = directory.listing_hash orelse return .directory_presence_changed;
                return if (hashEntries(listing.entries) == expected_hash) null else .directory_listing_changed;
            },
            .source_files => |expected| {
                var reader: Reader = .initUnkept(allocator, io);
                defer reader.deinit();
                const names_hash = (try reader.sourceRoot(expected.path, expected.extent)).dependency.source_files.names_hash;
                if ((names_hash == null) != (expected.names_hash == null)) return .directory_presence_changed;
                return if (std.meta.eql(names_hash, expected.names_hash)) null else .source_files_changed;
            },
            .env_var => |variable| {
                const now = ofVariable(variable.name, env.getenvRuntime(variable.name)).env_var;
                if (now.present != variable.present) return .env_presence_changed;
                return if (now.value_hash == variable.value_hash) null else .env_value_changed;
            },
            .glob => |expected| {
                const matches = try glob.collect(allocator, io, expected.pattern, .{});
                defer glob.freeMatches(allocator, matches);
                return if (hashNames(matches) == expected.result_hash) null else .glob_result_changed;
            },
            .reflected_struct, .reflected_source => return .reflection_unavailable,
        }
    }

    /// Whether both are about the same thing, whatever was found there.
    fn sameSubject(dependency: Dependency, other: Dependency) bool {
        if (std.meta.activeTag(dependency) != std.meta.activeTag(other)) return false;
        return switch (dependency) {
            .source_files => |source_files| source_files.extent == other.source_files.extent and
                std.mem.eql(u8, source_files.path, other.source_files.path),
            .reflected_source => |reflected| {
                if (reflected.paths.len != other.reflected_source.paths.len) return false;
                for (reflected.paths, other.reflected_source.paths) |path, other_path| {
                    if (!std.mem.eql(u8, path, other_path)) return false;
                }
                return true;
            },
            else => std.mem.eql(u8, dependency.subject(), other.subject()),
        };
    }

    /// Whether both have found the same.
    fn sameFinding(dependency: Dependency, other: Dependency) bool {
        return switch (dependency) {
            .file => |file| std.meta.eql(file.content_digest, other.file.content_digest),
            .directory => |directory| std.meta.eql(directory.listing_hash, other.directory.listing_hash),
            .source_files => |source_files| std.meta.eql(source_files.names_hash, other.source_files.names_hash),
            .env_var => |variable| variable.present == other.env_var.present and
                variable.value_hash == other.env_var.value_hash,
            .glob => |matches| matches.result_hash == other.glob.result_hash,
            .reflected_struct => |reflected| reflected.interface_hash == other.reflected_struct.interface_hash,
            .reflected_source => |reflected| reflected.graph_hash == other.reflected_source.graph_hash,
        };
    }

    /// A deep copy, to be released with `deinitOwned`.
    pub fn cloneOwned(dependency: Dependency, allocator: std.mem.Allocator) std.mem.Allocator.Error!Dependency {
        var clone = dependency;
        switch (clone) {
            .file => |*file| file.path = try allocator.dupe(u8, file.path),
            .directory => |*directory| directory.path = try allocator.dupe(u8, directory.path),
            .source_files => |*source_files| source_files.path = try allocator.dupe(u8, source_files.path),
            .env_var => |*variable| variable.name = try allocator.dupe(u8, variable.name),
            .glob => |*matches| matches.pattern = try allocator.dupe(u8, matches.pattern),
            .reflected_struct => |*reflected| reflected.struct_name = try allocator.dupe(u8, reflected.struct_name),
            .reflected_source => |*reflected| {
                const paths = try allocator.alloc([]const u8, reflected.paths.len);
                var path_count: usize = 0;
                errdefer {
                    for (paths[0..path_count]) |path| allocator.free(path);
                    allocator.free(paths);
                }
                for (reflected.paths) |path| {
                    paths[path_count] = try allocator.dupe(u8, path);
                    path_count += 1;
                }
                reflected.paths = paths;
            },
        }
        return clone;
    }

    pub fn deinitOwned(dependency: Dependency, allocator: std.mem.Allocator) void {
        switch (dependency) {
            .reflected_source => |reflected| {
                for (reflected.paths) |path| allocator.free(path);
                allocator.free(reflected.paths);
            },
            else => allocator.free(dependency.subject()),
        }
    }

    const Tag = std.meta.Tag(Dependency);

    /// Writes the dependency in the form that `read` takes. `writer` has the
    /// `writeAll`, `writeByte` and `writeInt` of `std.Io.Writer`.
    pub fn write(dependency: Dependency, writer: anytype) !void {
        try writer.writeByte(@intFromEnum(std.meta.activeTag(dependency)));
        switch (dependency) {
            .file => |file| {
                try writeString(writer, file.path);
                try writer.writeByte(@intFromBool(file.content_digest != null));
                if (file.content_digest) |digest| try writer.writeAll(&digest);
                try writer.writeByte(@intFromBool(file.state != null));
                if (file.state) |state| {
                    try writer.writeInt(u64, state.size, .little);
                    try writer.writeInt(u64, state.inode, .little);
                    try writer.writeInt(i128, state.mtime_nanos, .little);
                    try writer.writeInt(i128, state.ctime_nanos, .little);
                }
            },
            .directory => |directory| {
                try writeString(writer, directory.path);
                try writer.writeByte(@intFromBool(directory.listing_hash != null));
                if (directory.listing_hash) |hash| try writer.writeInt(u64, hash, .little);
            },
            .source_files => |source_files| {
                try writeString(writer, source_files.path);
                try writer.writeByte(@intFromEnum(source_files.extent));
                try writer.writeByte(@intFromBool(source_files.names_hash != null));
                if (source_files.names_hash) |hash| try writer.writeInt(u64, hash, .little);
            },
            .env_var => |variable| {
                try writeString(writer, variable.name);
                try writer.writeInt(u64, variable.value_hash, .little);
                try writer.writeByte(@intFromBool(variable.present));
            },
            .glob => |matches| {
                try writeString(writer, matches.pattern);
                try writer.writeInt(u64, matches.result_hash, .little);
            },
            .reflected_struct => |reflected| {
                try writeString(writer, reflected.struct_name);
                try writer.writeInt(u64, reflected.interface_hash, .little);
            },
            .reflected_source => |reflected| {
                try writer.writeInt(u32, @intCast(reflected.paths.len), .little);
                for (reflected.paths) |path| try writeString(writer, path);
                try writer.writeInt(u64, reflected.graph_hash, .little);
            },
        }
    }

    pub const ReadError = std.mem.Allocator.Error || error{
        /// The bytes are not what `write` has written.
        InvalidDependency,
    };

    /// Reads what `write` has written. The result is owned by the caller
    /// (`deinitOwned`).
    pub fn read(allocator: std.mem.Allocator, reader: *Io.Reader) ReadError!Dependency {
        const tag = std.enums.fromInt(Tag, try takeByte(reader)) orelse return error.InvalidDependency;
        switch (tag) {
            .file => {
                const path = try takeString(allocator, reader);
                errdefer allocator.free(path);
                const content_digest: ?ContentDigest = if (try takeBool(reader))
                    (reader.takeArray(Sha256.digest_length) catch return error.InvalidDependency).*
                else
                    null;
                const state: ?FileState = if (try takeBool(reader)) .{
                    .size = try takeInt(u64, reader),
                    .inode = try takeInt(u64, reader),
                    .mtime_nanos = try takeInt(i128, reader),
                    .ctime_nanos = try takeInt(i128, reader),
                } else null;
                return .{ .file = .{ .path = path, .content_digest = content_digest, .state = state } };
            },
            .directory => {
                const path = try takeString(allocator, reader);
                errdefer allocator.free(path);
                const listing_hash: ?u64 = if (try takeBool(reader)) try takeInt(u64, reader) else null;
                return .{ .directory = .{ .path = path, .listing_hash = listing_hash } };
            },
            .source_files => {
                const path = try takeString(allocator, reader);
                errdefer allocator.free(path);
                const extent = std.enums.fromInt(SourceExtent, try takeByte(reader)) orelse return error.InvalidDependency;
                const names_hash: ?u64 = if (try takeBool(reader)) try takeInt(u64, reader) else null;
                return .{ .source_files = .{ .path = path, .extent = extent, .names_hash = names_hash } };
            },
            .env_var => {
                const name = try takeString(allocator, reader);
                errdefer allocator.free(name);
                const value_hash = try takeInt(u64, reader);
                return .{ .env_var = .{ .name = name, .value_hash = value_hash, .present = try takeBool(reader) } };
            },
            .glob => {
                const pattern = try takeString(allocator, reader);
                errdefer allocator.free(pattern);
                return .{ .glob = .{ .pattern = pattern, .result_hash = try takeInt(u64, reader) } };
            },
            .reflected_struct => {
                const struct_name = try takeString(allocator, reader);
                errdefer allocator.free(struct_name);
                return .{ .reflected_struct = .{ .struct_name = struct_name, .interface_hash = try takeInt(u64, reader) } };
            },
            .reflected_source => {
                var paths: std.ArrayListUnmanaged([]const u8) = .empty;
                errdefer {
                    for (paths.items) |path| allocator.free(path);
                    paths.deinit(allocator);
                }
                for (0..try takeInt(u32, reader)) |_| {
                    const path = try takeString(allocator, reader);
                    errdefer allocator.free(path);
                    try paths.append(allocator, path);
                }
                const graph_hash = try takeInt(u64, reader);
                return .{ .reflected_source = .{ .paths = try paths.toOwnedSlice(allocator), .graph_hash = graph_hash } };
            },
        }
    }

    fn writeString(writer: anytype, string: []const u8) !void {
        try writer.writeInt(u32, @intCast(string.len), .little);
        try writer.writeAll(string);
    }

    fn takeByte(reader: *Io.Reader) ReadError!u8 {
        return reader.takeByte() catch return error.InvalidDependency;
    }

    fn takeBool(reader: *Io.Reader) ReadError!bool {
        return switch (try takeByte(reader)) {
            0 => false,
            1 => true,
            else => error.InvalidDependency,
        };
    }

    fn takeInt(comptime Int: type, reader: *Io.Reader) ReadError!Int {
        return reader.takeInt(Int, .little) catch return error.InvalidDependency;
    }

    fn takeString(allocator: std.mem.Allocator, reader: *Io.Reader) ReadError![]const u8 {
        const length = try takeInt(u32, reader);
        return allocator.dupe(u8, reader.take(length) catch return error.InvalidDependency);
    }
};

/// Adds `dependency` unless the list says the same already. Two findings about
/// one thing both stay: they cannot both hold, so nothing relies on that list.
pub fn appendDependency(
    allocator: std.mem.Allocator,
    dependencies: *std.ArrayListUnmanaged(Dependency),
    dependency: Dependency,
) std.mem.Allocator.Error!void {
    for (dependencies.items) |existing| {
        if (existing.sameSubject(dependency) and existing.sameFinding(dependency)) return;
    }
    try dependencies.append(allocator, dependency);
}

pub fn cloneDependencies(
    allocator: std.mem.Allocator,
    dependencies: []const Dependency,
) std.mem.Allocator.Error![]const Dependency {
    var clones: std.ArrayListUnmanaged(Dependency) = try .initCapacity(allocator, dependencies.len);
    errdefer {
        for (clones.items) |clone| clone.deinitOwned(allocator);
        clones.deinit(allocator);
    }
    for (dependencies) |dependency| clones.appendAssumeCapacity(try dependency.cloneOwned(allocator));
    return clones.toOwnedSlice(allocator);
}

/// Releases what `cloneDependencies` has returned.
pub fn deinitDependencies(allocator: std.mem.Allocator, dependencies: []const Dependency) void {
    for (dependencies) |dependency| dependency.deinitOwned(allocator);
    allocator.free(dependencies);
}

/// Writes `dependencies` in the form that `readDependencies` takes. See
/// `Dependency.write` for `writer`.
pub fn writeDependencies(dependencies: []const Dependency, writer: anytype) !void {
    try writer.writeInt(u32, @intCast(dependencies.len), .little);
    for (dependencies) |dependency| try dependency.write(writer);
}

/// Reads what `writeDependencies` has written. The result is released with
/// `deinitDependencies`.
pub fn readDependencies(allocator: std.mem.Allocator, reader: *Io.Reader) Dependency.ReadError![]const Dependency {
    var dependencies: std.ArrayListUnmanaged(Dependency) = .empty;
    errdefer {
        for (dependencies.items) |dependency| dependency.deinitOwned(allocator);
        dependencies.deinit(allocator);
    }
    for (0..try Dependency.takeInt(u32, reader)) |_| {
        const dependency = try Dependency.read(allocator, reader);
        errdefer dependency.deinitOwned(allocator);
        try dependencies.append(allocator, dependency);
    }
    return dependencies.toOwnedSlice(allocator);
}

/// Reads for one build, and records what it reads.
///
/// Each file and directory is read once: whoever asks again gets what was
/// there the first time. So all of the build works with the same text, also
/// when a file is saved meanwhile. What a reader returns lives as long as the
/// reader.
pub const Reader = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    /// The time by the clock of the file system before anything was read. Null
    /// when nobody keeps the dependencies.
    began_nanos: ?i128,
    files: std.StringHashMapUnmanaged(FileRead) = .empty,
    /// What is in a directory, or why there is nothing.
    directories: std.StringHashMapUnmanaged(error{ FileNotFound, NotDir }![]const Io.Dir.Entry) = .empty,
    /// By extent and path.
    source_roots: [std.enums.values(SourceExtent).len]std.StringHashMapUnmanaged(SourceRoot) = @splat(.empty),
    /// Everything that was read, each thing once.
    dependencies: std.ArrayListUnmanaged(Dependency) = .empty,
    /// What compile-time code has read, in this order. Whether a program has
    /// such inputs, and which, is only known once it has been compiled.
    compile_time: std.ArrayListUnmanaged(Dependency) = .empty,
    /// The files that the Zig compiler reads by itself (`readFileForZig`).
    for_zig: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Whoever wants to know what a part of the build depends on puts a list
    /// here for that long. On it goes all that the part asks for, also what
    /// has been read before.
    witness: ?*std.ArrayListUnmanaged(Dependency) = null,

    const FileRead = struct {
        /// Null when there was no such file.
        content: ?[]const u8,
        /// What the file system said about the file right before.
        state: ?FileState,
        dependency_index: usize,
    };

    const SourceRoot = struct {
        /// Every Zap file, and everything that can lead to one, relative to the
        /// root and in the order of the names.
        entries: []const Io.Dir.Entry,
        /// Holds the hash of `entries`.
        dependency: Dependency,
    };

    pub const InitError = std.mem.Allocator.Error || Io.Dir.CreateDirPathOpenError || Io.File.OpenError || Io.File.StatError;
    pub const ReadFileError = Io.Dir.ReadFileAllocError || Io.File.StatError;
    pub const ListError = std.mem.Allocator.Error || Io.Dir.OpenError || Io.Dir.Iterator.Error;

    /// A reader for a build that keeps its caches in `cache_directory`.
    pub fn init(allocator: std.mem.Allocator, io: Io, cache_directory: []const u8) InitError!Reader {
        return .{
            .arena = .init(allocator),
            .io = io,
            .began_nanos = try fileSystemTime(io, cache_directory),
        };
    }

    /// A reader for an evaluation whose dependencies nobody keeps.
    pub fn initUnkept(allocator: std.mem.Allocator, io: Io) Reader {
        return .{ .arena = .init(allocator), .io = io, .began_nanos = null };
    }

    pub fn deinit(reader: *Reader) void {
        reader.arena.deinit();
        reader.* = undefined;
    }

    /// Forgets everything, so that another build reads it anew.
    pub fn restart(reader: *Reader, cache_directory: []const u8) InitError!void {
        const restarted: Reader = try .init(reader.arena.child_allocator, reader.io, cache_directory);
        reader.deinit();
        reader.* = restarted;
    }

    /// The content of the file at `path`. That there is none is recorded too,
    /// unless a listing says so already.
    pub fn readFile(reader: *Reader, path: []const u8, limit: Io.Limit) ReadFileError![]const u8 {
        const result = reader.readFileOnce(path, limit);
        if (reader.witness != null) {
            if (try reader.fileDependency(path)) |dependency| try reader.tellWitness(dependency);
        }
        return result;
    }

    fn tellWitness(reader: *Reader, dependency: Dependency) std.mem.Allocator.Error!void {
        const witness = reader.witness orelse return;
        try appendDependency(reader.arena.allocator(), witness, dependency);
    }

    fn readFileOnce(reader: *Reader, path: []const u8, limit: Io.Limit) ReadFileError![]const u8 {
        const allocator = reader.arena.allocator();
        const key = try withoutCurrentDirectories(allocator, path);
        if (reader.files.get(key)) |read| {
            const content = read.content orelse return error.FileNotFound;
            return if (limit.toInt()) |max_bytes| if (content.len >= max_bytes) error.StreamTooLong else content else content;
        }
        if (reader.sourceRootShowsAbsence(key)) return error.FileNotFound;

        const file = Io.Dir.cwd().openFile(reader.io, path, .{}) catch |err| {
            if (err == error.FileNotFound or err == error.NotDir) try reader.recordFile(key, null, null);
            return err;
        };
        defer file.close(reader.io);
        // First the state and then the content: whoever saves the file in
        // between, or while it is read, puts it into another state.
        const stat = try file.stat(reader.io);
        var file_reader = file.reader(reader.io, &.{});
        const content = file_reader.interface.allocRemaining(allocator, limit) catch |err| switch (err) {
            error.ReadFailed => return file_reader.err.?,
            error.OutOfMemory, error.StreamTooLong => |read_err| return read_err,
        };
        try reader.recordFile(key, content, if (stat.kind == .file) .of(stat) else null);
        return content;
    }

    /// Reads a file that the Zig compiler will read by itself, because it
    /// compiles the file where that lies. Ask for `changeUnderZig` once the
    /// compiler is done.
    pub fn readFileForZig(reader: *Reader, path: []const u8) ReadFileError![]const u8 {
        const allocator = reader.arena.allocator();
        const content = try reader.readFile(path, .unlimited);
        try reader.for_zig.append(allocator, try withoutCurrentDirectories(allocator, path));
        return content;
    }

    /// `readFileForZig` for each file whose name ends in `suffix`, in the
    /// directory at `path` and below it.
    pub fn readTreeForZig(reader: *Reader, path: []const u8, suffix: []const u8) (ReadFileError || ListError)!void {
        const allocator = reader.arena.allocator();
        for (try reader.listDirectory(path)) |entry| {
            const entry_path = try std.fs.path.join(allocator, &.{ path, entry.name });
            switch (entry.kind) {
                .directory => try reader.readTreeForZig(entry_path, suffix),
                .file => if (std.mem.endsWith(u8, entry.name, suffix)) {
                    _ = try reader.readFileForZig(entry_path);
                },
                else => {},
            }
        }
    }

    /// A file that is not as this build has read it any more, so that the Zig
    /// compiler may have read something else. Null when there is none.
    pub fn changeUnderZig(reader: *Reader) CheckError!?Dependency {
        for (reader.for_zig.items) |key| {
            const dependency = reader.dependencies.items[reader.files.get(key).?.dependency_index];
            if (!try reader.isUntouched(reader.arena.allocator(), dependency)) return dependency;
        }
        return null;
    }

    /// What this build has read and what is not as it was then: the files,
    /// directories and patterns, for a watch session. They live as long as the
    /// reader; the caller frees the slice.
    pub fn touchedSubjects(reader: *const Reader, allocator: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        var touched: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer touched.deinit(allocator);
        for (reader.dependencies.items) |dependency| {
            const untouched = reader.isUntouched(allocator, dependency) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // It could be read before.
                else => false,
            };
            if (!untouched) try touched.append(allocator, dependency.subject());
        }
        return touched.toOwnedSlice(allocator);
    }

    /// Whether the thing is as this build has found it. A file that somebody
    /// has saved since is not, whatever is in it now: it can have had another
    /// content meanwhile.
    fn isUntouched(reader: *const Reader, allocator: std.mem.Allocator, dependency: Dependency) CheckError!bool {
        if (dependency == .file) if (reader.files.get(dependency.file.path).?.state) |state| {
            const stat = Io.Dir.cwd().statFile(reader.io, dependency.file.path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return false,
                else => |stat_err| return stat_err,
            };
            if (state.wasSaved(.of(stat))) return false;
        };
        return try dependency.change(allocator, reader.io, null) == null;
    }

    /// The names in the directory at `path`, sorted. The build depends on each.
    pub fn listDirectory(reader: *Reader, path: []const u8) ListError![]const Io.Dir.Entry {
        const allocator = reader.arena.allocator();
        const listing = reader.directoryEntries(path);
        const entries: ?[]const Io.Dir.Entry = listing catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => |list_err| return list_err,
        };
        const dependency: Dependency = .ofListing(try withoutCurrentDirectories(allocator, path), entries);
        try appendDependency(allocator, &reader.dependencies, dependency);
        try reader.tellWitness(dependency);
        return listing;
    }

    /// What is in the directory at `path`, sorted. The caller records what the
    /// build depends on.
    fn directoryEntries(reader: *Reader, path: []const u8) ListError![]const Io.Dir.Entry {
        const allocator = reader.arena.allocator();
        const key = try withoutCurrentDirectories(allocator, path);
        if (reader.directories.get(key)) |entries| return entries;

        const listing = listNames(allocator, reader.io, path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => |missing| {
                try reader.directories.put(allocator, key, missing);
                return missing;
            },
            else => |list_err| return list_err,
        };
        try reader.directories.put(allocator, key, listing.entries);
        return listing.entries;
    }

    /// The Zap files in the directory at `path`, as far as `extent` goes, in the
    /// order of the names. Whoever wants the ones behind a link has to name them.
    pub fn sourceFiles(reader: *Reader, path: []const u8, extent: SourceExtent) ListError![]const []const u8 {
        const allocator = reader.arena.allocator();
        const root = try reader.presentSourceRoot(path, extent);
        var source_files: std.ArrayListUnmanaged([]const u8) = .empty;
        for (root.entries) |entry| {
            if (entry.kind == .file) try source_files.append(allocator, try std.fs.path.join(allocator, &.{ path, entry.name }));
        }
        return source_files.items;
    }

    /// The directories in the source root at `path` that hold a Zap file, or
    /// something that can lead to one, at any depth. The build depends on those
    /// and not on others, so whoever keeps this list notices when it changes.
    pub fn sourceDirectories(reader: *Reader, path: []const u8) ListError![]const []const u8 {
        const root = try reader.presentSourceRoot(path, .tree);
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        for (root.entries) |entry| {
            const name = entry.name[0 .. std.mem.indexOfScalar(u8, entry.name, std.fs.path.sep) orelse continue];
            // The entries of a directory follow each other.
            if (names.items.len > 0 and std.mem.eql(u8, name, names.getLast())) continue;
            try names.append(reader.arena.allocator(), name);
        }
        return names.items;
    }

    /// `sourceRoot`, or the reason why there is none.
    fn presentSourceRoot(reader: *Reader, path: []const u8, extent: SourceExtent) ListError!SourceRoot {
        const root = try reader.sourceRoot(path, extent);
        _ = try reader.directoryEntries(path);
        return root;
    }

    /// What this build has found in the source root at `path`, on which it
    /// depends from now on.
    fn sourceRoot(reader: *Reader, path: []const u8, extent: SourceExtent) ListError!SourceRoot {
        const allocator = reader.arena.allocator();
        const key = try withoutCurrentDirectories(allocator, path);
        const roots = &reader.source_roots[@intFromEnum(extent)];
        if (roots.get(key)) |root| {
            try reader.tellWitness(root.dependency);
            return root;
        }

        var entries: std.ArrayListUnmanaged(Io.Dir.Entry) = .empty;
        const exists = if (reader.appendSources(&entries, path, "", extent)) true else |err| switch (err) {
            error.FileNotFound, error.NotDir => false,
            else => |list_err| return list_err,
        };
        const root: SourceRoot = .{
            .entries = entries.items,
            .dependency = .{ .source_files = .{
                .path = key,
                .extent = extent,
                .names_hash = if (exists) hashEntries(entries.items) else null,
            } },
        };
        try roots.put(allocator, key, root);
        try reader.dependencies.append(allocator, root.dependency);
        try reader.tellWitness(root.dependency);
        return root;
    }

    /// Finds everything in the directory `directory_name` of the source root
    /// that is a Zap file or can lead to one.
    fn appendSources(
        reader: *Reader,
        sources: *std.ArrayListUnmanaged(Io.Dir.Entry),
        root_path: []const u8,
        directory_name: []const u8,
        extent: SourceExtent,
    ) ListError!void {
        const allocator = reader.arena.allocator();
        for (try reader.directoryEntries(try std.fs.path.join(allocator, &.{ root_path, directory_name }))) |entry| {
            if (isHidden(entry.name)) continue;
            const name = try std.fs.path.join(allocator, &.{ directory_name, entry.name });
            if (entry.kind == .directory) {
                if (extent == .tree) reader.appendSources(sources, root_path, name, extent) catch |err| switch (err) {
                    // Somebody has just deleted it.
                    error.FileNotFound, error.NotDir => {},
                    else => |list_err| return list_err,
                };
                continue;
            }
            const can_be_directory = entry.kind == .sym_link or entry.kind == .unknown;
            if (!isZapFile(name) and !(can_be_directory and extent == .tree)) continue;
            try sources.append(allocator, .{ .name = name, .kind = entry.kind, .inode = entry.inode });
        }
    }

    /// Whether what this build has found in a source root shows that there is no
    /// file at `path`. Then nobody has to look, and the build depends on that
    /// source root instead of on the missing file.
    fn sourceRootShowsAbsence(reader: *const Reader, path: []const u8) bool {
        if (!isZapFile(path)) return false;
        var root = std.fs.path.dirname(path) orelse ".";
        var is_parent = true;
        while (true) : (is_parent = false) {
            for (std.enums.values(SourceExtent)) |extent| {
                const source_root = reader.source_roots[@intFromEnum(extent)].get(root) orelse continue;
                if (source_root.dependency.source_files.names_hash == null) return true;
                if ((extent == .tree or is_parent) and reader.listingsShowAbsence(root, path)) return true;
            }
            if (std.mem.eql(u8, root, ".") or std.mem.eql(u8, std.fs.path.basename(root), "..")) return false;
            root = std.fs.path.dirname(root) orelse if (std.fs.path.isAbsolute(root)) return false else ".";
        }
    }

    /// Whether one of the names on the way from the directory `root` to `path`
    /// is not where it should be.
    fn listingsShowAbsence(reader: *const Reader, root: []const u8, path: []const u8) bool {
        var directory = root;
        const first_name = if (std.mem.eql(u8, root, ".")) 0 else root.len;
        var names = std.mem.tokenizeScalar(u8, path[first_name..], '/');
        while (names.next()) |name| {
            if (isHidden(name)) return false;
            const entries = (reader.directories.get(directory) orelse return false) catch return true;
            const entry = for (entries) |entry| {
                if (mayBeOneName(entry.name, name)) break entry;
            } else return true;
            if (entry.kind != .directory or !std.mem.eql(u8, entry.name, name)) return false;
            directory = path[0 .. first_name + names.index];
        }
        return false;
    }

    /// This build has just written `content` to `path`. It knows the content
    /// of that file then, and nothing that was read there counts any more.
    pub fn recordWrittenFile(reader: *Reader, path: []const u8, content: []const u8) std.mem.Allocator.Error!void {
        const allocator = reader.arena.allocator();
        const key = try withoutCurrentDirectories(allocator, path);
        const owned_content = try allocator.dupe(u8, content);
        const read = reader.files.getPtr(key) orelse return reader.recordFile(key, owned_content, null);
        const dependency: Dependency = .{ .file = .{ .path = key, .content_digest = contentDigest(content) } };
        read.content = owned_content;
        read.state = null;
        reader.dependencies.items[read.dependency_index] = dependency;
        if (reader.witness) |witness| for (witness.items) |*seen| {
            if (seen.sameSubject(dependency)) seen.* = dependency;
        };
    }

    /// What this build has found in place of the file at `path`. Null when it
    /// has not looked.
    pub fn fileDependency(reader: *Reader, path: []const u8) std.mem.Allocator.Error!?Dependency {
        const key = try withoutCurrentDirectories(reader.arena.allocator(), path);
        if (reader.files.get(key)) |read| return reader.dependencies.items[read.dependency_index];
        return if (reader.sourceRootShowsAbsence(key)) .{ .file = .{ .path = key, .content_digest = null } } else null;
    }

    /// `readFile` for compile-time code.
    pub fn readFileAtCompileTime(reader: *Reader, path: []const u8, limit: Io.Limit) ReadFileError![]const u8 {
        const result = reader.readFile(path, limit);
        if (try reader.fileDependency(path)) |dependency| try reader.recordAtCompileTime(dependency);
        return result;
    }

    /// The paths that match `pattern`.
    pub fn match(reader: *Reader, pattern: []const u8) CheckError![]const []const u8 {
        const allocator = reader.arena.allocator();
        const matches = try glob.collect(allocator, reader.io, pattern, .{});
        const dependency: Dependency = .ofMatches(try allocator.dupe(u8, pattern), matches);
        try appendDependency(allocator, &reader.dependencies, dependency);
        try reader.tellWitness(dependency);
        return matches;
    }

    /// `match` for compile-time code.
    pub fn matchAtCompileTime(reader: *Reader, pattern: []const u8) CheckError![]const []const u8 {
        const matches = try reader.match(pattern);
        try reader.recordAtCompileTime(.ofMatches(try reader.arena.allocator().dupe(u8, pattern), matches));
        return matches;
    }

    /// The value of the environment variable `name`.
    pub fn variable(reader: *Reader, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
        const allocator = reader.arena.allocator();
        const value = env.getenvRuntime(name);
        const dependency: Dependency = .ofVariable(try allocator.dupe(u8, name), value);
        try appendDependency(allocator, &reader.dependencies, dependency);
        try reader.tellWitness(dependency);
        return value;
    }

    /// `variable` for compile-time code.
    pub fn variableAtCompileTime(reader: *Reader, name: []const u8) std.mem.Allocator.Error!?[]const u8 {
        const value = try reader.variable(name);
        try reader.recordAtCompileTime(.ofVariable(try reader.arena.allocator().dupe(u8, name), value));
        return value;
    }

    fn recordAtCompileTime(reader: *Reader, dependency: Dependency) std.mem.Allocator.Error!void {
        try appendDependency(reader.arena.allocator(), &reader.compile_time, dependency);
    }

    pub const TakeOverError = CheckError || ReadFileError || ListError;

    /// Whether all of `dependencies`, which an earlier evaluation had, hold for
    /// this build. It reads what it takes to tell, so if they hold, they are
    /// now dependencies of this build as well: it uses the result of that
    /// evaluation. Reflected ones are left to the caller.
    pub fn takeOver(reader: *Reader, dependencies: []const Dependency) TakeOverError!bool {
        for (dependencies) |dependency| {
            if (!try reader.finds(dependency)) return false;
        }
        return true;
    }

    /// `takeOver` for the result of compile-time code.
    pub fn takeOverAtCompileTime(reader: *Reader, dependencies: []const Dependency) TakeOverError!bool {
        if (!try reader.takeOver(dependencies)) return false;
        for (dependencies) |dependency| switch (dependency) {
            .reflected_struct, .reflected_source => {},
            else => try reader.recordAtCompileTime(try dependency.cloneOwned(reader.arena.allocator())),
        };
        return true;
    }

    /// Whether this build finds what `dependency` says.
    fn finds(reader: *Reader, dependency: Dependency) TakeOverError!bool {
        switch (dependency) {
            .file => |expected| {
                _ = reader.readFile(expected.path, .unlimited) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => {},
                    error.IsDir => return false,
                    else => |read_err| return read_err,
                };
                return dependency.sameFinding((try reader.fileDependency(expected.path)).?);
            },
            .directory => |expected| {
                const entries: ?[]const Io.Dir.Entry = reader.listDirectory(expected.path) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => null,
                    else => |list_err| return list_err,
                };
                return dependency.sameFinding(.ofListing(expected.path, entries));
            },
            .source_files => |expected| return dependency.sameFinding((try reader.sourceRoot(expected.path, expected.extent)).dependency),
            .env_var => |expected| return dependency.sameFinding(.ofVariable(expected.name, try reader.variable(expected.name))),
            .glob => |expected| return dependency.sameFinding(.ofMatches(expected.pattern, try reader.match(expected.pattern))),
            .reflected_struct, .reflected_source => return true,
        }
    }

    fn recordFile(reader: *Reader, key: []const u8, content: ?[]const u8, state: ?FileState) std.mem.Allocator.Error!void {
        const allocator = reader.arena.allocator();
        try reader.files.put(allocator, key, .{
            .content = content,
            .state = state,
            .dependency_index = reader.dependencies.items.len,
        });
        try reader.dependencies.append(allocator, .{ .file = .{
            .path = key,
            .content_digest = if (content) |text| contentDigest(text) else null,
            .state = reader.provenState(state),
        } });
    }

    /// `state`, in which a file was right before it was read, if the file keeps
    /// its content for as long as it is in it. File times advance in steps. A
    /// file that is saved again within the same step, after it was read, stays
    /// in the same state. So its times must lie before the first moment in
    /// which it could be read.
    fn provenState(reader: *const Reader, maybe_state: ?FileState) ?FileState {
        const began_nanos = reader.began_nanos orelse return null;
        const state = maybe_state orelse return null;
        const last_change_nanos = @max(state.mtime_nanos, state.ctime_nanos);
        return if (last_change_nanos + coarsest_file_time_step_nanos < began_nanos) state else null;
    }
};

/// The steps in which FAT keeps the times of its files, the coarsest there
/// are. A file can lie on another file system than the caches, whose clock
/// `Reader.began_nanos` is.
const coarsest_file_time_step_nanos = 2 * std.time.ns_per_s;

/// The time by the clock of the file system that holds `directory`. It is not
/// always the clock of this system, and not as fine.
fn fileSystemTime(io: Io, directory: []const u8) Reader.InitError!i128 {
    var dir = try Io.Dir.cwd().createDirPathOpen(io, directory, .{});
    defer dir.close(io);
    var entropy: [8]u8 = undefined;
    io.random(&entropy);
    const name = "clock-" ++ std.fmt.bytesToHex(entropy, .lower);
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer {
        file.close(io);
        dir.deleteFile(io, name) catch {};
    }
    return (try file.stat(io)).mtime.nanoseconds;
}

/// `path` without the parts that say "here", which spell one file in several
/// ways ("./lib//a.zap" and "lib/a.zap").
fn withoutCurrentDirectories(allocator: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
    var parts: std.ArrayListUnmanaged(u8) = try .initCapacity(allocator, path.len + 1);
    errdefer parts.deinit(allocator);
    if (std.fs.path.isAbsolute(path)) parts.appendAssumeCapacity('/');
    var iterator = std.mem.tokenizeScalar(u8, path, '/');
    while (iterator.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (parts.items.len > 0 and parts.items[parts.items.len - 1] != '/') parts.appendAssumeCapacity('/');
        parts.appendSliceAssumeCapacity(part);
    }
    if (parts.items.len == 0) parts.appendAssumeCapacity('.');
    return parts.toOwnedSlice(allocator);
}

fn listNames(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
) Reader.ListError!directory_listing.SortedListing {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    return directory_listing.sorted(allocator, io, dir);
}

/// Whether the name belongs to a tool, and not to somebody's sources.
fn isHidden(name: []const u8) bool {
    return name[0] == '.';
}

fn isZapFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".zap");
}

/// Whether some file system finds the same file by both names. There are some
/// that ignore case, and some that ignore how Unicode composes a letter. Of two
/// names in ASCII, case is all that they can ignore.
fn mayBeOneName(name: []const u8, other_name: []const u8) bool {
    for ([_][]const u8{ name, other_name }) |spelling| {
        for (spelling) |byte| if (!std.ascii.isAscii(byte)) return true;
    }
    return std.ascii.eqlIgnoreCase(name, other_name);
}

fn hashEntries(entries: []const Io.Dir.Entry) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (entries) |entry| {
        hasher.update(&.{@intFromEnum(entry.kind)});
        hashName(&hasher, entry.name);
    }
    return hasher.final();
}

fn hashNames(names: []const []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (names) |name| hashName(&hasher, name);
    return hasher.final();
}

fn hashName(hasher: *std.hash.Wyhash, name: []const u8) void {
    const length: u64 = name.len;
    hasher.update(std.mem.asBytes(&length));
    hasher.update(name);
}

// ---------------------------------------------------------------------------
// Tests
//
// Time is virtual here: a file gets its times from `FileClockForTest`, so a
// test decides which saves share a step of the clock, and nothing waits.
// ---------------------------------------------------------------------------

/// The test Io with file times that only `tick` moves.
const FileClockForTest = struct {
    var vtable: Io.VTable = undefined;
    var now_nanos: i96 = undefined;
    var saved_nanos: std.AutoHashMapUnmanaged(Io.File.INode, i96) = undefined;
    /// The files that were changed in another way since, or in more ways.
    var changed_nanos: std.AutoHashMapUnmanaged(Io.File.INode, i96) = undefined;
    /// Runs once, after the next look at the state of an open file.
    var after_next_stat: ?*const fn () void = undefined;

    fn begin() Io {
        vtable = testing.io.vtable.*;
        vtable.fileStat = fileStat;
        vtable.dirStatFile = dirStatFile;
        now_nanos = 1_000 * std.time.ns_per_s;
        saved_nanos = .empty;
        changed_nanos = .empty;
        after_next_stat = null;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn end() void {
        saved_nanos.deinit(testing.allocator);
        changed_nanos.deinit(testing.allocator);
    }

    fn tick(seconds: i96) void {
        now_nanos += seconds * std.time.ns_per_s;
    }

    /// Writes the file at the present time.
    fn save(path: []const u8, content: []const u8) void {
        write(path, content);
        note(&saved_nanos, path);
        note(&changed_nanos, path);
    }

    /// Writes the file and puts back the time at which it was saved before, as
    /// `cp -p` does with the time of its source.
    fn saveWithOldTime(path: []const u8, content: []const u8) void {
        write(path, content);
        note(&changed_nanos, path);
    }

    /// Gives the file another name. To its times that is what another owner,
    /// other permissions or an attribute are.
    fn link(path: []const u8, other_path: []const u8) void {
        Io.Dir.hardLink(.cwd(), path, .cwd(), other_path, testing.io, .{}) catch @panic("could not link a file");
        note(&changed_nanos, path);
    }

    fn write(path: []const u8, content: []const u8) void {
        Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = content }) catch @panic("could not save a file");
    }

    fn note(times: *std.AutoHashMapUnmanaged(Io.File.INode, i96), path: []const u8) void {
        const stat = Io.Dir.cwd().statFile(testing.io, path, .{}) catch @panic("could not look at a file");
        times.put(testing.allocator, stat.inode, now_nanos) catch @panic("out of memory");
    }

    fn withVirtualTimes(stat: Io.File.Stat) Io.File.Stat {
        var virtual = stat;
        // A file that no test has saved was created now.
        virtual.mtime = .fromNanoseconds(saved_nanos.get(stat.inode) orelse now_nanos);
        virtual.ctime = .fromNanoseconds(changed_nanos.get(stat.inode) orelse now_nanos);
        return virtual;
    }

    fn fileStat(userdata: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
        const stat = withVirtualTimes(try testing.io.vtable.fileStat(userdata, file));
        if (after_next_stat) |hook| {
            after_next_stat = null;
            hook();
        }
        return stat;
    }

    fn dirStatFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, options: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
        return withVirtualTimes(try testing.io.vtable.dirStatFile(userdata, dir, sub_path, options));
    }
};

/// A directory with a build that reads in it.
const BuildForTest = struct {
    tmp_dir: testing.TmpDir,
    path_arena: std.heap.ArenaAllocator,
    root: []const u8,
    reader: Reader,

    fn begin() !BuildForTest {
        const io = FileClockForTest.begin();
        errdefer FileClockForTest.end();
        var tmp_dir = testing.tmpDir(.{});
        errdefer tmp_dir.cleanup();
        var path_arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer path_arena.deinit();
        const root = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", path_arena.allocator());
        return .{
            .tmp_dir = tmp_dir,
            .path_arena = path_arena,
            .root = root,
            .reader = try .init(testing.allocator, io, root),
        };
    }

    fn end(build: *BuildForTest) void {
        build.reader.deinit();
        build.path_arena.deinit();
        build.tmp_dir.cleanup();
        FileClockForTest.end();
    }

    /// A build that begins now, in the same directory.
    fn beginAgain(build: *BuildForTest) !void {
        const io = build.reader.io;
        build.reader.deinit();
        build.reader = try .init(testing.allocator, io, build.root);
    }

    fn pathTo(build: *BuildForTest, name: []const u8) ![]const u8 {
        return std.fs.path.join(build.path_arena.allocator(), &.{ build.root, name });
    }

    /// What a watch session finds touched since the build has read it.
    fn expectTouched(build: *BuildForTest, expected: []const []const u8) !void {
        const touched = try build.reader.touchedSubjects(testing.allocator);
        defer testing.allocator.free(touched);
        try testing.expectEqualDeep(expected, touched);
    }

    fn expectChange(build: *BuildForTest, dependency: Dependency, expected: ?Change, expected_files_hashed: usize) !void {
        var stats: CheckStats = .{};
        try testing.expectEqual(expected, try dependency.change(testing.allocator, build.reader.io, &stats));
        try testing.expectEqual(expected_files_hashed, stats.files_hashed);
    }
};

test "a file that is saved after a build has read it has changed" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("app.zap");
    FileClockForTest.save(path, "old");
    FileClockForTest.tick(60);
    try build.beginAgain();

    try testing.expectEqualStrings("old", try build.reader.readFile(path, .unlimited));
    const dependency = (try build.reader.fileDependency(path)).?;
    try build.expectChange(dependency, null, 0);

    FileClockForTest.tick(1);
    FileClockForTest.save(path, "new");
    try build.expectChange(dependency, .file_content_changed, 1);
    // The build goes on with what it has read.
    try testing.expectEqualStrings("old", try build.reader.readFile(path, .unlimited));
    // Saved without a change of its content.
    FileClockForTest.tick(1);
    FileClockForTest.save(path, "old");
    try build.expectChange(dependency, null, 1);
}

test "a file that is saved between the look at its state and the reading is looked at again" {
    const Saved = struct {
        var path: []const u8 = undefined;

        fn save() void {
            FileClockForTest.tick(1);
            FileClockForTest.save(path, "new");
        }
    };
    var build = try BuildForTest.begin();
    defer build.end();
    Saved.path = try build.pathTo("app.zap");
    FileClockForTest.save(Saved.path, "old");
    FileClockForTest.tick(60);
    try build.beginAgain();

    FileClockForTest.after_next_stat = Saved.save;
    try testing.expectEqualStrings("new", try build.reader.readFile(Saved.path, .unlimited));
    const dependency = (try build.reader.fileDependency(Saved.path)).?;
    try build.expectChange(dependency, null, 1);
    FileClockForTest.save(Saved.path, "old");
    try build.expectChange(dependency, .file_content_changed, 1);
}

test "a file that is saved twice within one step of the clock is looked at again" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("app.zap");
    // The build begins in the same step in which the file was saved.
    FileClockForTest.save(path, "old");
    try build.beginAgain();
    _ = try build.reader.readFile(path, .unlimited);
    const dependency = (try build.reader.fileDependency(path)).?;
    try build.expectChange(dependency, null, 1);

    FileClockForTest.save(path, "new");
    try build.expectChange(dependency, .file_content_changed, 1);
}

test "a file system with coarse times does not hide a second save" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("app.zap");
    // The caches' clock is two seconds ahead of the times of the file: its
    // file system has rounded them down.
    FileClockForTest.save(path, "old");
    FileClockForTest.tick(2);
    try build.beginAgain();
    _ = try build.reader.readFile(path, .unlimited);
    const dependency = (try build.reader.fileDependency(path)).?;

    FileClockForTest.tick(-2);
    FileClockForTest.save(path, "new");
    try build.expectChange(dependency, .file_content_changed, 1);
}

test "a file that appears or vanishes has changed" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("app.zap");

    try testing.expectError(error.FileNotFound, build.reader.readFile(path, .unlimited));
    const absent = (try build.reader.fileDependency(path)).?;
    try build.expectChange(absent, null, 0);
    FileClockForTest.save(path, "text");
    try build.expectChange(absent, .file_unexpectedly_present, 0);
    try testing.expectError(error.FileNotFound, build.reader.readFile(path, .unlimited));

    try build.beginAgain();
    _ = try build.reader.readFile(path, .unlimited);
    const present = (try build.reader.fileDependency(path)).?;
    try build.tmp_dir.dir.deleteFile(testing.io, "app.zap");
    try build.expectChange(present, .file_missing, 0);
    try build.tmp_dir.dir.createDirPath(testing.io, "app.zap");
    try build.expectChange(present, .file_not_regular, 0);

    // What should be a directory is a file.
    FileClockForTest.save(try build.pathTo("lib"), "text");
    const nested_path = try build.pathTo("lib/app.zap");
    try testing.expectError(error.NotDir, build.reader.readFile(nested_path, .unlimited));
    try build.expectChange((try build.reader.fileDependency(nested_path)).?, null, 0);
    try testing.expectError(error.NotDir, build.reader.sourceFiles(try build.pathTo("lib"), .tree));
    try build.expectChange(build.reader.dependencies.getLast(), null, 0);
    for ([_]Dependency{
        .{ .file = .{ .path = try build.pathTo("lib/app.zap"), .content_digest = @splat(1) } },
        .{ .file = .{ .path = try build.pathTo("lib/app.zap"), .content_digest = null } },
        .{ .directory = .{ .path = try build.pathTo("lib"), .listing_hash = 1 } },
        .{ .source_files = .{ .path = try build.pathTo("lib"), .extent = .tree, .names_hash = 1 } },
    }, [_]?Change{ .file_missing, null, .directory_presence_changed, .directory_presence_changed }) |dependency, expected| {
        try build.expectChange(dependency, expected, 0);
    }
}

test "a limit holds for a file that was read before" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("app.zap");
    FileClockForTest.save(path, "text");
    for (0..2) |_| {
        try testing.expectEqualStrings("text", try build.reader.readFile(path, .limited(5)));
        try testing.expectError(error.StreamTooLong, build.reader.readFile(path, .limited(4)));
    }
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "a pipe can be read, but nothing vouches for it, and nobody waits for it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try testing.allocator.dupeZ(u8, try build.pathTo("pipe"));
    defer testing.allocator.free(path);
    try testing.expectEqual(@as(c_int, 0), mkfifo(path, 0o600));

    const writer = try std.Thread.spawn(.{}, struct {
        fn write(pipe_path: []const u8) void {
            Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = pipe_path, .data = "text", .flags = .{ .truncate = false } }) catch {};
        }
    }.write, .{path});
    defer writer.join();
    try testing.expectEqualStrings("text", try build.reader.readFile(path, .unlimited));
    try build.expectChange((try build.reader.fileDependency(path)).?, .file_not_regular, 0);
}

test "a source root has changed when a Zap file or a link in it has, and only then" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var build = try BuildForTest.begin();
    defer build.end();
    for ([_][]const u8{ "lib/deep", "lib/empty" }) |name| try build.tmp_dir.dir.createDirPath(testing.io, name);
    const lib_path = try build.pathTo("lib");
    for ([_][]const u8{ "lib/app.zap", "lib/deep/part.zap" }) |name| FileClockForTest.save(try build.pathTo(name), "text");

    try testing.expectEqual(@as(usize, 2), (try build.reader.sourceFiles(lib_path, .tree)).len);
    try testing.expectEqual(@as(usize, 1), (try build.reader.sourceFiles(lib_path, .directory)).len);
    const dependencies = build.reader.dependencies.items;
    try testing.expectEqual(@as(usize, 2), dependencies.len);

    // A saved source, what tools, builds and programs leave there, and what
    // they delete.
    for ([_][]const u8{ "lib/more/deep", "lib/.tool" }) |name| try build.tmp_dir.dir.createDirPath(testing.io, name);
    for ([_][]const u8{ "lib/app.zap", "lib/app.zap~", "lib/.app.zap.swp", "lib/._app.zap", "lib/notes.md", "lib/more/deep/notes.md", "lib/.tool/app.zap" }) |name| {
        FileClockForTest.save(try build.pathTo(name), "other");
    }
    try build.tmp_dir.dir.deleteDir(testing.io, "lib/empty");
    for (dependencies) |dependency| try build.expectChange(dependency, null, 0);

    // A link can lead to sources, so its name counts like theirs.
    const Addition = struct { name: []const u8, is_link: bool = false, changes: [2]?Change };
    for ([_]Addition{
        .{ .name = "lib/extra.zap", .changes = .{ .source_files_changed, .source_files_changed } },
        .{ .name = "lib/more/deep/extra.zap", .changes = .{ .source_files_changed, null } },
        .{ .name = "lib/extra.zap", .is_link = true, .changes = .{ .source_files_changed, .source_files_changed } },
        .{ .name = "lib/link", .is_link = true, .changes = .{ .source_files_changed, null } },
    }) |addition| {
        if (addition.is_link)
            try build.tmp_dir.dir.symLink(testing.io, "../elsewhere", addition.name, .{})
        else
            FileClockForTest.save(try build.pathTo(addition.name), "text");
        for (dependencies, addition.changes) |dependency, change| try build.expectChange(dependency, change, 0);
        // The build goes on with what it has seen.
        try testing.expectEqual(@as(usize, 2), (try build.reader.sourceFiles(lib_path, .tree)).len);
        try build.tmp_dir.dir.deleteFile(testing.io, addition.name);
    }

    try build.tmp_dir.dir.deleteTree(testing.io, "lib");
    for (dependencies) |dependency| try build.expectChange(dependency, .directory_presence_changed, 0);
    try build.beginAgain();
    try testing.expectError(error.FileNotFound, build.reader.sourceFiles(lib_path, .tree));
    const absent = build.reader.dependencies.items[0];
    try build.expectChange(absent, null, 0);
    try build.tmp_dir.dir.createDirPath(testing.io, "lib");
    try build.expectChange(absent, .directory_presence_changed, 0);
}

test "a directory has changed when any name in it has" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "unit/deep");
    const unit_path = try build.pathTo("unit");
    try testing.expectEqual(@as(usize, 1), (try build.reader.listDirectory(unit_path)).len);
    const dependency = build.reader.dependencies.items[0];
    try build.expectChange(dependency, null, 0);
    FileClockForTest.save(try build.pathTo("unit/notes.txt"), "text");
    try build.expectChange(dependency, .directory_listing_changed, 0);
    try testing.expectEqual(@as(usize, 1), (try build.reader.listDirectory(unit_path)).len);
    try build.tmp_dir.dir.deleteTree(testing.io, "unit");
    try build.expectChange(dependency, .directory_presence_changed, 0);
}

test "the files of a source root say which others there are not" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "lib/deep");
    _ = try build.reader.sourceFiles(try build.pathTo("lib"), .tree);
    _ = try build.reader.sourceFiles(build.root, .directory);
    try testing.expectError(error.FileNotFound, build.reader.sourceFiles(try build.pathTo("test"), .directory));
    const recorded = build.reader.dependencies.items.len;

    for ([_][]const u8{ "lib/app.zap", "lib/deep/app.zap", "lib/none/app.zap", "app.zap", "test/app.zap", "test/none/app.zap" }) |name| {
        const path = try build.pathTo(name);
        try testing.expectError(error.FileNotFound, build.reader.readFile(path, .unlimited));
        try testing.expectEqual(null, (try build.reader.fileDependency(path)).?.file.content_digest);
    }
    try testing.expectEqual(recorded, build.reader.dependencies.items.len);
    // Of the project's directory only the files in it count. And the others are
    // about Zap files that do not belong to a tool.
    const others = [_][]const u8{ "none/app.zap", "lib/app.txt", "lib/none/app.txt", "lib/.app.zap", "lib/.tool/app.zap" };
    for (others) |name| {
        try testing.expectEqual(null, try build.reader.fileDependency(try build.pathTo(name)));
        try testing.expectError(error.FileNotFound, build.reader.readFile(try build.pathTo(name), .unlimited));
    }
    try testing.expectEqual(recorded + others.len, build.reader.dependencies.items.len);

    try build.tmp_dir.dir.createDirPath(testing.io, "none");
    FileClockForTest.save(try build.pathTo("none/app.zap"), "text");
    try build.expectChange(build.reader.dependencies.items[recorded], .file_unexpectedly_present, 0);
}

test "two spellings may name one file" {
    for ([_][2][]const u8{ .{ "assets", "assets" }, .{ "assets", "Assets" }, .{ "caf\u{e9}", "cafe\u{301}" }, .{ "k", "\u{212a}" } }) |names| {
        try testing.expect(mayBeOneName(names[0], names[1]));
        try testing.expect(mayBeOneName(names[1], names[0]));
    }
    for ([_][2][]const u8{ .{ "assets", "asset" }, .{ "a_b", "a-b" }, .{ "a[", "a{" } }) |names| try testing.expect(!mayBeOneName(names[0], names[1]));
}

test "a listing says nothing about another spelling of a name in it" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "lib/assets");
    FileClockForTest.save(try build.pathTo("lib/app.zap"), "text");
    _ = try build.reader.sourceFiles(try build.pathTo("lib"), .tree);
    var recorded = build.reader.dependencies.items.len;

    // Not every file system tells these from "assets" and "app.zap", so the
    // build looks, and depends on what it finds.
    for ([_][]const u8{ "lib/Assets/item.zap", "lib/App.zap", "lib/\u{e4}pp.zap" }) |name| {
        _ = build.reader.readFile(try build.pathTo(name), .unlimited) catch |err| try testing.expectEqual(error.FileNotFound, err);
        recorded += 1;
        try testing.expectEqual(recorded, build.reader.dependencies.items.len);
    }
    try testing.expectError(error.FileNotFound, build.reader.readFile(try build.pathTo("lib/other.zap"), .unlimited));
    try testing.expectEqual(recorded, build.reader.dependencies.items.len);
}

test "no listing says anything about where the build is" {
    var reader: Reader = .initUnkept(testing.allocator, testing.io);
    defer reader.deinit();
    _ = try reader.sourceFiles(".", .directory);
    try testing.expectError(error.FileNotFound, reader.sourceFiles("no-such-directory", .tree));
    for ([_][]const u8{ ".", "..", "../..", "/", "../app.zap", "/app.zap", "elsewhere/app.zap" }) |path| {
        try testing.expect(!reader.sourceRootShowsAbsence(path));
    }
    for ([_][]const u8{ "no-such-file.zap", "no-such-directory/app.zap" }) |path| {
        try testing.expect(reader.sourceRootShowsAbsence(path));
    }
}

test "the source files of a root are those that its extent includes" {
    var build = try BuildForTest.begin();
    defer build.end();
    for ([_][]const u8{ "lib/deep/er", "lib/.tool", "lib/empty" }) |name| try build.tmp_dir.dir.createDirPath(testing.io, name);
    for ([_][]const u8{ "lib/zebra.zap", "lib/deep/er/b.zap", "lib/deep/a.zap", "lib/app.zap", "lib/notes.md", "lib/.tool/c.zap" }) |name| {
        FileClockForTest.save(try build.pathTo(name), "text");
    }
    const Expectation = struct { extent: SourceExtent, names: []const []const u8 };
    for ([_]Expectation{
        .{ .extent = .tree, .names = &.{ "lib/app.zap", "lib/deep/a.zap", "lib/deep/er/b.zap", "lib/zebra.zap" } },
        .{ .extent = .directory, .names = &.{ "lib/app.zap", "lib/zebra.zap" } },
    }) |expected| {
        const source_files = try build.reader.sourceFiles(try build.pathTo("lib"), expected.extent);
        try testing.expectEqual(expected.names.len, source_files.len);
        for (expected.names, source_files) |name, source_file| try testing.expectEqualStrings(try build.pathTo(name), source_file);
    }
}

test "a source root has only the directories in which something was found" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var build = try BuildForTest.begin();
    defer build.end();
    for ([_][]const u8{ "lib/deep/er", "lib/deeper/still", "lib/empty/still", "lib/templates", "lib/linked", "lib/.tool" }) |name| {
        try build.tmp_dir.dir.createDirPath(testing.io, name);
    }
    for ([_][]const u8{ "lib/deep/er/b.zap", "lib/deep/a.zap", "lib/deeper/still/c.zap", "lib/app.zap", "lib/templates/page.html", "lib/.tool/d.zap" }) |name| {
        FileClockForTest.save(try build.pathTo(name), "text");
    }
    try build.tmp_dir.dir.symLink(testing.io, "../../elsewhere", "lib/linked/package", .{});

    const directories = try build.reader.sourceDirectories(try build.pathTo("lib"));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "deep", "deeper", "linked" }), directories);
    try testing.expectError(error.FileNotFound, build.reader.sourceDirectories(try build.pathTo("test")));
}

test "one file is read once however its path is spelled" {
    var build = try BuildForTest.begin();
    defer build.end();
    FileClockForTest.save(try build.pathTo("app.zap"), "old");
    try testing.expectEqualStrings("old", try build.reader.readFile(try build.pathTo("app.zap"), .unlimited));
    FileClockForTest.save(try build.pathTo("app.zap"), "new");

    const other_spelling = try std.fmt.allocPrint(build.path_arena.allocator(), "{s}/././/app.zap", .{build.root});
    try testing.expectEqualStrings("old", try build.reader.readFile(other_spelling, .unlimited));
    try testing.expectEqual(@as(usize, 1), build.reader.dependencies.items.len);

    for ([_][2][]const u8{
        .{ "././lib//app.zap", "lib/app.zap" },
        .{ "/lib/./app.zap/", "/lib/app.zap" },
        .{ "../lib/../app.zap", "../lib/../app.zap" },
        .{ ".", "." },
        .{ "/", "/" },
    }) |spellings| {
        const key = try withoutCurrentDirectories(testing.allocator, spellings[0]);
        defer testing.allocator.free(key);
        try testing.expectEqualStrings(spellings[1], key);
    }
}

test "what a build writes itself is not a change" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("zap.lock");
    try testing.expectError(error.FileNotFound, build.reader.readFile(path, .unlimited));
    FileClockForTest.save(path, "locked");
    try build.reader.recordWrittenFile(path, "locked");

    const dependency = (try build.reader.fileDependency(path)).?;
    try build.expectChange(dependency, null, 1);
    try testing.expectEqualStrings("locked", try build.reader.readFile(path, .unlimited));
    FileClockForTest.save(path, "edited");
    try build.expectChange(dependency, .file_content_changed, 1);
}

test "a file that is saved while the Zig compiler reads it is noticed, also when it is as before then" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "unit/deep");
    for ([_][]const u8{ "unit/main.zig", "unit/deep/part.zig", "unit/notes.txt" }) |name| {
        FileClockForTest.save(try build.pathTo(name), "old");
    }
    const part_path = try build.pathTo("unit/deep/part.zig");
    // Whether or not the times of the files prove anything (`provenState`).
    for ([_]i96{ 0, 60 }) |age_seconds| {
        FileClockForTest.tick(age_seconds);
        try build.beginAgain();
        try build.reader.readTreeForZig(try build.pathTo("unit"), ".zig");
        try testing.expectEqual(null, try build.reader.changeUnderZig());
        FileClockForTest.save(try build.pathTo("unit/notes.txt"), "new");
        try testing.expectEqual(null, try build.reader.changeUnderZig());

        FileClockForTest.save(part_path, "new");
        try testing.expectEqualStrings(part_path, (try build.reader.changeUnderZig()).?.subject());
        FileClockForTest.tick(1);
        FileClockForTest.save(part_path, "old");
        try testing.expectEqualStrings(part_path, (try build.reader.changeUnderZig()).?.subject());
        try build.beginAgain();
    }
    try build.reader.readTreeForZig(try build.pathTo("unit"), ".zig");
    try build.tmp_dir.dir.deleteFile(testing.io, "unit/deep/part.zig");
    try testing.expectEqualStrings(part_path, (try build.reader.changeUnderZig()).?.subject());
}

test "another name for a file is no change, and an old time does not hide one" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("manager.zig");
    // Whether or not the times of the file prove anything (`provenState`).
    for ([_]i96{ 0, 60 }, [_][]const u8{ "link.zig", "second_link.zig" }) |age_seconds, link_name| {
        FileClockForTest.save(path, "old");
        FileClockForTest.tick(age_seconds);
        try build.beginAgain();
        _ = try build.reader.readFileForZig(path);
        const dependency = (try build.reader.fileDependency(path)).?;

        FileClockForTest.tick(1);
        FileClockForTest.link(path, try build.pathTo(link_name));
        try testing.expectEqual(null, try build.reader.changeUnderZig());
        try build.expectTouched(&.{});
        try build.expectChange(dependency, null, 1);

        FileClockForTest.saveWithOldTime(path, "new");
        try testing.expectEqualStrings(path, (try build.reader.changeUnderZig()).?.subject());
        try build.expectTouched(&.{path});
        try build.expectChange(dependency, .file_content_changed, 1);
    }
}

test "a watch session sees what is touched after a build has read it" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "lib");
    const app_path = try build.pathTo("lib/app.zap");
    const lock_path = try build.pathTo("zap.lock");
    FileClockForTest.save(app_path, "old");
    // Whether or not the times of the file prove anything (`provenState`).
    for ([_]i96{ 0, 60 }) |age_seconds| {
        FileClockForTest.tick(age_seconds);
        try build.reader.restart(build.root);
        _ = try build.reader.sourceFiles(try build.pathTo("lib"), .tree);
        _ = try build.reader.readFile(app_path, .unlimited);
        try testing.expectError(error.FileNotFound, build.reader.readFile(lock_path, .unlimited));
        _ = try build.reader.variable("ZAP_TEST_NO_SUCH_VARIABLE");
        // What the build writes itself is no reason to build again.
        FileClockForTest.save(lock_path, "locked");
        try build.reader.recordWrittenFile(lock_path, "locked");
        try build.expectTouched(&.{});

        FileClockForTest.tick(1);
        FileClockForTest.save(app_path, "old");
        try build.expectTouched(&.{app_path});
        FileClockForTest.save(try build.pathTo("lib/extra.zap"), "text");
        FileClockForTest.save(lock_path, "edited");
        try build.expectTouched(&.{ try build.pathTo("lib"), app_path, lock_path });

        try build.tmp_dir.dir.deleteFile(testing.io, "lib/extra.zap");
        try build.tmp_dir.dir.deleteFile(testing.io, "zap.lock");
    }
}

test "a witness is told all that is asked for, also what was read before" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "lib");
    const lib_path = try build.pathTo("lib");
    const app_path = try build.pathTo("lib/app.zap");
    const lock_path = try build.pathTo("zap.lock");
    FileClockForTest.save(app_path, "text");
    const ask = struct {
        fn ask(reader: *Reader, list_path: []const u8, file_path: []const u8, missing_path: []const u8) !void {
            _ = try reader.sourceFiles(list_path, .tree);
            _ = try reader.readFile(file_path, .unlimited);
            try testing.expectError(error.FileNotFound, reader.readFile(missing_path, .unlimited));
        }
    }.ask;
    try ask(&build.reader, lib_path, app_path, lock_path);
    _ = try build.reader.variable("ZAP_TEST_NO_SUCH_VARIABLE");

    var witness: std.ArrayListUnmanaged(Dependency) = .empty;
    build.reader.witness = &witness;
    for (0..2) |_| try ask(&build.reader, lib_path, app_path, lock_path);
    try build.reader.recordWrittenFile(lock_path, "locked");
    build.reader.witness = null;
    _ = try build.reader.match(try build.pathTo("*.zap"));
    try testing.expectEqual(@as(usize, 3), witness.items.len);
    FileClockForTest.save(lock_path, "locked");
    for (witness.items) |dependency| try testing.expectEqual(null, try dependency.change(testing.allocator, build.reader.io, null));
}

test "what compile-time code reads is recorded apart as well" {
    var build = try BuildForTest.begin();
    defer build.end();
    const note_path = try build.pathTo("note.txt");
    const missing_path = try build.pathTo("missing.zap");
    const pattern = try build.pathTo("*.*");
    FileClockForTest.save(note_path, "text");
    _ = try build.reader.readFile(note_path, .unlimited);
    _ = try build.reader.match(pattern);
    // They show that there is no Zap file.
    _ = try build.reader.sourceFiles(build.root, .directory);
    try testing.expectEqual(@as(usize, 0), build.reader.compile_time.items.len);

    try testing.expectEqualStrings("text", try build.reader.readFileAtCompileTime(note_path, .unlimited));
    try testing.expectEqualStrings("text", try build.reader.readFileAtCompileTime(note_path, .unlimited));
    try testing.expectError(error.FileNotFound, build.reader.readFileAtCompileTime(missing_path, .unlimited));
    try testing.expectEqual(@as(usize, 1), (try build.reader.matchAtCompileTime(pattern)).len);
    try testing.expectEqual(null, try build.reader.variableAtCompileTime("ZAP_TEST_NO_SUCH_VARIABLE"));
    try testing.expectEqual(@as(usize, 4), build.reader.compile_time.items.len);
    for (build.reader.compile_time.items) |dependency| {
        try testing.expectEqual(null, try dependency.change(testing.allocator, build.reader.io, null));
    }

    FileClockForTest.save(missing_path, "text");
    try build.expectChange(build.reader.compile_time.items[1], .file_unexpectedly_present, 0);
    try build.expectChange(build.reader.compile_time.items[2], .glob_result_changed, 0);
}

test "a build takes over the result of an earlier evaluation with all that it depends on, or not at all" {
    var build = try BuildForTest.begin();
    defer build.end();
    const note_path = try build.pathTo("note.txt");
    const list_path = try build.pathTo("list.txt");
    try build.tmp_dir.dir.createDirPath(testing.io, "lib");
    FileClockForTest.save(note_path, "note");
    FileClockForTest.save(list_path, "list");
    _ = try build.reader.readFileAtCompileTime(note_path, .unlimited);
    _ = try build.reader.readFileAtCompileTime(list_path, .unlimited);
    _ = try build.reader.matchAtCompileTime(try build.pathTo("*.txt"));
    _ = try build.reader.variableAtCompileTime("ZAP_TEST_NO_SUCH_VARIABLE");
    _ = try build.reader.sourceFiles(try build.pathTo("lib"), .tree);
    const dependencies = try cloneDependencies(testing.allocator, build.reader.dependencies.items);
    defer deinitDependencies(testing.allocator, dependencies);
    try testing.expectEqual(@as(usize, 5), dependencies.len);

    try build.beginAgain();
    try testing.expect(try build.reader.takeOver(dependencies));
    try testing.expectEqual(@as(usize, 5), build.reader.dependencies.items.len);
    try testing.expectEqual(@as(usize, 0), build.reader.compile_time.items.len);
    try testing.expect(try build.reader.takeOverAtCompileTime(dependencies));
    try testing.expectEqual(@as(usize, 5), build.reader.dependencies.items.len);
    try testing.expectEqual(@as(usize, 5), build.reader.compile_time.items.len);

    // This build has read the list already. Another one sees the other list.
    FileClockForTest.save(list_path, "tail");
    try testing.expect(try build.reader.takeOver(dependencies));
    for ([_]enum { list, source_file, matching_file }{ .list, .source_file, .matching_file }) |changed| {
        switch (changed) {
            .list => {},
            .source_file => {
                FileClockForTest.save(list_path, "list");
                FileClockForTest.save(try build.pathTo("lib/app.zap"), "text");
            },
            .matching_file => {
                try build.tmp_dir.dir.deleteFile(testing.io, "lib/app.zap");
                FileClockForTest.save(try build.pathTo("more.txt"), "text");
            },
        }
        try build.beginAgain();
        try testing.expect(!try build.reader.takeOverAtCompileTime(dependencies));
        try testing.expectEqual(@as(usize, 0), build.reader.compile_time.items.len);
    }
    try build.tmp_dir.dir.deleteFile(testing.io, "more.txt");
    try build.beginAgain();
    try testing.expect(try build.reader.takeOver(dependencies));
}

const dependencies_for_test = [_]Dependency{
    .{ .file = .{
        .path = "lib/app.zap",
        .content_digest = @splat(0x11),
        .state = .{ .size = 12, .inode = 13, .mtime_nanos = 14, .ctime_nanos = -15 },
    } },
    .{ .file = .{ .path = "", .content_digest = null } },
    .{ .directory = .{ .path = "unit", .listing_hash = 22 } },
    .{ .directory = .{ .path = "none", .listing_hash = null } },
    .{ .source_files = .{ .path = "lib", .extent = .tree, .names_hash = 23 } },
    .{ .source_files = .{ .path = "test", .extent = .directory, .names_hash = null } },
    .{ .env_var = .{ .name = "PATH", .value_hash = 33, .present = true } },
    .{ .glob = .{ .pattern = "lib/**/*.zap", .result_hash = 44 } },
    .{ .reflected_struct = .{ .struct_name = "App", .interface_hash = 55 } },
    .{ .reflected_source = .{ .paths = &.{ "lib/a.zap", "lib/b.zap" }, .graph_hash = 66 } },
};

fn exerciseReadAndCloneAllocationFailures(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var reader: Io.Reader = .fixed(bytes);
    const dependencies = try readDependencies(allocator, &reader);
    defer deinitDependencies(allocator, dependencies);
    try testing.expectEqual(reader.end, reader.seek);
    const clones = try cloneDependencies(allocator, dependencies);
    defer deinitDependencies(allocator, clones);
    try testing.expectEqualDeep(@as([]const Dependency, &dependencies_for_test), clones);
}

test "a dependency reads as it was written, and not when bytes are missing" {
    var written: Io.Writer.Allocating = .init(testing.allocator);
    defer written.deinit();
    try writeDependencies(&dependencies_for_test, &written.writer);
    for (0..written.written().len) |length| {
        var reader: Io.Reader = .fixed(written.written()[0..length]);
        try testing.expectError(error.InvalidDependency, readDependencies(testing.allocator, &reader));
    }
    try testing.checkAllAllocationFailures(testing.allocator, exerciseReadAndCloneAllocationFailures, .{written.written()});

    var unknown_tag: Io.Reader = .fixed(&.{0xff});
    try testing.expectError(error.InvalidDependency, Dependency.read(testing.allocator, &unknown_tag));
}

test "two findings about one thing both stay" {
    var dependencies: std.ArrayListUnmanaged(Dependency) = .empty;
    defer dependencies.deinit(testing.allocator);
    for (dependencies_for_test ++ dependencies_for_test) |dependency| {
        try appendDependency(testing.allocator, &dependencies, dependency);
    }
    try testing.expectEqual(dependencies_for_test.len, dependencies.items.len);

    try appendDependency(testing.allocator, &dependencies, .{ .file = .{ .path = "lib/app.zap", .content_digest = @splat(0x12) } });
    try appendDependency(testing.allocator, &dependencies, .{ .source_files = .{ .path = "lib", .extent = .directory, .names_hash = 23 } });
    try testing.expectEqual(dependencies_for_test.len + 2, dependencies.items.len);
}

test "the clock of a file system leaves no file behind" {
    var tmp_dir = testing.tmpDir(.{ .iterate = true });
    defer tmp_dir.cleanup();
    const root = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const cache_directory = try std.fs.path.join(testing.allocator, &.{ root, "new/cache" });
    defer testing.allocator.free(cache_directory);

    const first = try fileSystemTime(testing.io, cache_directory);
    try testing.expect(try fileSystemTime(testing.io, cache_directory) >= first);
    var reader = try Reader.init(testing.allocator, testing.io, root);
    defer reader.deinit();
    try testing.expectEqual(@as(usize, 0), (try reader.listDirectory(cache_directory)).len);
}
