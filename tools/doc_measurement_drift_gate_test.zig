//! Standing drift gate between SHIPPED MEASUREMENT TABLES and the
//! ARTIFACT they cite.
//!
//! ## Why this exists
//!
//! P0-14 round 8 regenerated
//! `docs/security-remediation/evidence/p0-14/rss-adjudication.txt` from
//! three fresh runs of the corrected harness and did not touch
//! `src/runtime/concurrency/stack_pool.zig`. That module publishes the
//! same measurement TWICE — once in the module doc and once on
//! `DECOMMIT_HOT_RESERVE` — and both tables kept round-6 figures. They
//! drifted from the artifact, and, worse, from EACH OTHER: at the 1 MiB
//! stack with a working set of 8 one said 1196056 B and the other said
//! 1212464 B. Both numbers were real — they are the two ends of the
//! cross-run range — and each was published as a settled point, so a
//! reader comparing them could only conclude that one was a typo.
//!
//! That is the THIRD recurrence of this class in the campaign. Round 6
//! fixed an n=1 harness and left `"samples": 1` standing in the ledger.
//! Round 7 corrected the emission sweep and left the old figure in the
//! row. Round 8 regenerated the artifact and left both module tables
//! behind. Each time the code was right and the published number was
//! wrong, which is the worse half: a reader trusts the artifact and has
//! no way to tell a stale figure from a sound one.
//!
//! `tools/ledger_sample_floor_gate_test.zig` closed the first of those
//! by mechanising a rule that had been a review habit. This gate closes
//! the general case. NOTHING in the tree read `rss-adjudication.txt`
//! before it — the artifact was published, cited by two source files and
//! one ledger row, and never compared against any of them. So the next
//! regeneration would have re-broken exactly the same tables.
//!
//! ## The rule, in three links
//!
//! The chain runs ARTIFACT -> LEDGER TABLE -> LEDGER PROSE, and
//! ARTIFACT -> SOURCE DOC TABLES. Every link is checked here:
//!
//!   1. SOURCE DOC TABLES. Every `BEGIN P0-14 RESIDENCY TABLE` /
//!      `END P0-14 RESIDENCY TABLE` block in an audited source file must
//!      agree, cell for cell, with the RANGE (min..max over runs) of the
//!      artifact's own SHIPPING-median column at that point. A range is
//!      what the doc tables state, because the arm is quantized within a
//!      run and the only dispersion left to publish is cross-run: a
//!      single figure there would be one run's value promoted to a
//!      settled magnitude, which is what round 8 did.
//!
//!   2. LEDGER TABLE. The live `P0-14-PERF-RSS-03` row's
//!      `retained_bytes_under_shipping_policy` map declares, in its own
//!      `design` field, that each figure is the MEDIAN OF THE THREE
//!      RUNS' medians. So it is checked against exactly that reduction —
//!      not against the range, because the row does not claim a range.
//!      Each published reduction is judged by the one it declares.
//!
//!   3. LEDGER PROSE. A verdict that says "grows monotonically to
//!      1261592 B at ws=16" is a published measurement in sentence form,
//!      and round 9 found precisely that figure wrong: it was run 1's
//!      value where the row's own table said 1278000. Every
//!      `<number> B at ws=<n>` in the P0-14 performance subtree must
//!      therefore appear in the ledger's own table at that working set.
//!      The gate does not attribute the sentence to a geometry — it
//!      requires the figure to be one the ledger itself publishes at
//!      that point, which is enough to catch a number lifted from a
//!      single run.
//!
//! Superseded ledger rows are exempt, for the reason the sample-floor
//! gate exempts them: they are lineage. A row kept to show how a figure
//! was corrected must be allowed to hold the old figure, and its
//! `superseded_by` pointer is what makes that honest.
//!
//! ## Why a text parse of the source, and a JSON parse of the ledger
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

const ledger_path = "docs/security-remediation/ledger.json";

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

    /// The median of the runs' medians. Defined only for an odd run
    /// count; an even one is rejected by the caller rather than resolved
    /// by a convention nobody published.
    fn medianOfMedians(point: ArtifactPoint, allocator: std.mem.Allocator) !u64 {
        const sorted = try allocator.dupe(u64, point.medians.items);
        defer allocator.free(sorted);
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        return sorted[sorted.len / 2];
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
/// Both the standing cell and the planted-drift cell call this, for the
/// same reason `auditLedger` is shared in the sample-floor gate: a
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

/// THE LEDGER-TABLE RULE, in exactly one place.
///
/// The live RSS row's map declares median-of-medians, so it is judged by
/// that reduction. Superseded rows are exempt: they are lineage, and the
/// `superseded_by` pointer is what makes an old figure honest rather
/// than misleading.
fn auditLedgerTableAgainstArtifact(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    artifact: Artifact,
    drifts: *std.ArrayListUnmanaged(Drift),
    live_cell_count: *usize,
    exempt_row_count: *usize,
) !void {
    live_cell_count.* = 0;
    exempt_row_count.* = 0;

    if (root != .object) return error.LedgerHasNoPrograms;
    const programs = root.object.get("programs") orelse return error.LedgerHasNoPrograms;
    if (programs != .array) return error.LedgerHasNoPrograms;

    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const performance = program_value.object.get("performance") orelse continue;
        if (performance != .object) continue;
        const results = performance.object.get("results") orelse continue;
        if (results != .array) continue;

        for (results.array.items) |result_value| {
            if (result_value != .object) continue;
            const result = result_value.object;
            const map_value = result.get("retained_bytes_under_shipping_policy") orelse continue;
            if (map_value != .object) continue;
            if (result.get("superseded_by") != null) {
                exempt_row_count.* += 1;
                continue;
            }
            const result_id = if (result.get("id")) |value| switch (value) {
                .string => |text| text,
                else => "<unnamed result>",
            } else "<unnamed result>";

            var geometry_iterator = map_value.object.iterator();
            while (geometry_iterator.next()) |geometry| {
                // "usable_1048576" -> 1048576.
                const underscore = std.mem.lastIndexOfScalar(u8, geometry.key_ptr.*, '_') orelse
                    return error.LedgerGeometryKeyMalformed;
                const usable_bytes = std.fmt.parseInt(u64, geometry.key_ptr.*[underscore + 1 ..], 10) catch
                    return error.LedgerGeometryKeyMalformed;
                if (geometry.value_ptr.* != .object) return error.LedgerGeometryMalformed;

                var cell_iterator = geometry.value_ptr.object.iterator();
                while (cell_iterator.next()) |cell| {
                    // "working_set_16" -> 16.
                    const separator = std.mem.lastIndexOfScalar(u8, cell.key_ptr.*, '_') orelse
                        return error.LedgerWorkingSetKeyMalformed;
                    const working_set = std.fmt.parseInt(u64, cell.key_ptr.*[separator + 1 ..], 10) catch
                        return error.LedgerWorkingSetKeyMalformed;
                    const published = switch (cell.value_ptr.*) {
                        .integer => |value| @as(u64, @intCast(value)),
                        else => return error.LedgerCellNotAnInteger,
                    };
                    const point = artifact.find(usable_bytes, working_set) orelse
                        return error.LedgerCitesUnmeasuredPoint;
                    const measured = try point.medianOfMedians(allocator);
                    live_cell_count.* += 1;
                    if (published != measured) {
                        try drifts.append(allocator, .{
                            .where = result_id,
                            .usable_bytes = usable_bytes,
                            .working_set = working_set,
                            .published_low = published,
                            .published_high = published,
                            .measured_low = measured,
                            .measured_high = measured,
                        });
                    }
                }
            }
        }
    }
}

test "ledger: the live retained-bytes table matches the artifact's median of medians" {
    const allocator = std.testing.allocator;

    const artifact_text = try readBuildRootFile(allocator, artifact_path);
    defer allocator.free(artifact_text);
    var artifact = try parseArtifact(allocator, artifact_text);
    defer artifact.deinit(allocator);

    const ledger_text = try readBuildRootFile(allocator, ledger_path);
    defer allocator.free(ledger_text);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, ledger_text, .{});
    defer parsed.deinit();

    var drifts: std.ArrayListUnmanaged(Drift) = .empty;
    defer drifts.deinit(allocator);
    var live_cell_count: usize = 0;
    var exempt_row_count: usize = 0;
    try auditLedgerTableAgainstArtifact(
        allocator,
        parsed.value,
        artifact,
        &drifts,
        &live_cell_count,
        &exempt_row_count,
    );

    if (drifts.items.len != 0) {
        reportDrifts(drifts.items);
        return error.LedgerMeasurementDrift;
    }

    // NON-VACUITY, both arms. The live row publishes all sixteen points,
    // and at least one superseded row exists — without which the
    // exemption arm never executes and an exemption that is never taken
    // is untested.
    try std.testing.expectEqual(@as(usize, 16), live_cell_count);
    try std.testing.expect(exempt_row_count >= 1);
}

/// THE LEDGER-PROSE RULE, in exactly one place.
///
/// A verdict sentence carrying `<number> B at ws=<n>` is a published
/// measurement, and round 9 found one that was a single run's value
/// where the row's own table said otherwise. Every such figure must be
/// one the ledger itself publishes at that working set. The gate does
/// not try to attribute the sentence to a geometry — requiring the
/// figure to appear in the ledger's own table at that point is enough to
/// catch a number lifted from one run, and it cannot be satisfied by a
/// figure that exists nowhere.
///
/// ## The retraction carve-out, and why it is not an escape hatch
///
/// This ledger is required to RECORD corrections rather than erase them:
/// a retracted figure stays in the document, named, so a reader can see
/// what was claimed and what replaced it. The first form of this rule
/// flagged exactly those sentences — it could not tell "the row grows to
/// 1261592 B at ws=16" (the defect) from "the round-8 text said 1261592 B
/// at ws=16, which was run 1's value; the median is 1278000" (the
/// correction). Rejecting the second would push the ledger toward
/// deleting its own history to satisfy a gate, which is a worse outcome
/// than the drift.
///
/// So an unpublished figure is admissible on ONE condition: the sentence
/// must CORRECT it, in place, with a figure the ledger's own table does
/// publish at that same working set, within a bounded window after it.
/// That is the retraction discipline itself, mechanised — not an opt-out.
/// A stale figure standing alone still fails; a stale figure with a
/// hand-waving apology and no replacement still fails; only a stale
/// figure sitting next to the number that supersedes it passes, which is
/// precisely the shape a reader needs in order not to be misled.
const ProseFigure = struct {
    bytes: u64,
    working_set: u64,
    /// The string the figure was found in, and the offset just past it.
    /// Kept so the retraction check reads the SENTENCE the figure lives
    /// in rather than a reconstruction of it.
    text: []const u8,
    offset: usize,
};

/// How far after an unpublished figure the correcting one must appear.
///
/// Sized to a sentence, not to a paragraph: the two retractions in this
/// ledger place the correction 49 and 106 bytes after the figure. A
/// window wide enough to span a whole verdict would let an unrelated
/// number several claims away launder a stale figure, which is the
/// escape hatch this carve-out must not become.
const retraction_window_bytes = 240;

/// True when `text[start..]` corrects the figure at `start` — that is,
/// when a figure the ledger's table publishes at `working_set` appears
/// within the window, as a whole number rather than as a digit run
/// inside a longer one.
fn windowCorrectsFigure(
    root: std.json.Value,
    text: []const u8,
    start: usize,
    working_set: u64,
) bool {
    const limit = @min(text.len, start + retraction_window_bytes);
    var cursor = start;
    while (cursor < limit) {
        if (!std.ascii.isDigit(text[cursor])) {
            cursor += 1;
            continue;
        }
        // A digit preceded by a digit is the interior of a number the
        // loop has already considered from its first digit.
        if (cursor > 0 and std.ascii.isDigit(text[cursor - 1])) {
            cursor += 1;
            continue;
        }
        var end = cursor;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        const candidate = std.fmt.parseInt(u64, text[cursor..end], 10) catch {
            cursor = end;
            continue;
        };
        if (ledgerPublishesFigure(root, candidate, working_set)) {
            return true;
        }
        cursor = end;
    }
    return false;
}

/// Scan `text` for `<number> B at ws=<n>` occurrences.
fn collectProseFigures(
    allocator: std.mem.Allocator,
    text: []const u8,
    out: *std.ArrayListUnmanaged(ProseFigure),
) !void {
    const needle = " B at ws=";
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, text, cursor, needle)) |position| {
        cursor = position + needle.len;

        // Walk left over the digits of the byte figure.
        var start = position;
        while (start > 0 and std.ascii.isDigit(text[start - 1])) start -= 1;
        if (start == position) continue;

        // Walk right over the digits of the working set.
        var end = cursor;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        if (end == cursor) continue;

        try out.append(allocator, .{
            .bytes = try std.fmt.parseInt(u64, text[start..position], 10),
            .working_set = try std.fmt.parseInt(u64, text[cursor..end], 10),
            .text = text,
            .offset = end,
        });
    }
}

/// Walk every string in a JSON value, appending the prose figures found.
fn collectProseFiguresRecursively(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    out: *std.ArrayListUnmanaged(ProseFigure),
) !void {
    switch (value) {
        .string => |text| try collectProseFigures(allocator, text, out),
        .array => |array| for (array.items) |item| {
            try collectProseFiguresRecursively(allocator, item, out);
        },
        .object => |object| {
            // Superseded rows are lineage and are exempt here for the
            // same reason they are exempt from the table rule.
            if (object.get("superseded_by") != null) return;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                try collectProseFiguresRecursively(allocator, entry.value_ptr.*, out);
            }
        },
        else => {},
    }
}

/// True when the ledger's own live tables publish `bytes` at
/// `working_set`, in any geometry — the set a prose figure must belong
/// to.
/// Takes the two numbers rather than a `ProseFigure`: the question is
/// purely "does the ledger's table hold this value at this working
/// set", and the figure's provenance (which string it came from, and
/// where) is no business of this predicate. Passing the whole struct
/// would force every caller with a bare pair to invent a source text.
fn ledgerPublishesFigure(root: std.json.Value, bytes: u64, working_set: u64) bool {
    if (root != .object) return false;
    const programs = root.object.get("programs") orelse return false;
    if (programs != .array) return false;
    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const performance = program_value.object.get("performance") orelse continue;
        if (performance != .object) continue;
        const results = performance.object.get("results") orelse continue;
        if (results != .array) continue;
        for (results.array.items) |result_value| {
            if (result_value != .object) continue;
            if (result_value.object.get("superseded_by") != null) continue;
            const map_value = result_value.object.get("retained_bytes_under_shipping_policy") orelse continue;
            if (map_value != .object) continue;
            var geometry_iterator = map_value.object.iterator();
            while (geometry_iterator.next()) |geometry| {
                if (geometry.value_ptr.* != .object) continue;
                var cell_iterator = geometry.value_ptr.object.iterator();
                while (cell_iterator.next()) |cell| {
                    const separator = std.mem.lastIndexOfScalar(u8, cell.key_ptr.*, '_') orelse continue;
                    const cell_working_set = std.fmt.parseInt(u64, cell.key_ptr.*[separator + 1 ..], 10) catch continue;
                    if (cell_working_set != working_set) continue;
                    const published = switch (cell.value_ptr.*) {
                        .integer => |value| @as(u64, @intCast(value)),
                        else => continue,
                    };
                    if (published == bytes) return true;
                }
            }
        }
    }
    return false;
}

test "ledger: every prose residency figure appears in the ledger's own table" {
    const allocator = std.testing.allocator;

    const ledger_text = try readBuildRootFile(allocator, ledger_path);
    defer allocator.free(ledger_text);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, ledger_text, .{});
    defer parsed.deinit();

    var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer figures.deinit(allocator);
    try collectProseFiguresRecursively(allocator, parsed.value, &figures);

    var offenders: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer offenders.deinit(allocator);
    var retracted_count: usize = 0;
    for (figures.items) |figure| {
        if (ledgerPublishesFigure(parsed.value, figure.bytes, figure.working_set)) continue;
        // Not a figure the ledger's table publishes. Admissible only if
        // the sentence CORRECTS it in place — the retraction discipline,
        // mechanised. See `windowCorrectsFigure`.
        if (windowCorrectsFigure(parsed.value, figure.text, figure.offset, figure.working_set)) {
            retracted_count += 1;
            continue;
        }
        try offenders.append(allocator, figure);
    }

    if (offenders.items.len != 0) {
        std.debug.print(
            "\nP0-14 DOC MEASUREMENT DRIFT: {d} prose figure(s) in the ledger name a\n" ++
                "residency the ledger's own table does not publish at that working set,\n" ++
                "and do not correct themselves in place. A verdict sentence is a published\n" ++
                "measurement; quoting one run's value beside a table that reduces over three\n" ++
                "is how round 9's RSS-03 verdict came to say 1261592 B where its own row\n" ++
                "said 1278000. To RETRACT a figure rather than assert it, name the figure\n" ++
                "that supersedes it in the same sentence.\n",
            .{offenders.items.len},
        );
        for (offenders.items) |offender| {
            std.debug.print("  {d} B at ws={d} — not in the ledger's table\n", .{ offender.bytes, offender.working_set });
        }
        return error.LedgerProseFigureDrift;
    }

    // NON-VACUITY: the verdicts DO carry prose figures, so a scan that
    // found none would mean the pattern changed and the rule stopped
    // applying without anyone noticing. And the ledger DOES record
    // retractions — this document names the figures it withdrew — so a
    // zero there would mean the carve-out never executes, and a rule
    // whose exemption is never taken is untested.
    try std.testing.expect(figures.items.len >= 2);
    try std.testing.expect(retracted_count >= 1);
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

test "ledger drift: a planted median mismatch and a planted prose figure are both caught" {
    // The ledger half of the rule, through the shipped functions. The
    // planted document reproduces round 9's finding exactly: a table
    // whose ws=16 cell is the median of three runs, and a verdict
    // sentence quoting ONE run's value instead.
    const allocator = std.testing.allocator;

    const planted_artifact =
        \\  stack size   working set        W0 bytes   PROBED bytes   SHIPPING med      min      max      MODEL   decommits    residual  quanta
        \\     1048576            16          147480        4603928        1261592  1261592  1261592    1245184          14       +16408     1.00
        \\
        \\  stack size   working set        W0 bytes   PROBED bytes   SHIPPING med      min      max      MODEL   decommits    residual  quanta
        \\     1048576            16          163888        4620336        1278000  1278000  1278000    1245184          14       +32816     2.00
        \\
        \\  stack size   working set        W0 bytes   PROBED bytes   SHIPPING med      min      max      MODEL   decommits    residual  quanta
        \\     1048576            16          163888        4620336        1278000  1278000  1278000    1245184          14       +32816     2.00
        \\
    ;
    var artifact = try parseArtifact(allocator, planted_artifact);
    defer artifact.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), artifact.run_count);

    const point = artifact.find(1048576, 16).?;
    try std.testing.expectEqual(@as(u64, 1278000), try point.medianOfMedians(allocator));
    try std.testing.expectEqual(@as(u64, 1261592), point.minimum());

    // The table cell is WRONG (it holds the minimum, not the median) and
    // the prose figure is one the table does not publish.
    const planted_ledger =
        \\{"programs":[{"id":"PLANTED","performance":{"results":[
        \\  {"id":"PLANTED-RSS","retained_bytes_under_shipping_policy":
        \\    {"usable_1048576":{"working_set_16":1261592}},
        \\   "verdict":"grows monotonically to 1261592 B at ws=16"},
        \\  {"id":"PLANTED-OLD","superseded_by":"PLANTED-RSS",
        \\   "retained_bytes_under_shipping_policy":
        \\    {"usable_1048576":{"working_set_16":999999}},
        \\   "verdict":"an old 999999 B at ws=16"}
        \\]}}]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, planted_ledger, .{});
    defer parsed.deinit();

    var drifts: std.ArrayListUnmanaged(Drift) = .empty;
    defer drifts.deinit(allocator);
    var live_cell_count: usize = 0;
    var exempt_row_count: usize = 0;
    try auditLedgerTableAgainstArtifact(
        allocator,
        parsed.value,
        artifact,
        &drifts,
        &live_cell_count,
        &exempt_row_count,
    );

    // The live cell is caught; the superseded row is exempt and counted
    // as such rather than silently dropped.
    try std.testing.expectEqual(@as(usize, 1), drifts.items.len);
    try std.testing.expectEqual(@as(u64, 1261592), drifts.items[0].published_low);
    try std.testing.expectEqual(@as(u64, 1278000), drifts.items[0].measured_low);
    try std.testing.expectEqual(@as(usize, 1), live_cell_count);
    try std.testing.expectEqual(@as(usize, 1), exempt_row_count);

    // The prose rule, on a table that has since been corrected to the
    // median: the sentence still quoting one run's value is an offender,
    // and the superseded row's prose is exempt.
    const corrected_ledger =
        \\{"programs":[{"id":"PLANTED","performance":{"results":[
        \\  {"id":"PLANTED-RSS","retained_bytes_under_shipping_policy":
        \\    {"usable_1048576":{"working_set_16":1278000}},
        \\   "verdict":"grows monotonically to 1261592 B at ws=16"},
        \\  {"id":"PLANTED-OLD","superseded_by":"PLANTED-RSS",
        \\   "verdict":"an old 999999 B at ws=16"}
        \\]}}]}
    ;
    var corrected_parsed = try std.json.parseFromSlice(std.json.Value, allocator, corrected_ledger, .{});
    defer corrected_parsed.deinit();

    var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer figures.deinit(allocator);
    try collectProseFiguresRecursively(allocator, corrected_parsed.value, &figures);

    // Only the live row's figure is collected — the superseded row's
    // 999999 is not, which is the exemption doing its job.
    try std.testing.expectEqual(@as(usize, 1), figures.items.len);
    try std.testing.expectEqual(@as(u64, 1261592), figures.items[0].bytes);
    try std.testing.expectEqual(@as(u64, 16), figures.items[0].working_set);
    try std.testing.expect(!ledgerPublishesFigure(
        corrected_parsed.value,
        figures.items[0].bytes,
        figures.items[0].working_set,
    ));

    // And the figure the table DOES publish passes.
    try std.testing.expect(ledgerPublishesFigure(corrected_parsed.value, 1278000, 16));

    // THE CARVE-OUT IS NOT AN ESCAPE HATCH. The bare sentence above —
    // an unpublished figure asserted with nothing to correct it — is
    // still an offender.
    try std.testing.expect(!windowCorrectsFigure(
        corrected_parsed.value,
        figures.items[0].text,
        figures.items[0].offset,
        figures.items[0].working_set,
    ));
}

test "ledger prose: a retraction passes, and every weaker form of it still fails" {
    // The retraction carve-out, pinned from both sides. It exists because
    // this ledger is required to RECORD corrections rather than erase
    // them, and a rule that rejected retractions would push the document
    // toward deleting its own history to stay green. But an exemption
    // that admits anything is worse than no rule, so each way of ALMOST
    // retracting must still fail.
    const allocator = std.testing.allocator;

    const ledger =
        \\{"programs":[{"id":"P","performance":{"results":[
        \\  {"id":"R","retained_bytes_under_shipping_policy":
        \\    {"usable_1048576":{"working_set_16":1278000,"working_set_8":1196056}}}
        \\]}}]}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, ledger, .{});
    defer parsed.deinit();

    const Case = struct { text: []const u8, corrected: bool, note: []const u8 };
    const cases = [_]Case{
        .{
            .text = "the round-8 text said 1261592 B at ws=16, which is run 1's value; the median is 1278000",
            .corrected = true,
            .note = "a real retraction: the superseding figure is named in the same sentence",
        },
        .{
            .text = "the row grows monotonically to 1261592 B at ws=16",
            .corrected = false,
            .note = "the defect itself: asserted, with nothing correcting it",
        },
        .{
            .text = "1261592 B at ws=16 — this figure is RETRACTED as unreliable",
            .corrected = false,
            .note = "an apology is not a correction; no replacement figure is given",
        },
        .{
            .text = "1261592 B at ws=16, superseded by 1196056",
            .corrected = false,
            .note = "the named figure is published at ws=8, NOT at this working set",
        },
        .{
            .text = "1261592 B at ws=16, superseded by 1277999",
            .corrected = false,
            .note = "a figure the ledger publishes nowhere cannot correct anything",
        },
        .{
            .text = "1261592 B at ws=16, and 11278000 is a different quantity entirely",
            .corrected = false,
            .note = "1278000 appears only INSIDE a longer number; digit runs are matched whole",
        },
    };

    for (cases) |case| {
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, case.text, &figures);
        try std.testing.expectEqual(@as(usize, 1), figures.items.len);
        // Every case's subject figure is one the table does not publish,
        // so each is decided purely by the retraction rule.
        try std.testing.expect(!ledgerPublishesFigure(
            parsed.value,
            figures.items[0].bytes,
            figures.items[0].working_set,
        ));
        const corrected = windowCorrectsFigure(
            parsed.value,
            figures.items[0].text,
            figures.items[0].offset,
            figures.items[0].working_set,
        );
        if (corrected != case.corrected) {
            std.debug.print("\nretraction case misjudged ({s}): {s}\n", .{ case.note, case.text });
            return error.RetractionRuleMisjudged;
        }
    }

    // THE WINDOW IS BOUNDED, IN ABSOLUTE TERMS. Checked before the
    // relative cell below, because that one derives its filler FROM the
    // constant and so cannot notice the constant growing: widen
    // `retraction_window_bytes` to a megabyte and the relative cell
    // still passes while the rule has become far laxer than the
    // sentence-sized scope it documents. This assertion is the one that
    // fails on that mutation. The bound is generous against the two
    // real retractions (49 and 106 bytes) and far below the length of a
    // verdict, which is the scale at which an unrelated claim's figure
    // could start laundering a stale one.
    try std.testing.expect(retraction_window_bytes >= 128);
    try std.testing.expect(retraction_window_bytes <= 512);

    // DISTANCE MATTERS. The same correcting figure, pushed past the
    // window by filler, no longer retracts — otherwise an unrelated
    // number several claims away could launder a stale figure.
    const far = "1261592 B at ws=16." ++ ("x" ** (retraction_window_bytes + 8)) ++ "1278000";
    var far_figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer far_figures.deinit(allocator);
    try collectProseFigures(allocator, far, &far_figures);
    try std.testing.expect(!windowCorrectsFigure(
        parsed.value,
        far_figures.items[0].text,
        far_figures.items[0].offset,
        far_figures.items[0].working_set,
    ));
}
