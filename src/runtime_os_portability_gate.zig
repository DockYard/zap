//! Runtime OS-portability grep-gate (the lock-in for the
//! runtime-OS-portability campaign).
//!
//! The embedded runtime (`src/runtime.zig`) is `@embedFile`'d into **every**
//! Zap user binary, so any raw per-OS syscall in it (`std.c.write`,
//! `std.posix.open`, `std.os.linux.getrandom`, …) is a per-OS assumption in
//! every Zap program on every target. The campaign's architecture confines
//! such calls to the comptime-selected `runtime_os` seam. This test ENFORCES
//! that confinement: it scans `runtime.zig` and FAILS the build if a raw
//! `std.c.` / `std.posix.` / `std.os.` call appears OUTSIDE the allowlisted
//! regions.
//!
//! ## Allowlisted regions (where per-OS calls legitimately live)
//!
//!  * The `runtime_os` seam — between `// ZAP_RUNTIME_OS_SEAM_BEGIN` and
//!    `// ZAP_RUNTIME_OS_SEAM_END`. This is the comptime-selected OS-primitive
//!    layer; per-OS calls are its whole purpose.
//!  * Test-only scaffolding — between `// ZAP_RUNTIME_OS_TESTONLY_BEGIN` and
//!    `// ZAP_RUNTIME_OS_TESTONLY_END` (the `builtin.is_test`-gated ARC
//!    slab-pool), and inside any top-level `test { … }` / `test "…" { … }`
//!    block. This code never ships in a user binary, so it is not part of the
//!    port surface.
//!  * A short, explicitly-enumerated list of genuinely-irreducible
//!    comptime references (see `irreducible_allowlist`), each with a
//!    documented reason.
//!
//! A new raw `std.c.write` / `std.posix.open` / etc. added to the GENERAL
//! runtime body fails this test with the precise `runtime.zig:<line>` and the
//! offending call, instructing the author to move it into the `runtime_os`
//! seam. This makes portability ENFORCED architecture, not a convention.
//!
//! ## Phase D — the crash handler is now covered as general body
//!
//! Through Phase C, the Domain-B crash handler (`// ZAP_RUNTIME_OS_CRASH_BEGIN`
//! /`END`) was a SEPARATE allowlisted region: its POSIX `sigaction` / `_exit` /
//! ASLR-slide calls had no uniform `std` abstraction and were the deferred
//! deep domain. Phase D migrated every one of those OS-divergent primitives
//! into the `runtime_os` seam (`installCrashHandlers`, `abortProcess`,
//! `imageSlide`, plus the per-OS fault→kind mapping), so the crash region no
//! longer contains a single raw per-OS call — only portable `std.debug`
//! symbolization. The crash allowlist is therefore CLOSED: the crash handler
//! is scanned as general body like everything else, and a raw per-OS call
//! reintroduced there fails the gate. The `// ZAP_RUNTIME_OS_CRASH_BEGIN`/`END`
//! markers remain in `runtime.zig` purely as orienting section comments; they
//! no longer drive an allowlist. The runtime is now FULLY OS-portable, with
//! EVERY domain — including the crash handler — confined to the seam and
//! enforced here.
//!
//! ## Concurrency-kernel tree (P4-R2 finding #7)
//!
//! The M:N concurrency kernel (`src/runtime/concurrency/`) also ships into user
//! binaries and is inherently OS-coupled (futex, guard-paged stacks, monotonic
//! clocks, opt-in env knobs). Through Phase 4 its per-OS calls were governed
//! only by comment — a NEW `std.c.` added to, say, the scheduler hot path would
//! ship silently on a target that happens to link libc. A second gate below now
//! SCANS the kernel's production files and FAILS the build on any per-OS call
//! outside the explicitly-enumerated, documented seams (`kernel_seam_allowlist`
//! — futex primitive, stack-guard `mprotect`, scheduler env knobs, Linux
//! monotonic clock). Kernel test code is excluded exactly as it is not shipped:
//! everything from a file's `const testing = std.testing;` boundary onward (its
//! test section and helpers), plus the pure test-harness files, is skipped. The
//! kernel's per-OS calls are legitimate OS PRIMITIVES (their own tiny seam
//! layer, like `runtime_os`), not portability leaks — so they are allowlisted
//! WITH a rationale, not moved; the gate's job here is to catch the NEXT one
//! that is not.

const std = @import("std");

/// The embedded-runtime source — the single port surface this gate guards.
/// Embedded at comptime so the test has no filesystem dependency and runs in
/// the normal `zig build test` gate on any host. This file is a sibling of
/// `runtime.zig` so the embed stays inside the package path.
const runtime_source = @embedFile("runtime.zig");

/// The banned raw-OS-call prefixes. `std.os.` is included because the
/// non-portable members (`std.os.linux.*`, `std.os.windows.*`, `std.os.wasi.*`)
/// are per-OS; the portable `std.os.tag`-style references do not appear as
/// call prefixes in the runtime body, and any that did would correctly be
/// flagged for review. The seam itself uses these prefixes — that is exactly
/// why the seam region is allowlisted.
const banned_prefixes = [_][]const u8{
    "std.c.",
    "std.posix.",
    "std.os.",
};

/// One genuinely-irreducible reference that the gate permits in the general
/// body, with the reason it cannot move into the seam. These are comptime
/// TYPE references / capability probes, not runtime syscalls.
const Irreducible = struct {
    /// Exact substring that must appear on the offending (comment-stripped)
    /// line for the allowance to apply.
    needle: []const u8,
    /// Why this reference is irreducible (documentation; not checked).
    reason: []const u8,
};

const irreducible_allowlist = [_]Irreducible{
    .{
        .needle = "std.posix.mode_t",
        .reason =
        \\Comptime capability probe, not a syscall. The Domain-C file-mode
        \\code uses `std.posix.mode_t != u0` to decide AT COMPTIME whether the
        \\selected target has POSIX permission bits (it does on POSIX; it is
        \\`u0` on Windows/WASI, where std selects its portable Permissions
        \\variant). This is portable type introspection that compiles on every
        \\target — moving it into the seam would not change its behavior and
        \\would obscure that it is a portability guard, not an OS call.
        ,
    },
};

/// A half-open `[start_line, end_line)` allowlisted line range, plus the
/// marker name (for diagnostics). Lines are 1-based.
const Region = struct {
    name: []const u8,
    start_line: usize,
    end_line: usize,
};

/// Sentinel comment markers that open/close a named allowlisted region.
/// Each is matched as a trimmed line prefix so trailing marker arguments
/// (e.g. `slab-pool`) are tolerated.
const RegionMarker = struct {
    name: []const u8,
    begin: []const u8,
    end: []const u8,
};

// NOTE: the Domain-B crash handler (`// ZAP_RUNTIME_OS_CRASH_BEGIN`/`END`) is
// deliberately NOT listed here — Phase D moved its OS-divergent primitives into
// the seam, so the crash handler is now scanned as general body (see the module
// doc's "Phase D" section). The crash markers remain in `runtime.zig` only as
// orienting section comments.
const region_markers = [_]RegionMarker{
    .{ .name = "runtime_os seam", .begin = "// ZAP_RUNTIME_OS_SEAM_BEGIN", .end = "// ZAP_RUNTIME_OS_SEAM_END" },
    .{ .name = "test-only scaffolding", .begin = "// ZAP_RUNTIME_OS_TESTONLY_BEGIN", .end = "// ZAP_RUNTIME_OS_TESTONLY_END" },
};

/// Strip a `//`-comment (line or doc comment) from `line`, returning only the
/// code portion. Quote-aware: a `//` inside a string/char literal is NOT a
/// comment. Zap runtime source uses no `\\`-multiline-string lines that
/// contain banned prefixes outside comments, but quote tracking keeps the
/// scanner correct if one were added.
fn codePortion(line: []const u8) []const u8 {
    var i: usize = 0;
    var in_string = false;
    var in_char = false;
    while (i + 1 <= line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\') {
                i += 1; // skip escaped char
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (in_char) {
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (c == '\'') in_char = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '\'' => in_char = true,
            '/' => {
                if (i + 1 < line.len and line[i + 1] == '/') {
                    return line[0..i];
                }
            },
            else => {},
        }
    }
    return line;
}

/// Whether `code` (a comment-stripped line) contains a banned raw-OS-call
/// prefix that is part of an actual reference (not, e.g., the tail of a longer
/// identifier). Returns the matched prefix, or `null`.
fn bannedPrefixIn(code: []const u8) ?[]const u8 {
    for (banned_prefixes) |prefix| {
        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, code, search_from, prefix)) |idx| {
            // Reject a match whose char immediately before is an identifier
            // char (so `my_std.c.x` or `xstd.posix.y` would not false-match);
            // `std` must start a token.
            const ok_before = idx == 0 or !isIdentChar(code[idx - 1]);
            if (ok_before) return prefix;
            search_from = idx + prefix.len;
        }
    }
    return null;
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

/// Whether the trimmed `code` line matches an enumerated irreducible.
fn isIrreducible(code: []const u8) bool {
    for (irreducible_allowlist) |entry| {
        if (std.mem.indexOf(u8, code, entry.needle) != null) return true;
    }
    return false;
}

/// A detected violation: a banned prefix on a general-body code line.
const Violation = struct {
    line_number: usize,
    prefix: []const u8,
    line_text: []const u8,
};

/// Scan `source` and return the list of violations (raw OS calls outside any
/// allowlisted region). Caller owns the returned slice. Also returns, via
/// out-params, the count of allowlisted hits per region kind for a sanity
/// assertion (the gate must SEE the seam/crash calls, proving region tracking
/// works rather than silently matching nothing).
const ScanResult = struct {
    violations: []Violation,
    seam_hits: usize,
    testonly_hits: usize,
    testblock_hits: usize,
    irreducible_hits: usize,
};

fn scan(allocator: std.mem.Allocator, source: []const u8) !ScanResult {
    var violations: std.ArrayList(Violation) = .empty;
    errdefer violations.deinit(allocator);

    var seam_hits: usize = 0;
    var testonly_hits: usize = 0;
    var testblock_hits: usize = 0;
    var irreducible_hits: usize = 0;

    // Region state: which marker region (if any) we are currently inside.
    var in_region: ?usize = null; // index into region_markers

    // `test { … }` / `test "…" { … }` brace-depth state. A top-level test
    // block opens at brace depth 0 and we track nesting to find its close.
    var in_test_block = false;
    var test_block_depth: usize = 0;

    var line_number: usize = 0;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| {
        line_number += 1;
        const trimmed = std.mem.trimStart(u8, raw_line, " \t");

        // --- Region marker transitions (matched on the trimmed RAW line so a
        //     marker is recognized even though it is itself a comment). ---
        if (in_region) |region_idx| {
            if (std.mem.startsWith(u8, trimmed, region_markers[region_idx].end)) {
                in_region = null;
                continue;
            }
        } else {
            var matched_open = false;
            for (region_markers, 0..) |marker, idx| {
                if (std.mem.startsWith(u8, trimmed, marker.begin)) {
                    in_region = idx;
                    matched_open = true;
                    break;
                }
            }
            if (matched_open) continue;
        }

        // --- `test` block tracking (only when not inside a marker region). ---
        if (in_region == null) {
            if (!in_test_block) {
                // A top-level test block: a line that begins with `test ` or
                // `test"` at column 0 (top-level) — the runtime's test blocks
                // are all top-level. Use the raw line so indentation matters.
                if (std.mem.startsWith(u8, raw_line, "test ") or std.mem.startsWith(u8, raw_line, "test\"")) {
                    in_test_block = true;
                    test_block_depth = 0;
                }
            }
            if (in_test_block) {
                // Track braces on the CODE portion so a `{`/`}` in a comment or
                // string does not skew the depth.
                const code_for_braces = codePortion(raw_line);
                for (code_for_braces) |c| {
                    if (c == '{') test_block_depth += 1;
                    if (c == '}') {
                        if (test_block_depth > 0) test_block_depth -= 1;
                        if (test_block_depth == 0) {
                            // Closing brace of the test block; it closes at the
                            // END of this line.
                            in_test_block = false;
                        }
                    }
                }
            }
        }

        // --- Banned-prefix detection on the comment-stripped code. ---
        const code = codePortion(raw_line);
        const matched = bannedPrefixIn(code) orelse continue;

        // Classify the hit by region.
        if (in_region) |region_idx| {
            switch (region_idx) {
                0 => seam_hits += 1,
                1 => testonly_hits += 1,
                else => {},
            }
            continue;
        }
        if (in_test_block) {
            testblock_hits += 1;
            continue;
        }
        if (isIrreducible(code)) {
            irreducible_hits += 1;
            continue;
        }

        // Not allowlisted anywhere → a violation.
        try violations.append(allocator, .{
            .line_number = line_number,
            .prefix = matched,
            .line_text = std.mem.trim(u8, raw_line, " \t\r"),
        });
    }

    return .{
        .violations = try violations.toOwnedSlice(allocator),
        .seam_hits = seam_hits,
        .testonly_hits = testonly_hits,
        .testblock_hits = testblock_hits,
        .irreducible_hits = irreducible_hits,
    };
}

test "runtime.zig has no raw std.c/std.posix/std.os calls outside the runtime_os seam or test scaffolding (crash handler now covered)" {
    const allocator = std.testing.allocator;
    const result = try scan(allocator, runtime_source);
    defer allocator.free(result.violations);

    if (result.violations.len != 0) {
        // Emit a precise, actionable report for every violation, then fail.
        std.debug.print(
            \\
            \\========================================================================
            \\runtime OS-portability gate FAILED: {d} raw per-OS call(s) found in
            \\src/runtime.zig OUTSIDE the allowlisted regions.
            \\
            \\The embedded runtime ships into EVERY Zap user binary on EVERY target,
            \\so a raw `std.c.` / `std.posix.` / `std.os.` call here is a per-OS
            \\assumption in every Zap program. Move it into the `runtime_os` seam
            \\(`src/runtime_os/{{posix,windows,wasi}}.zig` + the inline seam between
            \\`// ZAP_RUNTIME_OS_SEAM_BEGIN`/`END` in runtime.zig), adding the
            \\primitive to ALL THREE backends, OR — if it belongs to the Domain-B
            \\crash handler — place it inside the
            \\`// ZAP_RUNTIME_OS_CRASH_BEGIN`/`END` region.
            \\------------------------------------------------------------------------
            \\
        , .{result.violations.len});
        for (result.violations) |v| {
            std.debug.print("  src/runtime.zig:{d}: raw `{s}` call — move it into the runtime_os seam\n    {s}\n", .{
                v.line_number, v.prefix, v.line_text,
            });
        }
        std.debug.print(
            \\========================================================================
            \\
        , .{});
        return error.RawOsCallOutsideRuntimeOsSeam;
    }

    // Sanity: the scanner MUST have seen the known per-OS calls in the
    // `runtime_os` seam region. If this is zero, region tracking is broken
    // (e.g. a renamed marker), and a "PASS" would be vacuous — the seam
    // contains many raw calls today (console write/read, time, exit, entropy,
    // poll, termios, env, getcwd, AND, since Phase D, the crash primitives:
    // `imageSlide`'s `_dyld`/`dl_iterate_phdr`, `abortProcess`'s `_exit`, and
    // the `sigaction` install). The Domain-B crash handler is deliberately NOT
    // counted here: Phase D closed its allowlist, so it is scanned as general
    // body — that the general-body scan above found ZERO violations is itself
    // the proof the crash handler carries no raw per-OS call.
    try std.testing.expect(result.seam_hits > 0);
}

test "gate detects a planted raw call in the general body" {
    // Prove the gate actually fires: synthesize a tiny source with one raw
    // call in the general body (outside any region) and confirm it is
    // reported as a violation, AND a copy of that same call inside the seam
    // region is NOT reported.
    const allocator = std.testing.allocator;
    const planted =
        \\const std = @import("std");
        \\fn general() void {
        \\    _ = std.c.write(1, "x", 1);
        \\}
        \\// ZAP_RUNTIME_OS_SEAM_BEGIN
        \\fn seamed() void {
        \\    _ = std.c.write(1, "y", 1);
        \\}
        \\// ZAP_RUNTIME_OS_SEAM_END
    ;
    const result = try scan(allocator, planted);
    defer allocator.free(result.violations);

    try std.testing.expectEqual(@as(usize, 1), result.violations.len);
    try std.testing.expectEqual(@as(usize, 3), result.violations[0].line_number);
    try std.testing.expectEqualStrings("std.c.", result.violations[0].prefix);
    // The seam copy was counted as an allowlisted hit, not a violation.
    try std.testing.expectEqual(@as(usize, 1), result.seam_hits);
}

test "gate ignores raw-call mentions inside comments" {
    // A `std.posix.open` named only in a comment is documentation, not a
    // call, and must not trip the gate.
    const allocator = std.testing.allocator;
    const commented =
        \\fn f() void {
        \\    // historical: this used std.posix.open(.RDONLY) before the seam
        \\    return;
        \\}
    ;
    const result = try scan(allocator, commented);
    defer allocator.free(result.violations);
    try std.testing.expectEqual(@as(usize, 0), result.violations.len);
}

test "gate allowlists an enumerated irreducible comptime probe" {
    // The `std.posix.mode_t` comptime capability probe is permitted in the
    // general body via the irreducible allowlist.
    const allocator = std.testing.allocator;
    const probe =
        \\fn f() void {
        \\    const has_mode = builtin.os.tag != .windows and std.posix.mode_t != u0;
        \\    _ = has_mode;
        \\}
    ;
    const result = try scan(allocator, probe);
    defer allocator.free(result.violations);
    try std.testing.expectEqual(@as(usize, 0), result.violations.len);
    try std.testing.expectEqual(@as(usize, 1), result.irreducible_hits);
}

test "gate allowlists raw calls inside a top-level test block" {
    const allocator = std.testing.allocator;
    const with_test =
        \\test "uses libc directly for a stdin-redirect harness" {
        \\    const c = struct {
        \\        extern "c" fn pipe(fds: *[2]std.c.fd_t) c_int;
        \\    };
        \\    _ = c;
        \\    var fd: [2]std.c.fd_t = undefined;
        \\    _ = std.c.write(1, "x", 1);
        \\    _ = fd;
        \\}
        \\fn afterTest() void {
        \\    return;
        \\}
    ;
    const result = try scan(allocator, with_test);
    defer allocator.free(result.violations);
    try std.testing.expectEqual(@as(usize, 0), result.violations.len);
    try std.testing.expectEqual(@as(usize, 3), result.testblock_hits);
}

// ===========================================================================
// Concurrency-kernel tree scan (P4-R2 finding #7)
// ===========================================================================

/// One production kernel source (embedded at comptime — the gate has no
/// filesystem dependency). Pure test-harness files (`*_stress.zig`,
/// `panic_guards.zig`, `e7_*`/`e8_*`, `test_support.zig`) are deliberately
/// EXCLUDED — they never ship, so they are not part of the port surface.
const KernelFile = struct { name: []const u8, source: []const u8 };

const kernel_files = [_]KernelFile{
    .{ .name = "concurrency.zig", .source = @embedFile("runtime/concurrency/concurrency.zig") },
    .{ .name = "abi.zig", .source = @embedFile("runtime/concurrency/abi.zig") },
    .{ .name = "scheduler.zig", .source = @embedFile("runtime/concurrency/scheduler.zig") },
    .{ .name = "scheduler_pool.zig", .source = @embedFile("runtime/concurrency/scheduler_pool.zig") },
    .{ .name = "stack_pool.zig", .source = @embedFile("runtime/concurrency/stack_pool.zig") },
    .{ .name = "fiber_context.zig", .source = @embedFile("runtime/concurrency/fiber_context.zig") },
    .{ .name = "process.zig", .source = @embedFile("runtime/concurrency/process.zig") },
    .{ .name = "pid_table.zig", .source = @embedFile("runtime/concurrency/pid_table.zig") },
    .{ .name = "mailbox.zig", .source = @embedFile("runtime/concurrency/mailbox.zig") },
    .{ .name = "envelope_pool.zig", .source = @embedFile("runtime/concurrency/envelope_pool.zig") },
    .{ .name = "timing_wheel.zig", .source = @embedFile("runtime/concurrency/timing_wheel.zig") },
    .{ .name = "blocking_pool.zig", .source = @embedFile("runtime/concurrency/blocking_pool.zig") },
    .{ .name = "futex.zig", .source = @embedFile("runtime/concurrency/futex.zig") },
    .{ .name = "deterministic.zig", .source = @embedFile("runtime/concurrency/deterministic.zig") },
    .{ .name = "deterministic_mn.zig", .source = @embedFile("runtime/concurrency/deterministic_mn.zig") },
    .{ .name = "introspection.zig", .source = @embedFile("runtime/concurrency/introspection.zig") },
    .{ .name = "crash_report.zig", .source = @embedFile("runtime/concurrency/crash_report.zig") },
    .{ .name = "socket_io.zig", .source = @embedFile("runtime/concurrency/socket_io.zig") },
};

/// An enumerated, documented per-OS seam permitted in a kernel production body.
/// A flagged line in `file` is allowlisted iff it contains one of `needles`.
/// These are genuine OS PRIMITIVES — the kernel's own thin per-OS layer — not
/// portability leaks, so they are permitted here rather than moved.
const KernelSeam = struct {
    file: []const u8,
    needles: []const []const u8,
    /// Why this per-OS call is a legitimate primitive (documentation).
    reason: []const u8,
};

const kernel_seam_allowlist = [_]KernelSeam{
    .{
        .file = "futex.zig",
        .needles = &.{ "std.c.UL", "std.c.__ulock_wait", "std.c.__ulock_wake", "std.c._errno", "std.c.E", "std.os.linux" },
        .reason =
        \\The kernel's per-OS FUTEX primitive — Linux `futex(2)` and macOS
        \\`__ulock_wait`/`__ulock_wake`. This tiny file IS the futex seam
        \\(the kernel's `runtime_os`-equivalent for parking); every per-OS
        \\call here is its whole purpose.
        ,
    },
    .{
        .file = "stack_pool.zig",
        .needles = &.{
            "std.c.mprotect",
            "std.c.madvise",
            "std.c.MADV",
            "std.os.linux",
            // P0-14 guard VERIFICATION (`readMachRegionProtection`): the
            // Mach VM query that reads a mapping's protection back from
            // the kernel, plus the types and constants its call
            // signature requires.
            "std.c.mach_vm_region",
            "std.c.mach_task_self",
            "std.c.mach_vm_address_t",
            "std.c.mach_vm_size_t",
            "std.c.mach_msg_type_number_t",
            "std.c.mach_port_t",
            "std.c.vm_region_basic_info_64",
            "std.c.VM.REGION",
        },
        .reason =
        \\`stack_pool.zig` IS the kernel's fiber-stack memory seam, the same
        \\posture as `futex.zig` for parking. Three primitive families:
        \\
        \\  * Guard-page protection (`mprotect`) for lazy-commit fiber
        \\    stacks — the primitive that makes a stack overflow trap
        \\    instead of corrupting the neighbor.
        \\  * The P6-J4 hibernate stack shrink (`decommitRange`): Darwin
        \\    `madvise(MADV_FREE_REUSABLE)` and the raw Linux
        \\    `madvise(MADV_DONTNEED)` syscall, per-OS decommit primitives
        \\    by nature.
        \\  * P0-14 guard VERIFICATION (`readRegionProtection`): reading a
        \\    mapping's protection BACK from the kernel before a fresh
        \\    stack enters service. `mprotect` returning success says the
        \\    call was accepted, not that the region is unreadable now, and
        \\    on this pool the guard is a stack's ENTIRE isolation from the
        \\    neighbouring fiber's live stack — so admission asks the OS
        \\    for its own view and unmaps rather than hand out a
        \\    reservation whose guard cannot be shown PROT_NONE. This moved
        \\    from the test section INTO production for P0-14 and is why
        \\    the Mach needles are enumerated here.
        \\
        \\There is no portable surface for any of the three: reading a
        \\region's protection is `mach_vm_region` on Darwin and
        \\`/proc/self/maps` on Linux, with no `std` abstraction over them,
        \\and the alternative — probing by writing and catching the fault —
        \\needs a signal handler, is unsound under a debugger, and on
        \\back-to-back stacks would corrupt the neighbour in exactly the
        \\case the check exists to prevent. A platform with no supported
        \\query answers null and is permitted (see `verifyGuardProtection`),
        \\so the seam does not disable concurrency where it cannot verify.
        \\
        \\The needles enumerate exactly these primitives — a NEW, unrelated
        \\per-OS call here (`std.posix.fork`, `std.c.task_info`, …) matches
        \\no needle and fails the gate, so whole-file trust is NOT implied.
        ,
    },
    .{
        .file = "abi.zig",
        .needles = &.{"std.c.getenv"},
        .reason =
        \\Opt-in scheduler env knobs (`ZAP_SCHED_SEED`/`ZAP_SCHED_CORES`) read
        \\once at runtime init via libc `getenv`. A per-OS call, but a benign
        \\one: on a target that does not link libc it is a loud link error,
        \\never silent misbehavior. Documented in `concurrency.zig`.
        ,
    },
    .{
        .file = "scheduler.zig",
        .needles = &.{"std.os.linux"},
        .reason =
        \\The Linux arm of `monotonicNowNanoseconds` (raw `clock_gettime`
        \\syscall, no libc) — the monotonic clock the park-timeout math needs.
        \\macOS uses its own `os_sync`-aligned clock; both are per-OS primitives
        \\by nature, the same posture as the futex layer.
        ,
    },
    .{
        .file = "socket_io.zig",
        .needles = &.{
            // The posix socket syscalls (the seam's whole purpose): the
            // non-blocking connect + poll-quantum recv/send + half-close +
            // endpoint resolution + the pre-bind listener (socket/bind/listen)
            // + the curated-portable socket options (setsockopt/getsockopt).
            "std.posix.system.socket",
            "std.posix.system.close",
            "std.posix.system.fcntl",
            "std.posix.system.connect",
            "std.posix.system.bind",
            "std.posix.system.listen",
            "std.posix.system.send",
            "std.posix.system.recv",
            "std.posix.system.setsockopt",
            "std.posix.system.getsockopt",
            "std.posix.system.getsockname",
            "std.posix.system.getpeername",
            // Phase S2 datagram (UDP) + Unix-domain: the datagram send/receive
            // (`sendto`/`recvmsg` — recvmsg for the portable MSG_TRUNC
            // truncation detection) and the raw family-agnostic `accept(2)` the
            // Unix-domain listener needs (the fork's `netAccept`/`net.IpAddress`
            // cannot represent an AF_UNIX peer). The `msghdr`/`iovec` types the
            // recvmsg call references.
            "std.posix.system.sendto",
            "std.posix.system.recvmsg",
            "std.posix.system.accept",
            "std.posix.msghdr",
            "std.posix.iovec",
            "std.posix.poll",
            "std.posix.errno",
            // The posix socket constant/type namespaces the syscalls above
            // reference (address families, socket types, fcntl/poll/socket-
            // option flags, and the sockaddr/pollfd/errno-enum/linger types).
            "std.posix.AF",
            "std.posix.SOCK",
            "std.posix.IPPROTO",
            "std.posix.TCP",
            "std.posix.O",
            "std.posix.F.",
            "std.posix.MSG",
            "std.posix.POLL",
            "std.posix.SOL",
            "std.posix.SO.",
            "std.posix.sockaddr",
            "std.posix.socklen_t",
            "std.posix.fd_t",
            "std.posix.pollfd",
            "std.posix.linger",
            "std.posix.E",
            // The per-OS monotonic clock (`monotonicMillis`) the poll-quantum
            // deadline math reads — posix `clock_gettime` + the wasi arm.
            "std.c.timespec",
            "std.c.clock_gettime",
            "std.c.CLOCK",
            "std.os.wasi",
            // Phase S4 TLS: the OS CSPRNG for the mandatory 240-byte handshake
            // entropy (`secureRandomBytes`) — Linux `getrandom(2)` (no libc
            // dependency), macOS/BSD `arc4random_buf` (the kernel CSPRNG). A
            // weak/predictable source is a critical TLS flaw, and there is no
            // portable `std` surface (`std.crypto.random` is not reachable from
            // the embedded runtime), so the seam sources it per-OS.
            "std.os.linux.getrandom",
            "std.c.arc4random_buf",
        },
        .reason =
        \\`socket_io.zig` IS the socket syscall seam (Decision C) — the ONE
        \\place the socket layer performs I/O — so per-OS socket calls are its
        \\whole purpose, exactly like `futex.zig` is the parking seam. The
        \\fork's portable `std.Io.net` cannot express the poll-quantum timeout
        \\(`ConnectOptions.timeout` is a TODO-panic), so the posix path issues
        \\the raw `socket`/`fcntl`/`connect`/`poll`/`send`/`recv`/`getsockopt`/
        \\`getsockname`/`getpeername` syscalls directly, bounded by a
        \\`clock_gettime` monotonic deadline. The recv is a raw non-blocking
        \\`recv(2)` (not the fork's blocking `netRead`, which treats `EAGAIN` as
        \\a programmer-bug panic): on the always-non-blocking fd a spurious
        \\readable wake / competing reader can return `EAGAIN`, which must
        \\re-poll — so recv issues the syscall directly, exactly like send. The
        \\poll-less Windows/wasi arms
        \\keep the blocking portable path with the timeout a documented no-op.
        \\The pre-bind listener (`socket`/`bind`/`listen` + `SO_REUSEADDR`/
        \\`SO_REUSEPORT` before bind) and the curated-portable socket options
        \\(`setsockopt`/`getsockopt` over TCP_NODELAY, SO_KEEPALIVE, SO_RCVBUF/
        \\SNDBUF, SO_REUSE*, IPV6_V6ONLY, SO_LINGER) are the same seam surface.
        \\The Phase S2 datagram/Unix-domain ops add the same-kind primitives:
        \\`sendto` (one atomic datagram), `recvmsg` (datagram receive with the
        \\portable MSG_TRUNC truncation flag + the `msghdr`/`iovec` types), and a
        \\raw `accept(2)` for the Unix-domain listener whose AF_UNIX peer the
        \\fork's `netAccept` cannot represent.
        \\The Phase S4 TLS client sources the mandatory handshake entropy from
        \\the OS CSPRNG (`getrandom(2)` on Linux, `arc4random_buf` on macOS/BSD)
        \\— there is no portable `std.crypto.random` in the embedded runtime and
        \\weak entropy is a critical TLS flaw, so the seam sources it per-OS and
        \\fails closed where no secure source exists.
        \\The needles enumerate exactly those primitives — a NEW, unrelated
        \\per-OS call here (e.g. `std.posix.fork`, `std.os.linux.*`) matches no
        \\needle and fails the gate, so whole-file trust is NOT implied.
        ,
    },
};

/// Whether `code` (a comment-stripped kernel line with a banned prefix) is an
/// allowlisted seam for `file_name`.
fn kernelSeamAllows(file_name: []const u8, code: []const u8) bool {
    for (kernel_seam_allowlist) |seam| {
        if (!std.mem.eql(u8, seam.file, file_name)) continue;
        for (seam.needles) |needle| {
            if (std.mem.indexOf(u8, code, needle) != null) return true;
        }
    }
    return false;
}

const KernelScanResult = struct {
    violations: []Violation,
    /// Allowlisted seam hits seen — proves the scan reached the seam lines
    /// (a "PASS" with zero seam hits would be vacuous).
    seam_hits: usize,
};

/// Scan ONE kernel file's PRODUCTION body. Skips everything from the
/// `const testing = std.testing;` boundary (or the first top-level `test`
/// block) to EOF — a file's test section and its helpers are not shipped, so
/// they are not part of the port surface. Caller owns `violations`.
fn scanKernelFile(allocator: std.mem.Allocator, file: KernelFile) !KernelScanResult {
    var violations: std.ArrayList(Violation) = .empty;
    errdefer violations.deinit(allocator);
    var seam_hits: usize = 0;

    var line_number: usize = 0;
    var it = std.mem.splitScalar(u8, file.source, '\n');
    while (it.next()) |raw_line| {
        line_number += 1;
        const trimmed = std.mem.trimStart(u8, raw_line, " \t");
        // Test-section boundary: production code precedes it; stop scanning.
        if (std.mem.startsWith(u8, trimmed, "const testing = std.testing;")) break;
        if (std.mem.startsWith(u8, raw_line, "test ") or
            std.mem.startsWith(u8, raw_line, "test\"") or
            std.mem.startsWith(u8, raw_line, "test{"))
        {
            break;
        }

        const code = codePortion(raw_line);
        const matched = bannedPrefixIn(code) orelse continue;
        if (kernelSeamAllows(file.name, code)) {
            seam_hits += 1;
            continue;
        }
        try violations.append(allocator, .{
            .line_number = line_number,
            .prefix = matched,
            .line_text = std.mem.trim(u8, raw_line, " \t\r"),
        });
    }

    return .{ .violations = try violations.toOwnedSlice(allocator), .seam_hits = seam_hits };
}

test "concurrency kernel has no raw std.c/std.posix/std.os calls outside the enumerated production seams" {
    const allocator = std.testing.allocator;

    var total_violations: usize = 0;
    var futex_seam_hits: usize = 0;
    var stack_pool_seam_hits: usize = 0;
    var abi_seam_hits: usize = 0;
    var scheduler_seam_hits: usize = 0;
    var socket_io_seam_hits: usize = 0;

    for (kernel_files) |file| {
        const result = try scanKernelFile(allocator, file);
        defer allocator.free(result.violations);

        if (result.violations.len != 0) {
            std.debug.print(
                \\
                \\========================================================================
                \\concurrency-kernel OS-portability gate FAILED: {d} raw per-OS call(s)
                \\found in src/runtime/concurrency/{s} OUTSIDE the enumerated seams.
                \\
                \\The kernel ships into every Zap user binary, so a raw `std.c.` /
                \\`std.posix.` / `std.os.` call here is a per-OS assumption. If it is a
                \\genuine OS primitive, add it to `kernel_seam_allowlist` in
                \\src/runtime_os_portability_gate.zig WITH a documented reason; otherwise
                \\route it through an existing primitive (futex/clock/stack) instead.
                \\------------------------------------------------------------------------
                \\
            , .{ result.violations.len, file.name });
            for (result.violations) |v| {
                std.debug.print("  src/runtime/concurrency/{s}:{d}: raw `{s}`\n    {s}\n", .{
                    file.name, v.line_number, v.prefix, v.line_text,
                });
            }
            total_violations += result.violations.len;
        }

        if (std.mem.eql(u8, file.name, "futex.zig")) futex_seam_hits = result.seam_hits;
        if (std.mem.eql(u8, file.name, "stack_pool.zig")) stack_pool_seam_hits = result.seam_hits;
        if (std.mem.eql(u8, file.name, "abi.zig")) abi_seam_hits = result.seam_hits;
        if (std.mem.eql(u8, file.name, "scheduler.zig")) scheduler_seam_hits = result.seam_hits;
        if (std.mem.eql(u8, file.name, "socket_io.zig")) socket_io_seam_hits = result.seam_hits;
    }

    try std.testing.expectEqual(@as(usize, 0), total_violations);

    // Sanity: the scan reached the known seams in each file — a vacuous pass
    // (renamed marker / broken embed / test-boundary swallowing production) is
    // caught here, not silently accepted.
    try std.testing.expect(futex_seam_hits > 0);
    try std.testing.expect(stack_pool_seam_hits > 0);
    try std.testing.expect(abi_seam_hits > 0);
    try std.testing.expect(scheduler_seam_hits > 0);
    // `socket_io.zig` is the socket syscall seam: it must show MANY per-OS
    // hits (its whole body is socket/poll/clock primitives). A zero here means
    // the embed or the allowlist silently stopped matching.
    try std.testing.expect(socket_io_seam_hits > 0);
}

test "kernel gate fires on a planted raw call and allowlists an enumerated seam + the test section" {
    const allocator = std.testing.allocator;

    // A rogue `std.c.write` in the production body of a non-seam file is a
    // violation; the same call inside a seam file's allowlisted needle is not;
    // and anything from the `const testing` boundary onward is excluded.
    const planted_nonseam = KernelFile{ .name = "mailbox.zig", .source =
        \\fn hotPath() void {
        \\    _ = std.c.write(1, "x", 1);
        \\}
        \\const testing = std.testing;
        \\fn testHelper() void {
        \\    _ = std.c.clock_gettime(.MONOTONIC, undefined);
        \\}
    };
    const nonseam = try scanKernelFile(allocator, planted_nonseam);
    defer allocator.free(nonseam.violations);
    try std.testing.expectEqual(@as(usize, 1), nonseam.violations.len);
    try std.testing.expectEqual(@as(usize, 2), nonseam.violations[0].line_number);
    try std.testing.expectEqual(@as(usize, 0), nonseam.seam_hits); // clock call was past the boundary

    // The SAME rogue call inside `futex.zig` is NOT allowlisted (only the
    // enumerated futex needles are), proving whole-file trust is not implied.
    const planted_seamfile = KernelFile{ .name = "futex.zig", .source =
        \\fn wait() void {
        \\    _ = std.c.__ulock_wait(0, undefined, 0, 0);
        \\    _ = std.c.write(1, "x", 1);
        \\}
    };
    const seamfile = try scanKernelFile(allocator, planted_seamfile);
    defer allocator.free(seamfile.violations);
    try std.testing.expectEqual(@as(usize, 1), seamfile.violations.len); // the write, not the ulock
    try std.testing.expectEqual(@as(usize, 3), seamfile.violations[0].line_number);
    try std.testing.expectEqual(@as(usize, 1), seamfile.seam_hits); // the __ulock_wait
}
