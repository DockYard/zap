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

fn isIdentifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// The identifier token starting at `position`, or an empty slice when
/// `position` does not begin one.
fn identifierAt(source: []const u8, position: usize) []const u8 {
    if (position >= source.len or !isIdentifierByte(source[position])) return source[position..position];
    var end = position;
    while (end < source.len and isIdentifierByte(source[end])) end += 1;
    return source[position..end];
}

/// True when `name` is a caller-supplied collection index parameter, or a
/// local that TRANSITIVELY derives from one.
///
/// The seed set is the three parameter spellings the public List seams
/// take (`index`, `start`, `count`). The closure is then computed over
/// simple single-initializer bindings inside `source`: a
/// `const <name> = <expr>;` or `const <name>: <type> = <expr>;` whose
/// initializer mentions an already-tainted identifier makes `<name>`
/// tainted too.
///
/// This closes the laundering hole the critic demonstrated: the gate used
/// to require the narrowed argument to be LITERALLY the identifier
/// `index`/`start`/`count`, so the one-hop rename
///   `const requested = index;`
///   `const slot: u32 = @intCast(requested);`
/// reintroduced the exact pre-fix defect with the gate still green. The
/// property the gate must enforce is about the VALUE, not the spelling.
/// True when `initializer` establishes its value's range in the ORIGINAL
/// signed domain, which is precisely what makes a subsequent narrowing
/// legitimate under the P0-03 contract.
///
/// `std.math.clamp(value, 0, len)` yields a result provably within
/// `0..len` — the decision is made on the caller's full i64 and the
/// narrowing that follows is dominated by it, so the binding is no longer
/// an unvalidated caller value. `std.math.cast` is the checked narrowing
/// itself. Treating these as sanitizers is not a loophole: it is the
/// same "range decided in the original domain, then a dominated cast"
/// discipline the four approved seam helpers implement, just spelled with
/// a clamp instead of an early return — which is the correct shape for a
/// saturating seam like `String.slice`.
fn establishesRangeInOriginalDomain(initializer: []const u8) bool {
    const sanitizers = [_][]const u8{ "std.math.clamp(", "std.math.cast(" };
    for (sanitizers) |sanitizer| {
        if (std.mem.indexOf(u8, initializer, sanitizer) != null) return true;
    }
    return false;
}

/// True when, inside the enclosing function and BEFORE `narrow_position`,
/// the value `name` is range-decided in its original signed domain by an
/// explicit lower-bound (`name < 0`) and upper-bound (`name >=`) test.
///
/// This is the second legitimate spelling of the P0-03 discipline — the
/// early-return guard `checkedSlotIndex` uses, written inline:
///   `if (index < 0 or index >= @as(i64, @intCast(s.len))) return "";`
///   `const i: usize = @intCast(index);`
/// The comparison is on the caller's full i64 and the narrowing that
/// follows is dominated by it, so it is the correct shape, not a defect.
/// Requiring BOTH bounds is what keeps this from being a loophole: a
/// lone `> 0` test (the exact R4 `pad_leading` defect) does not satisfy
/// it, because it leaves the upper end of the caller's range unproven.
fn precededByOriginalDomainRangeGuard(source: []const u8, name: []const u8, narrow_position: usize) bool {
    // Scope the search to the enclosing function so a guard in a
    // neighbouring function cannot vouch for this narrowing.
    const function_start = if (std.mem.lastIndexOf(u8, source[0..narrow_position], " fn ")) |position|
        position
    else
        0;
    const region = source[function_start..narrow_position];

    var buffer: [128]u8 = undefined;
    const lower = std.fmt.bufPrint(&buffer, "{s} < 0", .{name}) catch return false;
    if (std.mem.indexOf(u8, region, lower) == null) return false;

    var upper_buffer: [128]u8 = undefined;
    const upper = std.fmt.bufPrint(&upper_buffer, "{s} >=", .{name}) catch return false;
    return std.mem.indexOf(u8, region, upper) != null;
}

fn derivesFromCallerIndex(source: []const u8, name: []const u8) bool {
    // The caller-supplied integer parameters of the public List and
    // String seams: element/byte indices, slice bounds, and counts.
    const seeds = [_][]const u8{ "index", "start", "count", "end", "total_len" };
    for (seeds) |seed| if (std.mem.eql(u8, name, seed)) return true;

    // Iterate to a fixpoint so multi-hop chains (a = index; b = a; c = b)
    // are caught, not just one hop.
    var tainted_storage: [64][]const u8 = undefined;
    var tainted_count: usize = 0;
    for (seeds) |seed| {
        tainted_storage[tainted_count] = seed;
        tainted_count += 1;
    }

    var changed = true;
    while (changed) {
        changed = false;
        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, source, search_from, "const ")) |declaration_start| {
            search_from = declaration_start + "const ".len;
            const bound_name = identifierAt(source, search_from);
            if (bound_name.len == 0) continue;
            // The initializer runs from the `=` to the statement's `;`.
            const assign = std.mem.indexOfPos(u8, source, search_from, "=") orelse continue;
            const terminator = std.mem.indexOfPos(u8, source, assign, ";") orelse continue;
            // Guard against running past the statement into the next one.
            if (std.mem.indexOfPos(u8, source[0..assign], search_from, ";") != null) continue;
            const initializer = source[assign + 1 .. terminator];

            var already_tainted = false;
            for (tainted_storage[0..tainted_count]) |existing| {
                if (std.mem.eql(u8, existing, bound_name)) already_tainted = true;
            }
            if (already_tainted) continue;

            // Does the initializer mention a tainted identifier as a
            // WHOLE token (so `indexed` never counts as `index`)?
            var mentions_tainted = false;
            var scan: usize = 0;
            while (scan < initializer.len) {
                if (!isIdentifierByte(initializer[scan])) {
                    scan += 1;
                    continue;
                }
                const token = identifierAt(initializer, scan);
                scan += token.len;
                for (tainted_storage[0..tainted_count]) |existing| {
                    if (std.mem.eql(u8, token, existing)) mentions_tainted = true;
                }
            }
            if (!mentions_tainted) continue;
            // A binding whose initializer decides the range in the
            // original signed domain is no longer an unvalidated caller
            // value — the taint stops here, and narrowing it is exactly
            // the approved discipline rather than a violation.
            if (establishesRangeInOriginalDomain(initializer)) continue;

            if (tainted_count == tainted_storage.len) continue;
            tainted_storage[tainted_count] = bound_name;
            tainted_count += 1;
            changed = true;
            if (std.mem.eql(u8, bound_name, name)) return true;
        }
    }

    for (tainted_storage[0..tainted_count]) |existing| {
        if (std.mem.eql(u8, existing, name)) return true;
    }
    return false;
}

/// Structural narrowing probe: returns the first source position where a
/// caller-supplied collection index value is narrowed by `@intCast` or
/// `@truncate` — regardless of the receiving variable's name, spacing,
/// statement shape, or how many renaming hops separate the narrowed local
/// from the parameter it derives from. The ONLY legal narrowing of these
/// values is the checked `std.math.cast` inside the approved seam
/// helpers, which never uses either spelling.
fn findUnvalidatedNarrowing(source: []const u8) ?usize {
    const narrowers = [_][]const u8{ "@intCast", "@truncate" };
    for (narrowers) |narrower| {
        var search_from: usize = 0;
        while (std.mem.indexOfPos(u8, source, search_from, narrower)) |narrow_pos| {
            // Skip whitespace between the narrowing builtin and its open paren.
            var paren_pos = narrow_pos + narrower.len;
            while (paren_pos < source.len and (source[paren_pos] == ' ' or source[paren_pos] == '\n' or source[paren_pos] == '\t')) paren_pos += 1;
            if (paren_pos >= source.len or source[paren_pos] != '(') {
                search_from = paren_pos;
                continue;
            }
            paren_pos += 1;
            while (paren_pos < source.len and (source[paren_pos] == ' ' or source[paren_pos] == '\n' or source[paren_pos] == '\t')) paren_pos += 1;

            const argument = identifierAt(source, paren_pos);
            if (argument.len != 0) {
                // The identifier must be the COMPLETE argument: the next
                // non-space byte must be ')' (a single-token cast), never
                // a longer expression.
                var close_pos = paren_pos + argument.len;
                while (close_pos < source.len and (source[close_pos] == ' ' or source[close_pos] == '\n' or source[close_pos] == '\t')) close_pos += 1;
                if (close_pos < source.len and source[close_pos] == ')' and
                    derivesFromCallerIndex(source, argument) and
                    !precededByOriginalDomainRangeGuard(source, argument, narrow_pos)) return narrow_pos;
            }
            search_from = paren_pos;
        }
    }
    return null;
}

/// The `pub fn List(comptime T: type) type` body — the seam the original-
/// domain contract covers. Sibling types (Blob, Map, Env) are audited
/// under their own guards; loop variables named `index` outside List are
/// not caller-supplied collection indices.
fn listTypeBody(source: []const u8) []const u8 {
    return regionBetween(source, "pub fn List(comptime T: type) type {", "pub fn ListIter(comptime T: type) type {");
}

/// The `pub const String = struct` body — the region the SECOND scan
/// window is drawn from.
///
/// R4 found the P0-03 defect shape alive in `String.pad_leading` /
/// `pad_trailing` (a bare `@intCast` of the caller's i64 `total_len`
/// guarded only by `> 0`) after the List seams were fixed, because the
/// gate only ever looked inside `List(T)`. A one-time audit does not
/// prevent recurrence; a standing barrier does.
fn stringTypeBody(source: []const u8) []const u8 {
    return regionBetween(source, "pub const String = struct {", "pub const Backtrace = extern struct {");
}

/// The body of the function whose declaration begins with `signature`,
/// delimited by brace matching from the signature's opening `{`.
///
/// The String window is drawn per-seam rather than over the whole struct
/// because the four index-taking seams are the ones under the P0-03
/// original-domain contract. Sibling members with their own audited size
/// disciplines — `repeat_string`, whose count is decided by the checked
/// `repeatStringSize` (audit runtime-2--02) — are covered by their own
/// guards, and folding them into this window would force this gate to
/// grow a recognizer per unrelated discipline. Every recognizer is a
/// potential loophole, so the window is kept to exactly the seams the
/// contract names.
fn functionBody(source: []const u8, signature: []const u8) []const u8 {
    const signature_start = std.mem.indexOf(u8, source, signature) orelse return "";
    var position = std.mem.indexOfScalarPos(u8, source, signature_start, '{') orelse return "";
    const body_start = position;
    var depth: usize = 0;
    while (position < source.len) : (position += 1) {
        if (source[position] == '{') depth += 1;
        if (source[position] == '}') {
            depth -= 1;
            if (depth == 0) return source[body_start .. position + 1];
        }
    }
    return "";
}

fn regionBetween(source: []const u8, open_marker: []const u8, close_marker: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, source, open_marker) orelse return source;
    const end = std.mem.indexOfPos(u8, source, start, close_marker) orelse source.len;
    return source[start..end];
}

test "P0-03: no unvalidated narrowing of a caller-supplied index identifier in List(T)" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // Structural property (spec design point 6): ANY @intCast/@truncate of
    // a caller-supplied index/start/count identifier is forbidden inside
    // the List(T) type body — the four checked helpers' std.math.cast is
    // the single narrowing path. Variable names and formatting are
    // irrelevant.
    const list_source = listTypeBody(runtime_source);
    if (findUnvalidatedNarrowing(list_source)) |position| {
        std.debug.print(
            "\nP0-03 narrowing gate: unvalidated narrowing of a caller-supplied identifier inside List(T) at body byte {d}: {s}\n",
            .{ position, list_source[position .. position + 48] },
        );
        return error.ForbiddenNarrowing;
    }
}

test "P0-03: the structural gate trips on a planted renamed narrowing site" {
    // The gate must catch a differently-named unvalidated narrowing — the
    // pre-fix literals (`const slot: u32 = ...`) were only the historical
    // instances, not the property.
    const planted_samples = [_][]const u8{
        "const position: u32 = @intCast(index);",
        "const ix = @intCast(start);",
        "const n: u32 = @truncate(count);",
        "const slot: u32 = @intCast( index );",
        "const first = @intCast(\n\tstart\n);",
        // LAUNDERING: one rename hop between the parameter and the
        // narrowing. The gate used to match only the literal identifier,
        // so this reintroduced the pre-fix defect while staying green.
        "const requested = index;\nconst slot: u32 = @intCast(requested);",
        // ...and the same laundering across several hops.
        "const a = index;\nconst b = a;\nconst slot: u32 = @truncate(b);",
        // ...and through arithmetic, which still carries the caller's
        // unvalidated magnitude into the narrowing.
        "const scaled = index * 2;\nconst slot: u32 = @intCast(scaled);",
        // The EXACT R4 `pad_leading` defect: a lone positivity test
        // leaves the upper end of the caller's range unproven, so the
        // narrowing can still truncate. A one-sided guard must NOT
        // satisfy the range-guard recognizer.
        " fn pad(total_len: i64) void {\n  if (total_len > 0) {\n    const target: usize = @intCast(total_len);\n  }\n}",
    };
    for (planted_samples) |sample| {
        try std.testing.expect(findUnvalidatedNarrowing(sample) != null);
    }

    // Negative controls: the checked helper shape and unrelated casts must
    // pass — the gate is not a blanket ban on narrowing.
    const allowed_samples = [_][]const u8{
        "const slot = std.math.cast(u32, index) orelse return error.OutOfRange;",
        "const other: u32 = @intCast(len);",
        "const wide: i64 = @intCast(countdown);",
        "const slot: u32 = @intCast(index + 1);",
        "const named: u32 = @intCast(indexed);",
        // A local derived from something OTHER than a caller index is
        // still freely narrowable — taint must not leak to every binding.
        "const capacity = v.cap;\nconst slot: u32 = @intCast(capacity);",
        // The saturating-seam shape: the range is decided on the caller's
        // full i64 by `std.math.clamp`, so the narrowing that follows is
        // dominated by it. This is `String.slice`'s actual discipline.
        "const clamped = std.math.clamp(start, 0, len);\nconst s_start: usize = @intCast(clamped);",
        // The inline early-return guard shape: BOTH bounds decided on the
        // caller's full i64 before the narrowing. This is
        // `String.byte_at`'s actual discipline.
        " fn byte_at(s: []const u8, index: i64) []const u8 {\n  if (index < 0 or index >= @as(i64, @intCast(s.len))) return \"\";\n  const i: usize = @intCast(index);\n}",
    };
    for (allowed_samples) |sample| {
        try std.testing.expect(findUnvalidatedNarrowing(sample) == null);
    }
}

test "P0-03: no unvalidated narrowing of a caller-supplied index identifier in String" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // R4 regression barrier. `String.pad_leading`/`pad_trailing` narrowed
    // the caller's i64 `total_len` with a bare `@intCast` guarded only by
    // `> 0` — the P0-03 defect shape, surviving in a sibling seam because
    // the gate only scanned `List(T)`. `String.slice` and `byte_at` take
    // caller-supplied `start`/`index` through the same public surface.
    // This window keeps all four under the standing structural rule.
    const string_source = stringTypeBody(runtime_source);
    // The region must actually be the String struct — an empty or
    // mis-anchored slice would make this test vacuously green.
    try std.testing.expect(string_source.len > 1024);

    const guarded_seams = [_][]const u8{
        "pub fn pad_leading(",
        "pub fn pad_trailing(",
        "pub fn slice(",
        "pub fn byte_at(",
    };
    for (guarded_seams) |signature| {
        const body = functionBody(string_source, signature);
        // A signature that no longer resolves (renamed, moved, or the
        // brace scan failing) must FAIL rather than silently scanning
        // nothing — otherwise the barrier evaporates on the next rename.
        if (body.len == 0) {
            std.debug.print("\nP0-03 narrowing gate: String seam `{s}` not found — the scan window is stale\n", .{signature});
            return error.SeamNotFound;
        }
        if (findUnvalidatedNarrowing(body)) |position| {
            std.debug.print(
                "\nP0-03 narrowing gate: unvalidated narrowing of a caller-supplied value inside `{s}` at body byte {d}: {s}\n",
                .{ signature, position, body[position..@min(position + 48, body.len)] },
            );
            return error.ForbiddenNarrowing;
        }
    }
}

test "P0-03: List.pop shares the canonical empty-receiver contract with get and set" {
    const allocator = std.testing.allocator;
    const runtime_source = try readRuntimeSource(allocator);
    defer allocator.free(runtime_source);

    // Critic fix R6 (pop sibling adjudication). `pop` and
    // `pop_owned_unchecked` used to begin
    // `vec orelse @panic("List.pop: null list")` and then
    // `if (view.len == 0) @panic(...)`, so the empty receiver kept a
    // divergent failure shape from `get`/`set` AND the two entry points
    // disagreed with one another — the R2 defect surviving in a sibling
    // seam. Both now take View.fromOptional + checkedSlotIndex.
    const forbidden = [_][]const u8{
        "@panic(\"List.pop: null list\")",
        "@panic(\"List.pop: empty list\")",
        "@panic(\"List.pop_owned_unchecked: null list\")",
        "@panic(\"List.pop_owned_unchecked: empty list\")",
    };
    for (forbidden) |shape| {
        try std.testing.expect(std.mem.indexOf(u8, runtime_source, shape) == null);
    }

    // Both entry points raise the IDENTICAL canonical message, so the
    // compile-time rewriteUncheckedUniquenessSites swap
    // (List.pop -> pop_owned_unchecked at proven-unique sites) stays
    // observationally invisible — the same discipline `set` follows.
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, runtime_source, "Kernel.raise_with_kind(\"index_error\", \"List.pop: empty list\")"),
    );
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
