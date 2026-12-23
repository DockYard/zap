//! Standing drift gate between SHIPPED MEASUREMENT TABLES and the
//! ARTIFACT they cite.
//!
//! ## What this guards
//!
//! `src/runtime/concurrency/stack_pool.zig` publishes the P0-14 stack
//! residency measurement TWICE — once in the module doc and once on
//! `DECOMMIT_HOT_RESERVE` — as delimited `BEGIN P0-14 RESIDENCY TABLE` /
//! `END P0-14 RESIDENCY TABLE` blocks. Both derive from
//! `docs/security-remediation/evidence/p0-14/rss-adjudication.txt`, the
//! committed artifact of the measurement runs.
//!
//! Every such block in an audited source file must agree, cell for cell,
//! with the RANGE (min..max over runs) of the artifact's own
//! SHIPPING-median column at that point. A range is what the doc tables
//! state, because the arm is quantized within a run and the only
//! dispersion left to publish is cross-run: a single figure there would
//! be one run's value promoted to a settled magnitude.
//!
//! ## Why this exists
//!
//! P0-14 round 8 regenerated the artifact from three fresh runs of the
//! corrected harness and did not touch `stack_pool.zig`. Both tables kept
//! round-6 figures. They drifted from the artifact and from EACH OTHER:
//! at the 1 MiB stack with a working set of 8 one said 1196056 B and the
//! other said 1212464 B. Both numbers were real — they are the two ends
//! of the cross-run range — and each was published as a settled point, so
//! a reader comparing them could only conclude that one was a typo. The
//! code was right and the published number was wrong, which is the worse
//! half: a reader trusts the artifact and has no way to tell a stale
//! figure from a sound one. Nothing in the tree read the artifact before
//! this gate, so the next regeneration would have re-broken the same
//! tables.
//!
//! The security-remediation ledger (`docs/security-remediation/ledger.json`)
//! was retired on 2026-12-15. The ledger-reading half of this gate (the
//! retained-bytes table and prose-figure rules) retired with it; the
//! artifact <-> source-table checks are what remain.
//!
//! ## Why a text parse of the source
//!
//! The doc tables live in `//!` and `///` comments, so there is nothing
//! structured to read — the table IS text, and the gate parses the same
//! characters a human reads. That is deliberate: a gate that compared
//! some machine-readable side-copy would let the prose table drift while
//! passing. The delimiters exist so the parse is exact rather than
//! heuristic, and an unparseable row inside a delimited block FAILS
//! rather than being skipped, so a table cannot escape the gate by being
//! malformed.

const std = @import("std");

/// The artifact every audited table cites.
const artifact_path = "docs/security-remediation/evidence/p0-14/rss-adjudication.txt";

/// The file name each table's BEGIN marker must name, so a table cannot
/// cite one artifact and be checked against another.
const artifact_basename = "rss-adjudication.txt";

/// Source files whose delimited residency tables are audited. Adding a
/// third publication of the same measurement means adding it here; a
/// table with the delimiters in a file NOT listed is invisible to the
/// gate, which is why the non-vacuity floor below pins the count of
/// tables actually swept.
const audited_source_paths = [_][]const u8{
    "src/runtime/concurrency/stack_pool.zig",
};

/// Both source tables plus their two columns: 2 tables x 8 rows x 2
/// columns. The floor is a non-vacuity check — a parse that silently
/// matched nothing would report a clean pass over an empty sweep, which
/// is the exact failure mode round 6 found in a measurement harness.
const minimum_audited_source_tables = 2;

const table_begin_marker = "BEGIN P0-14 RESIDENCY TABLE";
const table_end_marker = "END P0-14 RESIDENCY TABLE";

const read_limit = 8 * 1024 * 1024;

/// The column labels a doc table may use, and the stack size in bytes
/// each one names. An unknown label fails the parse rather than being
/// skipped: a column the gate cannot map is a column it cannot check.
const ColumnLabel = struct {
    text: []const u8,
    usable_bytes: u64,
};

const known_column_labels = [_]ColumnLabel{
    .{ .text = "256 KiB stack", .usable_bytes = 262144 },
    .{ .text = "1 MiB stack", .usable_bytes = 1048576 },
};

/// One measured point of the artifact, across every run that published
/// it.
const ArtifactPoint = struct {
    usable_bytes: u64,
    working_set: u64,
    /// The SHIPPING-median column, one entry per run, in run order.
    medians: std.ArrayListUnmanaged(u64),

    fn minimum(point: ArtifactPoint) u64 {
        var value = point.medians.items[0];
        for (point.medians.items[1..]) |candidate| value = @min(value, candidate);
        return value;
    }

    fn maximum(point: ArtifactPoint) u64 {
        var value = point.medians.items[0];
        for (point.medians.items[1..]) |candidate| value = @max(value, candidate);
        return value;
    }
};

const Artifact = struct {
    points: std.ArrayListUnmanaged(ArtifactPoint),
    /// How many runs the file published. Every point must carry exactly
    /// this many medians, or the artifact is internally inconsistent and
    /// no reduction over it means anything.
    run_count: usize,

    fn deinit(artifact: *Artifact, allocator: std.mem.Allocator) void {
        for (artifact.points.items) |*point| point.medians.deinit(allocator);
        artifact.points.deinit(allocator);
    }

    fn find(artifact: Artifact, usable_bytes: u64, working_set: u64) ?ArtifactPoint {
        for (artifact.points.items) |point| {
            if (point.usable_bytes == usable_bytes and point.working_set == working_set) return point;
        }
        return null;
    }
};

/// The artifact's sweep header, whose column ORDER this gate depends on.
/// Pinning the header text means a harness that reorders or renames a
/// column fails here loudly instead of having the gate silently read the
/// wrong one and compare nonsense.
const expected_sweep_header_fragments = [_][]const u8{
    "stack size",
    "working set",
    "W0 bytes",
    "PROBED bytes",
    "SHIPPING med",
    "min",
    "max",
    "MODEL",
    "decommits",
    "residual",
    "quanta",
};

const sweep_column_count = 11;
const sweep_stack_size_column = 0;
const sweep_working_set_column = 1;
const sweep_shipping_median_column = 4;

fn readBuildRootFile(allocator: std.mem.Allocator, relative_path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        std.Options.debug_io,
        relative_path,
        allocator,
        .limited(read_limit),
    );
}

/// True when `line` is the artifact's sweep column header, verified
/// against every expected fragment IN ORDER.
fn isSweepHeader(line: []const u8) bool {
    var cursor: usize = 0;
    for (expected_sweep_header_fragments) |fragment| {
        const found = std.mem.indexOfPos(u8, line, cursor, fragment) orelse return false;
        cursor = found + fragment.len;
    }
    return true;
}

/// Parse the artifact's per-run sweep tables.
///
/// Every run in the file republishes the whole 16-point sweep, so a
/// point accumulates one median per run and the reductions above are
/// taken over those. The parse is strict: a line inside a sweep table
/// that has the right column count but an unparseable field fails,
/// because a row the gate cannot read is a row it cannot check.
fn parseArtifact(allocator: std.mem.Allocator, text: []const u8) !Artifact {
    var artifact: Artifact = .{ .points = .empty, .run_count = 0 };
    errdefer artifact.deinit(allocator);

    var header_count: usize = 0;
    var in_sweep_table = false;
    var line_iterator = std.mem.splitScalar(u8, text, '\n');
    while (line_iterator.next()) |line| {
        if (isSweepHeader(line)) {
            header_count += 1;
            in_sweep_table = true;
            continue;
        }
        if (!in_sweep_table) continue;

        var field_iterator = std.mem.tokenizeAny(u8, line, " \t\r");
        var fields: [sweep_column_count][]const u8 = undefined;
        var field_count: usize = 0;
        while (field_iterator.next()) |field| : (field_count += 1) {
            if (field_count == sweep_column_count) {
                field_count += 1;
                break;
            }
            fields[field_count] = field;
        }
        if (field_count != sweep_column_count) {
            // The table ended: a blank line, or the envelope block that
            // follows it. Anything with a different shape is not a row.
            in_sweep_table = false;
            continue;
        }

        const usable_bytes = std.fmt.parseInt(u64, fields[sweep_stack_size_column], 10) catch {
            in_sweep_table = false;
            continue;
        };
        const working_set = try std.fmt.parseInt(u64, fields[sweep_working_set_column], 10);
        const shipping_median = try std.fmt.parseInt(u64, fields[sweep_shipping_median_column], 10);

        for (artifact.points.items) |*point| {
            if (point.usable_bytes == usable_bytes and point.working_set == working_set) {
                try point.medians.append(allocator, shipping_median);
                break;
            }
        } else {
            var medians: std.ArrayListUnmanaged(u64) = .empty;
            errdefer medians.deinit(allocator);
            try medians.append(allocator, shipping_median);
            try artifact.points.append(allocator, .{
                .usable_bytes = usable_bytes,
                .working_set = working_set,
                .medians = medians,
            });
        }
    }

    artifact.run_count = header_count;
    return artifact;
}

/// One cell of a shipped doc table: the range it publishes at a point.
/// `low == high` is a single-figure cell, which is legitimate exactly
/// when every run agreed.
const DocCell = struct {
    usable_bytes: u64,
    working_set: u64,
    low: u64,
    high: u64,
    source_path: []const u8,
    line_number: usize,
};

const DocTables = struct {
    cells: std.ArrayListUnmanaged(DocCell),
    table_count: usize,

    fn deinit(tables: *DocTables, allocator: std.mem.Allocator) void {
        tables.cells.deinit(allocator);
    }
};

/// Strip a Zig doc-comment prefix (`//!` or `///`) and surrounding
/// whitespace, so the table body reads the same whether it documents a
/// module or a declaration.
fn stripDocPrefix(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "//!")) return std.mem.trim(u8, trimmed[3..], " \t\r");
    if (std.mem.startsWith(u8, trimmed, "///")) return std.mem.trim(u8, trimmed[3..], " \t\r");
    return trimmed;
}

/// `1196056-1212464` -> {1196056, 1212464}; `540696` -> {540696, 540696}.
fn parseCellRange(text: []const u8) !struct { low: u64, high: u64 } {
    if (std.mem.indexOfScalar(u8, text, '-')) |separator| {
        const low = try std.fmt.parseInt(u64, text[0..separator], 10);
        const high = try std.fmt.parseInt(u64, text[separator + 1 ..], 10);
        if (low > high) return error.DocTableRangeInverted;
        return .{ .low = low, .high = high };
    }
    const value = try std.fmt.parseInt(u64, text, 10);
    return .{ .low = value, .high = value };
}

/// Read the column layout from a table's header row, in the order the
/// labels appear. An unrecognised column fails the parse.
fn parseColumnLayout(header: []const u8, columns: *std.ArrayListUnmanaged(u64), allocator: std.mem.Allocator) !void {
    if (!std.mem.startsWith(u8, header, "working set")) return error.DocTableHeaderMalformed;
    var cursor: usize = "working set".len;
    while (cursor < header.len) {
        var best_index: ?usize = null;
        var best_position: usize = std.math.maxInt(usize);
        for (known_column_labels, 0..) |label, index| {
            const position = std.mem.indexOfPos(u8, header, cursor, label.text) orelse continue;
            if (position < best_position) {
                best_position = position;
                best_index = index;
            }
        }
        const index = best_index orelse break;
        try columns.append(allocator, known_column_labels[index].usable_bytes);
        cursor = best_position + known_column_labels[index].text.len;
    }
    if (columns.items.len == 0) return error.DocTableHasNoKnownColumn;
    // Every non-space character after the header's label run must belong
    // to a label the gate mapped; a trailing unknown column would
    // otherwise be silently unchecked.
    const remainder = std.mem.trim(u8, header[cursor..], " \t\r");
    if (remainder.len != 0) return error.DocTableHasUnknownColumn;
}

/// Parse every delimited residency table in one source file.
///
/// THE RULE FOR THE ROWS: a row is `<working set>` followed by one
/// `<figure> B` per column, where a figure is either a single value or a
/// `low-high` range. Every field is mandatory — the `B` unit included —
/// so a row that lost a column, gained one, or dropped its unit fails
/// the parse instead of being skipped as "not a row". Inside the
/// delimiters, unparseable IS a failure; that is what the delimiters buy
/// over a heuristic scan.
fn parseDocTables(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    text: []const u8,
    tables: *DocTables,
) !void {
    var line_number: usize = 0;
    var line_iterator = std.mem.splitScalar(u8, text, '\n');
    var columns: std.ArrayListUnmanaged(u64) = .empty;
    defer columns.deinit(allocator);

    var state: enum { outside, expect_header, in_rows } = .outside;
    while (line_iterator.next()) |raw_line| {
        line_number += 1;
        const line = stripDocPrefix(raw_line);

        switch (state) {
            .outside => {
                if (std.mem.indexOf(u8, line, table_begin_marker) == null) continue;
                // The marker names the artifact the table is derived
                // from. A table citing something else is not this gate's
                // subject, and silently checking it against this
                // artifact would be worse than not checking it.
                if (std.mem.indexOf(u8, line, artifact_basename) == null) {
                    return error.DocTableCitesUnknownArtifact;
                }
                columns.clearRetainingCapacity();
                state = .expect_header;
            },
            .expect_header => {
                try parseColumnLayout(line, &columns, allocator);
                state = .in_rows;
            },
            .in_rows => {
                if (std.mem.indexOf(u8, line, table_end_marker) != null) {
                    tables.table_count += 1;
                    state = .outside;
                    continue;
                }
                var field_iterator = std.mem.tokenizeAny(u8, line, " \t\r");
                const working_set_text = field_iterator.next() orelse return error.DocTableRowMalformed;
                const working_set = std.fmt.parseInt(u64, working_set_text, 10) catch
                    return error.DocTableRowMalformed;
                for (columns.items) |usable_bytes| {
                    const figure_text = field_iterator.next() orelse return error.DocTableRowMalformed;
                    const unit_text = field_iterator.next() orelse return error.DocTableRowMalformed;
                    if (!std.mem.eql(u8, unit_text, "B")) return error.DocTableRowMissingUnit;
                    const range = try parseCellRange(figure_text);
                    try tables.cells.append(allocator, .{
                        .usable_bytes = usable_bytes,
                        .working_set = working_set,
                        .low = range.low,
                        .high = range.high,
                        .source_path = source_path,
                        .line_number = line_number,
                    });
                }
                if (field_iterator.next() != null) return error.DocTableRowHasExtraColumn;
            },
        }
    }
    if (state != .outside) return error.DocTableUnterminated;
}

/// A published figure that disagrees with the artifact, named precisely
/// enough that a maintainer can go and fix the right line.
const Drift = struct {
    where: []const u8,
    usable_bytes: u64,
    working_set: u64,
    published_low: u64,
    published_high: u64,
    measured_low: u64,
    measured_high: u64,
};

fn reportDrifts(drifts: []const Drift) void {
    std.debug.print(
        "\nP0-14 DOC MEASUREMENT DRIFT: {d} published figure(s) disagree with\n" ++
            "{s}. A shipped table that no longer matches the artifact it cites is\n" ++
            "a stale number a reader cannot tell from a sound one. Re-derive the\n" ++
            "table from the artifact, or regenerate the artifact and re-derive the\n" ++
            "table IN THE SAME COMMIT.\n",
        .{ drifts.len, artifact_path },
    );
    for (drifts) |drift| {
        std.debug.print(
            "  {s}: usable={d} ws={d} published {d}-{d}, measured {d}-{d}\n",
            .{
                drift.where,
                drift.usable_bytes,
                drift.working_set,
                drift.published_low,
                drift.published_high,
                drift.measured_low,
                drift.measured_high,
            },
        );
    }
}

/// THE SOURCE-TABLE RULE, in exactly one place.
///
/// Both the standing cell and the planted-drift cell call this, so that a
/// mutation cell that re-implements the comparison verifies the
/// specification and leaves the shipped code path unguarded.
fn auditDocTablesAgainstArtifact(
    allocator: std.mem.Allocator,
    tables: DocTables,
    artifact: Artifact,
    drifts: *std.ArrayListUnmanaged(Drift),
) !void {
    for (tables.cells.items) |cell| {
        const point = artifact.find(cell.usable_bytes, cell.working_set) orelse
            return error.DocTableCitesUnmeasuredPoint;
        const measured_low = point.minimum();
        const measured_high = point.maximum();
        if (cell.low != measured_low or cell.high != measured_high) {
            try drifts.append(allocator, .{
                .where = cell.source_path,
                .usable_bytes = cell.usable_bytes,
                .working_set = cell.working_set,
                .published_low = cell.low,
                .published_high = cell.high,
                .measured_low = measured_low,
                .measured_high = measured_high,
            });
        }
    }
}

test "doc tables: every shipped residency table matches the artifact it cites" {
    const allocator = std.testing.allocator;

    const artifact_text = readBuildRootFile(allocator, artifact_path) catch |err| {
        std.debug.print(
            "\nP0-14 DOC MEASUREMENT DRIFT: cannot read {s} ({s}). A gate that cannot\n" ++
                "find its subject must fail rather than pass.\n",
            .{ artifact_path, @errorName(err) },
        );
        return err;
    };
    defer allocator.free(artifact_text);

    var artifact = try parseArtifact(allocator, artifact_text);
    defer artifact.deinit(allocator);

    // NON-VACUITY on the artifact side. Sixteen swept points, an odd
    // number of runs (so the median of medians is defined), and every
    // point carrying one median per run.
    try std.testing.expectEqual(@as(usize, 16), artifact.points.items.len);
    try std.testing.expect(artifact.run_count >= 3);
    try std.testing.expect(artifact.run_count % 2 == 1);
    for (artifact.points.items) |point| {
        try std.testing.expectEqual(artifact.run_count, point.medians.items.len);
    }

    var tables: DocTables = .{ .cells = .empty, .table_count = 0 };
    defer tables.deinit(allocator);

    var owned_sources: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned_sources.items) |text| allocator.free(text);
        owned_sources.deinit(allocator);
    }

    for (audited_source_paths) |source_path| {
        const source_text = readBuildRootFile(allocator, source_path) catch |err| {
            std.debug.print(
                "\nP0-14 DOC MEASUREMENT DRIFT: cannot read audited source {s} ({s}).\n",
                .{ source_path, @errorName(err) },
            );
            return err;
        };
        try owned_sources.append(allocator, source_text);
        try parseDocTables(allocator, source_path, source_text, &tables);
    }

    // NON-VACUITY on the doc side. Round 8 drifted TWO tables in one
    // file; a gate that found zero of them would pass silently and be
    // exactly as useful as the review that missed them.
    try std.testing.expect(tables.table_count >= minimum_audited_source_tables);
    try std.testing.expectEqual(
        tables.table_count * artifact.points.items.len,
        tables.cells.items.len,
    );

    var drifts: std.ArrayListUnmanaged(Drift) = .empty;
    defer drifts.deinit(allocator);
    try auditDocTablesAgainstArtifact(allocator, tables, artifact, &drifts);

    if (drifts.items.len != 0) {
        reportDrifts(drifts.items);
        return error.DocMeasurementDrift;
    }
}


test "doc drift: a planted drift in a doc table is caught by the shipped audit" {
    // MUTATION CHECK, THROUGH THE GATE'S OWN PARSE AND COMPARISON.
    // The standing cell passes when the tree is clean and would pass
    // identically if the comparison were inverted, if the range ends were
    // swapped, or if the row parse silently skipped cells. Feeding a
    // planted document through the SAME functions is what proves the
    // rule has teeth.
    const allocator = std.testing.allocator;

    // Two runs of a two-point sweep, in the artifact's own format,
    // including the header the parser pins.
    const planted_artifact =
        \\  stack size   working set        W0 bytes   PROBED bytes   SHIPPING med      min      max      MODEL   decommits    residual  quanta
        \\      262144             1           16384         262144         262144   262144   262144     278528           0       -16384    -1.00
        \\      262144             2           32768         524288         524288   524288   524288     557056           0       -32768    -2.00
        \\
        \\  stack size   working set        W0 bytes   PROBED bytes   SHIPPING med      min      max      MODEL   decommits    residual  quanta
        \\      262144             1           16384         262144         262144   262144   262144     278528           0       -16384    -1.00
        \\      262144             2           32768         540696         540696   540696   540696     557056           0       -16360    -1.00
        \\
    ;

    var artifact = try parseArtifact(allocator, planted_artifact);
    defer artifact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), artifact.points.items.len);
    try std.testing.expectEqual(@as(usize, 2), artifact.run_count);

    // ws=1 agrees across runs (a single-figure cell); ws=2 does not, so
    // its honest publication is the range 524288-540696. The planted doc
    // states the LOW end as a settled point — the exact shape of the
    // round-8 defect.
    const planted_doc =
        \\//! BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
        \\//! working set   256 KiB stack
        \\//!           1   262144 B
        \\//!           2   524288 B
        \\//! END P0-14 RESIDENCY TABLE
    ;

    var tables: DocTables = .{ .cells = .empty, .table_count = 0 };
    defer tables.deinit(allocator);
    try parseDocTables(allocator, "planted.zig", planted_doc, &tables);
    try std.testing.expectEqual(@as(usize, 1), tables.table_count);
    try std.testing.expectEqual(@as(usize, 2), tables.cells.items.len);

    var drifts: std.ArrayListUnmanaged(Drift) = .empty;
    defer drifts.deinit(allocator);
    try auditDocTablesAgainstArtifact(allocator, tables, artifact, &drifts);

    // Exactly the under-stated cell is caught, and it is caught for the
    // RIGHT reason: the published range's high end is below the measured
    // one. Checking only the count would pass a gate that flagged the
    // wrong row.
    try std.testing.expectEqual(@as(usize, 1), drifts.items.len);
    try std.testing.expectEqual(@as(u64, 2), drifts.items[0].working_set);
    try std.testing.expectEqual(@as(u64, 524288), drifts.items[0].published_high);
    try std.testing.expectEqual(@as(u64, 524288), drifts.items[0].measured_low);
    try std.testing.expectEqual(@as(u64, 540696), drifts.items[0].measured_high);

    // And the corrected table — the range — passes through the same
    // audit. A gate that failed both ways would be unusable.
    const corrected_doc =
        \\//! BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
        \\//! working set   256 KiB stack
        \\//!           1   262144 B
        \\//!           2   524288-540696 B
        \\//! END P0-14 RESIDENCY TABLE
    ;
    var corrected_tables: DocTables = .{ .cells = .empty, .table_count = 0 };
    defer corrected_tables.deinit(allocator);
    try parseDocTables(allocator, "planted.zig", corrected_doc, &corrected_tables);

    var corrected_drifts: std.ArrayListUnmanaged(Drift) = .empty;
    defer corrected_drifts.deinit(allocator);
    try auditDocTablesAgainstArtifact(allocator, corrected_tables, artifact, &corrected_drifts);
    try std.testing.expectEqual(@as(usize, 0), corrected_drifts.items.len);
}

test "doc drift: two tables that agree with each other but not the artifact both fail" {
    // The round-8 defect had a second shape the cell above does not
    // cover: the two tables in `stack_pool.zig` CONTRADICTED each other,
    // and a gate that only cross-checked the shipped tables against one
    // another would have caught that pair while passing two tables that
    // agreed on the same stale figure. The artifact is the authority, so
    // internal agreement earns nothing.
    const allocator = std.testing.allocator;

    const planted_artifact =
        \\  stack size   working set        W0 bytes   PROBED bytes   SHIPPING med      min      max      MODEL   decommits    residual  quanta
        \\     1048576             8           98352        2326576        1212464  1212464  1212464    1179648           6       +32816     2.00
        \\
        \\  stack size   working set        W0 bytes   PROBED bytes   SHIPPING med      min      max      MODEL   decommits    residual  quanta
        \\     1048576             8           81944        2310168        1196056  1196056  1196056    1179648           6       +16408     1.00
        \\
    ;
    var artifact = try parseArtifact(allocator, planted_artifact);
    defer artifact.deinit(allocator);

    const agreeing_but_stale =
        \\/// BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
        \\/// working set   1 MiB stack
        \\///           8   1196056 B
        \\/// END P0-14 RESIDENCY TABLE
        \\
        \\//! BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
        \\//! working set   1 MiB stack
        \\//!           8   1196056 B
        \\//! END P0-14 RESIDENCY TABLE
    ;
    var tables: DocTables = .{ .cells = .empty, .table_count = 0 };
    defer tables.deinit(allocator);
    try parseDocTables(allocator, "planted.zig", agreeing_but_stale, &tables);
    try std.testing.expectEqual(@as(usize, 2), tables.table_count);

    var drifts: std.ArrayListUnmanaged(Drift) = .empty;
    defer drifts.deinit(allocator);
    try auditDocTablesAgainstArtifact(allocator, tables, artifact, &drifts);
    try std.testing.expectEqual(@as(usize, 2), drifts.items.len);
}

test "doc drift: a malformed table row fails the parse rather than being skipped" {
    // The delimiters exist so the parse can be strict. A row that lost a
    // column, or its unit, must FAIL — a gate that skipped unreadable
    // rows could be disarmed by breaking the formatting of the very cell
    // whose figure was stale.
    const allocator = std.testing.allocator;

    const missing_unit =
        \\//! BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
        \\//! working set   256 KiB stack
        \\//!           1   262144
        \\//! END P0-14 RESIDENCY TABLE
    ;
    var tables: DocTables = .{ .cells = .empty, .table_count = 0 };
    defer tables.deinit(allocator);
    try std.testing.expectError(
        error.DocTableRowMalformed,
        parseDocTables(allocator, "planted.zig", missing_unit, &tables),
    );

    const unterminated =
        \\//! BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
        \\//! working set   256 KiB stack
        \\//!           1   262144 B
    ;
    var unterminated_tables: DocTables = .{ .cells = .empty, .table_count = 0 };
    defer unterminated_tables.deinit(allocator);
    try std.testing.expectError(
        error.DocTableUnterminated,
        parseDocTables(allocator, "planted.zig", unterminated, &unterminated_tables),
    );

    const unknown_column =
        \\//! BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
        \\//! working set   256 KiB stack   4 MiB stack
        \\//!           1   262144 B        1048576 B
        \\//! END P0-14 RESIDENCY TABLE
    ;
    var unknown_tables: DocTables = .{ .cells = .empty, .table_count = 0 };
    defer unknown_tables.deinit(allocator);
    try std.testing.expectError(
        error.DocTableHasUnknownColumn,
        parseDocTables(allocator, "planted.zig", unknown_column, &unknown_tables),
    );
}
