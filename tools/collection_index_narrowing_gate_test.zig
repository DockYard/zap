//! P0-03 narrowing gate (security remediation Wave 5, spec test plan:
//! "Repo-wide narrowing grep-gate").
//!
//! Every public integer index/count/start crossing the List runtime seams
//! in `src/runtime.zig` must be validated in its ORIGINAL signed i64
//! domain before any narrowing to u32 — one checked-conversion helper per
//! seam class, replacing all per-site `@intCast` on caller-supplied
//! values (the same discipline the `runtime_os` seam grep-gate enforces
//! for raw `std.c`/`std.posix` usage). The seven pre-fix defect sites
//! (audit D1-D7) all had the shape `const <slot|first|requested>: u32 =
//! @intCast(<index|start|count>);` ahead of the range check, which traps
//! with a generic cast panic in Debug/ReleaseSafe and silently truncates
//! in ReleaseFast/ReleaseSmall.
//!
//! This guard fails the build if:
//!   1. any of the seven pre-fix narrowing patterns reappears in
//!      `src/runtime.zig` (the helpers must be the ONLY narrowing path),
//!   2. any of the four approved seam helpers is missing (the helpers
//!      are the single decision point every public seam consults), or
//!   3. the divergent `@panic` failure shape on the uniqueness-rewritten
//!      `set_owned_unchecked` path returns — the rewritten path must stay
//!      observationally identical to the shared `set` path (canonical
//!      `** (index_error)` raise), because uniqueness decides only WHERE
//!      a valid mutation lands, never WHETHER validation runs.
//!
//! Reads `src/runtime.zig` at runtime from the package root (the
//! `tools/boundary_guard_test.zig` pattern — `@embedFile` cannot escape
//! the package path).

const std = @import("std");

fn readRuntimeSource(allocator: std.mem.Allocator) ![]u8 {
    var src_dir = try std.Io.Dir.cwd().openDir(std.Options.debug_io, "src", .{});
    defer src_dir.close(std.Options.debug_io);
    return src_dir.readFileAlloc(std.Options.debug_io, "runtime.zig", allocator, .limited(20 * 1024 * 1024));
}

test "P0-03: the four original-domain seam helpers exist in runtime.zig" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // One checked-conversion helper per seam class, generalizing the
    // existing `checkedSlotCount` pattern (std.math.cast on the original
    // i64 AFTER a dominating signed-domain range comparison).
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "fn checkedSlotIndex(") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "fn saturatingSliceStart(") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "fn saturatingTakeCount(") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "fn saturatingDropCount(") != null);
}

test "P0-03: no per-site @intCast narrows a caller-supplied slot index" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // The get / set / set_owned_unchecked defect shape (D1, D2, D3):
    // narrowing the caller's i64 `index` to a u32 slot ahead of the
    // bounds check. Exactly three sites pre-fix; zero are allowed.
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "const slot: u32 = @intCast(index);") == null);
}

test "P0-03: no per-site @intCast narrows a caller-supplied slice start" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // The sliceFrom / slice_owned_unchecked defect shape (D4, D7).
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "const first: u32 = @intCast(start);") == null);
}

test "P0-03: no per-site @intCast narrows a caller-supplied take/drop count" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // The take / drop defect shape (D5, D6): narrowing `count` ahead of
    // the @min saturation, which destroyed the saturating contract for
    // counts >= 2^32 with modulo artifacts.
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "const requested: u32 = @intCast(count);") == null);
}

test "P0-03: the uniqueness-rewritten set path keeps the canonical index_error shape" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // D3: set_owned_unchecked rejected out-of-range indices with a
    // generic `@panic`, so the compile-time rewriteUncheckedUniquenessSites
    // name swap (List.set -> set_owned_unchecked at proven-unique sites)
    // changed the observable failure shape. The rewritten entry point
    // must raise the identical canonical `** (index_error)` — uniqueness
    // is purely an rc-bookkeeping optimization, never permission to skip
    // the original-domain proof or to diverge in failure shape.
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "@panic(\"List.set_owned_unchecked: index out of bounds\")") == null);
}
