//! P0-09 D4 — every mirror of the traced-root admission table agrees with
//! the canonical `tracedRootSupport` (spec `p0-09-spec.md` §5.1, invariant I7).
//!
//! The canonical table lives in `src/memory/abi.zig`. The kernel, the
//! runtime and the runtime_os backends are self-contained module roots that
//! cannot import it, so each keeps a pure mirror. This test evaluates every
//! mirror against the canonical function for every fork-supported triple
//! (fork `src/zir_api.zig` `isSupportedTriple`) under both execution models,
//! following the `target_caps.zig` single-source precedent.
//!
//! Until the canonical table exists the test fails by assertion, so it
//! compiles at the P0-09 base and is red there.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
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

fn canonicalTablePresent() bool {
    return @hasDecl(abi, "tracedRootSupport") and @hasDecl(abi, "RootClass") and @hasDecl(abi, "ExecutionModel");
}

test "traced_root_matrix_test.zig: every mirror agrees with tracedRootSupport" {
    if (comptime !canonicalTablePresent()) return error.CanonicalTracedRootTableAbsent;
    return error.TracedRootMirrorsAbsent;
}
