//! The stack probing gate (P0-14).
//!
//! A fiber's stack ends in one guard page, and the stack of another fiber may
//! begin right below it. The guard is all that keeps the two apart, and it does
//! so only while no function moves the stack pointer past it without touching
//! it. A function with a large frame therefore needs probes, which touch the
//! stack page by page. The source and the compiler's flags would not show a
//! compiler that drops them, so this gate reads the code that comes out.
//!
//! It reads the concurrency kernel: src/runtime/concurrency and what that uses of
//! Zig's standard library, in ReleaseFast. build.zig compiles it for each system
//! the way `zap` does and has the compiler print the assembly. Every function in
//! it is covered, in every section. `p014_stack_depth.zig` has the analysis.
//!
//! It does not read the other code that runs on the stacks of fibers. What `zap`
//! generates from a program, the runtime (src/runtime.zig) and the memory
//! managers are compiled with probes too, but nothing here looks for them.
//! compiler_rt and musl are compiled without probes, and the libraries of the
//! system as their makers chose.

const std = @import("std");
const stack_depth = @import("p014_stack_depth.zig");

/// Analyzes an assembly, with a message if it cannot be read.
fn analyze(name: []const u8, assembly: []const u8) !stack_depth.Report {
    var last_line: []const u8 = "";
    return stack_depth.analyze(std.testing.allocator, assembly, &last_line) catch |failure| {
        std.debug.print("{s}: {t}, at the line \"{s}\"\n", .{ name, failure, last_line });
        return failure;
    };
}

fn expectSafeKernel(comptime name: []const u8) !void {
    const assembly = @embedFile(name);
    var report = try analyze(name, assembly);
    defer report.deinit(std.testing.allocator);
    if (report.findings.items.len != 0) {
        std.debug.print(
            "\n{s}: the guard of a fiber's stack does not hold in {d} places.\n" ++
                "The stack pointer has to stay within {d} bytes of the stack that is touched.\n",
            .{ name, report.findings.items.len, stack_depth.guard_length },
        );
        const shown = report.findings.items[0..@min(20, report.findings.items.len)];
        for (shown) |finding| std.debug.print("  {f}\n", .{finding});
        if (shown.len < report.findings.items.len) std.debug.print("  and {d} more\n", .{report.findings.items.len - shown.len});
        return error.GuardDoesNotHold;
    }
    // It is the kernel: it switches between fibers and has frames that need
    // probes, which go down one page at a time.
    try std.testing.expect(report.moves.get(.other_stack) != 0);
    try std.testing.expect(std.mem.find(u8, assembly, "\tsub\tsp, sp, #1, lsl #12") != null);
}

test "the guard holds in the kernel for Linux" {
    try expectSafeKernel("kernel-linux");
}

test "the guard holds in the kernel for Linux on a processor with SVE" {
    try expectSafeKernel("kernel-linux-sve");
}

test "the guard holds in the kernel for macOS" {
    try expectSafeKernel("kernel-macos");
}

const ExpectedProblem = struct { []const u8, stack_depth.Problem };

/// Expects one problem in each of these functions, and none in the others.
fn expectProblems(comptime name: []const u8, expected: []const ExpectedProblem) !void {
    var report = try analyze(name, @embedFile(name));
    defer report.deinit(std.testing.allocator);
    errdefer {
        std.debug.print("\n{s}:\n", .{name});
        for (report.findings.items) |finding| std.debug.print("  {f}\n", .{finding});
    }
    try std.testing.expectEqual(expected.len, report.findings.items.len);
    for (expected) |entry| {
        const function, const problem = entry;
        for (report.findings.items) |finding| {
            if (std.mem.endsWith(u8, finding.function, function)) break try std.testing.expectEqual(problem, finding.problem);
        } else return error.ProblemNotFound;
    }
}

test "functions with probes are accepted" {
    inline for (.{ "linux", "macos" }) |system| {
        try expectProblems("frames-" ++ system, &.{});
        try expectProblems("jump-tables-" ++ system, &.{});
    }
}

test "the same functions without probes are found" {
    inline for (.{ "linux", "macos" }) |system| {
        try expectProblems("frames-without-probes-" ++ system, &.{
            .{ "p014FrameSmallDeep", .{ .beyond_guard = 96 * 1024 } },
            .{ "p014FrameVeryDeep", .{ .beyond_guard = 1024 * 1024 } },
        });
        try expectProblems("jump-tables-without-probes-" ++ system, &.{
            .{ "p014SwitchesAroundFrame", .{ .too_deep_at_call = 2000 } },
            .{ "p014LabeledSwitchBeforeFrame", .{ .too_deep_at_call = 1504 } },
            .{ "p014LabeledSwitchInFrame", .{ .too_deep_at_call = 3008 } },
            .{ "p014FrameInOwnSection", .{ .beyond_guard = 64 * 1024 } },
        });
    }
}

test "the fixture has a jump by a table in front of each frame and behind it" {
    inline for (.{ "jump-tables-linux", "jump-tables-macos" }) |name| {
        for ([_]struct { []const u8, bool, bool }{
            .{ "p014SwitchesAroundFrame:", true, true },
            .{ "p014LabeledSwitchBeforeFrame:", true, false },
            .{ "p014LabeledSwitchInFrame:", false, true },
        }) |shape| {
            const function, const jumps_in_front, const jumps_behind = shape;
            const function_and_rest = std.mem.cut(u8, @embedFile(name), function) orelse return error.FunctionNotFound;
            const code = std.mem.cut(u8, function_and_rest[1], "\t.cfi_endproc").?[0];
            const in_front, const behind = std.mem.cut(u8, code, "\tsub\tsp, sp, ").?;
            try std.testing.expectEqual(jumps_in_front, std.mem.find(u8, in_front, "\tbr\t") != null);
            try std.testing.expectEqual(jumps_behind, std.mem.find(u8, behind, "\tbr\t") != null);
        }
    }
}
