//! P0-09 D5 — every `ZapInitOptions` mirror keeps the v1.0 prefix, and the
//! mirrors that know core ABI 1.3 match the canonical layout of the options
//! and of the root-provider ABI (spec `p0-09-spec.md` §5.2, §7.4 D5).
//!
//! `ZapInitOptions` grows in place (`docs/memory-manager-abi.md` §4.1): a
//! caller passes `size = @sizeOf(<its options>)` and a manager reads only the
//! fields it knows. That contract holds only while every copy of the struct
//! keeps `size` at offset 0 and `reserved` at offset 4. Every manager is a
//! self-contained module root with its own private copy, so this test reaches
//! each copy through the type of the manager's `init` parameter — no copy has
//! to be public.
//!
//! The 1.3 mirrors are the canonical definition (`src/memory/abi.zig`), the
//! runtime's (`src/runtime.zig` `AbiV1`), the kernel's
//! (`src/runtime/concurrency/root_provider_abi.zig`) and the GC manager's
//! (`src/memory/gc/manager.zig`). Every other first-party manager, and the
//! host-test stub, keeps the v1.0 options and never reads past `size`. The
//! `script_fixtures/**` managers lie outside this module; each pins its own
//! v1.0 copy with comptime layout asserts. `Custom.ProviderProbe` there has a
//! 1.3 copy, which `run_gc_root_proof.sh` tests by asking the provider.

const std = @import("std");
const abi = @import("abi.zig");
const runtime = @import("../runtime.zig");
const gc_manager = @import("gc/manager.zig");
const arc_manager = @import("arc/manager.zig");
const orc_manager = @import("orc/manager.zig");
const arena_manager = @import("arena/manager.zig");
const tracking_manager = @import("tracking/manager.zig");
const leak_manager = @import("leak/manager.zig");
const no_op_manager = @import("no_op/manager.zig");
// The host-test stub is the root of the `zap_active_manager` module
// (`build.zig`); importing its file by path would put it in two modules.
const active_manager_stub = @import("zap_active_manager");
const kernel_root_provider_abi = @import("../runtime/concurrency/root_provider_abi.zig");

/// The options type a manager's `init` takes: the child of its
/// `?*const ZapInitOptions` parameter.
fn InitOptionsOf(comptime init_function: anytype) type {
    const parameter = @typeInfo(@TypeOf(init_function)).@"fn".params[0].type.?;
    const pointer = @typeInfo(parameter).optional.child;
    return @typeInfo(pointer).pointer.child;
}

/// The root-provider ABI types a 1.3 options type names, reached through its
/// fields and the provider's function signatures.
fn RootProviderTypes(comptime InitOptions: type) type {
    return struct {
        const Provider = @typeInfo(@typeInfo(@FieldType(InitOptions, "root_provider")).optional.child).pointer.child;
        const ResolveRoots = @typeInfo(@FieldType(Provider, "resolve_roots")).pointer.child;
        const Refuse = @typeInfo(@FieldType(Provider, "refuse")).pointer.child;
        const RootSet = @typeInfo(@typeInfo(ResolveRoots).@"fn".params[1].type.?).pointer.child;
        const Refusal = @typeInfo(Refuse).@"fn".params[1].type.?;
        const RootRange = @FieldType(RootSet, "execution_stack");
    };
}

fn expectV1_0Prefix(comptime label: []const u8, comptime InitOptions: type) !void {
    errdefer std.debug.print("P0-09 D5: {s}'s ZapInitOptions lost the v1.0 prefix\n", .{label});
    try std.testing.expect(@hasField(InitOptions, "size"));
    try std.testing.expect(@hasField(InitOptions, "reserved"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(InitOptions, "size"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(InitOptions, "reserved"));
    try std.testing.expectEqual(u32, @FieldType(InitOptions, "size"));
    try std.testing.expectEqual(u32, @FieldType(InitOptions, "reserved"));
}

/// Every field of `Canonical` exists in `Mirror` at the same offset with the
/// same size, and the two structs have the same size and alignment.
fn expectSameLayout(comptime label: []const u8, comptime Canonical: type, comptime Mirror: type) !void {
    errdefer std.debug.print("P0-09 D5: {s} ({s}) drifted from the canonical layout\n", .{ label, @typeName(Mirror) });
    const canonical_fields = @typeInfo(Canonical).@"struct".fields;
    try std.testing.expectEqual(canonical_fields.len, @typeInfo(Mirror).@"struct".fields.len);
    inline for (canonical_fields) |field| {
        try std.testing.expect(@hasField(Mirror, field.name));
        try std.testing.expectEqual(@offsetOf(Canonical, field.name), @offsetOf(Mirror, field.name));
        try std.testing.expectEqual(@sizeOf(field.type), @sizeOf(@FieldType(Mirror, field.name)));
    }
    try std.testing.expectEqual(@sizeOf(Canonical), @sizeOf(Mirror));
    try std.testing.expectEqual(@alignOf(Canonical), @alignOf(Mirror));
}

/// A reason to refuse a collection comes from a manager, which can be newer than
/// the runtime. Every value must therefore be a valid one.
fn expectOpenEnum(comptime label: []const u8, comptime Refusal: type) !void {
    errdefer std.debug.print("P0-09 D5: {s}'s ZapRootRefusal has no room for a newer reason\n", .{label});
    try std.testing.expect(!@typeInfo(Refusal).@"enum".is_exhaustive);
}

/// Same member names with the same values.
fn expectSameEnum(comptime label: []const u8, comptime Canonical: type, comptime Mirror: type) !void {
    errdefer std.debug.print("P0-09 D5: {s} ({s}) drifted from the canonical values\n", .{ label, @typeName(Mirror) });
    const canonical_fields = @typeInfo(Canonical).@"enum".fields;
    try std.testing.expectEqual(canonical_fields.len, @typeInfo(Mirror).@"enum".fields.len);
    try std.testing.expectEqual(@typeInfo(Canonical).@"enum".tag_type, @typeInfo(Mirror).@"enum".tag_type);
    inline for (canonical_fields) |field| {
        try std.testing.expect(@hasField(Mirror, field.name));
        try std.testing.expectEqual(field.value, @intFromEnum(@field(Mirror, field.name)));
    }
}

fn expectSameRootProviderAbi(comptime label: []const u8, comptime InitOptions: type) !void {
    try expectSameLayout(label, abi.ZapInitOptions, InitOptions);
    const Canonical = RootProviderTypes(abi.ZapInitOptions);
    const Mirror = RootProviderTypes(InitOptions);
    try expectSameLayout(label, Canonical.Provider, Mirror.Provider);
    try expectSameLayout(label, Canonical.RootSet, Mirror.RootSet);
    try expectSameLayout(label, Canonical.RootRange, Mirror.RootRange);
    try expectSameEnum(label, Canonical.Refusal, Mirror.Refusal);
    try expectOpenEnum(label, Mirror.Refusal);
}

test "P0-09 init_options_abi_test.zig: every ZapInitOptions mirror keeps the v1.0 prefix" {
    try expectV1_0Prefix("src/memory/abi.zig", abi.ZapInitOptions);
    try expectV1_0Prefix("src/runtime.zig", runtime.AbiV1.ZapInitOptions);
    try expectV1_0Prefix("src/runtime/concurrency/root_provider_abi.zig", kernel_root_provider_abi.ZapInitOptions);
    try expectV1_0Prefix("src/memory/gc/manager.zig", InitOptionsOf(gc_manager.init));
    try expectV1_0Prefix("src/memory/arc/manager.zig", InitOptionsOf(arc_manager.init));
    try expectV1_0Prefix("src/memory/orc/manager.zig", InitOptionsOf(orc_manager.init));
    try expectV1_0Prefix("src/memory/arena/manager.zig", InitOptionsOf(arena_manager.init));
    try expectV1_0Prefix("src/memory/tracking/manager.zig", InitOptionsOf(tracking_manager.init));
    try expectV1_0Prefix("src/memory/leak/manager.zig", InitOptionsOf(leak_manager.init));
    try expectV1_0Prefix("src/memory/no_op/manager.zig", InitOptionsOf(no_op_manager.init));
    try expectV1_0Prefix("src/zap_active_manager_stub.zig", InitOptionsOf(active_manager_stub.init));

    // A v1.0-only manager reads exactly the eight-byte v1.0 options.
    inline for (.{
        InitOptionsOf(arc_manager.init),         InitOptionsOf(orc_manager.init),
        InitOptionsOf(arena_manager.init),       InitOptionsOf(tracking_manager.init),
        InitOptionsOf(leak_manager.init),        InitOptionsOf(no_op_manager.init),
        InitOptionsOf(active_manager_stub.init),
    }) |InitOptions| {
        try std.testing.expectEqual(@as(usize, 8), @sizeOf(InitOptions));
    }
}

test "P0-09 init_options_abi_test.zig: the core ABI 1.3 mirrors match the canonical options and root-provider layout" {
    // Core ABI 1.3 (the root-provider contract) appends the provider to the
    // v1.0 options.
    const pointer_bytes = @sizeOf(*const anyopaque);
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(abi.ZapInitOptions, "root_provider"));
    try std.testing.expectEqual(8 + pointer_bytes, @offsetOf(abi.ZapInitOptions, "stress_collection_stride"));
    try std.testing.expectEqual(12 + pointer_bytes, @offsetOf(abi.ZapInitOptions, "_reserved_tail"));
    try std.testing.expectEqual(@as(u32, @sizeOf(abi.ZapInitOptions)), abi.INIT_OPTIONS_SIZE_V1_3);
    try std.testing.expectEqual(@as(u32, 8), abi.INIT_OPTIONS_SIZE_V1_0);

    try expectOpenEnum("src/memory/abi.zig", RootProviderTypes(abi.ZapInitOptions).Refusal);
    try expectSameRootProviderAbi("src/runtime.zig", runtime.AbiV1.ZapInitOptions);
    try expectSameRootProviderAbi("src/runtime/concurrency/root_provider_abi.zig", kernel_root_provider_abi.ZapInitOptions);
    try expectSameRootProviderAbi("src/memory/gc/manager.zig", InitOptionsOf(gc_manager.init));
    try std.testing.expectEqual(abi.ROOT_PROVIDER_V1_VERSION, runtime.AbiV1.ROOT_PROVIDER_V1_VERSION);
    try std.testing.expectEqual(abi.ROOT_PROVIDER_V1_VERSION, kernel_root_provider_abi.root_provider_version);
    // Every side refuses a manager of a newer minor than its own.
    try std.testing.expectEqual(abi.CORE_ABI_MINOR, runtime.AbiV1.CORE_ABI_MINOR);
    try std.testing.expectEqual(abi.CORE_ABI_MINOR, kernel_root_provider_abi.core_abi_minor);
    // The runtime's provider reads the kernel's execution-roots answer.
    try std.testing.expectEqual(kernel_root_provider_abi.execution_roots_resolved, runtime.RootProvider.kernel_execution_roots_resolved);
}
