//! Persistent manifest artifact cache snapshots.
//!
//! The manifest build path uses this module for an early artifact-cache
//! hit before re-running build.zap CTFE and source discovery. The
//! snapshot is deliberately conservative: everything that the build has read
//! (`build_inputs.Dependency`) must still be as it was then, or the caller
//! treats the snapshot as a cache miss.

const std = @import("std");
const builtin = @import("builtin");
const atomic_publication = @import("atomic_publication.zig");
const build_inputs = @import("build_inputs.zig");
const running_executable = @import("running_executable.zig");

const MAGIC: u64 = 0x4e_41_4c_50_42_50_41_5a; // "ZAPBPLAN" little-endian
const VERSION: u16 = 12;

const MAX_SNAPSHOT_BYTES: usize = 64 * 1024 * 1024;
const MAX_TOOLCHAIN_MANIFEST_BYTES: usize = 128 * 1024 * 1024;
const MAX_TOOLCHAIN_FILE_BYTES: usize = 1024 * 1024 * 1024;

const ZIG_LIB_MANIFEST_MAGIC: u64 = 0x4d_49_4c_5a_42_50_41_5a; // "ZAPBZLIM" little-endian
const ZIG_LIB_MANIFEST_VERSION: u16 = 1;
const ZIG_LIB_IDENTITY_MAGIC: u32 = 0x5a_5a_4c_34; // "ZZL4"
const ZIG_LIB_IDENTITY_VERSION: u16 = 4;
const COMPILER_MANIFEST_MAGIC: u64 = 0x4d_49_43_5a_42_50_41_5a; // "ZAPBZCIM" little-endian
const COMPILER_MANIFEST_VERSION: u16 = 1;
const COMPILER_IDENTITY_MAGIC: u32 = 0x5a_43_43_32; // "ZCC2"
const COMPILER_IDENTITY_VERSION: u16 = 2;

pub const ArtifactKind = enum(u8) {
    bin = 1,
    lib = 2,
    obj = 3,
};

pub const BuildOpt = struct {
    key: []const u8,
    value: []const u8,
};

pub const OverrideIdentity = struct {
    optimize: ?u8 = null,
    memory: ?[]const u8 = null,
    target: ?[]const u8 = null,
    cpu: ?[]const u8 = null,
    /// P2-J1: `-Druntime-concurrency=` tri-state (null = manifest
    /// decides). A gate flip changes the emitted runtime and the link
    /// line, so the manifest-snapshot fast path must MISS on it rather
    /// than reinstalling an artifact built under the other gate value.
    runtime_concurrency: ?bool = null,
    /// P6-J6: `-Druntime-tracing=` tri-state (null = manifest decides).
    /// A trace-gate flip changes the linked kernel object (the staged
    /// marker rewrite), so the snapshot fast path must MISS on it.
    runtime_tracing: ?bool = null,
    /// P2-R1 (D6): `-Ddebug-info=<full|split|none>` override, stored as
    /// the `main.BuildOverrides.DebugInfoOverride` enum tag (null = the
    /// per-optimize-mode default). It changes the emitted in-binary DWARF
    /// and any split-debug sibling, so the manifest-snapshot fast path
    /// must MISS on a flip rather than reinstalling an artifact built
    /// under a different debug-info policy. Both this and `frame_pointers`
    /// are live `-D` keys in `main.BuildFlagKey`; the script/run cache
    /// already keys on them via `BuildCacheOptions.debug_info_tag` /
    /// `frame_pointers_tag`, and folding them here closes the same gap on
    /// the manifest invocation identity.
    debug_info: ?u8 = null,
    /// P2-R1 (D6): `-Dframe-pointers=on|off` override (null = the
    /// per-optimize-mode default). Frame-pointer retention changes the
    /// emitted code — and the concurrency crash-report stack unwind — so
    /// the fast path must MISS on a flip. Mirror of
    /// `BuildCacheOptions.frame_pointers_tag` on the script/run path.
    frame_pointers: ?bool = null,
};

pub const Pipeline = struct {
    steps: []const PipelineStep = &.{},
};

pub const PipelineStep = union(enum) {
    compile,
    run: PipelineRunStep,
};

pub const PipelineRunStep = struct {
    args: []const []const u8 = &.{},
    forward_args: bool = true,
};

pub const InvocationInputs = struct {
    build_source: []const u8,
    project_root: []const u8,
    target_name: []const u8,
    build_opts: []const BuildOpt = &.{},
    overrides: OverrideIdentity = .{},
    collect_arc_stats: bool = false,
    zap_lib_dir: ?[]const u8 = null,
    zig_lib_dir: []const u8,
    zig_lib_identity_digest: CacheDigest,
    compiler_identity_digest: CacheDigest,
    host_arch: []const u8 = @tagName(builtin.cpu.arch),
    host_os: []const u8 = @tagName(builtin.os.tag),
};

pub const CacheDigest = [std.crypto.hash.sha2.Sha256.digest_length]u8;
pub const FileDigest = CacheDigest;
pub const ToolchainDigest = CacheDigest;
pub const InvocationIdentity = CacheDigest;

pub const ToolchainIdentityStats = struct {
    files_discovered: usize = 0,
    files_hashed: usize = 0,
    manifest_hit: bool = false,
};

/// Failure classes surfaced while computing build-cache toolchain identity.
///
/// These errors keep allocator pressure, canonicalization, manifest IO, live
/// file metadata, directory traversal, and content hashing distinguishable at
/// the caller boundary without changing the successful identity fast path.
pub const ToolchainIdentityError = std.mem.Allocator.Error || error{
    ZigLibCanonicalizationFailed,
    ZigLibIdentityManifestReadFailed,
    ZigLibIdentityManifestStatUnavailable,
    ZigLibIdentityManifestWriteFailed,
    ZigLibDirectoryOpenFailed,
    ZigLibDirectoryWalkFailed,
    ZigLibFileStatUnavailable,
    ZigLibFileOpenFailed,
    ZigLibFileHashUnavailable,
    CompilerExecutablePathUnavailable,
    CompilerIdentityManifestReadFailed,
    CompilerIdentityManifestStatUnavailable,
    CompilerIdentityManifestWriteFailed,
    CompilerFileStatUnavailable,
    CompilerFileNotRegular,
    CompilerFileHashUnavailable,
    ToolchainIdentityFileTooLarge,
};

const ReadZigLibIdentityManifestError = std.mem.Allocator.Error || error{
    FileNotFound,
    InvalidZigLibIdentityManifest,
    ZigLibIdentityManifestReadFailed,
};

const ReadCompilerIdentityManifestError = std.mem.Allocator.Error || error{
    FileNotFound,
    InvalidCompilerIdentityManifest,
    CompilerIdentityManifestReadFailed,
};

pub const ValidationStats = struct {
    inputs: build_inputs.CheckStats = .{},
    miss_reason: ?ValidationMissReason = null,
    /// Borrowed from the validated snapshot or current input path. Valid only
    /// while the caller-owned snapshot/inputs passed to `validateSnapshot`
    /// remain alive. Use `validationMissDetailAlloc` when the detail must
    /// outlive those inputs.
    miss_path: []const u8 = "",
};

pub const ValidationMissReason = union(enum) {
    invocation_identity_changed,
    cached_artifact_path_mismatch,
    cached_artifact_missing,
    debug_symbols_missing,
    /// Something that the build has read.
    input_changed: build_inputs.Change,
};

pub fn validationMissReasonLabel(maybe_reason: ?ValidationMissReason) []const u8 {
    const reason = maybe_reason orelse return "unavailable";
    return switch (reason) {
        .input_changed => |change| @tagName(change),
        else => @tagName(reason),
    };
}

pub fn validationMissDetailAlloc(allocator: std.mem.Allocator, stats: ValidationStats) ![]const u8 {
    const label = validationMissReasonLabel(stats.miss_reason);
    if (stats.miss_path.len == 0) return allocator.dupe(u8, label);
    return std.fmt.allocPrint(allocator, "{s} {s}", .{ label, stats.miss_path });
}

const ZigLibFileRecord = struct {
    path: []const u8,
    size: u64,
    inode: u64,
    mtime_nanos: i128,
    ctime_nanos: i128,
    content_digest: FileDigest,
};

const ZigLibIdentityManifest = struct {
    canonical_dir: []const u8,
    identity_digest: ToolchainDigest,
    files: []const ZigLibFileRecord,

    fn deinit(self: *ZigLibIdentityManifest, allocator: std.mem.Allocator) void {
        allocator.free(self.canonical_dir);
        for (self.files) |record| allocator.free(record.path);
        allocator.free(self.files);
        self.* = .{
            .canonical_dir = "",
            .identity_digest = zeroCacheDigest(),
            .files = &.{},
        };
    }
};

const CompilerIdentityManifest = struct {
    canonical_path: []const u8,
    identity_digest: ToolchainDigest,
    size: u64,
    inode: u64,
    mtime_nanos: i128,
    ctime_nanos: i128,
    content_digest: FileDigest,

    fn deinit(self: *CompilerIdentityManifest, allocator: std.mem.Allocator) void {
        allocator.free(self.canonical_path);
        self.* = .{
            .canonical_path = "",
            .identity_digest = zeroCacheDigest(),
            .size = 0,
            .inode = 0,
            .mtime_nanos = 0,
            .ctime_nanos = 0,
            .content_digest = zeroCacheDigest(),
        };
    }
};

pub const Snapshot = struct {
    invocation_identity: InvocationIdentity,
    cache_key_hex: []const u8,
    /// Content-addressed artifact path under the Zap cache, e.g.
    /// `.zap-cache/o/<digest>/<artifact>`. This is the durable artifact;
    /// `output_path` is the installed/user-facing copy.
    cached_artifact_path: []const u8,
    output_path: []const u8,
    kind: ArtifactKind,
    target: ?[]const u8 = null,
    debug_symbols_required: bool,
    pipeline: ?Pipeline = null,
    /// Everything that the build has read.
    dependencies: []const build_inputs.Dependency = &.{},

    pub fn deinit(self: *Snapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.cache_key_hex);
        allocator.free(self.cached_artifact_path);
        allocator.free(self.output_path);
        if (self.target) |target| allocator.free(target);
        if (self.pipeline) |pipeline| freePipeline(allocator, pipeline);
        for (self.dependencies) |dependency| dependency.deinitOwned(allocator);
        allocator.free(self.dependencies);
        self.* = .{
            .invocation_identity = zeroCacheDigest(),
            .cache_key_hex = "",
            .cached_artifact_path = "",
            .output_path = "",
            .kind = .bin,
            .debug_symbols_required = false,
        };
    }
};

pub const ValidationInputs = struct {
    invocation_identity: InvocationIdentity,
    stats: ?*ValidationStats = null,
};

pub const ValidationResult = enum {
    valid,
    miss,
};

pub fn snapshotPath(allocator: std.mem.Allocator, cache_dir: []const u8, target_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}.build-plan", .{ cache_dir, target_name });
}

pub fn artifactPath(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    cache_key_hex: []const u8,
    artifact_filename: []const u8,
) ![]const u8 {
    const artifacts_dir = try artifactsDirectory(allocator, cache_dir);
    defer allocator.free(artifacts_dir);
    return std.fs.path.join(allocator, &.{ artifacts_dir, cache_key_hex, artifact_filename });
}

/// The directory that holds one directory per key.
pub fn artifactsDirectory(allocator: std.mem.Allocator, cache_dir: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ cache_dir, "o" });
}

// ---------------------------------------------------------------------------
// The key of a program
//
// The compile-time code of a program can read files, directories and
// variables. Which ones is only known once the program has been compiled. So
// the key that is computed before the compile, the known key, leaves them out.
// A build records them under its known key, and they go into the key of the
// program itself. A program without such inputs has the known key.
// ---------------------------------------------------------------------------

const COMPILE_TIME_INPUTS_FILENAME = "compile-time-inputs";

fn compileTimeInputsPath(allocator: std.mem.Allocator, artifacts_dir: []const u8, known_key_hex: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ artifacts_dir, known_key_hex, COMPILE_TIME_INPUTS_FILENAME });
}

/// The key of the program that this build would compile. Null when nobody can
/// tell: no build with this known key has ended yet, or its compile-time code
/// would read something else now. Otherwise the build depends on what that
/// code has read.
pub fn recordedProgramKeyHex(
    allocator: std.mem.Allocator,
    build_reader: *build_inputs.Reader,
    artifacts_dir: []const u8,
    known_key_hex: []const u8,
) !?[]const u8 {
    const record_path = try compileTimeInputsPath(allocator, artifacts_dir, known_key_hex);
    defer allocator.free(record_path);
    const compile_time_inputs = readCompileTimeInputs(allocator, record_path) catch |err|
        return if (whyCacheFileIsUnusable(err) != null) null else err;
    defer build_inputs.deinitDependencies(allocator, compile_time_inputs);
    if (!try build_reader.takeOverAtCompileTime(compile_time_inputs)) return null;
    return try programKeyHex(allocator, known_key_hex, compile_time_inputs);
}

fn readCompileTimeInputs(allocator: std.mem.Allocator, record_path: []const u8) ![]const build_inputs.Dependency {
    const record = try readCacheFile(allocator, record_path, MAX_SNAPSHOT_BYTES);
    defer allocator.free(record);
    return decodeDependencies(allocator, record);
}

/// Records what the compile-time code of the program that this build has
/// compiled has read, and returns the key of the program.
pub fn recordProgramKeyHex(
    allocator: std.mem.Allocator,
    build_reader: *const build_inputs.Reader,
    artifacts_dir: []const u8,
    known_key_hex: []const u8,
) ![]const u8 {
    const compile_time_inputs = build_reader.compile_time.items;
    var record: std.Io.Writer.Allocating = .init(allocator);
    defer record.deinit();
    build_inputs.writeDependencies(compile_time_inputs, &record.writer) catch return error.OutOfMemory;
    const record_path = try compileTimeInputsPath(allocator, artifacts_dir, known_key_hex);
    defer allocator.free(record_path);
    try writeFileAtomic(allocator, record_path, record.written());
    return programKeyHex(allocator, known_key_hex, compile_time_inputs);
}

fn programKeyHex(
    allocator: std.mem.Allocator,
    known_key_hex: []const u8,
    compile_time_inputs: []const build_inputs.Dependency,
) ![]const u8 {
    if (compile_time_inputs.len == 0) return allocator.dupe(u8, known_key_hex);

    // In which order they were read does not matter.
    const input_digests = try allocator.alloc(CacheDigest, compile_time_inputs.len);
    defer allocator.free(input_digests);
    for (input_digests, compile_time_inputs) |*input_digest, compile_time_input| {
        var finding = compile_time_input;
        // When the file was saved does not matter either.
        if (finding == .file) finding.file.state = null;
        var serialized: std.Io.Writer.Allocating = .init(allocator);
        defer serialized.deinit();
        finding.write(&serialized.writer) catch return error.OutOfMemory;
        std.crypto.hash.sha2.Sha256.hash(serialized.written(), input_digest, .{});
    }
    std.mem.sort(CacheDigest, input_digests, {}, struct {
        fn lessThan(_: void, left: CacheDigest, right: CacheDigest) bool {
            return std.mem.lessThan(u8, &left, &right);
        }
    }.lessThan);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(known_key_hex);
    for (input_digests) |input_digest| hasher.update(&input_digest);
    return allocator.dupe(u8, &std.fmt.bytesToHex(hasher.finalResult(), .lower));
}

fn toolchainIdentityError(err: anyerror, mapped_error: ToolchainIdentityError) ToolchainIdentityError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => mapped_error,
    };
}

fn toolchainIdentityHashError(err: anyerror, mapped_error: ToolchainIdentityError) ToolchainIdentityError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.ToolchainIdentityFileTooLarge,
        else => mapped_error,
    };
}

fn canonicalizeZigLibDir(
    allocator: std.mem.Allocator,
    zig_lib_dir: []const u8,
) ToolchainIdentityError![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(
        std.Options.debug_io,
        zig_lib_dir,
        allocator,
    ) catch |err| return toolchainIdentityError(err, error.ZigLibCanonicalizationFailed);
}

pub fn zigLibIdentityDigest(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    zig_lib_dir: []const u8,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!ToolchainDigest {
    if (maybe_stats) |stats| stats.* = .{};

    const canonical_zig_lib_dir = try canonicalizeZigLibDir(allocator, zig_lib_dir);
    defer allocator.free(canonical_zig_lib_dir);

    const manifest_path = try zigLibIdentityManifestPath(allocator, cache_dir, canonical_zig_lib_dir);
    defer allocator.free(manifest_path);

    if (readZigLibIdentityManifest(allocator, manifest_path)) |manifest_value| {
        var manifest = manifest_value;
        defer manifest.deinit(allocator);
        const manifest_mtime_nanos = cwdFileMtimeNanos(manifest_path) catch |err|
            return toolchainIdentityError(err, error.ZigLibIdentityManifestStatUnavailable);
        if (try validateZigLibIdentityManifest(
            allocator,
            canonical_zig_lib_dir,
            manifest,
            manifest_mtime_nanos,
            maybe_stats,
        )) {
            if (maybe_stats) |stats| stats.manifest_hit = true;
            return manifest.identity_digest;
        }
    } else |err| switch (err) {
        error.FileNotFound, error.InvalidZigLibIdentityManifest => {},
        error.OutOfMemory => return error.OutOfMemory,
        error.ZigLibIdentityManifestReadFailed => return error.ZigLibIdentityManifestReadFailed,
    }

    var rebuilt = try rebuildZigLibIdentityManifest(allocator, canonical_zig_lib_dir, maybe_stats);
    defer rebuilt.deinit(allocator);
    writeZigLibIdentityManifestAtomic(allocator, manifest_path, rebuilt) catch |err|
        return toolchainIdentityError(err, error.ZigLibIdentityManifestWriteFailed);
    return rebuilt.identity_digest;
}

/// The identity of the compiler that this process is. It stays the same when
/// zap is installed again in the meantime.
pub fn compilerIdentityDigest(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!ToolchainDigest {
    if (maybe_stats) |stats| stats.* = .{};

    const executable = running_executable.get(std.Options.debug_io) catch |err|
        return toolchainIdentityError(err, error.CompilerExecutablePathUnavailable);
    return compilerIdentityDigestForFile(allocator, cache_dir, executable.path, executable.file, maybe_stats);
}

/// The identity of the compiler that was started from `canonical_exe_path`
/// and whose executable is `exe_file`. The path may name another file by now.
fn compilerIdentityDigestForFile(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    canonical_exe_path: []const u8,
    exe_file: std.Io.File,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!ToolchainDigest {
    if (maybe_stats) |stats| stats.* = .{};

    const manifest_path = try compilerIdentityManifestPath(allocator, cache_dir, canonical_exe_path);
    defer allocator.free(manifest_path);

    if (readCompilerIdentityManifest(allocator, manifest_path)) |manifest_value| {
        var manifest = manifest_value;
        defer manifest.deinit(allocator);
        const manifest_mtime_nanos = cwdFileMtimeNanos(manifest_path) catch |err|
            return toolchainIdentityError(err, error.CompilerIdentityManifestStatUnavailable);
        if (try validateCompilerIdentityManifest(
            canonical_exe_path,
            exe_file,
            manifest,
            manifest_mtime_nanos,
            maybe_stats,
        )) {
            if (maybe_stats) |stats| stats.manifest_hit = true;
            return manifest.identity_digest;
        }
    } else |err| switch (err) {
        error.FileNotFound, error.InvalidCompilerIdentityManifest => {},
        error.OutOfMemory => return error.OutOfMemory,
        error.CompilerIdentityManifestReadFailed => return error.CompilerIdentityManifestReadFailed,
    }

    var rebuilt = try rebuildCompilerIdentityManifest(allocator, canonical_exe_path, exe_file, maybe_stats);
    defer rebuilt.deinit(allocator);
    writeCompilerIdentityManifestAtomic(allocator, manifest_path, rebuilt) catch |err|
        return toolchainIdentityError(err, error.CompilerIdentityManifestWriteFailed);
    return rebuilt.identity_digest;
}

pub fn hashInvocationIdentity(allocator: std.mem.Allocator, inputs: InvocationInputs) !InvocationIdentity {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    const identity_magic: u32 = 0x5a_49_44_32; // "ZID2"
    // v9 (type names): the name of a composed type says everything about the
    // type and is spelled as a program writes it (`Option([i64])`,
    // `types.type_name_spelling`), and with it the names of specializations and
    // vtables. The names before left out the elements of lists and maps and
    // joined the other parts with `_`.
    // v8 (module naming): every native module — a struct's type and
    // functions, a vtable, a vtable instance, a specialization — is named by
    // one injective encoding (`ast.nativeModuleName`: `_` doubles, `.`
    // stays), raises-row keys use the packed struct prefix, and composed
    // type names keep their leaves' dots; every artifact keyed by the
    // dot-flattened module names is retired. v7 (P1-02-A): symbol mangling and struct prefixes became
    // injective end to end (identifier `_` escapes to `__`, so `a+` and
    // `a_plus` and struct `S__a` fn `b` vs struct `S` fn `a_b` never
    // share a native symbol) — every artifact with the pre-escape
    // symbol forms is retired. v6 (P1-02-A): dotted struct-name symbol
    // prefixes became injective (`Foo.Bar` joins with ".", never "_").
    // v5 (P0-08): the synthetic-source boundary was removed. v4
    // (P2-R1/D6) folded the `-Ddebug-info=` and `-Dframe-pointers=`
    // tags; v3 (P2-J1) added the `-Druntime-concurrency=` tri-state.
    const identity_version: u16 = 9;
    hashBytes(&hasher, std.mem.asBytes(&identity_magic));
    hashBytes(&hasher, std.mem.asBytes(&identity_version));
    hashBytes(&hasher, inputs.build_source);
    hashBytes(&hasher, inputs.project_root);
    hashBytes(&hasher, inputs.target_name);

    const sorted_opts = try allocator.dupe(BuildOpt, inputs.build_opts);
    defer allocator.free(sorted_opts);
    std.mem.sort(BuildOpt, sorted_opts, {}, struct {
        fn lessThan(_: void, left: BuildOpt, right: BuildOpt) bool {
            const key_order = std.mem.order(u8, left.key, right.key);
            if (key_order != .eq) return key_order == .lt;
            return std.mem.lessThan(u8, left.value, right.value);
        }
    }.lessThan);
    const opt_count: u64 = sorted_opts.len;
    hashBytes(&hasher, std.mem.asBytes(&opt_count));
    for (sorted_opts) |build_opt| {
        hashBytes(&hasher, build_opt.key);
        hashBytes(&hasher, build_opt.value);
    }

    hashOptionalByte(&hasher, inputs.overrides.optimize);
    hashOptionalString(&hasher, inputs.overrides.memory);
    hashOptionalString(&hasher, inputs.overrides.target);
    hashOptionalString(&hasher, inputs.overrides.cpu);
    // P2-J1: tri-state gate override (0 = unset, 1 = off, 2 = on).
    hashOptionalByte(&hasher, if (inputs.overrides.runtime_concurrency) |gate|
        @as(u8, if (gate) 2 else 1)
    else
        null);
    // P6-J6: tri-state trace-gate override (same encoding).
    hashOptionalByte(&hasher, if (inputs.overrides.runtime_tracing) |trace_gate|
        @as(u8, if (trace_gate) 2 else 1)
    else
        null);
    // P2-R1 (D6): fold the `-Ddebug-info=` tag and the `-Dframe-pointers=`
    // tri-state (0 = unset, 1 = off, 2 = on). A flip of either changes the
    // emitted artifact, so two builds differing only in these flags must
    // land on distinct cache keys instead of false-hitting the snapshot.
    hashOptionalByte(&hasher, inputs.overrides.debug_info);
    hashOptionalByte(&hasher, if (inputs.overrides.frame_pointers) |frame_pointers|
        @as(u8, if (frame_pointers) 2 else 1)
    else
        null);
    hashBool(&hasher, inputs.collect_arc_stats);
    hashOptionalString(&hasher, inputs.zap_lib_dir);
    hashBytes(&hasher, inputs.zig_lib_dir);
    hashBytes(&hasher, &inputs.zig_lib_identity_digest);
    hashBytes(&hasher, inputs.host_arch);
    hashBytes(&hasher, inputs.host_os);
    hashBytes(&hasher, &inputs.compiler_identity_digest);

    return hasher.finalResult();
}

pub fn writeSnapshotAtomic(
    allocator: std.mem.Allocator,
    path: []const u8,
    snapshot: Snapshot,
) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);
    try serializeInto(allocator, &bytes, snapshot);

    try writeFileAtomic(allocator, path, bytes.items);
}

pub fn writeFileAtomic(
    allocator: std.mem.Allocator,
    path: []const u8,
    contents: []const u8,
) !void {
    try atomic_publication.writeFile(allocator, path, contents, .{ .make_path = true });
}

/// The bytes of a cache file. See `whyCacheFileIsUnusable` for the errors.
pub fn readCacheFile(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.DamagedCacheFile,
        else => |read_err| return read_err,
    };
}

/// Why a cache file cannot be used, or null when the error is about something
/// else. A cache only saves work. So a file that is missing, cut off or damaged
/// does not stop a build, which does the work and writes the file anew.
pub fn whyCacheFileIsUnusable(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.FileNotFound => "missing",
        error.DamagedCacheFile => "damaged",
        error.SnapshotVersionMismatch => "written by another zap",
        else => null,
    };
}

/// Decodes dependencies that are all that `bytes` holds.
fn decodeDependencies(allocator: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, DamagedCacheFile }![]const build_inputs.Dependency {
    var reader: std.Io.Reader = .fixed(bytes);
    const dependencies = build_inputs.readDependencies(allocator, &reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidDependency => return error.DamagedCacheFile,
    };
    if (reader.seek == reader.end) return dependencies;
    build_inputs.deinitDependencies(allocator, dependencies);
    return error.DamagedCacheFile;
}

pub fn readSnapshot(allocator: std.mem.Allocator, path: []const u8) !Snapshot {
    const bytes = try readCacheFile(allocator, path, MAX_SNAPSHOT_BYTES);
    defer allocator.free(bytes);
    return deserialize(allocator, bytes);
}

pub fn validateSnapshot(
    allocator: std.mem.Allocator,
    snapshot: Snapshot,
    inputs: ValidationInputs,
) !ValidationResult {
    if (inputs.stats) |stats| stats.* = .{};

    if (!std.mem.eql(u8, &snapshot.invocation_identity, &inputs.invocation_identity)) {
        recordValidationMiss(inputs.stats, .invocation_identity_changed, "");
        return .miss;
    }
    if (!cachedArtifactPathMatchesKey(snapshot)) {
        recordValidationMiss(inputs.stats, .cached_artifact_path_mismatch, snapshot.cached_artifact_path);
        return .miss;
    }

    switch (try validateCachedPathAccess(
        snapshot.cached_artifact_path,
        .cached_artifact_missing,
        snapshot.cached_artifact_path,
        inputs.stats,
    )) {
        .valid => {},
        .miss => return .miss,
    }
    if (snapshot.debug_symbols_required) {
        const debug_path = try std.fmt.allocPrint(allocator, "{s}.dSYM", .{snapshot.cached_artifact_path});
        defer allocator.free(debug_path);
        switch (try validateCachedPathAccess(
            debug_path,
            .debug_symbols_missing,
            snapshot.cached_artifact_path,
            inputs.stats,
        )) {
            .valid => {},
            .miss => return .miss,
        }
    }

    for (snapshot.dependencies) |dependency| {
        const change = try dependency.change(
            allocator,
            std.Options.debug_io,
            if (inputs.stats) |stats| &stats.inputs else null,
        ) orelse continue;
        recordValidationMiss(inputs.stats, .{ .input_changed = change }, dependency.subject());
        return .miss;
    }
    return .valid;
}

fn validateCachedPathAccess(
    path: []const u8,
    missing_reason: ValidationMissReason,
    miss_path: []const u8,
    maybe_stats: ?*ValidationStats,
) !ValidationResult {
    std.Io.Dir.cwd().access(std.Options.debug_io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            recordValidationMiss(maybe_stats, missing_reason, miss_path);
            return .miss;
        },
        else => return err,
    };
    return .valid;
}

fn cachedArtifactPathMatchesKey(snapshot: Snapshot) bool {
    if (snapshot.cache_key_hex.len == 0) return false;
    const artifact_parent = std.fs.path.dirname(snapshot.cached_artifact_path) orelse return false;
    const key_component = std.fs.path.basename(artifact_parent);
    return std.mem.eql(u8, key_component, snapshot.cache_key_hex);
}

fn serializeInto(
    allocator: std.mem.Allocator,
    bytes: *std.ArrayListUnmanaged(u8),
    snapshot: Snapshot,
) !void {
    try appendInt(allocator, u64, bytes, MAGIC);
    try appendInt(allocator, u16, bytes, VERSION);
    try bytes.appendSlice(allocator, &snapshot.invocation_identity);
    try appendString(allocator, bytes, snapshot.cache_key_hex);
    try appendString(allocator, bytes, snapshot.cached_artifact_path);
    try appendString(allocator, bytes, snapshot.output_path);
    try appendInt(allocator, u8, bytes, @intFromEnum(snapshot.kind));
    try appendOptionalString(allocator, bytes, snapshot.target);
    try appendBool(allocator, bytes, snapshot.debug_symbols_required);
    try appendOptionalPipeline(allocator, bytes, snapshot.pipeline);

    var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, bytes);
    defer bytes.* = writer.toArrayList();
    build_inputs.writeDependencies(snapshot.dependencies, &writer.writer) catch return error.OutOfMemory;
}

fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) !Snapshot {
    var reader: Reader = .{ .bytes = bytes };
    if (try reader.readInt(u64) != MAGIC) return error.DamagedCacheFile;
    // Another version of zap has written it.
    if (try reader.readInt(u16) != VERSION) return error.SnapshotVersionMismatch;

    const invocation_identity = try reader.readFixed(InvocationIdentity);
    const cache_key_hex = try reader.readString(allocator);
    const cached_artifact_path = reader.readString(allocator) catch |err| {
        allocator.free(cache_key_hex);
        return err;
    };
    const output_path = reader.readString(allocator) catch |err| {
        allocator.free(cache_key_hex);
        allocator.free(cached_artifact_path);
        return err;
    };
    const kind_tag = reader.readInt(u8) catch |err| {
        allocator.free(cache_key_hex);
        allocator.free(cached_artifact_path);
        allocator.free(output_path);
        return err;
    };
    const kind: ArtifactKind = switch (kind_tag) {
        1 => .bin,
        2 => .lib,
        3 => .obj,
        else => {
            allocator.free(cache_key_hex);
            allocator.free(cached_artifact_path);
            allocator.free(output_path);
            return error.DamagedCacheFile;
        },
    };
    const target = reader.readOptionalString(allocator) catch |err| {
        allocator.free(cache_key_hex);
        allocator.free(cached_artifact_path);
        allocator.free(output_path);
        return err;
    };
    const debug_symbols_required = reader.readBool() catch |err| {
        allocator.free(cache_key_hex);
        allocator.free(cached_artifact_path);
        allocator.free(output_path);
        if (target) |target_path| allocator.free(target_path);
        return err;
    };
    const pipeline = readOptionalPipeline(allocator, &reader) catch |err| {
        allocator.free(cache_key_hex);
        allocator.free(cached_artifact_path);
        allocator.free(output_path);
        if (target) |target_path| allocator.free(target_path);
        return err;
    };

    var snapshot: Snapshot = .{
        .invocation_identity = invocation_identity,
        .cache_key_hex = cache_key_hex,
        .cached_artifact_path = cached_artifact_path,
        .output_path = output_path,
        .kind = kind,
        .target = target,
        .debug_symbols_required = debug_symbols_required,
        .pipeline = pipeline,
    };
    errdefer snapshot.deinit(allocator);

    snapshot.dependencies = try decodeDependencies(allocator, bytes[reader.pos..]);
    return snapshot;
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn readInt(self: *Reader, comptime T: type) !T {
        const size = @sizeOf(T);
        if (self.pos > self.bytes.len or size > self.bytes.len - self.pos) return error.DamagedCacheFile;
        const value = std.mem.readInt(T, self.bytes[self.pos..][0..size], .little);
        self.pos += size;
        return value;
    }

    fn readBool(self: *Reader) !bool {
        return switch (try self.readInt(u8)) {
            0 => false,
            1 => true,
            else => error.DamagedCacheFile,
        };
    }

    fn readCount(self: *Reader) !usize {
        return @intCast(try self.readInt(u32));
    }

    fn readString(self: *Reader, allocator: std.mem.Allocator) ![]const u8 {
        const len = try self.readCount();
        if (self.pos > self.bytes.len or len > self.bytes.len - self.pos) return error.DamagedCacheFile;
        const out = try allocator.dupe(u8, self.bytes[self.pos..][0..len]);
        self.pos += len;
        return out;
    }

    fn readOptionalString(self: *Reader, allocator: std.mem.Allocator) !?[]const u8 {
        return if (try self.readBool()) try self.readString(allocator) else null;
    }

    fn readFixed(self: *Reader, comptime T: type) !T {
        const len = @sizeOf(T);
        if (self.pos > self.bytes.len or len > self.bytes.len - self.pos) return error.DamagedCacheFile;
        var out: T = undefined;
        @memcpy(std.mem.asBytes(&out), self.bytes[self.pos..][0..len]);
        self.pos += len;
        return out;
    }
};

fn readPipeline(allocator: std.mem.Allocator, reader: *Reader) !Pipeline {
    var steps: std.ArrayListUnmanaged(PipelineStep) = .empty;
    errdefer {
        for (steps.items) |step| {
            switch (step) {
                .compile => {},
                .run => |run_step| {
                    for (run_step.args) |arg| allocator.free(arg);
                    allocator.free(run_step.args);
                },
            }
        }
        steps.deinit(allocator);
    }

    const step_count = try reader.readCount();
    var step_index: usize = 0;
    while (step_index < step_count) : (step_index += 1) {
        const tag = try reader.readInt(u8);
        switch (tag) {
            1 => try steps.append(allocator, .compile),
            2 => {
                const forward_args = try reader.readBool();
                var args: std.ArrayListUnmanaged([]const u8) = .empty;
                var args_transferred = false;
                errdefer {
                    if (!args_transferred) {
                        for (args.items) |arg| allocator.free(arg);
                        args.deinit(allocator);
                    }
                }
                const arg_count = try reader.readCount();
                var arg_index: usize = 0;
                while (arg_index < arg_count) : (arg_index += 1) {
                    const arg = try reader.readString(allocator);
                    var arg_transferred = false;
                    errdefer if (!arg_transferred) allocator.free(arg);
                    try args.append(allocator, arg);
                    arg_transferred = true;
                }
                const owned_args = try args.toOwnedSlice(allocator);
                args_transferred = true;
                errdefer {
                    for (owned_args) |arg| allocator.free(arg);
                    allocator.free(owned_args);
                }
                try steps.append(allocator, .{ .run = .{
                    .args = owned_args,
                    .forward_args = forward_args,
                } });
            },
            else => return error.DamagedCacheFile,
        }
    }

    return .{ .steps = try steps.toOwnedSlice(allocator) };
}

fn readOptionalPipeline(allocator: std.mem.Allocator, reader: *Reader) !?Pipeline {
    return if (try reader.readBool()) try readPipeline(allocator, reader) else null;
}

fn appendInt(allocator: std.mem.Allocator, comptime T: type, bytes: *std.ArrayListUnmanaged(u8), value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try bytes.appendSlice(allocator, &buf);
}

fn appendBool(allocator: std.mem.Allocator, bytes: *std.ArrayListUnmanaged(u8), value: bool) !void {
    try bytes.append(allocator, if (value) 1 else 0);
}

fn appendString(allocator: std.mem.Allocator, bytes: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
    try appendInt(allocator, u32, bytes, @intCast(value.len));
    try bytes.appendSlice(allocator, value);
}

fn appendOptionalString(allocator: std.mem.Allocator, bytes: *std.ArrayListUnmanaged(u8), value: ?[]const u8) !void {
    try appendBool(allocator, bytes, value != null);
    if (value) |some| try appendString(allocator, bytes, some);
}

fn freePipeline(allocator: std.mem.Allocator, pipeline: Pipeline) void {
    for (pipeline.steps) |step| {
        switch (step) {
            .compile => {},
            .run => |run_step| {
                for (run_step.args) |arg| allocator.free(arg);
                allocator.free(run_step.args);
            },
        }
    }
    allocator.free(pipeline.steps);
}

fn appendPipeline(allocator: std.mem.Allocator, bytes: *std.ArrayListUnmanaged(u8), pipeline: Pipeline) !void {
    try appendInt(allocator, u32, bytes, @intCast(pipeline.steps.len));
    for (pipeline.steps) |step| {
        switch (step) {
            .compile => try appendInt(allocator, u8, bytes, 1),
            .run => |run_step| {
                try appendInt(allocator, u8, bytes, 2);
                try appendBool(allocator, bytes, run_step.forward_args);
                try appendInt(allocator, u32, bytes, @intCast(run_step.args.len));
                for (run_step.args) |arg| {
                    try appendString(allocator, bytes, arg);
                }
            },
        }
    }
}

fn appendOptionalPipeline(
    allocator: std.mem.Allocator,
    bytes: *std.ArrayListUnmanaged(u8),
    pipeline: ?Pipeline,
) !void {
    try appendBool(allocator, bytes, pipeline != null);
    if (pipeline) |some| try appendPipeline(allocator, bytes, some);
}

fn hashBytes(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    const len: u64 = bytes.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(bytes);
}

fn hashBool(hasher: *std.crypto.hash.sha2.Sha256, value: bool) void {
    const byte: u8 = if (value) 1 else 0;
    hasher.update(&.{byte});
}

fn hashOptionalByte(hasher: *std.crypto.hash.sha2.Sha256, value: ?u8) void {
    hashBool(hasher, value != null);
    if (value) |some| hasher.update(&.{some});
}

fn hashOptionalString(hasher: *std.crypto.hash.sha2.Sha256, value: ?[]const u8) void {
    hashBool(hasher, value != null);
    if (value) |some| hashBytes(hasher, some);
}

fn zigLibIdentityManifestPath(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    canonical_zig_lib_dir: []const u8,
) ![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hasher, canonical_zig_lib_dir);
    const digest = hasher.finalResult();
    const path_key = std.mem.readInt(u64, digest[0..8], .little);
    return std.fmt.allocPrint(
        allocator,
        "{s}/zig-lib-{x:0>16}.identity",
        .{ cache_dir, path_key },
    );
}

fn readZigLibIdentityManifest(
    allocator: std.mem.Allocator,
    path: []const u8,
) ReadZigLibIdentityManifestError!ZigLibIdentityManifest {
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        std.Options.debug_io,
        path,
        allocator,
        .limited(MAX_TOOLCHAIN_MANIFEST_BYTES),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ZigLibIdentityManifestReadFailed,
    };
    defer allocator.free(bytes);
    return deserializeZigLibIdentityManifest(allocator, bytes);
}

fn deserializeZigLibIdentityManifest(allocator: std.mem.Allocator, bytes: []const u8) !ZigLibIdentityManifest {
    var reader: Reader = .{ .bytes = bytes };
    const magic = reader.readInt(u64) catch return error.InvalidZigLibIdentityManifest;
    if (magic != ZIG_LIB_MANIFEST_MAGIC) return error.InvalidZigLibIdentityManifest;
    const version = reader.readInt(u16) catch return error.InvalidZigLibIdentityManifest;
    if (version != ZIG_LIB_MANIFEST_VERSION) return error.InvalidZigLibIdentityManifest;

    const canonical_dir = reader.readString(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidZigLibIdentityManifest,
    };
    errdefer allocator.free(canonical_dir);
    const identity_digest = reader.readFixed(ToolchainDigest) catch return error.InvalidZigLibIdentityManifest;

    const files = parseZigLibFileRecords(allocator, &reader) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidZigLibIdentityManifest,
    };
    errdefer freeZigLibRecords(allocator, files);

    if (reader.pos != bytes.len) return error.InvalidZigLibIdentityManifest;
    if (!recordsAreStrictlySorted(files)) return error.InvalidZigLibIdentityManifest;
    const recomputed_identity = computeZigLibAggregateIdentityDigest(canonical_dir, files);
    if (!std.mem.eql(u8, recomputed_identity[0..], identity_digest[0..])) return error.InvalidZigLibIdentityManifest;

    return .{
        .canonical_dir = canonical_dir,
        .identity_digest = identity_digest,
        .files = files,
    };
}

fn parseZigLibFileRecords(
    allocator: std.mem.Allocator,
    reader: *Reader,
) ![]const ZigLibFileRecord {
    var records: std.ArrayListUnmanaged(ZigLibFileRecord) = .empty;
    errdefer {
        for (records.items) |record| allocator.free(record.path);
        records.deinit(allocator);
    }

    const record_count = try reader.readCount();
    var index: usize = 0;
    while (index < record_count) : (index += 1) {
        const path = try reader.readString(allocator);
        errdefer allocator.free(path);
        try records.append(allocator, .{
            .path = path,
            .size = try reader.readInt(u64),
            .inode = try reader.readInt(u64),
            .mtime_nanos = try reader.readInt(i128),
            .ctime_nanos = try reader.readInt(i128),
            .content_digest = try reader.readFixed(FileDigest),
        });
    }
    return try records.toOwnedSlice(allocator);
}

fn writeZigLibIdentityManifestAtomic(
    allocator: std.mem.Allocator,
    path: []const u8,
    manifest: ZigLibIdentityManifest,
) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);

    try appendInt(allocator, u64, &bytes, ZIG_LIB_MANIFEST_MAGIC);
    try appendInt(allocator, u16, &bytes, ZIG_LIB_MANIFEST_VERSION);
    try appendString(allocator, &bytes, manifest.canonical_dir);
    try bytes.appendSlice(allocator, &manifest.identity_digest);
    try appendInt(allocator, u32, &bytes, @intCast(manifest.files.len));
    for (manifest.files) |record| {
        try appendString(allocator, &bytes, record.path);
        try appendInt(allocator, u64, &bytes, record.size);
        try appendInt(allocator, u64, &bytes, record.inode);
        try appendInt(allocator, i128, &bytes, record.mtime_nanos);
        try appendInt(allocator, i128, &bytes, record.ctime_nanos);
        try bytes.appendSlice(allocator, &record.content_digest);
    }

    try writeFileAtomic(allocator, path, bytes.items);
}

fn compilerIdentityManifestPath(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    canonical_exe_path: []const u8,
) ![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hasher, canonical_exe_path);
    const digest = hasher.finalResult();
    const path_key = std.mem.readInt(u64, digest[0..8], .little);
    return std.fmt.allocPrint(
        allocator,
        "{s}/compiler-{x:0>16}.identity",
        .{ cache_dir, path_key },
    );
}

fn readCompilerIdentityManifest(
    allocator: std.mem.Allocator,
    path: []const u8,
) ReadCompilerIdentityManifestError!CompilerIdentityManifest {
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        std.Options.debug_io,
        path,
        allocator,
        .limited(MAX_TOOLCHAIN_MANIFEST_BYTES),
    ) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CompilerIdentityManifestReadFailed,
    };
    defer allocator.free(bytes);
    return deserializeCompilerIdentityManifest(allocator, bytes);
}

fn deserializeCompilerIdentityManifest(allocator: std.mem.Allocator, bytes: []const u8) !CompilerIdentityManifest {
    var reader: Reader = .{ .bytes = bytes };
    const magic = reader.readInt(u64) catch return error.InvalidCompilerIdentityManifest;
    if (magic != COMPILER_MANIFEST_MAGIC) return error.InvalidCompilerIdentityManifest;
    const version = reader.readInt(u16) catch return error.InvalidCompilerIdentityManifest;
    if (version != COMPILER_MANIFEST_VERSION) return error.InvalidCompilerIdentityManifest;

    const canonical_path = reader.readString(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCompilerIdentityManifest,
    };
    errdefer allocator.free(canonical_path);
    const identity_digest = reader.readFixed(ToolchainDigest) catch return error.InvalidCompilerIdentityManifest;
    const size = reader.readInt(u64) catch return error.InvalidCompilerIdentityManifest;
    const inode = reader.readInt(u64) catch return error.InvalidCompilerIdentityManifest;
    const mtime_nanos = reader.readInt(i128) catch return error.InvalidCompilerIdentityManifest;
    const ctime_nanos = reader.readInt(i128) catch return error.InvalidCompilerIdentityManifest;
    const content_digest = reader.readFixed(FileDigest) catch return error.InvalidCompilerIdentityManifest;
    if (reader.pos != bytes.len) return error.InvalidCompilerIdentityManifest;

    const recomputed_identity = computeCompilerAggregateIdentityDigest(canonical_path, content_digest);
    if (!std.mem.eql(u8, recomputed_identity[0..], identity_digest[0..])) return error.InvalidCompilerIdentityManifest;

    return .{
        .canonical_path = canonical_path,
        .identity_digest = identity_digest,
        .size = size,
        .inode = inode,
        .mtime_nanos = mtime_nanos,
        .ctime_nanos = ctime_nanos,
        .content_digest = content_digest,
    };
}

fn writeCompilerIdentityManifestAtomic(
    allocator: std.mem.Allocator,
    path: []const u8,
    manifest: CompilerIdentityManifest,
) !void {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);

    try appendInt(allocator, u64, &bytes, COMPILER_MANIFEST_MAGIC);
    try appendInt(allocator, u16, &bytes, COMPILER_MANIFEST_VERSION);
    try appendString(allocator, &bytes, manifest.canonical_path);
    try bytes.appendSlice(allocator, &manifest.identity_digest);
    try appendInt(allocator, u64, &bytes, manifest.size);
    try appendInt(allocator, u64, &bytes, manifest.inode);
    try appendInt(allocator, i128, &bytes, manifest.mtime_nanos);
    try appendInt(allocator, i128, &bytes, manifest.ctime_nanos);
    try bytes.appendSlice(allocator, &manifest.content_digest);

    try writeFileAtomic(allocator, path, bytes.items);
}

fn validateZigLibIdentityManifest(
    allocator: std.mem.Allocator,
    canonical_zig_lib_dir: []const u8,
    manifest: ZigLibIdentityManifest,
    manifest_mtime_nanos: i128,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!bool {
    if (!std.mem.eql(u8, canonical_zig_lib_dir, manifest.canonical_dir)) return false;

    const current = try collectZigLibRecords(allocator, canonical_zig_lib_dir, false, maybe_stats);
    defer freeZigLibRecords(allocator, current);

    if (current.len != manifest.files.len) return false;
    for (manifest.files, current) |stored, live| {
        if (!std.mem.eql(u8, stored.path, live.path)) return false;
        if (stored.size != live.size) return false;
        if (stored.inode != live.inode) return false;
        if (stored.mtime_nanos != live.mtime_nanos) return false;
        if (stored.ctime_nanos != live.ctime_nanos) return false;
        if (live.mtime_nanos >= manifest_mtime_nanos or live.ctime_nanos >= manifest_mtime_nanos) return false;
    }
    return true;
}

fn validateCompilerIdentityManifest(
    canonical_exe_path: []const u8,
    exe_file: std.Io.File,
    manifest: CompilerIdentityManifest,
    manifest_mtime_nanos: i128,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!bool {
    if (!std.mem.eql(u8, canonical_exe_path, manifest.canonical_path)) return false;

    const stat = exe_file.stat(std.Options.debug_io) catch |err|
        return toolchainIdentityError(err, error.CompilerFileStatUnavailable);
    if (maybe_stats) |stats| stats.files_discovered += 1;
    if (stat.kind != .file) return false;
    if (manifest.size != stat.size) return false;
    if (manifest.inode != @as(u64, @intCast(stat.inode))) return false;
    if (manifest.mtime_nanos != stat.mtime.nanoseconds) return false;
    if (manifest.ctime_nanos != stat.ctime.nanoseconds) return false;
    if (stat.mtime.nanoseconds >= manifest_mtime_nanos or stat.ctime.nanoseconds >= manifest_mtime_nanos) return false;
    return true;
}

fn rebuildZigLibIdentityManifest(
    allocator: std.mem.Allocator,
    canonical_zig_lib_dir: []const u8,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!ZigLibIdentityManifest {
    const canonical_dir = try allocator.dupe(u8, canonical_zig_lib_dir);
    errdefer allocator.free(canonical_dir);

    const records = try collectZigLibRecords(allocator, canonical_zig_lib_dir, true, maybe_stats);
    errdefer freeZigLibRecords(allocator, records);

    return .{
        .canonical_dir = canonical_dir,
        .identity_digest = computeZigLibAggregateIdentityDigest(canonical_dir, records),
        .files = records,
    };
}

fn rebuildCompilerIdentityManifest(
    allocator: std.mem.Allocator,
    canonical_exe_path: []const u8,
    exe_file: std.Io.File,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!CompilerIdentityManifest {
    const canonical_path = try allocator.dupe(u8, canonical_exe_path);
    errdefer allocator.free(canonical_path);

    const stat = exe_file.stat(std.Options.debug_io) catch |err|
        return toolchainIdentityError(err, error.CompilerFileStatUnavailable);
    if (stat.kind != .file) return error.CompilerFileNotRegular;
    if (maybe_stats) |stats| stats.files_discovered += 1;
    const content_digest = try hashCompilerFileContents(exe_file, maybe_stats);

    return .{
        .canonical_path = canonical_path,
        .identity_digest = computeCompilerAggregateIdentityDigest(canonical_path, content_digest),
        .size = stat.size,
        .inode = @intCast(stat.inode),
        .mtime_nanos = stat.mtime.nanoseconds,
        .ctime_nanos = stat.ctime.nanoseconds,
        .content_digest = content_digest,
    };
}

fn collectZigLibRecords(
    allocator: std.mem.Allocator,
    canonical_zig_lib_dir: []const u8,
    comptime hash_contents: bool,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError![]ZigLibFileRecord {
    var dir = std.Io.Dir.cwd().openDir(
        std.Options.debug_io,
        canonical_zig_lib_dir,
        .{ .iterate = true },
    ) catch |err| return toolchainIdentityError(err, error.ZigLibDirectoryOpenFailed);
    defer dir.close(std.Options.debug_io);

    var records: std.ArrayListUnmanaged(ZigLibFileRecord) = .empty;
    errdefer {
        for (records.items) |record| allocator.free(record.path);
        records.deinit(allocator);
    }

    var walker = std.Io.Dir.walk(dir, allocator) catch |err|
        return toolchainIdentityError(err, error.ZigLibDirectoryWalkFailed);
    defer walker.deinit();
    while (walker.next(std.Options.debug_io) catch |err|
        return toolchainIdentityError(err, error.ZigLibDirectoryWalkFailed)) |entry|
    {
        if (entry.kind != .file) continue;
        const stat = try zigLibFileStat(dir, entry.path);
        if (stat.kind != .file) continue;
        const digest: FileDigest = if (hash_contents)
            try hashZigLibFileContents(allocator, dir, entry.path, maybe_stats)
        else
            [_]u8{0} ** 32;
        if (maybe_stats) |stats| stats.files_discovered += 1;
        const record_path = try allocator.dupe(u8, entry.path);
        var path_transferred = false;
        errdefer if (!path_transferred) allocator.free(record_path);
        try records.append(allocator, .{
            .path = record_path,
            .size = stat.size,
            .inode = @intCast(stat.inode),
            .mtime_nanos = stat.mtime.nanoseconds,
            .ctime_nanos = stat.ctime.nanoseconds,
            .content_digest = digest,
        });
        path_transferred = true;
    }

    std.mem.sort(ZigLibFileRecord, records.items, {}, struct {
        fn lessThan(_: void, left: ZigLibFileRecord, right: ZigLibFileRecord) bool {
            return std.mem.lessThan(u8, left.path, right.path);
        }
    }.lessThan);
    return try records.toOwnedSlice(allocator);
}

fn zigLibFileStat(dir: std.Io.Dir, relative_path: []const u8) ToolchainIdentityError!std.Io.File.Stat {
    var file = dir.openFile(std.Options.debug_io, relative_path, .{
        .allow_directory = false,
        .path_only = true,
    }) catch |err| return toolchainIdentityError(err, error.ZigLibFileStatUnavailable);
    defer file.close(std.Options.debug_io);
    return file.stat(std.Options.debug_io) catch |err|
        return toolchainIdentityError(err, error.ZigLibFileStatUnavailable);
}

fn cwdFileStat(path: []const u8) !std.Io.File.Stat {
    var file = std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{
        .allow_directory = false,
        .path_only = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.FileStatUnavailable,
    };
    defer file.close(std.Options.debug_io);
    return file.stat(std.Options.debug_io) catch return error.FileStatUnavailable;
}

fn cwdFileMtimeNanos(path: []const u8) !i128 {
    const stat = try cwdFileStat(path);
    return stat.mtime.nanoseconds;
}

fn zeroCacheDigest() CacheDigest {
    return [_]u8{0} ** @sizeOf(CacheDigest);
}

fn recordValidationMiss(
    maybe_stats: ?*ValidationStats,
    reason: ValidationMissReason,
    path: []const u8,
) void {
    if (maybe_stats) |stats| {
        if (stats.miss_reason == null) {
            stats.miss_reason = reason;
            stats.miss_path = path;
        }
    }
}

fn hashZigLibFileContents(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    relative_path: []const u8,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!FileDigest {
    _ = allocator;
    var file = dir.openFile(std.Options.debug_io, relative_path, .{
        .allow_directory = false,
    }) catch |err| return toolchainIdentityError(err, error.ZigLibFileOpenFailed);
    defer file.close(std.Options.debug_io);
    const digest = build_inputs.fileContentDigest(std.Options.debug_io, file, MAX_TOOLCHAIN_FILE_BYTES) catch |err|
        return toolchainIdentityHashError(err, error.ZigLibFileHashUnavailable);
    if (maybe_stats) |stats| stats.files_hashed += 1;
    return digest;
}

fn hashCompilerFileContents(
    exe_file: std.Io.File,
    maybe_stats: ?*ToolchainIdentityStats,
) ToolchainIdentityError!FileDigest {
    const digest = build_inputs.fileContentDigest(std.Options.debug_io, exe_file, MAX_TOOLCHAIN_FILE_BYTES) catch |err|
        return toolchainIdentityHashError(err, error.CompilerFileHashUnavailable);
    if (maybe_stats) |stats| stats.files_hashed += 1;
    return digest;
}

fn computeZigLibAggregateIdentityDigest(canonical_dir: []const u8, records: []const ZigLibFileRecord) ToolchainDigest {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hashIdentityInt(u32, &hasher, ZIG_LIB_IDENTITY_MAGIC);
    hashIdentityInt(u16, &hasher, ZIG_LIB_IDENTITY_VERSION);
    hashBytes(&hasher, canonical_dir);
    const file_count: u64 = records.len;
    hashIdentityInt(u64, &hasher, file_count);
    for (records) |record| {
        hashZigLibFileRecordIdentity(&hasher, record);
    }
    return hasher.finalResult();
}

fn hashZigLibFileRecordIdentity(hasher: *std.crypto.hash.sha2.Sha256, record: ZigLibFileRecord) void {
    hashBytes(hasher, record.path);
    hashIdentityInt(u64, hasher, record.size);
    hashIdentityInt(u64, hasher, record.inode);
    hashIdentityInt(i128, hasher, record.mtime_nanos);
    hashIdentityInt(i128, hasher, record.ctime_nanos);
    hasher.update(record.content_digest[0..]);
}

fn hashIdentityInt(comptime T: type, hasher: *std.crypto.hash.sha2.Sha256, value: T) void {
    var buffer: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buffer, value, .little);
    hasher.update(&buffer);
}

fn computeCompilerAggregateIdentityDigest(canonical_path: []const u8, content_digest: FileDigest) ToolchainDigest {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    const magic = COMPILER_IDENTITY_MAGIC;
    const version = COMPILER_IDENTITY_VERSION;
    hashBytes(&hasher, std.mem.asBytes(&magic));
    hashBytes(&hasher, std.mem.asBytes(&version));
    hashBytes(&hasher, canonical_path);
    hashBytes(&hasher, &content_digest);
    return hasher.finalResult();
}

fn freeZigLibRecords(allocator: std.mem.Allocator, records: []const ZigLibFileRecord) void {
    for (records) |record| allocator.free(record.path);
    allocator.free(records);
}

fn recordsAreStrictlySorted(records: []const ZigLibFileRecord) bool {
    if (records.len == 0) return true;
    var index: usize = 1;
    while (index < records.len) : (index += 1) {
        if (!std.mem.lessThan(u8, records[index - 1].path, records[index].path)) return false;
    }
    return true;
}

fn serializeZigLibIdentityManifestForTest(
    allocator: std.mem.Allocator,
    canonical_dir: []const u8,
    identity_digest: ToolchainDigest,
    records: []const ZigLibFileRecord,
) ![]const u8 {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer bytes.deinit(allocator);

    try appendInt(allocator, u64, &bytes, ZIG_LIB_MANIFEST_MAGIC);
    try appendInt(allocator, u16, &bytes, ZIG_LIB_MANIFEST_VERSION);
    try appendString(allocator, &bytes, canonical_dir);
    try bytes.appendSlice(allocator, &identity_digest);
    try appendInt(allocator, u32, &bytes, @intCast(records.len));
    for (records) |record| {
        try appendString(allocator, &bytes, record.path);
        try appendInt(allocator, u64, &bytes, record.size);
        try appendInt(allocator, u64, &bytes, record.inode);
        try appendInt(allocator, i128, &bytes, record.mtime_nanos);
        try appendInt(allocator, i128, &bytes, record.ctime_nanos);
        try bytes.appendSlice(allocator, &record.content_digest);
    }
    return try bytes.toOwnedSlice(allocator);
}

fn serializeCompilerIdentityManifestForTest(
    allocator: std.mem.Allocator,
    canonical_path: []const u8,
    identity_digest: ToolchainDigest,
    size: u64,
    inode: u64,
    mtime_nanos: i128,
    ctime_nanos: i128,
    content_digest: FileDigest,
) ![]const u8 {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer bytes.deinit(allocator);

    try appendInt(allocator, u64, &bytes, COMPILER_MANIFEST_MAGIC);
    try appendInt(allocator, u16, &bytes, COMPILER_MANIFEST_VERSION);
    try appendString(allocator, &bytes, canonical_path);
    try bytes.appendSlice(allocator, &identity_digest);
    try appendInt(allocator, u64, &bytes, size);
    try appendInt(allocator, u64, &bytes, inode);
    try appendInt(allocator, i128, &bytes, mtime_nanos);
    try appendInt(allocator, i128, &bytes, ctime_nanos);
    try bytes.appendSlice(allocator, &content_digest);
    return try bytes.toOwnedSlice(allocator);
}

fn testDigest(byte: u8) CacheDigest {
    return [_]u8{byte} ** @sizeOf(CacheDigest);
}

test "manifest invocation identity sorts build opts deterministically" {
    const allocator = std.testing.allocator;
    const left_opts = [_]BuildOpt{
        .{ .key = "beta", .value = "2" },
        .{ .key = "alpha", .value = "1" },
    };
    const right_opts = [_]BuildOpt{
        .{ .key = "alpha", .value = "1" },
        .{ .key = "beta", .value = "2" },
    };
    const base: InvocationInputs = .{
        .build_source = "pub struct App.Builder {}",
        .project_root = "/tmp/project",
        .target_name = "test",
        .build_opts = &left_opts,
        .zig_lib_dir = "/tmp/zig/lib",
        .zig_lib_identity_digest = testDigest(0x45),
        .compiler_identity_digest = testDigest(0x12),
    };
    var other = base;
    other.build_opts = &right_opts;
    try std.testing.expectEqual(
        try hashInvocationIdentity(allocator, base),
        try hashInvocationIdentity(allocator, other),
    );
}

test "manifest invocation identity includes required build controls and tool identities" {
    const allocator = std.testing.allocator;
    const base: InvocationInputs = .{
        .build_source = "pub struct App.Builder {}",
        .project_root = "/tmp/project",
        .target_name = "test",
        .overrides = .{
            .memory = "Memory.ARC",
            .target = "aarch64-macos-none",
        },
        .collect_arc_stats = false,
        .zap_lib_dir = "/tmp/zap/lib",
        .zig_lib_dir = "/tmp/zig/lib",
        .zig_lib_identity_digest = testDigest(1),
        .compiler_identity_digest = testDigest(2),
    };
    const base_hash = try hashInvocationIdentity(allocator, base);

    var changed_compiler = base;
    changed_compiler.compiler_identity_digest = testDigest(3);
    const changed_compiler_hash = try hashInvocationIdentity(allocator, changed_compiler);
    try std.testing.expect(!std.mem.eql(u8, &base_hash, &changed_compiler_hash));

    var changed_zig_lib = base;
    changed_zig_lib.zig_lib_identity_digest = testDigest(4);
    const changed_zig_lib_hash = try hashInvocationIdentity(allocator, changed_zig_lib);
    try std.testing.expect(!std.mem.eql(u8, &base_hash, &changed_zig_lib_hash));

    var changed_zap_lib = base;
    changed_zap_lib.zap_lib_dir = "/tmp/other-zap/lib";
    const changed_zap_lib_hash = try hashInvocationIdentity(allocator, changed_zap_lib);
    try std.testing.expect(!std.mem.eql(u8, &base_hash, &changed_zap_lib_hash));

    var changed_overrides = base;
    changed_overrides.overrides.memory = "Memory.Tracking";
    const changed_overrides_hash = try hashInvocationIdentity(allocator, changed_overrides);
    try std.testing.expect(!std.mem.eql(u8, &base_hash, &changed_overrides_hash));

    var changed_arc_stats = base;
    changed_arc_stats.collect_arc_stats = true;
    const changed_arc_stats_hash = try hashInvocationIdentity(allocator, changed_arc_stats);
    try std.testing.expect(!std.mem.eql(u8, &base_hash, &changed_arc_stats_hash));

    // P2-R1 (D6): flipping `-Ddebug-info=` or `-Dframe-pointers=` must
    // change the identity — otherwise two builds differing only in those
    // flags false-hit the manifest snapshot (base leaves both null).
    var changed_debug_info = base;
    changed_debug_info.overrides.debug_info = 2;
    const changed_debug_info_hash = try hashInvocationIdentity(allocator, changed_debug_info);
    try std.testing.expect(!std.mem.eql(u8, &base_hash, &changed_debug_info_hash));

    var changed_frame_pointers = base;
    changed_frame_pointers.overrides.frame_pointers = true;
    const changed_frame_pointers_hash = try hashInvocationIdentity(allocator, changed_frame_pointers);
    try std.testing.expect(!std.mem.eql(u8, &base_hash, &changed_frame_pointers_hash));
}

test "a snapshot reads as it was written" {
    const allocator = std.testing.allocator;
    const steps = [_]PipelineStep{ .compile, .{ .run = .{ .args = &.{ "--only", "math" }, .forward_args = true } } };
    const snapshot: Snapshot = .{
        .invocation_identity = testDigest(99),
        .cache_key_hex = "abcd",
        .cached_artifact_path = ".zap-cache/o/abcd/app",
        .output_path = "zap-out/bin/app",
        .kind = .bin,
        .target = "aarch64-macos-none",
        .debug_symbols_required = true,
        .pipeline = .{ .steps = &steps },
        .dependencies = &.{
            .{ .file = .{
                .path = "lib/app.zap",
                .content_digest = testDigest(0x11),
                .state = .{ .size = 12, .inode = 13, .mtime_nanos = 14, .ctime_nanos = 15 },
            } },
            .{ .source_files = .{ .path = "lib", .extent = .tree, .names_hash = 22 } },
            .{ .env_var = .{ .name = "PATH", .present = true, .value_hash = 33 } },
            .{ .glob = .{ .pattern = "lib/**/*.zap", .result_hash = 44 } },
        },
    };

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(tmp_path);
    const snapshot_path = try std.fs.path.join(allocator, &.{ tmp_path, ".zap-cache/target.build-plan" });
    defer allocator.free(snapshot_path);
    try writeSnapshotAtomic(allocator, snapshot_path, snapshot);

    var restored = try readSnapshot(allocator, snapshot_path);
    defer restored.deinit(allocator);
    try std.testing.expectEqualDeep(snapshot, restored);
}

test "artifact path is content addressed under cache object directory" {
    const allocator = std.testing.allocator;
    const digest_hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const path = try artifactPath(allocator, ".zap-cache", digest_hex, "zap_test");
    defer allocator.free(path);
    try std.testing.expectEqualStrings(".zap-cache/o/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef/zap_test", path);
}

test "a snapshot of another version is told from a damaged one" {
    const allocator = std.testing.allocator;
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);

    try std.testing.expectError(error.DamagedCacheFile, deserialize(allocator, "not a snapshot"));
    try appendInt(allocator, u64, &bytes, MAGIC);
    try appendInt(allocator, u16, &bytes, VERSION - 1);
    try std.testing.expectError(error.SnapshotVersionMismatch, deserialize(allocator, bytes.items));
}

fn programKeyHexForTest(artifacts_dir: []const u8, reads: enum { nothing, note, note_and_variable, variable_and_note }, note_path: []const u8) ![]const u8 {
    var build_reader: build_inputs.Reader = .initUnkept(std.testing.allocator, std.testing.io);
    defer build_reader.deinit();
    if (reads == .variable_and_note) _ = try build_reader.variableAtCompileTime("ZAP_TEST_NO_SUCH_VARIABLE");
    if (reads != .nothing) _ = try build_reader.readFileAtCompileTime(note_path, .unlimited);
    if (reads == .note_and_variable) _ = try build_reader.variableAtCompileTime("ZAP_TEST_NO_SUCH_VARIABLE");
    return recordProgramKeyHex(std.testing.allocator, &build_reader, artifacts_dir, "abcd");
}

test "a program's key covers what its compile-time code has read" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const note_path = try std.fs.path.join(allocator, &.{ root, "note.txt" });
    defer allocator.free(note_path);
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "old" });

    {
        var build_reader: build_inputs.Reader = .initUnkept(allocator, std.testing.io);
        defer build_reader.deinit();
        try std.testing.expectEqual(null, try recordedProgramKeyHex(allocator, &build_reader, root, "abcd"));
    }
    const without_inputs = try programKeyHexForTest(root, .nothing, note_path);
    defer allocator.free(without_inputs);
    try std.testing.expectEqualStrings("abcd", without_inputs);
    const with_both = try programKeyHexForTest(root, .note_and_variable, note_path);
    defer allocator.free(with_both);
    const in_other_order = try programKeyHexForTest(root, .variable_and_note, note_path);
    defer allocator.free(in_other_order);
    try std.testing.expectEqualStrings(with_both, in_other_order);
    const with_note = try programKeyHexForTest(root, .note, note_path);
    defer allocator.free(with_note);
    try std.testing.expect(!std.mem.eql(u8, with_both, with_note));
    try std.testing.expect(!std.mem.eql(u8, without_inputs, with_note));

    // The next build finds the program, and depends on the note as well.
    {
        var build_reader: build_inputs.Reader = .initUnkept(allocator, std.testing.io);
        defer build_reader.deinit();
        const recorded = (try recordedProgramKeyHex(allocator, &build_reader, root, "abcd")).?;
        defer allocator.free(recorded);
        try std.testing.expectEqualStrings(with_note, recorded);
        try std.testing.expectEqual(@as(usize, 1), build_reader.compile_time.items.len);
        try std.testing.expectEqual(@as(usize, 1), build_reader.dependencies.items.len);
    }
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "new" });
    {
        var build_reader: build_inputs.Reader = .initUnkept(allocator, std.testing.io);
        defer build_reader.deinit();
        try std.testing.expectEqual(null, try recordedProgramKeyHex(allocator, &build_reader, root, "abcd"));
    }
    const with_new_note = try programKeyHexForTest(root, .note, note_path);
    defer allocator.free(with_new_note);
    try std.testing.expect(!std.mem.eql(u8, with_note, with_new_note));

    // A record that is cut off is as good as none. The next build writes it anew.
    const record_name = "abcd/" ++ COMPILE_TIME_INPUTS_FILENAME;
    const record = try tmp_dir.dir.readFileAlloc(std.testing.io, record_name, allocator, .unlimited);
    defer allocator.free(record);
    for (0..record.len) |length| {
        try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = record_name, .data = record[0..length] });
        var build_reader: build_inputs.Reader = .initUnkept(allocator, std.testing.io);
        defer build_reader.deinit();
        try std.testing.expectEqual(null, try recordedProgramKeyHex(allocator, &build_reader, root, "abcd"));
    }
}

test "snapshot deserialization frees owned strings on malformed data" {
    const allocator = std.testing.allocator;
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);

    try appendInt(allocator, u64, &bytes, MAGIC);
    try appendInt(allocator, u16, &bytes, VERSION);
    try appendInt(allocator, u64, &bytes, 1);
    try appendString(allocator, &bytes, "cache-key");
    try appendString(allocator, &bytes, ".zap-cache/o/cache-key/app");
    try appendString(allocator, &bytes, "zap-out/bin/app");
    try appendInt(allocator, u8, &bytes, 99);

    try std.testing.expectError(error.DamagedCacheFile, deserialize(allocator, bytes.items));
}

fn exerciseDeserializeAllocationFailures(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var snapshot = try deserialize(allocator, bytes);
    snapshot.deinit(allocator);
}

test "snapshot deserialization frees everything when bytes are missing or memory runs out" {
    const allocator = std.testing.allocator;
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);
    try serializeInto(allocator, &bytes, .{
        .invocation_identity = testDigest(1),
        .cache_key_hex = "abcd",
        .cached_artifact_path = ".zap-cache/o/abcd/app",
        .output_path = "zap-out/bin/app",
        .kind = .bin,
        .debug_symbols_required = false,
        .dependencies = &.{
            .{ .file = .{ .path = "lib/app.zap", .content_digest = testDigest(2) } },
            .{ .env_var = .{ .name = "PATH", .present = true, .value_hash = 33 } },
        },
    });

    for (0..bytes.items.len) |length| {
        try std.testing.expectError(error.DamagedCacheFile, deserialize(allocator, bytes.items[0..length]));
    }
    try std.testing.checkAllAllocationFailures(allocator, exerciseDeserializeAllocationFailures, .{bytes.items});
    try bytes.append(allocator, 0);
    try std.testing.expectError(error.DamagedCacheFile, deserialize(allocator, bytes.items));
}

test "atomic writes replace final file without fixed temp artifact" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const tmp_path = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(tmp_path);
    const path = try std.fs.path.join(allocator, &.{ tmp_path, "cache/target.hash" });
    defer allocator.free(path);
    const fixed_tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(fixed_tmp_path);

    try writeFileAtomic(allocator, path, "first");
    try writeFileAtomic(allocator, path, "second");

    const contents = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, allocator, .limited(1024));
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("second", contents);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.Options.debug_io, fixed_tmp_path, .{}));
}

/// Returns once a file written in `dir` gets a later time than the file at
/// `sub_path` has. File times advance in steps (a scheduler tick on Linux), so
/// files written in a row can share one, and an identity manifest that is not
/// newer than every file it describes is not trusted.
fn waitForLaterFileTime(dir: std.Io.Dir, sub_path: []const u8) !void {
    const written = try dir.statFile(std.testing.io, sub_path, .{});
    while (true) {
        try dir.writeFile(std.testing.io, .{ .sub_path = "file-time-probe", .data = "" });
        const probe = try dir.statFile(std.testing.io, "file-time-probe", .{});
        if (probe.mtime.nanoseconds > written.mtime.nanoseconds and
            probe.mtime.nanoseconds > written.ctime.nanoseconds) return;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "Zig lib identity manifest reuses file hashes on unchanged second call" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.createDirPath(std.Options.debug_io, "zig-lib/std") catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zig-lib/std/start.zig", .data = "pub const start = true;" }) catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zig-lib/build_runner.zig", .data = "pub fn main() void {}" }) catch return error.Unexpected;
    try waitForLaterFileTime(tmp_dir.dir, "zig-lib/build_runner.zig");

    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const zig_lib_dir = try std.fs.path.join(allocator, &.{ root, "zig-lib" });
    defer allocator.free(zig_lib_dir);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache" });
    defer allocator.free(cache_dir);

    var first_stats: ToolchainIdentityStats = .{};
    const first_hash = try zigLibIdentityDigest(allocator, cache_dir, zig_lib_dir, &first_stats);
    try std.testing.expect(!first_stats.manifest_hit);
    try std.testing.expectEqual(@as(usize, 2), first_stats.files_discovered);
    try std.testing.expectEqual(@as(usize, 2), first_stats.files_hashed);

    var second_stats: ToolchainIdentityStats = .{};
    const second_hash = try zigLibIdentityDigest(allocator, cache_dir, zig_lib_dir, &second_stats);
    try std.testing.expectEqual(first_hash, second_hash);
    try std.testing.expect(second_stats.manifest_hit);
    try std.testing.expectEqual(@as(usize, 2), second_stats.files_discovered);
    try std.testing.expectEqual(@as(usize, 0), second_stats.files_hashed);
}

test "Zig lib identity manifest invalidates on content and path changes" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.createDirPath(std.Options.debug_io, "zig-a/std") catch return error.Unexpected;
    tmp_dir.dir.createDirPath(std.Options.debug_io, "zig-b/std") catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zig-a/std/start.zig", .data = "pub const value = 1;" }) catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zig-b/std/start.zig", .data = "pub const value = 1;" }) catch return error.Unexpected;

    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache" });
    defer allocator.free(cache_dir);
    const path_a = try std.fs.path.join(allocator, &.{ root, "zig-a" });
    defer allocator.free(path_a);
    const path_b = try std.fs.path.join(allocator, &.{ root, "zig-b" });
    defer allocator.free(path_b);

    const hash_a = try zigLibIdentityDigest(allocator, cache_dir, path_a, null);
    const hash_b = try zigLibIdentityDigest(allocator, cache_dir, path_b, null);
    try std.testing.expect(!std.mem.eql(u8, hash_a[0..], hash_b[0..]));

    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zig-a/std/start.zig", .data = "pub const value = 1000;" }) catch return error.Unexpected;
    const changed_hash_a = try zigLibIdentityDigest(allocator, cache_dir, path_a, null);
    try std.testing.expect(!std.mem.eql(u8, hash_a[0..], changed_hash_a[0..]));
}

test "Zig lib aggregate identity includes record stat identity" {
    const base_records = [_]ZigLibFileRecord{
        .{
            .path = "std/start.zig",
            .size = 100,
            .inode = 200,
            .mtime_nanos = 300,
            .ctime_nanos = 400,
            .content_digest = testDigest(0x42),
        },
    };
    const base_identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &base_records);

    var changed_size = base_records;
    changed_size[0].size += 1;
    const size_identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &changed_size);
    try std.testing.expect(!std.mem.eql(u8, base_identity[0..], size_identity[0..]));

    var changed_inode = base_records;
    changed_inode[0].inode += 1;
    const inode_identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &changed_inode);
    try std.testing.expect(!std.mem.eql(u8, base_identity[0..], inode_identity[0..]));

    var changed_mtime = base_records;
    changed_mtime[0].mtime_nanos += 1;
    const mtime_identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &changed_mtime);
    try std.testing.expect(!std.mem.eql(u8, base_identity[0..], mtime_identity[0..]));

    var changed_ctime = base_records;
    changed_ctime[0].ctime_nanos += 1;
    const ctime_identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &changed_ctime);
    try std.testing.expect(!std.mem.eql(u8, base_identity[0..], ctime_identity[0..]));

    var changed_content = base_records;
    changed_content[0].content_digest = testDigest(0x43);
    const content_identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &changed_content);
    try std.testing.expect(!std.mem.eql(u8, base_identity[0..], content_identity[0..]));
}

test "Zig lib identity manifest corrupt or missing file recomputes safely" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.createDirPath(std.Options.debug_io, "zig-lib/std") catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zig-lib/std/start.zig", .data = "pub const start = true;" }) catch return error.Unexpected;

    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const zig_lib_dir = try std.fs.path.join(allocator, &.{ root, "zig-lib" });
    defer allocator.free(zig_lib_dir);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache" });
    defer allocator.free(cache_dir);

    const first_hash = try zigLibIdentityDigest(allocator, cache_dir, zig_lib_dir, null);
    const canonical_dir_z = std.Io.Dir.cwd().realPathFileAlloc(std.Options.debug_io, zig_lib_dir, allocator) catch return error.Unexpected;
    defer allocator.free(canonical_dir_z);
    const manifest_path = try zigLibIdentityManifestPath(allocator, cache_dir, canonical_dir_z);
    defer allocator.free(manifest_path);

    try writeFileAtomic(allocator, manifest_path, "not a valid manifest");
    var corrupt_stats: ToolchainIdentityStats = .{};
    const corrupt_recomputed = try zigLibIdentityDigest(allocator, cache_dir, zig_lib_dir, &corrupt_stats);
    try std.testing.expectEqual(first_hash, corrupt_recomputed);
    try std.testing.expect(!corrupt_stats.manifest_hit);
    try std.testing.expectEqual(@as(usize, 1), corrupt_stats.files_hashed);

    try std.Io.Dir.cwd().deleteFile(std.Options.debug_io, manifest_path);
    var missing_stats: ToolchainIdentityStats = .{};
    const missing_recomputed = try zigLibIdentityDigest(allocator, cache_dir, zig_lib_dir, &missing_stats);
    try std.testing.expectEqual(first_hash, missing_recomputed);
    try std.testing.expect(!missing_stats.manifest_hit);
    try std.testing.expectEqual(@as(usize, 1), missing_stats.files_hashed);
}

test "Zig lib identity manifest malformed allocated records clean up safely" {
    const allocator = std.testing.allocator;
    const digest_a = [_]u8{1} ** 32;
    const digest_b = [_]u8{2} ** 32;

    const unsorted_records = [_]ZigLibFileRecord{
        .{ .path = "b.zig", .size = 1, .inode = 10, .mtime_nanos = 20, .ctime_nanos = 30, .content_digest = digest_b },
        .{ .path = "a.zig", .size = 1, .inode = 11, .mtime_nanos = 21, .ctime_nanos = 31, .content_digest = digest_a },
    };
    const unsorted_identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &unsorted_records);
    const unsorted_bytes = try serializeZigLibIdentityManifestForTest(
        allocator,
        "/tmp/zig-lib",
        unsorted_identity,
        &unsorted_records,
    );
    defer allocator.free(unsorted_bytes);
    try std.testing.expectError(
        error.InvalidZigLibIdentityManifest,
        deserializeZigLibIdentityManifest(allocator, unsorted_bytes),
    );

    const sorted_records = [_]ZigLibFileRecord{
        .{ .path = "a.zig", .size = 1, .inode = 11, .mtime_nanos = 21, .ctime_nanos = 31, .content_digest = digest_a },
        .{ .path = "b.zig", .size = 1, .inode = 10, .mtime_nanos = 20, .ctime_nanos = 30, .content_digest = digest_b },
    };
    const mismatched_bytes = try serializeZigLibIdentityManifestForTest(
        allocator,
        "/tmp/zig-lib",
        testDigest(0xaa),
        &sorted_records,
    );
    defer allocator.free(mismatched_bytes);
    try std.testing.expectError(
        error.InvalidZigLibIdentityManifest,
        deserializeZigLibIdentityManifest(allocator, mismatched_bytes),
    );
}

test "Zig lib identity manifest preserves OOM while reading canonical dir" {
    const allocator = std.testing.allocator;
    const records = [_]ZigLibFileRecord{};
    const identity = computeZigLibAggregateIdentityDigest("/tmp/zig-lib", &records);
    const bytes = try serializeZigLibIdentityManifestForTest(
        allocator,
        "/tmp/zig-lib",
        identity,
        &records,
    );
    defer allocator.free(bytes);

    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        deserializeZigLibIdentityManifest(failing_allocator.allocator(), bytes),
    );
}

test "Zig lib identity digest preserves OOM during canonicalization" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.createDirPath(std.Options.debug_io, "zig-lib") catch return error.Unexpected;
    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const zig_lib_dir = try std.fs.path.join(allocator, &.{ root, "zig-lib" });
    defer allocator.free(zig_lib_dir);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache" });
    defer allocator.free(cache_dir);

    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        zigLibIdentityDigest(failing_allocator.allocator(), cache_dir, zig_lib_dir, null),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "Zig lib identity digest reports canonicalization failures" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const missing_zig_lib_dir = try std.fs.path.join(allocator, &.{ root, "missing-zig-lib" });
    defer allocator.free(missing_zig_lib_dir);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache" });
    defer allocator.free(cache_dir);

    try std.testing.expectError(
        error.ZigLibCanonicalizationFailed,
        zigLibIdentityDigest(allocator, cache_dir, missing_zig_lib_dir, null),
    );
}

test "Zig lib identity manifest read errors are not treated as corrupt bytes" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const manifest_path = try std.fs.path.join(allocator, &.{ root, "not-a-file.identity" });
    defer allocator.free(manifest_path);
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, manifest_path);

    if (readZigLibIdentityManifest(allocator, manifest_path)) |manifest| {
        var owned = manifest;
        owned.deinit(allocator);
        return error.ExpectedReadError;
    } else |err| {
        try std.testing.expect(err != error.InvalidZigLibIdentityManifest);
        try std.testing.expect(err != error.FileNotFound);
    }
}

/// The identity of the compiler whose executable is at `path` now.
fn compilerIdentityDigestForPathForTest(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    path: []const u8,
    maybe_stats: ?*ToolchainIdentityStats,
) !ToolchainDigest {
    const exe_file = try std.Io.Dir.cwd().openFile(std.Options.debug_io, path, .{});
    defer exe_file.close(std.Options.debug_io);
    return compilerIdentityDigestForFile(allocator, cache_dir, path, exe_file, maybe_stats);
}

test "compiler identity stays that of the running executable when its file is replaced" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator);
    defer allocator.free(root);
    const compiler_path = try std.fs.path.join(allocator, &.{ root, "zap" });
    defer allocator.free(compiler_path);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache/toolchain" });
    defer allocator.free(cache_dir);

    try tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zap", .data = "compiler bytes" });
    const running_file = try tmp_dir.dir.openFile(std.Options.debug_io, "zap", .{});
    defer running_file.close(std.Options.debug_io);
    const running_digest = try compilerIdentityDigestForFile(allocator, cache_dir, compiler_path, running_file, null);

    for ([_][]const u8{ "compiler bytes", "other compiler bytes" }) |installed_bytes| {
        try tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zap.new", .data = installed_bytes });
        try tmp_dir.dir.rename("zap.new", tmp_dir.dir, "zap", std.Options.debug_io);
        const installed_digest = try compilerIdentityDigestForPathForTest(allocator, cache_dir, compiler_path, null);
        try std.testing.expectEqual(
            std.mem.eql(u8, installed_bytes, "compiler bytes"),
            std.mem.eql(u8, &installed_digest, &running_digest),
        );
        // Also after the installed one has left its record in the cache.
        try std.testing.expectEqual(
            running_digest,
            try compilerIdentityDigestForFile(allocator, cache_dir, compiler_path, running_file, null),
        );
    }
}

test "compiler identity manifest reuses executable hash on unchanged second call" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zap", .data = "compiler bytes" }) catch return error.Unexpected;
    try waitForLaterFileTime(tmp_dir.dir, "zap");
    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const compiler_path = try std.fs.path.join(allocator, &.{ root, "zap" });
    defer allocator.free(compiler_path);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache/toolchain" });
    defer allocator.free(cache_dir);

    var first_stats: ToolchainIdentityStats = .{};
    const first_hash = try compilerIdentityDigestForPathForTest(allocator, cache_dir, compiler_path, &first_stats);
    try std.testing.expect(!first_stats.manifest_hit);
    try std.testing.expectEqual(@as(usize, 1), first_stats.files_discovered);
    try std.testing.expectEqual(@as(usize, 1), first_stats.files_hashed);

    var second_stats: ToolchainIdentityStats = .{};
    const second_hash = try compilerIdentityDigestForPathForTest(allocator, cache_dir, compiler_path, &second_stats);
    try std.testing.expectEqual(first_hash, second_hash);
    try std.testing.expect(second_stats.manifest_hit);
    try std.testing.expectEqual(@as(usize, 1), second_stats.files_discovered);
    try std.testing.expectEqual(@as(usize, 0), second_stats.files_hashed);
}

test "compiler identity manifest invalidates on content and path changes" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zap-a", .data = "same compiler bytes" }) catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zap-b", .data = "same compiler bytes" }) catch return error.Unexpected;
    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache/toolchain" });
    defer allocator.free(cache_dir);
    const path_a = try std.fs.path.join(allocator, &.{ root, "zap-a" });
    defer allocator.free(path_a);
    const path_b = try std.fs.path.join(allocator, &.{ root, "zap-b" });
    defer allocator.free(path_b);

    const hash_a = try compilerIdentityDigestForPathForTest(allocator, cache_dir, path_a, null);
    const hash_b = try compilerIdentityDigestForPathForTest(allocator, cache_dir, path_b, null);
    try std.testing.expect(!std.mem.eql(u8, hash_a[0..], hash_b[0..]));

    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zap-a", .data = "changed compiler bytes are longer" }) catch return error.Unexpected;
    const changed_hash_a = try compilerIdentityDigestForPathForTest(allocator, cache_dir, path_a, null);
    try std.testing.expect(!std.mem.eql(u8, hash_a[0..], changed_hash_a[0..]));
}

test "compiler identity manifest corrupt or malformed data recomputes safely" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.writeFile(std.Options.debug_io, .{ .sub_path = "zap", .data = "compiler bytes" }) catch return error.Unexpected;
    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const compiler_path = try std.fs.path.join(allocator, &.{ root, "zap" });
    defer allocator.free(compiler_path);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache/toolchain" });
    defer allocator.free(cache_dir);

    const first_hash = try compilerIdentityDigestForPathForTest(allocator, cache_dir, compiler_path, null);
    const manifest_path = try compilerIdentityManifestPath(allocator, cache_dir, compiler_path);
    defer allocator.free(manifest_path);

    try writeFileAtomic(allocator, manifest_path, "not a valid manifest");
    var corrupt_stats: ToolchainIdentityStats = .{};
    const corrupt_recomputed = try compilerIdentityDigestForPathForTest(allocator, cache_dir, compiler_path, &corrupt_stats);
    try std.testing.expectEqual(first_hash, corrupt_recomputed);
    try std.testing.expect(!corrupt_stats.manifest_hit);
    try std.testing.expectEqual(@as(usize, 1), corrupt_stats.files_hashed);

    const digest = [_]u8{9} ** 32;
    const malformed_bytes = try serializeCompilerIdentityManifestForTest(
        allocator,
        compiler_path,
        testDigest(0xbb),
        1,
        2,
        3,
        4,
        digest,
    );
    defer allocator.free(malformed_bytes);
    try std.testing.expectError(
        error.InvalidCompilerIdentityManifest,
        deserializeCompilerIdentityManifest(allocator, malformed_bytes),
    );
}

test "compiler identity manifest preserves OOM while reading canonical path" {
    const allocator = std.testing.allocator;
    const digest = [_]u8{7} ** 32;
    const identity = computeCompilerAggregateIdentityDigest("/tmp/zap", digest);
    const bytes = try serializeCompilerIdentityManifestForTest(
        allocator,
        "/tmp/zap",
        identity,
        1,
        2,
        3,
        4,
        digest,
    );
    defer allocator.free(bytes);

    var failing_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        deserializeCompilerIdentityManifest(failing_allocator.allocator(), bytes),
    );
}

test "compiler identity digest preserves OOM" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        compilerIdentityDigest(failing_allocator.allocator(), ".zap-cache/toolchain", null),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "compiler identity digest refuses an executable that is no regular file" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const root = try tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator);
    defer allocator.free(root);
    const cache_dir = try std.fs.path.join(allocator, &.{ root, ".zap-cache/toolchain" });
    defer allocator.free(cache_dir);
    const directory = try std.Io.Dir.cwd().openFile(std.Options.debug_io, root, .{});
    defer directory.close(std.Options.debug_io);

    try std.testing.expectError(
        error.CompilerFileNotRegular,
        compilerIdentityDigestForFile(allocator, cache_dir, root, directory, null),
    );
    try std.testing.expectError(error.CompilerFileHashUnavailable, hashCompilerFileContents(directory, null));
}

test "a snapshot holds while its artifact and everything that the build has read are there" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDirPath(std.testing.io, "lib");
    try tmp_dir.dir.createDirPath(std.testing.io, ".zap-cache/o/abcd");
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "lib/app.zap", .data = "pub struct App {}" });
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = ".zap-cache/o/abcd/app", .data = "binary" });

    var path_arena = std.heap.ArenaAllocator.init(allocator);
    defer path_arena.deinit();
    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", path_arena.allocator());
    const file_path = try std.fs.path.join(path_arena.allocator(), &.{ tmp_path, "lib/app.zap" });
    const snapshot: Snapshot = .{
        .invocation_identity = testDigest(1),
        .cache_key_hex = "abcd",
        .cached_artifact_path = try std.fs.path.join(path_arena.allocator(), &.{ tmp_path, ".zap-cache/o/abcd/app" }),
        .output_path = try std.fs.path.join(path_arena.allocator(), &.{ tmp_path, "zap-out/bin/app" }),
        .kind = .bin,
        .debug_symbols_required = false,
        .dependencies = &.{
            .ofVariable("ZAP_TEST_NO_SUCH_VARIABLE", null),
            .{ .file = .{ .path = file_path, .content_digest = build_inputs.contentDigest("pub struct App {}") } },
        },
    };

    const Case = struct {
        fn expect(expected: ?ValidationMissReason, checked: Snapshot, identity: InvocationIdentity) !void {
            var stats: ValidationStats = .{};
            const result = try validateSnapshot(allocator, checked, .{ .invocation_identity = identity, .stats = &stats });
            try std.testing.expectEqual(if (expected == null) ValidationResult.valid else .miss, result);
            try std.testing.expectEqual(expected, stats.miss_reason);
        }
    };
    try Case.expect(null, snapshot, testDigest(1));
    try Case.expect(.invocation_identity_changed, snapshot, testDigest(2));

    var wrong_cache_key = snapshot;
    wrong_cache_key.cache_key_hex = "different";
    try Case.expect(.cached_artifact_path_mismatch, wrong_cache_key, testDigest(1));
    var missing_dsym = snapshot;
    missing_dsym.debug_symbols_required = true;
    try Case.expect(.debug_symbols_missing, missing_dsym, testDigest(1));
    try tmp_dir.dir.deleteFile(std.testing.io, ".zap-cache/o/abcd/app");
    try Case.expect(.cached_artifact_missing, snapshot, testDigest(1));
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = ".zap-cache/o/abcd/app", .data = "binary" });

    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "lib/app.zap", .data = "pub struct New {}" });
    var stats: ValidationStats = .{};
    try std.testing.expectEqual(
        ValidationResult.miss,
        try validateSnapshot(allocator, snapshot, .{ .invocation_identity = testDigest(1), .stats = &stats }),
    );
    const detail = try validationMissDetailAlloc(allocator, stats);
    defer allocator.free(detail);
    try std.testing.expect(std.mem.startsWith(u8, detail, "file_content_changed "));
    try std.testing.expect(std.mem.endsWith(u8, detail, "lib/app.zap"));
    try std.testing.expectEqual(@as(usize, 1), stats.inputs.files_hashed);
}

test "snapshot validation propagates cached artifact access failures" {
    const allocator = std.testing.allocator;

    const too_long_prefix = try allocator.alloc(u8, std.fs.max_path_bytes + 1);
    defer allocator.free(too_long_prefix);
    @memset(too_long_prefix, 'a');
    const cached_artifact_path = try std.fmt.allocPrint(allocator, "{s}/abcd/app", .{too_long_prefix});
    defer allocator.free(cached_artifact_path);

    const snapshot: Snapshot = .{
        .invocation_identity = testDigest(1),
        .cache_key_hex = "abcd",
        .cached_artifact_path = cached_artifact_path,
        .output_path = "zap-out/bin/app",
        .kind = .bin,
        .debug_symbols_required = false,
    };

    try std.testing.expectError(
        error.NameTooLong,
        validateSnapshot(allocator, snapshot, .{ .invocation_identity = testDigest(1) }),
    );
}

test "snapshot validation propagates allocation failures" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDirPath(std.testing.io, "abcd");
    try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = "abcd/app", .data = "binary" });
    const tmp_path = try tmp_dir.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(tmp_path);
    const cached_artifact_path = try std.fs.path.join(allocator, &.{ tmp_path, "abcd/app" });
    defer allocator.free(cached_artifact_path);

    for ([_]build_inputs.Dependency{
        .{ .directory = .{ .path = tmp_path, .listing_hash = 0 } },
        .{ .glob = .{ .pattern = cached_artifact_path, .result_hash = 0 } },
    }) |dependency| {
        const snapshot: Snapshot = .{
            .invocation_identity = testDigest(1),
            .cache_key_hex = "abcd",
            .cached_artifact_path = cached_artifact_path,
            .output_path = "zap-out/bin/app",
            .kind = .bin,
            .debug_symbols_required = false,
            .dependencies = &.{dependency},
        };
        var failing_allocator = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        try std.testing.expectError(
            error.OutOfMemory,
            validateSnapshot(failing_allocator.allocator(), snapshot, .{ .invocation_identity = testDigest(1) }),
        );
        try std.testing.expect(failing_allocator.has_induced_failure);
    }
}

fn exerciseReadPipelineAllocationFailures(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var reader: Reader = .{ .bytes = bytes };
    const pipeline = try readPipeline(allocator, &reader);
    defer freePipeline(allocator, pipeline);

    try std.testing.expectEqual(@as(usize, 1), pipeline.steps.len);
    try std.testing.expect(pipeline.steps[0] == .run);
    try std.testing.expectEqualStrings("--only", pipeline.steps[0].run.args[0]);
}

test "P4J2: readPipeline frees read arg when args append fails" {
    const allocator = std.testing.allocator;

    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    defer bytes.deinit(allocator);
    try appendInt(allocator, u32, &bytes, 1);
    try appendInt(allocator, u8, &bytes, 2);
    try appendBool(allocator, &bytes, false);
    try appendInt(allocator, u32, &bytes, 1);
    try appendString(allocator, &bytes, "--only");

    try std.testing.checkAllAllocationFailures(
        allocator,
        exerciseReadPipelineAllocationFailures,
        .{bytes.items},
    );
}

fn exerciseCollectZigLibRecordsAllocationFailures(
    allocator: std.mem.Allocator,
    zig_lib_dir: []const u8,
) !void {
    const records = try collectZigLibRecords(allocator, zig_lib_dir, false, null);
    defer freeZigLibRecords(allocator, records);

    try std.testing.expectEqual(@as(usize, 2), records.len);
    try std.testing.expect(recordsAreStrictlySorted(records));
}

test "P4J2: collectZigLibRecords frees duplicated record paths when append fails" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    tmp_dir.dir.createDirPath(std.Options.debug_io, "zig-lib/std") catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{
        .sub_path = "zig-lib/std/start.zig",
        .data = "pub const start = true;",
    }) catch return error.Unexpected;
    tmp_dir.dir.writeFile(std.Options.debug_io, .{
        .sub_path = "zig-lib/build_runner.zig",
        .data = "pub fn main() void {}",
    }) catch return error.Unexpected;

    const root = tmp_dir.dir.realPathFileAlloc(std.Options.debug_io, ".", allocator) catch return error.Unexpected;
    defer allocator.free(root);
    const zig_lib_dir = try std.fs.path.join(allocator, &.{ root, "zig-lib" });
    defer allocator.free(zig_lib_dir);

    try std.testing.checkAllAllocationFailures(
        allocator,
        exerciseCollectZigLibRecordsAllocationFailures,
        .{zig_lib_dir},
    );
}

test "P1-02-A: invocation identity is order-invariant for build opts and injective over distinct inputs" {
    // The audit's cache property matrix: the identity key must be
    // invariant under build-opt ORDER (sorted before folding) and
    // injective over every distinct input set (length-prefixed framing
    // means distinct inputs never interleave into one stream). A key
    // collision between distinct invocations would false-hit a snapshot
    // and consume the wrong artifact as authoritative.
    const alloc = std.testing.allocator;
    const base: InvocationInputs = .{
        .build_source = "pub struct B {}",
        .project_root = "/tmp/proj",
        .target_name = "app",
        .build_opts = &.{ .{ .key = "zeta", .value = "1" }, .{ .key = "alpha", .value = "2" } },
        .zig_lib_dir = "/lib/zig",
        .zig_lib_identity_digest = [_]u8{1} ** 32,
        .compiler_identity_digest = [_]u8{2} ** 32,
        // These default to the machine the test runs on, which must not
        // equal one of the deltas below.
        .host_arch = "aarch64",
        .host_os = "macos",
    };

    // Order invariance: the same opt list reversed keys identically.
    var reversed = base;
    reversed.build_opts = &.{ .{ .key = "alpha", .value = "2" }, .{ .key = "zeta", .value = "1" } };
    const key_base = try hashInvocationIdentity(alloc, base);
    const key_reversed = try hashInvocationIdentity(alloc, reversed);
    try std.testing.expect(std.mem.eql(u8, &key_base, &key_reversed));

    // Injectivity over an adversarial corpus of single-field deltas:
    // each must produce a DISTINCT key from the base.
    const deltas = [_]struct {
        build_source: ?[]const u8 = null,
        project_root: ?[]const u8 = null,
        target_name: ?[]const u8 = null,
        opts: ?[]const BuildOpt = null,
        optimize: ?u8 = null,
        arc: ?bool = null,
        zap_lib: ?[]const u8 = null,
        zig_lib: ?[]const u8 = null,
        arch: ?[]const u8 = null,
        os: ?[]const u8 = null,
    }{
        .{ .build_source = "pub struct C {}" },
        .{ .build_source = "pub struct B { }" },
        .{ .project_root = "/tmp/proj2" },
        .{ .target_name = "app2" },
        .{ .opts = &.{.{ .key = "zeta", .value = "1" }} },
        .{ .opts = &.{ .{ .key = "zeta", .value = "2" }, .{ .key = "alpha", .value = "2" } } },
        .{ .opts = &.{ .{ .key = "zeta", .value = "12" }, .{ .key = "alpha", .value = "2" } } },
        .{ .opts = &.{ .{ .key = "alpha", .value = "2" }, .{ .key = "zeta", .value = "1" }, .{ .key = "mid", .value = "3" } } },
        .{ .optimize = 2 },
        .{ .arc = true },
        .{ .zap_lib = "/lib/zap" },
        .{ .zig_lib = "/lib/zig2" },
        .{ .arch = "x86_64" },
        .{ .os = "linux" },
    };
    for (deltas, 0..) |delta, i| {
        var variant = base;
        if (delta.build_source) |v| variant.build_source = v;
        if (delta.project_root) |v| variant.project_root = v;
        if (delta.target_name) |v| variant.target_name = v;
        if (delta.opts) |v| variant.build_opts = v;
        if (delta.optimize) |v| variant.overrides.optimize = v;
        if (delta.arc) |v| variant.collect_arc_stats = v;
        if (delta.zap_lib) |v| variant.zap_lib_dir = v;
        if (delta.zig_lib) |v| variant.zig_lib_dir = v;
        if (delta.arch) |v| variant.host_arch = v;
        if (delta.os) |v| variant.host_os = v;
        const key_variant = try hashInvocationIdentity(alloc, variant);
        if (std.mem.eql(u8, &key_base, &key_variant)) {
            std.debug.print("CACHE KEY COLLISION: delta {d} produced the base key\n", .{i});
            return error.TestUnexpectedResult;
        }
    }

    // Framing injectivity: a key/value boundary split can't interleave.
    // [{"ab","c"}] must not collide with [{"a","bc"}] — the length
    // prefixes make the streams distinct.
    var boundary_a = base;
    boundary_a.build_opts = &.{.{ .key = "ab", .value = "c" }};
    var boundary_b = base;
    boundary_b.build_opts = &.{.{ .key = "a", .value = "bc" }};
    const key_a = try hashInvocationIdentity(alloc, boundary_a);
    const key_b = try hashInvocationIdentity(alloc, boundary_b);
    try std.testing.expect(!std.mem.eql(u8, &key_a, &key_b));
}
