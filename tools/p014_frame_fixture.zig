//! P0-14 emission-sweep fixture — the frame shapes the probe-operand
//! sweep compiles on every admitted target at every optimize mode.
//!
//! Byte-for-byte the same source the fork's `frame_fixture_source`
//! declares in `src/stack_probing_test.zig`, split out as a real file so
//! `tools/p014_probe_operand_sweep.py` compiles exactly the frames the
//! fork's emitted-instruction cells assert on rather than a paraphrase
//! of them. A sweep over different frames would be measuring the cost of
//! the rule on a corpus nothing else describes.
//!
//! Nothing imports this: it is compiled standalone by the sweep with
//! `-fstack-check` and disassembled, and by build.zig, with and without it,
//! for the stack probing gate, which has to find `p014FrameSmallDeep` and
//! `p014FrameVeryDeep` when they have no probes.

/// Where the escaped pointer lands. Volatile so the store cannot
/// be elided or reasoned through.
var p014Escape: ?*volatile anyopaque = null;

/// Consumes the buffer so its address escapes observably and the
/// frame is real in every optimize mode.
pub noinline fn p014Sink(pointer: [*]u8, length: usize) u8 {
    @as(*volatile ?*volatile anyopaque, &p014Escape).* = @ptrCast(pointer);
    return pointer[0] +% pointer[length - 1];
}

/// 96 KiB — 24 probe strides.
pub export fn p014FrameSmallDeep(seed: u8) u8 {
    var buffer: [96 * 1024]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// 1 MiB — 256 probe strides, the whole production fiber stack.
pub export fn p014FrameVeryDeep(seed: u8) u8 {
    var buffer: [1024 * 1024]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// Far below the unprobed-residue bound: ZERO probes, and
/// byte-identical to the unprobed control (INV-6 / RED-12a).
pub export fn p014FrameBelowStride(seed: u8) u8 {
    var buffer: [64]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// Buffer sized AT the unprobed-residue bound (1024 on aarch64).
/// The FRAME is larger — spill slots, canary, frame record — and
/// by how much depends on the optimize mode, so which side of the
/// bound this lands on is MEASURED by the cell rather than assumed.
/// Its job is to place a frame near the boundary, which is what
/// makes INV-6 non-vacuous: a 64-byte buffer sits so far below any
/// plausible threshold that it would stay identical under almost
/// any policy.
pub export fn p014FrameAtUnprobedBound(seed: u8) u8 {
    var buffer: [1024]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// Past the unprobed-residue bound in every mode, and still below
/// the 4096-byte stride — so a "free below the stride" reading of
/// INV-6 would demand this be identical to the control. It is not,
/// and that is what proves the restated invariant is the true one.
pub export fn p014FramePastUnprobedBound(seed: u8) u8 {
    var buffer: [1040]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// Just below the stride, well past the unprobed-residue bound:
/// one probe, no SP step over a stride.
pub export fn p014FrameJustBelowStride(seed: u8) u8 {
    var buffer: [4088]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}
