//! Contract tests for the strict binary-pattern UTF-8 decoder.
//!
//! Imported by module name so these tests exercise the same module identity
//! used by runtime and CTFE lowering rather than compiling a relative duplicate.

const std = @import("std");
const binary_utf8 = @import("zap_binary_utf8");

const Expected = struct {
    bytes: []const u8,
    valid: bool,
    byte_len: i64,
    codepoint: u64,
};

test "binary UTF-8 decoder accepts exactly canonical Unicode scalar encodings" {
    const cases = [_]Expected{
        .{ .bytes = "\x00", .valid = true, .byte_len = 1, .codepoint = 0x000000 },
        .{ .bytes = "\x7F", .valid = true, .byte_len = 1, .codepoint = 0x00007F },
        .{ .bytes = "\xC2\x80", .valid = true, .byte_len = 2, .codepoint = 0x000080 },
        .{ .bytes = "\xDF\xBF", .valid = true, .byte_len = 2, .codepoint = 0x0007FF },
        .{ .bytes = "\xE0\xA0\x80", .valid = true, .byte_len = 3, .codepoint = 0x000800 },
        .{ .bytes = "\xED\x9F\xBF", .valid = true, .byte_len = 3, .codepoint = 0x00D7FF },
        .{ .bytes = "\xEE\x80\x80", .valid = true, .byte_len = 3, .codepoint = 0x00E000 },
        .{ .bytes = "\xEF\xBF\xBD", .valid = true, .byte_len = 3, .codepoint = 0x00FFFD },
        .{ .bytes = "\xF0\x90\x80\x80", .valid = true, .byte_len = 4, .codepoint = 0x010000 },
        .{ .bytes = "\xF4\x8F\xBF\xBF", .valid = true, .byte_len = 4, .codepoint = 0x10FFFF },
        .{ .bytes = "\xC2\x80\xFF", .valid = true, .byte_len = 2, .codepoint = 0x000080 },
    };

    for (cases) |case| try expectResult(case);
}

test "binary UTF-8 decoder rejects every invalid starter class with exact nominal width" {
    const cases = [_]Expected{
        .{ .bytes = "", .valid = false, .byte_len = 1, .codepoint = 0xFFFD },
        .{ .bytes = "\x80", .valid = false, .byte_len = 1, .codepoint = 0xFFFD },
        .{ .bytes = "\xBF", .valid = false, .byte_len = 1, .codepoint = 0xFFFD },
        .{ .bytes = "\xC0\xAF", .valid = false, .byte_len = 2, .codepoint = 0xFFFD },
        .{ .bytes = "\xC1\xBF", .valid = false, .byte_len = 2, .codepoint = 0xFFFD },
        .{ .bytes = "\xF5\x80\x80\x80", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF7\xBF\xBF\xBF", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF8", .valid = false, .byte_len = 1, .codepoint = 0xFFFD },
        .{ .bytes = "\xFD", .valid = false, .byte_len = 1, .codepoint = 0xFFFD },
        .{ .bytes = "\xFE", .valid = false, .byte_len = 1, .codepoint = 0xFFFD },
        .{ .bytes = "\xFF", .valid = false, .byte_len = 1, .codepoint = 0xFFFD },
    };

    for (cases) |case| try expectResult(case);
}

test "binary UTF-8 decoder rejects malformed and truncated recognized sequences" {
    const cases = [_]Expected{
        .{ .bytes = "\xC2", .valid = false, .byte_len = 2, .codepoint = 0xFFFD },
        .{ .bytes = "\xC2A", .valid = false, .byte_len = 2, .codepoint = 0xFFFD },
        .{ .bytes = "\xE0", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xE0\xA0", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xE0\x80\xAF", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xE2\x82", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xE2\x28\xA1", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xE2\x82\x28", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xED\xA0\x80", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xED\xBF\xBF", .valid = false, .byte_len = 3, .codepoint = 0xFFFD },
        .{ .bytes = "\xF0", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF0\x90", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF0\x90\x80", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF0\x80\x80\xAF", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF0\x90\x28\xBC", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF0\x90\x80\x28", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
        .{ .bytes = "\xF4\x90\x80\x80", .valid = false, .byte_len = 4, .codepoint = 0xFFFD },
    };

    for (cases) |case| try expectResult(case);
}

test "binary UTF-8 decoder never reads a continuation beyond the logical frame" {
    const backing = [_]u8{ 0xE2, 0x82, 0xAC };
    try expectResult(.{
        .bytes = backing[0..2],
        .valid = false,
        .byte_len = 3,
        .codepoint = 0xFFFD,
    });
}

fn expectResult(expected: Expected) !void {
    const actual = binary_utf8.decode(expected.bytes);
    try std.testing.expectEqual(expected.valid, actual.valid);
    try std.testing.expectEqual(expected.byte_len, actual.byte_len);
    try std.testing.expectEqual(expected.codepoint, actual.codepoint);
}
