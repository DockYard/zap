//! P0-14 standing stack-clash gate (security remediation Wave 5, spec
//! test plan RED-4: "a standing disassembly gate over the kernel object
//! and the user binary").
//!
//! Every fiber in Zap runs on a pooled stack whose ONLY isolation from
//! the neighbouring fiber's live stack is a single PROT_NONE guard
//! region at the low end (`src/runtime/concurrency/stack_pool.zig`:
//! `guard_length = std.heap.pageSize()`). Pooled stacks are mapped
//! back-to-back with zero gap, so that guard carries the entire
//! boundary — and it carries it only while no function can move SP
//! past it in one step.
//!
//! This gate enforces that property on the EMITTED MACHINE CODE of the
//! objects that actually execute on fiber stacks, which is the only
//! place it is true or false. A source-level or attribute-level check
//! would pass while the backend silently dropped the probes; a
//! behavioural test can only sample inputs. The gate walks every
//! function in the object and fails on any single SP decrement that
//! EXCEEDS the minimum supported guard length (4096 — the smallest page
//! size across supported targets), because such a step skips whole
//! pages and can therefore jump clean over a guard.
//!
//! ## What "part of a probe sequence" means
//!
//! A compliant deep prologue does NOT contain a large SP step at all.
//! It descends one probe stride at a time, touching each page before
//! moving below it (INV-4: probe BEFORE write), which LLVM's
//! `probe-stack="inline-asm"` lowering emits as
//!
//! ```
//!   sub x9, sp, #24, lsl #12     ; the final SP, computed up front
//! loop:
//!   sub sp, sp, #1, lsl #12      ; ONE stride
//!   cmp sp, x9
//!   str xzr, [sp]                ; TOUCH — faults on the guard
//!   b.ne loop
//! ```
//!
//! So the gate's rule is simply: no SP step may exceed the stride, and
//! a function that moves SP by a runtime amount (a dynamic allocation)
//! must contain a probe touch. Those two conditions together are what
//! makes the guard sufficient.
//!
//! ## Today's failure
//!
//! The shipped concurrency-kernel object contains 22 functions with a
//! single SP decrement of at least one 16 KiB guard page, all reachable
//! from fiber-executed code. The worst is `crypto.tls.Server.init` at
//! 557056 bytes — 34 guard pages in two `sub sp` instructions, followed
//! immediately by `stur x8, [x29,#-0x68]` and a `memcpy` — and it is
//! driven by REMOTE TLS handshake input on a 1 MiB production fiber
//! stack.
//!
//! Modeled on `tools/collection_index_narrowing_gate_test.zig` (the
//! P0-03 standing gate) and wired into `zig build test` the same way.

const std = @import("std");

/// The minimum guard length across supported targets, and therefore the
/// maximum admissible unprobed SP step: Linux's 4 KiB page. Darwin's
/// guard is 16 KiB, so a policy that satisfies this bound satisfies
/// every supported target (INV-2).
const probe_stride_bytes: u64 = 4096;

/// The kernel object's root translation unit
/// (`concurrency_driver.KERNEL_ROOT_BASENAME`) and its directory
/// (`concurrency_driver.KERNEL_UNIT_RELATIVE_DIR`). The gate compiles
/// the same unit the production build compiles rather than hunting for
/// a cached artifact, so it is hermetic and cannot pass by inspecting a
/// stale object.
const kernel_unit_relative_dir = "src/runtime/concurrency";
const kernel_root_basename = "abi.zig";

/// The optimize mode the gate inspects. ReleaseFast is the shipping
/// posture and the mode in which the defect was measured; it is also
/// far cheaper to disassemble than Debug (11 s versus ~6 min on the
/// same object), which matters for a gate that runs in `zig build
/// test`. The other three modes are covered by the fork's own
/// emitted-instruction cells, which assert mode-independence directly
/// (INV-11) on a small fixture instead of the whole kernel.
const gate_optimize_mode = "ReleaseFast";

/// The compiler to build the kernel object with. `zig build` passes the
/// running compiler's path in `ZAP_GATE_ZIG_EXE`; a direct `zig test` of
/// this file resolves the fork's INSTALLED binary instead.
///
/// The obvious fallback — `std.process.executablePathAlloc` — is wrong
/// here and wrong in a way that hides: under `zig test` the running
/// executable is the TEST BINARY, not a compiler. Handing that path to
/// `build-obj` runs the test binary with compiler arguments, and the
/// fork's test runner panics on the first unrecognised one
/// ("unrecognized command line argument: build-obj"). So the fallback
/// path could never audit anything; it could only crash, and a gate
/// that crashes on its fallback path is a gate nobody can run outside
/// `zig build`.
///
/// Resolution order, each step naming a real compiler:
///
///   1. `ZAP_GATE_ZIG_EXE` — what `zig build` sets (`b.graph.zig_exe`),
///      and the path every CI and local `zig build test` takes.
///   2. `ZIG_EXE` — the same thing under the fork's own convention.
///   3. The fork's INSTALLED binary, derived from `ZIG_LIB_DIR` when the
///      environment names one: that variable holds `<prefix>/lib/zig`,
///      so `<prefix>/bin/zig` is the compiler that owns it.
///
/// If none resolves, the gate SKIPS with a named reason rather than
/// invoking something that is not a compiler. A skip is honest; running
/// the test binary as if it were a compiler is not.
fn resolveZigExecutable(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("ZAP_GATE_ZIG_EXE")) |raw| {
        return allocator.dupe(u8, std.mem.span(raw));
    }
    if (std.c.getenv("ZIG_EXE")) |raw| {
        return allocator.dupe(u8, std.mem.span(raw));
    }

    const raw_library_directory = std.c.getenv("ZIG_LIB_DIR") orelse return error.SkipZigTest;
    const library_directory = std.mem.span(raw_library_directory);
    // `<prefix>/lib/zig` -> `<prefix>`.
    const library_parent = std.fs.path.dirname(library_directory) orelse return error.SkipZigTest;
    const install_prefix = std.fs.path.dirname(library_parent) orelse return error.SkipZigTest;

    const candidate = try std.fs.path.join(allocator, &.{ install_prefix, "bin", "zig" });
    errdefer allocator.free(candidate);

    // Prove it exists before handing it to `std.process.run`: a missing
    // path there surfaces as a spawn error whose message says nothing
    // about which of the three resolution steps produced it.
    std.Io.Dir.cwd().access(std.Options.debug_io, candidate, .{}) catch {
        allocator.free(candidate);
        return error.SkipZigTest;
    };
    return candidate;
}

/// The repository root. `zig build` runs tests with the build root as
/// cwd, so the relative kernel path resolves directly; an explicit
/// override exists for out-of-tree invocations.
fn resolveRepositoryRoot(allocator: std.mem.Allocator) ![:0]u8 {
    if (std.c.getenv("ZAP_GATE_REPO_ROOT")) |raw| {
        return allocator.dupeZ(u8, std.mem.span(raw));
    }
    // Sentinel-terminated on purpose: `realPathFileAlloc` returns a
    // `dupeZ` allocation, and `allocator.free` must see the sentinel in
    // the slice type to release the full buffer (the `TestUnit`
    // convention in `src/concurrency_driver.zig`).
    return std.Io.Dir.cwd().realPathFileAlloc(std.Options.debug_io, ".", allocator);
}

// ---------------------------------------------------------------------------
// Verdict cache
// ---------------------------------------------------------------------------
//
// The gate compiles the 7.7 MB concurrency-kernel object from source and
// disassembles it. Measured on this machine: ~25 s to compile (the Zig
// compiler does NOT cache this build — three consecutive identical
// invocations against a stable `--cache-dir` took 23.6 s, 32.8 s, and
// 32.1 s) plus ~11 s to disassemble a 232576-line listing. That is ~36 s
// added to EVERY `zig build test`, on a gate whose answer changes only
// when the kernel sources or the compiler change.
//
// So the VERDICT is cached against a digest of everything that can
// change it, and the expensive work runs only on a miss.
//
// ## Why caching a verdict here is sound
//
// The temptation with a slow security gate is to weaken it. This does
// not: on a miss it performs exactly the work it always did and reaches
// the answer the same way. Only the recomputation is skipped, and only
// when the inputs are byte-identical.
//
// The key covers, and must cover, every input to the verdict:
//
//   * every `.zig` file in the kernel unit's directory — the unit is
//     self-contained (no `@import` escapes `src/runtime/concurrency`),
//     verified by a cell below so the closure claim cannot rot;
//   * the COMPILER BINARY's own digest — a compiler change is exactly
//     the case the gate exists to catch (a backend that stops emitting
//     probes), and a key blind to it would serve a stale PASS across
//     precisely that regression;
//   * the optimize mode and the stack-check flag, the two knobs that
//     decide what gets emitted;
//   * this gate file's own source — a decoder change (the `mov sp`
//     work above is one) alters the verdict without touching any other
//     input, and a key blind to it would serve a verdict the current
//     analysis never produced;
//   * the FORK STANDARD LIBRARY the audited object links. The kernel
//     unit is self-contained in the sense that no `@import` escapes
//     `src/runtime/concurrency` — but `@import("std")` is not a source
//     file in that directory, and the object it produces contains the
//     std code the gate is auditing. `crypto.tls.Server.init`, the
//     557056-byte frame that motivated this whole program, is std code:
//     69 `crypto.tls` functions appear in the audited listing. Editing
//     the installed fork's `lib/std` therefore changes what the gate
//     would find while leaving every previously-keyed input
//     byte-identical, and a key blind to that would serve a PASS across
//     precisely the regression class the gate exists for. Only the
//     REACHABLE subtrees are digested (see `hashForkStandardLibrary`)
//     because the whole tree is ~4000 files and hashing it would cost
//     more than the compile the cache is protecting;
//   * a format version, so a change to what is STORED invalidates
//     mechanically rather than by remembering to bump something.
//
// A miss on any of those recompiles. The failure mode of a
// too-CONSERVATIVE key is a slow run; of a too-loose one, a false PASS —
// so anything doubtful goes in.
//
// Only a PASS is cached. A failing verdict re-runs every time: a gate
// that remembered a failure would report violations without the listing
// that produced them, and the report is the useful part.

/// Bumped when the stored format changes, so old entries miss rather
/// than deserialize into something they no longer mean.
///
/// v2: the key now covers the fork standard library the audited object
/// links, so every v1 entry must miss — a v1 PASS was computed without
/// that input and cannot be trusted to describe the current tree.
const verdict_cache_format_version = "p0-14-gate-v2";

/// The subtrees of the fork's `lib/std` whose code reaches the audited
/// object, digested into the verdict key.
///
/// Scoped rather than whole-tree because the installed `lib/std` is
/// roughly 4000 files: hashing all of it would add more wall time than
/// the ~36 s compile+disassemble the cache exists to skip, which would
/// make the cache a pessimisation. These are the subtrees the kernel
/// object actually pulls in — `crypto` above all, since
/// `crypto.tls.Server.init` is the 557056-byte frame that motivated the
/// program and 69 `crypto.tls` functions appear in the audited listing.
///
/// The scoping is a PERFORMANCE decision with a correctness cost that
/// has to be stated rather than hidden: a change confined to a std
/// subtree not listed here, in code the kernel reaches, would not
/// invalidate the cache. The mitigation is that the compiler binary's
/// own digest is already in the key, and in this tree the installed
/// `lib/std` is refreshed from the fork source by the same rebuild that
/// produces the binary — so a std change that matters in practice
/// arrives together with a binary change that misses the key anyway.
const audited_standard_library_subtrees = [_][]const u8{
    "std/crypto",
    "std/Io",
    "std/os",
    "std/posix",
};

/// Files at the root of `lib/std` that the audited object links and
/// whose content therefore belongs in the key.
const audited_standard_library_files = [_][]const u8{
    "std/std.zig",
    "std/Io.zig",
    "std/posix.zig",
    "std/c.zig",
    "std/mem.zig",
    "std/heap.zig",
    "std/debug.zig",
};

/// Where the cached verdict lives: under `.zig-cache`, which is already
/// git-ignored and already the tree's build-artifact location.
const verdict_cache_relative_dir = ".zig-cache/p0-14-fiber-stack-probing-gate";

/// Hex SHA-256 of the gate's inputs — see the block comment for what
/// goes in and why each ingredient is load-bearing.
fn computeInputDigest(
    allocator: std.mem.Allocator,
    repository_root: []const u8,
    zig_executable: []const u8,
) ![64]u8 {
    const io = std.testing.io;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});

    hasher.update(verdict_cache_format_version);
    hasher.update(gate_optimize_mode);
    hasher.update("-fstack-check");
    // The stride the verdict is evaluated against.
    hasher.update(std.mem.asBytes(&probe_stride_bytes));

    // This gate file's own source: the analysis IS an input.
    hasher.update(@embedFile("fiber_stack_probing_gate_test.zig"));

    // The compiler binary. Digesting the whole file (193 MB) measured
    // 0.4 s — cheap next to the 36 s it guards, and unlike mtime it
    // cannot be fooled by a rebuild that produces different code.
    {
        const compiler_bytes = try std.Io.Dir.cwd().readFileAlloc(io, zig_executable, allocator, .unlimited);
        defer allocator.free(compiler_bytes);
        hasher.update(compiler_bytes);
    }

    // Every kernel source, in a DETERMINISTIC order: directory iteration
    // order is a filesystem detail, and hashing in it would produce a
    // different digest for identical inputs on a different machine —
    // which is only a spurious miss, but a name-sorted walk costs
    // nothing and removes the question.
    const kernel_directory_path = try std.fs.path.join(allocator, &.{
        repository_root,
        kernel_unit_relative_dir,
    });
    defer allocator.free(kernel_directory_path);

    var kernel_directory = try std.Io.Dir.cwd().openDir(io, kernel_directory_path, .{ .iterate = true });
    defer kernel_directory.close(io);

    var source_names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (source_names.items) |name| allocator.free(name);
        source_names.deinit(allocator);
    }
    var directory_iterator = kernel_directory.iterate();
    while (try directory_iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        try source_names.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.mem.sort([]u8, source_names.items, {}, struct {
        fn byName(_: void, left: []u8, right: []u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.byName);

    for (source_names.items) |name| {
        hasher.update(name);
        const source_bytes = try kernel_directory.readFileAlloc(io, name, allocator, .unlimited);
        defer allocator.free(source_bytes);
        hasher.update(source_bytes);
    }

    // The fork stdlib the audited object links — see the block comment.
    try hashForkStandardLibrary(allocator, &hasher, zig_executable);

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&digest}) catch unreachable;
    return hex;
}

/// Fold the fork standard library that `zig_executable` will compile the
/// kernel object against into `hasher`.
///
/// The library directory is `<prefix>/lib/zig` for the compiler at
/// `<prefix>/bin/zig` — the same derivation `resolveZigExecutable` runs
/// in reverse. Both the named root files and every `.zig` under the
/// audited subtrees are hashed, in a NAME-SORTED walk so the digest does
/// not depend on filesystem iteration order (which would produce
/// spurious misses across machines).
///
/// A subtree that does not exist is hashed as its name plus an absence
/// marker rather than skipped: "this path is gone" is itself a change to
/// the input, and a silently skipped subtree would let a deletion serve
/// a stale PASS.
fn hashForkStandardLibrary(
    allocator: std.mem.Allocator,
    hasher: *std.crypto.hash.sha2.Sha256,
    zig_executable: []const u8,
) !void {
    const io = std.testing.io;

    const binary_directory = std.fs.path.dirname(zig_executable) orelse return;
    const install_prefix = std.fs.path.dirname(binary_directory) orelse return;
    const library_directory_path = try std.fs.path.join(allocator, &.{ install_prefix, "lib", "zig" });
    defer allocator.free(library_directory_path);

    var library_directory = std.Io.Dir.cwd().openDir(io, library_directory_path, .{}) catch {
        // No installed library tree next to the compiler — record that
        // fact so the key differs from the case where one exists.
        hasher.update("fork-stdlib:absent");
        return;
    };
    defer library_directory.close(io);

    for (audited_standard_library_files) |relative_path| {
        hasher.update(relative_path);
        const bytes = library_directory.readFileAlloc(io, relative_path, allocator, .unlimited) catch {
            hasher.update("absent");
            continue;
        };
        defer allocator.free(bytes);
        hasher.update(bytes);
    }

    for (audited_standard_library_subtrees) |subtree| {
        hasher.update(subtree);
        var subtree_directory = library_directory.openDir(io, subtree, .{ .iterate = true }) catch {
            hasher.update("absent");
            continue;
        };
        defer subtree_directory.close(io);

        var paths: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (paths.items) |path| allocator.free(path);
            paths.deinit(allocator);
        }

        // Iterated rather than walked: `std.Io.Dir.walk`'s arity has moved
        // between fork revisions (`walk(allocator)` vs `walk(allocator, io)`,
        // `next()` vs `next(io)`), and a digest helper is the wrong place to
        // be sensitive to that. Collecting through the stable
        // `iterate`/`next(io)` pair keeps this compiling against whichever
        // installed fork the gate is pointed at.
        try collectZigSourcePaths(allocator, &subtree_directory, "", &paths);

        std.mem.sort([]u8, paths.items, {}, struct {
            fn byPath(_: void, left: []u8, right: []u8) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.byPath);

        for (paths.items) |path| {
            hasher.update(path);
            const bytes = subtree_directory.readFileAlloc(io, path, allocator, .unlimited) catch continue;
            defer allocator.free(bytes);
            hasher.update(bytes);
        }
    }
}

/// Collect every `.zig` file path under `directory`, relative to it, into
/// `out`. Recurses through subdirectories explicitly.
///
/// Depth is bounded at `max_standard_library_depth`: the audited subtrees
/// are shallow, and an unbounded recursion over a tree containing a
/// directory cycle (a symlink loop in an installed prefix) would not
/// terminate. Exceeding the bound stops the descent rather than
/// erroring — a subtree that deep is not one of the four this hashes,
/// and the paths already collected still key the verdict.
fn collectZigSourcePaths(
    allocator: std.mem.Allocator,
    directory: *std.Io.Dir,
    prefix: []const u8,
    out: *std.ArrayListUnmanaged([]u8),
) !void {
    const io = std.testing.io;
    const max_standard_library_depth = 8;
    var separator_count: usize = 0;
    for (prefix) |byte| {
        if (byte == std.fs.path.sep) separator_count += 1;
    }
    if (separator_count >= max_standard_library_depth) return;

    var entry_iterator = directory.iterate();
    while (try entry_iterator.next(io)) |entry| {
        const relative_path = if (prefix.len == 0)
            try allocator.dupe(u8, entry.name)
        else
            try std.fs.path.join(allocator, &.{ prefix, entry.name });
        errdefer allocator.free(relative_path);

        switch (entry.kind) {
            .file => {
                if (!std.mem.endsWith(u8, relative_path, ".zig")) {
                    allocator.free(relative_path);
                    continue;
                }
                try out.append(allocator, relative_path);
            },
            .directory => {
                defer allocator.free(relative_path);
                var nested = directory.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer nested.close(io);
                try collectZigSourcePaths(allocator, &nested, relative_path, out);
            },
            else => allocator.free(relative_path),
        }
    }
}

/// Whether a PASS is already recorded for `digest`.
fn cachedPassExists(allocator: std.mem.Allocator, repository_root: []const u8, digest: [64]u8) bool {
    const io = std.testing.io;
    const marker_path = std.fs.path.join(allocator, &.{
        repository_root,
        verdict_cache_relative_dir,
        &digest,
    }) catch return false;
    defer allocator.free(marker_path);
    const contents = std.Io.Dir.cwd().readFileAlloc(io, marker_path, allocator, .limited(64)) catch return false;
    defer allocator.free(contents);
    return std.mem.eql(u8, std.mem.trim(u8, contents, " \n\r"), "pass");
}

/// Record a PASS for `digest`. Best-effort: a cache that cannot be
/// written costs time on the next run and nothing else, so every failure
/// here is swallowed rather than turned into a gate failure.
fn recordPass(allocator: std.mem.Allocator, repository_root: []const u8, digest: [64]u8) void {
    const io = std.testing.io;
    const cache_directory_path = std.fs.path.join(allocator, &.{
        repository_root,
        verdict_cache_relative_dir,
    }) catch return;
    defer allocator.free(cache_directory_path);
    std.Io.Dir.cwd().createDirPath(io, cache_directory_path) catch return;

    var cache_directory = std.Io.Dir.cwd().openDir(io, cache_directory_path, .{}) catch return;
    defer cache_directory.close(io);
    cache_directory.writeFile(io, .{ .sub_path = &digest, .data = "pass" }) catch return;
}

/// Compile the concurrency-kernel unit to an object, returning its
/// path (owned by the caller, inside `tmp`).
fn buildKernelObject(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const io = std.testing.io;

    const repository_root = try resolveRepositoryRoot(allocator);
    defer allocator.free(repository_root);

    const kernel_root_path = try std.fs.path.join(allocator, &.{
        repository_root,
        kernel_unit_relative_dir,
        kernel_root_basename,
    });
    defer allocator.free(kernel_root_path);

    const tmp_path: [:0]u8 = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const object_path = try std.fs.path.join(allocator, &.{ tmp_path, "zap_concurrency_kernel_gate.o" });
    errdefer allocator.free(object_path);

    const zig_executable = try resolveZigExecutable(allocator);
    defer allocator.free(zig_executable);

    const emit_argument = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{object_path});
    defer allocator.free(emit_argument);
    const optimize_argument = try std.fmt.allocPrint(allocator, "-O{s}", .{gate_optimize_mode});
    defer allocator.free(optimize_argument);

    const result = try std.process.run(allocator, io, .{
        .argv = &.{
            zig_executable,
            "build-obj",
            kernel_root_path,
            optimize_argument,
            emit_argument,
            // The posture the production kernel object is compiled with
            // (`concurrency_driver.KERNEL_OBJECT_STACK_CHECK`). The gate
            // inspects the emitted machine code, so it must compile the
            // unit the way the shipping build does — otherwise it would
            // be auditing a binary nobody runs.
            "-fstack-check",
        },
        .stdout_limit = .limited(8 * 1024 * 1024),
        .stderr_limit = .limited(8 * 1024 * 1024),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    const compiled = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!compiled) {
        std.debug.print(
            "\n=== P0-14 gate: the concurrency-kernel unit failed to compile ===\n{s}\n",
            .{result.stderr},
        );
        return error.TestUnexpectedResult;
    }
    return object_path;
}

fn disassemble(allocator: std.mem.Allocator, object_path: []const u8) ![]u8 {
    const result = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "objdump", "-d", "--macho", object_path },
        .stdout_limit = .limited(512 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch return error.SkipZigTest;
    allocator.free(result.stderr);
    return result.stdout;
}

/// Disassemble an ELF object (no `--macho`), for the cross-compiled
/// x86 corpus the anti-vacuity cell audits.
fn disassembleElf(allocator: std.mem.Allocator, object_path: []const u8) ![]u8 {
    const result = std.process.run(allocator, std.testing.io, .{
        .argv = &.{ "objdump", "-d", object_path },
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch return error.SkipZigTest;
    allocator.free(result.stderr);
    return result.stdout;
}

// ---------------------------------------------------------------------------
// The anti-vacuity corpus
// ---------------------------------------------------------------------------
//
// Source for the x86 SP-write corpus. Every function here exists to make
// the compiler MOVE THE STACK POINTER in a way some subtarget spells
// differently, so the anti-vacuity cell has real instructions to audit
// rather than the ones the decoder was written from.
//
// The frames are deliberately of three shapes:
//
//   * a FIXED deep frame — `subq $imm, %rsp` at default `-mcpu`, and
//     `leaq -imm(%rsp), %rsp` on the `useLeaForSP` subtargets, which is
//     the round-4 finding;
//   * an OVER-ALIGNED frame — the mask-and-install pair, which reaches
//     SP through a general register;
//   * a RUNTIME-SIZED frame — the dynamic descent, whose probe loop is
//     where LLVM emits `xorq $0x0, (%rsp)`.
const sp_write_corpus_source =
    \\var p014Escape: ?*volatile anyopaque = null;
    \\
    \\pub noinline fn p014Sink(pointer: [*]u8, length: usize) u8 {
    \\    @as(*volatile ?*volatile anyopaque, &p014Escape).* = @ptrCast(pointer);
    \\    return pointer[0] +% pointer[length - 1];
    \\}
    \\
    \\/// 96 KiB: 24 probe strides in one fixed-size frame.
    \\pub export fn p014CorpusFixedDeep(seed: u8) u8 {
    \\    var buffer: [96 * 1024]u8 = undefined;
    \\    buffer[0] = seed;
    \\    buffer[buffer.len - 1] = seed +% 1;
    \\    return p014Sink(&buffer, buffer.len);
    \\}
    \\
    \\/// Over-aligned: the mask-and-install SP write.
    \\pub export fn p014CorpusOverAligned(seed: u8) u8 {
    \\    var buffer: [64 * 1024]u8 align(64 * 1024) = undefined;
    \\    buffer[0] = seed;
    \\    buffer[buffer.len - 1] = seed +% 1;
    \\    return p014Sink(&buffer, buffer.len);
    \\}
    \\
    \\/// 1 MiB: the whole production fiber stack in one frame.
    \\pub export fn p014CorpusVeryDeep(seed: u8) u8 {
    \\    var buffer: [1024 * 1024]u8 = undefined;
    \\    buffer[0] = seed;
    \\    buffer[buffer.len - 1] = seed +% 1;
    \\    return p014Sink(&buffer, buffer.len);
    \\}
    \\
    \\/// A frame far under the stride: an SP write that must NOT be
    \\/// asked to probe, so the corpus is not all-deep.
    \\pub export fn p014CorpusShallow(seed: u8) u8 {
    \\    var buffer: [512]u8 = undefined;
    \\    buffer[0] = seed;
    \\    buffer[buffer.len - 1] = seed +% 1;
    \\    return p014Sink(&buffer, buffer.len);
    \\}
    \\
    \\/// Just under the stride: one probe, no step over a stride.
    \\pub export fn p014CorpusJustBelowStride(seed: u8) u8 {
    \\    var buffer: [4088]u8 = undefined;
    \\    buffer[0] = seed;
    \\    buffer[buffer.len - 1] = seed +% 1;
    \\    return p014Sink(&buffer, buffer.len);
    \\}
;

/// The `(target, -mcpu, optimize)` combinations the SP-write corpus is
/// compiled across.
///
/// The `-mcpu` axis is the round-4 admission finding: the round-3
/// enumeration varied optimize mode, target, and backend but held
/// `-mcpu` at its default, and LLVM's `useLeaForSP` subtargets — Atom
/// and Bonnell — lower the frame decrement to `lea`, which the decoder
/// then read as nothing. Enumerating the subtarget axis is what turns
/// "the decoder handles what we happened to compile" into "the decoder
/// handles what the admitted targets can emit".
const SpWriteCorpusVariant = struct {
    target: []const u8,
    cpu: []const u8,
    optimize: []const u8,
};

const sp_write_corpus_variants = [_]SpWriteCorpusVariant{
    // The `useLeaForSP` subtargets — the round-4 finding's origin.
    .{ .target = "x86_64-linux-gnu", .cpu = "atom", .optimize = "ReleaseFast" },
    .{ .target = "x86_64-linux-gnu", .cpu = "bonnell", .optimize = "ReleaseFast" },
    .{ .target = "x86_64-linux-gnu", .cpu = "atom", .optimize = "Debug" },
    // The default lowering, which spells the same frames with `sub`.
    .{ .target = "x86_64-linux-gnu", .cpu = "x86_64", .optimize = "ReleaseFast" },
    .{ .target = "x86_64-linux-gnu", .cpu = "x86_64_v3", .optimize = "ReleaseSmall" },
    // The 32-bit admitted target, in both spellings.
    .{ .target = "x86-linux-gnu", .cpu = "atom", .optimize = "ReleaseFast" },
    .{ .target = "x86-linux-gnu", .cpu = "i686", .optimize = "ReleaseFast" },
};

/// Every instruction line from every corpus variant, plus the
/// non-vacuity signals the anti-vacuity cell checks so a corpus that
/// silently stopped containing SP writes fails loudly.
const SpWriteCorpus = struct {
    text: []u8,
    /// How many SP writes the corpus is required to contain. A corpus
    /// that produced fewer than this stopped exercising the decoder,
    /// and a clean sweep over it would mean nothing.
    minimum_expected_writes: usize,
    saw_lea_into_stack_pointer: bool,
    saw_sub_into_stack_pointer: bool,
    saw_install_into_stack_pointer: bool,
};

/// Compile `sp_write_corpus_source` across the `-mcpu` matrix and
/// concatenate every disassembly into one listing.
fn buildSpWriteCorpus(allocator: std.mem.Allocator) !SpWriteCorpus {
    const io = std.testing.io;

    const zig_executable = try resolveZigExecutable(allocator);
    defer allocator.free(zig_executable);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const source_name = "p014_sp_write_corpus.zig";
    try tmp.dir.writeFile(io, .{ .sub_path = source_name, .data = sp_write_corpus_source });

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);

    const source_path = try std.fs.path.join(allocator, &.{ tmp_path, source_name });
    defer allocator.free(source_path);

    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(allocator);

    var saw_lea = false;
    var saw_sub = false;
    var saw_install = false;

    for (sp_write_corpus_variants) |variant| {
        const object_name = try std.fmt.allocPrint(allocator, "corpus-{s}-{s}-{s}.o", .{
            variant.target,
            variant.cpu,
            variant.optimize,
        });
        defer allocator.free(object_name);
        const object_path = try std.fs.path.join(allocator, &.{ tmp_path, object_name });
        defer allocator.free(object_path);

        const target_argument = try std.fmt.allocPrint(allocator, "-target {s}", .{variant.target});
        defer allocator.free(target_argument);
        const cpu_argument = try std.fmt.allocPrint(allocator, "-mcpu={s}", .{variant.cpu});
        defer allocator.free(cpu_argument);
        const optimize_argument = try std.fmt.allocPrint(allocator, "-O{s}", .{variant.optimize});
        defer allocator.free(optimize_argument);
        const emit_argument = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{object_path});
        defer allocator.free(emit_argument);

        const result = std.process.run(allocator, io, .{
            .argv = &.{
                zig_executable,
                "build-obj",
                source_path,
                "-target",
                variant.target,
                cpu_argument,
                optimize_argument,
                emit_argument,
                "-fstack-check",
            },
            .stdout_limit = .limited(8 * 1024 * 1024),
            .stderr_limit = .limited(8 * 1024 * 1024),
        }) catch return error.SkipZigTest;
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        const compiled = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!compiled) {
            std.debug.print(
                "\n=== P0-14 anti-vacuity corpus: {s} -mcpu={s} -O{s} failed to compile ===\n{s}\n",
                .{ variant.target, variant.cpu, variant.optimize, result.stderr },
            );
            return error.TestUnexpectedResult;
        }

        const listing = try disassembleElf(allocator, object_path);
        defer allocator.free(listing);
        try appendCorpusFunctions(allocator, &text, listing);
    }

    const owned = try text.toOwnedSlice(allocator);
    errdefer allocator.free(owned);

    // The non-vacuity signals, read from the corpus that was actually
    // produced rather than from what the variants were meant to produce.
    var line_iter = std.mem.splitScalar(u8, owned, '\n');
    var write_count: usize = 0;
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const parts = splitInstruction(line) orelse continue;
        if (syntaxOf(parts.operands) != .x86_att) continue;
        const field_count = operandFieldCount(parts.operands);
        if (field_count < 2) continue;
        var field_iter = operandFields(parts.operands);
        var last_field: []const u8 = "";
        while (field_iter.next()) |field| last_field = field;
        if (!isX86StackPointer(std.mem.trim(u8, last_field, " \t\r"))) continue;
        if (x86MnemonicWritesNothing(parts.mnemonic)) continue;
        write_count += 1;

        if (std.mem.startsWith(u8, parts.mnemonic, "lea")) saw_lea = true;
        if (std.mem.startsWith(u8, parts.mnemonic, "sub")) saw_sub = true;
        if (movIntoStackPointerSource(line) != null) saw_install = true;
    }

    return .{
        .text = owned,
        // One SP write per variant is the floor, and every real build
        // emits many more (prologue, epilogue, and probe-loop bodies —
        // measured at 14 for `-mcpu=atom -OReleaseFast` on x86_64
        // against 6 for the default subtarget). Deliberately set at the
        // floor rather than at an observed count: the cell's job is to
        // catch a corpus that stopped producing SP writes at all, not
        // to pin a number that shifts with every LLVM version.
        .minimum_expected_writes = sp_write_corpus_variants.len,
        .saw_lea_into_stack_pointer = saw_lea,
        .saw_sub_into_stack_pointer = saw_sub,
        .saw_install_into_stack_pointer = saw_install,
    };
}

/// Append only the CORPUS FUNCTIONS' listing lines — those under a
/// label whose symbol starts with `p014Corpus` — to `text`.
///
/// The scoping is not cosmetic and not a way to make the cell easier to
/// pass. `objdump -d` disassembles a section by LINEAR SWEEP: it decodes
/// from the section start straight through, with no model of where
/// instructions actually begin. Any constant data the compiler places in
/// `.text` — jump tables, string literals, alignment padding — is
/// decoded as if it were code, and x86's dense variable-length encoding
/// means arbitrary bytes decode into SOMETHING. Observed here, from the
/// UTF-8 bytes of a panic message inside a Debug std function:
///
///     26edc: 69 64 20 65 6e 75 6d 20   imull $0x206d756e, 0x65(%rax,%riz), %esp
///                                       ^ the ASCII of "id enum "
///
/// That "instruction" is not in the program. No processor will execute
/// it, because control never enters mid-literal. Auditing it would mean
/// demanding the decoder classify text that happens to sit in a code
/// section, which is a question about objdump rather than about stack
/// safety — and answering it would mean either weakening the cell with
/// blanket exclusions or adding decoder arms for instructions no
/// compiler emits.
///
/// The corpus functions are compiler-emitted code end to end, so every
/// line under their labels IS an instruction. That is the population
/// whose SP writes the gate must account for, and restricting to it
/// keeps the cell's demand exact: every real SP write is claimed.
///
/// The restriction cannot hide a real finding, because the round-4
/// defect was found in exactly this population — the `leaq
/// -0x18000(%rsp), %rsp` the cell now audits is emitted INSIDE
/// `p014CorpusFixedDeep`.
fn appendCorpusFunctions(
    allocator: std.mem.Allocator,
    text: *std.ArrayListUnmanaged(u8),
    listing: []const u8,
) !void {
    var inside_corpus_function = false;
    var line_iter = std.mem.splitScalar(u8, listing, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        // An ELF label line: `0000000000000000 <p014CorpusFixedDeep>:`.
        if (std.mem.indexOfScalar(u8, line, '<')) |open| {
            if (std.mem.indexOfScalarPos(u8, line, open, '>')) |close| {
                if (std.mem.endsWith(u8, line, ">:")) {
                    const qualified = line[open + 1 .. close];
                    // Symbols carry a module prefix in most builds
                    // (`p014_sp_write_corpus.p014CorpusFixedDeep`) and
                    // none in others (ReleaseSmall drops it). Match on
                    // the trailing component so both spellings resolve.
                    const symbol = if (std.mem.lastIndexOfScalar(u8, qualified, '.')) |dot|
                        qualified[dot + 1 ..]
                    else
                        qualified;
                    inside_corpus_function = std.mem.startsWith(u8, symbol, "p014Corpus");
                    if (inside_corpus_function) {
                        try text.appendSlice(allocator, line);
                        try text.append(allocator, '\n');
                    }
                    continue;
                }
            }
        }
        if (!inside_corpus_function) continue;
        try text.appendSlice(allocator, line);
        try text.append(allocator, '\n');
    }
}

/// Whether SOME arm of the analysis claims this SP write.
///
/// "Claims" means the arm reaches a CONCLUSION about the instruction,
/// not merely that some function returns non-null on it. The distinction
/// is the whole value of the anti-vacuity cell, and getting it wrong
/// once already produced a green cell over a live hole:
/// `movIntoStackPointerSource` returns a register for
/// `leaq -0x18000(%rsp), %rsp`, because the destination is SP and the
/// operand names a register — so a "some function answered" test counts
/// it as claimed. But the provenance walk that consumes that answer then
/// examined the register and concluded `.stack_switch`, and the
/// end-to-end gate reported ZERO violations on a 98304-byte unprobed
/// descent.
///
/// So an INSTALL only counts as claimed when the classifier, run over
/// this instruction in isolation, actually resolves it — and an install
/// whose source is the stack pointer itself (`leaq -imm(%rsp), %rsp`)
/// is not an install at all. It is a self-referential SP write whose
/// magnitude is right there in the operand, which is `decodeSpStep`'s
/// job; routing it to a provenance walk that has no source register to
/// walk is how it became invisible.
fn spWriteIsClaimed(line: []const u8, mnemonic: []const u8, operands: []const u8) bool {
    // A decoded step — bounded or unbounded — is a conclusion.
    if (decodeSpStep(line) != null) return true;

    // An explicitly documented ascent is a conclusion.
    if (spWriteIsExplicitlyExcluded(mnemonic, operands)) return true;

    // An install is a conclusion only when its source is a register
    // whose provenance the classifier can actually WALK. An SP-based
    // source is not one: the value being installed IS the stack pointer
    // plus a displacement this very line carries, so there is nothing
    // to resolve and the step decoder owns the instruction.
    //
    // This condition is checked HERE rather than delegated to
    // `movIntoStackPointerSource`, and the redundancy is deliberate.
    // The production decoder answers the same question, and if it ever
    // stops — a refactor, a merge, a well-meant simplification — this
    // cell must still fail rather than accept a nominal claim.
    //
    // That is not hypothetical. An earlier draft of this function DID
    // delegate, on the reasoning that one rule beats two. A mutation
    // test that reverted BOTH decoder fixes then passed: the delegated
    // rule accepted `leaq -0x18000(%rsp), %rsp` because
    // `movIntoStackPointerSource` answered `%rsp` for it, while the
    // end-to-end gate reported ZERO violations on that 98304-byte
    // unprobed descent. The anti-vacuity cell had become vacuous in
    // exactly the way it exists to prevent.
    //
    // So the check is stated independently. The cost is a rule written
    // twice; the benefit is that this cell's verdict does not depend on
    // the code it is auditing.
    if (movIntoStackPointerSource(line) == null) return false;
    const clean = withoutObjdumpComment(operands);
    const comma = std.mem.lastIndexOfScalar(u8, clean, ',') orelse return false;
    const source = std.mem.trim(u8, clean[0..comma], " \t\r");
    return !fieldNamesStackPointer(source);
}

/// The SP writes that provably cannot descend, each with the reason.
///
/// This is the anti-vacuity cell's third disposition, and it is
/// deliberately an EXPLICIT list rather than a fallthrough: an SP write
/// that reaches here without matching one of these entries is a
/// spelling nobody has reasoned about, and the cell fails on it. The
/// cost of that is a loud failure when a backend invents a new epilogue
/// form; the cost of the alternative is a silent pass on a new DESCENT
/// form, which is the defect this whole campaign keeps rediscovering.
fn spWriteIsExplicitlyExcluded(mnemonic: []const u8, operands: []const u8) bool {
    const clean = withoutObjdumpComment(operands);
    const comma = std.mem.lastIndexOfScalar(u8, clean, ',') orelse return false;
    const source = std.mem.trim(u8, clean[0..comma], " \t\r");

    // `addq $<positive>, %rsp` — the fixed-frame epilogue. SP moves UP,
    // through pages already walked on the way down. (The NEGATIVE
    // immediate is a descent and is decoded as one; it never reaches
    // here.)
    if (std.mem.startsWith(u8, mnemonic, "add") and
        source.len >= 2 and source[0] == '$' and source[1] != '-')
    {
        return true;
    }

    // `subq $-<imm>, %rsp` — an ascent spelled as a subtraction, the
    // mirror of the case above. `rsp -= -n` is `rsp += n`.
    if (std.mem.startsWith(u8, mnemonic, "sub") and
        source.len >= 2 and source[0] == '$' and source[1] == '-')
    {
        return true;
    }

    // `leaq <positive>(%rsp), %rsp` — the epilogue on the `useLeaForSP`
    // subtargets, where the default build emits `addq $imm, %rsp`. SP
    // moves UP, through pages already walked on the way down.
    //
    // The NEGATIVE displacement is a descent and is decoded as one by
    // `decodeX86LeaSpStep`; it never reaches here. Neither does an
    // INDEXED form, which that decoder answers unbounded — so this
    // exclusion covers exactly the case where the operand text itself
    // proves the move is upward.
    if (std.mem.startsWith(u8, mnemonic, "lea")) {
        const open = std.mem.indexOfScalar(u8, source, '(') orelse return false;
        const close = std.mem.lastIndexOfScalar(u8, source, ')') orelse return false;
        if (close <= open) return false;
        const inside = source[open + 1 .. close];
        // An index register makes the distance unknown: not excludable.
        if (std.mem.indexOfScalar(u8, inside, ',') != null) return false;
        if (!isX86StackPointer(std.mem.trim(u8, inside, " \t\r"))) return false;
        const displacement = std.mem.trim(u8, source[0..open], " \t\r");
        return displacement.len == 0 or displacement[0] != '-';
    }

    // `popq %rsp` and friends: a one-operand instruction whose sole
    // field is SP. It moves SP by exactly the operand width, which is
    // far below any stride, and it ASCENDS.
    if (std.mem.startsWith(u8, mnemonic, "pop")) return true;

    // `leave` — `movq %rbp, %rsp` plus `popq %rbp`, the frame-pointer
    // epilogue in one instruction. It restores SP to the frame anchor,
    // which is at or above the entry SP.
    if (std.mem.eql(u8, mnemonic, "leave") or std.mem.eql(u8, mnemonic, "leaveq")) return true;

    return false;
}

/// One SP decrement found in a function's listing.
const SpStep = struct {
    /// Byte offset of the instruction within the object's text.
    address: u64,
    /// How far SP moves. `null` for a register-operand form, whose
    /// magnitude is a runtime value.
    bytes: ?u64,
    /// The listing line, for the failure message.
    text: []const u8,
};

/// A function whose prologue violates the guard bound.
const Violation = struct {
    symbol: []const u8,
    step: SpStep,
};

fn parseAddress(line: []const u8) u64 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return 0;
    const address_text = std.mem.trim(u8, line[0..colon], " \t");
    return std.fmt.parseInt(u64, address_text, 16) catch 0;
}

/// Decode a DIRECT SP decrement from an objdump line, if it is one —
/// that is, an instruction whose destination is the stack pointer and
/// whose value is derived from the stack pointer itself, so the step
/// size is either readable from the line or provably a runtime value.
///
/// AArch64 (three-operand):
///
///     sub  sp, sp, #0x18, lsl #12   ; immediate, optionally shifted
///     sub  sp, sp, x9               ; register — a dynamic frame
///
/// x86/x86_64 (two-operand — SP is BOTH a source and the destination):
///
///     subq $0x18000, %rsp           ; immediate
///     subq %rax, %rsp               ; register — a dynamic frame
///     subl $0x1000, %esp            ; the 32-bit spellings, identically
///     subl %eax, %esp
///     andq $-0x1000, %rsp           ; the over-aligned MASK, in place
///
/// The `and` mask is the form that makes the two-operand shape more than
/// a naming difference. On AArch64 the over-aligned frame is
/// `and sp, x9, #imm` — a register source, so it routes through
/// `movIntoStackPointerSource` and the provenance classifier. On x86 the
/// same operation is `andq $-0x1000, %rsp`: source and destination are
/// both SP, there is no register whose provenance could be walked, and
/// the immediate is a MASK rather than a distance. It descends by up to
/// `align - 1` bytes with nothing touched on the way, so it is decoded
/// as an unbounded (dynamic) step. Reading the mask as a magnitude would
/// be worse than not decoding it.
///
/// The OTHER dynamic-frame form — SP installed from a general register
/// (`mov sp, xN`, `movq %r11, %rsp`) — is not decodable from one line:
/// whether it descends depends on where the source register came from.
/// `classifyStackPointerInstall` decides that over the function's
/// instruction stream, and `findGuardViolations` calls it.
fn decodeSpStep(line: []const u8) ?SpStep {
    if (decodeAarch64SpStep(line)) |step| return step;
    return decodeX86SpStep(line);
}

fn decodeAarch64SpStep(line: []const u8) ?SpStep {
    const needle = "sub\tsp, sp, ";
    const sub_at = std.mem.indexOf(u8, line, needle) orelse return null;
    const operand = line[sub_at + needle.len ..];
    if (operand.len == 0) return null;

    if (operand[0] != '#') {
        return .{ .address = parseAddress(line), .bytes = null, .text = line };
    }

    var end: usize = 1;
    while (end < operand.len and (std.ascii.isHex(operand[end]) or operand[end] == 'x')) end += 1;
    const immediate = std.fmt.parseInt(u64, operand[1..end], 0) catch return null;
    const page_shifted = std.mem.indexOf(u8, operand, "lsl #12") != null;
    return .{
        .address = parseAddress(line),
        .bytes = if (page_shifted) immediate << 12 else immediate,
        .text = line,
    };
}

/// True when `name` is an x86 stack-pointer register in either width.
/// The 32-bit `%esp` and the 64-bit `%rsp` are the same architectural
/// register; a decoder that knew only one would be blind to an entire
/// admitted target (`.x86`).
fn isX86StackPointer(name: []const u8) bool {
    return std.mem.eql(u8, name, "%rsp") or std.mem.eql(u8, name, "%esp");
}

/// Strip objdump's trailing `# imm = 0x18000` annotation from an operand
/// field. Wide x86 immediates always carry it, and parsing it as operand
/// text would make the destination check fail on exactly the largest —
/// most dangerous — steps.
///
/// The `#` must be followed by whitespace to count as a comment. That
/// restriction is load-bearing, not defensive: AArch64 spells its
/// IMMEDIATES with the same character (`sub sp, x29, #0x20`), so a rule
/// of "cut at the first `#`" silently truncates every AArch64 operand
/// list that carries one — which is most of them, including the
/// over-aligned epilogue whose `#0x20` is what proves it restores
/// upward rather than descending. objdump always renders the annotation
/// as `# imm = ...`, with the space; an AArch64 immediate never has one.
fn withoutObjdumpComment(operands: []const u8) []const u8 {
    var search_from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, operands, search_from, '#')) |hash| {
        if (hash + 1 >= operands.len or std.ascii.isWhitespace(operands[hash + 1])) {
            return std.mem.trim(u8, operands[0..hash], " \t\r");
        }
        search_from = hash + 1;
    }
    return operands;
}

/// The x86/x86_64 half of `decodeSpStep`: an instruction whose
/// destination is exactly `%rsp`/`%esp` and whose value derives from the
/// stack pointer itself.
///
/// Four arms, and the SIGN of the operand is what separates a descent
/// from an epilogue in three of them. That the sign means OPPOSITE
/// things under `sub` and `add` is not a quirk to be smoothed over —
/// it is the reason the two cannot share a path:
///
///     subq $0x18000, %rsp        rsp -= 98304    DESCENT
///     subq $-0x18000, %rsp       rsp += 98304    ascent
///     addq $0x18000, %rsp        rsp += 98304    ascent
///     addq $-0x18000, %rsp       rsp -= 98304    DESCENT
///     leaq -0x18000(%rsp), %rsp  rsp -= 98304    DESCENT
///     leaq 0x18000(%rsp), %rsp   rsp += 98304    ascent
fn decodeX86SpStep(line: []const u8) ?SpStep {
    const parts = splitInstruction(line) orelse return null;
    const operands = withoutObjdumpComment(parts.operands);

    const comma = std.mem.lastIndexOfScalar(u8, operands, ',') orelse return null;
    const destination = std.mem.trim(u8, operands[comma + 1 ..], " \t\r");
    if (!isX86StackPointer(destination)) return null;

    const source = std.mem.trim(u8, operands[0..comma], " \t\r");

    // `subq`/`subl` — the fixed-frame decrement.
    if (std.mem.eql(u8, parts.mnemonic, "subq") or std.mem.eql(u8, parts.mnemonic, "subl")) {
        if (source.len == 0) return null;
        if (source[0] != '$') {
            // A register source: the magnitude is a runtime value. This
            // is the self-hosted backend's `movl $imm, %eax` /
            // `subq %rax, %rsp` pair.
            return .{ .address = parseAddress(line), .bytes = null, .text = line };
        }
        // A NEGATIVE immediate under `sub` is an ASCENT — `rsp -= -n` is
        // `rsp += n` — and is deliberately not a step. This early return
        // is the mirror image of the `add` arm below, where a negative
        // immediate is a DESCENT. The asymmetry is why the two arms are
        // written separately rather than sharing a magnitude parser: a
        // shared `|imm|` reading would turn this ascent into a reported
        // violation and the `add` descent into silence, which is exactly
        // backwards in both directions.
        if (source.len < 2 or source[1] == '-') return null;
        const immediate = std.fmt.parseInt(u64, source[1..], 0) catch return null;
        return .{ .address = parseAddress(line), .bytes = immediate, .text = line };
    }

    // `addq`/`addl` — the epilogue when the immediate is POSITIVE, and a
    // descent of |imm| when it is negative. objdump renders the negative
    // form signed (`addq $-0x18000, %rsp`) with the unsigned encoding in
    // the annotation it already stripped.
    if (std.mem.eql(u8, parts.mnemonic, "addq") or std.mem.eql(u8, parts.mnemonic, "addl")) {
        if (source.len < 3 or source[0] != '$' or source[1] != '-') return null;
        const immediate = std.fmt.parseInt(u64, source[2..], 0) catch return null;
        return .{ .address = parseAddress(line), .bytes = immediate, .text = line };
    }

    // `lea` into SP — the `useLeaForSP` subtargets' spelling of the same
    // frame decrement. LLVM emits it for Atom and Bonnell in place of
    // `sub`, so a decoder that knows only `sub` sees an entire admitted
    // subtarget family's prologues as nothing at all.
    if (std.mem.startsWith(u8, parts.mnemonic, "lea")) {
        return decodeX86LeaSpStep(line, source);
    }

    // The over-aligned MASK, rewriting SP in place. Unbounded: the
    // immediate is an alignment mask, not a distance.
    if (std.mem.eql(u8, parts.mnemonic, "andq") or std.mem.eql(u8, parts.mnemonic, "andl")) {
        return .{ .address = parseAddress(line), .bytes = null, .text = line };
    }

    return null;
}

/// Decode `lea <memory>, %rsp` — an SP write whose new value is the
/// ADDRESS the memory operand names rather than its contents.
///
/// `source` is the already-trimmed memory operand. Three outcomes,
/// decided entirely by its shape:
///
///     leaq -0x18000(%rsp), %rsp   ; bounded descent of 98304 bytes
///     leaq 0x18000(%rsp), %rsp    ; the epilogue — not a step
///     leaq (%rsp,%rax,4), %rsp    ; index register: unbounded descent
///
/// A base register other than SP is NOT decoded here: `leaq
/// -0x8(%rbp), %rsp` installs SP from the frame pointer, whose position
/// relative to the current SP is a provenance question, and
/// `movIntoStackPointerSource` owns it.
fn decodeX86LeaSpStep(line: []const u8, source: []const u8) ?SpStep {
    const open = std.mem.indexOfScalar(u8, source, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, source, ')') orelse return null;
    if (close <= open) return null;

    const inside = source[open + 1 .. close];
    const first_comma = std.mem.indexOfScalar(u8, inside, ',');
    const base = std.mem.trim(u8, inside[0 .. first_comma orelse inside.len], " \t\r");
    if (!isX86StackPointer(base)) return null;

    // An INDEX register makes the distance a runtime value, exactly as
    // `subq %rax, %rsp` does. Unbounded rather than "the displacement",
    // because the index contributes an unknown amount on top of it.
    if (first_comma != null) {
        return .{ .address = parseAddress(line), .bytes = null, .text = line };
    }

    const displacement = std.mem.trim(u8, source[0..open], " \t\r");
    // No displacement at all (`leaq (%rsp), %rsp`) moves SP nowhere.
    if (displacement.len == 0) return null;
    // A POSITIVE displacement is the epilogue: SP moves UP, back through
    // pages already walked on the way down.
    if (displacement[0] != '-') return null;

    const magnitude = std.fmt.parseInt(u64, displacement[1..], 0) catch return null;
    return .{ .address = parseAddress(line), .bytes = magnitude, .text = line };
}

// ---------------------------------------------------------------------------
// The `mov sp, xN` dynamic-frame shape
// ---------------------------------------------------------------------------
//
// A decoder that recognises only `sub sp, sp, xN` is blind to the
// DOMINANT AArch64 dynamic-frame lowering. The backend does not subtract
// into SP for a runtime-sized frame; it computes the destination in a
// general register and INSTALLS it:
//
//     mov  x8, sp
//     sub  x0, x8, x9          ; x9 = the runtime size
//     mov  sp, x0              ; <-- SP moves here, by an unknown amount
//
// Confirmed by compiling a C VLA for aarch64-macos at -O2: both the
// plain (`sub x0, x8, x9`) and the shifted (`sub x0, x8, x0, lsl #12`)
// variant install SP with `mov sp, x0` and contain NO `sub sp, sp` at
// all. A gate blind to this reports zero violations on a function that
// moves SP by an unbounded runtime amount — the exact case INV-5 exists
// for.
//
// But `mov sp, xN` is not always a descent, and this is where a naive
// rule does real damage. The same instruction spells three things:
//
//   1. The epilogue's frame-pointer restore — SP moves UP, back into a
//      frame already probed on the way down.
//   2. A STACK SWITCH: SP installed from a value that came out of
//      MEMORY. Zap's own fiber context switch is exactly this
//      (`ldp x4, x29, [x2]` then `mov sp, x4`), and the shipped
//      concurrency-kernel object contains 54 of them across 25
//      functions. The new stack is a different mapping with its own
//      guard, so no probe could be meaningful.
//   3. A genuine DESCENT: SP installed from a value derived from the
//      CURRENT SP — the VLA shape. Unbounded, and a real hazard.
//
// The classifier follows the source register's reaching definitions
// backwards and is deliberately CONSERVATIVE — it answers `.descent`
// unless the chain provably reaches a non-SP origin — because the
// failure directions are not symmetric: a missed descent is a silent
// hole in a memory-safety boundary, while a misclassified switch is a
// loud gate failure someone will investigate.
//
// Measured on the shipped kernel object (1045 functions, 232576 listing
// lines): all 54 kernel `mov sp` classify as `.stack_switch` and both
// VLA fixtures classify as `.descent`, so the rule is non-vacuous in
// both directions on real code.

/// What a `mov sp, xN` does to the stack pointer.
const SpInstallKind = enum {
    /// SP restored from a plain copy of itself — the epilogue moving UP.
    frame_pointer_restore,
    /// SP replaced by a value loaded from memory: a switch to a
    /// DIFFERENT stack, not a descent within this one.
    stack_switch,
    /// SP installed from a value derived from the current SP — a
    /// runtime-sized descent within this frame.
    descent,
};

/// Which assembly syntax an objdump line is written in.
///
/// The two admitted architecture families do not merely spell registers
/// differently — they put the DESTINATION in opposite places. AArch64
/// writes `sub x9, x9, x11` (destination first); x86 in AT&T syntax
/// writes `subq %rcx, %r11` (destination LAST, and also a source). Every
/// piece of the provenance walk that asks "is this field written or
/// read" has to know which it is looking at, so the question is answered
/// once, here, from the operand text.
///
/// The `%` register sigil is the discriminator: objdump prints it on
/// every x86 register and on no AArch64 one.
const InstructionSyntax = enum { aarch64, x86_att };

fn syntaxOf(operands: []const u8) InstructionSyntax {
    return if (std.mem.indexOfScalar(u8, operands, '%') != null) .x86_att else .aarch64;
}

/// Iterate an operand list's comma-separated FIELDS, treating a memory
/// operand as one field however many commas it contains.
///
/// A naive split on ',' tears `-0x1000(%rsp,%rax)` into `-0x1000(%rsp`
/// and `%rax)`, which makes the last field — the destination, in AT&T
/// syntax — a fragment. The same hazard exists on AArch64 with
/// `[sp, #0x10]`. Both bracket styles are therefore tracked.
const OperandFieldIterator = struct {
    text: []const u8,
    index: usize = 0,

    fn next(self: *OperandFieldIterator) ?[]const u8 {
        if (self.index >= self.text.len) return null;
        const start = self.index;
        var depth: usize = 0;
        while (self.index < self.text.len) : (self.index += 1) {
            switch (self.text[self.index]) {
                '(', '[' => depth += 1,
                ')', ']' => if (depth > 0) {
                    depth -= 1;
                },
                ',' => if (depth == 0) {
                    const field = self.text[start..self.index];
                    self.index += 1;
                    return field;
                },
                else => {},
            }
        }
        return self.text[start..];
    }
};

fn operandFields(operands: []const u8) OperandFieldIterator {
    const text = if (std.mem.indexOfScalar(u8, operands, ';')) |comment|
        operands[0..comment]
    else
        operands;
    return .{ .text = withoutObjdumpComment(text) };
}

fn operandFieldCount(operands: []const u8) usize {
    var iter = operandFields(operands);
    var count: usize = 0;
    while (iter.next()) |_| count += 1;
    return count;
}

/// The BASE register named by an operand field, whether the field is a
/// bare register (`x9`, `%r11`) or a memory operand (`[sp, #0x10]`,
/// `-0x1000(%rsp,%rax)`).
fn operandBaseRegisterText(field: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, field, " \t\r!");
    // A memory operand: the base is the first token inside the bracket.
    if (std.mem.indexOfAny(u8, trimmed, "([")) |open| {
        const rest = trimmed[open + 1 ..];
        const end = std.mem.indexOfAny(u8, rest, ",)]") orelse rest.len;
        return std.mem.trim(u8, rest[0..end], " \t\r");
    }
    return std.mem.trim(u8, trimmed, "[]");
}

/// True when an operand field names the stack pointer, directly or as a
/// memory operand's base — the marker that a value is SP-derived.
fn fieldNamesStackPointer(field: []const u8) bool {
    const base = operandBaseRegisterText(field);
    return std.mem.eql(u8, base, "sp") or isX86StackPointer(base);
}

/// True when an operand field is a MEMORY reference rather than a
/// register or an immediate. On x86 there is no `ld` mnemonic to key
/// on — a load is a `mov` whose source happens to be a memory operand —
/// so the shape has to be read off the operand itself.
fn fieldIsMemoryReference(field: []const u8) bool {
    return std.mem.indexOfAny(u8, std.mem.trim(u8, field, " \t\r"), "([") != null;
}

/// True when an x86 mnemonic READS its destination as well as writing
/// it. x86 is two-operand: `subq %rcx, %r11` computes `r11 -= rcx`, so
/// `%r11`'s own prior value is part of the result's provenance. Losing
/// that edge is how a genuine SP-derived descent gets mistaken for a
/// stack switch.
///
/// The exceptions are the pure writers: `mov` family and `lea` compute
/// their result entirely from the source operand.
fn x86MnemonicReadsDestination(mnemonic: []const u8) bool {
    if (std.mem.startsWith(u8, mnemonic, "mov")) return false;
    if (std.mem.startsWith(u8, mnemonic, "lea")) return false;
    return true;
}

/// True when an x86 mnemonic DEREFERENCES a memory operand — reads or
/// writes the bytes the operand addresses — rather than computing the
/// address itself.
///
/// The distinction decides whether an SP-based memory operand carries
/// the stack pointer's VALUE into the result. For a dereferencing
/// instruction it does not: `movq 0x8(%rsp), %rax` yields whatever was
/// stored there, which is data with its own unrelated provenance. For
/// `lea` it does: the instruction's entire purpose is to compute the
/// address, and an address formed from `%rsp` is SP arithmetic.
///
/// `lea` is the only x86 instruction that takes a memory operand and
/// does not touch memory — which is exactly why it is the one the
/// blanket skip got wrong.
fn x86MnemonicDereferencesMemory(mnemonic: []const u8) bool {
    return !std.mem.startsWith(u8, mnemonic, "lea");
}

/// True when an x86 mnemonic writes NO register — its last field is a
/// source, not a destination.
fn x86MnemonicWritesNothing(mnemonic: []const u8) bool {
    const writes_nothing = [_][]const u8{
        "cmp", "cmpq", "cmpl", "cmpw",  "cmpb",
        "test", "testq", "testl", "testw", "testb",
        "push", "pushq", "pushl", "jmp",  "call",
        "callq", "ret",  "retq", "nop",  "nopl",
        "nopw", "ud2",
    };
    for (writes_nothing) |name| if (std.mem.eql(u8, mnemonic, name)) return true;
    // Conditional branches: `je`, `jne`, `jae`, `jb`, ...
    if (mnemonic.len >= 2 and mnemonic[0] == 'j') return true;
    return false;
}

/// The general register an instruction that INSTALLS INTO SP names as
/// its first source, if the line is such an instruction.
///
/// Structural rather than a list of mnemonics, because both admitted
/// architecture families write SP from a general register in more
/// spellings than `mov`, and each is a complete descent when its source
/// is SP-derived.
///
/// AArch64:
///
///     mov  sp, x0                       ; the dynamic-frame install
///     orr  sp, x9, xzr                  ; `mov`'s canonical alias
///     and  sp, x9, #0xffff...ffff0000   ; the OVER-ALIGNED frame
///     add  sp, x9, x10                  ; register-form addition
///     sub  sp, x29, #0x20               ; the over-aligned epilogue
///
/// x86/x86_64 (AT&T — destination LAST):
///
///     movq %r11, %rsp                   ; the over-aligned / VLA install
///     movq %rbp, %rsp                   ; the epilogue restore
///     leaq -0x8(%rbp), %rsp             ; the same, `lea` spelling
///     addq %r11, %rsp                   ; register-form addition
///     movl %eax, %esp                   ; the 32-bit spellings
///
/// The AArch64 `and` form is not hypothetical: `var buffer: [65536]u8
/// align(65536)` at ReleaseSafe with `-fno-stack-check` lowers its
/// entire 65536-byte descent to one `and sp, x9, #0xffffffffffff0000`
/// with no probe touch in the function — 16 guard pages cleared in a
/// single instruction that a `mov`-only recogniser does not see.
///
/// Deliberately excluded on both architectures are the forms whose
/// source is the stack pointer ITSELF, because those are the ordinary
/// fixed-frame decrements whose magnitude `decodeSpStep` reads directly
/// and which have no source register whose provenance could be walked:
/// `sub sp, sp, ...` on AArch64, and `subq`/`subl`/`andq`/`andl` into
/// `%rsp`/`%esp` on x86.
///
/// Mirrors `movIntoStackPointerSource` in the fork's
/// `src/stack_probing_test.zig`; the two decoders analyse the same
/// instruction set and must agree.
fn movIntoStackPointerSource(line: []const u8) ?u8 {
    const parts = splitInstruction(line) orelse return null;
    return switch (syntaxOf(parts.operands)) {
        .aarch64 => aarch64MovIntoStackPointerSource(parts.operands),
        .x86_att => x86MovIntoStackPointerSource(parts.mnemonic, parts.operands),
    };
}

fn aarch64MovIntoStackPointerSource(operands: []const u8) ?u8 {
    // The destination must be exactly `sp`. A looser "mentions sp" test
    // would match `add x29, sp, #0x20` (which writes x29) and every
    // `[sp, #imm]` memory operand, none of which move SP.
    const comma = std.mem.indexOfScalar(u8, operands, ',') orelse return null;
    const destination = std.mem.trim(u8, operands[0..comma], " \t\r");
    if (!std.mem.eql(u8, destination, "sp")) return null;

    const rest = operands[comma + 1 ..];
    const source_end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
    const source = std.mem.trim(u8, rest[0..source_end], " \t\r");
    if (std.mem.eql(u8, source, "sp")) return null;

    if (source.len < 2 or source[0] != 'x') return null;
    var end: usize = 1;
    while (end < source.len and std.ascii.isDigit(source[end])) end += 1;
    if (end != source.len) return null;
    return std.fmt.parseInt(u8, source[1..end], 10) catch null;
}

fn x86MovIntoStackPointerSource(mnemonic: []const u8, operands: []const u8) ?u8 {
    if (x86MnemonicWritesNothing(mnemonic)) return null;
    // `subq`/`andq` into SP are the in-place decrements: `decodeSpStep`
    // owns them, and routing them here as well would double-count every
    // fixed-frame prologue.
    //
    // `add` is deliberately NOT excluded wholesale. `addq $-imm, %rsp`
    // is an in-place descent the step decoder owns, but `addq %r11,
    // %rsp` is a REGISTER-source install whose magnitude lives in the
    // register — the x86 twin of `add sp, x9, x10` — and excluding it
    // here would lose the only arm that can classify it. The immediate
    // form is filtered below by the same `%`-prefix test that already
    // rejects `addq $0x18000, %rsp`.
    if (std.mem.startsWith(u8, mnemonic, "sub")) return null;
    if (std.mem.startsWith(u8, mnemonic, "and")) return null;

    const field_count = operandFieldCount(operands);
    if (field_count < 2) return null;

    var iter = operandFields(operands);
    var first_source: ?[]const u8 = null;
    var destination: []const u8 = "";
    var index: usize = 0;
    while (iter.next()) |field| : (index += 1) {
        if (index + 1 == field_count) {
            destination = std.mem.trim(u8, field, " \t\r");
        } else if (first_source == null) {
            first_source = field;
        }
    }
    if (!isX86StackPointer(destination)) return null;

    const source = first_source orelse return null;
    // An immediate source (`addq $0x18000, %rsp` — the epilogue) has no
    // register whose provenance could be walked.
    const base = operandBaseRegisterText(source);
    if (base.len == 0 or base[0] != '%') return null;

    // An SP-BASED source is not an install: the value being written IS
    // the stack pointer plus a displacement this line carries, which
    // `decodeSpStep` reads directly. `leaq -0x18000(%rsp), %rsp` reaches
    // here with a base of `%rsp`, and answering `.rsp` sends a bounded
    // 98304-byte descent into a provenance walk with nothing to walk —
    // which resolves to `stack_switch` and reports no violation at all.
    // The step decoder owns every self-referential SP write.
    if (isX86StackPointer(base)) return null;

    return parseX86RegisterNumber(base);
}

/// Split an objdump instruction line into mnemonic and operands. objdump
/// separates address, encoding, mnemonic, and operands with REAL TABS; a
/// line with fewer fields is not an instruction.
fn splitInstruction(line: []const u8) ?struct { mnemonic: []const u8, operands: []const u8 } {
    var field_iter = std.mem.splitScalar(u8, line, '\t');
    _ = field_iter.next() orelse return null; // address
    const second = field_iter.next() orelse return null;
    const third = field_iter.next() orelse return null;
    // Mach-O listings carry an encoding column between the address and
    // the mnemonic. The encoding is space-separated hex byte pairs,
    // which no mnemonic is.
    const looks_like_encoding = std.mem.indexOfScalar(u8, second, ' ') != null;
    const mnemonic = if (looks_like_encoding) third else second;
    const operands = if (looks_like_encoding) (field_iter.next() orelse "") else third;
    return .{
        .mnemonic = std.mem.trim(u8, mnemonic, " \t\r"),
        .operands = std.mem.trim(u8, operands, " \t\r"),
    };
}

/// Parse a general register of either width (`x12`/`w12`), returning its
/// NUMBER — the `w` view and the `x` view are the same architectural
/// register, so provenance tracks the number.
///
/// On an x86 field this delegates to `parseX86RegisterNumber`, so the
/// provenance walk works in one register-number space regardless of
/// which architecture the listing is in. The two spaces never mix within
/// one function: a listing is entirely one syntax or the other.
fn parseAnyWidthRegisterNumber(text: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r[]!");
    if (trimmed.len < 2) return null;
    if (trimmed[0] == '%') return parseX86RegisterNumber(trimmed);
    if (trimmed[0] != 'x' and trimmed[0] != 'w') return null;
    var end: usize = 1;
    while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) end += 1;
    if (end == 1) return null;
    return std.fmt.parseInt(u8, trimmed[1..end], 10) catch null;
}

/// Map an x86 register NAME to a stable number, collapsing the width
/// views of one architectural register onto one value.
///
/// Provenance has to survive width changes, and x86 changes width by
/// changing the NAME rather than the prefix: `%rax`, `%eax`, `%ax`,
/// `%al`, and `%ah` are all the same architectural register, and the
/// self-hosted backend genuinely mixes them — `movl $0x18008, %eax`
/// defines the value that `subq %rax, %rsp` then consumes. A walk that
/// treated `%eax` and `%rax` as different registers would find no
/// definition for `%rax`, conclude "incoming parameter", and answer
/// `stack_switch` on a real descent.
///
/// The numbering is the architectural encoding order, which is also
/// disjoint from nothing else here — AArch64 numbers come from the same
/// 0..31 space, but a listing is never both syntaxes at once.
fn parseX86RegisterNumber(text: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r[]()!");
    if (trimmed.len < 2 or trimmed[0] != '%') return null;
    const name = trimmed[1..];

    const Alias = struct { names: []const []const u8, number: u8 };
    const aliases = [_]Alias{
        .{ .names = &.{ "rax", "eax", "ax", "al", "ah" }, .number = 0 },
        .{ .names = &.{ "rcx", "ecx", "cx", "cl", "ch" }, .number = 1 },
        .{ .names = &.{ "rdx", "edx", "dx", "dl", "dh" }, .number = 2 },
        .{ .names = &.{ "rbx", "ebx", "bx", "bl", "bh" }, .number = 3 },
        .{ .names = &.{ "rsp", "esp", "sp", "spl" }, .number = 4 },
        .{ .names = &.{ "rbp", "ebp", "bp", "bpl" }, .number = 5 },
        .{ .names = &.{ "rsi", "esi", "si", "sil" }, .number = 6 },
        .{ .names = &.{ "rdi", "edi", "di", "dil" }, .number = 7 },
    };
    for (aliases) |alias| {
        for (alias.names) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return alias.number;
        }
    }

    // The numbered registers `%r8`..`%r15` and their `d`/`w`/`b` width
    // views (`%r11d`, `%r11w`, `%r11b`).
    if (name.len >= 2 and name[0] == 'r' and std.ascii.isDigit(name[1])) {
        var end: usize = 1;
        while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
        const number = std.fmt.parseInt(u8, name[1..end], 10) catch return null;
        if (number < 8 or number > 15) return null;
        if (end == name.len) return number;
        if (end + 1 == name.len and (name[end] == 'd' or name[end] == 'w' or name[end] == 'b')) {
            return number;
        }
        return null;
    }
    return null;
}

/// How many leading operand fields an instruction WRITES rather than
/// reads. Stores, compares, branches, and `ret` write no general
/// register; treating their first field as a destination would sever a
/// live value's provenance.
///
/// AArch64 only — x86's destination is its LAST field, so
/// `instructionDefines` and `instructionReadsStackPointer` dispatch on
/// syntax before consulting this.
fn destinationFieldCountOf(mnemonic: []const u8) usize {
    const writes_nothing = [_][]const u8{
        "cmp", "cmn", "tst", "ret", "br", "brk", "b", "bl", "blr", "nop",
    };
    for (writes_nothing) |name| if (std.mem.eql(u8, mnemonic, name)) return 0;
    if (std.mem.startsWith(u8, mnemonic, "b.")) return 0;
    const two_way = [_][]const u8{ "cbz", "cbnz", "tbz", "tbnz" };
    for (two_way) |name| if (std.mem.eql(u8, mnemonic, name)) return 0;
    if (std.mem.startsWith(u8, mnemonic, "st")) return 0;
    if (std.mem.eql(u8, mnemonic, "ldp")) return 2; // paired load writes two
    return 1;
}

fn instructionDefines(mnemonic: []const u8, operands: []const u8, register: u8) bool {
    switch (syntaxOf(operands)) {
        .aarch64 => {
            const destination_count = destinationFieldCountOf(mnemonic);
            if (destination_count == 0) return false;
            var field_iter = operandFields(operands);
            var field_index: usize = 0;
            while (field_iter.next()) |field| : (field_index += 1) {
                if (field_index >= destination_count) break;
                if (parseAnyWidthRegisterNumber(field)) |defined| {
                    if (defined == register) return true;
                }
            }
            return false;
        },
        .x86_att => {
            // AT&T puts the destination LAST, and only when the mnemonic
            // writes one at all. A memory destination (`movq %rax,
            // 0x8(%rsp)`) writes RAM, not a register.
            if (x86MnemonicWritesNothing(mnemonic)) return false;
            const field_count = operandFieldCount(operands);
            if (field_count < 2) return false;
            var field_iter = operandFields(operands);
            var field_index: usize = 0;
            while (field_iter.next()) |field| : (field_index += 1) {
                if (field_index + 1 != field_count) continue;
                if (fieldIsMemoryReference(field)) return false;
                if (parseX86RegisterNumber(field)) |defined| return defined == register;
            }
            return false;
        },
    }
}

/// Whether the instruction READS the stack pointer as a source — the
/// marker that its result is derived from the current stack pointer.
fn instructionReadsStackPointer(mnemonic: []const u8, operands: []const u8) bool {
    switch (syntaxOf(operands)) {
        .aarch64 => {
            const destination_count = destinationFieldCountOf(mnemonic);
            var field_iter = operandFields(operands);
            var field_index: usize = 0;
            while (field_iter.next()) |field| : (field_index += 1) {
                if (field_index < destination_count) continue;
                if (std.mem.eql(u8, std.mem.trim(u8, field, " \t\r[]!"), "sp")) return true;
            }
            return false;
        },
        .x86_att => {
            const field_count = operandFieldCount(operands);
            var field_iter = operandFields(operands);
            var field_index: usize = 0;
            while (field_iter.next()) |field| : (field_index += 1) {
                const is_last = field_index + 1 == field_count;
                // The last field is a source too when the mnemonic READS
                // its destination (`subq %rcx, %r11` is `r11 -= rcx`) —
                // this is the two-operand edge whose loss would turn a
                // real descent into a stack switch. It is NOT a source
                // when the mnemonic is a pure writer.
                if (is_last and field_count >= 2 and !x86MnemonicReadsDestination(mnemonic)) {
                    continue;
                }
                // A memory operand based on SP is skipped only when the
                // mnemonic DEREFERENCES it. `movq 0x8(%rsp), %rax` loads
                // what is STORED at that address, so its result is data
                // rather than SP; the classifier's load arm handles it,
                // and treating it as SP-derived would call every frame
                // reload a descent — and every fiber context switch too.
                //
                // `lea` is the exception, and dropping the edge for it
                // was a live hole: `lea` does not dereference anything.
                // Its result IS the address, and the address of
                // `-0x18000(%rsp)` is the stack pointer minus 98304. A
                // blanket skip made `leaq -0x18000(%rsp), %r11` followed
                // by `movq %r11, %rsp` classify as a stack SWITCH — a 24
                // guard-page unprobed descent read as a jump to an
                // unrelated stack.
                if (fieldIsMemoryReference(field) and x86MnemonicDereferencesMemory(mnemonic)) {
                    continue;
                }
                if (fieldNamesStackPointer(field)) return true;
            }
            return false;
        },
    }
}

/// Whether a load's base register is the frame (`sp`/`x29` on AArch64,
/// `%rsp`/`%rbp` on x86). A load from the frame is still this stack's
/// data, so it cannot be treated as a foreign stack the way a load
/// through an arbitrary pointer can.
fn loadBaseIsFrame(operands: []const u8) bool {
    const open = std.mem.indexOfAny(u8, operands, "[(") orelse return false;
    const rest = operands[open + 1 ..];
    const end = std.mem.indexOfAny(u8, rest, ",)]") orelse rest.len;
    const base = std.mem.trim(u8, rest[0..end], " \t\r");
    return std.mem.eql(u8, base, "sp") or std.mem.eql(u8, base, "x29") or
        std.mem.eql(u8, base, "%rsp") or std.mem.eql(u8, base, "%rbp") or
        std.mem.eql(u8, base, "%esp") or std.mem.eql(u8, base, "%ebp");
}

/// True when the instruction at `index` is an x86 LOAD — a `mov`/`lea`
/// family instruction whose SOURCE is a memory operand.
///
/// x86 has no `ld` mnemonic to key on, so the load arm of the provenance
/// classifier (which answers "this value came out of memory, so it is a
/// switch to another stack, not a descent") has to read the shape off
/// the operands. `lea` is deliberately included: `leaq (%r11,%rbx), %rsp`
/// computes an ADDRESS from registers rather than dereferencing, so it is
/// NOT a load — which is why it is excluded below by the memory-source
/// test only applying to genuinely dereferencing forms.
fn x86InstructionIsLoad(mnemonic: []const u8, operands: []const u8) bool {
    if (!std.mem.startsWith(u8, mnemonic, "mov")) return false;
    const field_count = operandFieldCount(operands);
    if (field_count < 2) return false;
    var iter = operandFields(operands);
    const source = iter.next() orelse return false;
    return fieldIsMemoryReference(source);
}

/// The nearest definition of `register` strictly before `before_index`,
/// or null when none exists in this function (an incoming parameter, or
/// a callee-saved value established before entry).
fn nearestDefinitionBefore(
    instruction_lines: []const []const u8,
    before_index: usize,
    register: u8,
) ?usize {
    var scan = before_index;
    while (scan > 0) {
        scan -= 1;
        const parts = splitInstruction(instruction_lines[scan]) orelse continue;
        if (instructionDefines(parts.mnemonic, parts.operands, register)) return scan;
    }
    return null;
}

/// True when an instruction is an UNMODIFIED copy of the stack pointer
/// into a general register (`mov x29, sp`, `movq %rsp, %rbp`).
///
/// This is the one shape that makes a later SP install a RESTORE rather
/// than a descent: SP is set to a value SP itself already held, so it
/// cannot land below where it already was. Deciding it this way rather
/// than by the register NAME matters — a function that uses x29 (or
/// `%rbp`) as an ordinary temporary and descends through it would be
/// waved through by a "the frame-pointer register means frame pointer"
/// rule.
fn isPlainStackPointerCopy(mnemonic: []const u8, operands: []const u8) bool {
    switch (syntaxOf(operands)) {
        .aarch64 => {
            if (!std.mem.eql(u8, mnemonic, "mov")) return false;
            const comma = std.mem.indexOfScalar(u8, operands, ',') orelse return false;
            return std.mem.eql(u8, std.mem.trim(u8, operands[comma + 1 ..], " \t\r"), "sp");
        },
        .x86_att => {
            // `movq %rsp, %rbp` — the SOURCE (first field in AT&T) is
            // the bare stack pointer, and the mnemonic is a pure copy.
            if (!std.mem.startsWith(u8, mnemonic, "mov")) return false;
            if (operandFieldCount(operands) != 2) return false;
            var iter = operandFields(operands);
            const source = std.mem.trim(u8, iter.next() orelse return false, " \t\r");
            return isX86StackPointer(source);
        },
    }
}

/// True when an instruction establishes a frame pointer at a FIXED
/// offset AT OR ABOVE the current stack pointer — the over-aligned
/// function's frame-record anchor (`add x29, sp, #0x20` on AArch64,
/// `leaq 0x20(%rsp), %rbp` on x86).
///
/// The second shape that makes a later SP install a RESTORE rather than
/// a descent. The anchor sits at or above the entry SP, so the
/// epilogue's install lands at or above where SP already was and cannot
/// descend past anything.
///
/// The FIXED-NON-NEGATIVE-OFFSET restriction matters in both directions
/// and on both architectures: `add x29, sp, x9` (and
/// `leaq (%rsp,%rax), %rbp`) carry a runtime offset that could be
/// negative, and `sub x29, sp, #imm` (and `leaq -0x20(%rsp), %rbp`) move
/// DOWN — descents the classifier must keep reporting. Only the fixed
/// upward offset is accepted.
fn isFixedOffsetAboveStackPointer(mnemonic: []const u8, operands: []const u8) bool {
    switch (syntaxOf(operands)) {
        .aarch64 => {
            if (!std.mem.eql(u8, mnemonic, "add")) return false;
            var field_iter = operandFields(operands);
            _ = field_iter.next() orelse return false; // destination
            const base = std.mem.trim(u8, field_iter.next() orelse return false, " \t\r");
            if (!std.mem.eql(u8, base, "sp")) return false;
            const offset = std.mem.trim(u8, field_iter.next() orelse return false, " \t\r");
            if (offset.len == 0 or offset[0] != '#') return false;
            return field_iter.next() == null;
        },
        .x86_att => {
            // `leaq <disp>(%rsp), %reg` with a non-negative displacement
            // and NO index register.
            if (!std.mem.startsWith(u8, mnemonic, "lea")) return false;
            if (operandFieldCount(operands) != 2) return false;
            var iter = operandFields(operands);
            const source = std.mem.trim(u8, iter.next() orelse return false, " \t\r");
            const open = std.mem.indexOfScalar(u8, source, '(') orelse return false;
            const close = std.mem.indexOfScalar(u8, source, ')') orelse return false;
            // An index register makes the offset a runtime value.
            const inside = source[open + 1 .. close];
            if (std.mem.indexOfScalar(u8, inside, ',') != null) return false;
            if (!isX86StackPointer(std.mem.trim(u8, inside, " \t\r"))) return false;
            const displacement = std.mem.trim(u8, source[0..open], " \t\r");
            // An empty or non-negative displacement is at or above SP.
            return displacement.len == 0 or displacement[0] != '-';
        },
    }
}

/// Classify the `mov sp, xN` at `install_index` by walking the source
/// register's reaching definitions backwards.
///
/// The walk is keyed on (register, POSITION), not on register alone: a
/// register-only visited set stops at the first definition it finds and
/// never examines the older definition explaining it, which for
/// `sub x29, x29, x9` → `mov x29, sp` would lose the SP origin and call
/// a genuine descent a switch.
///
/// Fail-closed: any chain that does not resolve to a non-SP origin
/// answers `.descent`.
///
/// SCOPE, stated precisely because the analysis is deliberately simpler
/// than `src/aarch64_cfg.zig`'s reaching-definitions walk: this walks
/// the LINEAR instruction stream, taking the nearest textually preceding
/// definition. That is exact only while no control-flow join sits
/// between a definition and the install — otherwise another path could
/// reach the install with a different value.
///
/// The simplification is justified by measurement, not assumption:
/// across all 54 `mov sp` installs in the shipped concurrency-kernel
/// object, ZERO have a branch target between the definition and the use.
/// Every one is a straight-line prologue or context switch, which is
/// what these two shapes are — the backend emits them as contiguous
/// sequences.
///
/// The failure direction if that ever stops holding is the safe one. A
/// join would introduce definitions the walk does not see, and an
/// unseen definition means an unresolved chain, which this classifier
/// answers `.descent` — a loud gate failure, not a silent pass. If a
/// real multi-path SP install ever appears, the fix is to route this
/// through `aarch64_cfg.zig`'s CFG walk; until then that machinery
/// would be answering a question no real code asks.
fn classifyStackPointerInstall(
    instruction_lines: []const []const u8,
    install_index: usize,
) SpInstallKind {
    const source_register = movIntoStackPointerSource(instruction_lines[install_index]) orelse
        return .descent;

    if (nearestDefinitionBefore(instruction_lines, install_index, source_register)) |defined_at| {
        if (splitInstruction(instruction_lines[defined_at])) |definition| {
            if (isPlainStackPointerCopy(definition.mnemonic, definition.operands)) {
                return .frame_pointer_restore;
            }
            // The over-aligned epilogue: `add x29, sp, #imm` in the
            // prologue anchored the frame record ABOVE the entry SP, and
            // `sub sp, x29, #imm` here walks back to it. Both ends sit
            // at or above the entry SP, so nothing descends.
            if (isFixedOffsetAboveStackPointer(definition.mnemonic, definition.operands)) {
                return .frame_pointer_restore;
            }
        }
    }

    const Query = struct { register: u8, before_index: usize };
    var pending: [64]Query = undefined;
    var pending_length: usize = 1;
    pending[0] = .{ .register = source_register, .before_index = install_index };

    var visited: [64]Query = undefined;
    var visited_length: usize = 0;

    var resolved_to_foreign_origin = false;
    while (pending_length > 0) {
        pending_length -= 1;
        const query = pending[pending_length];

        var already_seen = false;
        for (visited[0..visited_length]) |seen| {
            if (seen.register == query.register and seen.before_index == query.before_index) {
                already_seen = true;
                break;
            }
        }
        if (already_seen) continue;
        // A chain longer than the bounded worklist is one this analysis
        // cannot vouch for: answer `.descent` rather than truncate into
        // a silent pass.
        if (visited_length == visited.len) return .descent;
        visited[visited_length] = query;
        visited_length += 1;

        const defined_at = nearestDefinitionBefore(
            instruction_lines,
            query.before_index,
            query.register,
        ) orelse {
            // No definition here: an incoming parameter or a
            // callee-saved value established before entry. Not
            // SP-derived, so not a descent on its own.
            resolved_to_foreign_origin = true;
            continue;
        };

        const parts = splitInstruction(instruction_lines[defined_at]) orelse return .descent;
        const syntax = syntaxOf(parts.operands);
        if (instructionReadsStackPointer(parts.mnemonic, parts.operands)) return .descent;

        const is_load = switch (syntax) {
            .aarch64 => std.mem.startsWith(u8, parts.mnemonic, "ld"),
            .x86_att => x86InstructionIsLoad(parts.mnemonic, parts.operands),
        };
        if (is_load) {
            if (loadBaseIsFrame(parts.operands)) return .descent;
            resolved_to_foreign_origin = true;
            continue;
        }
        const is_call = switch (syntax) {
            .aarch64 => std.mem.eql(u8, parts.mnemonic, "bl") or
                std.mem.eql(u8, parts.mnemonic, "blr"),
            .x86_att => std.mem.startsWith(u8, parts.mnemonic, "call"),
        };
        if (is_call) {
            resolved_to_foreign_origin = true;
            continue;
        }

        // Which operand fields are SOURCES, in each syntax. AArch64
        // writes destinations FIRST; AT&T writes the destination LAST,
        // and that last field is ALSO a source when the mnemonic reads
        // what it overwrites (`subq %rcx, %r11` is `r11 -= rcx`).
        const field_count = operandFieldCount(parts.operands);
        const aarch64_destination_count = destinationFieldCountOf(parts.mnemonic);
        var had_source = false;
        var field_iter = operandFields(parts.operands);
        var field_index: usize = 0;
        while (field_iter.next()) |field| : (field_index += 1) {
            const is_source = switch (syntax) {
                .aarch64 => field_index >= aarch64_destination_count,
                .x86_att => field_index + 1 != field_count or
                    field_count < 2 or
                    x86MnemonicReadsDestination(parts.mnemonic),
            };
            if (!is_source) continue;
            const source = parseAnyWidthRegisterNumber(field) orelse continue;
            had_source = true;
            if (pending_length == pending.len) return .descent;
            pending[pending_length] = .{ .register = source, .before_index = defined_at };
            pending_length += 1;
        }
        // A source-less definition is an immediate: an absolute SP, not
        // a descent from THIS frame.
        if (!had_source) resolved_to_foreign_origin = true;
    }

    return if (resolved_to_foreign_origin) .stack_switch else .descent;
}

/// True when a line TOUCHES a stack page through the stack pointer —
/// the probe instruction whose whole purpose is to fault on a guard.
///
/// Four accepted forms, one per (architecture, backend) pair, each
/// enumerated from real output rather than assumed:
///
///     str  xzr, [sp]                    ; aarch64, LLVM inline-asm
///     ldr  xzr, [sp]                    ; aarch64, self-hosted
///     movq $0x0, (%rsp)                 ; x86, LLVM  (movl/(%esp) at 32 bits)
///     testl %esp, -0x1000(%rsp,%rax)    ; x86_64, self-hosted
///
/// The x86 split is by BACKEND, not by optimize mode: LLVM lowers the
/// probe to a zero STORE through SP in all four modes, the self-hosted
/// x86_64 backend to a READ through SP in all four. The round-2
/// recogniser knew only the store, so every self-hosted-compiled
/// function read as unprobed — which turns each of its dynamic steps
/// into a reported violation on correctly probed code, the fastest way
/// to get a security gate switched off.
///
/// What makes each of these a PROBE rather than ordinary frame traffic
/// is TWO independent properties, and both are checked:
///
///   1. It moves no information — a zero store, or a `test` whose result
///      is discarded. A store of a live register through SP is a spill,
///      and accepting it would let any function with one claim to be
///      probed.
///
///   2. It touches the page SP has just ARRIVED at, i.e. the effective
///      address is provably at SP or below. That is what makes it fault
///      on a guard, which is the instruction's entire purpose. An access
///      anywhere ABOVE SP lands inside space the frame already owns and
///      can fault on nothing.
///
/// Property 2 is the round-5 and round-6 finding, one axis each, and on
/// x86 it is decided over BOTH addressing terms by
/// `x86MemoryOperandReachesStackPointer` — see there for the exhaustive
/// displacement-sign-by-index-presence enumeration.
///
/// Round 5: the recogniser matched the UNTERMINATED prefix
/// `"str\txzr, [sp"`, so `str xzr, [sp, #0x10]` — a Zig `x: u64 = 0`
/// local being zero-initialised — read as a probe. Measured on the
/// object this gate audits: 38 of 1045 functions were classified probed
/// on that basis alone, and in each of them `finishFunction` returned
/// early on `has_probe_touch`, switching off INV-4's unbounded-move
/// detection.
///
/// Round 6: terminating the displacement left the INDEX open.
/// `movq $0x0, (%rsp,%rax)` has an empty displacement and an effective
/// address of SP+rax, so the same laundering worked with the offset in a
/// register.
///
/// The negative controls in the recogniser cells pin both properties on
/// both axes.
fn isProbeTouch(line: []const u8) bool {
    if (aarch64ProbeTouchReachesStackPointer(line, "str\txzr, [sp")) return true;
    if (aarch64ProbeTouchReachesStackPointer(line, "ldr\txzr, [sp")) return true;

    const parts = splitInstruction(line) orelse return false;
    if (syntaxOf(parts.operands) != .x86_att) return false;
    if (operandFieldCount(parts.operands) != 2) return false;

    var iter = operandFields(parts.operands);
    const source = std.mem.trim(u8, iter.next() orelse return false, " \t\r");
    const destination = std.mem.trim(u8, iter.next() orelse return false, " \t\r");

    // LLVM: a ZERO-VALUED write through the stack pointer, in either of
    // the two spellings it emits. The zero matters — a non-zero
    // immediate is data being written, not a page being walked.
    //
    //     movq $0x0, (%rsp)   ; the FIXED-frame probe loop
    //     xorq $0x0, (%rsp)   ; the DYNAMIC (alloca/VLA) probe loop
    //
    // Both appear in a SINGLE object compiled from a fixed 96 KiB frame
    // plus a VLA, and the split is by loop shape rather than subtarget:
    // confirmed at `-mcpu=atom` and `-mcpu=skylake` alike. A recogniser
    // that knew only the store read every VLA-containing function as
    // unprobed, which turns each of its dynamic steps into a reported
    // violation on correctly probed code.
    //
    // `xor $0, x` is a probe by the same argument the zero store is: it
    // moves no information (x ^ 0 == x) and its only architectural
    // effect is to touch the page.
    const is_zero_write = std.mem.startsWith(u8, parts.mnemonic, "mov") or
        std.mem.startsWith(u8, parts.mnemonic, "xor");
    if (is_zero_write) {
        if (!std.mem.eql(u8, source, "$0x0") and !std.mem.eql(u8, source, "$0")) return false;
        if (!fieldIsMemoryReference(destination)) return false;
        if (!isX86StackPointer(operandBaseRegisterText(destination))) return false;
        return x86MemoryOperandReachesStackPointer(destination);
    }

    // Self-hosted x86_64: `testl %esp, <mem through SP>` — a READ whose
    // result is discarded, in either addressing mode (`(%rsp)` for the
    // over-aligned loop, `-0x1000(%rsp,%rax)` for the counted one).
    if (std.mem.startsWith(u8, parts.mnemonic, "test")) {
        if (!isX86StackPointer(source)) return false;
        if (!fieldIsMemoryReference(destination)) return false;
        if (!isX86StackPointer(operandBaseRegisterText(destination))) return false;
        return x86MemoryOperandReachesStackPointer(destination);
    }

    return false;
}

/// True when `line` carries `needle` (an `xzr`-through-SP access) AND
/// the access lands at the page SP has just arrived at.
///
/// The three accepted spellings, and why each reaches:
///
///     str xzr, [sp]              ; SP+0
///     str xzr, [sp, #0x0]        ; SP+0, spelled explicitly
///     str xzr, [sp], #-0x10      ; POST-INDEXED — the ACCESS is at
///                                ; SP+0; SP moves afterwards
///
/// And the rejected one, which is 373 instructions in the audited kernel
/// object and none of them a probe:
///
///     str xzr, [sp, #0x10]       ; a zero-initialised local
///
/// A NEGATIVE displacement is accepted: it reaches BELOW the current SP,
/// which is further into the region the frame is descending through, so
/// it faults on a guard at least as readily as an SP+0 access. The
/// aarch64 backends emit none today; accepting it costs nothing and
/// avoids a false "unprobed" verdict if one ever does.
fn aarch64ProbeTouchReachesStackPointer(line: []const u8, needle: []const u8) bool {
    const at = std.mem.indexOf(u8, line, needle) orelse return false;
    const rest = line[at + needle.len ..];

    // `[sp]` — no displacement. A post-indexed `[sp], #imm` also lands
    // here, and its ACCESS is at SP+0 regardless of the writeback.
    if (std.mem.startsWith(u8, rest, "]")) return true;

    // `[sp, #<imm>]` — pre-indexed or plain offset. The displacement is
    // the whole question.
    if (!std.mem.startsWith(u8, rest, ", #")) return false;
    const immediate_text = rest[3..];
    if (std.mem.startsWith(u8, immediate_text, "-")) return true;
    var end: usize = 0;
    while (end < immediate_text.len and
        (std.ascii.isHex(immediate_text[end]) or immediate_text[end] == 'x')) end += 1;
    const displacement = std.fmt.parseInt(u64, immediate_text[0..end], 0) catch return false;
    return displacement == 0;
}

/// True when an x86 memory operand's access lands at or below the stack
/// pointer — the region a descending frame is reaching into, and the
/// only place a probe can fault on a guard.
///
/// The caller has already established that the operand's BASE is SP. An
/// x86 memory operand is `disp(%base,%index,scale)`, so what remains is
/// THREE syntactic questions — the displacement's SIGN, its MAGNITUDE,
/// and the index's PRESENCE and SCALE — and the accepted set is stated
/// as an exhaustive enumeration over them rather than as a list of
/// literal spellings:
///
///   displacement          | index      | effective address | reaches
///   ----------------------|------------|-------------------|--------
///   empty / 0             | none       | SP                | YES
///   empty / 0             | any        | SP + s*idx        | NO
///   negative, any |d|     | none       | SP - |d|          | YES
///   negative, |d| >= 4096 | scale 1    | SP - |d| + idx    | YES
///   negative, |d| <  4096 | any index  | SP - |d| + s*idx  | NO
///   negative, any |d|     | scale != 1 | SP - |d| + s*idx  | NO
///   positive              | any        | SP + d (+ s*idx)  | NO
///
/// Concretely:
///
///     (%rsp)                  ; SP+0            — reaches
///     0x0(%rsp)               ; SP+0, explicit  — reaches
///     -0x8(%rsp)              ; SP-8, no index  — reaches
///     -0x1000(%rsp,%rax)      ; SP-4096+rax     — reaches (the
///                             ;                   self-hosted counted
///                             ;                   probe loop)
///     -0x1000(%rsp,%rax,8)    ; SP-4096+8*rax   — does NOT reach; the
///                             ;                   scale outruns the base
///     -0x8(%rsp,%rax,8)       ; SP-8+8*rax      — does NOT reach; the
///                             ;                   base is sub-stride
///     (%rsp,%rax)             ; SP+rax          — does NOT reach
///     0x8(%rsp)               ; SP+8            — does NOT reach; a
///                             ;                   zero-initialised local
///
/// The INDEX axis is the round-6 finding. Round 5 terminated the
/// displacement and left `displacement.len == 0` accepting
/// `(%rsp,%rax)`, whose effective address is at or above SP for any
/// non-negative index — the same condition the displacement arm
/// rejects. `subq %rax, %rsp` followed by `movq $0x0, (%rsp,%rax)` was a
/// laundering prologue that yielded zero violations, INV-4 disarmed with
/// the offset moved into a register.
///
/// MAGNITUDE and SCALE are the round-7 finding, and they are the same
/// defect one term to the left. Round 6 left the negative test firing
/// BEFORE the index was ever consulted, so any negative displacement of
/// any size with any index at any scale was admitted — while the
/// justification written for that row covers exactly ONE shape.
///
/// The negative-with-index row is load-bearing, not permissive.
/// `testl %esp, -0x1000(%rsp,%rax)` is the ONLY probe the self-hosted
/// x86_64 backend emits: its loop walks `%rax` from zero up to the frame
/// size IN STRIDE INCREMENTS, so the negative base bounds the access
/// above by SP+0 at the final iteration and the instruction's purpose is
/// to fault before it gets there. Rejecting every indexed operand would
/// make every self-hosted-compiled function read as unprobed — which
/// turns each of its dynamic steps into a reported violation on
/// correctly probed code, the fastest way to get a security gate
/// switched off.
///
/// That argument has two premises, and the rule now encodes both rather
/// than the conclusion alone:
///
///   * the negative base is AT LEAST ONE STRIDE, which is what puts the
///     first iteration a full page below the frame's SP; a sub-stride
///     base shifts a climbing address down by less than a page and
///     descends past no guard;
///   * the index is UNSCALED, because the loop counts in stride units
///     and the address therefore moves one byte per unit; a scale of 2,
///     4, or 8 multiplies the index's contribution and crosses SP+0 in a
///     fraction of the iterations the base was sized for.
///
/// Where either premise fails the argument for admitting the operand
/// fails with it, and the answer is NO.
fn x86MemoryOperandReachesStackPointer(field: []const u8) bool {
    const trimmed = std.mem.trim(u8, field, " \t\r");
    const open = std.mem.indexOfScalar(u8, trimmed, '(') orelse return false;
    const displacement = std.mem.trim(u8, trimmed[0..open], " \t\r");
    const has_index = x86MemoryOperandHasIndexRegister(trimmed);
    if (displacement.len != 0 and displacement[0] == '-') {
        // A BARE negative lands below SP with nothing climbing back up,
        // so it reaches at any magnitude. With an index present the two
        // counted-loop premises are what make it reach, and both are
        // read off the operand text.
        if (!has_index) return true;
        if (!x86MemoryOperandNegativeDisplacementReachesStride(displacement)) return false;
        return x86MemoryOperandIndexIsUnscaled(trimmed);
    }
    // Empty or explicitly-zero displacement: the effective address is SP
    // itself ONLY when no index register adds an unknown non-negative
    // term to it.
    if (has_index) return false;
    if (displacement.len == 0) return true;
    const value = std.fmt.parseInt(u64, displacement, 0) catch return false;
    return value == 0;
}

/// True when an x86 memory operand carries an INDEX register —
/// `(%rsp,%rax)` or `(%rsp,%rax,8)` — as opposed to a bare base.
///
/// AT&T spells the operand `disp(base,index,scale)`, so the index is the
/// second comma-separated field inside the parentheses. Written as its
/// own predicate rather than inline because the recogniser and the
/// probe anti-vacuity cell's INDEPENDENT tally both have to make the
/// same distinction, and the round-6 finding is precisely that two
/// places modelled the same question separately and both got it wrong.
/// Sharing the address arithmetic while keeping the two CLASSIFIERS
/// independent is the correct split: the cell must not delegate its
/// verdict to the code it audits, but it also must not re-derive x86
/// addressing from scratch and drift.
fn x86MemoryOperandHasIndexRegister(field: []const u8) bool {
    const open = std.mem.indexOfScalar(u8, field, '(') orelse return false;
    const close = std.mem.indexOfScalarPos(u8, field, open, ')') orelse field.len;
    const inside = field[open + 1 .. close];
    const comma = std.mem.indexOfScalar(u8, inside, ',') orelse return false;
    return std.mem.trim(u8, inside[comma + 1 ..], " \t\r").len != 0;
}

/// True when a NEGATIVE displacement's magnitude is at least one probe
/// stride — the first premise of the counted-loop argument.
///
/// `displacement` is the raw operand text left of the `(`, including its
/// leading `-`. An unparsable magnitude answers FALSE: the premise is
/// what licenses admitting the operand, so a magnitude the gate cannot
/// read is a premise it cannot establish, and the fail-closed answer is
/// the only sound one for a security recogniser.
///
/// Shared by the recogniser and the anti-vacuity tally for the same
/// reason `x86MemoryOperandHasIndexRegister` is: the address ARITHMETIC
/// must be single-sourced or the two independent classifiers drift, and
/// round 7 is the third consecutive round in which they drifted together
/// on a question neither had written down.
fn x86MemoryOperandNegativeDisplacementReachesStride(displacement: []const u8) bool {
    if (displacement.len < 2 or displacement[0] != '-') return false;
    const magnitude = std.fmt.parseInt(u64, displacement[1..], 0) catch return false;
    return magnitude >= probe_stride_bytes;
}

/// True when an x86 memory operand's index is UNSCALED — the second
/// premise of the counted-loop argument.
///
/// AT&T spells the operand `disp(base,index,scale)`, so the scale is the
/// THIRD comma-separated field inside the parentheses; its absence means
/// scale 1, and an explicit `,1` means the same address. Anything else
/// multiplies the index's contribution to the effective address, so the
/// negative base no longer bounds the walk by the number of iterations
/// it was sized for.
///
/// An unparsable or absent-with-a-trailing-comma scale answers FALSE for
/// the same fail-closed reason the magnitude predicate does: a premise
/// the gate cannot read is a premise it cannot establish.
///
/// A bare base with no index at all also answers FALSE — the question is
/// meaningless there, and the caller must have established index
/// presence with `x86MemoryOperandHasIndexRegister` first. Returning
/// FALSE rather than TRUE keeps a misuse fail-closed.
fn x86MemoryOperandIndexIsUnscaled(field: []const u8) bool {
    const open = std.mem.indexOfScalar(u8, field, '(') orelse return false;
    const close = std.mem.indexOfScalarPos(u8, field, open, ')') orelse field.len;
    const inside = field[open + 1 .. close];
    const first_comma = std.mem.indexOfScalar(u8, inside, ',') orelse return false;
    const after_index = inside[first_comma + 1 ..];
    const second_comma = std.mem.indexOfScalar(u8, after_index, ',') orelse {
        // No scale field: `(%rsp,%rax)` is scale 1 by definition. The
        // index itself must be non-empty, or there is no index to scale.
        return std.mem.trim(u8, after_index, " \t\r").len != 0;
    };
    if (std.mem.trim(u8, after_index[0..second_comma], " \t\r").len == 0) return false;
    const scale_text = std.mem.trim(u8, after_index[second_comma + 1 ..], " \t\r");
    const scale = std.fmt.parseInt(u64, scale_text, 0) catch return false;
    return scale == 1;
}

/// Walk every function in `listing` and collect violations: any single
/// SP step of at least the stride, and any runtime-sized SP move in a
/// function that contains no probe touch.
///
/// Runtime-sized moves come in two shapes and both are collected: the
/// `sub sp, sp, xN` form, decodable from one line, and the `mov sp, xN`
/// form, which needs the function's whole instruction stream to tell a
/// descent from a stack switch (`classifyStackPointerInstall`). The
/// per-function instruction lines are therefore buffered as the walk
/// goes and the `mov sp` classification runs at the function boundary,
/// which is also where the probe-touch decision is already made.
///
/// Symbol names borrow `listing`; the caller must keep it alive.
fn findGuardViolations(
    allocator: std.mem.Allocator,
    listing: []const u8,
) !std.ArrayListUnmanaged(Violation) {
    var violations: std.ArrayListUnmanaged(Violation) = .empty;
    errdefer violations.deinit(allocator);

    // Per-function accumulation: a dynamic step is only a violation if
    // the function has no probe touch anywhere, so the decision cannot
    // be made until the function ends.
    var current_symbol: []const u8 = "<before first symbol>";
    var function_has_probe_touch = false;
    var pending_dynamic: ?SpStep = null;

    // The current function's instruction lines, and the indices within
    // them of every `mov sp, xN` seen. Reused across functions.
    var instruction_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer instruction_lines.deinit(allocator);
    var stack_pointer_installs: std.ArrayListUnmanaged(usize) = .empty;
    defer stack_pointer_installs.deinit(allocator);

    const finishFunction = struct {
        fn run(
            gpa: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(Violation),
            symbol: []const u8,
            has_probe_touch: bool,
            dynamic_sub: ?SpStep,
            lines: []const []const u8,
            installs: []const usize,
        ) !void {
            if (has_probe_touch) return;
            if (dynamic_sub) |step| {
                try out.append(gpa, .{ .symbol = symbol, .step = step });
                return;
            }
            // Report only the FIRST descending install, matching the
            // `sub` arm: one unbounded move already condemns the
            // function, and listing every one would bury the report.
            for (installs) |install_index| {
                if (classifyStackPointerInstall(lines, install_index) != .descent) continue;
                const line = lines[install_index];
                try out.append(gpa, .{
                    .symbol = symbol,
                    .step = .{ .address = parseAddress(line), .bytes = null, .text = line },
                });
                return;
            }
        }
    }.run;

    var line_iter = std.mem.splitScalar(u8, listing, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        // Function labels are un-indented, tab-free, and end in ':'.
        const is_label = line.len != 0 and line[line.len - 1] == ':' and
            std.mem.indexOfScalar(u8, line, '\t') == null;
        if (is_label) {
            try finishFunction(
                allocator,
                &violations,
                current_symbol,
                function_has_probe_touch,
                pending_dynamic,
                instruction_lines.items,
                stack_pointer_installs.items,
            );
            current_symbol = line[0 .. line.len - 1];
            function_has_probe_touch = false;
            pending_dynamic = null;
            instruction_lines.clearRetainingCapacity();
            stack_pointer_installs.clearRetainingCapacity();
            continue;
        }

        if (isProbeTouch(line)) function_has_probe_touch = true;

        if (splitInstruction(line) != null) {
            if (movIntoStackPointerSource(line) != null) {
                try stack_pointer_installs.append(allocator, instruction_lines.items.len);
            }
            try instruction_lines.append(allocator, line);
        }

        const step = decodeSpStep(line) orelse continue;
        if (step.bytes) |bytes| {
            // An immediate step LARGER than the stride skips whole
            // pages: nothing between the old and new SP is ever
            // touched, so a guard sitting in that span is jumped
            // clean over. A step of exactly the stride is what the
            // probe loop itself emits and is safe — it lands on the
            // adjacent page, which the paired touch then faults on
            // (INV-1: no step may EXCEED the guard length).
            if (bytes > probe_stride_bytes) {
                try violations.append(allocator, .{ .symbol = current_symbol, .step = step });
            }
        } else if (pending_dynamic == null) {
            // Record the first runtime-sized move; whether it is a
            // violation depends on the function's probe touches.
            pending_dynamic = step;
        }
    }

    try finishFunction(
        allocator,
        &violations,
        current_symbol,
        function_has_probe_touch,
        pending_dynamic,
        instruction_lines.items,
        stack_pointer_installs.items,
    );
    return violations;
}

// ---------------------------------------------------------------------------
// The gate
// ---------------------------------------------------------------------------

test "P0-14 gate: no fiber-executed function steps SP past the guard unprobed" {
    if (@import("builtin").cpu.arch != .aarch64 or !@import("builtin").os.tag.isDarwin()) {
        // The SP decoder and the `--macho` disassembly are specific to
        // the primary target. The fork's own cells cover the other
        // matrix cells on their own fixtures.
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;

    const repository_root = try resolveRepositoryRoot(allocator);
    defer allocator.free(repository_root);
    const zig_executable = try resolveZigExecutable(allocator);
    defer allocator.free(zig_executable);

    // The ~36 s compile+disassemble runs only when something that can
    // change the verdict has changed. See the verdict-cache block
    // comment for what the digest covers and why each ingredient is
    // load-bearing; on a miss the gate does exactly the work it always
    // did.
    const input_digest = try computeInputDigest(allocator, repository_root, zig_executable);
    if (cachedPassExists(allocator, repository_root, input_digest)) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const object_path = try buildKernelObject(allocator, &tmp);
    defer allocator.free(object_path);

    const listing = try disassemble(allocator, object_path);
    defer allocator.free(listing);

    var violations = try findGuardViolations(allocator, listing);
    defer violations.deinit(allocator);

    if (violations.items.len == 0) {
        // Only a PASS is recorded. A failing verdict re-runs every time
        // so the report always arrives with the listing that produced
        // it.
        recordPass(allocator, repository_root, input_digest);
        return;
    }

    std.debug.print(
        "\n=== P0-14 STACK-CLASH GATE: {d} unprobed over-guard SP steps in the concurrency-kernel object ===\n" ++
            "Each of these functions can move SP past a fiber stack's {d}-byte guard in ONE\n" ++
            "instruction and then store, landing in the ADJACENT fiber's live stack.\n\n",
        .{ violations.items.len, probe_stride_bytes },
    );
    // Report the worst offenders first — the biggest steps are the ones
    // that clear the largest guards.
    std.mem.sort(Violation, violations.items, {}, struct {
        fn worseFirst(_: void, left: Violation, right: Violation) bool {
            const left_bytes = left.step.bytes orelse std.math.maxInt(u64);
            const right_bytes = right.step.bytes orelse std.math.maxInt(u64);
            return left_bytes > right_bytes;
        }
    }.worseFirst);

    const report_limit = 12;
    for (violations.items, 0..) |violation, index| {
        if (index == report_limit) {
            std.debug.print("  ... and {d} more\n", .{violations.items.len - report_limit});
            break;
        }
        if (violation.step.bytes) |bytes| {
            std.debug.print(
                "  {s}\n    0x{x}: {d} bytes ({d} guard strides) —{s}\n",
                .{ violation.symbol, violation.step.address, bytes, bytes / probe_stride_bytes, violation.step.text },
            );
        } else {
            std.debug.print(
                "  {s}\n    0x{x}: RUNTIME-SIZED move with no probe touch —{s}\n",
                .{ violation.symbol, violation.step.address, violation.step.text },
            );
        }
    }
    return error.TestUnexpectedResult;
}

// ---------------------------------------------------------------------------
// The gate's own correctness (RED-12d: the gate must not pass vacuously)
// ---------------------------------------------------------------------------

test "P0-14 gate: the decoder reads immediate, page-shifted, and register SP steps" {
    // A gate that silently failed to decode `sub sp` would report zero
    // violations on an object full of them. These cells pin the decoder
    // against synthetic listings whose answers are known by hand.
    const shifted = decodeSpStep("   5b3a0:\tff 23 42 d1\tsub\tsp, sp, #0x88, lsl #12").?;
    try std.testing.expectEqual(@as(u64, 0x88 << 12), shifted.bytes.?);
    try std.testing.expectEqual(@as(u64, 0x5b3a0), shifted.address);

    const plain = decodeSpStep("      34:\tff 83 00 d1\tsub\tsp, sp, #0x20").?;
    try std.testing.expectEqual(@as(u64, 0x20), plain.bytes.?);

    const dynamic = decodeSpStep("      14:\t08 01 09 cb\tsub\tsp, sp, x9").?;
    try std.testing.expect(dynamic.bytes == null);

    // Not an SP decrement: a different destination register, and an
    // ADD. Either mis-decoded would inflate the violation count.
    try std.testing.expect(decodeSpStep("      14:\t08 01 09 cb\tsub\tx8, x8, x9") == null);
    try std.testing.expect(decodeSpStep("      5c:\tfd 43 00 91\tadd\tx29, sp, #0x10") == null);
}

test "P0-14 gate: a probed prologue passes and an unprobed one fails" {
    // The positive and negative controls for the whole gate, run
    // against hand-written listings so they hold regardless of what any
    // real object currently contains.
    //
    // Written as quoted strings rather than `\\` multiline literals
    // because objdump separates the address, encoding, mnemonic, and
    // operands with REAL TAB characters, which the decoder matches on —
    // a multiline literal would embed the two characters `\` and `t`
    // and every one of these controls would decode to nothing, leaving
    // the gate's own tests vacuously green.
    const allocator = std.testing.allocator;

    // COMPLIANT: the inline-asm probe loop — one stride per step with a
    // touch between, exactly what LLVM emits for
    // probe-stack="inline-asm" / stack-probe-size="4096". The step is
    // exactly one stride, which is safe: it lands on the immediately
    // adjacent page and the paired touch faults there if it is a guard.
    // A gate that rejected this would reject the fix itself.
    const probed_listing =
        "_probed:\n" ++
        "       0:\tff 07 40 d1\tsub\tsp, sp, #0x1, lsl #12\n" ++
        "       4:\tff 03 00 91\tcmp\tsp, x9\n" ++
        "       8:\tff 03 00 f9\tstr\txzr, [sp]\n" ++
        "       c:\tff 03 00 54\tb.ne\t0x0\n";
    var probed_violations = try findGuardViolations(allocator, probed_listing);
    defer probed_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), probed_violations.items.len);

    // VIOLATION: the crypto.tls.Server.init shape — 34 guard pages in
    // one instruction, then a store.
    const unprobed_listing =
        "_crypto.tls.Server.init:\n" ++
        "   5bf60:\tff 23 42 d1\tsub\tsp, sp, #0x88, lsl #12\n" ++
        "   5bf64:\tff c3 2b d1\tsub\tsp, sp, #0xaf0\n" ++
        "   5bf68:\ta8 83 19 f8\tstur\tx8, [x29, #-0x68]\n";
    var unprobed_violations = try findGuardViolations(allocator, unprobed_listing);
    defer unprobed_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), unprobed_violations.items.len);
    try std.testing.expectEqual(@as(u64, 0x88 << 12), unprobed_violations.items[0].step.bytes.?);
    try std.testing.expectEqualStrings("_crypto.tls.Server.init", unprobed_violations.items[0].symbol);

    // A runtime-sized move with NO probe touch anywhere in the function
    // is a violation (INV-5): no static bound can cover it.
    const dynamic_listing =
        "_dynamic_frame:\n" ++
        "      14:\t08 01 09 cb\tsub\tsp, sp, x9\n" ++
        "      1c:\t01 01 00 39\tstrb\tw1, [x8]\n";
    var dynamic_violations = try findGuardViolations(allocator, dynamic_listing);
    defer dynamic_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), dynamic_violations.items.len);
    try std.testing.expect(dynamic_violations.items[0].step.bytes == null);

    // The same runtime-sized move WITH a probe touch is compliant.
    const probed_dynamic_listing =
        "_probed_dynamic_frame:\n" ++
        "      10:\tff 03 00 f9\tstr\txzr, [sp]\n" ++
        "      14:\t08 01 09 cb\tsub\tsp, sp, x9\n" ++
        "      1c:\t01 01 00 39\tstrb\tw1, [x8]\n";
    var probed_dynamic_violations = try findGuardViolations(allocator, probed_dynamic_listing);
    defer probed_dynamic_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), probed_dynamic_violations.items.len);

    // A sub-stride frame is not a violation in any shape (INV-6: small
    // frames pay nothing and are not asked to probe).
    const small_listing =
        "_small_frame:\n" ++
        "       0:\tff 43 01 d1\tsub\tsp, sp, #0x50\n" ++
        "       c:\te0 03 00 39\tstrb\tw0, [sp]\n";
    var small_violations = try findGuardViolations(allocator, small_listing);
    defer small_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), small_violations.items.len);
}

test "P0-14 gate: the kernel unit imports nothing outside its own directory" {
    // The verdict cache keys on every `.zig` file in
    // `src/runtime/concurrency`, which is only the complete input set
    // while the unit is SELF-CONTAINED. If a kernel source ever gained
    // an `@import("../something.zig")`, that file would be outside the
    // digest and a change to it would serve a STALE PASS — a security
    // gate reporting a verdict for code that is no longer there.
    //
    // The claim is therefore checked rather than assumed, and checked
    // cheaply (a text scan of 37 small files, no compile), so it cannot
    // rot silently the way the comment alone would.
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const repository_root = try resolveRepositoryRoot(allocator);
    defer allocator.free(repository_root);
    const kernel_directory_path = try std.fs.path.join(allocator, &.{
        repository_root,
        kernel_unit_relative_dir,
    });
    defer allocator.free(kernel_directory_path);

    var kernel_directory = try std.Io.Dir.cwd().openDir(io, kernel_directory_path, .{ .iterate = true });
    defer kernel_directory.close(io);

    var escaping_imports: usize = 0;
    var scanned_files: usize = 0;
    var directory_iterator = kernel_directory.iterate();
    while (try directory_iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const source = try kernel_directory.readFileAlloc(io, entry.name, allocator, .unlimited);
        defer allocator.free(source);
        scanned_files += 1;

        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, source, search_from, "@import(\"")) |import_at| {
            const path_start = import_at + "@import(\"".len;
            const path_end = std.mem.indexOfScalarPos(u8, source, path_start, '"') orelse break;
            const imported = source[path_start..path_end];
            search_from = path_end;
            // `std` and `builtin` are compiler-provided, not files in
            // the tree; a plain relative name stays in this directory.
            if (std.mem.eql(u8, imported, "std") or std.mem.eql(u8, imported, "builtin")) continue;
            if (std.mem.indexOf(u8, imported, "/") == null) continue;
            std.debug.print(
                "\n=== P0-14 GATE CACHE: {s} imports `{s}`, outside the kernel unit ===\n" ++
                    "The verdict cache digests only `{s}`, so a change to that file would\n" ++
                    "serve a STALE PASS. Add its directory to `computeInputDigest`.\n",
                .{ entry.name, imported, kernel_unit_relative_dir },
            );
            escaping_imports += 1;
        }
    }

    try std.testing.expectEqual(@as(usize, 0), escaping_imports);
    // Non-vacuous: a broken path or an empty directory would otherwise
    // report zero escapes just as happily.
    try std.testing.expect(scanned_files >= 10);
}

test "P0-14 gate: the verdict cache key covers the compiler, sources, and the analysis" {
    // The cache is only sound while its key moves whenever the verdict
    // can. Each ingredient here is one whose OMISSION would produce a
    // stale PASS across exactly the regression the gate exists to
    // catch, so each is perturbed and the digest must change.
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const repository_root = try resolveRepositoryRoot(allocator);
    defer allocator.free(repository_root);
    const zig_executable = try resolveZigExecutable(allocator);
    defer allocator.free(zig_executable);

    const baseline = try computeInputDigest(allocator, repository_root, zig_executable);

    // Stable: the same inputs give the same digest. Without this, every
    // comparison below would "pass" trivially on a digest that was
    // simply random.
    const repeated = try computeInputDigest(allocator, repository_root, zig_executable);
    try std.testing.expectEqualSlices(u8, &baseline, &repeated);

    // A KERNEL SOURCE change moves the digest. Perturbed in a scratch
    // copy of the tree rather than in place, so a failure here cannot
    // leave the real sources modified.
    var scratch = std.testing.tmpDir(.{});
    defer scratch.cleanup();
    // Sentinel-terminated on purpose: `realPathFileAlloc` returns a
    // `dupeZ` allocation, and `allocator.free` must see the sentinel in
    // the slice type to release the full buffer (the same convention
    // `resolveRepositoryRoot` documents above; typing this `[]u8` frees
    // one byte short and the test allocator reports a size mismatch).
    const scratch_root: [:0]u8 = try scratch.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(scratch_root);

    const scratch_kernel_path = try std.fs.path.join(allocator, &.{ scratch_root, kernel_unit_relative_dir });
    defer allocator.free(scratch_kernel_path);
    try std.Io.Dir.cwd().createDirPath(io, scratch_kernel_path);

    const real_kernel_path = try std.fs.path.join(allocator, &.{ repository_root, kernel_unit_relative_dir });
    defer allocator.free(real_kernel_path);
    var real_kernel = try std.Io.Dir.cwd().openDir(io, real_kernel_path, .{ .iterate = true });
    defer real_kernel.close(io);
    var scratch_kernel = try std.Io.Dir.cwd().openDir(io, scratch_kernel_path, .{});
    defer scratch_kernel.close(io);

    var copy_iterator = real_kernel.iterate();
    while (try copy_iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const source = try real_kernel.readFileAlloc(io, entry.name, allocator, .unlimited);
        defer allocator.free(source);
        try scratch_kernel.writeFile(io, .{ .sub_path = entry.name, .data = source });
    }

    const scratch_baseline = try computeInputDigest(allocator, scratch_root, zig_executable);

    const original = try scratch_kernel.readFileAlloc(io, kernel_root_basename, allocator, .unlimited);
    defer allocator.free(original);
    const perturbed = try std.fmt.allocPrint(allocator, "{s}\n// P0-14 cache-key probe\n", .{original});
    defer allocator.free(perturbed);
    try scratch_kernel.writeFile(io, .{ .sub_path = kernel_root_basename, .data = perturbed });

    const after_source_change = try computeInputDigest(allocator, scratch_root, zig_executable);
    try std.testing.expect(!std.mem.eql(u8, &scratch_baseline, &after_source_change));

    // A COMPILER change moves the digest — the case a mtime- or
    // version-string-keyed cache would miss, and the one that matters
    // most: a backend that stops emitting probes is precisely what this
    // gate is for.
    const scratch_compiler_path = try std.fs.path.join(allocator, &.{ scratch_root, "pretend-zig" });
    defer allocator.free(scratch_compiler_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = scratch_compiler_path, .data = "not the real compiler" });
    const after_compiler_change = try computeInputDigest(allocator, scratch_root, scratch_compiler_path);
    try std.testing.expect(!std.mem.eql(u8, &scratch_baseline, &after_compiler_change));
    try std.testing.expect(!std.mem.eql(u8, &after_source_change, &after_compiler_change));

    // And the ANALYSIS itself is in the key: this file's source is
    // hashed, so a decoder change (the `mov sp` work is exactly one)
    // invalidates rather than serving a verdict the current analysis
    // never produced. Asserted by construction — the digest above
    // consumed `@embedFile` of this file — and pinned here so deleting
    // that line fails a test rather than passing silently.
    try std.testing.expect(std.mem.indexOf(
        u8,
        @embedFile("fiber_stack_probing_gate_test.zig"),
        "hasher.update(@embedFile(\"fiber_stack_probing_gate_test.zig\"));",
    ) != null);

    // A FORK STANDARD LIBRARY change moves the digest.
    //
    // This is the ingredient whose omission was the round-2 finding: the
    // audited object LINKS std, `crypto.tls.Server.init` is the very
    // 557056-byte frame the program exists for, and 69 `crypto.tls`
    // functions appear in the listing — so editing the installed
    // `lib/std` changed what the gate would find while leaving every
    // previously-keyed input byte-identical. Having the stdlib IN the
    // digest is not the same as proving a change MOVES it, so this arm
    // proves it.
    //
    // Built as a scratch install prefix rather than by touching the real
    // installed tree: `hashForkStandardLibrary` derives `<prefix>/lib/zig`
    // from the compiler path it is given, so a fake `<scratch>/bin/zig`
    // with a `<scratch>/lib/zig/std` beside it exercises the same code
    // against files this test owns. Perturbing the real tree would
    // corrupt every other build on the machine.
    {
        const scratch_bin = try std.fs.path.join(allocator, &.{ scratch_root, "bin" });
        defer allocator.free(scratch_bin);
        try std.Io.Dir.cwd().createDirPath(io, scratch_bin);
        const scratch_zig = try std.fs.path.join(allocator, &.{ scratch_bin, "zig" });
        defer allocator.free(scratch_zig);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = scratch_zig, .data = "fake compiler" });

        const scratch_crypto = try std.fs.path.join(allocator, &.{ scratch_root, "lib", "zig", "std", "crypto" });
        defer allocator.free(scratch_crypto);
        try std.Io.Dir.cwd().createDirPath(io, scratch_crypto);
        const scratch_tls = try std.fs.path.join(allocator, &.{ scratch_crypto, "tls.zig" });
        defer allocator.free(scratch_tls);

        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = scratch_tls, .data = "// tls v1" });
        const with_first_stdlib = try computeInputDigest(allocator, scratch_root, scratch_zig);

        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = scratch_tls, .data = "// tls v2" });
        const with_second_stdlib = try computeInputDigest(allocator, scratch_root, scratch_zig);

        // Only the std file changed — same kernel sources, same
        // (fake) compiler bytes, same gate source, same flags.
        try std.testing.expect(!std.mem.eql(u8, &with_first_stdlib, &with_second_stdlib));
    }
}

test "P0-14 gate: the `mov sp, xN` dynamic frame is caught" {
    // THE RED CONTROL for the shape the gate was blind to. This is the
    // AArch64 dynamic-frame lowering as the backend actually emits it —
    // verbatim from `zig cc -O2 -target aarch64-macos` on a C VLA
    // (`char buf[n]`). There is NO `sub sp, sp` anywhere in it, so a
    // decoder that recognises only the `sub` form reports ZERO
    // violations for a function that moves SP by an unbounded runtime
    // amount and hands the pointer to a callee that writes through it.
    const allocator = std.testing.allocator;

    const vla_listing =
        "_p014Vla:\n" ++
        "       0:\tfd 7b bf a9\tstp\tx29, x30, [sp, #-0x10]!\n" ++
        "       4:\tfd 03 00 91\tmov\tx29, sp\n" ++
        "       8:\te1 03 00 aa\tmov\tx1, x0\n" ++
        "       c:\te8 03 00 91\tmov\tx8, sp\n" ++
        "      10:\t09 3c 00 91\tadd\tx9, x0, #0xf\n" ++
        "      14:\t29 ed 7c 92\tand\tx9, x9, #0xfffffffffffffff0\n" ++
        "      18:\t00 01 09 cb\tsub\tx0, x8, x9\n" ++
        "      1c:\t1f 00 00 91\tmov\tsp, x0\n" ++
        "      20:\t00 00 00 94\tbl\t_sink\n" ++
        "      24:\tbf 03 00 91\tmov\tsp, x29\n" ++
        "      28:\tfd 7b c1 a8\tldp\tx29, x30, [sp], #0x10\n" ++
        "      2c:\tc0 03 5f d6\tret\n";
    var vla_violations = try findGuardViolations(allocator, vla_listing);
    defer vla_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), vla_violations.items.len);
    try std.testing.expect(vla_violations.items[0].step.bytes == null);
    try std.testing.expectEqual(@as(u64, 0x1c), vla_violations.items[0].step.address);
    try std.testing.expectEqualStrings("_p014Vla", vla_violations.items[0].symbol);

    // The shifted variant (`char buf[n * 4096]`), whose descent is
    // computed with an inline `lsl #12`.
    const big_vla_listing =
        "_p014BigVla:\n" ++
        "      30:\tfd 7b bf a9\tstp\tx29, x30, [sp, #-0x10]!\n" ++
        "      34:\tfd 03 00 91\tmov\tx29, sp\n" ++
        "      3c:\te8 03 00 91\tmov\tx8, sp\n" ++
        "      40:\t00 31 00 cb\tsub\tx0, x8, x0, lsl #12\n" ++
        "      44:\t1f 00 00 91\tmov\tsp, x0\n" ++
        "      48:\t00 00 00 94\tbl\t_sink\n" ++
        "      4c:\tbf 03 00 91\tmov\tsp, x29\n" ++
        "      54:\tc0 03 5f d6\tret\n";
    var big_violations = try findGuardViolations(allocator, big_vla_listing);
    defer big_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), big_violations.items.len);
    try std.testing.expectEqual(@as(u64, 0x44), big_violations.items[0].step.address);

    // The SAME descent with a probe touch is compliant — the dynamic
    // arm's existing rule (INV-5), now reached through the `mov` shape
    // too.
    const probed_vla_listing =
        "_probed_dynamic:\n" ++
        "       0:\te8 03 00 91\tmov\tx8, sp\n" ++
        "       4:\t00 01 09 cb\tsub\tx0, x8, x9\n" ++
        "       8:\tff 03 00 f9\tstr\txzr, [sp]\n" ++
        "       c:\t1f 00 00 91\tmov\tsp, x0\n";
    var probed_violations = try findGuardViolations(allocator, probed_vla_listing);
    defer probed_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), probed_violations.items.len);
}

test "P0-14 gate: a stack SWITCH through `mov sp, xN` is not a descent" {
    // The other side of the classification, and why the rule cannot be
    // "any `mov sp, xN` is a violation". This is Zap's OWN fiber context
    // switch, verbatim from the shipped concurrency-kernel object: SP is
    // installed from a value LOADED OUT OF MEMORY (the saved context),
    // so it moves to a DIFFERENT stack — which has its own guard — not
    // down within this frame. A probe there would be meaningless.
    //
    // Non-vacuous by measurement: the shipped kernel object contains 54
    // of these across 25 functions, 20 of them in functions with no
    // probe touch. A rule that flagged them would put 20 permanent false
    // violations into a standing gate, which is how a security gate gets
    // switched off.
    const allocator = std.testing.allocator;

    const switch_listing =
        "_fiber_context.fiberMain:\n" ++
        "   39110:\t43 08 40 f9\tldr\tx3, [x2, #0x10]\n" ++
        "   39114:\te4 03 00 91\tmov\tx4, sp\n" ++
        "   39118:\t04 74 00 a9\tstp\tx4, x29, [x0]\n" ++
        "   3911c:\ta5 00 00 10\tadr\tx5, #20\n" ++
        "   39120:\t44 74 40 a9\tldp\tx4, x29, [x2]\n" ++
        "   39124:\t05 08 00 f9\tstr\tx5, [x0, #0x10]\n" ++
        "   39128:\t9f 00 00 91\tmov\tsp, x4\n" ++
        "   3912c:\t60 00 1f d6\tbr\tx3\n";
    var switch_violations = try findGuardViolations(allocator, switch_listing);
    defer switch_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), switch_violations.items.len);

    // NEGATIVE CONTROL: `mov sp, x29` in a function that never
    // established x29 as its frame pointer, and reached it by
    // SUBTRACTING from a copy of SP. Recognising the restore by register
    // NUMBER rather than by "the reaching definition is a plain copy of
    // SP" would wave this genuine descent through.
    const impostor_listing =
        "_impostor:\n" ++
        "       0:\tfd 03 00 91\tmov\tx29, sp\n" ++
        "       4:\tbd 03 09 cb\tsub\tx29, x29, x9\n" ++
        "       8:\tbf 03 00 91\tmov\tsp, x29\n";
    var impostor_violations = try findGuardViolations(allocator, impostor_listing);
    defer impostor_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), impostor_violations.items.len);
    try std.testing.expect(impostor_violations.items[0].step.bytes == null);

    // And the honest epilogue restore, which must stay silent.
    const restore_listing =
        "_ordinary_frame:\n" ++
        "       0:\tfd 03 00 91\tmov\tx29, sp\n" ++
        "       4:\tff 43 01 d1\tsub\tsp, sp, #0x50\n" ++
        "       8:\tbf 03 00 91\tmov\tsp, x29\n" ++
        "       c:\tc0 03 5f d6\tret\n";
    var restore_violations = try findGuardViolations(allocator, restore_listing);
    defer restore_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), restore_violations.items.len);
}

test "P0-14 gate: the `and sp, xN, #-align` over-aligned frame is caught" {
    // THE RED CONTROL for the third SP-install spelling, and the one a
    // decoder built around `sub` and `mov` does not see at all.
    //
    // When a frame holds an object aligned beyond the ABI's 16 bytes,
    // the backend cannot reach it by subtraction alone — the result has
    // to be rounded DOWN to the object's alignment — so it computes a
    // candidate in a general register and installs SP by MASKING.
    //
    // Verbatim `objdump -d --macho` output from this tree's installed
    // fork compiler:
    //
    //   zig build-obj andsp.zig -OReleaseSafe \
    //     -target aarch64-macos-none -fno-stack-check
    //
    // on `var buffer: [65536]u8 align(65536)`. The whole 65536-byte
    // descent — 4 guard pages on Darwin's 16 KiB guard, 16 on Linux's
    // 4 KiB — happens in the single `and` at 0x18, with ZERO probe
    // touches anywhere in the function, and the store at 0x4c lands
    // there immediately.
    const allocator = std.testing.allocator;

    const over_aligned_listing =
        "_p014OverAligned:\n" ++
        "       0:\tfc 6f bd a9\tstp\tx28, x27, [sp, #-0x30]!\n" ++
        "       4:\tf4 4f 01 a9\tstp\tx20, x19, [sp, #0x10]\n" ++
        "       8:\tfd 7b 02 a9\tstp\tx29, x30, [sp, #0x20]\n" ++
        "       c:\tfd 83 00 91\tadd\tx29, sp, #0x20\n" ++
        "      10:\te9 7f 40 d1\tsub\tx9, sp, #0x1f, lsl #12\n" ++
        "      14:\t29 41 3f d1\tsub\tx9, x9, #0xfd0\n" ++
        "      18:\t3f bd 70 92\tand\tsp, x9, #0xffffffffffff0000\n" ++
        "      1c:\tf3 03 00 aa\tmov\tx19, x0\n" ++
        "      4c:\tf3 03 00 39\tstrb\tw19, [sp]\n" ++
        "      90:\tbf 83 00 d1\tsub\tsp, x29, #0x20\n" ++
        "      94:\tfd 7b 42 a9\tldp\tx29, x30, [sp, #0x20]\n" ++
        "      9c:\tfc 6f c3 a8\tldp\tx28, x27, [sp], #0x30\n" ++
        "      a0:\tc0 03 5f d6\tret\n";

    var violations = try findGuardViolations(allocator, over_aligned_listing);
    defer violations.deinit(allocator);

    // Exactly one, at the `and`. The epilogue's `sub sp, x29, #0x20` at
    // 0x90 ALSO writes SP from a general register, but x29's reaching
    // definition is `add x29, sp, #0x20` — an offset ABOVE the entry SP
    // — so it restores rather than descends and must not be counted.
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expect(violations.items[0].step.bytes == null);
    try std.testing.expectEqual(@as(u64, 0x18), violations.items[0].step.address);
}

test "P0-14 gate: the probed over-aligned frame yields no violation" {
    // THE NEGATIVE CONTROL, and the reason the rule cannot be "any `and`
    // into SP is a violation". Same source, same compiler, same optimize
    // mode — only `-fstack-check` instead of `-fno-stack-check`:
    //
    //   zig build-obj andsp.zig -OReleaseSafe \
    //     -target aarch64-macos-none -fstack-check
    //
    // The masking has moved OFF SP (`and x9, x9, #...` at 0x18), a
    // stride-stepping loop walks down to the target touching each page,
    // and SP is finally installed by `mov sp, x9` from a register the
    // loop has already validated.
    //
    // A gate that flagged the masking spelling would report a violation
    // here — on correctly probed code — and a security gate with a
    // permanent false positive is a security gate someone turns off.
    const allocator = std.testing.allocator;

    const probed_listing =
        "_p014OverAligned:\n" ++
        "       0:\tfc 6f bd a9\tstp\tx28, x27, [sp, #-0x30]!\n" ++
        "       4:\tf4 4f 01 a9\tstp\tx20, x19, [sp, #0x10]\n" ++
        "       8:\tfd 7b 02 a9\tstp\tx29, x30, [sp, #0x20]\n" ++
        "       c:\tfd 83 00 91\tadd\tx29, sp, #0x20\n" ++
        "      10:\te9 7f 40 d1\tsub\tx9, sp, #0x1f, lsl #12\n" ++
        "      14:\t29 41 3f d1\tsub\tx9, x9, #0xfd0\n" ++
        "      18:\t29 bd 70 92\tand\tx9, x9, #0xffffffffffff0000\n" ++
        "      1c:\tff 07 40 d1\tsub\tsp, sp, #0x1, lsl #12\n" ++
        "      20:\tff 63 29 eb\tcmp\tsp, x9\n" ++
        "      24:\tad 00 00 54\tb.le\t0x38\n" ++
        "      28:\tff 03 00 f9\tstr\txzr, [sp]\n" ++
        "      2c:\tff 07 40 d1\tsub\tsp, sp, #0x1, lsl #12\n" ++
        "      30:\tff 63 29 eb\tcmp\tsp, x9\n" ++
        "      34:\tac ff ff 54\tb.gt\t0x28\n" ++
        "      38:\t3f 01 00 91\tmov\tsp, x9\n" ++
        "      3c:\tff 03 40 f9\tldr\txzr, [sp]\n" ++
        "      40:\tf3 03 00 aa\tmov\tx19, x0\n" ++
        "      90:\tbf 83 00 d1\tsub\tsp, x29, #0x20\n" ++
        "      a0:\tc0 03 5f d6\tret\n";

    var violations = try findGuardViolations(allocator, probed_listing);
    defer violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), violations.items.len);
}

test "P0-14 gate: every register-source SP-write spelling is classified" {
    // The AUDIT that stops the decoder being a list of spellings someone
    // happened to hit. AArch64 installs SP from a general register in
    // several encodings — `orr sp, xN, xzr` is `mov`'s canonical alias,
    // `add sp, xN, xM` is the register-form addition, `and sp, xN, #imm`
    // is the over-aligned frame — and each must reach the same
    // provenance classifier rather than fall through undecoded.
    //
    // Kept in lockstep with the fork's identical audit in
    // `src/stack_probing_test.zig`: the two decoders read the same
    // instruction set and a spelling either sees and the other misses is
    // a hole in whichever gate misses it.
    const allocator = std.testing.allocator;

    const spellings = [_][]const u8{
        "       8:\t3f 00 09 aa\torr\tsp, x9, xzr\n",
        "       8:\t3f 01 0a 8b\tadd\tsp, x9, x10\n",
        "       8:\t3f bd 70 92\tand\tsp, x9, #0xffffffffffff0000\n",
    };
    for (spellings) |spelling| {
        const listing = try std.mem.concat(allocator, u8, &.{
            "_spelling:\n",
            "       0:\te9 03 00 91\tmov\tx9, sp\n",
            "       4:\t29 01 0b cb\tsub\tx9, x9, x11\n",
            spelling,
        });
        defer allocator.free(listing);

        var violations = try findGuardViolations(allocator, listing);
        defer violations.deinit(allocator);
        if (violations.items.len != 1) {
            std.debug.print(
                "\n=== P0-14 UNDECODED SP-WRITE SPELLING ===\n{s}" ++
                    "installs SP from an SP-derived register and must be reported as an\n" ++
                    "unbounded descent; the gate found {d} violation(s).\n",
                .{ spelling, violations.items.len },
            );
            return error.TestUnexpectedResult;
        }
    }

    // The epilogue's `sub sp, x29, #imm` restores UP and is not a step.
    const epilogue_listing =
        "_epilogue:\n" ++
        "       0:\tfd 83 00 91\tadd\tx29, sp, #0x20\n" ++
        "      90:\tbf 83 00 d1\tsub\tsp, x29, #0x20\n" ++
        "      a0:\tc0 03 5f d6\tret\n";
    var epilogue_violations = try findGuardViolations(allocator, epilogue_listing);
    defer epilogue_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), epilogue_violations.items.len);

    // A switch through the SAME spelling stays a switch.
    const switch_listing =
        "_switch:\n" ++
        "       0:\t44 74 40 a9\tldp\tx4, x29, [x2]\n" ++
        "       4:\t9f 00 04 aa\torr\tsp, x4, xzr\n";
    var switch_violations = try findGuardViolations(allocator, switch_listing);
    defer switch_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), switch_violations.items.len);
}

test "P0-14 gate: the probe recogniser accepts every form the backend emits" {
    // `isProbeTouch` decides whether a function probed at all, and a
    // form it does not recognise reads as "no probe" — which turns every
    // dynamic step in a correctly probed function into a reported
    // violation. So the set of accepted forms has to be pinned to what
    // the backend ACTUALLY emits, not to what it emitted once.
    //
    // Enumerated by compiling `var buffer: [N]u8` at every optimize mode
    // (Debug / ReleaseSafe / ReleaseFast / ReleaseSmall) across the
    // stride-boundary sizes 512 / 1024 / 1040 / 4088 / 4096 / 65536 /
    // 98304 with `-fstack-check` on aarch64-macos, and taking the unique
    // `xzr`-through-SP lines. The installed fork compiler emits exactly
    // two:
    //
    //     str  xzr, [sp]              ; the plain touch
    //     str  xzr, [sp], #-0x10      ; POST-INDEXED — touches, then
    //                                 ; moves SP down 16 more bytes
    //
    // The post-indexed form is the one worth pinning: it appears at the
    // 4096-byte boundary and is a probe that ALSO moves SP, so a
    // recogniser matching the full string `"str\txzr, [sp]"` would miss
    // it and report the surrounding function as unprobed.
    const plain_touch = "      14:\tff 03 00 f9\tstr\txzr, [sp]";
    const post_indexed_touch = "      14:\tff 07 1f f8\tstr\txzr, [sp], #-0x10";
    const load_form = "      3c:\tff 03 40 f9\tldr\txzr, [sp]";

    try std.testing.expect(isProbeTouch(plain_touch));
    try std.testing.expect(isProbeTouch(post_indexed_touch));
    try std.testing.expect(isProbeTouch(load_form));

    // NEGATIVE CONTROLS. A store of a real register through SP is
    // ordinary frame traffic, not a probe, and accepting it would let
    // any function with a spill claim to be probed.
    try std.testing.expect(!isProbeTouch("      4c:\tf3 03 00 39\tstrb\tw19, [sp]"));
    try std.testing.expect(!isProbeTouch("      04:\tf4 4f 01 a9\tstp\tx20, x19, [sp, #0x10]"));
    // And a touch through a general register is not a touch through SP:
    // it proves nothing about where the stack pointer is.
    try std.testing.expect(!isProbeTouch("      28:\t3f 01 00 f9\tstr\txzr, [x9]"));
}

// ---------------------------------------------------------------------------
// Round 5: the OFFSET axis the recogniser never varied
// ---------------------------------------------------------------------------
//
// Every previous round enumerated the probe recogniser's accepted set by
// varying the VALUE stored (`xzr` against a live register, `$0x0` against
// `$0x10000`) and the BASE addressed (`[sp]` against `[x9]`, `(%rsp)`
// against `(%rax)`). One axis was never varied, and it is the one that
// decides whether an instruction is a probe at all: the DISPLACEMENT.
//
// A probe touches the page SP has just arrived at. Its whole architectural
// purpose is to fault when that page is the guard, which requires the
// access to land at SP+0 — the lowest address the frame now owns. An
// access at a POSITIVE displacement lands somewhere the frame already
// covers and is ordinary traffic: `str xzr, [sp, #0x10]` is a Zig
// `x: u64 = 0` local being zero-initialised, and `movq $0x0, 0x8(%rsp)`
// is the same statement on x86.
//
// The round-4 recogniser matched the UNTERMINATED prefixes `"str\txzr,
// [sp"` and `"ldr\txzr, [sp"`, and on the x86 side accepted any
// memory-reference destination whose BASE is SP regardless of
// displacement. So every one of those zero-init stores counted as a
// probe.
//
// MEASURED, not reasoned, on the object this gate actually audits
// (`src/runtime/concurrency/abi.zig`, ReleaseFast, `-fstack-check`,
// 232604 disassembly lines, 1045 functions):
//
//   functions matched by the round-4 rule                 172
//   functions matched with the displacement terminated    134
//   functions whose ONLY match is at a positive offset      38
//
// 38 of 1045 fiber-executed functions were classified "probed" purely
// because they zero-initialise a local. In each of them INV-4's
// unbounded-move detection was silently disarmed — `findGuardViolations`
// returns early from `finishFunction` on `has_probe_touch`, so a
// `sub sp, sp, xN` or a descending `mov sp, xN` in any of the 38 would
// have been reported as nothing.
//
// The end-to-end consequence is the second cell below: a listing that
// moves SP by a runtime amount and then zero-initialises a local at
// `0x8(%rsp)` yields ZERO violations under the round-4 rule. That is the
// exact shape of a laundering prologue, and it is the shape a security
// gate must never answer "clean" on.

test "P0-14 gate: a probe touch must land at offset zero" {
    // The OFFSET axis, as three negative controls in the three spellings
    // the recogniser accepts. Each of these is real emitted code — the
    // aarch64 line is one of the 373 positive-offset `str xzr, [sp, #N]`
    // instructions in the audited kernel object — and none of them is a
    // probe, because none of them touches the page SP just arrived at.
    try std.testing.expect(!isProbeTouch("      3c:\tff 0b 00 f9\tstr\txzr, [sp, #0x10]"));
    try std.testing.expect(!isProbeTouch("      6a:\t48 c7 44 24 08 00 00 00 00\tmovq\t$0x0, 0x8(%rsp)"));
    try std.testing.expect(!isProbeTouch("      82:\t48 83 b4 24 20 01 00 00 00\txorq\t$0x0, 0x120(%rsp)"));

    // And the positive side stays positive. `[sp]` with no displacement
    // is the touch; the POST-INDEXED form accesses at SP+0 and only THEN
    // moves SP, so it is a probe by the same argument.
    try std.testing.expect(isProbeTouch("      14:\tff 03 00 f9\tstr\txzr, [sp]"));
    try std.testing.expect(isProbeTouch("      14:\tff 07 1f f8\tstr\txzr, [sp], #-0x10"));
    try std.testing.expect(isProbeTouch("      3c:\tff 03 40 f9\tldr\txzr, [sp]"));
    try std.testing.expect(isProbeTouch("     115:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("      6a:\t48 83 34 24 00\txorq\t$0x0, (%rsp)"));

    // An explicit ZERO displacement is the same address as no
    // displacement at all, in every syntax that can spell it.
    try std.testing.expect(isProbeTouch("      3c:\tff 03 00 f9\tstr\txzr, [sp, #0x0]"));
    try std.testing.expect(isProbeTouch("     115:\t48 c7 44 24 00 00 00 00 00\tmovq\t$0x0, 0x0(%rsp)"));

    // The SELF-HOSTED counted-loop form keeps working. Its displacement
    // is NEGATIVE (`-0x1000`) with an index register that walks back up,
    // so the access lands at or below SP — the page being reached, which
    // is what a probe is. A rule that demanded a literal zero would
    // reject the one form the self-hosted x86_64 backend emits.
    try std.testing.expect(isProbeTouch(
        "     1dd:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));
    try std.testing.expect(isProbeTouch("      21:\t85 24 24\ttestl\t%esp, (%rsp)"));

    // A POSITIVE-displacement `testl` is not a probe either: the same
    // argument applies to the read form as to the store.
    try std.testing.expect(!isProbeTouch("      21:\t85 64 24 08\ttestl\t%esp, 0x8(%rsp)"));
}

test "P0-14 gate: a zero-init store at a positive offset does not launder an unbounded move" {
    // THE END-TO-END CELL. The recogniser cell above pins the predicate;
    // this one pins what the predicate is FOR, through the same
    // `findGuardViolations` the standing gate calls.
    //
    // The listing is a laundering prologue: SP moves by a RUNTIME amount
    // (`subq %rax, %rsp` — unbounded, so it can clear any guard), and the
    // function's only SP-based zero store is at `0x8(%rsp)`, an ordinary
    // local initialisation. Under the round-4 rule that store read as a
    // probe, `finishFunction` returned early, and the unbounded move was
    // reported as nothing at all.
    const allocator = std.testing.allocator;

    const laundering_listing =
        "_launderer:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 44 24 08 00 00 00 00\tmovq\t$0x0, 0x8(%rsp)\n" ++
        "      15:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      18:\t5d\tpopq\t%rbp\n";

    var violations = try findGuardViolations(allocator, laundering_listing);
    defer violations.deinit(allocator);
    try std.testing.expect(violations.items.len >= 1);
    try std.testing.expectEqualStrings("_launderer", violations.items[0].symbol);
    // The reported step is the RUNTIME-sized one, which is what makes it
    // unbounded rather than merely large.
    try std.testing.expect(violations.items[0].step.bytes == null);

    // The AArch64 twin, in the spelling the audited kernel object
    // actually contains: a positive-offset `str xzr` next to a
    // register-sourced `sub sp`.
    const aarch64_laundering_listing =
        "_aarch64_launderer:\n" ++
        "       0:\tfd 7b bf a9\tstp\tx29, x30, [sp, #-0x10]!\n" ++
        "       4:\t29 00 80 d2\tmov\tx9, #0x1\n" ++
        "       8:\tff 63 29 cb\tsub\tsp, sp, x9\n" ++
        "       c:\tff 0b 00 f9\tstr\txzr, [sp, #0x10]\n";
    var aarch64_violations = try findGuardViolations(allocator, aarch64_laundering_listing);
    defer aarch64_violations.deinit(allocator);
    try std.testing.expect(aarch64_violations.items.len >= 1);

    // NON-VACUITY of this cell. The same listing with a REAL probe
    // touch — the store moved to offset zero — must yield no violation,
    // or the two assertions above would pass on a `findGuardViolations`
    // that had simply stopped honouring probes at all.
    const probed_listing =
        "_probed:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)\n";
    var probed_violations = try findGuardViolations(allocator, probed_listing);
    defer probed_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), probed_violations.items.len);
}

// ---------------------------------------------------------------------------
// Round 6: the INDEX axis, which the displacement termination left open
// ---------------------------------------------------------------------------
//
// Round 5 terminated the DISPLACEMENT: an access at a positive
// displacement lands inside space the frame already owns and cannot
// fault on a guard, so it is not a probe. The rule it installed reads
// the displacement text and stops there — and an x86 memory operand has
// TWO addressing terms, not one.
//
//     movq $0x0, (%rsp,%rax)
//
// has an EMPTY displacement, so `x86MemoryOperandReachesStackPointer`
// answers YES on the strength of `displacement.len == 0`. Its effective
// address is SP + rax. For any non-negative index that is AT OR ABOVE
// SP — the exact condition round 5 rejected one term to the left. The
// index register launders the offset the displacement no longer can:
//
//     subq %rax, %rsp                 ; unbounded descent
//     movq $0x0, (%rsp,%rax)          ; "probe" at SP+rax
//
// yields ZERO violations under the round-5 rule, because
// `findGuardViolations` returns early from `finishFunction` the moment
// `has_probe_touch` is set. INV-4 is disarmed with the offset moved
// into a register.
//
// ## The rule, stated over ALL of the operand rather than a list of
// ## spellings
//
// An x86 SP-based memory operand is `disp(%base,%index,scale)`. With
// the base already established as SP, the access reaches the page SP
// arrived at exactly when the effective address is provably at or below
// SP. Round 6 enumerated displacement SIGN by index PRESENCE and called
// four rows exhaustive; ROUND 7 is that the negative rows were not
// discriminated at all — neither by the displacement's MAGNITUDE nor by
// the index's SCALE, both of which the "counted loop" justification
// silently assumes. Discriminated, the enumeration is six rows and no
// others:
//
//   displacement          | index      | effective address | reaches
//   ----------------------|------------|-------------------|--------
//   empty / 0             | none       | SP                | YES
//   empty / 0             | any        | SP + s*idx        | NO
//   negative, any |d|     | none       | SP - |d|          | YES
//   negative, |d| >= 4096 | scale 1    | SP - |d| + idx    | YES
//   negative, |d| <  4096 | any index  | SP - |d| + s*idx  | NO
//   negative, any |d|     | scale != 1 | SP - |d| + s*idx  | NO
//   positive              | any        | SP + d (+ s*idx)  | NO
//
// Row by row:
//
//   * EMPTY/ZERO with NO index is SP itself — the page the frame just
//     arrived at.
//   * EMPTY/ZERO with ANY index is SP + s*idx, at or above SP for a
//     non-negative index. Round 6's axis.
//   * NEGATIVE with NO index lands below SP with nothing climbing back
//     up, so it reaches at ANY magnitude: `-0x8(%rsp)` faults on a guard
//     exactly as `(%rsp)` does. The magnitude question exists only
//     because an index is present to undo it.
//   * NEGATIVE, at least one stride, UNSCALED index is the self-hosted
//     counted loop. Both conditions are premises of that argument, not
//     decoration: the loop walks `rax` from 0 up to the frame size IN
//     STRIDE INCREMENTS, so the base must be at least a stride for the
//     first iteration to land a page below SP, and the scale must be 1
//     for the address to advance one byte per unit of index.
//   * NEGATIVE, sub-stride, with an index climbs from less than a page
//     below SP and crosses SP+0 almost immediately: `-0x8(%rsp,%rax,8)`
//     is at or above SP for rax >= 1. This is the round-7 laundering
//     shape.
//   * NEGATIVE with a SCALED index crosses SP+0 in 1/s of the
//     iterations the base was sized for, so the base no longer bounds
//     the walk: `-0x1000(%rsp,%rax,8)` is above SP from rax = 512.
//   * POSITIVE is round 5 — space the frame already owns.
//
// The negative-with-index row keeps the self-hosted x86_64 backend's
// only probe form working, and it is why the fix is not "reject every
// indexed operand" — but it is admitted on its premises, not on the
// leading `-`.
//
// ## What terminating these axes costs on emitted code
//
// The same discipline round 5 applied to the displacement and round 6
// to the index, applied to magnitude and scale: `frame_fixture_source`
// compiled on every admitted target at every optimize mode, every
// SP-based probe operand counted by (displacement class x index
// presence x magnitude x scale). Re-run in round 7 UNDER THE TIGHTENED
// RULE — the counts below are measured on this tree by
// `tools/p014_probe_operand_sweep.sh`, not carried forward.
//
//                                       ADMITTED            REJECTED
//   target            mode        empty  neg  neg+idx | bare-idx  neg+idx  positive
//                                                     | (probe-   bad mag
//                                                     |  shaped)  or scale
//   aarch64-macos     Debug         119    0        0 |        0        0       242
//   aarch64-macos     ReleaseSafe     5    0        0 |        0        0         0
//   aarch64-macos     ReleaseFast     4    0        0 |        0        0         0
//   aarch64-macos     ReleaseSmall    4    0        0 |        0        0         0
//   aarch64-linux-gnu Debug         147    0        0 |        0        0       635
//   aarch64-linux-gnu ReleaseSafe     4    0        0 |        0        0         0
//   aarch64-linux-gnu ReleaseFast     4    0        0 |        0        0         0
//   aarch64-linux-gnu ReleaseSmall    4    0        0 |        0        0         0
//   x86_64-linux-gnu  Debug           5   63        9 |        0        0       589
//   x86_64-linux-gnu  ReleaseSafe     2    0        0 |        0        0         0
//   x86_64-linux-gnu  ReleaseFast     2    0        0 |        0        0         0
//   x86_64-linux-gnu  ReleaseSmall    2    0        0 |        0        0         0
//   x86-linux-gnu     Debug          92    0        0 |        0        0       135
//   x86-linux-gnu     ReleaseSafe     3    0        0 |        0        0         0
//   x86-linux-gnu     ReleaseFast     2    0        0 |        0        0         0
//   x86-linux-gnu     ReleaseSmall    2    0        0 |        0        0         0
//   TOTAL                           401   63        9 |        0        0      1601
//
// MEASURED, not assumed: every one of the sixteen cells keeps at least
// two accesses in the admitted classes, so NO target/mode combination
// loses its probed classification under the tightened rule. The two
// newly-rejecting columns are ZERO everywhere — the shapes round 7
// terminates are not emitted by any admitted backend today, which is
// what makes the tightening free on real output and why the cells that
// pin it are synthetic listings rather than compiler output.
//
// One figure MOVED against the round-6 table and is published as
// measured rather than carried forward: x86_64-linux-gnu Debug's
// POSITIVE column reads 589 here against the 980 round 6 recorded. The
// round-6 count came from a classifier that did not gate on probe SHAPE
// before counting the displacement class, so it swept ordinary indexed
// loads and stores off SP into the positive bucket. The column that the
// rule's cost depends on is unaffected — positive operands are rejected
// under both rules — but the number is corrected rather than restated.
//
// The x86_64 Debug row is the one that proves the negative-with-index
// arm is load-bearing rather than lenient: its 9 `-0x1000(%rsp,%rax)`
// accesses are the self-hosted counted loop — a full stride, scale 1,
// admitted by both premises — and a rule that rejected every index
// would zero that column.
//
// The BARE-INDEXED column counts probe-SHAPED bare-indexed operands:
// zero-valued writes and discarded reads through an SP-based operand
// with an empty or zero displacement and an index. It is NOT a count of
// bare-indexed SP operands in general — real emission contains many of
// those (ordinary indexed loads and stores off SP, which are not probe
// shaped and which the recogniser never examines). The distinction
// matters because "zero bare-indexed operands" would be a false claim
// about the disassembly while "zero probe-shaped bare-indexed operands"
// is the true one and is the one the rule's cost depends on.

test "P0-14 gate: a bare-indexed SP operand does not reach the page SP arrived at" {
    // THE INDEX AXIS, as negative controls in every spelling that can
    // put an unknown non-negative term into the effective address with
    // no negative displacement to bound it.
    //
    // Each of these has an EMPTY or ZERO displacement, so the round-5
    // rule answered YES on `displacement.len == 0`. None of them
    // touches the page SP arrived at: the effective address is SP+rax,
    // which for a non-negative index is at or above SP.
    try std.testing.expect(!isProbeTouch("       0:\t48 c7 04 04 00 00 00 00\tmovq\t$0x0, (%rsp,%rax)"));
    try std.testing.expect(!isProbeTouch("       8:\t48 c7 04 c4 00 00 00 00\tmovq\t$0x0, (%rsp,%rax,8)"));
    try std.testing.expect(!isProbeTouch("      10:\t85 24 04\ttestl\t%esp, (%rsp,%rax)"));
    try std.testing.expect(!isProbeTouch("      13:\t48 83 34 04 00\txorq\t$0x0, (%rsp,%rax)"));
    // An EXPLICIT zero displacement with an index is the same address as
    // an empty one with an index, and is rejected for the same reason.
    try std.testing.expect(!isProbeTouch("      18:\t48 c7 04 84 00 00 00 00\tmovq\t$0x0, 0x0(%rsp,%rax,4)"));
    // The 32-bit spelling, identically.
    try std.testing.expect(!isProbeTouch("       0:\tc7 04 04 00 00 00 00\tmovl\t$0x0, (%esp,%eax)"));

    // AND THE REACHING CLASSES STAY REACHING. Terminating the index axis
    // must not cost a single form the backends emit — the opposite
    // defect, which turns correctly probed code into reported
    // violations.
    try std.testing.expect(isProbeTouch("      23:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("       7:\tc7 04 24 00 00 00 00\tmovl\t$0x0, (%esp)"));
    try std.testing.expect(isProbeTouch("     115:\t48 c7 44 24 00 00 00 00 00\tmovq\t$0x0, 0x0(%rsp)"));
    try std.testing.expect(isProbeTouch("      21:\t85 24 24\ttestl\t%esp, (%rsp)"));
    // The self-hosted counted loop: NEGATIVE displacement WITH an index.
    // The negative base is the stride and the index counts back up
    // through it, so the access is bounded above by SP+0. This is the
    // ONLY probe form the self-hosted x86_64 backend emits and the row
    // that makes the negative-with-index arm load-bearing.
    try std.testing.expect(isProbeTouch(
        "      2b:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));
    try std.testing.expect(isProbeTouch(
        "      2b:\t48 c7 84 04 00 f0 ff ff 00 00 00 00\tmovq\t$0x0, -0x1000(%rsp,%rax,1)",
    ));
}

test "P0-14 gate: an indexed zero store does not launder an unbounded move" {
    // THE END-TO-END CELL for the index axis, through the same
    // `findGuardViolations` the standing gate calls — the analysis whose
    // dynamic-step exemption the recogniser gates.
    //
    // The prologue moves SP by a RUNTIME amount and then writes a zero
    // through an SP-based operand whose offset lives in a REGISTER. Under
    // the round-5 rule the empty displacement made that store a probe,
    // `finishFunction` returned early on `has_probe_touch`, and the
    // unbounded move was reported as nothing.
    const allocator = std.testing.allocator;

    const laundering_listing =
        "_index_launderer:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 04 04 00 00 00 00\tmovq\t$0x0, (%rsp,%rax)\n" ++
        "      14:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      17:\t5d\tpopq\t%rbp\n";

    var violations = try findGuardViolations(allocator, laundering_listing);
    defer violations.deinit(allocator);
    try std.testing.expect(violations.items.len >= 1);
    try std.testing.expectEqualStrings("_index_launderer", violations.items[0].symbol);
    // The reported step is the RUNTIME-sized one, which is what makes it
    // unbounded rather than merely large.
    try std.testing.expect(violations.items[0].step.bytes == null);

    // The SCALED spelling, which addresses even further above SP.
    const scaled_laundering_listing =
        "_scaled_launderer:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 04 c4 00 00 00 00\tmovq\t$0x0, (%rsp,%rax,8)\n";
    var scaled_violations = try findGuardViolations(allocator, scaled_laundering_listing);
    defer scaled_violations.deinit(allocator);
    try std.testing.expect(scaled_violations.items.len >= 1);

    // NON-VACUITY, and it is the load-bearing half. The SAME unbounded
    // move with the self-hosted counted-loop probe — negative
    // displacement, same index register — must yield NO violation. If
    // this failed, the two assertions above would be passing on a rule
    // that had simply stopped honouring indexed probes at all, which
    // would turn every self-hosted-compiled function into a reported
    // violation.
    const counted_loop_listing =
        "_counted_loop:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)\n";
    var counted_violations = try findGuardViolations(allocator, counted_loop_listing);
    defer counted_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), counted_violations.items.len);
}

// ---------------------------------------------------------------------------
// Round 7: the negative arm is a HOLE, not a row
// ---------------------------------------------------------------------------
//
// Round 6 terminated the index axis for an EMPTY displacement and left
// the negative arm exactly as round 5 wrote it:
//
//     if (displacement.len != 0 and displacement[0] == '-') return true;
//
// That test fires BEFORE `x86MemoryOperandHasIndexRegister` is ever
// consulted, so ANY negative displacement of ANY magnitude with ANY
// index register at ANY scale is admitted. The justification written
// above it covers exactly one shape — the self-hosted counted loop,
// where the negative base is at least one probe stride and the index
// counts back up toward SP+0 in stride increments — and the code
// admits an unbounded superset of it.
//
// The laundering prologue that superset permits:
//
//     subq %rax, %rsp                      ; unbounded descent
//     movq $0x0, -0x8(%rsp,%rax,8)         ; "probe" at SP - 8 + 8*rax
//
// The effective address is SP - 8 + 8*rax. For rax >= 1 that is at or
// above SP and climbing eight bytes per unit — it reaches nothing, and
// the eight-byte negative base cannot bound it because the index is not
// walking a stride, it is walking a scaled array. Under the round-6
// rule this yields ZERO violations: `finishFunction` returns early on
// `has_probe_touch`, so INV-4's unbounded-move detection is disarmed
// with the offset moved into a register and the displacement made
// nominally negative.
//
// ## The rule the justification actually supports
//
// A negative displacement WITH an index reaches only under the two
// conditions the counted loop supplies and the laundering prologue does
// not:
//
//   * |displacement| >= probe_stride_bytes. The negative base must be
//     at least one full stride, because that is what makes the access
//     land a stride below the frame's current SP at the loop's first
//     iteration and what bounds the walk. A sub-stride base (-0x8,
//     -0x1, -0x800) does not descend past a guard under any index
//     value; it just shifts a climbing address down by less than a page.
//
//   * The index is UNSCALED (scale 1, spelled either `(%rsp,%rax)` or
//     `(%rsp,%rax,1)`). The counted loop increments its index BY THE
//     STRIDE, so the scale is 1 and the effective address moves one
//     byte per unit of index. A scale of 2, 4, or 8 multiplies the
//     index's contribution and lets the address climb past SP+0 in a
//     fraction of the iterations the negative base was sized for — the
//     bound the row claims stops holding.
//
// Neither condition is a heuristic about what LLVM happens to emit:
// each is the precise arithmetic premise the "counted loop" argument
// rests on. Where either fails, the argument for admitting the operand
// fails with it, and the correct answer is NO.
//
// ## The enumeration, discriminated
//
// The four-row table was not exhaustive as documented: it collapsed
// every negative operand into two rows without discriminating magnitude
// or scale. Six rows, and no others:
//
//   displacement          | index      | effective address     | reaches
//   ----------------------|------------|-----------------------|--------
//   empty / 0             | none       | SP                    | YES
//   empty / 0             | any        | SP + s*idx            | NO
//   negative, any |d|     | none       | SP - |d|              | YES
//   negative, |d| >= 4096 | scale 1    | SP - |d| + idx        | YES
//   negative, |d| <  4096 | any index  | SP - |d| + s*idx      | NO
//   negative, any |d|     | scale != 1 | SP - |d| + s*idx      | NO
//   positive              | any        | SP + d (+ s*idx)      | NO
//
// The bare-negative row keeps NO magnitude condition: with no index
// there is nothing climbing back up, so `-0x8(%rsp)` lands eight bytes
// below SP and reaches the page SP arrived at exactly as `(%rsp)` does.
// The magnitude question only exists because an index is present to
// undo it.

test "P0-14 gate: a negative displacement does not admit any index at any scale" {
    // RED FIRST. Each of these has a NEGATIVE displacement and an index,
    // so the round-6 rule answered YES on `displacement[0] == '-'`
    // before ever looking at the index — and none of them is the
    // counted loop the row was written for.

    // SUB-STRIDE base with a SCALED index: SP - 8 + 8*rax. Climbs eight
    // bytes per unit from eight bytes below SP; at rax >= 1 it is at or
    // above SP. The laundering shape.
    try std.testing.expect(!isProbeTouch(
        "       0:\t48 c7 44 c4 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp,%rax,8)",
    ));
    // SUB-STRIDE base, UNSCALED index: SP - 1 + rax. One byte of
    // headroom is not a stride; this cannot fault on a guard.
    try std.testing.expect(!isProbeTouch(
        "       9:\t48 c7 44 04 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax)",
    ));
    // SUB-STRIDE base, SCALED index — both conditions fail at once.
    try std.testing.expect(!isProbeTouch(
        "      12:\t48 c7 44 c4 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax,8)",
    ));
    // 2048 bytes: half a stride. A magnitude that LOOKS substantial and
    // still cannot carry the access past a 4096-byte guard.
    try std.testing.expect(!isProbeTouch(
        "      1b:\t48 c7 84 04 00 f8 ff ff 00 00 00 00\tmovq\t$0x0, -0x800(%rsp,%rax)",
    ));
    // STRIDE magnitude, BAD SCALE: -0x1000 is a full stride but the
    // index contributes eight bytes per unit, so the walk crosses SP+0
    // in 512 iterations rather than the 4096 the base was sized for.
    try std.testing.expect(!isProbeTouch(
        "      24:\t85 a4 c4 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax,8)",
    ));
    // The read form and the 32-bit spelling take the same rule.
    try std.testing.expect(!isProbeTouch("      2d:\t85 64 04 f8\ttestl\t%esp, -0x8(%rsp,%rax)"));
    try std.testing.expect(!isProbeTouch(
        "      31:\tc7 44 84 fc 00 00 00 00\tmovl\t$0x0, -0x4(%esp,%eax,4)",
    ));

    // AND THE COUNTED LOOP STAYS GREEN. This is the load-bearing half:
    // `-0x1000(%rsp,%rax)` is the ONLY probe the self-hosted x86_64
    // backend emits, and a rule that lost it would turn every
    // self-hosted-compiled function into a reported violation.
    try std.testing.expect(isProbeTouch(
        "      2b:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));
    // A DIFFERENT index register — the loop's register allocation is
    // per-function, so the rule must key on the scale, not the name.
    try std.testing.expect(isProbeTouch(
        "      32:\t85 a4 14 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%r10)",
    ));
    // The EXPLICIT scale-1 spelling addresses the same byte.
    try std.testing.expect(isProbeTouch(
        "      39:\t48 c7 84 04 00 f0 ff ff 00 00 00 00\tmovq\t$0x0, -0x1000(%rsp,%rax,1)",
    ));
    // A LARGER stride multiple is still at least one stride below SP.
    try std.testing.expect(isProbeTouch(
        "      45:\t85 a4 04 00 e0 ff ff\ttestl\t%esp, -0x2000(%rsp,%rax)",
    ));
    // BARE NEGATIVE keeps no magnitude condition: with no index there is
    // nothing climbing back up, so any negative displacement lands below
    // SP and reaches.
    try std.testing.expect(isProbeTouch(
        "      4c:\t48 c7 44 24 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp)",
    ));
    try std.testing.expect(isProbeTouch("      55:\t85 64 24 f8\ttestl\t%esp, -0x8(%rsp)"));
}

test "P0-14 gate: a negative scaled store does not launder an unbounded move" {
    // THE END-TO-END CELL for the round-7 axis, through the same
    // `findGuardViolations` the standing gate calls.
    //
    // The prologue moves SP by a RUNTIME amount and then writes a zero
    // through an operand whose displacement is negative but sub-stride
    // and whose index is scaled by eight. Under the round-6 rule the
    // leading '-' made that a probe before the index was examined,
    // `finishFunction` returned early on `has_probe_touch`, and the
    // unbounded move was reported as nothing.
    const allocator = std.testing.allocator;

    const laundering_listing =
        "_negative_scaled_launderer:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 44 c4 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp,%rax,8)\n" ++
        "      15:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      18:\t5d\tpopq\t%rbp\n";

    var violations = try findGuardViolations(allocator, laundering_listing);
    defer violations.deinit(allocator);
    try std.testing.expect(violations.items.len >= 1);
    try std.testing.expectEqualStrings("_negative_scaled_launderer", violations.items[0].symbol);
    // The reported step is the RUNTIME-sized one, which is what makes it
    // unbounded rather than merely large.
    try std.testing.expect(violations.items[0].step.bytes == null);

    // The SUB-STRIDE, UNSCALED spelling: the other way the counted-loop
    // premise fails, and it must be caught by the magnitude condition
    // rather than by the scale one.
    const sub_stride_listing =
        "_sub_stride_launderer:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 84 04 00 f8 ff ff 00 00 00 00\tmovq\t$0x0, -0x800(%rsp,%rax)\n";
    var sub_stride_violations = try findGuardViolations(allocator, sub_stride_listing);
    defer sub_stride_violations.deinit(allocator);
    try std.testing.expect(sub_stride_violations.items.len >= 1);

    // NON-VACUITY, and the load-bearing half: the SAME unbounded move
    // with the genuine counted-loop probe — stride magnitude, unscaled
    // index — must still yield NO violation. If this failed, the two
    // assertions above would be passing on a rule that had stopped
    // honouring indexed probes at all.
    const counted_loop_listing =
        "_round7_counted_loop:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)\n";
    var counted_violations = try findGuardViolations(allocator, counted_loop_listing);
    defer counted_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), counted_violations.items.len);
}

// ---------------------------------------------------------------------------
// x86 and x86_64
// ---------------------------------------------------------------------------
//
// `supportsStackProbing` in the fork's `src/target.zig` ADMITS four
// architectures under the LLVM backend — `.x86`, `.x86_64`, `.aarch64`,
// `.aarch64_be` — and both self-hosted backends unconditionally. An
// analysis that decodes only AArch64 therefore covers half the admitted
// set, and on the other half it is not merely incomplete: it is SILENT.
// `decodeSpStep` returns null for every x86 line, `movIntoStackPointerSource`
// returns null for every x86 line, so `findGuardViolations` walks an
// x86_64 listing full of `subq $0x18000, %rsp` and reports ZERO
// violations. A gate that answers "clean" on a listing it cannot read is
// worse than one that refuses to run.
//
// The x86 forms below are not guessed. They were enumerated by
// compiling the frame fixture for `x86_64-linux-gnu` and
// `x86-linux-gnu` at Debug / ReleaseSafe / ReleaseFast / ReleaseSmall
// on BOTH backends (`-fllvm` and `-fno-llvm`) with `-fstack-check`, and
// by compiling a C VLA at `-O2`, then taking every instruction whose
// destination field is exactly `%rsp` or `%esp`:
//
//     subq  $0x18000, %rsp        ; fixed-frame decrement, immediate
//     subq  %rax, %rsp            ; fixed-frame decrement, REGISTER
//     movq  %r11, %rsp            ; the over-aligned install
//     movq  %rbp, %rsp            ; the epilogue restore
//     movq  %rdi, %rsp            ; the VLA install (C VLA at -O2)
//     leaq  -0x8(%rbp), %rsp      ; the epilogue restore, lea spelling
//     leaq  -0x1000(%rsp), %rsp   ; a descent, lea spelling
//     andq  $-0x1000, %rsp        ; the over-aligned mask, IN-PLACE
//     subl  $0x18000, %esp        ; the 32-bit forms, identically
//     movl  %eax, %esp
//
// Two of these break the AArch64 shape of the analysis and are why this
// is not a matter of adding a mnemonic to a list.
//
//   * x86 is a TWO-OPERAND architecture: `subq %rax, %rsp` has SP as
//     both a source and the destination, and `andq $-0x1000, %rsp`
//     rewrites SP IN PLACE. On AArch64 the rule "source is `sp` means
//     it is the ordinary fixed-frame decrement, decode the magnitude
//     directly" is exactly right; transplanted to x86 it would classify
//     `andq $-0x1000, %rsp` — which descends by up to `align-1` bytes —
//     as an ordinary decrement with no immediate to read, and it would
//     be dropped.
//
//   * The self-hosted backend's REGISTER-source decrement
//     `subq %rax, %rsp` is a genuine dynamic step whose magnitude lives
//     in `%rax`, and the LLVM over-aligned lowering's `movq %r11, %rsp`
//     is an install that must route through provenance exactly as
//     `mov sp, xN` does.
//
// So the structural rule is stated once and applied to both
// architectures: ANY instruction whose destination field is exactly the
// stack pointer installs SP. Which of the three kinds it is — bounded
// immediate decrement, unbounded runtime move, or a restore — is then
// decided by the operand shape and, for register sources, by the same
// reaching-definition provenance walk.

test "P0-14 gate: the x86_64 immediate SP decrement is decoded" {
    // `subq $imm, %rsp` is the x86_64 fixed-frame decrement. Its
    // magnitude is readable from the line, exactly like
    // `sub sp, sp, #imm` on AArch64, and a gate that cannot read it
    // reports a 96 KiB single-step prologue as clean.
    //
    // Observed at ReleaseSafe/ReleaseFast/ReleaseSmall on the LLVM
    // backend as the probe loop's own body (`subq $0x1000, %rsp`) and
    // in Debug across 1200+ prologues.
    const small = decodeSpStep("     14f:\t48 81 ec 00 10 00 00\tsubq\t$0x1000, %rsp").?;
    try std.testing.expectEqual(@as(u64, 0x1000), small.bytes.?);
    try std.testing.expectEqual(@as(u64, 0x14f), small.address);

    // objdump appends `# imm = 0x18000` to wide immediates. The
    // annotation must not be parsed as part of the operand.
    const annotated = decodeSpStep(
        "     148:\t49 81 eb 00 80 01 00\tsubq\t$0x18000, %rsp          # imm = 0x18000",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x18000), annotated.bytes.?);

    // The 32-bit spelling is the same instruction with a different
    // suffix and register name.
    const thirty_two_bit = decodeSpStep("      fa:\t81 ec 00 10 00 00\tsubl\t$0x1000, %esp").?;
    try std.testing.expectEqual(@as(u64, 0x1000), thirty_two_bit.bytes.?);

    // NEGATIVE CONTROLS. A memory operand that MENTIONS %rsp does not
    // move it, and neither does a subtraction into another register —
    // decoding either would invent violations that do not exist.
    try std.testing.expect(decodeSpStep("      31:\t48 83 6c 24 08 10\tsubq\t$0x10, 0x8(%rsp)") == null);
    try std.testing.expect(decodeSpStep("     148:\t49 81 eb 00 80 01 00\tsubq\t$0x18000, %r11") == null);
    // ADD moves SP UP: the epilogue, not a descent.
    try std.testing.expect(decodeSpStep("     142:\t48 81 c4 00 80 01 00\taddq\t$0x18000, %rsp") == null);
}

test "P0-14 gate: the x86_64 register-source SP decrement is an unbounded step" {
    // `subq %rax, %rsp` — the SELF-HOSTED x86_64 backend's fixed-frame
    // decrement, observed at ReleaseFast on `-fno-llvm`:
    //
    //     movl  $0x18008, %eax
    //     subq  %rax, %rsp
    //     testl %esp, -0x1000(%rsp,%rax)
    //
    // The magnitude is a register value, so no static bound can be read
    // from the line. It is the x86 twin of `sub sp, sp, x9` and must
    // decode to the same unbounded verdict.
    const dynamic = decodeSpStep("     1da:\t48 29 c4\tsubq\t%rax, %rsp").?;
    try std.testing.expect(dynamic.bytes == null);
    try std.testing.expectEqual(@as(u64, 0x1da), dynamic.address);

    const thirty_two_bit = decodeSpStep("     10b:\t29 c4\tsubl\t%eax, %esp").?;
    try std.testing.expect(thirty_two_bit.bytes == null);
}

test "P0-14 gate: every x86 SP-install spelling routes through provenance" {
    // The x86 half of the round-2 spelling audit. Each of these
    // instructions has `%rsp` as its exact destination and a general
    // register as its source, so each installs SP from a value whose
    // provenance decides whether it descends.
    //
    // The listings put an SP-DERIVED value in the source register
    // (`movq %rsp, %r11` then `subq %rcx, %r11`), which makes every one
    // of them a genuine unbounded descent in a function with no probe
    // touch — exactly one violation each.
    const allocator = std.testing.allocator;

    const spellings = [_][]const u8{
        // The LLVM over-aligned install and the self-hosted VLA install.
        "      36:\t4c 89 dc\tmovq\t%r11, %rsp\n",
        // The `lea` spelling of the same move.
        "      36:\t48 8d 24 1c\tleaq\t(%r11,%rbx), %rsp\n",
        // Register-form add into SP.
        "      36:\t4c 01 dc\taddq\t%r11, %rsp\n",
    };
    for (spellings) |spelling| {
        const listing = try std.mem.concat(allocator, u8, &.{
            "_x86_spelling:\n",
            "       7:\t49 89 e3\tmovq\t%rsp, %r11\n",
            "       a:\t49 29 cb\tsubq\t%rcx, %r11\n",
            spelling,
        });
        defer allocator.free(listing);

        var violations = try findGuardViolations(allocator, listing);
        defer violations.deinit(allocator);
        if (violations.items.len != 1) {
            std.debug.print(
                "\n=== P0-14 UNDECODED x86 SP-WRITE SPELLING ===\n{s}" ++
                    "installs %rsp from an SP-derived register and must be reported as an\n" ++
                    "unbounded descent; the gate found {d} violation(s).\n",
                .{ spelling, violations.items.len },
            );
            return error.TestUnexpectedResult;
        }
    }

    // The MASK form. `andq $-0x1000, %rsp` rewrites SP in place and can
    // descend by up to `align - 1` bytes with nothing touched on the
    // way — the x86 twin of `and sp, x9, #imm`, and observed verbatim
    // in Debug's over-aligned prologue. Its source IS %rsp, so the
    // AArch64 rule "source is sp means ordinary decrement" would drop
    // it; it must be an unbounded step instead.
    const mask_listing =
        "_x86_mask:\n" ++
        "       5:\t48 81 e4 00 f0 ff ff\tandq\t$-0x1000, %rsp\n";
    var mask_violations = try findGuardViolations(allocator, mask_listing);
    defer mask_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), mask_violations.items.len);

    // NEGATIVE CONTROL 1: the epilogue restore. `movq %rbp, %rsp` and
    // `leaq -0x8(%rbp), %rsp` both put SP back at or above where the
    // prologue found it — 1597 and 97 occurrences respectively in the
    // Debug object, so misreporting them would bury every real finding.
    const epilogue_listing =
        "_x86_epilogue:\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "      33:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      36:\t5d\tpopq\t%rbp\n";
    var epilogue_violations = try findGuardViolations(allocator, epilogue_listing);
    defer epilogue_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), epilogue_violations.items.len);

    const lea_epilogue_listing =
        "_x86_lea_epilogue:\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "      33:\t48 8d 65 f8\tleaq\t-0x8(%rbp), %rsp\n";
    var lea_epilogue_violations = try findGuardViolations(allocator, lea_epilogue_listing);
    defer lea_epilogue_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), lea_epilogue_violations.items.len);

    // NEGATIVE CONTROL 2: a stack SWITCH. SP installed from a value
    // loaded out of MEMORY is a move to a different mapping with its
    // own guard, not a descent within this frame — the x86 twin of the
    // fiber context switch's `ldp x4, x29, [x2]` / `mov sp, x4`.
    const switch_listing =
        "_x86_switch:\n" ++
        "       0:\t4c 8b 1f\tmovq\t(%rdi), %r11\n" ++
        "       3:\t4c 89 dc\tmovq\t%r11, %rsp\n";
    var switch_violations = try findGuardViolations(allocator, switch_listing);
    defer switch_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), switch_violations.items.len);
}

test "P0-14 gate: the x86 probe recogniser accepts every form the backend emits" {
    // The x86 companion to the AArch64 probe-recogniser cell, and the
    // round-2 finding it closes: `isProbeTouch` answered NO on the
    // actual x86_64 Debug probe sequence, so every correctly probed
    // Debug function read as unprobed.
    //
    // ENUMERATED, not guessed. The frame fixture was compiled for
    // `x86_64-linux-gnu` and `x86-linux-gnu` at all four optimize modes
    // on BOTH backends with `-fstack-check`, and the probe instructions
    // counted:
    //
    //   target      mode          backend  testl-%esp  movq/movl-$0
    //   x86_64      Debug         llvm              0            78
    //   x86_64      Debug         self-hosted      76             0
    //   x86_64      ReleaseSafe   llvm              0             5
    //   x86_64      ReleaseSafe   self-hosted      69             0
    //   x86_64      ReleaseFast   llvm              0             5
    //   x86_64      ReleaseFast   self-hosted       4             0
    //   x86_64      ReleaseSmall  llvm              0             5
    //   x86_64      ReleaseSmall  self-hosted       4             0
    //   x86 (32)    all four      llvm              0        94 / 5
    //
    // The split is by BACKEND, not by optimize mode: LLVM lowers the
    // probe to a zero STORE through SP, the self-hosted x86_64 backend
    // to a `testl %esp, <mem>` READ through SP. Both touch the page,
    // which is all INV-4 requires. The round-2 recogniser knew only the
    // store, which is why it covered LLVM and missed self-hosted
    // entirely.
    //
    // The self-hosted form comes in two addressing modes, and BOTH are
    // in the emitted output:
    //
    //     testl %esp, (%rsp)                 ; the over-aligned loop
    //     testl %esp, -0x1000(%rsp,%rax)     ; the counted loop
    //
    // The second is the one a naive matcher misses: the index register
    // makes the operand text differ per function.

    // --- the LLVM store form, 64- and 32-bit ---
    try std.testing.expect(isProbeTouch("     115:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("     100:\tc7 04 24 00 00 00 00\tmovl\t$0x0, (%esp)"));

    // --- the self-hosted read form, both addressing modes ---
    try std.testing.expect(isProbeTouch("      21:\t85 24 24\ttestl\t%esp, (%rsp)"));
    try std.testing.expect(isProbeTouch(
        "     1dd:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));

    // NEGATIVE CONTROLS.
    //
    // A store of a REAL VALUE through SP is ordinary frame traffic —
    // 4347 `movb %reg, imm(%rsp)` lines in the Debug object alone —
    // and accepting it would let any function with a single spill claim
    // to be probed, which is the failure mode that switches a security
    // gate off while leaving it green.
    try std.testing.expect(!isProbeTouch("     122:\t40 88 bd 00 80 fe ff\tmovb\t%dil, -0x18000(%rbp)"));
    try std.testing.expect(!isProbeTouch("     1f0:\t40 88 3c 24\tmovb\t%dil, (%rsp)"));
    // A zero store through a GENERAL register proves nothing about
    // where the stack pointer is.
    try std.testing.expect(!isProbeTouch("      69:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rax)"));
    // A NON-ZERO immediate store through SP is data, not a probe.
    try std.testing.expect(!isProbeTouch("      a0:\t48 c7 84 24 20 01 01 00\tmovq\t$0x10000, (%rsp)"));
    // `testl` against a general register does not touch a stack page.
    try std.testing.expect(!isProbeTouch("      1c:\t85 c0\ttestl\t%eax, %eax"));
    // Nor does a `testl` whose memory operand is based on something
    // other than the stack pointer.
    try std.testing.expect(!isProbeTouch("      2c:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rax,%rcx)"));
}

// ---------------------------------------------------------------------------
// Round 4: the SP writes the mnemonic list did not name
// ---------------------------------------------------------------------------
//
// Rounds 2 and 3 grew the decoder by ENUMERATING what the backends
// emitted and adding an arm per observed spelling. That method has a
// structural blind spot, and round 4 is what walking into it looks
// like: the enumeration varied optimize mode, target, and backend, but
// held `-march` at its default. LLVM's `useLeaForSP` subtargets — Atom
// and Bonnell — lower the SAME frame decrement to a different
// instruction, and the decoder, built from a list of mnemonics that had
// never seen it, read that instruction as nothing at all.
//
// Compiled in this tree and disassembled with the same `objdump` the
// gate itself calls:
//
//     zig cc -target x86_64-linux-gnu -O2 -march=atom deep.c
//       leaq -0x18000(%rsp), %rsp        <-- 98304 bytes, ONE step
//
//     zig cc -target x86_64-linux-gnu -O2 deep.c        (default march)
//       subq $0x18000, %rsp              <-- the SAME frame, decoded
//
// 98304 bytes is 24 guard pages cleared in a single unprobed
// instruction. The default-`-march` spelling was a reported violation;
// the Atom spelling was silence. Nothing about the program changed —
// only the subtarget, which a downstream consumer sets with a flag.
//
// The four cells below are the four distinct ways an SP write escaped
// the list, each pinned to output from THIS tree rather than to a
// spelling someone reasoned their way to:
//
//   1. `leaq -<disp>(%rsp), %rsp` — a bounded descent whose magnitude
//      is `|disp|`, measured against the stride exactly as `subq $imm`.
//      A POSITIVE displacement is the matching epilogue and is not a
//      step. An INDEX register (`lea (%rsp,%rax,N), %rsp`) makes the
//      distance a runtime value: unbounded.
//
//   2. `leaq -0x18000(%rsp), %r11` + `movq %r11, %rsp` — the same
//      descent routed through a register. The install classifier calls
//      this a `stack_switch` because `instructionReadsStackPointer`
//      skips every memory-reference field, which for a NON-dereferencing
//      mnemonic throws away the only SP-derivation edge in the chain.
//
//   3. `addq $-<imm>, %rsp` — a descent spelled as an addition. The
//      `sub` arm returns early on a negative immediate, which is right
//      THERE (`subq $-imm, %rsp` moves SP UP) and wrong for `add`.
//
//   4. `xorq $0x0, (%rsp)` — a probe form LLVM emits for the dynamic
//      alloca loop in the same objects that carry `movq $0x0, (%rsp)`
//      for the fixed one. `isProbeTouch` accepted the store and
//      rejected the xor, so every function with a VLA read as unprobed.
//
// All four are in ONE object file in this tree: `probed_atom.o`,
// compiled `-O2 -march=atom -fstack-clash-protection` from a fixed
// 96 KiB frame plus a VLA.

test "P0-14 gate: `lea` into SP is a first-class SP step" {
    // The round-4 blocking finding. `leaq -<disp>(%rsp), %rsp` is the
    // Atom/Bonnell spelling of `subq $<disp>, %rsp` — same frame, same
    // descent, same guard pages crossed, and before this cell the
    // decoder returned null for it.
    //
    // Verbatim from `objdump -d` of this tree's `-march=atom` build:
    const atom_descent = decodeSpStep(
        "       5:\t48 8d a4 24 00 80 fe ff\tleaq\t-0x18000(%rsp), %rsp",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x18000), atom_descent.bytes.?);
    try std.testing.expectEqual(@as(u64, 0x5), atom_descent.address);

    // The probe LOOP body in the same object descends one stride at a
    // time in the same spelling.
    const loop_body = decodeSpStep(
        "       e:\t48 8d a4 24 00 f0 ff ff\tleaq\t-0x1000(%rsp), %rsp",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x1000), loop_body.bytes.?);

    // An INDEX register makes the distance a runtime value. `lea` with
    // a scaled index is the one shape whose magnitude cannot be read
    // off the line, so it decodes UNBOUNDED rather than as some
    // convenient displacement.
    const indexed = decodeSpStep("      14:\t48 8d 24 04\tleaq\t(%rsp,%rax), %rsp").?;
    try std.testing.expect(indexed.bytes == null);
    const scaled = decodeSpStep("      18:\t48 8d 24 84\tleaq\t(%rsp,%rax,4), %rsp").?;
    try std.testing.expect(scaled.bytes == null);

    // NEGATIVE CONTROLS.
    //
    // A POSITIVE displacement is the epilogue — `leaq 0x18000(%rsp),
    // %rsp` is what the Atom build emits where the default build emits
    // `addq $0x18000, %rsp`. It moves SP UP, through pages already
    // walked on the way down, and decoding it as a step would report a
    // violation on every correctly probed Atom function.
    try std.testing.expect(decodeSpStep(
        "      3f:\t48 8d a4 24 00 80 01 00\tleaq\t0x18000(%rsp), %rsp",
    ) == null);
    // A `lea` into a GENERAL register does not move SP. (It is an
    // SP-DERIVATION, which the provenance walk handles — see the
    // memory-operand cell — but it is not itself a step.)
    try std.testing.expect(decodeSpStep(
        "       0:\t4c 8d 9c 24 00 80 fe ff\tleaq\t-0x18000(%rsp), %r11",
    ) == null);
    // A `lea` into SP whose base is NOT SP is an install from a foreign
    // value: the provenance walk's business, not a bounded descent this
    // decoder can measure.
    try std.testing.expect(decodeSpStep(
        "      22:\t48 8d 65 f8\tleaq\t-0x8(%rbp), %rsp",
    ) == null);
    // The frame-pointer establish: `lea` into a general register with
    // no displacement at all, which the Atom build emits in place of
    // `movq %rsp, %rbp`.
    try std.testing.expect(decodeSpStep("       1:\t48 8d 2c 24\tleaq\t(%rsp), %rbp") == null);
}

test "P0-14 gate: an SP-based memory operand is an SP derivation" {
    // The round-4 provenance finding. Split the Atom descent across two
    // instructions and the classifier loses it entirely:
    //
    //     leaq -0x18000(%rsp), %r11    ; r11 = rsp - 98304
    //     movq %r11, %rsp              ; SP descends 98304 bytes
    //
    // `instructionReadsStackPointer` skipped EVERY memory-reference
    // field, on the reasoning that `movq 0x8(%rsp), %rax` loads what is
    // stored at that address rather than the address itself. True for a
    // load. False for `lea`, whose entire purpose is to compute the
    // ADDRESS — and the address of `-0x18000(%rsp)` is SP arithmetic.
    //
    // With the edge dropped, the walk reached `%r11`'s definition, saw
    // no SP source, and answered `stack_switch`: a 24-guard-page
    // unprobed descent classified as a jump to an unrelated stack.
    const allocator = std.testing.allocator;

    const listing =
        "lea_via_register:\n" ++
        "       0:\t4c 8d 9c 24 00 80 fe ff\tleaq\t-0x18000(%rsp), %r11\n" ++
        "       8:\t4c 89 dc\tmovq\t%r11, %rsp\n" ++
        "       b:\tc3\tretq\n";

    var violations = try findGuardViolations(allocator, listing);
    defer violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("lea_via_register", violations.items[0].symbol);

    // The unit-level edge, stated directly: `lea` READS the stack
    // pointer when its memory operand is SP-based.
    try std.testing.expect(instructionReadsStackPointer("leaq", "-0x18000(%rsp), %r11"));
    try std.testing.expect(instructionReadsStackPointer("leaq", "(%rsp,%rax,4), %r11"));
    try std.testing.expect(instructionReadsStackPointer("leal", "-0x1000(%esp), %ecx"));

    // NEGATIVE CONTROLS — the skip that must SURVIVE.
    //
    // A genuine dereferencing load through SP yields the STORED value,
    // not SP. The fiber context switch is exactly this shape, and
    // calling it SP-derived would turn all 54 kernel stack switches
    // into reported descents.
    try std.testing.expect(!instructionReadsStackPointer("movq", "0x8(%rsp), %rax"));
    try std.testing.expect(!instructionReadsStackPointer("movl", "0x8(%esp), %eax"));
    // A `lea` with no SP anywhere in it derives nothing from SP.
    try std.testing.expect(!instructionReadsStackPointer("leaq", "-0x18000(%rbp), %r11"));
    try std.testing.expect(!instructionReadsStackPointer("leaq", "(%rax,%rcx,4), %r11"));

    // And the classifier still calls a real switch a switch: SP
    // installed from a value LOADED out of memory.
    const switch_listing =
        "context_switch:\n" ++
        "       0:\t4c 8b 1e\tmovq\t(%rsi), %r11\n" ++
        "       3:\t4c 89 dc\tmovq\t%r11, %rsp\n" ++
        "       6:\tc3\tretq\n";
    var switch_violations = try findGuardViolations(allocator, switch_listing);
    defer switch_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), switch_violations.items.len);
}

test "P0-14 gate: `add` with a negative immediate is a descent" {
    // A descent spelled as an addition. `addq $-0x18000, %rsp` is
    // `rsp -= 98304`, and the decoder — which treated ALL of `add` as
    // the epilogue — read it as nothing.
    //
    // Assembled and disassembled in this tree; objdump renders the
    // immediate signed, with the unsigned encoding in the annotation:
    //
    //       c: 48 81 c4 00 80 fe ff  addq $-0x18000, %rsp  # imm = 0xFFFE8000
    const negative_add = decodeSpStep(
        "       c:\t48 81 c4 00 80 fe ff\taddq\t$-0x18000, %rsp         # imm = 0xFFFE8000",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x18000), negative_add.bytes.?);
    try std.testing.expectEqual(@as(u64, 0xc), negative_add.address);

    const thirty_two_bit = decodeSpStep("      2a:\t81 c4 00 f0 ff ff\taddl\t$-0x1000, %esp").?;
    try std.testing.expectEqual(@as(u64, 0x1000), thirty_two_bit.bytes.?);

    // A register-source `add` into SP is not decoded HERE: it is an
    // install whose provenance decides it, and it is already routed
    // through `movIntoStackPointerSource`. Decoding it as a bounded
    // step would be inventing a magnitude.

    // NEGATIVE CONTROLS.
    //
    // A POSITIVE `add` immediate is the epilogue and stays one.
    try std.testing.expect(decodeSpStep(
        "      27:\t48 81 c4 00 80 01 00\taddq\t$0x18000, %rsp          # imm = 0x18000",
    ) == null);
    // `subq $-imm, %rsp` is an ASCENT — `rsp -= -98304` moves SP UP by
    // 98304 — and must NOT reach the descent path. This is why the two
    // arms cannot share code: the sign means opposite things.
    try std.testing.expect(decodeSpStep(
        "      14:\t48 81 ec 00 80 fe ff\tsubq\t$-0x18000, %rsp",
    ) == null);
    // Neither spelling moves SP when the destination is another
    // register or a memory location.
    try std.testing.expect(decodeSpStep("      33:\t49 81 c3 00 80 fe ff\taddq\t$-0x18000, %r11") == null);
    try std.testing.expect(decodeSpStep("      3b:\t48 83 44 24 08 f0\taddq\t$-0x10, 0x8(%rsp)") == null);
}

test "P0-14 gate: the xor-zero probe form is recognised" {
    // LLVM emits TWO probe spellings under `-fstack-clash-protection`,
    // one per loop shape, and this tree's `probed_atom.o` contains both:
    //
    //     movq $0x0, (%rsp)      ; the FIXED-frame probe loop
    //     xorq $0x0, (%rsp)      ; the DYNAMIC (alloca/VLA) probe loop
    //
    // Confirmed at `-march=atom` AND `-march=skylake`, so it is the
    // dynamic-alloca lowering rather than a subtarget quirk. The
    // recogniser accepted the store and rejected the xor, which made
    // every function containing a VLA read as UNPROBED — and an
    // unprobed function's dynamic step is a reported violation, so the
    // failure was noisy in the direction that gets a gate disabled.
    //
    // A zero xor through SP is a probe by the same argument the zero
    // store is: it moves no information (x ^ 0 == x) and its only
    // effect is to touch the page.
    try std.testing.expect(isProbeTouch("      6a:\t48 83 34 24 00\txorq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("      82:\t83 34 24 00\txorl\t$0x0, (%esp)"));

    // NEGATIVE CONTROLS.
    //
    // A NON-ZERO xor immediate through SP flips real bits: that is a
    // data write, not a page walk, and accepting it would let ordinary
    // frame traffic claim to be probed.
    try std.testing.expect(!isProbeTouch("      6a:\t48 83 34 24 01\txorq\t$0x1, (%rsp)"));
    try std.testing.expect(!isProbeTouch("      6a:\t48 81 34 24 00 10 00 00\txorq\t$0x1000, (%rsp)"));
    // A zero xor through a GENERAL register proves nothing about where
    // the stack pointer is.
    try std.testing.expect(!isProbeTouch("      6a:\t48 83 30 00\txorq\t$0x0, (%rax)"));
    try std.testing.expect(!isProbeTouch("      6a:\t48 83 75 f8 00\txorq\t$0x0, -0x8(%rbp)"));
    // A register-source xor through SP is a read-modify-write of real
    // data, not a probe.
    try std.testing.expect(!isProbeTouch("      6a:\t48 31 04 24\txorq\t%rax, (%rsp)"));
}

test "P0-14 gate: every SP write in the corpus is claimed by some arm" {
    // The ANTI-VACUITY cell, and the one cell in this file that is not
    // built from the decoder's own vocabulary.
    //
    // Every round of this campaign found the same class of defect: an
    // instruction that writes the stack pointer, that no arm of the
    // decoder names, and that therefore passes in SILENCE. Round 2 found
    // `and sp, xN`. Round 3 found the entire x86 family. Round 4 found
    // `lea`, `add $-imm`, and an SP-derivation through a memory operand.
    // Each was closed by adding the missing arm — which is a fix for the
    // instance and not for the class, because the next unnamed spelling
    // is silent in exactly the same way.
    //
    // This cell asks the question from the other side. It does not
    // consult the decoder's mnemonic list at all. It takes every
    // instruction line in the corpus whose LAST OPERAND FIELD is exactly
    // `%rsp` or `%esp` — the structural definition of "this instruction
    // writes the stack pointer" in AT&T syntax, independent of what the
    // instruction is called — and asserts that SOME arm claims it:
    //
    //   * `decodeSpStep` reads it as a step (bounded or unbounded), or
    //   * `movIntoStackPointerSource` routes it to the provenance
    //     classifier as an install, or
    //   * it appears in the EXPLICIT exclusion list below, each entry
    //     carrying the reason it cannot move SP downward.
    //
    // An SP write matching none of the three fails this test. That is
    // the point: a future backend, subtarget, or LLVM version that
    // invents a fourth spelling gets a loud failure here rather than a
    // silent pass in the gate that matters.
    const allocator = std.testing.allocator;

    const corpus = try buildSpWriteCorpus(allocator);
    defer allocator.free(corpus.text);

    var unclaimed: std.ArrayListUnmanaged([]const u8) = .empty;
    defer unclaimed.deinit(allocator);

    var claimed_count: usize = 0;
    var line_iter = std.mem.splitScalar(u8, corpus.text, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const parts = splitInstruction(line) orelse continue;
        if (syntaxOf(parts.operands) != .x86_att) continue;

        // The structural test for an SP write, asked WITHOUT reference
        // to the mnemonic: in AT&T syntax the destination is the last
        // operand field, so a last field of exactly `%rsp`/`%esp` is an
        // instruction whose result lands in the stack pointer.
        const field_count = operandFieldCount(parts.operands);
        if (field_count < 2) continue;
        var field_iter = operandFields(parts.operands);
        var last_field: []const u8 = "";
        while (field_iter.next()) |field| last_field = field;
        if (!isX86StackPointer(std.mem.trim(u8, last_field, " \t\r"))) continue;
        // A mnemonic that writes nothing (`cmpq %r11, %rsp`) has SP as
        // a SOURCE in its last field, not a destination.
        if (x86MnemonicWritesNothing(parts.mnemonic)) continue;

        if (spWriteIsClaimed(line, parts.mnemonic, parts.operands)) {
            claimed_count += 1;
            continue;
        }
        try unclaimed.append(allocator, line);
    }

    if (unclaimed.items.len != 0) {
        std.debug.print(
            "\nP0-14 ANTI-VACUITY: {d} instruction(s) write the stack pointer and no\n" ++
                "decoder arm claims them. Each is a silent pass in the standing gate.\n" ++
                "Either decode the spelling or add it to `spWriteIsExplicitlyExcluded`\n" ++
                "with the reason it cannot descend.\n",
            .{unclaimed.items.len},
        );
        for (unclaimed.items) |line| std.debug.print("  {s}\n", .{line});
        return error.UnclaimedStackPointerWrite;
    }

    // NON-VACUITY of the cell itself. A corpus with no SP writes in it
    // would pass this test trivially, so the corpus is required to
    // carry the spellings the four round-4 findings were about — if the
    // fixture generation ever silently stops producing them, this fails
    // rather than reporting a clean sweep over nothing.
    try std.testing.expect(claimed_count >= corpus.minimum_expected_writes);
    try std.testing.expect(corpus.saw_lea_into_stack_pointer);
    try std.testing.expect(corpus.saw_sub_into_stack_pointer);
    try std.testing.expect(corpus.saw_install_into_stack_pointer);
}

// ---------------------------------------------------------------------------
// Round 5: the PROBE side of anti-vacuity
// ---------------------------------------------------------------------------
//
// The round-4 anti-vacuity cell audits the SP-WRITE side: every
// instruction in the corpus whose destination is the stack pointer must
// be claimed by some decoder arm or by a documented exclusion. It has no
// counterpart on the PROBE side, and the two are equally load-bearing —
// `findGuardViolations` returns early from `finishFunction` the moment
// `has_probe_touch` is set, so a probe recogniser that says YES too
// often disarms the analysis just as completely as a decoder that says
// nothing at all.
//
// That is not a hypothetical symmetry. It is the round-5 finding: the
// recogniser matched the unterminated prefix `"str\txzr, [sp"`, so 38 of
// the 1045 functions in the audited kernel object were classified probed
// on the strength of a zero-initialised local at a positive offset, and
// in every one of them INV-4 was silently off.
//
// This cell asks the question over the SAME object the standing gate
// audits, and it asks it structurally: take every function whose probe
// classification rests ENTIRELY on matches that do NOT reach the page SP
// arrived at, and require that none of them is treated as probed — or
// that each is an explicitly documented exclusion. There is no exclusion
// list today, because after the termination there is nothing to exclude;
// the list exists as the cell's third disposition so that a future form
// which genuinely probes from an unreaching-looking operand gets
// reasoned about in writing rather than absorbed in silence.
//
// ## Round 6: independent STRUCTURE is not independent MODEL
//
// The tally below deliberately does not delegate to `isProbeTouch` —
// otherwise it would answer "no unreaching match is treated as probed"
// by construction on any recogniser, including a broken one. That
// independence is about the CLASSIFIER, and round 6 found that both
// classifiers nevertheless carried the same modelling error: each read
// the DISPLACEMENT text and stopped, so each counted a BARE-INDEXED
// operand (`movq $0x0, (%rsp,%rax)`, effective address SP+rax) as
// reaching. A function probed solely by the indexed form could not be
// named by the cell that exists to name exactly that.
//
// The fix keeps the classifiers independent and shares only the address
// ARITHMETIC — `x86MemoryOperandHasIndexRegister`, which answers a
// question about AT&T operand syntax and nothing about probes. Re-deriving
// x86 addressing separately in two places is how the two drifted; letting
// the cell call `isProbeTouch` is how it would stop auditing anything.

/// A probe-recogniser match, split by whether the access reaches the
/// page SP has just arrived at, and if not, by WHY it does not.
///
/// The two unreaching buckets are the two axes of the operand: a
/// positive DISPLACEMENT (round 5) and an unbounded INDEX register
/// (round 6). Kept separate rather than summed so a failure report can
/// say which axis carried the offset, and so the cell's own assertions
/// can distinguish "classified correctly" from "dropped on the floor" —
/// a match the tally silently discarded would make a function probed
/// solely by that form unnameable for the other reason.
const ProbeMatchTally = struct {
    /// Matches whose effective address is provably at SP or below —
    /// genuine touches of the page being reached.
    at_reaching_offset: usize = 0,
    /// Matches at a POSITIVE displacement — ordinary frame traffic
    /// inside space the function already owns.
    at_positive_offset: usize = 0,
    /// Matches whose displacement is empty or zero but whose operand
    /// carries an INDEX register, so the effective address is SP plus an
    /// unknown non-negative term: at or above SP, reaching nothing.
    above_stack_pointer_by_index: usize = 0,

    /// Matches classified as NOT reaching, on either axis.
    fn unreachingMatchCount(tally: ProbeMatchTally) usize {
        return tally.at_positive_offset + tally.above_stack_pointer_by_index;
    }
};

/// Classify one line's probe-recogniser interaction WITHOUT consulting
/// `isProbeTouch`, so this cell's verdict does not depend on the code it
/// audits.
///
/// The independence is the same discipline `spWriteIsClaimed` documents
/// and for the same reason: a delegating version of this function would
/// answer "no positive-offset match is treated as probed" by construction
/// on any recogniser, including the broken one.
fn tallyProbeMatchOffsets(line: []const u8, tally: *ProbeMatchTally) void {
    // AArch64: an `xzr` access through SP, in whatever addressing mode.
    for ([_][]const u8{ "str\txzr, [sp", "ldr\txzr, [sp" }) |needle| {
        const at = std.mem.indexOf(u8, line, needle) orelse continue;
        const rest = line[at + needle.len ..];
        // `[sp]` — no displacement, or a post-indexed form whose ACCESS
        // is still at SP+0 and whose writeback happens afterwards.
        if (std.mem.startsWith(u8, rest, "]")) {
            tally.at_reaching_offset += 1;
            return;
        }
        // `[sp, #<imm>]` — the displacement decides.
        if (std.mem.startsWith(u8, rest, ", #")) {
            const immediate_text = rest[3..];
            if (std.mem.startsWith(u8, immediate_text, "-")) {
                tally.at_reaching_offset += 1;
                return;
            }
            var end: usize = 0;
            while (end < immediate_text.len and
                (std.ascii.isHex(immediate_text[end]) or immediate_text[end] == 'x')) end += 1;
            const value = std.fmt.parseInt(u64, immediate_text[0..end], 0) catch {
                tally.at_positive_offset += 1;
                return;
            };
            if (value == 0) tally.at_reaching_offset += 1 else tally.at_positive_offset += 1;
            return;
        }
        return;
    }

    // x86: a zero write or a discarded read through an SP-based memory
    // operand. Same split, read off the displacement text.
    const parts = splitInstruction(line) orelse return;
    if (syntaxOf(parts.operands) != .x86_att) return;
    if (operandFieldCount(parts.operands) != 2) return;
    var iter = operandFields(parts.operands);
    const source = std.mem.trim(u8, iter.next() orelse return, " \t\r");
    const destination = std.mem.trim(u8, iter.next() orelse return, " \t\r");

    const is_zero_write = (std.mem.startsWith(u8, parts.mnemonic, "mov") or
        std.mem.startsWith(u8, parts.mnemonic, "xor")) and
        (std.mem.eql(u8, source, "$0x0") or std.mem.eql(u8, source, "$0"));
    const is_discarded_read = std.mem.startsWith(u8, parts.mnemonic, "test") and
        isX86StackPointer(source);
    if (!is_zero_write and !is_discarded_read) return;
    if (!fieldIsMemoryReference(destination)) return;
    if (!isX86StackPointer(operandBaseRegisterText(destination))) return;

    const open = std.mem.indexOfScalar(u8, destination, '(') orelse return;
    const displacement = std.mem.trim(u8, destination[0..open], " \t\r");
    const has_index = x86MemoryOperandHasIndexRegister(destination);
    // A BARE negative displacement reaches: it lands below SP with
    // nothing climbing back up. WITH an index the counted-loop premises
    // decide — the negative base must be at least one stride and the
    // index must be unscaled — and both questions are routed through the
    // SAME shared syntax predicates the recogniser uses, so the two
    // independent classifiers cannot drift on the address arithmetic
    // while staying structurally independent in how they classify.
    if (displacement.len != 0 and displacement[0] == '-') {
        if (!has_index) {
            tally.at_reaching_offset += 1;
            return;
        }
        if (x86MemoryOperandNegativeDisplacementReachesStride(displacement) and
            x86MemoryOperandIndexIsUnscaled(destination))
        {
            tally.at_reaching_offset += 1;
        } else {
            // Round 7's axis: a negative base too small to clear a page,
            // or an index whose scale outruns it. The effective address
            // climbs past SP+0 well before the walk the base was sized
            // for completes, so it reaches nothing — the same bucket a
            // bare-indexed operand lands in, and for the same reason.
            tally.above_stack_pointer_by_index += 1;
        }
        return;
    }
    // Empty or zero displacement WITH an index register: the effective
    // address is SP plus an unknown non-negative term, which is at or
    // above SP — round 6's axis, and unreaching for the same reason a
    // positive displacement is.
    if (has_index) {
        tally.above_stack_pointer_by_index += 1;
        return;
    }
    if (displacement.len == 0) {
        tally.at_reaching_offset += 1;
        return;
    }
    const value = std.fmt.parseInt(u64, displacement, 0) catch {
        tally.at_positive_offset += 1;
        return;
    };
    if (value == 0) tally.at_reaching_offset += 1 else tally.at_positive_offset += 1;
}

/// Functions whose probe classification rests entirely on matches that
/// do NOT reach the page SP arrived at — on either axis — and which are
/// nevertheless accepted as probed, each with the reason the access
/// still reaches.
///
/// Empty, and deliberately present. An entry here is a claim that a
/// specific function's above-SP access is a genuine probe, which is a
/// claim somebody has to write down and defend. The alternative —
/// letting such a function pass unremarked — is the round-5 and round-6
/// defect.
const probe_offset_exclusions = [_][]const u8{};

fn probeOffsetExclusionCovers(symbol: []const u8) bool {
    for (probe_offset_exclusions) |excluded| {
        if (std.mem.eql(u8, symbol, excluded)) return true;
    }
    return false;
}

test "P0-14 gate: the tally splits an indexed access out of the reaching class" {
    // ROUND 6. The tally is the anti-vacuity cell's INDEPENDENT model of
    // what reaches — deliberately not delegating to `isProbeTouch`, so
    // that the cell's verdict does not depend on the code it audits.
    // Independence of STRUCTURE is not independence of MODEL, and the
    // round-6 finding is that both carried the same modelling error:
    // `displacement.len == 0` counted a BARE-INDEXED operand as reaching,
    // so a function probed solely by `movq $0x0, (%rsp,%rax)` could not
    // be named by the cell that exists to name exactly that.
    //
    // Asserted here at the tally level, where the classification happens,
    // rather than only through the kernel-object sweep — the sweep can
    // only fail when the corpus happens to contain the shape, and the
    // 16-cell emission sweep found ZERO bare-indexed emissions today.
    var indexed: ProbeMatchTally = .{};
    tallyProbeMatchOffsets("       0:\t48 c7 04 04 00 00 00 00\tmovq\t$0x0, (%rsp,%rax)", &indexed);
    tallyProbeMatchOffsets("       8:\t48 c7 04 c4 00 00 00 00\tmovq\t$0x0, (%rsp,%rax,8)", &indexed);
    tallyProbeMatchOffsets("      10:\t85 24 04\ttestl\t%esp, (%rsp,%rax)", &indexed);
    tallyProbeMatchOffsets("      18:\t48 c7 04 84 00 00 00 00\tmovq\t$0x0, 0x0(%rsp,%rax,4)", &indexed);
    tallyProbeMatchOffsets("       0:\tc7 04 04 00 00 00 00\tmovl\t$0x0, (%esp,%eax)", &indexed);
    // NONE of those five reaches the page SP arrived at, and all five
    // must land in a NON-EMPTY unreaching bucket — a match the cell
    // silently dropped would make a function probed solely by the
    // indexed form unnameable for the OTHER reason (no unreaching match
    // to report), which is the same blind spot wearing a different hat.
    try std.testing.expectEqual(@as(usize, 0), indexed.at_reaching_offset);
    try std.testing.expectEqual(@as(usize, 5), indexed.above_stack_pointer_by_index);
    try std.testing.expectEqual(@as(usize, 5), indexed.unreachingMatchCount());

    // And the classes that DO reach must still be counted as reaching,
    // or the cell's `at_reaching_offset != 0` early return would stop
    // suppressing genuine probes and the sweep would report every probed
    // function as offending.
    var reaching: ProbeMatchTally = .{};
    tallyProbeMatchOffsets("      23:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)", &reaching);
    tallyProbeMatchOffsets("       7:\tc7 04 24 00 00 00 00\tmovl\t$0x0, (%esp)", &reaching);
    tallyProbeMatchOffsets("     115:\t48 c7 44 24 00 00 00 00 00\tmovq\t$0x0, 0x0(%rsp)", &reaching);
    tallyProbeMatchOffsets("      21:\t85 24 24\ttestl\t%esp, (%rsp)", &reaching);
    tallyProbeMatchOffsets(
        "      2b:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
        &reaching,
    );
    tallyProbeMatchOffsets("      14:\tff 03 00 f9\tstr\txzr, [sp]", &reaching);
    try std.testing.expectEqual(@as(usize, 6), reaching.at_reaching_offset);
    try std.testing.expectEqual(@as(usize, 0), reaching.unreachingMatchCount());

    // The round-5 class is unchanged.
    var positive: ProbeMatchTally = .{};
    tallyProbeMatchOffsets("      3c:\tff 0b 00 f9\tstr\txzr, [sp, #0x10]", &positive);
    tallyProbeMatchOffsets("      6a:\t48 c7 44 24 08 00 00 00 00\tmovq\t$0x0, 0x8(%rsp)", &positive);
    try std.testing.expectEqual(@as(usize, 0), positive.at_reaching_offset);
    try std.testing.expectEqual(@as(usize, 2), positive.at_positive_offset);
    try std.testing.expectEqual(@as(usize, 2), positive.unreachingMatchCount());
}

test "P0-14 gate: the tally binds the negative arm exactly as the recogniser does" {
    // ROUND 7. The tally is an INDEPENDENT CLASSIFIER, and independence
    // of classifier is not licence to model the address arithmetic
    // differently. Round 6 fixed the empty-displacement index blind spot
    // in both places and left the negative arm answering "reaching" on
    // the leading '-' in both — so the cell that exists to name a
    // function probed solely by an unreaching access could not name one
    // probed solely by `-0x8(%rsp,%rax,8)`.
    //
    // The magnitude and scale questions are routed through the same
    // shared syntax predicates the recogniser uses
    // (`x86MemoryOperandNegativeDisplacementReachesStride`,
    // `x86MemoryOperandIndexIsUnscaled`), exactly as
    // `x86MemoryOperandHasIndexRegister` already was: the address
    // ARITHMETIC is single-sourced while the two CLASSIFIERS stay
    // structurally independent.
    var unbounded: ProbeMatchTally = .{};
    tallyProbeMatchOffsets(
        "       0:\t48 c7 44 c4 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp,%rax,8)",
        &unbounded,
    );
    tallyProbeMatchOffsets(
        "       9:\t48 c7 44 04 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax)",
        &unbounded,
    );
    tallyProbeMatchOffsets(
        "      12:\t48 c7 44 c4 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax,8)",
        &unbounded,
    );
    tallyProbeMatchOffsets(
        "      1b:\t48 c7 84 04 00 f8 ff ff 00 00 00 00\tmovq\t$0x0, -0x800(%rsp,%rax)",
        &unbounded,
    );
    tallyProbeMatchOffsets("      24:\t85 a4 c4 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax,8)", &unbounded);
    // Every one lands in a NON-EMPTY unreaching bucket. A silently
    // dropped match makes a function probed solely by that form
    // unnameable for the other reason — no unreaching match to report —
    // which is the same blind spot wearing a different hat.
    try std.testing.expectEqual(@as(usize, 0), unbounded.at_reaching_offset);
    try std.testing.expectEqual(@as(usize, 5), unbounded.above_stack_pointer_by_index);
    try std.testing.expectEqual(@as(usize, 5), unbounded.unreachingMatchCount());

    // The counted loop, the alternate index register, the explicit
    // scale-1 spelling, a larger stride multiple, and the BARE negative
    // (which carries no magnitude condition) all stay reaching — the
    // tally must agree with the recogniser on these rows too, or the
    // anti-vacuity cell starts reporting every probed function.
    var reaching: ProbeMatchTally = .{};
    tallyProbeMatchOffsets("      2b:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)", &reaching);
    tallyProbeMatchOffsets("      32:\t85 a4 14 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%r10)", &reaching);
    tallyProbeMatchOffsets(
        "      39:\t48 c7 84 04 00 f0 ff ff 00 00 00 00\tmovq\t$0x0, -0x1000(%rsp,%rax,1)",
        &reaching,
    );
    tallyProbeMatchOffsets("      45:\t85 a4 04 00 e0 ff ff\ttestl\t%esp, -0x2000(%rsp,%rax)", &reaching);
    tallyProbeMatchOffsets(
        "      4c:\t48 c7 44 24 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp)",
        &reaching,
    );
    try std.testing.expectEqual(@as(usize, 5), reaching.at_reaching_offset);
    try std.testing.expectEqual(@as(usize, 0), reaching.unreachingMatchCount());

    // AGREEMENT, asserted MECHANICALLY over the whole corpus of round-6
    // and round-7 spellings rather than as two hand-kept lists that can
    // drift apart. For every line, the tally's reaching verdict and the
    // recogniser's probe verdict must be the SAME bit.
    const agreement_corpus = [_][]const u8{
        // Round 7 unreaching.
        "       0:\t48 c7 44 c4 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp,%rax,8)",
        "       9:\t48 c7 44 04 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax)",
        "      12:\t48 c7 44 c4 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax,8)",
        "      1b:\t48 c7 84 04 00 f8 ff ff 00 00 00 00\tmovq\t$0x0, -0x800(%rsp,%rax)",
        "      24:\t85 a4 c4 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax,8)",
        "      2d:\t85 64 04 f8\ttestl\t%esp, -0x8(%rsp,%rax)",
        "      31:\tc7 44 84 fc 00 00 00 00\tmovl\t$0x0, -0x4(%esp,%eax,4)",
        // Round 7 reaching.
        "      2b:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
        "      32:\t85 a4 14 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%r10)",
        "      39:\t48 c7 84 04 00 f0 ff ff 00 00 00 00\tmovq\t$0x0, -0x1000(%rsp,%rax,1)",
        "      45:\t85 a4 04 00 e0 ff ff\ttestl\t%esp, -0x2000(%rsp,%rax)",
        "      4c:\t48 c7 44 24 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp)",
        "      55:\t85 64 24 f8\ttestl\t%esp, -0x8(%rsp)",
        // Round 6 index axis.
        "       0:\t48 c7 04 04 00 00 00 00\tmovq\t$0x0, (%rsp,%rax)",
        "       8:\t48 c7 04 c4 00 00 00 00\tmovq\t$0x0, (%rsp,%rax,8)",
        "      10:\t85 24 04\ttestl\t%esp, (%rsp,%rax)",
        "      18:\t48 c7 04 84 00 00 00 00\tmovq\t$0x0, 0x0(%rsp,%rax,4)",
        "       0:\tc7 04 04 00 00 00 00\tmovl\t$0x0, (%esp,%eax)",
        // Round 5 displacement axis, and the plain reaching forms.
        "      6a:\t48 c7 44 24 08 00 00 00 00\tmovq\t$0x0, 0x8(%rsp)",
        "      23:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)",
        "       7:\tc7 04 24 00 00 00 00\tmovl\t$0x0, (%esp)",
        "     115:\t48 c7 44 24 00 00 00 00 00\tmovq\t$0x0, 0x0(%rsp)",
        "      21:\t85 24 24\ttestl\t%esp, (%rsp)",
        "      6a:\t48 83 34 24 00\txorq\t$0x0, (%rsp)",
    };
    for (agreement_corpus) |line| {
        var one: ProbeMatchTally = .{};
        tallyProbeMatchOffsets(line, &one);
        const tally_says_reaching = one.at_reaching_offset != 0;
        const recogniser_says_probed = isProbeTouch(line);
        if (tally_says_reaching != recogniser_says_probed) {
            std.debug.print(
                "\nP0-14 TALLY DISAGREEMENT: tally reaching={} recogniser probed={}\n  {s}\n",
                .{ tally_says_reaching, recogniser_says_probed, line },
            );
            return error.TallyDisagreesWithRecogniser;
        }
        // And every line in the corpus must be CLASSIFIED by the tally
        // at all — a line it silently ignores would agree vacuously.
        try std.testing.expect(one.at_reaching_offset + one.unreachingMatchCount() == 1);
    }
}

test "P0-14 gate: no function is treated as probed solely by an unreaching access" {
    if (@import("builtin").cpu.arch != .aarch64 or !@import("builtin").os.tag.isDarwin()) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const object_path = try buildKernelObject(allocator, &tmp);
    defer allocator.free(object_path);

    const listing = try disassemble(allocator, object_path);
    defer allocator.free(listing);

    var offending: std.ArrayListUnmanaged([]const u8) = .empty;
    defer offending.deinit(allocator);

    var function_count: usize = 0;
    var probed_function_count: usize = 0;
    var positive_offset_match_count: usize = 0;

    var current_symbol: []const u8 = "<before first symbol>";
    var tally: ProbeMatchTally = .{};
    var recogniser_said_probed = false;

    const finish = struct {
        fn run(
            gpa: std.mem.Allocator,
            out: *std.ArrayListUnmanaged([]const u8),
            symbol: []const u8,
            counts: ProbeMatchTally,
            said_probed: bool,
        ) !void {
            // The failing shape: the recogniser answered "probed" for a
            // function NONE of whose matches reaches the page SP arrived
            // at — on either axis. Round 5's axis is a positive
            // displacement; round 6's is an index register with no
            // negative displacement to bound it. Asking
            // `unreachingMatchCount` rather than `at_positive_offset`
            // alone is what makes the cell able to name a function
            // probed solely by the indexed form.
            if (!said_probed) return;
            if (counts.at_reaching_offset != 0) return;
            if (counts.unreachingMatchCount() == 0) return;
            if (probeOffsetExclusionCovers(symbol)) return;
            try out.append(gpa, symbol);
        }
    }.run;

    var line_iter = std.mem.splitScalar(u8, listing, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const is_label = line.len != 0 and line[line.len - 1] == ':' and
            std.mem.indexOfScalar(u8, line, '\t') == null;
        if (is_label) {
            try finish(allocator, &offending, current_symbol, tally, recogniser_said_probed);
            if (recogniser_said_probed) probed_function_count += 1;
            positive_offset_match_count += tally.at_positive_offset;
            function_count += 1;
            current_symbol = line[0 .. line.len - 1];
            tally = .{};
            recogniser_said_probed = false;
            continue;
        }
        tallyProbeMatchOffsets(line, &tally);
        if (isProbeTouch(line)) recogniser_said_probed = true;
    }
    try finish(allocator, &offending, current_symbol, tally, recogniser_said_probed);
    if (recogniser_said_probed) probed_function_count += 1;
    positive_offset_match_count += tally.at_positive_offset;
    function_count += 1;

    if (offending.items.len != 0) {
        std.debug.print(
            "\nP0-14 PROBE ANTI-VACUITY: {d} function(s) are treated as PROBED although\n" ++
                "NO probe-recogniser match in them reaches the page SP arrived at — every\n" ++
                "one lands above SP, either at a POSITIVE displacement or through an INDEX\n" ++
                "register with no negative displacement bounding it. Neither can fault on\n" ++
                "the guard, and in each of these INV-4's unbounded-move detection is\n" ++
                "disarmed. Either terminate the recogniser on the axis that let it through\n" ++
                "or add the function to `probe_offset_exclusions` with the reason its\n" ++
                "access still reaches the page SP arrived at.\n",
            .{offending.items.len},
        );
        for (offending.items) |symbol| std.debug.print("  {s}\n", .{symbol});
        return error.UnreachingProbeAccepted;
    }

    // NON-VACUITY. This cell means nothing over a listing with no
    // positive-offset accesses in it and nothing over one with no probes.
    // Both signals are read from the object that was actually
    // disassembled, so a fixture that silently stopped carrying either
    // fails here rather than reporting a clean sweep over nothing.
    //
    // The floors are deliberately far below the measured values (1045
    // functions, 373 positive-offset matches, 134 probed functions in
    // this tree) so that ordinary code churn does not trip them, while a
    // corpus that collapsed would.
    try std.testing.expect(function_count >= 500);
    try std.testing.expect(positive_offset_match_count >= 50);
    try std.testing.expect(probed_function_count >= 50);
}

/// The kernel functions holding the fiber-switch installs of the
/// offloads whose verdict the round-4 review rested on the probe
/// recogniser for, and which the round-5 offset termination
/// reclassifies as UNPROBED: the exported `send`/`recv` entry points
/// and the TLS server-handshake helper.
///
/// Every one of them is still clean, and the reason is stated rather
/// than inherited from a green gate run — see the cell below.
///
/// `_abi.runPendingServerHandshake` holds the TLS server-handshake
/// offload that `_zap_socket_tls_server_handshake` and
/// `_zap_socket_tls_server_upgrade` held while it was inlined into them
/// (and `_zap_socket_tls_accept` before accepting and handshaking became
/// two steps). It is the one helper both exports call, and it stopped
/// being inlined when it gained the dead-stack discard's yield
/// (`ProcessContext.discardDeadStack`), so the two exports no longer
/// contain a fiber switch at all. It has the same shape — no probe, an
/// immediate frame far below the stride, and fiber-switch installs: the
/// offload's two and the discard's one.
const reclassified_kernel_entry_points = [_][]const u8{
    "_zap_socket_send",
    "_zap_socket_recv",
    "_abi.runPendingServerHandshake",
};

test "P0-14 gate: the reclassified kernel entry points are clean for a stated reason" {
    if (@import("builtin").cpu.arch != .aarch64 or !@import("builtin").os.tag.isDarwin()) {
        return error.SkipZigTest;
    }
    // Round 5 changed these four functions' probe classification from
    // PROBED to UNPROBED: each contains exactly one `str xzr, [sp, #N]`
    // at a positive offset and no access at SP+0. Under the round-4
    // recogniser they were probed, and a probed function's dynamic steps
    // are exempt — so their green verdict RESTED on a classification that
    // has now been withdrawn.
    //
    // A gate that simply stays green after that is not evidence. This
    // cell states why they are clean WITHOUT the exemption, and asserts
    // each half separately, so a future change that breaks either half
    // fails here with the reason named:
    //
    //   (a) Every IMMEDIATE SP step in them is at most 0x180 = 384
    //       bytes — two orders below the 4096-byte stride — so INV-1 is
    //       satisfied by the step size alone. The probe exemption never
    //       applied to immediate steps in the first place;
    //       `findGuardViolations` measures those against the stride
    //       unconditionally.
    //
    //   (b) Every `mov sp, x4` in them is a FIBER CONTEXT SWITCH, not a
    //       descent. `x4` is loaded by `ldp x4, x29, [x2]` from the
    //       target context record — a memory load whose base has no SP
    //       provenance — so `classifyStackPointerInstall` resolves it to
    //       `.stack_switch`. Installing a foreign, already-mapped stack
    //       pointer crosses no guard: the incoming stack has its own.
    //
    // Neither half mentions probing. That is the point.
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const object_path = try buildKernelObject(allocator, &tmp);
    defer allocator.free(object_path);

    const listing = try disassemble(allocator, object_path);
    defer allocator.free(listing);

    var instruction_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer instruction_lines.deinit(allocator);

    for (reclassified_kernel_entry_points) |symbol| {
        instruction_lines.clearRetainingCapacity();

        var found = false;
        var probe_touches: usize = 0;
        var immediate_steps: usize = 0;
        var installs: usize = 0;
        var largest_immediate_step: u64 = 0;

        var in_function = false;
        var line_iter = std.mem.splitScalar(u8, listing, '\n');
        while (line_iter.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            const is_label = line.len != 0 and line[line.len - 1] == ':' and
                std.mem.indexOfScalar(u8, line, '\t') == null;
            if (is_label) {
                if (in_function) break;
                in_function = std.mem.eql(u8, line[0 .. line.len - 1], symbol);
                if (in_function) found = true;
                continue;
            }
            if (!in_function) continue;
            if (splitInstruction(line) == null) continue;

            if (isProbeTouch(line)) probe_touches += 1;

            if (decodeSpStep(line)) |step| {
                // A RUNTIME-sized step in an unprobed function would be a
                // violation, and neither reason (a) nor (b) would cover
                // it. None of these four contains one; assert that
                // directly rather than inferring it from the totals.
                const bytes = step.bytes orelse {
                    std.debug.print(
                        "\n=== P0-14: {s} contains a RUNTIME-sized SP step ===\n{s}\n" ++
                            "Neither stated reason covers this, and the function is no\n" ++
                            "longer classified as probed.\n",
                        .{ symbol, line },
                    );
                    return error.TestUnexpectedResult;
                };
                immediate_steps += 1;
                largest_immediate_step = @max(largest_immediate_step, bytes);
            }

            if (movIntoStackPointerSource(line) != null) {
                installs += 1;
                // Reason (b), asserted per install through the same
                // classifier the gate uses.
                const install_index = instruction_lines.items.len;
                try instruction_lines.append(allocator, line);
                if (classifyStackPointerInstall(instruction_lines.items, install_index) != .stack_switch) {
                    std.debug.print(
                        "\n=== P0-14: {s} installs SP from a DESCENT-provenance register ===\n{s}\n" ++
                            "This function is no longer classified as probed, so a descending\n" ++
                            "install in it is an unbounded unprobed move.\n",
                        .{ symbol, line },
                    );
                    return error.TestUnexpectedResult;
                }
                continue;
            }
            try instruction_lines.append(allocator, line);
        }

        try std.testing.expect(found);

        // The reclassification itself: these four must now read as
        // UNPROBED. If a future change made them probed again, the two
        // stated reasons would stop being the thing keeping them clean,
        // and this cell would be asserting something else.
        try std.testing.expectEqual(@as(usize, 0), probe_touches);

        // Reason (a), as a bound rather than an exact size: the largest
        // immediate step must stay under the stride.
        try std.testing.expect(immediate_steps >= 1);
        try std.testing.expect(largest_immediate_step < probe_stride_bytes);

        // NON-VACUITY of reason (b): these functions are the fiber
        // trampolines, so each must actually CONTAIN the installs the
        // reason is about. A refactor that removed them would make the
        // `.stack_switch` assertions above pass over nothing.
        try std.testing.expect(installs >= 2);
    }
}

// ---------------------------------------------------------------------------
// #451: what the analysis has to see in the objects of the build machine
// ---------------------------------------------------------------------------

/// How many violations the gate finds in a function with this code, a listing
/// of LLVM's `objdump -d --no-show-raw-insn`.
fn violationCount(listing: []const u8) !usize {
    var violations = try findGuardViolations(std.testing.allocator, listing);
    defer violations.deinit(std.testing.allocator);
    return violations.items.len;
}

test "#451: a frame between one and two pages needs a probe, though no step is above a page" {
    // `char buffer[6000]` in C, compiled without probes.
    try std.testing.expectEqual(1, try violationCount("0000000000000088 <pageAndAHalf>:\n" ++
        "      88:      \tstp\tx29, x30, [sp, #-0x20]!\n" ++
        "      8c:      \tstr\tx28, [sp, #0x10]\n" ++
        "      90:      \tmov\tx29, sp\n" ++
        "      94:      \tsub\tsp, sp, #0x1, lsl #12   // =0x1000\n" ++
        "      98:      \tsub\tsp, sp, #0x770\n" ++
        "      9c:      \tmov\tx0, sp\n" ++
        "      a0:      \tbl\t0xa0 <pageAndAHalf+0x18>\n"));
}

test "#451: a step in vector lengths counts with the longest vector" {
    // 31 vectors of up to 256 bytes.
    try std.testing.expectEqual(1, try violationCount("0000000000000000 <vectors>:\n" ++
        "       0:      \tstp\tx29, x30, [sp, #-0x10]!\n" ++
        "       4:      \taddvl\tsp, sp, #-0x1f\n" ++
        "       8:      \tstr\tz0, [sp]\n"));
}

test "#451: a probe elsewhere in the function does not excuse a frame of unknown size" {
    try std.testing.expectEqual(1, try violationCount("0000000000000000 <variableLength>:\n" ++
        "       0:      \tstp\tx29, x30, [sp, #-0x10]!\n" ++
        "       4:      \tmov\tx29, sp\n" ++
        "       8:      \tstr\txzr, [sp]\n" ++
        "       c:      \tmov\tx8, sp\n" ++
        "      10:      \tsub\tx0, x8, x9\n" ++
        "      14:      \tmov\tsp, x0\n" ++
        "      18:      \tbl\t0x18 <variableLength+0x18>\n"));
}

test "#451: a listing without functions is an error" {
    try std.testing.expectError(error.NoFunctions, violationCount(""));
}
