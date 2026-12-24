//! Traced-heap admission for process heaps — the kernel's mirror of the
//! canonical traced-root table (P0-09; `src/memory/abi.zig`
//! `tracedRootSupport`).
//!
//! A tracing collector frees whatever it cannot reach from its roots, so a
//! manager declaring the TRACED reclamation model may own a process heap
//! only when every root class has a provider for the process's execution
//! context: its fiber, on whichever core or blocking-pool thread runs it.
//! The kernel is a self-contained source tree that cannot import the
//! canonical table, so this leaf keeps the `process_fibers` row as a pure
//! function of the target; `src/memory/traced_root_matrix_test.zig`
//! evaluates it against the canonical table for every fork-supported triple.
//! `abi.zig` consults it at registration and when minting a process binding.

const std = @import("std");

/// Mirror of `src/memory/abi.zig` `RootClass`: one kind of memory a tracing
/// collector must scan to find every live reference into its heap.
pub const RootClass = enum(u5) {
    /// The exact mapped segment of the stack the collecting context runs on.
    execution_stack,
    /// Every live register value, spilled by the manager before it scans.
    registers,
    /// Every writable segment of the main image.
    image_globals,
    /// Enumerated runtime memory that can reference the heap.
    runtime_roots,
    /// The buffers of lists and maps, as objects of the heap.
    list_and_map_buffers,
};

/// A set of root classes.
pub const RootClassSet = std.EnumSet(RootClass);

/// The root classes a traced process heap has providers for on
/// `arch`-`os`-`abi`: the canonical `process_fibers` row. The kernel
/// publishes every running fiber's stack segment (P0-09 CP3), but the class
/// is admitted only with the collector that consumes it (CP4), so no target
/// provides the execution stack yet.
pub fn processFiberRootSupport(arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag, abi: std.Target.Abi) RootClassSet {
    var classes = RootClassSet.initMany(&.{ .runtime_roots, .list_and_map_buffers });
    if (arch == .aarch64 or arch == .x86_64) classes.insert(.registers);
    if (os.isDarwin() or (os == .linux and (abi == .gnu or abi == .musl))) classes.insert(.image_globals);
    return classes;
}

/// The registration status (`ZapProcStatus.manager_root_classes_missing`)
/// the kernel returns for a core that declares TRACED while some root class
/// has no provider for process fibers. The single source of the value:
/// `abi.zig`'s status table takes it from here, and
/// `src/memory/traced_root_matrix_test.zig` pins the runtime's mirror
/// (`runtime.zig` `TracedRootAdmission.kernel_manager_root_classes_missing`)
/// to it.
pub const manager_root_classes_missing_status: i32 = -8;

/// Whether a TRACED manager may own a process heap on `arch`-`os`-`abi`:
/// every root class has a provider there.
pub fn tracedHeapAdmittedForProcessFibers(arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag, abi: std.Target.Abi) bool {
    return processFiberRootSupport(arch, os, abi).eql(RootClassSet.initFull());
}
