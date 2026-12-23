//! Test runner for suites whose tests mostly wait for processes they start.
//!
//! Zig's own runner runs a suite one test after another. With this one a caller
//! can also give every test a process of its own and run several at once:
//!
//!   (no argument)  runs every test; exits with 1 if one failed
//!   --list         prints the names of the tests, one per line
//!   <number>       runs the test on that line of the list; exits with 0 if it
//!                  passed, 77 if it was skipped and 1 if it failed
//!
//! It keeps the rules of Zig's own runner: each test gets a fresh testing
//! allocator and Io, and a failure, a leak or a logged error fails the run.
//! Every failed test also gets a line of its own, `failed: <name> (<reason>)`,
//! because the test's output can separate its name from its result.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const std_options: std.Options = .{ .logFn = log };

var logged_errors: usize = 0;

const Outcome = enum { passed, skipped, failed };

const skipped_exit_status = 77;
const usage_exit_status = 2;

pub fn main(init: std.process.Init.Minimal) void {
    var arguments = init.args.iterate();
    _ = arguments.skip();
    const selection = arguments.next() orelse return runEveryTest(init);
    if (std.mem.eql(u8, selection, "--list")) {
        listTests() catch |list_error| std.process.fatal("cannot print the list: {t}", .{list_error});
        return;
    }

    const test_number = std.fmt.parseUnsigned(usize, selection, 10) catch 0;
    if (test_number == 0 or test_number > builtin.test_functions.len) {
        std.debug.print("'{s}' is neither --list nor a number from 1 to {d}\n", .{ selection, builtin.test_functions.len });
        std.process.exit(usage_exit_status);
    }
    std.process.exit(switch (runTest(init, builtin.test_functions[test_number - 1])) {
        .passed => 0,
        .skipped => skipped_exit_status,
        .failed => 1,
    });
}

fn listTests() !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(std.Io.Threaded.global_single_threaded.io(), &buffer);
    for (builtin.test_functions) |test_function| try stdout.interface.print("{s}\n", .{test_function.name});
    try stdout.interface.flush();
}

fn runEveryTest(init: std.process.Init.Minimal) void {
    var counts: std.EnumArray(Outcome, usize) = .initFill(0);
    for (builtin.test_functions) |test_function| counts.getPtr(runTest(init, test_function)).* += 1;

    const failed = counts.get(.failed);
    std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ counts.get(.passed), counts.get(.skipped), failed });
    if (failed != 0) std.process.exit(1);
}

fn runTest(init: std.process.Init.Minimal, test_function: std.builtin.TestFn) Outcome {
    testing.allocator_instance = .{};
    testing.io_instance = .init(testing.allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    testing.log_level = .warn;
    testing.environ = init.environ;
    const errors_before = logged_errors;

    // Named before it runs, so a crash still says which test it was in.
    std.debug.print("{s}...", .{test_function.name});
    const result = test_function.func();
    testing.io_instance.deinit();
    const leaked = testing.allocator_instance.deinit() == .leak;

    if (result) |_| {
        if (leaked or logged_errors != errors_before) {
            std.debug.print("FAIL\nfailed: {s} ({s})\n", .{ test_function.name, if (leaked) "leaked memory" else "logged an error" });
            return .failed;
        }
        std.debug.print("OK\n", .{});
        return .passed;
    } else |test_error| {
        if (test_error == error.SkipZigTest) {
            std.debug.print("SKIP\n", .{});
            return .skipped;
        }
        std.debug.print("FAIL\nfailed: {s} ({t})\n", .{ test_function.name, test_error });
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        return .failed;
    }
}

fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    arguments: anytype,
) void {
    if (@intFromEnum(message_level) <= @intFromEnum(std.log.Level.err)) logged_errors += 1;
    if (@intFromEnum(message_level) <= @intFromEnum(testing.log_level)) {
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(message_level) ++ "): " ++ format ++ "\n", arguments);
    }
}
