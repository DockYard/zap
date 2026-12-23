//! Functions with jump tables and one in a section of its own, for the stack
//! probing gate. build.zig compiles them with probes, when the gate has to accept
//! them all, and without probes, when it has to find each of them.

const builtin = @import("builtin");

extern fn p014Consume(pointer: [*]u8, length: usize) void;

/// Another operation for each case, so that a `switch` over them needs a table.
inline fn distinct(comptime case: u5, value: u32) u32 {
    return switch (case % 8) {
        0 => value +% (case + 3),
        1 => value *% (case + 4),
        2 => value ^ (case + 7),
        3 => value >> case,
        4 => value << case,
        5 => ~value -% case,
        6 => value & (0xff << case),
        7 => (value | case) *% value,
        else => unreachable,
    };
}

/// A `switch` in front of the frame, and another one behind it.
pub export fn p014SwitchesAroundFrame(first: u32, second: u32, value: u32) u32 {
    switch (first) {
        inline 0...14 => |case| return distinct(case, value),
        15 => {
            var buffer: [2000]u8 = undefined;
            p014Consume(&buffer, buffer.len);
            const result = switch (second) {
                inline 0...15 => |case| distinct(case, buffer[0]),
                else => second,
            };
            p014Consume(&buffer, result);
            return buffer[0];
        },
        else => return value,
    }
}

/// A labeled `switch` in front of the frame.
pub export fn p014LabeledSwitchBeforeFrame(first: u32, second: u32, value: u32) u32 {
    const result = state: switch (first) {
        inline 0...13 => |case| distinct(case, value),
        14 => continue :state second,
        else => 0,
    };
    if (result < 1000) return result;
    var buffer: [1500]u8 = undefined;
    p014Consume(&buffer, result);
    return buffer[0];
}

/// A labeled `switch` without a frame, of which one case panics.
pub export fn p014LabeledSwitchWithPanic(first: u32, input: [*]const u8) u32 {
    var value: u32 = 1;
    state: switch (first) {
        inline 0...12 => |case| {
            value = distinct(case, value);
            continue :state input[value & 1023];
        },
        13 => p014Fail(),
        14 => {
            value += 1;
            continue :state input[0];
        },
        else => return value,
    }
}

noinline fn p014Fail() noreturn {
    p014Consume(undefined, 0);
    @trap();
}

/// A labeled `switch` behind the frame. Case 14 calls a function while nothing of
/// the buffer is touched, unless case 13 has led there.
pub export fn p014LabeledSwitchInFrame(first: u32, input: [*]const u8) u32 {
    var buffer: [3000]u8 = undefined;
    var value: u32 = 0;
    state: switch (first) {
        inline 0...12 => |case| {
            value = distinct(case, value);
            continue :state input[value & 1023];
        },
        13 => {
            buffer[0] = 1;
            continue :state 14;
        },
        14 => {
            p014Consume(&buffer, buffer.len);
            return buffer[0];
        },
        else => return value,
    }
}

/// A frame of 64 KiB in a section that nothing marks as one of code.
pub export fn p014FrameInOwnSection(seed: u8) linksection(if (builtin.os.tag == .macos) "__TEXT,__p014" else ".text.p014") u8 {
    var buffer: [64 * 1024]u8 = undefined;
    buffer[0] = seed;
    p014Consume(&buffer, buffer.len);
    return buffer[buffer.len - 1];
}
