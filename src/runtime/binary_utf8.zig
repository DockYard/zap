//! Strict UTF-8 decoding for binary-pattern segments.
//!
//! The decoder consumes only the first scalar candidate in the supplied
//! logical-frame remainder. Invalid input reports the nominal width implied by
//! a recognized starter separately from validity so callers can keep cursor and
//! range proofs exact without treating replacement output as successful decode.

const replacement_codepoint: u64 = 0xFFFD;

/// Result of decoding one UTF-8 scalar candidate.
pub const Result = struct {
    valid: bool,
    byte_len: i64,
    codepoint: u64,
};

/// Decode one shortest-form UTF-8 Unicode scalar from the start of `frame`.
///
/// Invalid and truncated input never traps. `byte_len` is the nominal width for
/// recognized two-, three-, and four-byte starters, while `valid` is the sole
/// admission signal. The function reads no bytes beyond `frame` and allocates
/// no memory.
pub fn decode(frame: []const u8) Result {
    if (frame.len == 0) return invalid(1);

    const first = frame[0];
    if (first <= 0x7F) {
        return .{
            .valid = true,
            .byte_len = 1,
            .codepoint = first,
        };
    }
    if (first <= 0xBF) return invalid(1);
    if (first <= 0xC1) return invalid(2);

    if (first <= 0xDF) {
        if (frame.len < 2 or !isContinuation(frame[1])) return invalid(2);
        return .{
            .valid = true,
            .byte_len = 2,
            .codepoint = (@as(u64, first & 0x1F) << 6) |
                @as(u64, frame[1] & 0x3F),
        };
    }

    if (first <= 0xEF) {
        if (frame.len < 3) return invalid(3);

        const second = frame[1];
        const second_valid = switch (first) {
            0xE0 => second >= 0xA0 and second <= 0xBF,
            0xED => second >= 0x80 and second <= 0x9F,
            else => isContinuation(second),
        };
        if (!second_valid or !isContinuation(frame[2])) return invalid(3);

        return .{
            .valid = true,
            .byte_len = 3,
            .codepoint = (@as(u64, first & 0x0F) << 12) |
                (@as(u64, second & 0x3F) << 6) |
                @as(u64, frame[2] & 0x3F),
        };
    }

    if (first <= 0xF4) {
        if (frame.len < 4) return invalid(4);

        const second = frame[1];
        const second_valid = switch (first) {
            0xF0 => second >= 0x90 and second <= 0xBF,
            0xF4 => second >= 0x80 and second <= 0x8F,
            else => isContinuation(second),
        };
        if (!second_valid or
            !isContinuation(frame[2]) or
            !isContinuation(frame[3]))
        {
            return invalid(4);
        }

        return .{
            .valid = true,
            .byte_len = 4,
            .codepoint = (@as(u64, first & 0x07) << 18) |
                (@as(u64, second & 0x3F) << 12) |
                (@as(u64, frame[2] & 0x3F) << 6) |
                @as(u64, frame[3] & 0x3F),
        };
    }

    if (first <= 0xF7) return invalid(4);
    return invalid(1);
}

fn invalid(byte_len: i64) Result {
    return .{
        .valid = false,
        .byte_len = byte_len,
        .codepoint = replacement_codepoint,
    };
}

fn isContinuation(byte: u8) bool {
    return byte >= 0x80 and byte <= 0xBF;
}
