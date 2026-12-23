const std = @import("std");
const builtin = @import("builtin");
const concurrency_driver = @import("src/concurrency_driver.zig");

// Pre-built dependency version — update when releasing new zap-deps
const zap_deps_version = "v0.16.0-zap.1";
const zap_deps_base_url = "https://github.com/DockYard/zig/releases/download/" ++ zap_deps_version;
const host_triple = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.abi);
const default_deps_dir_relative = "zap-deps/" ++ host_triple;
const default_zig_fork_root_relative = "../zig";
const default_zig_bootstrap_llvm_lib_path_relative = "../zig-bootstrap/out/host/lib";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // -----------------------------------------------------------------------
    // Map workload instrumentation flag
    //
    // When set true, the runtime compiles in HAMT Map(K,V) instrumentation
    // hooks: per-instance lifetime records, lineage tracking, and a JSON
    // exit handler that emits aggregate workload statistics. When false
    // (the default), every hook is comptime-eliminated and the runtime is
    // bit-identical to the unflagged build. See
    // `docs/map-workload-instrumentation-plan.md`.
    // -----------------------------------------------------------------------
    const instrument_map = b.option(
        bool,
        "instrument-map",
        "Compile in Map(K,V) workload instrumentation (default false)",
    ) orelse false;

    const build_options = b.addOptions();
    build_options.addOption(bool, "instrument_map", instrument_map);

    // ----------------------------------------------------------------
    // `zap_active_manager` stub for the host test build
    //
    // `runtime.zig` declares `const active_manager = @import("zap_active_manager");`
    // at top level so every Zap user binary resolves the active
    // manager's Zig source as a sibling module. The host `zig build
    // test` flow loads `runtime.zig` as part of the `zap` Zig module
    // (no user-binary build pipeline involved), so it needs the same
    // import to resolve cleanly here — Zig 0.16 does NOT elide
    // top-level `@import` decls during semantic analysis even when
    // the bound name is unused.
    //
    // The host test build keeps the runtime's source-level
    // `active_manager_source_available == false` marker, so runtime hot
    // paths bind the test-only ARC fallback state and do not call into
    // this import. Production user binaries instead register the selected
    // adapter's package `src/.../manager.zig` backend through
    // `zir_compilation_add_struct`;
    // see `src/zir_backend.zig:createContext`.
    // ----------------------------------------------------------------

    // Library import unit — no native deps needed
    const mod = b.addModule("zap", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });
    mod.addOptions("build_options", build_options);
    mod.addAnonymousImport("zap_active_manager", .{
        .root_source_file = b.path("src/zap_active_manager_stub.zig"),
    });
    // Phase S0: `runtime.zig`'s `Socket` namespace imports the socket domain
    // and I/O seam by name (they are registered as sibling struct-source
    // modules of `zap_runtime` for user binaries — `src/zir_backend.zig`).
    // The host `zig build test` flow compiles `runtime.zig` as part of the
    // `zap` module, so provide the same modules here from the real files.
    mod.addAnonymousImport("zap_socket_table", .{
        .root_source_file = b.path("src/runtime/concurrency/socket_table.zig"),
    });
    mod.addAnonymousImport("zap_socket_io", .{
        .root_source_file = b.path("src/runtime/concurrency/socket_io.zig"),
    });
    // P0-11: `runtime.zig`'s atom section imports the ONE authoritative
    // atom interner by name (registered as a sibling struct-source module
    // of `zap_runtime` for user binaries — `src/zir_backend.zig`). The
    // host `zig build test` flow compiles `runtime.zig` as part of the
    // `zap` module, so provide the same module here from the real file.
    mod.addAnonymousImport("zap_atom_interner", .{
        .root_source_file = b.path("src/runtime/atom_interner.zig"),
    });
    // P0-07: runtime and CTFE share one strict UTF-8 decoder authority.
    // Register the same named module the generated runtime receives from the
    // trusted-module staging path in `src/zir_backend.zig`.
    mod.addAnonymousImport("zap_binary_utf8", .{
        .root_source_file = b.path("src/runtime/binary_utf8.zig"),
    });
    // -----------------------------------------------------------------------
    // Setup step: download pre-built deps
    // -----------------------------------------------------------------------
    const setup_step = b.step("setup", "Download pre-built LLVM dependencies for " ++ host_triple);
    const setup_cmd = b.addSystemCommand(&.{
        "sh", "-c",
        "set -e && " ++
            "echo 'Downloading zap-deps for " ++ host_triple ++ "...' && " ++
            "curl -L -o zap-deps-" ++ host_triple ++ ".tar.xz " ++
            zap_deps_base_url ++ "/zap-deps-" ++ host_triple ++ ".tar.xz && " ++
            "mkdir -p zap-deps && " ++
            "tar xJf zap-deps-" ++ host_triple ++ ".tar.xz -C zap-deps && " ++
            "rm zap-deps-" ++ host_triple ++ ".tar.xz && " ++
            "echo 'Done! Build the sibling Zig fork, then run: zig build'",
    });
    setup_step.dependOn(&setup_cmd.step);

    // -----------------------------------------------------------------------
    // Test steps (no native deps needed)
    // -----------------------------------------------------------------------
    // Optional name substring filter for the primary module test binary,
    // forwarded to Zig's test runner. Pass `-Dtest-filter=<substring>` to
    // run only matching tests (e.g. iterating on one feature) without
    // recompiling the whole suite every run. Absent (the default), every
    // test runs.
    const test_filter = b.option([]const u8, "test-filter", "Run only tests whose name contains this substring");
    const test_step = b.step("test", "Run tests");

    const boundary_guard_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/boundary_guard_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_boundary_guard_tests = b.addRunArtifact(boundary_guard_tests);
    test_step.dependOn(&run_boundary_guard_tests.step);

    // P0-08 reintroduction guard + zero-callers gate (security remediation
    // Wave 1): the synthetic-source text boundary is deleted outright —
    // this meta-test scans `src/` for the reparsed-source C-ABI entry, the
    // text renderers, and the synthetic-source debug dump, and fails the
    // build if any reappears.
    const synthetic_source_guard_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/synthetic_source_guard_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_synthetic_source_guard_tests = b.addRunArtifact(synthetic_source_guard_tests);
    test_step.dependOn(&run_synthetic_source_guard_tests.step);

    // Test-aggregation regression guard. `src/root.zig`'s `test {}` block is
    // the ONLY thing that pulls a `src/*.zig` module's `test {}` blocks into
    // `zig build test` (a top-level `pub const x = @import(...)` does not). A
    // test-bearing module left out of that block is silently dead. This meta-
    // test walks `src/`, finds every module with `test {}` blocks, and fails
    // the build if one is neither aggregated in root.zig's block nor on the
    // DELIBERATE EXCLUSIONS allow-list declared in that block's comment — so
    // the aggregation can never silently develop a hole again.
    const test_aggregation_guard_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/test_aggregation_guard_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_aggregation_guard_tests = b.addRunArtifact(test_aggregation_guard_tests);
    test_step.dependOn(&run_test_aggregation_guard_tests.step);

    // P0-11 single-authority guard (spec test T12): the builtin atom
    // prefix has exactly ONE registration list (`src/runtime/atom_interner.zig`);
    // this meta-test fails the build if a second builtin-name list or the
    // deleted divergent table struct ever reappears in `src/runtime.zig`.
    const atom_interner_guard_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/atom_interner_single_authority_guard_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_atom_interner_guard_tests = b.addRunArtifact(atom_interner_guard_tests);
    test_step.dependOn(&run_atom_interner_guard_tests.step);

    // P0-03 narrowing gate (security remediation Wave 5): every caller-
    // supplied i64 index/count/start in `src/runtime.zig`'s List seams is
    // validated in its original signed domain before any narrowing. This
    // meta-test fails the build if any of the seven pre-fix per-site
    // `@intCast` narrowing patterns reappears outside the four approved
    // checked-conversion helpers, or if the uniqueness-rewritten
    // `set_owned_unchecked` path regains its divergent `@panic` shape.
    const collection_index_narrowing_gate_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/collection_index_narrowing_gate_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_collection_index_narrowing_gate_tests = b.addRunArtifact(collection_index_narrowing_gate_tests);
    test_step.dependOn(&run_collection_index_narrowing_gate_tests.step);

    const stack_probing_gate = addStackProbingGate(b, target, optimize);
    test_step.dependOn(stack_probing_gate);
    const stack_probing_gate_step = b.step("test-stack-probing", "Check that no function of the concurrency kernel can skip the guard page of a fiber's stack");
    stack_probing_gate_step.dependOn(stack_probing_gate);

    // Cross-check that the byte-keyed slab pool's layout constants in
    // `src/runtime.zig`'s `TestOnlyArcSlabPool` block agree byte-for-
    // byte with the production manager (`src/memory/arc/manager.zig`).
    // Phase 4.x duplicated the pool implementation because the
    // manager (compiled by `zap_fork_compile_zig_to_object` as a
    // standalone object) cannot share Zig modules with the runtime —
    // this test fails the build when either side drifts unilaterally.
    const slab_pool_drift_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/slab_pool_drift_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_slab_pool_drift_tests = b.addRunArtifact(slab_pool_drift_tests);
    test_step.dependOn(&run_slab_pool_drift_tests.step);

    // Phase 2.a crash reporter: the `.zap-symbols` sidecar format and the
    // `ZapSymbolInfo` C-ABI are declared in three files that cannot import
    // one another (`src/zap_symbol_table.zig`, `src/runtime.zig`, and the
    // fork's `src/zir_api.zig`). This test reads all three as text and fails
    // the build if the load-bearing format constants or the C-ABI field
    // order drift apart.
    const zap_symbol_abi_drift_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zap_symbol_abi_drift_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_zap_symbol_abi_drift_tests = b.addRunArtifact(zap_symbol_abi_drift_tests);
    test_step.dependOn(&run_zap_symbol_abi_drift_tests.step);

    // Phase 4.a unified diagnostics: the shared visual-format spec
    // (`src/error_format.zig`) and its runtime mirror (`RuntimeFormat` in
    // `src/runtime.zig`) cannot share a Zig `@import` (runtime.zig is injected
    // standalone). This test reads both as text and fails the build if any
    // mirrored format constant, SGR escape, or the security-tier fold drifts,
    // so the compile renderer and the async-signal-safe crash printer keep one
    // visual language.
    const error_format_drift_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/error_format_drift_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_error_format_drift_tests = b.addRunArtifact(error_format_drift_tests);
    test_step.dependOn(&run_error_format_drift_tests.step);

    // Doc measurement drift gate (security remediation, P0-14 round 9):
    // a shipped measurement table must match the artifact it cites.
    // Round 8 regenerated `rss-adjudication.txt` and left BOTH residency
    // tables in `stack_pool.zig` behind — they drifted from the artifact
    // and contradicted each other at 1 MiB / ws=8 — because nothing in
    // the tree read that artifact. This gate reads it and compares the
    // source doc tables against it, so the next regeneration fails the
    // build instead of silently re-breaking the same tables.
    const doc_measurement_drift_gate_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/doc_measurement_drift_gate_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_doc_measurement_drift_gate_tests = b.addRunArtifact(doc_measurement_drift_gate_tests);
    // Reads the artifact and the audited sources by build-root-relative
    // path.
    run_doc_measurement_drift_gate_tests.setCwd(.{ .cwd_relative = b.build_root.path orelse "." });
    test_step.dependOn(&run_doc_measurement_drift_gate_tests.step);

    // The runner behind the ZIR integration tests, whose callers go by its test
    // list and by the exit status of a single test.
    const selectable_runner_fixture = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/selectable_test_runner_fixture.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .test_runner = .{ .path = b.path("tools/selectable_test_runner.zig"), .mode = .simple },
    });
    const run_fixture_list = b.addRunArtifact(selectable_runner_fixture);
    run_fixture_list.addArg("--list");
    run_fixture_list.expectStdOutEqual(
        \\selectable_test_runner_fixture.test.passes
        \\selectable_test_runner_fixture.test.is skipped
        \\selectable_test_runner_fixture.test.fails
        \\
    );
    test_step.dependOn(&run_fixture_list.step);
    const FixtureRun = struct { test_number: ?[]const u8, message: []const u8, exit_code: u8 };
    for ([_]FixtureRun{
        .{ .test_number = "1", .message = "test.passes...OK", .exit_code = 0 },
        .{ .test_number = "2", .message = "test.is skipped...SKIP", .exit_code = 77 },
        .{ .test_number = "3", .message = "failed: selectable_test_runner_fixture.test.fails (TestUnexpectedResult)", .exit_code = 1 },
        .{ .test_number = "4", .message = "a number from 1 to 3", .exit_code = 2 },
        .{ .test_number = null, .message = "1 passed; 1 skipped; 1 failed.", .exit_code = 1 },
    }) |fixture_run| {
        const run_fixture = b.addRunArtifact(selectable_runner_fixture);
        if (fixture_run.test_number) |test_number| run_fixture.addArg(test_number);
        run_fixture.expectStdErrMatch(fixture_run.message);
        run_fixture.expectExitCode(fixture_run.exit_code);
        test_step.dependOn(&run_fixture.step);
    }

    // -----------------------------------------------------------------------
    // runtime_os seam backends. The three `src/runtime_os/*.zig` files are
    // real, separately-compilable Zig — they are `@embedFile`'d into the
    // compiler and their bodies spliced into the embedded runtime by
    // `compiler.zig`'s `rewriteRuntimeSource`, but they must also stand
    // alone so each backend type-checks against its own target's std.
    //
    //   * posix.zig  — type-checked AND its `test {}` blocks run natively
    //     (the native regression anchor is the host target here).
    //   * wasi.zig   — compile-only check for `wasm32-wasi` (the host can
    //     type-check the wasm target but cannot run the artifact).
    //   * windows.zig — compile-only check for `x86_64-windows-gnu`.
    //
    // A drift between a backend body and the splice markers, or a std-API
    // break for any target, fails `zig build test` here rather than only
    // surfacing at a cross-compile attempt.
    const runtime_os_posix_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime_os/posix.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_runtime_os_posix_tests = b.addRunArtifact(runtime_os_posix_tests);
    test_step.dependOn(&run_runtime_os_posix_tests.step);

    const runtime_os_wasi_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime_os/wasi.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
            .optimize = optimize,
        }),
    });
    // Cross-target: depend on the compile (type-check) only, never the run.
    test_step.dependOn(&runtime_os_wasi_tests.step);

    const runtime_os_windows_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime_os/windows.zig"),
            .target = b.resolveTargetQuery(.{
                .cpu_arch = .x86_64,
                .os_tag = .windows,
                .abi = .gnu,
            }),
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_step.dependOn(&runtime_os_windows_tests.step);

    // The Windows command-line splitter (`Backend.splitCommandLineWtf16`) is
    // PURE — it tokenizes a `[]const u16` WTF-16 command line and transcodes
    // to UTF-8 without touching the PEB — so it can be unit-tested on the
    // HOST and RUN, proving the quote/backslash parsing and WTF-16→UTF-8
    // transcode correct WITHOUT a Windows runtime or wine. (The full windows
    // backend above is only compile-checked for `x86_64-windows-gnu`; it
    // cannot run on the host.) This native target imports only the splitter
    // — lazy analysis leaves the PEB/console/VEH code unanalyzed — and its
    // `test` blocks actually execute in `zig build test`.
    const runtime_os_windows_argv_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime_os/windows_argv_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_runtime_os_windows_argv_tests = b.addRunArtifact(runtime_os_windows_argv_tests);
    test_step.dependOn(&run_runtime_os_windows_argv_tests.step);

    // Runtime OS-portability grep-gate (campaign lock-in). Scans the
    // embedded `src/runtime.zig` and FAILS the build if a raw `std.c.` /
    // `std.posix.` / `std.os.` call appears OUTSIDE the allowlisted regions
    // (the `runtime_os` seam, the Domain-B crash region, `test {}` blocks,
    // the `builtin.is_test` slab-pool scaffold, and a short enumerated list
    // of comptime irreducibles). A new raw per-OS call added to the general
    // runtime body — which would ship into every Zap user binary on every
    // target — fails here in the normal `zig build test` gate with a precise
    // `runtime.zig:<line>` message. It is a native test (it reads source
    // bytes via `@embedFile`; the host target is fine).
    const runtime_os_portability_gate = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runtime_os_portability_gate.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_runtime_os_portability_gate = b.addRunArtifact(runtime_os_portability_gate);
    test_step.dependOn(&run_runtime_os_portability_gate.step);

    // -----------------------------------------------------------------------
    // Capability-not-OS-name audit (Phase 4 lock-in for the target-capability
    // model — `docs/target-capability-model-plan.md`). A native test
    // (`src/target_capability_audit.zig`) that scans EVERY stdlib source
    // (`lib/**/*.zap`) and FAILS the build if any `@available_on(:atom)` names
    // something that is not a capability (an OS name like `:wasi`, or a typo) —
    // gates must name CAPABILITIES, not OSes — and also scans the gate-decision
    // region of `src/ctfe.zig` for smuggled OS-name literals. The stdlib file
    // set is enumerated from the source tree HERE and embedded via a generated
    // manifest (`stdlib_sources`), so a NEW lib file is audited automatically
    // with no hand-maintained list to forget. Mirrors the runtime_os
    // portability gate above.
    const stdlib_sources_module = generateStdlibSourcesModule(b);
    const target_capability_audit = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/target_capability_audit.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "stdlib_sources", .module = stdlib_sources_module },
            },
        }),
    });
    const run_target_capability_audit = b.addRunArtifact(target_capability_audit);
    test_step.dependOn(&run_target_capability_audit.step);

    // A standalone step so the audit can be run in isolation (fast iteration,
    // and the consolidated Phase-4 verification matrix invokes it directly):
    // `zig build target-capability-audit`.
    const audit_step = b.step("target-capability-audit", "Run the capability-not-OS-name stdlib audit (Phase 4 lock-in)");
    audit_step.dependOn(&run_target_capability_audit.step);

    // -----------------------------------------------------------------------
    // Concurrency runtime kernel (P1-J1 — docs/concurrency-implementation-plan.md
    // Phase 1 item 1.1). The kernel is a self-contained Zig tree
    // (`src/runtime/concurrency/`) with NO dependency on libzap_compiler.a,
    // so its tests run standalone via `zig build test-kernel` even when the
    // compiler archive is absent (this section sits ABOVE the archive check
    // on purpose). Two compiles exist:
    //   * the user-selected optimize mode (default Debug) — the full suite,
    //     including the Debug-only stack poisoning and the stack-lifetime-
    //     invariant ordering proof. Wired into BOTH `zig build test-kernel`
    //     and the plain `zig build test` gate (cheap, no native deps, and
    //     Debug fiber codegen is correct under stock Zig 0.16.0 too).
    //   * ReleaseFast — the miscompilation canary MUST run optimized: it
    //     fails loudly when the building compiler silently drops the aarch64
    //     x30/lr asm clobber of `std.Io.fiber.contextSwitch` (fork fix
    //     74c0b87fe5/6a425dbaeb; stock Zig 0.16.0 is affected), which
    //     miscompiles every optimized build of fiber-based code. This run is
    //     DELIBERATELY only in `zig build test-kernel`: optimized kernel
    //     builds are only supported under the fork compiler, and wiring a
    //     fork-toolchain-requiring artifact into the generic `zig build
    //     test` gate would make the standard workflow fail by design (or
    //     pass by register-allocation luck) under stock Zig. Run
    //     `~/projects/zig/zig-out/bin/zig build test-kernel` for the full
    //     kernel gate.
    const concurrency_kernel_root = "src/runtime/concurrency/concurrency.zig";
    // Stack-clash probing, in every optimize mode, matching the posture
    // the production kernel object is compiled with
    // (`concurrency_driver.KERNEL_OBJECT_STACK_CHECK`). The kernel's own
    // tests run real fibers on real guard-paged pooled stacks, so a test
    // build without probing would be exercising a weaker binary than the
    // one that ships — and `fiber_context.init` refuses to admit a fiber
    // on an unprobed image, so it would not get far.
    //
    // libc is linked for the same reason: every program that carries the
    // kernel links it. macOS always does; Linux has to be told.
    const kernel_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(concurrency_kernel_root),
            .target = target,
            .optimize = optimize,
            .stack_check = true,
            .link_libc = true,
        }),
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    const run_kernel_tests = b.addRunArtifact(kernel_tests);
    const kernel_tests_release_fast = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(concurrency_kernel_root),
            .target = target,
            .optimize = .ReleaseFast,
            .stack_check = true,
            .link_libc = true,
        }),
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    const run_kernel_tests_release_fast = b.addRunArtifact(kernel_tests_release_fast);
    const test_kernel_step = b.step(
        "test-kernel",
        "Run the concurrency runtime-kernel tests standalone (selected optimize mode + ReleaseFast miscompilation canary; fork compiler required for the ReleaseFast half)",
    );
    test_kernel_step.dependOn(&run_kernel_tests.step);
    test_kernel_step.dependOn(&run_kernel_tests_release_fast.step);
    test_step.dependOn(&run_kernel_tests.step);

    // P0-14 ROUND 6. Every kernel cell must EXECUTE in the suite that
    // reports it, and the round-5 decommit cells did not: each opened
    // with `if (poison_on_release) return error.SkipZigTest` while
    // `poison_on_release` was `builtin.mode == .Debug`, and only the
    // Debug artifact above is wired here — so six standing assertions
    // about the shipping decommit policy skipped in every `zig build
    // test` run that called them green.
    //
    // The primary fix is in the kernel: poisoning is now a per-pool
    // option (`stack_pool.Options.poison_on_release`), so those cells
    // construct the policy they need and run in ANY optimize mode. This
    // wiring is the second half — the ReleaseFast artifact is the one
    // whose codegen the production kernel object actually ships, and a
    // gate that only ever builds Debug cannot see an optimized-only
    // regression at all. The ReleaseFast half requires the fork
    // compiler (see the x30/lr clobber note above), which is the
    // documented toolchain for this repository's own gate.
    test_step.dependOn(&run_kernel_tests_release_fast.step);

    // -----------------------------------------------------------------------
    // Dependency paths
    // -----------------------------------------------------------------------
    const user_lib = b.option([]const u8, "zap-compiler-lib", "Path to libzap_compiler.a");
    const user_llvm = b.option([]const u8, "llvm-lib-path", "Path to LLVM library directory with native .a files");
    const default_zig_fork_root = b.pathFromRoot(default_zig_fork_root_relative);
    const default_zig_bootstrap_llvm_lib_path = b.pathFromRoot(default_zig_bootstrap_llvm_lib_path_relative);
    const default_deps_dir = b.pathFromRoot(default_deps_dir_relative);
    const default_deps_llvm_lib_path = b.pathJoin(&.{ default_deps_dir, "llvm-libs" });
    const zig_fork_root = b.option([]const u8, "zig-fork-root", "Path to Zap's Zig fork root") orelse default_zig_fork_root;

    const local_zig_compiler_lib_path = b.fmt("{s}/zig-out/lib/libzap_compiler.a", .{zig_fork_root});
    const zig_compiler_lib_path = user_lib orelse local_zig_compiler_lib_path;
    const llvm_lib_path: ?[]const u8 = user_llvm orelse blk: {
        if (pathExists(b, default_zig_bootstrap_llvm_lib_path)) {
            break :blk default_zig_bootstrap_llvm_lib_path;
        }
        break :blk default_deps_llvm_lib_path;
    };

    if (!pathExists(b, zig_compiler_lib_path)) {
        const fail = b.addSystemCommand(&.{
            "sh", "-c",
            b.fmt(
                "printf '\\n" ++
                    "Error: Zap requires libzap_compiler.a from the local Zig fork.\\n" ++
                    "\\n" ++
                    "Expected:\\n" ++
                    "  {s}\\n" ++
                    "\\n" ++
                    "Build it with:\\n" ++
                    "  cd {s} && zig build lib --search-prefix ../zig-bootstrap/out/host --search-prefix /opt/homebrew -Dstatic-llvm -Doptimize=ReleaseSafe -Dversion-string=0.16.0\\n" ++
                    "\\n" ++
                    "Or pass an explicit archive with:\\n" ++
                    "  zig build -Dzap-compiler-lib=/path/to/libzap_compiler.a\\n" ++
                    "\\n' >&2 && exit 1",
                .{ zig_compiler_lib_path, zig_fork_root },
            ),
        });
        b.getInstallStep().dependOn(&fail.step);
        test_step.dependOn(&fail.step);
        const run_step = b.step("run", "Run the app");
        run_step.dependOn(&fail.step);
        const zir_test_step = b.step("zir-test", "Run ZIR integration tests");
        zir_test_step.dependOn(&fail.step);
        return;
    }

    if (llvm_lib_path) |selected_llvm_lib_path| {
        if (!pathExists(b, selected_llvm_lib_path)) {
            const fail = b.addSystemCommand(&.{
                "sh", "-c",
                b.fmt(
                    "printf '\\n" ++
                        "Error: LLVM static library directory not found.\\n" ++
                        "\\n" ++
                        "Expected:\\n" ++
                        "  {s}\\n" ++
                        "\\n" ++
                        "Run `zig build setup` to install vendored LLVM libraries or pass:\\n" ++
                        "  -Dllvm-lib-path=/path/to/llvm/lib\\n" ++
                        "\\n' >&2 && exit 1",
                    .{selected_llvm_lib_path},
                ),
            });
            b.getInstallStep().dependOn(&fail.step);
            test_step.dependOn(&fail.step);
            const run_step = b.step("run", "Run the app");
            run_step.dependOn(&fail.step);
            const zir_test_step = b.step("zir-test", "Run ZIR integration tests");
            zir_test_step.dependOn(&fail.step);
            return;
        }
    }

    // -----------------------------------------------------------------------
    // Zig stdlib embedding
    // -----------------------------------------------------------------------
    // The embedded stdlib MUST be the Zap fork's `lib/`, not whatever Zig
    // happens to be building Zap. The fork carries stdlib changes the runtime
    // depends on (e.g. the `std.debug.MachOFile` dSYM fallback + linkage-name
    // reporting that let the Phase 2 crash reporter resolve `zap run`
    // backtraces to Zap source); an upstream/system Zig stdlib lacks them.
    // The fork root is already resolved above (from `-Dzig-fork-root`, the
    // `-Dzap-compiler-lib` tree, or the `../zig` default), so its sibling
    // `lib/` is the authoritative stdlib that matches `libzap_compiler.a`.
    //
    // Absence of the fork stdlib is a HARD ERROR, never a silent fallback to
    // the building Zig's own lib. The P7-J4 root-cause of the "toolchain
    // build-path sensitivity" footnote (concurrency plan item 7.7) proved
    // that emitted user-binary text is bit-exact across build locations when
    // every toolchain input is pinned — the one silent location-dependent
    // input was THIS fallback: building Zap from a checkout without a `../zig`
    // sibling (e.g. a /tmp worktree) silently embedded the building Zig's
    // upstream stdlib, and a compiler built that way emits materially
    // different user binaries (measured: -22,560 bytes of `__TEXT,__text` on
    // mandelbrot ReleaseFast; the entire fork `std.debug.MachOFile`
    // machinery absent). A caller that genuinely wants a non-sibling stdlib
    // (e.g. a prebuilt-archive build without a fork checkout) must say so
    // explicitly with `-Dzig-lib-dir`, and owns the responsibility that the
    // named tree matches `libzap_compiler.a`.
    const fork_zig_lib_dir = b.fmt("{s}/lib", .{zig_fork_root});
    const maybe_zig_lib_dir: ?[]const u8 = b.option([]const u8, "zig-lib-dir", "Path to Zig lib directory (contains std/)") orelse
        (if (pathExists(b, b.pathJoin(&.{ fork_zig_lib_dir, "std", "std.zig" })))
            fork_zig_lib_dir
        else
            null);
    const zig_lib_dir = maybe_zig_lib_dir orelse {
        const fail = b.addSystemCommand(&.{
            "sh", "-c",
            b.fmt(
                "printf '\\n" ++
                    "Error: the Zap fork Zig stdlib was not found.\\n" ++
                    "\\n" ++
                    "Expected:\\n" ++
                    "  {s}/std/std.zig\\n" ++
                    "\\n" ++
                    "Zap embeds this stdlib into the `zap` binary and compiles both the\\n" ++
                    "`zap` executable and every user binary against it; it must be the\\n" ++
                    "fork lib/ that matches libzap_compiler.a. Building against the Zig\\n" ++
                    "that happens to be running this build would silently produce a\\n" ++
                    "compiler that emits different user binaries.\\n" ++
                    "\\n" ++
                    "Point the build at the fork checkout:\\n" ++
                    "  zig build -Dzig-fork-root=/path/to/zap-zig-fork\\n" ++
                    "\\n" ++
                    "Or name a stdlib tree explicitly (it must match libzap_compiler.a):\\n" ++
                    "  zig build -Dzig-lib-dir=/path/to/zap-zig-fork/lib\\n" ++
                    "\\n' >&2 && exit 1",
                .{fork_zig_lib_dir},
            ),
        });
        b.getInstallStep().dependOn(&fail.step);
        test_step.dependOn(&fail.step);
        const run_step = b.step("run", "Run the app");
        run_step.dependOn(&fail.step);
        const zir_test_step = b.step("zir-test", "Run ZIR integration tests");
        zir_test_step.dependOn(&fail.step);
        return;
    };

    // Phase 2.f GP3 — the `zap` exe (and the CLI/addr2line test binaries that
    // exercise the same code) MUST be COMPILED against the fork's `std`, not
    // whatever Zig happens to be building Zap. `zap addr2line` and any
    // `std.debug`-using CLI path link the *building* Zig's `std` by default,
    // which lacks the fork's `std.debug.MachOFile` sibling-dSYM fallback +
    // linkage-name reporting — so a stripped-binary symbolization round-trip
    // only worked when `--zig-lib-dir ~/projects/zig/lib` was passed by hand.
    // Threading the fork lib dir as the compile-time `zig_lib_dir` makes the
    // installed `zap` binary carry the fix unconditionally. This is the same
    // tree already embedded for *user* binaries (Phase 2.a); GP3 extends it to
    // the `zap` exe's own `std`. Null when the fork tree is absent (CI prebuilt
    // archive without the fork checkout) — then the building Zig's std is used.
    const fork_zig_lib_dir_lazy: ?std.Build.LazyPath =
        if (pathExists(b, b.pathJoin(&.{ zig_lib_dir, "std", "std.zig" })))
            .{ .cwd_relative = zig_lib_dir }
        else
            null;

    // `mod_tests` compiles `src/root.zig`'s whole module graph, which reaches
    // `std.Io.Dir` APIs that exist only in the fork. Compiling it against
    // whatever Zig is building Zap would resolve a different `std` than the
    // `exe` and `main_tests` targets already use, so the three consumers of
    // `mod` must name the same lib dir.
    const mod_tests = b.addTest(.{
        .root_module = mod,
        .filters = if (test_filter) |f| &.{f} else &.{},
        .zig_lib_dir = fork_zig_lib_dir_lazy,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    test_step.dependOn(&run_mod_tests.step);

    // Tests that invoke the compiler as a subprocess need the same lib dir the
    // build resolved, rather than rediscovering it from the environment.
    build_options.addOptionPath("zig_lib_dir", .{ .cwd_relative = zig_lib_dir });

    const tar_step = b.addSystemCommand(&.{ "tar", "-cf" });
    const tar_output = tar_step.addOutputFileArg("zig_lib.tar");
    tar_step.addArg("-C");
    tar_step.addArg(zig_lib_dir);
    // Include every top-level compiler-runtime entry a user binary may link:
    // `compiler_rt.zig`, `ubsan_rt.zig` (the UBSan runtime, linked into Debug
    // and ReleaseSafe builds), `fuzzer.zig`, and `c.zig`, plus the `std`/`c`/
    // `compiler_rt` trees. Omitting `ubsan_rt.zig`/`fuzzer.zig` only worked
    // while resolution fell back to a full system Zig lib dir; now that the
    // embedded fork stdlib is authoritative it must be self-contained.
    //
    // `libc` is REQUIRED for cross-compilation to libc targets: a
    // `-Dtarget=<arch>-linux-musl` build sub-compiles musl's `crt1.o` and
    // `libc.a` from the bundled `libc/musl/**` sources against the bundled
    // `libc/include/**` headers (and `libc/glibc/**`, `libc/mingw/**`, etc.
    // for the other libc targets Zig supports). Without it the embedded
    // archive extracts a `libc`-less zig-lib and every libc cross-build
    // fails with `libc/musl/crt/crt1.c file_hash FileNotFound`. The bundle
    // claims to be authoritative/self-contained, so it must carry `libc`
    // exactly as a full Zig lib dir does — there is no system-libc fallback
    // for a foreign target.
    //
    // `include` is the compiler-provided C header set (`lib/include/**`:
    // `float.h`, `stddef.h`, `stdarg.h`, `x86intrin.h`, …). It is REQUIRED
    // whenever a libc cross-build sub-compiles C *source* that pulls in a
    // compiler-provided header. MinGW (the `*-windows-gnu` ABI) is the
    // sharp edge: Zig builds the mingw CRT (`crtexe.c`, `tlssup.c`,
    // `pesect.c`, …) from `libc/mingw/**`, and those translation units
    // `#include <float.h>` / `<x86intrin.h>` (via `windows.h` → `winnt.h`),
    // which resolve to `lib/include/`, NOT `lib/libc/include/`. With
    // `include` omitted the Windows final link dies with
    // `'x86intrin.h' file not found` / `'float.h' file not found` while
    // compiling the CRT. (Linux musl/glibc CRT objects do not reach these
    // headers, which is why the gap was invisible until the Windows
    // target.) A self-contained zig-lib must carry `include` exactly as a
    // full Zig lib dir does.
    //
    // Single source of truth for the embedded entry set: this SAME list feeds
    // both tar's argument list (what gets archived) and the per-file content
    // inputs registered just below (what INVALIDATES the archive). Keeping them
    // identical guarantees the tar step's cache key covers exactly the archived
    // bytes — add an entry here and both the archive and its invalidation set
    // follow automatically, with no chance of the two drifting apart.
    const embedded_zig_lib_entries = [_][]const u8{ "std", "compiler_rt", "compiler_rt.zig", "ubsan_rt.zig", "fuzzer.zig", "c.zig", "c", "libc", "include" };
    tar_step.addArgs(&embedded_zig_lib_entries);

    // Build-integrity: give the tar Run step a CONTENT dependency on the fork
    // lib tree it archives. Without this, the step's cache key is only its argv
    // STRINGS (`tar -cf … -C <zig_lib_dir> std compiler_rt …`) plus the output
    // basename — the fork lib dir's *contents* are invisible to it. A warm
    // incremental build therefore CACHE-HITS the tar step and re-embeds a STALE
    // std even after `~/projects/zig/lib/std/**` is edited (observed: after
    // editing `heap/ArenaAllocator.zig` a warm build shipped the old std, and a
    // `zap`-compiled program broke with `no member named 'mark'` until caches
    // were wiped). Zig's own `addDirectoryArg` does NOT close this hole: its
    // `.decorated_directory` argument hashes only the resolved directory PATH
    // string into the manifest, never the tree's bytes (see `make()` in
    // `std/Build/Step/Run.zig`), and the build Cache exposes no directory-
    // recursive hash. The correct, idiomatic mechanism is the Cache's real
    // per-file content path: register every regular file under each embedded
    // entry as a `file_input` (hashed via `Manifest.addFile`, stat-checked on
    // the fast path, content-hashed on stat mismatch). Any edit to any embedded
    // file then changes the manifest and forces a re-tar, while a no-op rebuild
    // still cache-hits (stat-only, no re-tar). This is exactly the same content
    // guarantee the rest of the build already relies on for every source file.
    registerEmbeddedZigLibContentInputs(b, tar_step, zig_lib_dir, &embedded_zig_lib_entries);

    // The uncompressed `zig_lib.tar` above is ~244M (the bundled `std` + `c` +
    // `libc` trees are overwhelmingly header/source TEXT, which compresses
    // ~9:1). Embedding it verbatim via `@embedFile` pushes the `zap` binary to
    // ~466M. We therefore XZ-compress the tar at build time and decompress it
    // on extraction (`extractEmbeddedZigLib` in `src/main.zig`). This changes
    // ONLY the archive's *encoding* — the full, unmodified file set above is
    // still present byte-for-byte after decompression, so cross-compiling to
    // every libc target Zig supports (musl, glibc, MinGW/Windows, WASI, the
    // BSDs, every arch) keeps working. We do not strip, subset, or reorder any
    // part of the bundle; we only shrink the stored bytes.
    //
    // XZ is chosen over gzip/zstd because (a) it gives the best ratio on this
    // header-heavy text (~9:1 vs gzip's ~3-4:1), (b) the `xz` toolchain is
    // already proven in this build env (the `zap-deps-*.tar.xz` archives are
    // fetched and extracted with `tar xJf` elsewhere in this file), and (c) the
    // fork's `std.compress.xz.Decompress` round-trips the real archive. The
    // tar arg list above is kept as a plain `tar -cf` (no `-J`) so the
    // *contents* of the bundle are independent of the compressor; a dedicated
    // `xz` Run step performs the compression and its stdout is captured as the
    // embedded `zig_lib.tar.xz`. `--threads=0` parallelizes compression across
    // all cores (build-time only); `-9 --extreme` maximizes the ratio since the
    // archive is compressed exactly once per build but shipped in every binary
    // (this brings the embedded archive from ~244M down to ~25M). NB: the
    // multi-threaded encoder emits a multi-block XZ stream, which the fork's
    // `std.compress.xz.Decompress` decodes block-by-block — verified to
    // round-trip the real archive byte-for-byte on extraction.
    const xz_step = b.addSystemCommand(&.{ "xz", "--compress", "--stdout", "--threads=0", "-9", "--extreme" });
    xz_step.addFileArg(tar_output);
    const xz_output = xz_step.captureStdOut(.{ .basename = "zig_lib.tar.xz" });

    const wf = b.addWriteFiles();
    _ = wf.addCopyFile(xz_output, "zig_lib.tar.xz");
    const wrapper_source = wf.add("zig_lib_archive.zig",
        \\pub const data = @embedFile("zig_lib.tar.xz");
        \\
    );

    // -----------------------------------------------------------------------
    // Executable
    // -----------------------------------------------------------------------
    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zap", .module = mod },
        },
    });
    exe_module.addOptions("build_options", build_options);
    const exe = b.addExecutable(.{
        .name = "zap",
        .root_module = exe_module,
        // GP3: compile the `zap` exe's own `std` from the fork lib dir so the
        // installed binary's `std.debug` carries the dSYM fallback fix.
        .zig_lib_dir = fork_zig_lib_dir_lazy,
    });

    exe.root_module.addAnonymousImport("zig_lib_archive", .{
        .root_source_file = wrapper_source,
    });

    // The linkage lives on `mod` itself: every consumer of the compiler
    // module graph (the exe, `main_tests`, and `mod_tests`) resolves the
    // C-ABI externs against the same native objects. `mod_tests` compiles
    // `src/root.zig`'s graph as a test binary — including the typed
    // C-ABI round-trip tests in `src/zir_builder.zig` — and links them
    // only when the compiler lib rides on `mod`.
    applyNativeCompilerLinkage(mod, llvm_lib_path, zig_compiler_lib_path);

    // -----------------------------------------------------------------------
    // CLI unit tests (`src/main.zig`)
    //
    // `mod_tests` only covers `src/root.zig`'s module graph; the CLI
    // entry point (`src/main.zig`) is a separate executable root and was
    // therefore never test-compiled by `zig build test`. The CLI's
    // argument parsing and the Zap stdlib resolver live here, so the
    // unit tests in `src/main.zig` must run as part of the standard test
    // step. This target mirrors `exe_module` exactly — same `zap`
    // import, `build_options`, embedded Zig-lib archive, and native
    // compiler linkage — so the tests link and run against the real CLI
    // module graph.
    // -----------------------------------------------------------------------
    const main_tests_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zap", .module = mod },
        },
    });
    main_tests_module.addOptions("build_options", build_options);
    main_tests_module.addAnonymousImport("zig_lib_archive", .{
        .root_source_file = wrapper_source,
    });
    const main_tests = b.addTest(.{
        .root_module = main_tests_module,
        .filters = if (test_filter) |f| &.{f} else &.{},
        // GP3: mirror the exe — the CLI unit tests exercise the same
        // `std.debug`/addr2line paths, so they too compile against the fork std.
        .zig_lib_dir = fork_zig_lib_dir_lazy,
    });
    const run_main_tests = b.addRunArtifact(main_tests);
    test_step.dependOn(&run_main_tests.step);

    // The compiler's and CLI's own tests without the gates, kernel suite and
    // installed-binary tests that `test` adds, for the edit-and-check loop.
    const unit_test_step = b.step("test-unit", "Run the unit tests of the compiler and the CLI only");
    unit_test_step.dependOn(&run_mod_tests.step);
    unit_test_step.dependOn(&run_main_tests.step);

    b.installArtifact(exe);
    b.installDirectory(.{
        .source_dir = b.path("lib"),
        .install_dir = .prefix,
        .install_subdir = "lib",
    });
    b.installDirectory(.{
        .source_dir = b.path("src/memory"),
        .install_dir = .prefix,
        .install_subdir = "src/memory",
    });
    // The concurrency runtime-kernel source unit must ship alongside the
    // binary (like `src/memory` above): with the `runtime_concurrency` gate
    // ON the driver compiles it per-target from source
    // (`concurrency_driver.KERNEL_UNIT_RELATIVE_DIR`), resolved relative to
    // the installed exe's source root. Without this install, gate-on builds
    // of a source outside the Zap repo fail with `KernelSourceNotFound`.
    b.installDirectory(.{
        .source_dir = b.path("src/runtime/concurrency"),
        .install_dir = .prefix,
        .install_subdir = "src/runtime/concurrency",
    });

    // Tests that drive an installed zap: the manifest cache and its daemon, and
    // `zap addr2line`, which symbolizes a crashing script in several optimize
    // modes. Each test runs one compile after another and waits for it, so it
    // gets a process of its own and the tests run side by side.
    const zap_under_test = b.option([]const u8, "zap-under-test", "Run the tests that drive an installed zap with this one instead of building one");
    for ([_][]const u8{ "tools/cache_correctness_test.zig", "tools/zap_addr2line_test.zig" }) |test_file| {
        const installed_zap_tests_module = b.createModule(.{
            .root_source_file = b.path(test_file),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        for (testNames(b, test_file)) |test_name| {
            const installed_zap_test = b.addTest(.{
                .root_module = installed_zap_tests_module,
                .filters = &.{test_name},
            });
            const run_installed_zap_test = b.addRunArtifact(installed_zap_test);
            run_installed_zap_test.has_side_effects = true; // it tests a zap that Zig does not track
            run_installed_zap_test.setEnvironmentVariable("ZAP_BINARY", zap_under_test orelse b.getInstallPath(.bin, "zap"));
            if (zap_under_test == null) run_installed_zap_test.step.dependOn(b.getInstallStep());
            test_step.dependOn(&run_installed_zap_test.step);
        }
    }

    // -----------------------------------------------------------------------
    // Run step
    // -----------------------------------------------------------------------
    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // -----------------------------------------------------------------------
    // Examples step: build all examples/*/
    // -----------------------------------------------------------------------
    const examples_step = b.step("examples", "Build all examples");
    examples_step.dependOn(b.getInstallStep());

    if (std.Io.Dir.cwd().openDir(b.graph.io, "examples", .{ .iterate = true })) |dir_| {
        var dir = dir_;
        defer dir.close(b.graph.io);
        var it = dir.iterate();
        while (it.next(b.graph.io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const example_build_file = b.fmt("examples/{s}/build.zap", .{entry.name});
            std.Io.Dir.cwd().access(b.graph.io, example_build_file, .{}) catch continue;
            // Each example dir has a build.zap with a target matching the dir name
            const example_run = b.addRunArtifact(exe);
            example_run.addArgs(&.{ "build", entry.name });
            example_run.setCwd(.{ .cwd_relative = b.fmt("examples/{s}", .{entry.name}) });
            examples_step.dependOn(&example_run.step);
        }
    } else |_| {
        // examples/ directory not found — skip
    }

    // -----------------------------------------------------------------------
    // Golden diagnostic corpus step (Phase 4.e): re-run every curated
    // diagnostic fixture through the freshly-built `zap` and diff the
    // normalized text + JSON render against the committed golden snapshots.
    // This is the primary regression benchmark for the whole error system; a
    // drift fails the step. Kept separate from `zig build test` because it
    // shells out to the script-mode CLI (the snapshots exercise the end-to-end
    // `zap run` diagnostic path, not the in-process unit harness).
    // -----------------------------------------------------------------------
    const golden_corpus_step = b.step("golden-corpus", "Run the Zap-native golden diagnostic corpus and diff against snapshots");
    const golden_corpus_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_golden_corpus.sh" });
    golden_corpus_cmd.step.dependOn(b.getInstallStep());
    golden_corpus_step.dependOn(&golden_corpus_cmd.step);

    // Phase 4.f abort-surface JSON acceptance: a SEMANTIC guard (distinct from
    // the byte-snapshot corpus) asserting each unrecoverable abort surface
    // (raise / safe-mode contract+arithmetic+index trap) emits a schema-v1
    // JSON record of the CORRECT `domain` under `--error-format=json`. A
    // snapshot alone would silently bless a regressed domain on the next
    // `--update`; this names the invariant.
    const abort_json_step = b.step("abort-json-acceptance", "Assert abort surfaces emit schema-v1 JSON with the correct domain under --error-format=json");
    const abort_json_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_phase_4f_panic_json.sh" });
    abort_json_cmd.step.dependOn(b.getInstallStep());
    abort_json_step.dependOn(&abort_json_cmd.step);

    // Phase D crash-handler portability acceptance: the Domain-B crash handler
    // now lives in the `runtime_os` seam, per-OS. This harness asserts the
    // portability matrix — native SIGSEGV + panic reports unchanged, WASI
    // recoverable-raise reports STILL render under wasmtime while a hardware
    // fault traps cleanly (the `supports_signals=false` degrade), and the
    // Windows VEH crash backend links as a PE32+ (running under wine where
    // available). It is a standalone step (matching the other acceptance
    // harnesses) so the crash-portability invariant is explicitly verifiable.
    const crash_portability_step = b.step("crash-portability-acceptance", "Assert the Phase-D crash handler is OS-portable: native reports unchanged, WASI degrades + recoverable reports render, Windows VEH links as PE32+");
    const crash_portability_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_phase_d_crash_portability.sh" });
    crash_portability_cmd.step.dependOn(b.getInstallStep());
    crash_portability_step.dependOn(&crash_portability_cmd.step);

    // The consolidated target-capability verification matrix (task #360, Phase 4
    // lock-in) — the campaign's single standing gate. Orchestrates (without
    // duplicating) the capability-not-OS-name audit + the target_caps <->
    // RuntimeOs.caps single-source invariant + the Phase 1/2/3 acceptance
    // harnesses, each of which spans native / wasm32-wasi / x86_64-windows-gnu.
    // Depends on the install step so `zig-out/bin/zap` (which the phase
    // harnesses run) carries the current stdlib gates.
    const target_capability_matrix_step = b.step("target-capability-matrix", "Run the consolidated target-capability verification matrix (audit + single-source + Phase 1/2/3 across native/wasi/windows)");
    const target_capability_matrix_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_target_capability_matrix.sh" });
    target_capability_matrix_cmd.step.dependOn(b.getInstallStep());
    target_capability_matrix_step.dependOn(&target_capability_matrix_cmd.step);

    // Follow-up #342: the ARC and Tracking managers use atomics that are an
    // OPTIONAL target feature on wasm32 — ARC's refcount `@atomicRmw`
    // (`.monotonic`/`.acq_rel`) and Tracking's spinlock `@cmpxchgStrong`
    // (`.acquire`/`.monotonic`) + `@atomicStore` (`.release`). On single-threaded
    // wasm32-wasi LLVM lowers these ordered atomics to plain non-atomic
    // loads/stores, so neither a `+atomics` feature nor an ordering relaxation
    // is required — proven empirically here and gated henceforth: each fixture
    // genuinely drives the atomic refcount / spinlock path (the canonical
    // `[{String, i64}]` sort+each shape), runs NATIVELY under its manager, then
    // cross-builds `-Dtarget=wasm32-wasi`, links as a wasm MVP binary, and runs
    // under `wasmtime` with byte-identical output + exit 0 + no leak/double-free
    // (a miscompiled atomic would deadlock, corrupt the tracking table, or
    // prematurely free a refcounted value). Arena/Leak are spot-confirmed as the
    // atomics-free baseline. A standalone step (matching the other acceptance
    // harnesses) so the wasm-atomics invariant is explicitly verifiable.
    const wasm_atomic_managers_step = b.step("wasm-atomic-managers-acceptance", "Assert ARC (@atomicRmw) + Tracking (@cmpxchgStrong/@atomicStore) lower + run correctly on single-threaded wasm32-wasi under wasmtime");
    const wasm_atomic_managers_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_wasm_atomic_managers.sh" });
    wasm_atomic_managers_cmd.step.dependOn(b.getInstallStep());
    wasm_atomic_managers_step.dependOn(&wasm_atomic_managers_cmd.step);

    // FCC Phase 5 acceptance: the hardening / breadth / precision corpus for
    // first-class closures (aliased fn-returns, nested/cross-box closures,
    // mixed boxed+direct, the boxed-effect-precision cases). Each fixture runs
    // under BOTH managers asserting expected output + leak-freedom. A
    // standalone step (matching the other FCC acceptance harnesses) the
    // no-regression gate runs explicitly.
    const fcc_phase5_step = b.step("fcc-phase5-acceptance", "Run the FCC Phase 5 hardening/breadth/precision corpus under both managers");
    const fcc_phase5_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_fcc_phase5_acceptance.sh" });
    fcc_phase5_cmd.step.dependOn(b.getInstallStep());
    fcc_phase5_step.dependOn(&fcc_phase5_cmd.step);

    // CapMem Phase 4 custom-manager + verification matrix: the adapter-bounded
    // acceptance proof. Two custom (non-stdlib) managers whose names are
    // unknown to the compiler get codegen byte-identical to the stdlib managers
    // declaring the same `declared_caps` — proving codegen reads the caps bits,
    // never the manager name. Asserts all 6 managers' (ARC/Arena/NoOp/Leak/
    // Tracking + custom) contracts; custom BULK_OR_NEVER == Arena, custom
    // INDIVIDUAL_NO_REFCOUNT == Tracking. (The `zir-test` step adds the
    // build+run integration tests for the two custom managers.)
    const custom_manager_proof_step = b.step("custom-manager-proof", "Run the capability-driven memory model verification matrix (all 6 managers incl. the TRACED GC bounded-RSS proof) + custom-manager acceptance proof");
    const custom_manager_proof_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_custom_manager_proof.sh" });
    custom_manager_proof_cmd.step.dependOn(b.getInstallStep());
    custom_manager_proof_step.dependOn(&custom_manager_proof_cmd.step);

    // Memory.Tracking whole-corpus leak-FREEDOM gate. Asserts the corpus passes
    // 942/0 under Memory.Tracking AND the deinit leak report is EMPTY (zero
    // deinit survivors — no `leak summary` / `memory leak:` lines), with no
    // double-free / invalid-free / segfault. Locks down the two resolved
    // owner-model leaks (gap #302 recursive-struct `%LinkedNode{}`, task #323
    // `MapIter` cursor cell) as fixed: any re-introduced Tracking leak FAILS it.
    const tracking_leak_freedom_step = b.step("tracking-leak-freedom", "Assert the Memory.Tracking corpus is fully leak-free (942/0, zero deinit survivors)");
    const tracking_leak_freedom_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_tracking_leak_freedom.sh" });
    tracking_leak_freedom_cmd.step.dependOn(b.getInstallStep());
    tracking_leak_freedom_step.dependOn(&tracking_leak_freedom_cmd.step);

    // -----------------------------------------------------------------------
    // ZIR integration tests (need the built binary)
    // -----------------------------------------------------------------------
    // Optional name substring filter for the ZIR integration test binary,
    // mirroring `-Dtest-filter` for the primary module tests: focused
    // single-fixture runs (e.g. one P0-08 fixture) without driving the
    // whole (user-gated) zir-test suite. Absent (the default), every test
    // runs.
    const zir_test_filter = b.option([]const u8, "zir-test-filter", "Run only zir-test tests whose name contains this substring");
    const zir_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zir_integration_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true, // std.c.getenv; Linux does not link libc on its own
        }),
        .filters = if (zir_test_filter) |f| &.{f} else &.{},
        .test_runner = .{ .path = b.path("tools/selectable_test_runner.zig"), .mode = .simple },
    });
    // The tests run zap one after another and mostly wait for it. This step
    // gives a caller the binary, to run several of them at once.
    const install_zir_tests = b.addInstallArtifact(zir_tests, .{ .dest_sub_path = "zir-tests" });
    const zir_test_binary_step = b.step("zir-test-binary", "Build the ZIR integration tests and zap without running the tests");
    zir_test_binary_step.dependOn(&install_zir_tests.step);
    zir_test_binary_step.dependOn(b.getInstallStep());

    const run_zir_tests = b.addRunArtifact(zir_tests);
    run_zir_tests.has_side_effects = true; // it tests the installed zap, which Zig does not track
    run_zir_tests.setEnvironmentVariable("ZAP_BINARY", b.getInstallPath(.bin, "zap"));
    run_zir_tests.step.dependOn(b.getInstallStep());
    const zir_test_step = b.step("zir-test", "Run ZIR integration tests");
    zir_test_step.dependOn(&run_zir_tests.step);
    zir_test_step.dependOn(b.getInstallStep());
}

/// The stack probing gate, tools/fiber_stack_probing_gate_test.zig. It reads
/// machine code, which is compiled and disassembled here.
fn addStackProbingGate(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step {
    // On macOS, `objdump` is LLVM's. Elsewhere it may be GNU's, which reads the
    // machine code of few systems.
    const default_objdump = if (builtin.os.tag == .macos) "objdump" else "llvm-objdump";
    const llvm_objdump = b.option([]const u8, "llvm-objdump", "LLVM's disassembler, for the stack probing gate (default: " ++ default_objdump ++ ")") orelse default_objdump;
    const gate_module = b.createModule(.{
        .root_source_file = b.path("tools/fiber_stack_probing_gate_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    gate_module.addAnonymousImport("aarch64_cfg", .{ .root_source_file = b.path("src/aarch64_cfg.zig") });

    // The concurrency kernel, compiled as `zap` has it compiled. The length of
    // an SVE vector is known only to the processor, and so is that of a frame
    // with vectors in it.
    const linux: std.Target.Query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu };
    const linux_sve: std.Target.Query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu, .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.cortex_a725 } };
    const macos: std.Target.Query = .{ .cpu_arch = .aarch64, .os_tag = .macos };
    for ([_]struct { []const u8, std.Target.Query }{ .{ "linux", linux }, .{ "linux-sve", linux_sve }, .{ "macos", macos } }) |kernel_target| {
        const system, const query = kernel_target;
        const kernel = b.addObject(.{
            .name = b.fmt("kernel-{s}", .{system}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(concurrency_driver.KERNEL_UNIT_RELATIVE_DIR ++ "/" ++ concurrency_driver.KERNEL_ROOT_BASENAME),
                .target = b.resolveTargetQuery(query),
                .optimize = .ReleaseFast,
                .link_libc = isOn(concurrency_driver.KERNEL_OBJECT_LINK_LIBC),
                .stack_check = isOn(concurrency_driver.KERNEL_OBJECT_STACK_CHECK),
            }),
        });
        addListing(b, gate_module, kernel.name, llvm_objdump, &.{kernel});
    }

    // Functions with deep frames, of which the gate has to accept those with
    // probes and to find those without.
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "frames", "tools/p014_frame_fixture.zig", true },
        .{ "frames-without-probes", "tools/p014_frame_fixture.zig", false },
        .{ "jump-tables", "tools/p014_jump_table_fixture.zig", true },
        .{ "jump-tables-without-probes", "tools/p014_jump_table_fixture.zig", false },
    }) |frames_kind| {
        const kind, const source, const has_probes = frames_kind;
        for ([_]std.Target.Query{ linux, macos }) |query| {
            const frames = b.addObject(.{
                .name = b.fmt("{s}-{t}", .{ kind, query.os_tag.? }),
                .root_module = b.createModule(.{
                    .root_source_file = b.path(source),
                    .target = b.resolveTargetQuery(query),
                    .optimize = .ReleaseFast,
                    .stack_check = has_probes,
                }),
            });
            addListing(b, gate_module, frames.name, llvm_objdump, &.{frames});
        }
    }

    // Functions for the decoder of x86 code, for processors for which LLVM
    // spells the same frames differently.
    var x86_objects: std.ArrayList(*std.Build.Step.Compile) = .empty;
    for ([_]struct { std.Target.Cpu.Arch, *const std.Target.Cpu.Model, std.builtin.OptimizeMode }{
        // They set the stack pointer with `lea`.
        .{ .x86_64, &std.Target.x86.cpu.atom, .ReleaseFast },
        .{ .x86_64, &std.Target.x86.cpu.bonnell, .ReleaseFast },
        .{ .x86_64, &std.Target.x86.cpu.atom, .Debug },
        .{ .x86_64, &std.Target.x86.cpu.x86_64, .ReleaseFast },
        .{ .x86_64, &std.Target.x86.cpu.x86_64_v3, .ReleaseSmall },
        .{ .x86, &std.Target.x86.cpu.atom, .ReleaseFast },
        .{ .x86, &std.Target.x86.cpu.i686, .ReleaseFast },
    }) |variant| {
        const architecture, const processor, const mode = variant;
        x86_objects.append(b.allocator, b.addObject(.{
            .name = b.fmt("x86-corpus-{t}-{s}-{t}", .{ architecture, processor.name, mode }),
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/p014_x86_corpus.zig"),
                .target = b.resolveTargetQuery(.{ .cpu_arch = architecture, .os_tag = .linux, .abi = .gnu, .cpu_model = .{ .explicit = processor } }),
                .optimize = mode,
                .stack_check = true,
            }),
        })) catch @panic("OOM");
    }
    addListing(b, gate_module, "x86-corpus", llvm_objdump, x86_objects.items);

    return &b.addRunArtifact(b.addTest(.{ .root_module = gate_module })).step;
}

/// What a decision of the concurrency driver, which can leave it to the
/// compiler, is as an option of a module.
fn isOn(decision: anytype) ?bool {
    return switch (decision) {
        .default => null,
        .on => true,
        .off => false,
    };
}

/// Lets `module` embed the machine code of `objects` as `name`. When there is no
/// disassembler or it cannot read them, the build fails with its message.
fn addListing(b: *std.Build, module: *std.Build.Module, name: []const u8, llvm_objdump: []const u8, objects: []const *std.Build.Step.Compile) void {
    const disassemble = b.addSystemCommand(&.{ llvm_objdump, "--disassemble", "--no-show-raw-insn" });
    for (objects) |object| disassemble.addFileArg(object.getEmittedBin());
    module.addAnonymousImport(name, .{ .root_source_file = disassemble.captureStdOut(.{ .basename = name }) });
}

/// The names of the tests in a source file of this repository.
fn testNames(b: *std.Build, path: []const u8) []const []const u8 {
    const source = b.build_root.handle.readFileAlloc(b.graph.io, path, b.allocator, .unlimited) catch |read_error|
        std.debug.panic("cannot read {s}: {t}", .{ path, read_error });
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const name_and_rest = std.mem.cutPrefix(u8, line, "test \"") orelse continue;
        const name = std.mem.cutSuffix(u8, name_and_rest, "\" {") orelse
            std.debug.panic("{s}: the name of a test must end its line: {s}", .{ path, line });
        names.append(b.allocator, name) catch @panic("OOM");
    }
    return names.items;
}

/// Register every regular file under each embedded zig-lib `entry` (relative to
/// the fork `zig_lib_dir`) as a content input of `tar_step`, so the archive it
/// produces is invalidated whenever any embedded file changes.
///
/// This is the build-integrity fix for the stale-embedded-std hazard: a `Run`
/// step's cache key otherwise contains only its argv strings and output
/// basename, so `tar -C <zig_lib_dir> std …` cache-HITS on a warm incremental
/// build even after the fork's `lib/std/**` is edited, re-embedding a stale
/// std. Zig's `addDirectoryArg` does not help — it hashes only the resolved
/// directory PATH string, not the tree's bytes — and the build `Cache` has no
/// directory-recursive hash primitive. The idiomatic content-hashing path is
/// per file: `Run.addFileInput` funnels each file through `Cache.Manifest`,
/// which stat-checks on the fast path and content-hashes on a stat mismatch —
/// the exact guarantee every other source file in the build already gets.
///
/// The collected paths are SORTED before registration: `Cache.addFileInner`
/// folds each input's prefix+sub-path into the manifest hash in the order
/// added, so an unsorted, filesystem-iteration-order list would make the key
/// unstable across builds and force a spurious re-tar every time. Sorting makes
/// the key order-independent, so a no-op rebuild reliably cache-hits.
///
/// A missing entry, or a total of zero files, is a hard build error: the
/// archive silently losing its content dependency is exactly the failure this
/// guards against.
fn registerEmbeddedZigLibContentInputs(
    b: *std.Build,
    tar_step: *std.Build.Step.Run,
    zig_lib_dir: []const u8,
    entries: []const []const u8,
) void {
    // This fork's std uses the `std.Io`-based filesystem API: directory and
    // walker operations take the build graph's `Io` instance.
    const io = b.graph.io;

    var absolute_files: std.ArrayList([]const u8) = .empty;
    defer absolute_files.deinit(b.allocator);

    for (entries) |entry| {
        const entry_absolute = b.pathJoin(&.{ zig_lib_dir, entry });

        // Most embedded entries are directories (`std`, `compiler_rt`, `c`,
        // `libc`, `include`); a few are single files (`compiler_rt.zig`,
        // `ubsan_rt.zig`, `fuzzer.zig`, `c.zig`). Try to open as a directory;
        // an `error.NotDir` means it is a plain file, which we register
        // directly. Any other open error is fatal — a missing embedded entry
        // must not silently drop out of the invalidation set.
        var entry_dir = std.Io.Dir.cwd().openDir(io, entry_absolute, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                absolute_files.append(b.allocator, entry_absolute) catch @panic("OOM");
                continue;
            },
            else => std.debug.panic(
                "embedded zig-lib input: cannot open entry '{s}': {s}",
                .{ entry_absolute, @errorName(err) },
            ),
        };
        defer entry_dir.close(io);

        var walker = entry_dir.walk(b.allocator) catch @panic("OOM");
        defer walker.deinit();
        while (walker.next(io) catch |err| {
            std.debug.panic(
                "embedded zig-lib input: walk of '{s}' failed: {s}",
                .{ entry_absolute, @errorName(err) },
            );
        }) |walk_entry| {
            if (walk_entry.kind != .file) continue;
            // `walk_entry.path` is relative to `entry_dir` and reuses the
            // walker's buffer across iterations, so `pathJoin` (which allocates
            // a fresh string) both anchors it to an absolute path and captures
            // a stable copy.
            absolute_files.append(b.allocator, b.pathJoin(&.{ entry_absolute, walk_entry.path })) catch @panic("OOM");
        }
    }

    if (absolute_files.items.len == 0) {
        std.debug.panic(
            "embedded zig-lib input: found zero files under '{s}' — the embedded archive would have no content dependency",
            .{zig_lib_dir},
        );
    }

    std.mem.sort([]const u8, absolute_files.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);

    for (absolute_files.items) |absolute_file| {
        tar_step.addFileInput(.{ .cwd_relative = absolute_file });
    }
}

/// Build a module exporting `files`: every `lib/**/*.zap` stdlib source with
/// its repo-relative path and full bytes, for the capability-not-OS-name audit
/// (`src/target_capability_audit.zig`). The lib tree is walked HERE (build.zig
/// runs on the host with filesystem access), each `.zap` copied into a
/// generated package and `@embedFile`'d, and a manifest source emitted. This
/// gives the audit the ACTUAL current stdlib with ZERO hand-maintained file
/// list — a new `lib/*.zap` is enumerated and audited automatically, so the
/// audit can never develop a silent hole.
///
/// The walk is sorted (deterministic build output) and copies each file under
/// a collision-free flattened name (`/` → `__`) inside the generated package,
/// while the manifest preserves the ORIGINAL repo-relative path for the audit's
/// diagnostics. A missing `lib/` dir is a hard build error: the audit losing
/// its input must never silently pass.
fn generateStdlibSourcesModule(b: *std.Build) *std.Build.Module {
    const wf = b.addWriteFiles();

    var rel_paths: std.ArrayList([]const u8) = .empty;
    defer rel_paths.deinit(b.allocator);

    // This fork's std uses the `std.Io`-based filesystem API: directory and
    // walker operations take the build graph's `Io` instance.
    const io = b.graph.io;
    const lib_root = b.pathFromRoot("lib");
    var dir = b.build_root.handle.openDir(io, "lib", .{ .iterate = true }) catch |err| {
        std.debug.panic("target-capability audit: cannot open stdlib dir '{s}': {s}", .{ lib_root, @errorName(err) });
    };
    defer dir.close(io);

    var walker = dir.walk(b.allocator) catch |err| {
        std.debug.panic("target-capability audit: cannot walk stdlib dir: {s}", .{@errorName(err)});
    };
    defer walker.deinit();
    while (walker.next(io) catch |err| {
        std.debug.panic("target-capability audit: stdlib walk failed: {s}", .{@errorName(err)});
    }) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".zap")) continue;
        // `entry.path` is relative to `lib/`; the repo-relative path is
        // `lib/<entry.path>` with forward slashes (walker yields OS-native
        // separators, normalized below for both the manifest and copy name).
        const normalized = b.dupe(entry.path);
        std.mem.replaceScalar(u8, normalized, std.fs.path.sep, '/');
        rel_paths.append(b.allocator, b.fmt("lib/{s}", .{normalized})) catch @panic("OOM");
    }

    if (rel_paths.items.len == 0) {
        std.debug.panic("target-capability audit: found zero lib/**/*.zap files under '{s}'", .{lib_root});
    }

    // Deterministic ordering so the generated manifest (and thus the test
    // binary) is reproducible across builds.
    std.mem.sort([]const u8, rel_paths.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);

    // Build the manifest source by string concatenation. (This fork's Zig 0.16
    // `ArrayList` has no `.writer()`, so we assemble with `appendSlice` and
    // `b.fmt` rather than a formatted writer.)
    var manifest: std.ArrayList(u8) = .empty;
    defer manifest.deinit(b.allocator);
    manifest.appendSlice(b.allocator,
        \\//! GENERATED by build.zig — the stdlib source manifest for the
        \\//! capability-not-OS-name audit. Do not edit by hand; it is
        \\//! regenerated from the `lib/**/*.zap` tree on every build.
        \\
        \\pub const StdlibFile = struct { path: []const u8, source: []const u8 };
        \\
        \\pub const files = [_]StdlibFile{
        \\
    ) catch @panic("OOM");
    for (rel_paths.items) |rel| {
        // Flatten the repo-relative path to a collision-free embed name inside
        // the generated package (e.g. `lib/io/mode.zap` → `lib_io_mode.zap`).
        const flat = b.dupe(rel);
        std.mem.replaceScalar(u8, flat, '/', '_');
        _ = wf.addCopyFile(b.path(rel), flat);
        manifest.appendSlice(b.allocator, b.fmt(
            "    .{{ .path = \"{s}\", .source = @embedFile(\"{s}\") }},\n",
            .{ rel, flat },
        )) catch @panic("OOM");
    }
    manifest.appendSlice(b.allocator, "};\n") catch @panic("OOM");

    const manifest_source = wf.add("stdlib_sources.zig", manifest.items);
    return b.createModule(.{ .root_source_file = manifest_source });
}

/// Apply the native compiler-backend linkage (the prebuilt
/// `libzap_compiler.a` object plus the Clang/LLD/LLVM static libraries)
/// to `root_module`. Shared by the `zap` executable and the
/// `src/main.zig` unit-test target so both link against an identical
/// native module graph and do not drift.
fn applyNativeCompilerLinkage(
    root_module: *std.Build.Module,
    llvm_lib_path: ?[]const u8,
    zig_compiler_lib_path: []const u8,
) void {
    root_module.addObjectFile(.{ .cwd_relative = zig_compiler_lib_path });

    const lib_path = llvm_lib_path orelse return;
    root_module.addLibraryPath(.{ .cwd_relative = lib_path });

    // Clang libraries from LLVM 21 (zig-bootstrap 0.16.0)
    const clang_libs = [_][]const u8{
        "clangFrontendTool",           "clangCodeGen",                "clangFrontend",
        "clangDriver",                 "clangSerialization",          "clangSema",
        "clangStaticAnalyzerFrontend", "clangStaticAnalyzerCheckers", "clangStaticAnalyzerCore",
        "clangAnalysis",               "clangASTMatchers",            "clangAST",
        "clangParse",                  "clangAPINotes",               "clangBasic",
        "clangEdit",                   "clangLex",                    "clangRewriteFrontend",
        "clangRewrite",                "clangCrossTU",                "clangIndex",
        "clangToolingCore",            "clangExtractAPI",             "clangSupport",
        "clangInstallAPI",
    };
    for (clang_libs) |lib_name| {
        root_module.linkSystemLibrary(lib_name, .{ .preferred_link_mode = .static });
    }

    const lld_libs = [_][]const u8{
        "lldMinGW", "lldELF", "lldCOFF", "lldWasm", "lldMachO", "lldCommon",
    };
    for (lld_libs) |lib_name| {
        root_module.linkSystemLibrary(lib_name, .{ .preferred_link_mode = .static });
    }

    // LLVM 21 libraries (zig-bootstrap 0.16.0)
    const llvm_libs = [_][]const u8{
        "LLVMWindowsManifest",         "LLVMXRay",                  "LLVMLibDriver",
        "LLVMDlltoolDriver",           "LLVMTelemetry",             "LLVMTextAPIBinaryReader",
        "LLVMCoverage",                "LLVMLineEditor",            "LLVMXCoreDisassembler",
        "LLVMXCoreCodeGen",            "LLVMXCoreDesc",             "LLVMXCoreInfo",
        "LLVMX86TargetMCA",            "LLVMX86Disassembler",       "LLVMX86AsmParser",
        "LLVMX86CodeGen",              "LLVMX86Desc",               "LLVMX86Info",
        "LLVMWebAssemblyDisassembler", "LLVMWebAssemblyAsmParser",  "LLVMWebAssemblyCodeGen",
        "LLVMWebAssemblyUtils",        "LLVMWebAssemblyDesc",       "LLVMWebAssemblyInfo",
        "LLVMVEDisassembler",          "LLVMVEAsmParser",           "LLVMVECodeGen",
        "LLVMVEDesc",                  "LLVMVEInfo",                "LLVMSystemZDisassembler",
        "LLVMSystemZAsmParser",        "LLVMSystemZCodeGen",        "LLVMSystemZDesc",
        "LLVMSystemZInfo",             "LLVMSPIRVCodeGen",          "LLVMSPIRVDesc",
        "LLVMSPIRVInfo",               "LLVMSPIRVAnalysis",         "LLVMSparcDisassembler",
        "LLVMSparcAsmParser",          "LLVMSparcCodeGen",          "LLVMSparcDesc",
        "LLVMSparcInfo",               "LLVMRISCVTargetMCA",        "LLVMRISCVDisassembler",
        "LLVMRISCVAsmParser",          "LLVMRISCVCodeGen",          "LLVMRISCVDesc",
        "LLVMRISCVInfo",               "LLVMPowerPCDisassembler",   "LLVMPowerPCAsmParser",
        "LLVMPowerPCCodeGen",          "LLVMPowerPCDesc",           "LLVMPowerPCInfo",
        "LLVMNVPTXCodeGen",            "LLVMNVPTXDesc",             "LLVMNVPTXInfo",
        "LLVMMSP430Disassembler",      "LLVMMSP430AsmParser",       "LLVMMSP430CodeGen",
        "LLVMMSP430Desc",              "LLVMMSP430Info",            "LLVMMipsDisassembler",
        "LLVMMipsAsmParser",           "LLVMMipsCodeGen",           "LLVMMipsDesc",
        "LLVMMipsInfo",                "LLVMLoongArchDisassembler", "LLVMLoongArchAsmParser",
        "LLVMLoongArchCodeGen",        "LLVMLoongArchDesc",         "LLVMLoongArchInfo",
        "LLVMLanaiDisassembler",       "LLVMLanaiCodeGen",          "LLVMLanaiAsmParser",
        "LLVMLanaiDesc",               "LLVMLanaiInfo",             "LLVMHexagonDisassembler",
        "LLVMHexagonCodeGen",          "LLVMHexagonAsmParser",      "LLVMHexagonDesc",
        "LLVMHexagonInfo",             "LLVMBPFDisassembler",       "LLVMBPFAsmParser",
        "LLVMBPFCodeGen",              "LLVMBPFDesc",               "LLVMBPFInfo",
        "LLVMAVRDisassembler",         "LLVMAVRAsmParser",          "LLVMAVRCodeGen",
        "LLVMAVRDesc",                 "LLVMAVRInfo",               "LLVMARMDisassembler",
        "LLVMARMAsmParser",            "LLVMARMCodeGen",            "LLVMARMDesc",
        "LLVMARMUtils",                "LLVMARMInfo",               "LLVMAMDGPUTargetMCA",
        "LLVMAMDGPUDisassembler",      "LLVMAMDGPUAsmParser",       "LLVMAMDGPUCodeGen",
        "LLVMAMDGPUDesc",              "LLVMAMDGPUUtils",           "LLVMAMDGPUInfo",
        "LLVMAArch64Disassembler",     "LLVMAArch64AsmParser",      "LLVMAArch64CodeGen",
        "LLVMAArch64Desc",             "LLVMAArch64Utils",          "LLVMAArch64Info",
        "LLVMOrcDebugging",            "LLVMOrcJIT",                "LLVMWindowsDriver",
        "LLVMMCJIT",                   "LLVMJITLink",               "LLVMInterpreter",
        "LLVMExecutionEngine",         "LLVMRuntimeDyld",           "LLVMOrcTargetProcess",
        "LLVMOrcShared",               "LLVMDWP",                   "LLVMDWARFCFIChecker",
        "LLVMDebugInfoLogicalView",    "LLVMOption",                "LLVMObjCopy",
        "LLVMMCA",                     "LLVMMCDisassembler",        "LLVMLTO",
        "LLVMFrontendOpenACC",         "LLVMFrontendHLSL",          "LLVMFrontendDriver",
        "LLVMExtensions",              "LLVMPasses",                "LLVMHipStdPar",
        "LLVMCoroutines",              "LLVMCFGuard",               "LLVMipo",
        "LLVMInstrumentation",         "LLVMVectorize",             "LLVMSandboxIR",
        "LLVMLinker",                  "LLVMFrontendOpenMP",        "LLVMFrontendDirective",
        "LLVMFrontendAtomic",          "LLVMFrontendOffloading",    "LLVMObjectYAML",
        "LLVMDWARFLinkerParallel",     "LLVMDWARFLinkerClassic",    "LLVMDWARFLinker",
        "LLVMGlobalISel",              "LLVMMIRParser",             "LLVMAsmPrinter",
        "LLVMSelectionDAG",            "LLVMCodeGen",               "LLVMTarget",
        "LLVMObjCARCOpts",             "LLVMCodeGenTypes",          "LLVMCGData",
        "LLVMIRPrinter",               "LLVMInterfaceStub",         "LLVMFileCheck",
        "LLVMFuzzMutate",              "LLVMScalarOpts",            "LLVMInstCombine",
        "LLVMAggressiveInstCombine",   "LLVMTransformUtils",        "LLVMBitWriter",
        "LLVMAnalysis",                "LLVMProfileData",           "LLVMSymbolize",
        "LLVMDebugInfoBTF",            "LLVMDebugInfoPDB",          "LLVMDebugInfoMSF",
        "LLVMDebugInfoCodeView",       "LLVMDebugInfoGSYM",         "LLVMDebugInfoDWARF",
        "LLVMDebugInfoDWARFLowLevel",  "LLVMObject",                "LLVMTextAPI",
        "LLVMMCParser",                "LLVMIRReader",              "LLVMAsmParser",
        "LLVMMC",                      "LLVMBitReader",             "LLVMFuzzerCLI",
        "LLVMCore",                    "LLVMRemarks",               "LLVMBitstreamReader",
        "LLVMBinaryFormat",            "LLVMTargetParser",          "LLVMSupport",
        "LLVMDemangle",
    };
    for (llvm_libs) |lib_name| {
        root_module.linkSystemLibrary(lib_name, .{ .preferred_link_mode = .static });
    }

    root_module.linkSystemLibrary("z", .{});
    root_module.linkSystemLibrary("zstd", .{});
    root_module.linkSystemLibrary("c++", .{ .use_pkg_config = .no });
}

fn pathExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}
