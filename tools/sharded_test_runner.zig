//! Test runner for suites whose tests mostly wait for processes they start.
//!
//! `ZAP_TEST_SHARD=<index>/<count>` runs every `count`th test, beginning with
//! test `index`, so one process per shard covers the suite in parallel. Every
//! test belongs to exactly one shard. Without the variable, every test runs.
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

const Shard = struct {
    index: usize,
    count: usize,

    const whole: Shard = .{ .index = 0, .count = 1 };

    fn parse(text: []const u8) error{InvalidShard}!Shard {
        const separator = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidShard;
        const shard: Shard = .{
            .index = std.fmt.parseUnsigned(usize, text[0..separator], 10) catch return error.InvalidShard,
            .count = std.fmt.parseUnsigned(usize, text[separator + 1 ..], 10) catch return error.InvalidShard,
        };
        if (shard.index >= shard.count) return error.InvalidShard;
        return shard;
    }

    fn contains(shard: Shard, test_index: usize) bool {
        return test_index % shard.count == shard.index;
    }
};

pub fn main(init: std.process.Init.Minimal) void {
    const shard: Shard = if (std.c.getenv("ZAP_TEST_SHARD")) |text|
        Shard.parse(std.mem.span(text)) catch std.process.fatal("ZAP_TEST_SHARD must be <index>/<count> with index < count", .{})
    else
        .whole;

    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    for (builtin.test_functions, 0..) |test_function, test_index| {
        if (!shard.contains(test_index)) continue;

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
        const outcome = test_function.func();
        testing.io_instance.deinit();
        const leaked = testing.allocator_instance.deinit() == .leak;

        if (outcome) |_| {
            if (leaked or logged_errors != errors_before) {
                failed += 1;
                std.debug.print("FAIL\nfailed: {s} ({s})\n", .{ test_function.name, if (leaked) "leaked memory" else "logged an error" });
            } else {
                passed += 1;
                std.debug.print("OK\n", .{});
            }
        } else |test_error| switch (test_error) {
            error.SkipZigTest => {
                skipped += 1;
                std.debug.print("SKIP\n", .{});
            },
            else => {
                failed += 1;
                std.debug.print("FAIL\nfailed: {s} ({t})\n", .{ test_function.name, test_error });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            },
        }
    }

    std.debug.print("{d} passed; {d} skipped; {d} failed.\n", .{ passed, skipped, failed });
    if (failed != 0) std.process.exit(1);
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
