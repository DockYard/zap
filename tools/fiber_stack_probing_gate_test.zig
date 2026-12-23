//! The stack probing gate (P0-14).
//!
//! A fiber's stack ends in one guard page, and the stack of another fiber may
//! begin right below it. The guard is all that keeps the two apart, and it does
//! so only while no function moves the stack pointer past it without touching
//! it. Therefore all code that runs on fiber stacks is compiled with probes, and
//! this gate looks for them where it counts, in the machine code: a look at the
//! source or at the compiler's flags would miss a compiler that drops them.
//!
//! build.zig compiles the concurrency kernel for each system the way `zap` does
//! and disassembles it. `p014_stack_depth.zig` has the analysis.

const std = @import("std");
const stack_depth = @import("p014_stack_depth.zig");

test {
    _ = @import("p014_x86_stack_pointer.zig");
}

/// Analyzes a listing, with a message if it cannot be read.
fn analyze(name: []const u8, listing: []const u8) !stack_depth.Report {
    var last_line: []const u8 = "";
    return stack_depth.analyze(std.testing.allocator, listing, &last_line) catch |failure| {
        std.debug.print("{s}: {t}, after the line \"{s}\"\n", .{ name, failure, last_line });
        return failure;
    };
}

fn expectSafeKernel(name: []const u8, listing: []const u8) !void {
    var report = try analyze(name, listing);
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
    try std.testing.expect(std.mem.find(u8, listing, "\tsub\tsp, sp, #0x1, lsl #12") != null);
}

test "the guard holds in the kernel for Linux" {
    try expectSafeKernel("kernel-linux", @embedFile("kernel-linux"));
}

test "the guard holds in the kernel for Linux on a processor with SVE" {
    try expectSafeKernel("kernel-linux-sve", @embedFile("kernel-linux-sve"));
}

test "the guard holds in the kernel for macOS" {
    try expectSafeKernel("kernel-macos", @embedFile("kernel-macos"));
}

test "a function that skips the guard is found" {
    // The functions of `p014_frame_fixture.zig`, of which two have a frame of
    // more than a page.
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "frames-linux", @embedFile("frames-linux") },
        .{ "frames-macos", @embedFile("frames-macos") },
    }) |probed| {
        var report = try analyze(probed[0], probed[1]);
        defer report.deinit(gpa);
        try std.testing.expectEqual(0, report.findings.items.len);
    }
    for ([_][2][]const u8{
        .{ "frames-without-probes-linux", @embedFile("frames-without-probes-linux") },
        .{ "frames-without-probes-macos", @embedFile("frames-without-probes-macos") },
    }) |unprobed| {
        var report = try analyze(unprobed[0], unprobed[1]);
        defer report.deinit(gpa);
        errdefer for (report.findings.items) |finding| std.debug.print("{s}: {f}\n", .{ unprobed[0], finding });
        try std.testing.expectEqual(2, report.findings.items.len);
        for (report.findings.items) |finding| {
            const frame_length: i64 = if (std.mem.endsWith(u8, finding.function, "p014FrameVeryDeep"))
                1024 * 1024
            else if (std.mem.endsWith(u8, finding.function, "p014FrameSmallDeep"))
                96 * 1024
            else
                return error.AnotherFunctionFound;
            try std.testing.expectEqual(stack_depth.Problem{ .beyond_guard = frame_length }, finding.problem);
        }
    }
}
