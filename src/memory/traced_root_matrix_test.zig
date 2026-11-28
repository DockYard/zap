//! P0-09 D4 — every mirror of the traced-root admission table agrees with
//! the canonical `tracedRootSupport` (spec `p0-09-spec.md` §5.1, invariant I7).
//!
//! The canonical table lives in `src/memory/abi.zig`. The concurrency kernel,
//! the runtime and the runtime_os backends are self-contained module roots
//! that cannot import it, so each keeps a pure mirror. This test evaluates
//! every mirror against the canonical function for every fork-supported
//! triple (fork `src/zir_api.zig` `isSupportedTriple`) under both execution
//! models, following the `target_caps.zig` single-source precedent:
//!
//!   * the kernel's `process_fibers` row (`traced_root_admission.zig`), which
//!     decides registration and every process binding;
//!   * the runtime_os backends' `supports_thread_stack_bounds` and
//!     `supports_image_global_ranges`, through the backend the emitted runtime
//!     selects for each OS (`compiler.zig` `buildRuntimeOsSeam`: windows,
//!     wasi, and the posix backend for every other OS, freestanding included);
//!   * the runtime's startup set (`runtime.zig` `TracedRootAdmission`), which
//!     the host build evaluates for the host;
//!   * the concurrency driver: a `process_fibers` execution stack can only
//!     ever be provided where the kernel itself can run.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const runtime = @import("../runtime.zig");
const kernel_admission = @import("../runtime/concurrency/traced_root_admission.zig");
const concurrency_driver = @import("../concurrency_driver.zig");
const runtime_os_posix = @import("../runtime_os/posix.zig");
const runtime_os_windows = @import("../runtime_os/windows.zig");
const runtime_os_wasi = @import("../runtime_os/wasi.zig");

/// One fork-supported target tuple.
const SupportedTuple = struct {
    arch: std.Target.Cpu.Arch,
    os: std.Target.Os.Tag,
    abi: std.Target.Abi,
};

/// The input domain: every triple fork `isSupportedTriple` admits, with
/// `.none` standing for freestanding's "any ABI".
const supported_tuples = blk: {
    var tuples: []const SupportedTuple = &.{};
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        for ([_]std.Target.Abi{ .gnu, .musl, .none }) |linux_abi| {
            tuples = tuples ++ [_]SupportedTuple{.{ .arch = arch, .os = .linux, .abi = linux_abi }};
        }
        tuples = tuples ++ [_]SupportedTuple{
            .{ .arch = arch, .os = .macos, .abi = .none },
            .{ .arch = arch, .os = .windows, .abi = .msvc },
            .{ .arch = arch, .os = .windows, .abi = .gnu },
            .{ .arch = arch, .os = .freestanding, .abi = .none },
        };
    }
    tuples = tuples ++ [_]SupportedTuple{
        .{ .arch = .wasm32, .os = .wasi, .abi = .musl },
        .{ .arch = .wasm32, .os = .wasi, .abi = .none },
    };
    break :blk tuples;
};

const execution_models = [_]abi.ExecutionModel{ .image_thread, .process_fibers };

/// Compare two `std.EnumSet`s over enums that mirror `abi.RootClass` field
/// for field, by tag name, so a mirror is checked against the canonical set
/// without sharing its type.
fn sameClasses(canonical: abi.RootClassSet, comptime MirrorClass: type, mirror: std.EnumSet(MirrorClass)) bool {
    inline for (@typeInfo(abi.RootClass).@"enum".fields) |field| {
        if (canonical.contains(@field(abi.RootClass, field.name)) != mirror.contains(@field(MirrorClass, field.name))) return false;
    }
    return true;
}

fn printTuple(label: []const u8, tuple: SupportedTuple, execution_model: abi.ExecutionModel) void {
    std.debug.print("P0-09 D4: {s} disagrees with tracedRootSupport for {s}-{s}-{s} under {s}\n", .{
        label, @tagName(tuple.arch), @tagName(tuple.os), @tagName(tuple.abi), @tagName(execution_model),
    });
}

/// The runtime_os backend the emitted runtime selects for `os`, and its two
/// root-provider capabilities for the tuple.
const BackendRootCapabilities = struct {
    thread_stack_bounds: bool,
    image_global_ranges: bool,
};

fn backendRootCapabilities(tuple: SupportedTuple) BackendRootCapabilities {
    return switch (tuple.os) {
        .windows => .{
            .thread_stack_bounds = runtime_os_windows.Backend.caps.supports_thread_stack_bounds,
            .image_global_ranges = runtime_os_windows.Backend.caps.supports_image_global_ranges,
        },
        .wasi => .{
            .thread_stack_bounds = runtime_os_wasi.Backend.caps.supports_thread_stack_bounds,
            .image_global_ranges = runtime_os_wasi.Backend.caps.supports_image_global_ranges,
        },
        else => .{
            .thread_stack_bounds = runtime_os_posix.Backend.caps.rootQueriesAvailable(tuple.os, tuple.abi),
            .image_global_ranges = runtime_os_posix.Backend.caps.rootQueriesAvailable(tuple.os, tuple.abi),
        },
    };
}

test "traced_root_matrix_test.zig: every mirror agrees with tracedRootSupport" {
    var disagreements: usize = 0;
    for (supported_tuples) |tuple| {
        // The kernel mirror: the process_fibers row decides registration and
        // every process binding.
        const canonical_fibers = abi.tracedRootSupport(tuple.arch, tuple.os, tuple.abi, .process_fibers);
        const kernel_fibers = kernel_admission.processFiberRootSupport(tuple.arch, tuple.os, tuple.abi);
        if (!sameClasses(canonical_fibers, kernel_admission.RootClass, kernel_fibers)) {
            printTuple("the kernel's process_fibers row", tuple, .process_fibers);
            disagreements += 1;
        }
        const canonical_admits_fibers = abi.missingTracedRootClasses(tuple.arch, tuple.os, tuple.abi, .process_fibers).count() == 0;
        if (kernel_admission.tracedHeapAdmittedForProcessFibers(tuple.arch, tuple.os, tuple.abi) != canonical_admits_fibers) {
            printTuple("the kernel's admission decision", tuple, .process_fibers);
            disagreements += 1;
        }

        // The runtime_os backend mirrors: the image thread's execution stack
        // and the image globals (under either execution model).
        const backend = backendRootCapabilities(tuple);
        const canonical_image = abi.tracedRootSupport(tuple.arch, tuple.os, tuple.abi, .image_thread);
        if (backend.thread_stack_bounds != canonical_image.contains(.execution_stack)) {
            printTuple("the runtime_os thread-stack-bounds capability", tuple, .image_thread);
            disagreements += 1;
        }
        for (execution_models) |execution_model| {
            const canonical = abi.tracedRootSupport(tuple.arch, tuple.os, tuple.abi, execution_model);
            if (backend.image_global_ranges != canonical.contains(.image_globals)) {
                printTuple("the runtime_os image-global-ranges capability", tuple, execution_model);
                disagreements += 1;
            }
        }

        // The concurrency driver: a process fiber's execution stack can only
        // be provided where the kernel runs at all.
        if (canonical_fibers.contains(.execution_stack)) {
            var triple_buffer: [64]u8 = undefined;
            const triple = try std.fmt.bufPrint(&triple_buffer, "{s}-{s}-{s}", .{
                @tagName(tuple.arch), @tagName(tuple.os), @tagName(tuple.abi),
            });
            if (!concurrency_driver.kernelTargetSupported(triple)) {
                printTuple("the concurrency driver's kernel support", tuple, .process_fibers);
                disagreements += 1;
            }
        }
    }

    // The runtime's startup set, evaluated for the host this test runs on:
    // the canonical row restricted to the runtime-provided classes.
    const runtime_classes = abi.RootClassSet.init(.{ .execution_stack = true, .image_globals = true, .runtime_roots = true });
    const host_tuple: SupportedTuple = .{ .arch = builtin.target.cpu.arch, .os = builtin.target.os.tag, .abi = builtin.target.abi };
    inline for (.{ .image_thread, .process_fibers }) |execution_model| {
        const canonical = abi.tracedRootSupport(host_tuple.arch, host_tuple.os, host_tuple.abi, execution_model).intersectWith(runtime_classes);
        const startup = runtime.TracedRootAdmission.runtimeProvidedRootClasses(execution_model);
        if (!sameClasses(canonical, runtime.TracedRootAdmission.RootClass, startup)) {
            printTuple("the runtime's startup set", host_tuple, execution_model);
            disagreements += 1;
        }
    }

    try std.testing.expectEqual(@as(usize, 0), disagreements);
}

test "traced_root_matrix_test.zig: the runtime's registration-refusal status mirror equals the kernel's" {
    // The runtime stops the image with the per-spawn refusal when a
    // registration returns this status, so a drifted mirror would turn the
    // precise refusal into the generic registration panic.
    try std.testing.expectEqual(
        kernel_admission.manager_root_classes_missing_status,
        runtime.TracedRootAdmission.kernel_manager_root_classes_missing,
    );
}
