//! P0-11 single-authority guard (spec test T12).
//!
//! The builtin atom prefix (nil, true, false, ok, error, cont, halt, done —
//! ids 0..7, a runtime ABI contract) has exactly ONE registration list in
//! the runtime: `src/runtime/atom_interner.zig`. The divergent duplicate
//! `AtomTable` struct in `src/runtime.zig` (its own builtin list, its own
//! unsynchronized map, its own swallow-`catch {}` init) was deleted by the
//! P0-11 implementation — NOT shimmed. This guard fails the build if a
//! second builtin-name list or the deleted struct ever reappears in
//! `src/runtime.zig`, so the two-sources-of-truth defect cannot regress.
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

test "P0-11: runtime.zig carries no second builtin-name list" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // The exact builtin sequence as a Zig array literal is the fingerprint
    // of a registration list. It must appear ONLY in atom_interner.zig.
    const builtin_list_fingerprints = [_][]const u8{
        "\"nil\", \"true\", \"false\", \"ok\", \"error\", \"cont\", \"halt\", \"done\"",
        "\"nil\",\"true\",\"false\",\"ok\",\"error\",\"cont\",\"halt\",\"done\"",
    };
    for (builtin_list_fingerprints) |fingerprint| {
        try std.testing.expect(std.mem.indexOf(u8, runtime_source, fingerprint) == null);
    }
}

test "P0-11: the divergent AtomTable struct stays deleted" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "AtomTable") == null);
    // The unsynchronized global list and its non-atomic init flag are gone
    // with it.
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "atom_table") == null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "initAtomTable") == null);
}

test "P0-11: runtime.zig resolves atoms through the one interner module" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // The runtime's atom section must route through the single authority.
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "@import(\"zap_atom_interner\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "atom_interner.globalIntern(") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "atom_interner.globalName(") != null);
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "atom_interner.globalInternExisting(") != null);
    // The bootstrap freeze barrier is wired into the entry prologue.
    try std.testing.expect(std.mem.indexOf(u8, runtime_source, "atom_interner.bootstrapGlobal(") != null);
}
