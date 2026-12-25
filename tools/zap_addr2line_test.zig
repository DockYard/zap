//! Integration test for the `zap addr2line` subcommand (Phase 2.e).
//!
//! Drives the real `zap` CLI end-to-end (not `zir-test`): it builds a small
//! crashing Zap script across optimize modes, then symbolizes a known
//! function's static address against the produced binary + its split-debug
//! artifact (.dSYM / embedded DWARF) + `.zap-symbols` sidecar, asserting the
//! offline result matches the in-process crash printer's
//! `Struct.local/arity at file.zap:line` rendering.
//!
//! Covers the brief's acceptance matrix:
//!   * ReleaseFast: stripped binary + sibling .dSYM + sidecar -> full Zap
//!     symbol + file:line (the cross-compilation / release post-mortem case).
//!   * Debug: embedded DWARF -> full Zap symbol + file:line.
//!   * Missing sidecar: mangled linker name + file:line (graceful fallback).
//!
//! Also covers that the reports a program prints itself (a crash trace, a leak
//! report, a receive fault) name its functions and types as its source does.
//!
//! `ZAP_BINARY` (set by build.zig) points at the installed `zap`; `ZAP_LIB_DIR`
//! is forced to the repo `lib/` so the script compiles against the fork stdlib.

const std = @import("std");
const builtin = @import("builtin");

const OUTPUT_LIMIT = 16 * 1024 * 1024;

fn getTestIo() std.Io {
    return std.testing.io;
}

fn getenvSlice(name: [*:0]const u8) ?[]const u8 {
    const ptr = std.c.getenv(name) orelse return null;
    return std.mem.span(ptr);
}

fn resolveZapBinary(allocator: std.mem.Allocator) ![:0]u8 {
    const raw: []const u8 = getenvSlice("ZAP_BINARY") orelse "zig-out/bin/zap";
    if (std.fs.path.isAbsolute(raw)) return allocator.dupeZ(u8, raw);
    return std.Io.Dir.cwd().realPathFileAlloc(getTestIo(), raw, allocator);
}

fn resolveRepoStdlibDir(allocator: std.mem.Allocator) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(getTestIo(), "lib", allocator);
}

const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,
    allocator: std.mem.Allocator,

    fn deinit(self: *RunResult) void {
        self.allocator.free(self.stdout);
        self.allocator.free(self.stderr);
    }

    fn combinedContains(self: RunResult, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.stdout, needle) != null or
            std.mem.indexOf(u8, self.stderr, needle) != null;
    }
};

fn run(allocator: std.mem.Allocator, argv: []const []const u8, env: ?*const std.process.Environ.Map) !RunResult {
    const result = try std.process.run(allocator, getTestIo(), .{
        .argv = argv,
        .environ_map = env,
        .stdout_limit = .limited(OUTPUT_LIMIT),
        .stderr_limit = .limited(OUTPUT_LIMIT),
    });
    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 255,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .exit_code = exit_code, .allocator = allocator };
}

/// The environment to run the script at `script_path` in: this repository's
/// standard library, and a script cache of the test's own.
///
/// Publish into a PER-TEST-ISOLATED script cache, not the shared
/// `~/.cache/zap/scripts`. Other test steps (the golden corpus, the Zest
/// corpus, the mod-test harness) `rm -rf ~/.cache/zap/scripts` to defeat a
/// stale cache; running concurrently with this test, such a wipe could
/// delete THIS test's just-published crasher between the publish run and the
/// `nm`/`addr2line` read — turning the second run into a cache MISS (no
/// `[script-cache hit]` marker) and forcing a spurious skip. Pointing
/// `ZAP_SCRIPT_CACHE_DIR` at the script's own (unique `tmpDir`) parent
/// isolates this test's cache so no sibling can wipe it. This is the same
/// isolation `src/zir_integration_tests.zig` already uses. The script path
/// is absolute, so its dirname is the test's unique tmp directory.
fn scriptEnvironment(allocator: std.mem.Allocator, script_path: []const u8, repo_lib: []const u8) !std.process.Environ.Map {
    var env = try std.testing.environ.createMap(allocator);
    errdefer env.deinit();
    _ = env.swapRemove("ZAP_LIB_DIR");
    try env.put("ZAP_LIB_DIR", repo_lib);
    if (std.fs.path.dirname(script_path)) |script_dir| {
        const cache_dir = try std.fs.path.join(allocator, &.{ script_dir, "script-cache" });
        defer allocator.free(cache_dir);
        try env.put("ZAP_SCRIPT_CACHE_DIR", cache_dir);
    }
    return env;
}

/// Run the crasher script under `zap run -Doptimize=<mode>` and return the
/// published artifact path the script-cache prints (`[script-cache hit] <p>`).
/// The first invocation compiles+publishes; the second is a guaranteed cache
/// hit whose stderr names the binary. The binary's sibling `<p>.dSYM` and
/// `<p>.zap-symbols` live in the same directory.
///
/// The crasher is ordinary Zap that every host can build, so a script that
/// does not build (no published binary, no cache-hit marker) is a compiler
/// regression and fails the test with the build's output. It is never a
/// skip: a skip here once hid a link failure of the unhandled-raise terminus
/// for months.
fn buildCrasherAndGetBinary(
    allocator: std.mem.Allocator,
    zap_binary: []const u8,
    script_path: []const u8,
    optimize: []const u8,
    repo_lib: []const u8,
) ![]u8 {
    var env = try scriptEnvironment(allocator, script_path, repo_lib);
    defer env.deinit();

    const opt_flag = try std.fmt.allocPrint(allocator, "-Doptimize={s}", .{optimize});
    defer allocator.free(opt_flag);

    // First run: compile + publish (the script itself aborts non-zero — fine).
    var first = try run(allocator, &.{ zap_binary, "run", opt_flag, script_path }, &env);
    defer first.deinit();

    // Second run: cache hit, stderr names the published binary.
    var second = try run(allocator, &.{ zap_binary, "run", opt_flag, script_path }, &env);
    defer second.deinit();

    const marker = "[script-cache hit] ";
    const published_path: ?[]const u8 = blk: {
        const idx = std.mem.indexOf(u8, second.stderr, marker) orelse break :blk null;
        const after = second.stderr[idx + marker.len ..];
        const end = std.mem.indexOfScalar(u8, after, '\n') orelse after.len;
        const path = std.mem.trim(u8, after[0..end], " \t\r");
        break :blk if (path.len == 0) null else path;
    };
    const path = published_path orelse {
        std.debug.print(
            \\the crasher script did not build under -Doptimize={s}: no `{s}<binary>` line on the second run
            \\first run (exit {d}) stdout:
            \\{s}
            \\first run stderr:
            \\{s}
            \\
        , .{ optimize, marker, first.exit_code, first.stdout, first.stderr });
        return error.CrasherScriptFailedToBuild;
    };
    return try allocator.dupe(u8, path);
}

/// Parse a function's STATIC virtual address from the binary's symbol table
/// via `nm`. Returns a `0x`-prefixed address string, or null only when `nm`
/// cannot be run at all (an exotic host), which the callers turn into a skip.
/// A symbol absent from a binary `nm` did read is a failure, never a skip: it
/// prints `nm`'s `Crasher` lines and returns `error.SymbolAbsent`, so a renamed
/// or re-encoded symbol cannot hide behind "nm unavailable". The mangled name
/// is matched as a suffix (Mach-O prefixes a leading underscore that `nm`
/// prints).
fn staticAddressOf(allocator: std.mem.Allocator, binary: []const u8, mangled: []const u8) !?[]u8 {
    var nm = run(allocator, &.{ "nm", binary }, null) catch |err| switch (err) {
        // `nm` is missing or cannot execute on this host: the callers skip.
        // Anything else (out of memory, output past the limit, a read
        // failure) is a failure of the test, never "nm unavailable".
        error.FileNotFound,
        error.OperationUnsupported,
        error.AccessDenied,
        error.PermissionDenied,
        error.InvalidExe,
        => return null,
        else => return err,
    };
    defer nm.deinit();
    if (nm.exit_code != 0) {
        std.debug.print(
            \\nm failed on the built fixture (exit code {d}):
            \\  binary: {s}
            \\stderr:
            \\{s}
            \\
        , .{ nm.exit_code, binary, nm.stderr });
        return error.NmFailed;
    }

    var lines = std.mem.tokenizeAny(u8, nm.stdout, "\n");
    while (lines.next()) |line| {
        // Format: "<hex addr> <type> <name>"; match the mangled name as the
        // trailing token (tolerating the Mach-O leading underscore).
        if (!std.mem.endsWith(u8, line, mangled)) continue;
        // Ensure it's a whole-token match (preceded by space or underscore).
        const name_start = line.len - mangled.len;
        if (name_start > 0 and line[name_start - 1] != ' ' and line[name_start - 1] != '_') continue;
        var toks = std.mem.tokenizeAny(u8, line, " ");
        const addr_hex = toks.next() orelse continue;
        // A `U`/undefined symbol has no address (the line starts with spaces);
        // require a parseable hex value.
        _ = std.fmt.parseInt(u64, addr_hex, 16) catch continue;
        return try std.fmt.allocPrint(allocator, "0x{s}", .{addr_hex});
    }

    std.debug.print("symbol {s} is absent from {s}; nm lists these Crasher symbols:\n", .{ mangled, binary });
    var crasher_lines = std.mem.tokenizeAny(u8, nm.stdout, "\n");
    while (crasher_lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "Crasher") != null) std.debug.print("  {s}\n", .{line});
    }
    return error.SymbolAbsent;
}

/// Assert helper: a built fixture that fails to symbolize hard-fails. Only a
/// missing `nm` on an exotic host stays a skip; a fixture that does not build
/// already failed in `buildCrasherAndGetBinary`.
fn expectResolves(result: RunResult, must_contain: []const []const u8) !void {
    for (must_contain) |needle| {
        if (!result.combinedContains(needle)) {
            std.debug.print(
                \\output missing expected fragment:
                \\  {s}
                \\exit code: {d}
                \\stdout:
                \\{s}
                \\stderr:
                \\{s}
                \\
            , .{ needle, result.exit_code, result.stdout, result.stderr });
            return error.TestUnexpectedResult;
        }
    }
}

const crasher_source =
    \\pub struct Crasher {
    \\  pub fn deeper() -> Never {
    \\    raise "kaboom from deeper"
    \\  }
    \\
    \\  pub fn blow_up() -> Never {
    \\    Crasher.deeper()
    \\  }
    \\}
    \\
    \\fn main(_args :: [String]) -> u8 {
    \\  Crasher.blow_up()
    \\  0
    \\}
    \\
;

/// The linker symbol of the fixture's `Crasher.blow_up/0`, spelled as
/// `ir.qualifiedFunctionSymbol` packs it: each `_` in the function name
/// doubles, so it cannot be read as a `__` field separator, and `__<arity>`
/// follows. (This tool test cannot import the compiler, so the packed form is
/// written out here.)
const crasher_blow_up_symbol = "Crasher.blow__up__0";

fn writeCrasher(tmp: *std.testing.TmpDir) ![]const u8 {
    try tmp.dir.writeFile(getTestIo(), .{ .sub_path = "crasher.zap", .data = crasher_source });
    return "crasher.zap";
}

test "zap addr2line resolves a stripped ReleaseFast binary from its dSYM + sidecar" {
    const allocator = std.testing.allocator;

    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel_script = try writeCrasher(&tmp);
    const script_path = try tmp.dir.realPathFileAlloc(getTestIo(), rel_script, allocator);
    defer allocator.free(script_path);

    const binary = try buildCrasherAndGetBinary(allocator, zap_binary, script_path, "ReleaseFast", repo_lib);
    defer allocator.free(binary);

    // Resolve `Crasher.blow_up/0`, NOT `Crasher.deeper/0`: in ReleaseFast the
    // optimizer inlines the tiny `raise`-only `deeper/0` leaf into its caller,
    // so `deeper__0` has no symtab entry for `nm` to hand us an address for.
    // `blow_up/0` is the surviving outer frame — exactly the kind of
    // stripped-but-present symbol whose static address `nm` finds and whose
    // Zap name + `file:line` `zap addr2line` recovers from the sibling
    // sidecar + dSYM. A null here means `nm` cannot run (an exotic host),
    // which stays a skip; an absent symbol fails inside `staticAddressOf`.
    const addr = (try staticAddressOf(allocator, binary, crasher_blow_up_symbol)) orelse {
        std.debug.print("skip: nm unavailable (binary={s})\n", .{binary});
        return error.SkipZigTest;
    };
    defer allocator.free(addr);

    var result = try run(allocator, &.{ zap_binary, "addr2line", binary, addr }, null);
    defer result.deinit();

    // Full Zap symbol recovered from the sidecar; file:line from the dSYM.
    try expectResolves(result, &.{ "Crasher.blow_up/0", "crasher.zap:" });
}

test "zap addr2line resolves a Debug binary from embedded DWARF" {
    const allocator = std.testing.allocator;

    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel_script = try writeCrasher(&tmp);
    const script_path = try tmp.dir.realPathFileAlloc(getTestIo(), rel_script, allocator);
    defer allocator.free(script_path);

    const binary = try buildCrasherAndGetBinary(allocator, zap_binary, script_path, "Debug", repo_lib);
    defer allocator.free(binary);

    const addr = (try staticAddressOf(allocator, binary, crasher_blow_up_symbol)) orelse {
        std.debug.print("skip: nm unavailable (binary={s})\n", .{binary});
        return error.SkipZigTest;
    };
    defer allocator.free(addr);

    var result = try run(allocator, &.{ zap_binary, "addr2line", binary, addr }, null);
    defer result.deinit();

    try expectResolves(result, &.{ "Crasher.blow_up/0", "crasher.zap:" });
}

test "zap addr2line falls back to mangled names when the sidecar is absent" {
    const allocator = std.testing.allocator;

    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rel_script = try writeCrasher(&tmp);
    const script_path = try tmp.dir.realPathFileAlloc(getTestIo(), rel_script, allocator);
    defer allocator.free(script_path);

    const published = try buildCrasherAndGetBinary(allocator, zap_binary, script_path, "Debug", repo_lib);
    defer allocator.free(published);

    const addr = (try staticAddressOf(allocator, published, "Crasher.deeper__0")) orelse {
        std.debug.print("skip: nm unavailable (binary={s})\n", .{published});
        return error.SkipZigTest;
    };
    defer allocator.free(addr);

    // Copy ONLY the binary (no sibling .zap-symbols) into the tmp dir so the
    // resolver finds DWARF but no sidecar.
    const tmp_root = try tmp.dir.realPathFileAlloc(getTestIo(), ".", allocator);
    defer allocator.free(tmp_root);
    const copied = try std.fs.path.join(allocator, &.{ tmp_root, "no_sidecar_bin" });
    defer allocator.free(copied);
    switch (try std.Io.Dir.cwd().copyFile(published, std.Io.Dir.cwd(), copied, getTestIo(), .{})) {
        .value => {},
        // A failed cleanup still owns the temporary; surface it rather than
        // dropping it and leaving the fixture directory in an unknown state.
        .abort_failed => return error.AtomicCopyCleanupFailed,
    }

    var result = try run(allocator, &.{ zap_binary, "addr2line", copied, addr }, null);
    defer result.deinit();

    // No sidecar -> the note fires and the mangled linker name is reported
    // (underscore-stripped) instead of the Zap name. The source location
    // depends on where the host's object format keeps the DWARF. A Mach-O
    // binary leaves it in its OSO `.o` files and the sibling `.dSYM`, and the
    // bare copy carries neither, so the location degrades to the `??:0`
    // marker — the documented no-DWARF fallback. (The dSYM-backed file:line
    // path is covered by the ReleaseFast and Debug tests above, which keep the
    // sibling artifacts in place.) An ELF binary holds it, so the copy still
    // knows its file and line.
    const source_location = if (builtin.object_format == .macho) "??:0" else "crasher.zap:";
    try expectResolves(result, &.{ "reporting mangled linker names", "Crasher.deeper__0", source_location });
}

const specialization_source =
    \\pub struct Mapper {
    \\  pub fn refuse_first(_first :: member, _second :: member) -> Never {
    \\    raise "kaboom from refuse_first"
    \\  }
    \\}
    \\
    \\pub struct UseSite {
    \\  pub fn run() -> Never {
    \\    Mapper.refuse_first(1, 2)
    \\  }
    \\}
    \\
    \\fn main(_args :: [String]) -> u8 {
    \\  UseSite.run()
    \\  0
    \\}
    \\
;

test "a crash trace and zap addr2line name the struct that declares a generic function, not its caller's" {
    // The specialization of `Mapper.refuse_first` for `i64` is emitted in
    // `UseSite`, its only caller, which declares no such function.
    const allocator = std.testing.allocator;

    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getTestIo(), .{ .sub_path = "specialization.zap", .data = specialization_source });
    const script_path = try tmp.dir.realPathFileAlloc(getTestIo(), "specialization.zap", allocator);
    defer allocator.free(script_path);

    const binary = try buildCrasherAndGetBinary(allocator, zap_binary, script_path, "Debug", repo_lib);
    defer allocator.free(binary);

    var crash = try run(allocator, &.{binary}, null);
    defer crash.deinit();
    try expectResolves(crash, &.{ "Mapper.refuse_first/2 at ", "UseSite.run/0 at " });

    const addr = (try staticAddressOf(allocator, binary, "UseSite.Mapper_colonrefuse__first(i64)__2")) orelse {
        std.debug.print("skip: nm unavailable (binary={s})\n", .{binary});
        return error.SkipZigTest;
    };
    defer allocator.free(addr);
    var result = try run(allocator, &.{ zap_binary, "addr2line", binary, addr }, null);
    defer result.deinit();
    try expectResolves(result, &.{ "Mapper.refuse_first/2", "specialization.zap:" });
}

/// The program ends while `main` still holds each error, so nothing has released
/// what they keep as their cause.
const held_types_source =
    \\pub error Net_Inner {}
    \\
    \\pub error Net.Inner {}
    \\
    \\pub error Net.Error_Case {}
    \\
    \\pub error Disk.Error_Case {}
    \\
    \\pub error Outer {}
    \\
    \\fn main(_args :: [String]) -> u8 {
    \\  first = %Outer{cause: Option.Some(%Net_Inner{})}
    \\  second = %Outer{cause: Option.Some(%Net.Inner{})}
    \\  third = %Outer{cause: Option.Some(%Net.Error_Case{})}
    \\  fourth = %Outer{cause: Option.Some(%Disk.Error_Case{})}
    \\  if System.arg_count() == 0 { :zig.Kernel.halt("main holds four errors") }
    \\  IO.puts(first.message <> second.message <> third.message <> fourth.message)
    \\  0
    \\}
    \\
;

const mistyped_receive_source =
    \\pub struct Room.Message_Kind {
    \\  text :: String
    \\}
    \\
    \\fn main(_args :: [String]) -> u8 {
    \\  _sent = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 7)
    \\  text = receive Room.Message_Kind {
    \\    kind -> kind.text
    \\  }
    \\  IO.puts(text)
    \\  0
    \\}
    \\
;

test "a leak report and a receive fault name a type as the source does" {
    // A type's native name doubles its underscores (`Net.Error__Case`). The
    // reports showed that, without the parts before the last `.`, so the two
    // `Error_Case` types below were counted as one.
    const allocator = std.testing.allocator;

    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);

    const Case = struct {
        file_name: []const u8,
        source: []const u8,
        flags: []const []const u8,
        report: []const []const u8,
    };
    const cases = [_]Case{
        .{
            .file_name = "held_types.zap",
            .source = held_types_source,
            .flags = &.{ "-Dmemory=Memory.Tracking", "-Druntime-concurrency=off" },
            .report = &.{ "1 x `%Net_Inner{}`", "1 x `%Net.Inner{}`", "1 x `%Net.Error_Case{}`", "1 x `%Disk.Error_Case{}`" },
        },
        .{
            .file_name = "mistyped_receive.zap",
            .source = mistyped_receive_source,
            .flags = &.{},
            .report = &.{"do not decode as `Room.Message_Kind`"},
        },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(getTestIo(), .{ .sub_path = case.file_name, .data = case.source });
        const script_path = try tmp.dir.realPathFileAlloc(getTestIo(), case.file_name, allocator);
        defer allocator.free(script_path);
        var env = try scriptEnvironment(allocator, script_path, repo_lib);
        defer env.deinit();

        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ zap_binary, "run" }, case.flags, &.{script_path} });
        defer allocator.free(argv);
        var result = try run(allocator, argv, &env);
        defer result.deinit();
        try expectResolves(result, case.report);
    }
}
