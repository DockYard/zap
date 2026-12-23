//! The kernel's mirror of the root-provider ABI (core ABI 1.3; P0-09,
//! `docs/memory-manager-abi.md` §4.1 and §4.8; canonical definitions in
//! `src/memory/abi.zig`).
//!
//! A tracing collector finds every live reference into its heap by scanning
//! four root classes. The runtime owns three of them and hands them to the
//! collector through a root provider. The kernel takes part in two ways:
//!
//!   * every process heap is created with `ZapInitOptions` carrying the
//!     provider the runtime installed (`zap_proc_install_root_provider`);
//!   * the provider resolves a process heap's execution stack and runtime
//!     roots through the kernel (`zap_proc_execution_roots`), which knows the
//!     current execution context and refuses a context that does not own the
//!     heap.
//!
//! The kernel is a self-contained source tree that cannot import the
//! canonical definitions, so this leaf keeps byte-identical mirrors;
//! `src/memory/init_options_abi_test.zig` pins them to the canonical layout.

const std = @import("std");
const traced_root_admission = @import("traced_root_admission.zig");

/// Mirror of `ZapInitOptions` at core ABI 1.3.
pub const ZapInitOptions = extern struct {
    /// `@sizeOf` the options as the kernel built them.
    size: u32,
    /// Reserved; 0.
    reserved: u32,
    /// The runtime's root provider, or null when none is installed.
    root_provider: ?*const ZapRootProviderV1,
    /// Collect at every n-th allocation; 0 = the manager's normal policy.
    stress_collection_stride: u32,
    /// Reserved; 0.
    _reserved_tail: u32,

    /// The options every process heap is created with.
    pub fn forProcessHeap(root_provider: ?*const ZapRootProviderV1) ZapInitOptions {
        return .{
            .size = @sizeOf(ZapInitOptions),
            .reserved = 0,
            .root_provider = root_provider,
            .stress_collection_stride = 0,
            ._reserved_tail = 0,
        };
    }
};

/// Mirror of `ZapRootRangeV1`: an exact address range `[low, high)`.
pub const ZapRootRangeV1 = extern struct {
    low: usize,
    high: usize,

    /// The empty range.
    pub const empty: ZapRootRangeV1 = .{ .low = 0, .high = 0 };

    /// Whether the range holds no address.
    pub fn isEmpty(range: ZapRootRangeV1) bool {
        return range.high <= range.low;
    }

    /// Whether `address` lies in `[low, high)`.
    pub fn contains(range: ZapRootRangeV1, address: usize) bool {
        return range.low <= address and address < range.high;
    }

    /// The range of the bytes of `object`.
    pub fn ofObject(object: anytype) ZapRootRangeV1 {
        const low = @intFromPtr(object);
        return .{ .low = low, .high = low + @sizeOf(@typeInfo(@TypeOf(object)).pointer.child) };
    }
};

/// Mirror of `ZapRootSetV1`.
pub const ZapRootSetV1 = extern struct {
    size: u32,
    /// `traced_root_admission.RootClass` bits the provider filled. The provider
    /// assigns the field.
    provided: u32,
    execution_stack: ZapRootRangeV1,
    image_globals: [*]const ZapRootRangeV1,
    image_global_count: usize,
    runtime_roots: [*]const ZapRootRangeV1,
    runtime_root_count: usize,
};

/// Mirror of `ZapRootRefusal`.
pub const ZapRootRefusal = enum(u32) {
    foreign_execution_context = 1,
    stack_pointer_outside_segment = 2,
    root_class_unavailable = 3,
    _,
};

/// Mirror of `ZapRootProviderV1`.
pub const ZapRootProviderV1 = extern struct {
    size: u32,
    version: u16,
    _reserved: u16,
    resolve_roots: *const fn (manager_context: *anyopaque, roots: *ZapRootSetV1) callconv(.c) void,
    refuse: *const fn (manager_context: *anyopaque, reason: ZapRootRefusal) callconv(.c) noreturn,
};

/// The newest core ABI minor that the kernel knows (`CORE_ABI_MINOR` in
/// `src/memory/abi.zig`). It registers no manager of a newer one.
pub const core_abi_minor: u16 = 3;

/// The `ZapRootProviderV1.version` the kernel accepts.
pub const root_provider_version: u16 = 1;

/// The `ZapRootSetV1.provided` bit for `class`.
pub fn rootClassBit(class: traced_root_admission.RootClass) u32 {
    return @as(u32, 1) << @intFromEnum(class);
}

/// `zap_proc_execution_roots`' answer when it resolved the roots. Every other
/// answer is a `ZapRootRefusal` value. The runtime's mirror
/// (`runtime.zig` `RootProvider.kernel_execution_roots_resolved`) is pinned to
/// it by `src/memory/init_options_abi_test.zig`.
pub const execution_roots_resolved: u32 = 0;

comptime {
    const pointer_bytes = @sizeOf(*const anyopaque);
    if (@offsetOf(ZapInitOptions, "size") != 0 or @offsetOf(ZapInitOptions, "reserved") != 4) @compileError(
        "root_provider_abi: ZapInitOptions must keep its v1.0 prefix",
    );
    if (@offsetOf(ZapInitOptions, "root_provider") != 8) @compileError(
        "root_provider_abi: ZapInitOptions.root_provider must follow the v1.0 prefix",
    );
    if (@offsetOf(ZapRootSetV1, "execution_stack") != std.mem.alignForward(usize, 8, pointer_bytes)) @compileError(
        "root_provider_abi: ZapRootSetV1.execution_stack must follow the integer prefix",
    );
}
