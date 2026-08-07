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
/// running compiler's path; a direct `zig test` of this file falls back
/// to the fork's installed binary.
fn resolveZigExecutable(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("ZAP_GATE_ZIG_EXE")) |raw| {
        return allocator.dupe(u8, std.mem.span(raw));
    }
    return std.process.executablePathAlloc(std.Options.debug_io, allocator);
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

/// Decode an AArch64 SP decrement from an objdump line, if it is one.
/// Handles both `sub sp, sp, #0x18, lsl #12` (immediate, optionally
/// page-shifted) and `sub sp, sp, x9` (register — a dynamic frame).
fn decodeSpStep(line: []const u8) ?SpStep {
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

/// True when a line touches a page through SP with the zero register —
/// the probe instruction whose whole purpose is to fault on a guard.
/// LLVM's `inline-asm` lowering emits the store form; the self-hosted
/// aarch64 backend emits the load form.
fn isProbeTouch(line: []const u8) bool {
    return std.mem.indexOf(u8, line, "str\txzr, [sp") != null or
        std.mem.indexOf(u8, line, "ldr\txzr, [sp") != null;
}

/// Walk every function in `listing` and collect violations: any single
/// SP step of at least the stride, and any runtime-sized SP move in a
/// function that contains no probe touch.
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

    var line_iter = std.mem.splitScalar(u8, listing, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        // Function labels are un-indented, tab-free, and end in ':'.
        const is_label = line.len != 0 and line[line.len - 1] == ':' and
            std.mem.indexOfScalar(u8, line, '\t') == null;
        if (is_label) {
            if (pending_dynamic) |step| {
                if (!function_has_probe_touch) {
                    try violations.append(allocator, .{ .symbol = current_symbol, .step = step });
                }
            }
            current_symbol = line[0 .. line.len - 1];
            function_has_probe_touch = false;
            pending_dynamic = null;
            continue;
        }

        if (isProbeTouch(line)) function_has_probe_touch = true;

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

    if (pending_dynamic) |step| {
        if (!function_has_probe_touch) {
            try violations.append(allocator, .{ .symbol = current_symbol, .step = step });
        }
    }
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

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const object_path = try buildKernelObject(allocator, &tmp);
    defer allocator.free(object_path);

    const listing = try disassemble(allocator, object_path);
    defer allocator.free(listing);

    var violations = try findGuardViolations(allocator, listing);
    defer violations.deinit(allocator);

    if (violations.items.len == 0) return;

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
