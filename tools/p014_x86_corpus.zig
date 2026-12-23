//! Functions whose frames make the compiler move the stack pointer on x86 in
//! each way that some processor spells differently. The cell in
//! `p014_x86_stack_pointer.zig` that audits every such instruction reads them.
//!
//!   * a fixed deep frame: `subq $imm, %rsp`, and `leaq -imm(%rsp), %rsp` on
//!     the processors for which LLVM prefers `lea`;
//!   * an over-aligned frame: the mask-and-install pair, which reaches the
//!     stack pointer through a general register;
//!   * frames far below a page and just below it, so not all of them are deep.

var p014Escape: ?*volatile anyopaque = null;

pub noinline fn p014Sink(pointer: [*]u8, length: usize) u8 {
    @as(*volatile ?*volatile anyopaque, &p014Escape).* = @ptrCast(pointer);
    return pointer[0] +% pointer[length - 1];
}

/// 96 KiB: 24 probe strides in one fixed-size frame.
pub export fn p014CorpusFixedDeep(seed: u8) u8 {
    var buffer: [96 * 1024]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// Over-aligned: the mask-and-install SP write.
pub export fn p014CorpusOverAligned(seed: u8) u8 {
    var buffer: [64 * 1024]u8 align(64 * 1024) = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// 1 MiB: the whole production fiber stack in one frame.
pub export fn p014CorpusVeryDeep(seed: u8) u8 {
    var buffer: [1024 * 1024]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// A frame far under the stride: an SP write that must NOT be
/// asked to probe, so the corpus is not all-deep.
pub export fn p014CorpusShallow(seed: u8) u8 {
    var buffer: [512]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}

/// Just under the stride: one probe, no step over a stride.
pub export fn p014CorpusJustBelowStride(seed: u8) u8 {
    var buffer: [4088]u8 = undefined;
    buffer[0] = seed;
    buffer[buffer.len - 1] = seed +% 1;
    return p014Sink(&buffer, buffer.len);
}
