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

/// The x86/x86_64 half of `decodeSpStep`: a two-operand instruction
/// whose destination is exactly `%rsp`/`%esp` and whose source is the
/// stack pointer itself.
fn decodeX86SpStep(line: []const u8) ?SpStep {
    const parts = splitInstruction(line) orelse return null;
    const operands = withoutObjdumpComment(parts.operands);

    const comma = std.mem.lastIndexOfScalar(u8, operands, ',') orelse return null;
    const destination = std.mem.trim(u8, operands[comma + 1 ..], " \t\r");
    if (!isX86StackPointer(destination)) return null;

    const source = std.mem.trim(u8, operands[0..comma], " \t\r");

    // `subq`/`subl` — the fixed-frame decrement. `addq`/`addl` moves SP
    // UP (the epilogue) and is deliberately not a step.
    if (std.mem.eql(u8, parts.mnemonic, "subq") or std.mem.eql(u8, parts.mnemonic, "subl")) {
        if (source.len == 0) return null;
        if (source[0] != '$') {
            // A register source: the magnitude is a runtime value. This
            // is the self-hosted backend's `movl $imm, %eax` /
            // `subq %rax, %rsp` pair.
            return .{ .address = parseAddress(line), .bytes = null, .text = line };
        }
        // A memory destination would have been rejected above, so what
        // remains is a plain immediate. objdump renders negatives with a
        // leading `-`, which cannot be a decrement magnitude.
        if (source.len < 2 or source[1] == '-') return null;
        const immediate = std.fmt.parseInt(u64, source[1..], 0) catch return null;
        return .{ .address = parseAddress(line), .bytes = immediate, .text = line };
    }

    // The over-aligned MASK, rewriting SP in place. Unbounded: the
    // immediate is an alignment mask, not a distance.
    if (std.mem.eql(u8, parts.mnemonic, "andq") or std.mem.eql(u8, parts.mnemonic, "andl")) {
        return .{ .address = parseAddress(line), .bytes = null, .text = line };
    }

    return null;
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
                // A memory operand BASED on SP does not carry SP's
                // value: `movq 0x8(%rsp), %rax` loads what is stored
                // there. That is handled by the load arm of the
                // classifier, not here — treating it as SP-derived would
                // call every frame reload a descent.
                if (fieldIsMemoryReference(field)) continue;
                if (isX86StackPointer(std.mem.trim(u8, field, " \t\r"))) return true;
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
/// is that it moves no information: a zero store, or a `test` whose
/// result is discarded. A store of a live register through SP is a
/// spill, and accepting it would let any function with one claim to be
/// probed — the negative controls in the recogniser cells pin that.
fn isProbeTouch(line: []const u8) bool {
    if (std.mem.indexOf(u8, line, "str\txzr, [sp") != null) return true;
    if (std.mem.indexOf(u8, line, "ldr\txzr, [sp") != null) return true;

    const parts = splitInstruction(line) orelse return false;
    if (syntaxOf(parts.operands) != .x86_att) return false;
    if (operandFieldCount(parts.operands) != 2) return false;

    var iter = operandFields(parts.operands);
    const source = std.mem.trim(u8, iter.next() orelse return false, " \t\r");
    const destination = std.mem.trim(u8, iter.next() orelse return false, " \t\r");

    // LLVM: a ZERO store through the stack pointer. The zero matters —
    // a non-zero immediate store is data being written, not a page being
    // walked.
    if (std.mem.startsWith(u8, parts.mnemonic, "mov")) {
        if (!std.mem.eql(u8, source, "$0x0") and !std.mem.eql(u8, source, "$0")) return false;
        if (!fieldIsMemoryReference(destination)) return false;
        return isX86StackPointer(operandBaseRegisterText(destination));
    }

    // Self-hosted x86_64: `testl %esp, <mem through SP>` — a READ whose
    // result is discarded, in either addressing mode (`(%rsp)` for the
    // over-aligned loop, `-0x1000(%rsp,%rax)` for the counted one).
    if (std.mem.startsWith(u8, parts.mnemonic, "test")) {
        if (!isX86StackPointer(source)) return false;
        if (!fieldIsMemoryReference(destination)) return false;
        return isX86StackPointer(operandBaseRegisterText(destination));
    }

    return false;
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
