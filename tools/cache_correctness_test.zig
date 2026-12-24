const std = @import("std");
const zap_symbol_table = @import("zap_symbol_table");

const OUTPUT_LIMIT = 8 * 1024 * 1024;

const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,
    allocator: std.mem.Allocator,

    fn deinit(self: *RunResult) void {
        self.allocator.free(self.stdout);
        self.allocator.free(self.stderr);
        self.* = .{
            .stdout = &.{},
            .stderr = &.{},
            .exit_code = 0,
            .allocator = self.allocator,
        };
    }
};

fn getenvSlice(name: [*:0]const u8) ?[]const u8 {
    const ptr = std.c.getenv(name) orelse return null;
    return std.mem.span(ptr);
}

fn getTestIo() std.Io {
    return std.testing.io;
}

fn resolveZapBinary(allocator: std.mem.Allocator) ![:0]u8 {
    const zap_binary_raw: []const u8 = getenvSlice("ZAP_BINARY") orelse "zig-out/bin/zap";
    if (std.fs.path.isAbsolute(zap_binary_raw)) {
        return try allocator.dupeZ(u8, zap_binary_raw);
    }
    return std.Io.Dir.cwd().realPathFileAlloc(getTestIo(), zap_binary_raw, allocator);
}

fn resolveRepoStdlibDir(allocator: std.mem.Allocator) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(getTestIo(), "lib", allocator);
}

fn writeProject(tmp_dir: *std.testing.TmpDir) !void {
    try tmp_dir.dir.createDirPath(getTestIo(), "lib");
    try tmp_dir.dir.createDirPath(getTestIo(), "test");

    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "build.zap",
        .data =
        \\pub struct CacheBug.Builder {
        \\  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
        \\    case env.target {
        \\      :test ->
        \\        %Zap.Manifest{
        \\          name: "cache_bug_test",
        \\          version: "0.1.0",
        \\          kind: :bin,
        \\          root: &TestRunner.main/1,
        \\          paths: ["lib/**/*.zap", "test/**/*_test.zap", "test/test_runner.zap"]
        \\        }
        \\      _ ->
        \\        panic("Unknown target")
        \\    }
        \\  }
        \\}
        \\
        ,
    });

    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "test/test_runner.zap",
        .data =
        \\@compile_after_glob = "test/**/*_test.zap"
        \\
        \\pub struct TestRunner {
        \\  use Zest.Runner, pattern: "test/**/*_test.zap"
        \\}
        \\
        ,
    });

    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "test/bool_dep_test.zap",
        .data =
        \\pub struct BoolDepTest {
        \\  use Zest.Case
        \\
        \\  test("negate flips true") {
        \\    reject(BoolDep.negate(true))
        \\  }
        \\
        \\  test("negate flips false") {
        \\    assert(BoolDep.negate(false))
        \\  }
        \\}
        \\
        ,
    });
}

fn writeBoolDep(tmp_dir: *std.testing.TmpDir, comptime broken: bool) !void {
    const source = if (broken)
        \\pub struct BoolDep {
        \\  pub fn negate(true) -> Bool {
        \\    true
        \\  }
        \\
        \\  pub fn negate(false) -> Bool {
        \\    false
        \\  }
        \\}
        \\
    else
        \\pub struct BoolDep {
        \\  pub fn negate(true) -> Bool {
        \\    false
        \\  }
        \\
        \\  pub fn negate(false) -> Bool {
        \\    true
        \\  }
        \\}
        \\
    ;
    try tmp_dir.dir.writeFile(getTestIo(), .{ .sub_path = "lib/bool_dep.zap", .data = source });
}

fn runZapTest(
    allocator: std.mem.Allocator,
    zap_binary: []const u8,
    project_root: []const u8,
    repo_lib: []const u8,
) !RunResult {
    return runInProject(allocator, &.{ zap_binary, "test", "--seed", "123" }, project_root, repo_lib);
}

/// Run `argv` in `project_root` with the repository's stdlib as `ZAP_LIB_DIR`.
fn runInProject(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    project_root: []const u8,
    repo_lib: []const u8,
) !RunResult {
    var env_map = try std.testing.environ.createMap(allocator);
    defer env_map.deinit();
    _ = env_map.swapRemove("ZAP_LIB_DIR");
    try env_map.put("ZAP_LIB_DIR", repo_lib);

    const result = try std.process.run(allocator, getTestIo(), .{
        .argv = argv,
        .cwd = .{ .path = project_root },
        .environ_map = &env_map,
        .stdout_limit = .limited(OUTPUT_LIMIT),
        .stderr_limit = .limited(OUTPUT_LIMIT),
    });

    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 255,
    };
    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .exit_code = exit_code,
        .allocator = allocator,
    };
}

fn shutdownManifestDaemons(
    allocator: std.mem.Allocator,
    zap_binary: []const u8,
    project_root: []const u8,
) void {
    const result = std.process.run(allocator, getTestIo(), .{
        .argv = &.{ zap_binary, "__manifest-incremental-daemon-shutdown-all" },
        .cwd = .{ .path = project_root },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| {
        std.debug.print("warning: could not shut down manifest daemon: {s}\n", .{@errorName(err)});
        return;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const exited_successfully = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!exited_successfully) {
        std.debug.print(
            \\warning: manifest daemon shutdown command failed
            \\stdout:
            \\{s}
            \\stderr:
            \\{s}
            \\
        , .{ result.stdout, result.stderr });
    }
}

fn outputContains(result: RunResult, needle: []const u8) bool {
    return std.mem.indexOf(u8, result.stdout, needle) != null or
        std.mem.indexOf(u8, result.stderr, needle) != null;
}

fn expectOutputContains(result: RunResult, needle: []const u8) !void {
    if (outputContains(result, needle)) return;
    std.debug.print(
        \\expected zap test output to contain:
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

fn expectExitCode(result: RunResult, expected_exit_code: u8) !void {
    if (result.exit_code == expected_exit_code) return;
    std.debug.print(
        \\expected zap test exit code {d}, got {d}
        \\stdout:
        \\{s}
        \\stderr:
        \\{s}
        \\
    , .{ expected_exit_code, result.exit_code, result.stdout, result.stderr });
    return error.TestUnexpectedResult;
}

fn expectNonZeroExit(result: RunResult) !void {
    if (result.exit_code != 0) return;
    std.debug.print(
        \\expected zap test to fail, but it exited 0
        \\stdout:
        \\{s}
        \\stderr:
        \\{s}
        \\
    , .{ result.stdout, result.stderr });
    return error.TestUnexpectedResult;
}

fn expectPassed(result: RunResult) !void {
    try expectExitCode(result, 0);
}

fn expectBoolDepFailures(result: RunResult) !void {
    try expectNonZeroExit(result);
    try expectOutputContains(result, "BoolDepTest");
    try expectOutputContains(result, "negate flips true");
    try expectOutputContains(result, "negate flips false");
}

test "manifest cache invalidates dependency edits consistently with clean test builds" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeProject(&tmp_dir);
    try writeBoolDep(&tmp_dir, false);

    const project_root = try tmp_dir.dir.realPathFileAlloc(getTestIo(), ".", allocator);
    defer allocator.free(project_root);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);
    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    defer shutdownManifestDaemons(allocator, zap_binary, project_root);

    var clean_pass = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer clean_pass.deinit();
    try expectPassed(clean_pass);

    try writeBoolDep(&tmp_dir, true);

    var incremental_fail = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer incremental_fail.deinit();
    try expectBoolDepFailures(incremental_fail);

    // The daemon is found through `.zap-cache`; stop it before deleting
    // the cache, so the clean build below starts with a new one.
    shutdownManifestDaemons(allocator, zap_binary, project_root);
    try tmp_dir.dir.deleteTree(getTestIo(), ".zap-cache");

    var clean_fail = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer clean_fail.deinit();
    try expectBoolDepFailures(clean_fail);

    try writeBoolDep(&tmp_dir, false);

    var incremental_pass = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer incremental_pass.deinit();
    try expectPassed(incremental_pass);
}

fn writeModuleIdentityProject(tmp_dir: *std.testing.TmpDir) !void {
    try writeProject(tmp_dir);
    try tmp_dir.dir.deleteFile(getTestIo(), "test/bool_dep_test.zap");
    try tmp_dir.dir.createDirPath(getTestIo(), "lib/cache_bug");

    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "test/dotted_dep_test.zap",
        .data =
        \\pub struct DottedDepTest {
        \\  use Zest.Case
        \\
        \\  test("flag negates true") {
        \\    reject(CacheBug.Flag.negate(true))
        \\  }
        \\
        \\  test("flag negates false") {
        \\    assert(CacheBug.Flag.negate(false))
        \\  }
        \\
        \\  test("box reads its value") {
        \\    assert(CacheBug.Box.get(CacheBug.Box.make(41)) == 41)
        \\  }
        \\}
        \\
        ,
    });
}

const FlagSource = enum { correct, broken, correct_with_added_function };

fn writeFlag(tmp_dir: *std.testing.TmpDir, comptime source: FlagSource) !void {
    const text = switch (source) {
        .correct =>
        \\pub struct CacheBug.Flag {
        \\  pub fn negate(true) -> Bool {
        \\    false
        \\  }
        \\
        \\  pub fn negate(false) -> Bool {
        \\    true
        \\  }
        \\}
        \\
        ,
        .broken =>
        \\pub struct CacheBug.Flag {
        \\  pub fn negate(true) -> Bool {
        \\    true
        \\  }
        \\
        \\  pub fn negate(false) -> Bool {
        \\    false
        \\  }
        \\}
        \\
        ,
        .correct_with_added_function =>
        \\pub struct CacheBug.Flag {
        \\  pub fn negate(true) -> Bool {
        \\    false
        \\  }
        \\
        \\  pub fn negate(false) -> Bool {
        \\    true
        \\  }
        \\
        \\  pub fn identity(value :: Bool) -> Bool {
        \\    value
        \\  }
        \\}
        \\
        ,
    };
    try tmp_dir.dir.writeFile(getTestIo(), .{ .sub_path = "lib/cache_bug/flag.zap", .data = text });
}

fn writeNote(tmp_dir: *std.testing.TmpDir, comptime revision: []const u8) !void {
    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "lib/cache_bug/note.zap",
        .data =
        \\pub struct CacheBug.Note {
        \\  @doc = """
        \\    A struct nothing calls (
        ++ revision ++
        \\).
        \\    """
        \\
        \\  pub fn label() -> i64 {
        \\    7
        \\  }
        \\}
        \\
        ,
    });
}

const BoxSource = enum { value_only, value_off_by_one, value_and_bonus };

fn writeBox(tmp_dir: *std.testing.TmpDir, comptime source: BoxSource) !void {
    const text = switch (source) {
        .value_only =>
        \\pub struct CacheBug.Box {
        \\  value :: i64
        \\
        \\  pub fn make(value :: i64) -> CacheBug.Box {
        \\    %CacheBug.Box{value: value}
        \\  }
        \\
        \\  pub fn get(box :: CacheBug.Box) -> i64 {
        \\    box.value
        \\  }
        \\}
        \\
        ,
        .value_off_by_one =>
        \\pub struct CacheBug.Box {
        \\  value :: i64
        \\
        \\  pub fn make(value :: i64) -> CacheBug.Box {
        \\    %CacheBug.Box{value: value}
        \\  }
        \\
        \\  pub fn get(box :: CacheBug.Box) -> i64 {
        \\    box.value + 1
        \\  }
        \\}
        \\
        ,
        .value_and_bonus =>
        \\pub struct CacheBug.Box {
        \\  value :: i64
        \\  bonus :: i64
        \\
        \\  pub fn make(value :: i64) -> CacheBug.Box {
        \\    %CacheBug.Box{value: value, bonus: 1}
        \\  }
        \\
        \\  pub fn get(box :: CacheBug.Box) -> i64 {
        \\    box.value + box.bonus
        \\  }
        \\}
        \\
        ,
    };
    try tmp_dir.dir.writeFile(getTestIo(), .{ .sub_path = "lib/cache_bug/box.zap", .data = text });
}

fn expectFlagFailures(result: RunResult) !void {
    try expectNonZeroExit(result);
    try expectOutputContains(result, "3 tests, 2 failures");
    try expectOutputContains(result, "flag negates true");
    try expectOutputContains(result, "flag negates false");
}

fn expectBoxFailureOnly(result: RunResult) !void {
    try expectNonZeroExit(result);
    try expectOutputContains(result, "3 tests, 1 failures");
    try expectOutputContains(result, "box reads its value");
}

// Every step below is a rebuild by the same manifest daemon, so each one
// goes through the persistent Zig context: a dotted struct's module is
// named by its dotted struct name, and a structural edit (a function
// added, a struct's fields changed) emits the whole program into a fresh
// context.
test "manifest daemon rebuilds of dotted structs and structural edits match clean builds" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeModuleIdentityProject(&tmp_dir);
    try writeFlag(&tmp_dir, .correct);
    try writeNote(&tmp_dir, "first");
    try writeBox(&tmp_dir, .value_only);

    const project_root = try tmp_dir.dir.realPathFileAlloc(getTestIo(), ".", allocator);
    defer allocator.free(project_root);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);
    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    defer shutdownManifestDaemons(allocator, zap_binary, project_root);

    var clean_pass = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer clean_pass.deinit();
    try expectPassed(clean_pass);

    // A struct nothing calls still emits its own module; editing it
    // re-emits that module and nothing else.
    try writeNote(&tmp_dir, "second");
    var unused_struct_edit = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer unused_struct_edit.deinit();
    try expectPassed(unused_struct_edit);

    try writeFlag(&tmp_dir, .broken);
    var dotted_body_edit = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer dotted_body_edit.deinit();
    try expectFlagFailures(dotted_body_edit);

    try writeFlag(&tmp_dir, .correct_with_added_function);
    var added_function = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer added_function.deinit();
    try expectPassed(added_function);

    // A body edit in a dotted struct with fields re-emits the one module
    // holding both its type and its functions (`CacheBug.Box`, the module
    // name `ast.nativeModuleName` gives every module kind).
    try writeBox(&tmp_dir, .value_off_by_one);
    var dotted_typed_body_edit = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer dotted_typed_body_edit.deinit();
    try expectBoxFailureOnly(dotted_typed_body_edit);

    try writeBox(&tmp_dir, .value_and_bonus);
    var changed_fields = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer changed_fields.deinit();
    try expectBoxFailureOnly(changed_fields);

    // The daemon is found through `.zap-cache`; stop it before deleting
    // the cache so the clean build below does not orphan it.
    shutdownManifestDaemons(allocator, zap_binary, project_root);
    try tmp_dir.dir.deleteTree(getTestIo(), ".zap-cache");
    var clean_changed_fields = try runZapTest(allocator, zap_binary, project_root, repo_lib);
    defer clean_changed_fields.deinit();
    try expectBoxFailureOnly(clean_changed_fields);
}

fn writeEntryOnlyProject(tmp_dir: *std.testing.TmpDir) !void {
    try tmp_dir.dir.createDirPath(getTestIo(), "lib");

    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "build.zap",
        .data =
        \\pub struct Probe.Builder {
        \\  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
        \\    case env.target {
        \\      :probe ->
        \\        %Zap.Manifest{
        \\          name: "probe",
        \\          version: "0.1.0",
        \\          kind: :bin,
        \\          root: &Probe.main/1,
        \\          paths: ["lib/**/*.zap"]
        \\        }
        \\      _ ->
        \\        panic("Unknown target")
        \\    }
        \\  }
        \\}
        \\
        ,
    });

    // `main` is the only function of its struct.
    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "lib/probe.zap",
        .data =
        \\pub struct Probe {
        \\  pub fn main(_args :: [String]) -> u8 {
        \\    IO.puts(Integer.to_string(Crate.get(41)))
        \\    0
        \\  }
        \\}
        \\
        ,
    });
}

fn writeCrate(tmp_dir: *std.testing.TmpDir, comptime offset: []const u8) !void {
    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "lib/crate.zap",
        .data = "pub struct Crate {\n" ++
            "  pub fn get(value :: i64) -> i64 {\n" ++
            "    value + " ++ offset ++ "\n" ++
            "  }\n" ++
            "}\n",
    });
}

/// Build the `probe` target and run the binary it installs.
fn buildAndRunProbe(
    allocator: std.mem.Allocator,
    zap_binary: []const u8,
    project_root: []const u8,
    repo_lib: []const u8,
    expected_output: []const u8,
) !void {
    var build = try runInProject(allocator, &.{ zap_binary, "build", "probe" }, project_root, repo_lib);
    defer build.deinit();
    try expectExitCode(build, 0);

    const probe_binary = try std.fs.path.join(allocator, &.{ project_root, "zap-out", "bin", "probe" });
    defer allocator.free(probe_binary);
    var run = try runInProject(allocator, &.{probe_binary}, project_root, repo_lib);
    defer run.deinit();
    try expectExitCode(run, 0);
    if (std.mem.eql(u8, run.stdout, expected_output)) return;
    std.debug.print(
        \\expected the probe binary to print {s}, got:
        \\{s}
        \\build stderr:
        \\{s}
        \\
    , .{ expected_output, run.stdout, build.stderr });
    return error.TestUnexpectedResult;
}

// The edit reaches `Probe.main` (the program entry, emitted into the root
// module) and `Crate.get`, but no other function of `Probe`: the daemon's
// selected update re-emits the root and `Crate`. Reverting the edit must
// then publish the reverted program, not the binary of the edit.
test "manifest daemon rebuilds an edit that reaches only the entry function of its struct" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeEntryOnlyProject(&tmp_dir);
    try writeCrate(&tmp_dir, "1");

    const project_root = try tmp_dir.dir.realPathFileAlloc(getTestIo(), ".", allocator);
    defer allocator.free(project_root);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);
    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    defer shutdownManifestDaemons(allocator, zap_binary, project_root);

    try buildAndRunProbe(allocator, zap_binary, project_root, repo_lib, "42\n");

    try writeCrate(&tmp_dir, "2");
    try buildAndRunProbe(allocator, zap_binary, project_root, repo_lib, "43\n");

    try writeCrate(&tmp_dir, "1");
    try buildAndRunProbe(allocator, zap_binary, project_root, repo_lib, "42\n");
}

/// `Probe` with a function beside `main` that `main` does not call.
fn writeProbeWithSpare(tmp_dir: *std.testing.TmpDir, comptime spare_result: []const u8) !void {
    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "lib/probe.zap",
        .data =
        \\pub struct Probe {
        \\  pub fn main(_args :: [String]) -> u8 {
        \\    IO.puts(Named.name(%Shelf.Wide_Label{text: "shelf"}))
        \\    0
        \\  }
        \\
        \\  pub fn spare() -> i64 {
        \\
        ++ "    " ++ spare_result ++ "\n" ++
            \\  }
            \\}
            \\
        ,
    });
}

/// Beside `Shelf`, a struct with a function whose own name holds an
/// underscore, `Shelf.Wide_Label`.
fn writeShelf(tmp_dir: *std.testing.TmpDir, comptime label_suffix: []const u8) !void {
    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "lib/named.zap",
        .data =
        \\pub protocol Named {
        \\  fn name(named) -> String
        \\}
        \\
        ,
    });
    try tmp_dir.dir.writeFile(getTestIo(), .{
        .sub_path = "lib/shelf.zap",
        .data =
        \\pub struct Shelf {
        \\  pub fn height() -> i64 {
        \\    3
        \\  }
        \\}
        \\
        \\pub struct Shelf.Wide_Label {
        \\  text :: String
        \\}
        \\
        \\pub impl Named for Shelf.Wide_Label {
        \\  pub fn name(label :: Shelf.Wide_Label) -> String {
        \\
        ++ "    label.text <> \"" ++ label_suffix ++ "\"\n" ++
            \\  }
            \\}
            \\
        ,
    });
}

/// Asserts that the symbol table installed with the `probe` binary names
/// `mangled` as `zap_struct`.`zap_local`.
fn expectProbeSymbol(
    allocator: std.mem.Allocator,
    tmp_dir: *std.testing.TmpDir,
    mangled: []const u8,
    zap_struct: []const u8,
    zap_local: []const u8,
) !void {
    const symbol_table = try tmp_dir.dir.readFileAlloc(getTestIo(), "zap-out/bin/probe.zap-symbols", allocator, .limited(OUTPUT_LIMIT));
    defer allocator.free(symbol_table);
    const reader = try zap_symbol_table.Reader.init(symbol_table);
    const row = reader.findByMangled(mangled) orelse {
        std.debug.print("the installed symbol table has no entry for {s}\n", .{mangled});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqualStrings(zap_struct, row.zap_struct orelse "");
    try std.testing.expectEqualStrings(zap_local, row.zap_local);
}

// A selected update records the symbols of the modules it re-emits and takes
// the others from the symbol table of the build before it. The first edit
// re-emits `Probe` without the root module, which emits `Probe.main`; the
// second re-emits `Shelf.Wide_Label`, whose module is `Shelf.Wide__Label`.
test "manifest daemon rebuilds keep the symbols of the functions they do not re-emit" {
    const allocator = std.testing.allocator;

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try writeEntryOnlyProject(&tmp_dir);
    try writeProbeWithSpare(&tmp_dir, "1");
    try writeShelf(&tmp_dir, "-a");

    const project_root = try tmp_dir.dir.realPathFileAlloc(getTestIo(), ".", allocator);
    defer allocator.free(project_root);
    const repo_lib = try resolveRepoStdlibDir(allocator);
    defer allocator.free(repo_lib);
    const zap_binary = try resolveZapBinary(allocator);
    defer allocator.free(zap_binary);
    defer shutdownManifestDaemons(allocator, zap_binary, project_root);

    try buildAndRunProbe(allocator, zap_binary, project_root, repo_lib, "shelf-a\n");
    try expectProbeSymbol(allocator, &tmp_dir, "zap_root_process_main", "Probe", "main");

    try writeProbeWithSpare(&tmp_dir, "2");
    try buildAndRunProbe(allocator, zap_binary, project_root, repo_lib, "shelf-a\n");
    try expectProbeSymbol(allocator, &tmp_dir, "Probe.spare__0", "Probe", "spare");
    try expectProbeSymbol(allocator, &tmp_dir, "zap_root_process_main", "Probe", "main");

    try writeShelf(&tmp_dir, "-b");
    try buildAndRunProbe(allocator, zap_binary, project_root, repo_lib, "shelf-b\n");
    try expectProbeSymbol(allocator, &tmp_dir, "Shelf.Wide__Label.name__1", "Shelf.Wide_Label", "name");
    try expectProbeSymbol(allocator, &tmp_dir, "zap_root_process_main", "Probe", "main");
}
