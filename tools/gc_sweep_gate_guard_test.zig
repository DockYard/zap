const std = @import("std");

// P0-09 G9 — the collector's sweep gate (spec `p0-09-spec.md` §5.4, §7.2;
// invariant I1).
//
// A tracing collector may free a record only after it has scanned every
// root class for the collection. `src/memory/gc/manager.zig` enforces that
// with a type: `sweep(gc, proof: CompleteRootCoverage)` is the only code that
// frees a record, and the only way to obtain a `CompleteRootCoverage` is
// `RootCoverage.complete()`, which returns null unless all four root classes
// were covered.
//
// Zig has no private fields, so the type alone cannot stop other code in the
// same file from building a proof. The proof therefore carries one field
// with no default value, whose type is a one-member token enum:
//
//     const CompleteRootCoverageToken = enum { minted_by_root_coverage_complete };
//     const CompleteRootCoverage = struct {
//         token: CompleteRootCoverageToken,
//     };
//
// `sweep(gc, .{})` does not compile (the field has no default), and this
// guard rejects every other way to obtain a proof:
//
//   * exactly one `fn sweep(` definition, whose proof parameter is a
//     `CompleteRootCoverage`, and exactly one call of `sweep(`;
//   * that call passes a plain identifier that is bound to the result of
//     `.complete()` (never `.{...}`, `undefined` or an expression);
//   * the proof struct has exactly that one field, without a default;
//   * the token type is named only in its declaration and in the field, and
//     its member is used only inside `RootCoverage.complete`;
//   * `CompleteRootCoverage` is named only in its declaration, in the
//     signatures of `complete` and `sweep`, and inside `complete`'s body —
//     so no `undefined`, `std.mem.zeroes` or `@bitCast` proof can be typed
//     anywhere else.
//
// The real-file cells are red until P0-09 CP4 lands the proof-carrying
// collector; the synthetic cells below pin the guard's own accept/reject
// behavior and are green from the start.
//
// Run from the repository root: `zig test tools/gc_sweep_gate_guard_test.zig`
// (or `zig build test`, which runs it). It lives in `tools/` so its own
// pattern table is never part of the scan.

const manager_path = "src/memory/gc/manager.zig";

const proof_type_name = "CompleteRootCoverage";
const token_type_name = "CompleteRootCoverageToken";
const proof_field_line = "token: " ++ token_type_name ++ ",";

/// Every way the collector's source can break the sweep gate.
const SweepGateError = error{
    SweepDefinitionCount,
    SweepCallCount,
    SweepProofParameterAbsent,
    SweepCallArgumentsMalformed,
    SweepCallProofNotFromComplete,
    RootCoverageCompleteAbsent,
    ProofTypeAbsent,
    ProofFieldShape,
    TokenTypeAbsent,
    TokenTypeShape,
    TokenTypeNamedOutsideProof,
    TokenMemberUsedOutsideComplete,
    ProofTypeNamedOutsideGate,
};

fn readManagerSource(allocator: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, manager_path, allocator, .limited(16 * 1024 * 1024));
}

fn isIdentifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// `source` with every line comment blanked to spaces, so offsets stay
/// aligned with the original text.
fn withoutLineComments(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    const code = try allocator.dupe(u8, source);
    var index: usize = 0;
    while (index + 1 < code.len) : (index += 1) {
        if (code[index] == '/' and code[index + 1] == '/') {
            while (index < code.len and code[index] != '\n') : (index += 1) code[index] = ' ';
        }
    }
    return code;
}

/// Offsets of every occurrence of `word` in `code` that is not part of a
/// longer identifier on either side.
fn wordOccurrences(allocator: std.mem.Allocator, code: []const u8, word: []const u8) ![]usize {
    var offsets: std.ArrayList(usize) = .empty;
    errdefer offsets.deinit(allocator);
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, code, cursor, word)) |found| {
        cursor = found + word.len;
        const starts_word = found == 0 or !isIdentifierByte(code[found - 1]);
        const ends_word = cursor >= code.len or !isIdentifierByte(code[cursor]);
        if (starts_word and ends_word) try offsets.append(allocator, found);
    }
    return offsets.toOwnedSlice(allocator);
}

/// The `[open, close]` span of the brace- or paren-delimited group that
/// opens at the first `opener` at or after `start`.
fn delimitedSpan(code: []const u8, start: usize, opener: u8, closer: u8) ?[2]usize {
    const open = std.mem.indexOfScalarPos(u8, code, start, opener) orelse return null;
    var depth: usize = 0;
    var index = open;
    while (index < code.len) : (index += 1) {
        if (code[index] == opener) depth += 1;
        if (code[index] == closer) {
            depth -= 1;
            if (depth == 0) return .{ open, index };
        }
    }
    return null;
}

fn within(offset: usize, span: [2]usize) bool {
    return offset >= span[0] and offset <= span[1];
}

/// Check every sweep-gate rule against `source`.
fn checkSweepGate(allocator: std.mem.Allocator, source: []const u8) !void {
    const code = try withoutLineComments(allocator, source);
    defer allocator.free(code);

    // One definition and one call of `sweep(`.
    const sweep_occurrences = try wordOccurrences(allocator, code, "sweep");
    defer allocator.free(sweep_occurrences);
    var definition_offset: ?usize = null;
    var call_offset: ?usize = null;
    var definition_count: usize = 0;
    var call_count: usize = 0;
    for (sweep_occurrences) |offset| {
        const after = offset + "sweep".len;
        if (after >= code.len or code[after] != '(') continue;
        if (offset >= 3 and std.mem.eql(u8, code[offset - 3 .. offset], "fn ")) {
            definition_count += 1;
            definition_offset = offset;
        } else {
            call_count += 1;
            call_offset = offset;
        }
    }
    if (definition_count != 1) return SweepGateError.SweepDefinitionCount;
    if (call_count != 1) return SweepGateError.SweepCallCount;

    const definition_parameters = delimitedSpan(code, definition_offset.?, '(', ')') orelse return SweepGateError.SweepProofParameterAbsent;
    const definition_parameter_text = code[definition_parameters[0] .. definition_parameters[1] + 1];
    if (std.mem.indexOf(u8, definition_parameter_text, ": " ++ proof_type_name) == null) return SweepGateError.SweepProofParameterAbsent;

    // The call passes a plain identifier bound to `.complete()`.
    const call_arguments = delimitedSpan(code, call_offset.?, '(', ')') orelse return SweepGateError.SweepCallArgumentsMalformed;
    const argument_text = code[call_arguments[0] + 1 .. call_arguments[1]];
    var arguments = std.mem.splitScalar(u8, argument_text, ',');
    _ = arguments.next() orelse return SweepGateError.SweepCallArgumentsMalformed;
    const proof_argument = std.mem.trim(u8, arguments.next() orelse return SweepGateError.SweepCallArgumentsMalformed, " \t\r\n");
    if (arguments.next() != null) return SweepGateError.SweepCallArgumentsMalformed;
    if (proof_argument.len == 0 or std.mem.eql(u8, proof_argument, "undefined")) return SweepGateError.SweepCallProofNotFromComplete;
    for (proof_argument) |byte| if (!isIdentifierByte(byte)) return SweepGateError.SweepCallProofNotFromComplete;
    var binding_buffer: [128]u8 = undefined;
    const binding_text = std.fmt.bufPrint(&binding_buffer, "const {s} = ", .{proof_argument}) catch return SweepGateError.SweepCallProofNotFromComplete;
    const binding_offset = std.mem.indexOf(u8, code, binding_text) orelse return SweepGateError.SweepCallProofNotFromComplete;
    const binding_statement_end = std.mem.indexOfScalarPos(u8, code, binding_offset, ';') orelse return SweepGateError.SweepCallProofNotFromComplete;
    if (std.mem.indexOf(u8, code[binding_offset..binding_statement_end], ".complete()") == null) return SweepGateError.SweepCallProofNotFromComplete;

    // `RootCoverage.complete` exists; its signature and body bound the
    // places a proof may be named or minted.
    const complete_offset = std.mem.indexOf(u8, code, "fn complete(") orelse return SweepGateError.RootCoverageCompleteAbsent;
    const complete_body = delimitedSpan(code, complete_offset, '{', '}') orelse return SweepGateError.RootCoverageCompleteAbsent;
    const complete_signature: [2]usize = .{ complete_offset, complete_body[0] };
    const sweep_signature: [2]usize = .{ definition_offset.?, definition_parameters[1] };

    // The proof struct: exactly one field, the token, with no default.
    const proof_declaration_text = "const " ++ proof_type_name ++ " = struct";
    const proof_declaration = std.mem.indexOf(u8, code, proof_declaration_text) orelse return SweepGateError.ProofTypeAbsent;
    const proof_body = delimitedSpan(code, proof_declaration, '{', '}') orelse return SweepGateError.ProofTypeAbsent;
    var field_lines: usize = 0;
    var proof_lines = std.mem.splitScalar(u8, code[proof_body[0] + 1 .. proof_body[1]], '\n');
    while (proof_lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (!std.mem.eql(u8, trimmed, proof_field_line)) return SweepGateError.ProofFieldShape;
        field_lines += 1;
    }
    if (field_lines != 1) return SweepGateError.ProofFieldShape;

    // The token type: a one-member enum, named only in its declaration and
    // in the proof's field.
    const token_declaration_text = "const " ++ token_type_name ++ " = enum";
    const token_declaration = std.mem.indexOf(u8, code, token_declaration_text) orelse return SweepGateError.TokenTypeAbsent;
    const token_body = delimitedSpan(code, token_declaration, '{', '}') orelse return SweepGateError.TokenTypeAbsent;
    const token_member = std.mem.trim(u8, code[token_body[0] + 1 .. token_body[1]], " \t\r\n,");
    if (token_member.len == 0) return SweepGateError.TokenTypeShape;
    for (token_member) |byte| if (!isIdentifierByte(byte)) return SweepGateError.TokenTypeShape;

    const token_type_occurrences = try wordOccurrences(allocator, code, token_type_name);
    defer allocator.free(token_type_occurrences);
    for (token_type_occurrences) |offset| {
        if (offset == token_declaration + "const ".len) continue;
        if (within(offset, proof_body)) continue;
        return SweepGateError.TokenTypeNamedOutsideProof;
    }

    // The token's member is minted only inside `complete`.
    const member_occurrences = try wordOccurrences(allocator, code, token_member);
    defer allocator.free(member_occurrences);
    var minted_inside_complete: usize = 0;
    for (member_occurrences) |offset| {
        if (within(offset, token_body)) continue;
        if (!within(offset, complete_body)) return SweepGateError.TokenMemberUsedOutsideComplete;
        minted_inside_complete += 1;
    }
    if (minted_inside_complete != 1) return SweepGateError.TokenMemberUsedOutsideComplete;

    // The proof type is named only where the gate allows.
    const proof_type_occurrences = try wordOccurrences(allocator, code, proof_type_name);
    defer allocator.free(proof_type_occurrences);
    for (proof_type_occurrences) |offset| {
        if (offset == proof_declaration + "const ".len) continue;
        if (within(offset, complete_signature) or within(offset, complete_body)) continue;
        if (within(offset, sweep_signature)) continue;
        return SweepGateError.ProofTypeNamedOutsideGate;
    }
}

test "P0-09 gc guard: one sweep call site frees records" {
    const source = try readManagerSource(std.testing.allocator);
    defer std.testing.allocator.free(source);
    const code = try withoutLineComments(std.testing.allocator, source);
    defer std.testing.allocator.free(code);
    const sweep_occurrences = try wordOccurrences(std.testing.allocator, code, "sweep");
    defer std.testing.allocator.free(sweep_occurrences);
    var call_shaped: usize = 0;
    for (sweep_occurrences) |offset| {
        if (offset + "sweep".len < code.len and code[offset + "sweep".len] == '(') call_shaped += 1;
    }
    // One definition (`fn sweep(`) and one call: two `sweep(` tokens.
    try std.testing.expectEqual(@as(usize, 2), call_shaped);
}

test "P0-09 gc guard: CompleteRootCoverage is built only in RootCoverage.complete" {
    const source = try readManagerSource(std.testing.allocator);
    defer std.testing.allocator.free(source);
    try checkSweepGate(std.testing.allocator, source);
}

// ---------------------------------------------------------------------------
// The guard's own behavior, on synthetic collector sources.
// ---------------------------------------------------------------------------

/// The shape the guard accepts: the gate exactly as P0-09 CP4 lands it.
const accepted_collector =
    \\const CompleteRootCoverageToken = enum { minted_by_root_coverage_complete };
    \\const CompleteRootCoverage = struct {
    \\    token: CompleteRootCoverageToken,
    \\};
    \\const RootCoverage = struct {
    \\    covered: u4 = 0,
    \\    fn complete(coverage: RootCoverage) ?CompleteRootCoverage {
    \\        if (coverage.covered != 0b1111) return null;
    \\        return .{ .token = .minted_by_root_coverage_complete };
    \\    }
    \\};
    \\fn collect(gc: *Gc, coverage: RootCoverage) void {
    \\    const proof = coverage.complete() orelse gc.refuse();
    \\    sweep(gc, proof);
    \\}
    \\fn sweep(gc: *Gc, proof: CompleteRootCoverage) void {
    \\    _ = proof;
    \\    sweepSlabs(gc);
    \\}
;

fn rejectedWith(expected: SweepGateError, source: []const u8) !void {
    try std.testing.expectError(expected, checkSweepGate(std.testing.allocator, source));
}

fn replaced(allocator: std.mem.Allocator, source: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    std.debug.assert(std.mem.count(u8, source, needle) == 1);
    return std.mem.replaceOwned(u8, allocator, source, needle, replacement);
}

test "P0-09 gc guard (self-test): the proof-carrying gate is accepted" {
    try checkSweepGate(std.testing.allocator, accepted_collector);
}

test "P0-09 gc guard (self-test): a proof built from a result location or undefined is rejected" {
    const allocator = std.testing.allocator;
    const empty_literal = try replaced(allocator, accepted_collector, "sweep(gc, proof);", "sweep(gc, .{});");
    defer allocator.free(empty_literal);
    try rejectedWith(SweepGateError.SweepCallProofNotFromComplete, empty_literal);

    const undefined_proof = try replaced(allocator, accepted_collector, "sweep(gc, proof);", "sweep(gc, undefined);");
    defer allocator.free(undefined_proof);
    try rejectedWith(SweepGateError.SweepCallProofNotFromComplete, undefined_proof);

    const unbound_proof = try replaced(allocator, accepted_collector, "const proof = coverage.complete() orelse gc.refuse();", "const proof = forgeProof();");
    defer allocator.free(unbound_proof);
    try rejectedWith(SweepGateError.SweepCallProofNotFromComplete, unbound_proof);
}

test "P0-09 gc guard (self-test): a second sweep call or definition is rejected" {
    const allocator = std.testing.allocator;
    const second_call = try replaced(allocator, accepted_collector, "    sweep(gc, proof);\n", "    sweep(gc, proof);\n    sweep(gc, proof);\n");
    defer allocator.free(second_call);
    try rejectedWith(SweepGateError.SweepCallCount, second_call);

    const second_definition = try std.mem.concat(allocator, u8, &.{ accepted_collector, "\nfn sweep(gc: *Gc) void { _ = gc; }\n" });
    defer allocator.free(second_definition);
    try rejectedWith(SweepGateError.SweepDefinitionCount, second_definition);

    // A longer identifier that merely contains `sweep` is not a sweep call.
    const longer_identifier = try std.mem.concat(allocator, u8, &.{ accepted_collector, "\nfn presweepStatistics(gc: *Gc) void { sweepSlabs(gc); }\n" });
    defer allocator.free(longer_identifier);
    try checkSweepGate(allocator, longer_identifier);
}

test "P0-09 gc guard (self-test): a defaulted or extra proof field is rejected" {
    const allocator = std.testing.allocator;
    const defaulted = try replaced(allocator, accepted_collector, "    token: CompleteRootCoverageToken,\n", "    token: CompleteRootCoverageToken = .minted_by_root_coverage_complete,\n");
    defer allocator.free(defaulted);
    try rejectedWith(SweepGateError.ProofFieldShape, defaulted);

    const extra_field = try replaced(allocator, accepted_collector, "    token: CompleteRootCoverageToken,\n", "    token: CompleteRootCoverageToken,\n    covered: u4,\n");
    defer allocator.free(extra_field);
    try rejectedWith(SweepGateError.ProofFieldShape, extra_field);
}

test "P0-09 gc guard (self-test): a proof named or minted outside complete is rejected" {
    const allocator = std.testing.allocator;
    const minted_elsewhere = try std.mem.concat(allocator, u8, &.{ accepted_collector, "\nfn forge() CompleteRootCoverage { return .{ .token = .minted_by_root_coverage_complete }; }\n" });
    defer allocator.free(minted_elsewhere);
    try rejectedWith(SweepGateError.TokenMemberUsedOutsideComplete, minted_elsewhere);

    const typed_undefined = try std.mem.concat(allocator, u8, &.{ accepted_collector, "\nvar forged: CompleteRootCoverage = undefined;\n" });
    defer allocator.free(typed_undefined);
    try rejectedWith(SweepGateError.ProofTypeNamedOutsideGate, typed_undefined);

    const zeroed = try std.mem.concat(allocator, u8, &.{ accepted_collector, "\nconst forged = std.mem.zeroes(CompleteRootCoverage);\n" });
    defer allocator.free(zeroed);
    try rejectedWith(SweepGateError.ProofTypeNamedOutsideGate, zeroed);

    const token_elsewhere = try std.mem.concat(allocator, u8, &.{ accepted_collector, "\nconst forged_token: CompleteRootCoverageToken = @enumFromInt(0);\n" });
    defer allocator.free(token_elsewhere);
    try rejectedWith(SweepGateError.TokenTypeNamedOutsideProof, token_elsewhere);
}
