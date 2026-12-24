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

/// Which names of a directory a build looks at.
pub const ListedNames = enum(u8) {
    /// The Zap files, and whatever can lead to more of them: directories and
    /// links. A name that begins with a dot belongs to a tool.
    sources,
    all,

    fn include(names: ListedNames, name: []const u8, kind: Io.File.Kind) bool {
        return switch (names) {
            .all => true,
            .sources => name[0] != '.' and (kind != .file or std.mem.endsWith(u8, name, ".zap")),
        };
    }
};

/// Every Zap file is smaller.
pub const source_file_limit: Io.Limit = .limited(10 * 1024 * 1024);

/// Which Zap files belong to a source root.
pub const SourceExtent = enum {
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
    env_presence_changed,
    env_value_changed,
    glob_result_changed,
    path_leads_elsewhere,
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
    Io.Dir.RealPathFileError || error{StreamTooLong};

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
        names: ListedNames,
        /// Null when there was no such directory.
        listing_hash: ?u64,
    },
    /// Where a path leads that goes through a link.
    real_path: struct {
        path: []const u8,
        target_hash: u64,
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

    fn ofListing(path: []const u8, names: ListedNames, entries: ?[]const Io.Dir.Entry) Dependency {
        return .{ .directory = .{
            .path = path,
            .names = names,
            .listing_hash = if (entries) |present| hashEntries(present) else null,
        } };
    }

    fn ofRealPath(path: []const u8, target: []const u8) Dependency {
        return .{ .real_path = .{ .path = path, .target_hash = std.hash.Wyhash.hash(0, target) } };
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
            .real_path => |real| real.path,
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
                const listing = listNames(allocator, io, directory.path, directory.names) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => return if (directory.listing_hash == null) null else .directory_presence_changed,
                    else => |list_err| return list_err,
                };
                defer listing.deinit();
                const expected_hash = directory.listing_hash orelse return .directory_presence_changed;
                return if (hashEntries(listing.entries) == expected_hash) null else .directory_listing_changed;
            },
            .real_path => |real| {
                const target = Io.Dir.cwd().realPathFileAlloc(io, real.path, allocator) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => return .path_leads_elsewhere,
                    else => |path_err| return path_err,
                };
                defer allocator.free(target);
                return if (dependency.sameFinding(ofRealPath(real.path, target))) null else .path_leads_elsewhere;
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
            .directory => |directory| directory.names == other.directory.names and
                std.mem.eql(u8, directory.path, other.directory.path),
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
            .real_path => |real| real.target_hash == other.real_path.target_hash,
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
            .real_path => |*real| real.path = try allocator.dupe(u8, real.path),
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
                try writer.writeByte(@intFromEnum(directory.names));
                try writer.writeByte(@intFromBool(directory.listing_hash != null));
                if (directory.listing_hash) |hash| try writer.writeInt(u64, hash, .little);
            },
            .real_path => |real| {
                try writeString(writer, real.path);
                try writer.writeInt(u64, real.target_hash, .little);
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
                const names = std.enums.fromInt(ListedNames, try takeByte(reader)) orelse return error.InvalidDependency;
                const listing_hash: ?u64 = if (try takeBool(reader)) try takeInt(u64, reader) else null;
                return .{ .directory = .{ .path = path, .names = names, .listing_hash = listing_hash } };
            },
            .real_path => {
                const path = try takeString(allocator, reader);
                errdefer allocator.free(path);
                return .{ .real_path = .{ .path = path, .target_hash = try takeInt(u64, reader) } };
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
    directories: [std.enums.values(ListedNames).len]std.StringHashMapUnmanaged(?[]const Io.Dir.Entry) = @splat(.empty),
    /// Everything that was read, each thing once.
    dependencies: std.ArrayListUnmanaged(Dependency) = .empty,
    /// What only the compile finds out: what compile-time code reads, and what
    /// the Zig compiler reads by itself (`ZigReport`).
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

    pub const InitError = std.mem.Allocator.Error || Io.Dir.CreateDirPathOpenError || Io.File.OpenError || Io.File.StatError;
    pub const ReadFileError = Io.Dir.ReadFileAllocError || Io.File.StatError;
    pub const ListError = std.mem.Allocator.Error || Io.Dir.OpenError || Io.Dir.Iterator.Error;
    pub const RealPathError = std.mem.Allocator.Error || Io.Dir.RealPathFileError;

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
        if (reader.listingShowsAbsence(key)) return error.FileNotFound;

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

    /// Where `path` leads, without any link. Null when there is nothing. Links
    /// can be made to lead elsewhere, so the build depends on those that it has
    /// followed.
    pub fn realPath(reader: *Reader, path: []const u8) RealPathError!?[]const u8 {
        const allocator = reader.arena.allocator();
        const target = Io.Dir.cwd().realPathFileAlloc(reader.io, path, allocator) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => |path_err| return path_err,
        };
        const working_directory = try Io.Dir.cwd().realPathFileAlloc(reader.io, ".", allocator);
        if (!std.mem.eql(u8, target, try std.fs.path.resolve(allocator, &.{ working_directory, path }))) {
            const dependency: Dependency = .ofRealPath(try withoutCurrentDirectories(allocator, path), target);
            try appendDependency(allocator, &reader.dependencies, dependency);
            try reader.tellWitness(dependency);
        }
        return target;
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
        for (try reader.listDirectory(path, .all)) |entry| {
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

    /// The names in the directory at `path` that `names` includes, sorted.
    pub fn listDirectory(reader: *Reader, path: []const u8, names: ListedNames) ListError![]const Io.Dir.Entry {
        const allocator = reader.arena.allocator();
        const key = try withoutCurrentDirectories(allocator, path);
        const directories = &reader.directories[@intFromEnum(names)];
        if (directories.get(key)) |maybe_entries| {
            try reader.tellWitness(.ofListing(key, names, maybe_entries));
            return maybe_entries orelse error.FileNotFound;
        }

        const listing = listNames(allocator, reader.io, path, names) catch |err| {
            if (err == error.FileNotFound or err == error.NotDir) try reader.recordDirectory(key, names, null);
            return err;
        };
        try reader.recordDirectory(key, names, listing.entries);
        return listing.entries;
    }

    /// The Zap files in the directory at `path`, as far as `extent` goes, in the
    /// order of the names. Whoever wants the ones behind a link has to name them.
    pub fn sourceFiles(reader: *Reader, path: []const u8, extent: SourceExtent) ListError![]const []const u8 {
        var source_files: std.ArrayListUnmanaged([]const u8) = .empty;
        try reader.appendSourceFiles(&source_files, path, extent);
        return source_files.items;
    }

    fn appendSourceFiles(
        reader: *Reader,
        source_files: *std.ArrayListUnmanaged([]const u8),
        directory_path: []const u8,
        extent: SourceExtent,
    ) ListError!void {
        const allocator = reader.arena.allocator();
        for (try reader.listDirectory(directory_path, .sources)) |entry| switch (entry.kind) {
            .file => try source_files.append(allocator, try std.fs.path.join(allocator, &.{ directory_path, entry.name })),
            .directory => if (extent == .tree) {
                try reader.appendSourceFiles(source_files, try std.fs.path.join(allocator, &.{ directory_path, entry.name }), extent);
            },
            else => {},
        };
    }

    /// Whether this build has listed a directory in which `path`, or a
    /// directory on the way to it, is missing.
    fn listingShowsAbsence(reader: *const Reader, path: []const u8) bool {
        var child = path;
        var child_kind: Io.File.Kind = .file;
        while (!std.mem.eql(u8, child, ".") and !std.mem.eql(u8, std.fs.path.basename(child), "..")) {
            const name = std.fs.path.basename(child);
            const parent = std.fs.path.dirname(child) orelse if (std.fs.path.isAbsolute(child)) return false else ".";
            for (std.enums.values(ListedNames)) |names| {
                if (!names.include(name, child_kind)) continue;
                const entries = (reader.directories[@intFromEnum(names)].get(parent) orelse continue) orelse return true;
                for (entries) |entry| {
                    if (std.mem.eql(u8, entry.name, name)) return false;
                }
                return true;
            }
            child = parent;
            child_kind = .directory;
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
        return if (reader.listingShowsAbsence(key)) .{ .file = .{ .path = key, .content_digest = null } } else null;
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

    /// Only the compile has shown that the program depends on this, which the
    /// build has read before.
    pub fn recordAtCompileTime(reader: *Reader, dependency: Dependency) std.mem.Allocator.Error!void {
        try appendDependency(reader.arena.allocator(), &reader.compile_time, dependency);
    }

    pub const TakeOverError = CheckError || ReadFileError || ListError;

    /// Whether all of `dependencies`, which an earlier evaluation had, hold for
    /// this build. It has read all of them then, so if they hold, they are now
    /// dependencies of this build as well: it uses the result of that
    /// evaluation. If one of them does not, the build most likely needs the
    /// others for its own evaluation, and `ZigReport.findings` needs to have
    /// them read before that. Reflected ones are left to the caller.
    pub fn takeOver(reader: *Reader, dependencies: []const Dependency) TakeOverError!bool {
        var all_hold = true;
        for (dependencies) |dependency| {
            if (!try reader.finds(dependency)) all_hold = false;
        }
        return all_hold;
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
                const entries: ?[]const Io.Dir.Entry = reader.listDirectory(expected.path, expected.names) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => null,
                    else => |list_err| return list_err,
                };
                return dependency.sameFinding(.ofListing(expected.path, expected.names, entries));
            },
            .real_path => |expected| {
                const target = try reader.realPath(expected.path) orelse return false;
                return dependency.sameFinding(.ofRealPath(expected.path, target));
            },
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

    fn recordDirectory(
        reader: *Reader,
        key: []const u8,
        names: ListedNames,
        entries: ?[]const Io.Dir.Entry,
    ) std.mem.Allocator.Error!void {
        const allocator = reader.arena.allocator();
        const dependency: Dependency = .ofListing(key, names, entries);
        try reader.directories[@intFromEnum(names)].put(allocator, key, entries);
        try reader.dependencies.append(allocator, dependency);
        try reader.tellWitness(dependency);
    }

    /// `state`, in which a file was right before it was read, if the file keeps
    /// its content for as long as it is in it. File times advance in steps. A
    /// file that is saved again within the same step, after it was read, stays
    /// in the same state. So its times must lie before the first moment in
    /// which it could be read.
    fn provenState(reader: *const Reader, maybe_state: ?FileState) ?FileState {
        const began_nanos = reader.began_nanos orelse return null;
        const state = maybe_state orelse return null;
        for ([_]i128{ state.mtime_nanos, state.ctime_nanos }) |time_nanos| {
            if (time_nanos + longestTimeStep(time_nanos) >= began_nanos) return null;
        }
        return state;
    }
};

/// The files that the Zig compiler says it has read by itself. It compiles the
/// backends of memory managers and the concurrency kernel where they lie, and
/// only it knows which files belong to them: what they import and embed.
pub const ZigReport = struct {
    reader: *Reader,
    paths: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Nobody can tell the compiler that there is no memory for a path.
    is_complete: bool = true,

    /// Takes a path from the compiler, whose `context` is the report.
    pub fn receive(context: ?*anyopaque, path: [*]const u8, path_len: usize) callconv(.c) void {
        const report: *ZigReport = @ptrCast(@alignCast(context.?));
        report.add(path[0..path_len]) catch {
            report.is_complete = false;
        };
    }

    fn add(report: *ZigReport, path: []const u8) std.mem.Allocator.Error!void {
        const allocator = report.reader.arena.allocator();
        try report.paths.put(allocator, try withoutCurrentDirectories(allocator, path), {});
    }

    pub const Findings = union(enum) {
        /// This is what the compiler has read.
        certain: []const Dependency,
        /// The path of a file in which the compiler may have found something
        /// else than this build.
        uncertain: []const u8,
    };

    pub const Outcome = enum { compiled, failed };

    /// What is in the files that the compiler has read. This build looks after
    /// the compiler has. So it is only certain that both have found the same if
    /// the file has not been touched since this build has read it before, or
    /// else since before the build began. All files are read now, and the build
    /// depends on them, so after another run it can tell.
    pub fn findings(report: *const ZigReport, outcome: Outcome) (Reader.ReadFileError || CheckError)!Findings {
        if (!report.is_complete) return error.OutOfMemory;
        const reader = report.reader;
        const allocator = reader.arena.allocator();
        var dependencies: std.ArrayListUnmanaged(Dependency) = try .initCapacity(allocator, report.paths.count());
        var maybe_uncertain_path: ?[]const u8 = null;
        for (report.paths.keys()) |path| {
            const was_read_before = reader.files.contains(path);
            _ = reader.readFile(path, .unlimited) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => {},
                // The compiler has reported it, and could not read it either.
                else => |read_err| if (outcome == .failed) continue else return read_err,
            };
            const dependency = (try reader.fileDependency(path)).?;
            dependencies.appendAssumeCapacity(dependency);
            const is_missing = dependency.file.content_digest == null;
            const is_certain = if (is_missing and outcome == .compiled)
                false
            else if (was_read_before)
                try reader.isUntouched(allocator, dependency)
            else
                is_missing or dependency.file.state != null;
            if (!is_certain) maybe_uncertain_path = path;
        }
        return if (maybe_uncertain_path) |path| .{ .uncertain = path } else .{ .certain = dependencies.items };
    }
};

/// Lets `compiler.run(report)` run the Zig compiler, and once more if it is
/// uncertain what that has read. It returns whether the compile has succeeded.
pub fn runZig(reader: *Reader, compiler: anytype) (Reader.ReadFileError || CheckError)!ZigReport.Findings {
    var is_second_run = false;
    while (true) : (is_second_run = true) {
        var report: ZigReport = .{ .reader = reader };
        const has_compiled: bool = compiler.run(&report);
        const findings = try report.findings(if (has_compiled) .compiled else .failed);
        if (findings == .certain or is_second_run) return findings;
    }
}

/// The longest step in which the time of a file can have been taken, as far as
/// the time itself shows. A file can lie on another file system than the
/// caches, whose clock `Reader.began_nanos` is. Without parts of a second, that
/// may be FAT, which keeps every other second. Parts of a second come from the
/// clock of the system, and Linux moves the one for files every ten
/// milliseconds or more often. exFAT keeps the time in as long steps.
fn longestTimeStep(time_nanos: i128) i128 {
    return if (@mod(time_nanos, std.time.ns_per_s) == 0) 2 * std.time.ns_per_s else 20 * std.time.ns_per_ms;
}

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
    names: ListedNames,
) Reader.ListError!directory_listing.SortedListing {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var listing = try directory_listing.sorted(allocator, io, dir);
    errdefer listing.deinit();
    const entries = try listing.arena.allocator().dupe(Io.Dir.Entry, listing.entries);
    var included_count: usize = 0;
    for (entries) |entry| {
        if (!names.include(entry.name, entry.kind)) continue;
        entries[included_count] = entry;
        included_count += 1;
    }
    listing.entries = entries[0..included_count];
    return listing;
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

test "a file with parts of a second in its times proves its content sooner" {
    var build = try BuildForTest.begin();
    defer build.end();
    const path = try build.pathTo("app.zap");
    const Case = struct { saved_nanos: i96, age_nanos: i96, expected_files_hashed: usize };
    for ([_]Case{
        // The file system may keep whole seconds only.
        .{ .saved_nanos = 0, .age_nanos = 500 * std.time.ns_per_ms, .expected_files_hashed = 1 },
        .{ .saved_nanos = 123_456_789, .age_nanos = 500 * std.time.ns_per_ms, .expected_files_hashed = 0 },
        // A second save could get the same time from the clock of the system.
        .{ .saved_nanos = 123_456_789, .age_nanos = 5 * std.time.ns_per_ms, .expected_files_hashed = 1 },
    }) |case| {
        FileClockForTest.now_nanos = 2_000 * std.time.ns_per_s + case.saved_nanos;
        FileClockForTest.save(path, "old");
        FileClockForTest.now_nanos += case.age_nanos;
        try build.beginAgain();
        _ = try build.reader.readFile(path, .unlimited);
        try build.expectChange((try build.reader.fileDependency(path)).?, null, case.expected_files_hashed);
    }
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
    try testing.expectError(error.NotDir, build.reader.listDirectory(try build.pathTo("lib"), .sources));
    try build.expectChange(build.reader.dependencies.getLast(), null, 0);
    for ([_]Dependency{
        .{ .file = .{ .path = try build.pathTo("lib/app.zap"), .content_digest = @splat(1) } },
        .{ .file = .{ .path = try build.pathTo("lib/app.zap"), .content_digest = null } },
        .{ .directory = .{ .path = try build.pathTo("lib"), .names = .sources, .listing_hash = 1 } },
    }, [_]?Change{ .file_missing, null, .directory_presence_changed }) |dependency, expected| {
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

test "a directory has changed when a source or a directory is added, and only then" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "lib/deep");
    const lib_path = try build.pathTo("lib");
    FileClockForTest.save(try build.pathTo("lib/app.zap"), "text");

    const entries = try build.reader.listDirectory(lib_path, .sources);
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("app.zap", entries[0].name);
    try testing.expectEqualStrings("deep", entries[1].name);
    const dependency = build.reader.dependencies.items[build.reader.dependencies.items.len - 1];
    try build.expectChange(dependency, null, 0);

    // What tools leave there, a hidden directory, and a saved source.
    for ([_][]const u8{ "lib/app.zap~", "lib/.app.zap.swp", "lib/._app.zap", "lib/notes.md", "lib/app.zap" }) |name| {
        FileClockForTest.save(try build.pathTo(name), "other");
    }
    try build.tmp_dir.dir.createDirPath(testing.io, "lib/.tool");
    try build.expectChange(dependency, null, 0);

    FileClockForTest.save(try build.pathTo("lib/extra.zap"), "text");
    try build.expectChange(dependency, .directory_listing_changed, 0);
    // The build goes on with what it has seen.
    try testing.expectEqual(@as(usize, 2), (try build.reader.listDirectory(lib_path, .sources)).len);
    try build.tmp_dir.dir.deleteFile(testing.io, "lib/extra.zap");
    // A link can lead to sources too, so it is a name like theirs.
    try build.tmp_dir.dir.symLink(testing.io, "../elsewhere", "lib/link", .{});
    try build.expectChange(dependency, .directory_listing_changed, 0);
    try build.tmp_dir.dir.deleteFile(testing.io, "lib/link");
    try build.tmp_dir.dir.createDirPath(testing.io, "lib/more");
    try build.expectChange(dependency, .directory_listing_changed, 0);
    try build.tmp_dir.dir.deleteTree(testing.io, "lib");
    try build.expectChange(dependency, .directory_presence_changed, 0);

    try build.beginAgain();
    try testing.expectError(error.FileNotFound, build.reader.listDirectory(lib_path, .sources));
    const absent = build.reader.dependencies.items[0];
    try build.expectChange(absent, null, 0);
    try build.tmp_dir.dir.createDirPath(testing.io, "lib");
    try build.expectChange(absent, .directory_presence_changed, 0);
}

test "a listing says which files there are not" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "lib/deep");
    _ = try build.reader.listDirectory(try build.pathTo("lib"), .sources);
    const recorded = build.reader.dependencies.items.len;

    for ([_][]const u8{ "lib/app.zap", "lib/none/app.zap", "lib/none/.app" }) |name| {
        const path = try build.pathTo(name);
        try testing.expectError(error.FileNotFound, build.reader.readFile(path, .unlimited));
        try testing.expectEqual(null, (try build.reader.fileDependency(path)).?.file.content_digest);
    }
    try testing.expectEqual(recorded, build.reader.dependencies.items.len);
    // Nobody has looked into this directory, or at the one beside it, and the
    // listing is about sources only.
    for ([_][]const u8{ "lib/deep/app.zap", "test/app.zap", "lib/app.txt", "lib/.app.zap" }) |name| {
        try testing.expectEqual(null, try build.reader.fileDependency(try build.pathTo(name)));
        try testing.expectError(error.FileNotFound, build.reader.readFile(try build.pathTo(name), .unlimited));
    }
    try testing.expectEqual(recorded + 4, build.reader.dependencies.items.len);

    FileClockForTest.save(try build.pathTo("lib/deep/app.zap"), "text");
    try build.expectChange(build.reader.dependencies.items[recorded], .file_unexpectedly_present, 0);
}

test "no listing says anything about where the build is" {
    var reader: Reader = .initUnkept(testing.allocator, testing.io);
    defer reader.deinit();
    _ = try reader.listDirectory(".", .all);
    for ([_][]const u8{ ".", "..", "../..", "/" }) |path| try testing.expect(!reader.listingShowsAbsence(path));
    try testing.expect(reader.listingShowsAbsence("no-such-directory/app.zap"));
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

test "a build depends on where a path leads that goes through a link" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var build = try BuildForTest.begin();
    defer build.end();
    for ([_][]const u8{ "pool-1/src", "pool-2/src", "deps" }) |name| try build.tmp_dir.dir.createDirPath(testing.io, name);
    for ([_][]const u8{ "pool-1/src/manager.zig", "pool-2/src/manager.zig" }) |name| {
        FileClockForTest.save(try build.pathTo(name), "text");
    }
    try testing.expectEqualStrings(
        try build.pathTo("pool-1/src/manager.zig"),
        (try build.reader.realPath(try build.pathTo("pool-1/./src/manager.zig"))).?,
    );
    try testing.expectEqual(null, try build.reader.realPath(try build.pathTo("deps/pool/src/manager.zig")));
    try testing.expectEqual(@as(usize, 0), build.reader.dependencies.items.len);

    try build.tmp_dir.dir.symLink(testing.io, "../pool-1", "deps/pool", .{});
    for (0..2) |_| try testing.expectEqualStrings(
        try build.pathTo("pool-1/src/manager.zig"),
        (try build.reader.realPath(try build.pathTo("deps/pool/src/manager.zig"))).?,
    );
    const dependencies = try cloneDependencies(testing.allocator, build.reader.dependencies.items);
    defer deinitDependencies(testing.allocator, dependencies);
    try testing.expectEqual(@as(usize, 1), dependencies.len);
    try build.expectChange(dependencies[0], null, 0);
    try build.beginAgain();
    try testing.expect(try build.reader.takeOver(dependencies));

    // The files behind the link are equal, but they are others.
    try build.tmp_dir.dir.deleteFile(testing.io, "deps/pool");
    try build.expectChange(dependencies[0], .path_leads_elsewhere, 0);
    try testing.expect(!try build.reader.takeOver(dependencies));
    try build.tmp_dir.dir.symLink(testing.io, "../pool-2", "deps/pool", .{});
    try build.expectChange(dependencies[0], .path_leads_elsewhere, 0);
    try testing.expect(!try build.reader.takeOver(dependencies));
}

/// Stands for the Zig compiler: it reads files by itself, and reports them.
const ZigForTest = struct {
    /// The names of the files that it reads in the directory of the build.
    names: []const []const u8,
    build: *BuildForTest,
    has_compiled: bool = true,
    /// Somebody saves the file while the compiler runs for the first time.
    saved_meanwhile: ?[]const u8 = null,
    run_count: usize = 0,

    pub fn run(compiler: *ZigForTest, report: *ZigReport) bool {
        compiler.run_count += 1;
        if (compiler.saved_meanwhile) |path| if (compiler.run_count == 1) {
            FileClockForTest.tick(1);
            FileClockForTest.save(path, "old");
        };
        for (compiler.names) |name| {
            const path = compiler.build.pathTo(name) catch @panic("out of memory");
            ZigReport.receive(report, path.ptr, path.len);
        }
        return compiler.has_compiled;
    }

    fn expect(compiler: *ZigForTest, expected: ZigReport.Findings, expected_runs: usize) !void {
        const findings = try runZig(&compiler.build.reader, compiler);
        try testing.expectEqual(expected_runs, compiler.run_count);
        try testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(findings));
        switch (expected) {
            .uncertain => |path| try testing.expectEqualStrings(path, findings.uncertain),
            .certain => |dependencies| {
                try testing.expectEqual(dependencies.len, findings.certain.len);
                for (dependencies, findings.certain) |dependency, finding| {
                    try testing.expectEqualStrings(dependency.subject(), finding.subject());
                    try testing.expect(dependency.sameFinding(finding));
                }
            },
        }
    }
};

test "a build knows what the Zig compiler has read, also when it has not looked before" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "unit");
    const main_path = try build.pathTo("unit/main.zig");
    const label_path = try build.pathTo("unit/label.txt");
    for ([_][]const u8{ main_path, label_path }) |path| FileClockForTest.save(path, "old");
    const old_files = [_]Dependency{
        .{ .file = .{ .path = main_path, .content_digest = contentDigest("old") } },
        .{ .file = .{ .path = label_path, .content_digest = contentDigest("old") } },
    };
    const both = [_][]const u8{ "unit/main.zig", "unit/label.txt" };

    // Saved long before the build has begun.
    FileClockForTest.tick(60);
    try build.beginAgain();
    var compiler: ZigForTest = .{ .names = &both, .build = &build };
    try compiler.expect(.{ .certain = &old_files }, 1);
    // The build depends on them now.
    try testing.expectEqual(@as(usize, 2), build.reader.dependencies.items.len);

    // Saved right before the build has begun, or while the compiler has run
    // for the first time. The first run has shown which files there are.
    for ([_]?[]const u8{ null, label_path }) |saved_meanwhile| {
        FileClockForTest.save(label_path, "old");
        try build.beginAgain();
        compiler = .{ .names = &both, .build = &build, .saved_meanwhile = saved_meanwhile };
        try compiler.expect(.{ .certain = &old_files }, 2);
    }

    // The same with a file that this build has read before.
    FileClockForTest.save(label_path, "old");
    try build.beginAgain();
    _ = try build.reader.readFile(label_path, .unlimited);
    compiler = .{ .names = both[1..], .build = &build };
    try compiler.expect(.{ .certain = old_files[1..] }, 1);
}

test "a build does not know what the Zig compiler has read when it was saved meanwhile" {
    var build = try BuildForTest.begin();
    defer build.end();
    const label_path = try build.pathTo("label.txt");
    // Whether or not the times of the file prove anything (`provenState`).
    for ([_]i96{ 0, 60 }) |age_seconds| {
        FileClockForTest.save(label_path, "old");
        FileClockForTest.tick(age_seconds);
        try build.beginAgain();
        _ = try build.reader.readFile(label_path, .unlimited);
        // It is as before again when the build looks.
        var compiler: ZigForTest = .{ .names = &.{"label.txt"}, .build = &build, .saved_meanwhile = label_path };
        try compiler.expect(.{ .uncertain = label_path }, 2);
    }

    try build.tmp_dir.dir.deleteFile(testing.io, "label.txt");
    for ([_]bool{ false, true }) |has_looked_before| {
        try build.beginAgain();
        if (has_looked_before) try testing.expectError(error.FileNotFound, build.reader.readFile(label_path, .unlimited));
        var compiler: ZigForTest = .{ .names = &.{"label.txt"}, .build = &build };
        try compiler.expect(.{ .uncertain = label_path }, 2);
    }
}

test "a build depends on what the Zig compiler could not compile" {
    var build = try BuildForTest.begin();
    defer build.end();
    try build.tmp_dir.dir.createDirPath(testing.io, "parts");
    const missing_path = try build.pathTo("missing.zig");
    var compiler: ZigForTest = .{ .names = &.{ "missing.zig", "parts" }, .build = &build, .has_compiled = false };
    try compiler.expect(.{ .certain = &.{.{ .file = .{ .path = missing_path, .content_digest = null } }} }, 1);

    // It was made in the meantime.
    compiler.run_count = 0;
    compiler.saved_meanwhile = missing_path;
    try compiler.expect(.{ .uncertain = missing_path }, 2);
    try build.expectTouched(&.{missing_path});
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
        _ = try build.reader.listDirectory(try build.pathTo("lib"), .sources);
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
            _ = try reader.listDirectory(list_path, .sources);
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
    const missing_path = try build.pathTo("missing.txt");
    const pattern = try build.pathTo("*.txt");
    FileClockForTest.save(note_path, "text");
    _ = try build.reader.readFile(note_path, .unlimited);
    _ = try build.reader.match(pattern);
    // It shows that there is no other text.
    _ = try build.reader.listDirectory(build.root, .all);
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
    _ = try build.reader.listDirectory(try build.pathTo("lib"), .sources);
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
    .{ .directory = .{ .path = "lib", .names = .sources, .listing_hash = 22 } },
    .{ .directory = .{ .path = "test", .names = .all, .listing_hash = null } },
    .{ .real_path = .{ .path = "deps/pool", .target_hash = 77 } },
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
    try appendDependency(testing.allocator, &dependencies, .{ .directory = .{ .path = "lib", .names = .all, .listing_hash = 22 } });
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
    try testing.expectEqual(@as(usize, 0), (try reader.listDirectory(cache_directory, .all)).len);
}
