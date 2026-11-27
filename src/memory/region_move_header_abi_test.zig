//! Cross-manager region-move header ABI drift test (P6-R1).
//!
//! The `LargeHeader` preamble — field layout, `LARGE_MAGIC` value, and the
//! `largeLeadingFor` placement rule — is deliberately BYTE-IDENTICAL between
//! the ARC and ORC managers (`src/memory/arc/manager.zig` /
//! `src/memory/orc/manager.zig`): the same-model O(1) region-move send
//! re-parents a detached large block between ANY two refcounted-model
//! processes, so the adopting manager reads the header the detaching manager
//! wrote. Each manager compiles standalone, so the definition is MIRRORED,
//! not shared — and a mirrored definition can drift. This test is the drift
//! gate: any divergence in size, alignment, field names/offsets/sizes, the
//! magic value, or the header-placement rule fails `zig build test` before
//! it can corrupt a cross-manager move.

const std = @import("std");
const arc = @import("arc/manager.zig");
const orc = @import("orc/manager.zig");

test "ARC and ORC LargeHeader layouts are byte-identical (the cross-manager region-move ABI)" {
    // Whole-struct geometry.
    try std.testing.expectEqual(@sizeOf(arc.LargeHeader), @sizeOf(orc.LargeHeader));
    try std.testing.expectEqual(@alignOf(arc.LargeHeader), @alignOf(orc.LargeHeader));

    // Field-by-field: same names, in the same order, at the same offsets,
    // with the same sizes. (Field TYPES cannot be compared for identity —
    // the intrusive links are `?*LargeHeader` of each manager's own struct —
    // so size + offset is the byte-layout witness.)
    const arc_fields = @typeInfo(arc.LargeHeader).@"struct".fields;
    const orc_fields = @typeInfo(orc.LargeHeader).@"struct".fields;
    comptime std.debug.assert(arc_fields.len == orc_fields.len);
    inline for (arc_fields, orc_fields) |arc_field, orc_field| {
        try std.testing.expectEqualStrings(arc_field.name, orc_field.name);
        try std.testing.expectEqual(
            @offsetOf(arc.LargeHeader, arc_field.name),
            @offsetOf(orc.LargeHeader, orc_field.name),
        );
        try std.testing.expectEqual(@sizeOf(arc_field.type), @sizeOf(orc_field.type));
    }
}

test "ARC and ORC agree on the large-block magic and the header placement rule" {
    try std.testing.expectEqual(arc.LARGE_MAGIC, orc.LARGE_MAGIC);

    // The placement rule decides where the adopting manager finds the header
    // relative to the user pointer, for every alignment the container cells
    // request — sub-header, exact-header, and super-header alignments.
    const representative_alignments = [_]u32{ 1, 2, 4, 8, 16, 32, 64, 128, 4096, 16384 };
    for (representative_alignments) |alignment| {
        try std.testing.expectEqual(arc.largeLeadingFor(alignment), orc.largeLeadingFor(alignment));
    }
}

// ---------------------------------------------------------------------------
// P1-PROG-03a relocation domain. The LargeHeader drift gate above keeps ARC
// and ORC byte-compatible; the relocation domain turns that compatibility into
// an attested runtime identity instead of a convention. Both managers must
// serve the SAME first-party PageBlock domain through the descriptor-only
// `RLOC` capability, and every other first-party manager (none of which can
// relocate a region) must serve none.
// ---------------------------------------------------------------------------

const memory_abi = @import("abi.zig");
const arena = @import("arena/manager.zig");
const tracking = @import("tracking/manager.zig");
const gc = @import("gc/manager.zig");
const leak = @import("leak/manager.zig");
const no_op = @import("no_op/manager.zig");

/// Ask `manager`'s core for its RLOC descriptor on a fresh context and return
/// the attested domain, or null when the manager serves no RLOC descriptor.
fn attestedRelocationDomain(comptime manager: type) !?memory_abi.ZapRelocationDomainIdV1 {
    const core = manager.zap_memory_section.core;
    const context = core.init(null) orelse return error.ManagerInitFailed;
    defer core.deinit(context);
    const descriptor = core.get_capability_desc(context, memory_abi.RLOC_TAG) orelse return null;
    try std.testing.expectEqual(memory_abi.RLOC_TAG, descriptor.id);
    try std.testing.expectEqual(@as(u16, 1), descriptor.version);
    try std.testing.expect(descriptor.size >= memory_abi.RELOCATION_V1_SIZE);
    const capability: *const memory_abi.ZapRelocationCapabilityV1 = @ptrCast(@alignCast(descriptor.vtable));
    return capability.domain;
}

test "ARC and ORC attest the same relocation domain (P1-PROG-03a A1)" {
    const canonical = memory_abi.ZAP_RELOCATION_DOMAIN_PAGE_BLOCK_V1;
    try std.testing.expect(canonical.high != 0 or canonical.low != 0);
    // Each manager compiles standalone, so the constant is MIRRORED; the
    // mirrors must equal the canonical id and each other.
    try std.testing.expectEqual(canonical.high, arc.RELOCATION_DOMAIN.high);
    try std.testing.expectEqual(canonical.low, arc.RELOCATION_DOMAIN.low);
    try std.testing.expectEqual(arc.RELOCATION_DOMAIN.high, orc.RELOCATION_DOMAIN.high);
    try std.testing.expectEqual(arc.RELOCATION_DOMAIN.low, orc.RELOCATION_DOMAIN.low);
}

test "ARC and ORC serve the PageBlock domain through RLOC; other first-party managers serve none (P1-PROG-03a A3)" {
    const arc_domain = (try attestedRelocationDomain(arc)) orelse return error.ArcServesNoRelocationDomain;
    const orc_domain = (try attestedRelocationDomain(orc)) orelse return error.OrcServesNoRelocationDomain;
    try std.testing.expectEqual(memory_abi.ZAP_RELOCATION_DOMAIN_PAGE_BLOCK_V1, arc_domain);
    try std.testing.expectEqual(memory_abi.ZAP_RELOCATION_DOMAIN_PAGE_BLOCK_V1, orc_domain);

    // No other first-party manager is refcounted, so none can relocate a
    // region and none may attest a domain.
    const none: ?memory_abi.ZapRelocationDomainIdV1 = null;
    try std.testing.expectEqual(none, try attestedRelocationDomain(arena));
    try std.testing.expectEqual(none, try attestedRelocationDomain(tracking));
    try std.testing.expectEqual(none, try attestedRelocationDomain(gc));
    try std.testing.expectEqual(none, try attestedRelocationDomain(leak));
    try std.testing.expectEqual(none, try attestedRelocationDomain(no_op));
}
