const std = @import("std");

// P0-09 G9 — the collector's sweep gate (spec `p0-09-spec.md` §5.4, §7.2;
// invariant I1).
//
// A tracing collector may free a record only after it has scanned every
// root class for the collection. `src/memory/gc/manager.zig` enforces that
// with a type: `sweep(gc, proof: CompleteRootCoverage)` is the only code that
// frees a record, and the only way to obtain a `CompleteRootCoverage` is
// `RootCoverage.complete()`, which returns null unless all four root classes
// were covered. This guard keeps both facts true as the file changes:
//
//   * exactly one call of `sweep(` exists, and exactly one definition;
//   * `CompleteRootCoverage{` is constructed in exactly one place, inside
//     `RootCoverage.complete`.
//
// It is red until P0-09 CP4 lands the proof-carrying collector.
//
// Run from the repository root: `zig test tools/gc_sweep_gate_guard_test.zig`.
// It lives in `tools/` so its own pattern table is never part of the scan.

const manager_path = "src/memory/gc/manager.zig";

fn readManagerSource(allocator: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, manager_path, allocator, .limited(16 * 1024 * 1024));
}

/// Count occurrences of `needle` in `haystack` outside line comments.
fn countOutsideComments(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, haystack, '\n');
    while (lines.next()) |line| {
        const code = if (std.mem.indexOf(u8, line, "//")) |comment_start| line[0..comment_start] else line;
        var cursor: usize = 0;
        while (std.mem.indexOfPos(u8, code, cursor, needle)) |found| {
            count += 1;
            cursor = found + needle.len;
        }
    }
    return count;
}

/// The body of the declaration that starts at `signature` (up to the
/// matching closing brace), or null when it is absent.
fn declarationBody(source: []const u8, signature: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, source, signature) orelse return null;
    const open = std.mem.indexOfScalarPos(u8, source, start, '{') orelse return null;
    var depth: usize = 0;
    var index = open;
    while (index < source.len) : (index += 1) {
        switch (source[index]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return source[open .. index + 1];
            },
            else => {},
        }
    }
    return null;
}

test "P0-09 gc guard: one sweep call site frees records" {
    const source = try readManagerSource(std.testing.allocator);
    defer std.testing.allocator.free(source);
    // One definition (`fn sweep(`) and one call (`sweep(gc, proof)`): every
    // `sweep(` occurrence outside comments is one of the two.
    try std.testing.expectEqual(@as(usize, 1), countOutsideComments(source, "fn sweep("));
    try std.testing.expectEqual(@as(usize, 2), countOutsideComments(source, "sweep("));
}

test "P0-09 gc guard: CompleteRootCoverage is built only in RootCoverage.complete" {
    const source = try readManagerSource(std.testing.allocator);
    defer std.testing.allocator.free(source);
    try std.testing.expectEqual(@as(usize, 1), countOutsideComments(source, "CompleteRootCoverage{"));
    const complete_body = declarationBody(source, "fn complete(") orelse return error.RootCoverageCompleteAbsent;
    try std.testing.expectEqual(@as(usize, 1), countOutsideComments(complete_body, "CompleteRootCoverage{"));
}
