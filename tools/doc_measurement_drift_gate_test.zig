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
//! ## Round 10: the prose rule's carve-out was a distance, not a relation
//!
//! Link 3 admits a stale figure that the sentence RETRACTS, because this
//! ledger is required to record corrections rather than erase them. Round
//! 9 mechanised that as "a figure the ledger publishes at this working
//! set appears within 240 bytes after". Round 10 found that this is not a
//! relation between the two figures at all, and that the sentence it was
//! written to protect defeats it: the RSS-03 verdict's corrective clause
//! contains the cross-run range token `1261592-1278000`, so reverting the
//! verdict's headline back to 1261592 — the round-9 defect, reinstated,
//! with the corrective clause intact and the map untouched — placed the
//! substring `1278000` inside the window and PASSED.
//!
//! Worse, round 9's mutation cell for this rule could not see it. Its
//! fixture was a synthetic one-clause sentence with nothing after the
//! figure, so it never carried the adjacent range text that does the
//! laundering. The rule became SYNTACTIC and conjunctive — a retraction
//! marker in the figure's own clause AND a bare (non-range-endpoint)
//! replacement within the window — and the mutation cell for it plants
//! the defect into the REAL shipped verdict string read from the ledger,
//! not into a literal. See `retractionCorrectsFigure`.
//!
//! ## Round 11: the conjunction's two halves used two different units
//!
//! Round 10's rule was right about the SHAPE of the relation and wrong
//! about its two bindings, each of which left a way through.
//!
//!   SCOPE. Condition 1 was clause-scoped; condition 2 scanned a flat
//!   240-byte window that crossed clause terminators freely. A
//!   conjunction whose halves disagree about the unit of adjacency is
//!   decided by the looser one, so `the text stated <stale>; <current>`
//!   was admitted — the marker held to the figure's clause while the
//!   replacement came from the next. Both halves are bound to the CLAUSE
//!   now, and the byte window is retained only as a second bound, since
//!   a clause has no length limit.
//!
//!   DIRECTION. Markers were matched without regard to which side of
//!   themselves they designate as prior, so `<stale> supersedes
//!   <current>` satisfied both conditions: a marker in the clause, a
//!   published figure bare beside it. That sentence asserts the exact
//!   OPPOSITE of a retraction — a stale figure launders itself by
//!   CLAIMING to supersede the ledger's current value. Markers now carry
//!   a `MarkerSide`, and the figure must lie on the marker's prior side:
//!   the marker stands BETWEEN the figure and its replacement rather
//!   than merely co-occurring with both. See `MarkerSide` and
//!   `clauseNamesFigureAsPrior`.
//!
//! Both tightenings were paid for in the ledger's own prose rather than
//! waived: three sentences that stated their correction one clause past
//! an em dash were rewritten to state it inside the clause.
//!
//! ## Round 12: round 11 was a NET REGRESSION, and the split is why
//!
//! Round 11's direction rule closed the `.following` launder — `<stale>
//! supersedes <current>` — and OPENED SIX MORE, all measured. Against
//! the six sentences below, ROUND 10 REJECTS ALL SIX and ROUND 11 ADMITS
//! ALL SIX, so on this axis the round that was supposed to tighten the
//! rule made it strictly weaker. That is recorded rather than smoothed
//! over, because a round whose net effect was negative is the most
//! important thing a maintainer of this gate can know.
//!
//! THE MECHANISM WAS THE SPLIT. Round 11 bound the FIGURE to the marker
//! (condition 1) and left the REPLACEMENT to an independent, clause-wide,
//! bidirectional scan (condition 2). Two conditions reading two
//! geometries can both hold while the sentence asserts their inversion:
//!
//!   `against the <current> its own table publishes, the row's <stale>
//!   is a correction` — a `.preceding` marker with nothing published on
//!   its far side. The stale figure claims to BE the correction.
//!
//!   `<current>, previously the bound, is now wrong: the row reaches
//!   <stale>` — a `.following` marker whose figure genuinely follows it,
//!   while the only published figure stands BEFORE the marker.
//!
//! THE FIX IS ONE DERIVATION, NOT A THIRD CONDITION. A retraction names
//! a figure as prior and then asserts what replaced it. The marker and
//! the figure form a DESIGNATION — in either order, since that order is
//! the marker's own direction — and the replacement must stand BEYOND
//! the whole of it. `retractionRelationFor` computes the designation and
//! seeks the replacement from its end; there is no second scan to
//! disagree with the first. See `relateMarkerToFigure`.
//!
//! WHAT IT COSTS, stated plainly: the subject-first active voice
//! (`<current> supersedes <stale>`), which round 11 admitted, is now
//! REJECTED. It is honest English, and it is geometrically identical to
//! one of the six launders — replacement, marker, figure in both — so no
//! byte-level rule can admit one and reject the other. The gate takes
//! the conservative side and the case matrix says so in the row itself.
//! The ledger's five real retractions are unaffected, which the census
//! measures rather than assumes.
//!
//! ## Round 13: the round-12 tightening CLOSED A SHAPE, NOT A FAMILY
//!
//! THIS CORRECTS WHAT ROUND 12 WROTE HERE. That round's text said the
//! anchoring closed the laundering family, and the case matrix carried a
//! note reading "the family is closed by GEOMETRY rather than by
//! vocabulary". BOTH WERE MEASURABLY FALSE AS SHIPPED. What round 12
//! closed was the BARE shape of each launder. The family survived,
//! because a rule about POSITION is defeated by SUPPLYING the position:
//! append one more mention of the published figure and all six launders
//! are admitted again with their meaning unchanged.
//!
//!   `against the <current> its own table publishes, the row's <stale>
//!   is a correction, against a median of <current>`
//!
//! Round 12's own binding cell — the near-side passive mirror — falls to
//! the same appended fragment, and the generated matrix admitted the
//! suffixed launder on 28 of 28 markers. Eighteen such sentences and
//! three demoting-suffix forms are now in the case matrix, and the
//! generated cell builds all THREE replacement positions rather than the
//! two its comment claimed.
//!
//! Round 13's response was to refuse the ambiguity: a sentence is
//! admitted only when the designation is its clause's ONLY marker-figure
//! relation — the published figure mentioned EXACTLY ONCE and the marker
//! occurring EXACTLY ONCE.
//!
//! PAID IN THIS DOCUMENT, NOT WAIVED: the tightening rejected THREE of
//! the ledger's own five retractions — each carried a second marker word
//! in its clause — and each was rewritten to designate once. That is the
//! third consecutive round in which the gate was enforced against the
//! prose of the commit introducing it.
//!
//! ## Round 14: FOUR ROUNDS, FOUR SHAPES, AND NO FAMILY. NO CLOSURE IS
//! ## CLAIMED FROM HERE ON.
//!
//! THIS CORRECTS WHAT ROUND 13 WROTE ABOVE. That round called its
//! uniqueness rule "THE HONEST CLOSURE" and the case matrix said "what
//! closes the family is the round-13 UNIQUENESS rule". BOTH ARE REFUTED
//! BY CONSTRUCTION, and the refutation is not subtle:
//!
//!   `the row settles at <stale>, a correction, in place of the
//!   ERRONEOUS <current>`
//!
//! `erroneous` is not in `retraction_markers`, so the marker count is
//! ONE and the sentence is admitted — on 28 of 28 markers. So is the
//! same sentence with `mistaken`, `discredited`, `obsolete`,
//! `rescinded`, `defunct`, or any of the unbounded rest. And the
//! uniqueness COUNT itself is defeated by respelling the leading
//! demotion as a range endpoint or as the ordinary English
//! `1,278,000` — see R14-F2, fixed this round.
//!
//! THE PATTERN IS THE FINDING, and it is stated once, plainly: EVERY
//! ROUND HAS CLOSED A SHAPE AND CLAIMED A FAMILY. Round 11 closed the
//! FOLLOWING shape. Round 12 closed the BARE shape. Round 13 closed the
//! SUFFIX shape. Round 14 closes the RESPELLING shape. Each closure
//! claim was refuted in the next round by one synonym or one respelling,
//! and a fifth anchor would be refuted by the sixth.
//!
//! ROUND 14 THEREFORE ADDS NO ANCHOR FOR THE REMAINING FAMILIES, and
//! that is a MEASURED decision rather than fatigue. The structural
//! candidate — require the replacement to be the last figure-bearing
//! token in the clause, and admit only a bounded connective set between
//! designation and replacement — was BUILT AND MEASURED, and it is
//! refuted by a demotion placed in the ADJACENT clause. So is every
//! strengthening of it, up to a BYTE-EXACT WHITELIST of approved
//! clauses, because the clause `clauseAround` hands the rule is the same
//! bytes in the honest sentence and in the laundered one. No
//! clause-scoped rule of any strength can separate them; widening the
//! scope re-opens what round 11 closed.
//!
//! WHAT ROUND 14 DOES INSTEAD:
//!
//!   FIXES the mention count, which was asking "how many mentions" with
//!   a predicate that answers "where is the next replacement" and
//!   therefore skipped range endpoints. It now reads VALUES in both
//!   spellings this document uses. See `countPublishedMentions`.
//!
//!   PINS THE RESIDUAL as nine `corrected = true` rows in the case
//!   matrix — the synonym-demoting suffix and the negated replacement —
//!   so the gap is MEASURED rather than described, and a future round
//!   that closes one sees the cell fail.
//!
//!   RECORDS the adjacent-clause boundary with a cell asserting the
//!   clause the rule reads is BYTE-IDENTICAL to the honest sentence's.
//!
//!   STATES the true coverage everywhere a coverage claim is made, in
//!   `retractionRelationFor` and on `AdmittedRetraction`.
//!
//! THE HONEST SUMMARY: this rule rejects a large, enumerated set of
//! laundering shapes, every one of which was measured passing before it,
//! and it is KNOWN to admit three families. It is worth having. It is
//! NOT a proof that a stale figure cannot be laundered past this gate,
//! and no statement in this file should be read as one.
//!
//! ## Round 15: THE FIX ITSELF SILENTLY NARROWED COVERAGE
//!
//! Round 14's mention count read the comma-grouped spelling, and paid
//! for it with a guard that declined ANY digit run after `<digit>,`. So
//! it closed one spelling and opened three, in a document whose own
//! prose writes `ws=<n>,` twelve times and digit-comma-digit thirty. The
//! sharpest of the three defeats round 14 with ROUND 14'S OWN HEADLINE
//! SPELLING: put any other figure and a comma in front of `1,278,000`
//! and every one of its digit runs is `<digit>,`-preceded, so the value
//! vanishes from the count.
//!
//! TWO OF THE THREE WERE REJECTED BY ROUND 13 AND ADMITTED BY ROUND 14.
//! The bare count round 13 used has no comma guard at all, so the change
//! that was supposed to tighten the rule made it strictly weaker on
//! those shapes — the same net-regression finding round 12 recorded
//! about round 11, two rounds later and in a new place.
//!
//! ROUND 15 FIXES THE GUARD and, more importantly, MECHANISES THE CLASS:
//!
//!   THE GUARD is narrowed to the case it was written for — the comma
//!   must actually have opened a group this scan would consume. Its
//!   cost is now stated in BOTH DIRECTIONS at the definition, which the
//!   round-14 form never was.
//!
//!   TWO-SIDED MEASUREMENT is now the standing form for any claim about
//!   a rule change. Round 14 published "reverting re-admits 4 case rows
//!   and 56 of 140 launders" — the GAIN only. A mutation harness cannot
//!   report a LOSS, because the lost shape fails in neither tree. Both
//!   rules now live in the tree behind `MentionPredicate`, and the cell
//!   publishes gained AND lost over one corpus.
//!
//!   A MONOTONICITY CELL asserts that every shape a PREVIOUS rule
//!   rejected is still rejected — against every previous predicate, not
//!   just the last. That is the only assertion that catches a silent
//!   narrowing, and setting the shipped predicate back to round 14's
//!   makes it print all 58 of them.
//!
//! NO CLOSURE IS CLAIMED, and the round-14 statement to that effect
//! stands unamended above.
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

/// This file, by build-root-relative path. The R16-F5 cost cell reads it
/// to count `buildRetractionCorpus` call sites, so the corpus-construction
/// bound is checked against the SOURCE rather than against a comment
/// claiming what the source does.
const gate_source_path = "tools/doc_measurement_drift_gate_test.zig";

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
/// ## Round 10: PROXIMITY IS NOT A RELATION
///
/// The round-9 form of the carve-out asked only whether a figure the
/// ledger publishes at that working set appeared within 240 bytes after
/// the stale one. That is a question about DISTANCE, and the sentence it
/// was built to protect answers it by accident twice over. The RSS-03
/// verdict's corrective clause contains the cross-run RANGE token
/// `1261592-1278000`; the substring `1278000` sits inside it. So reverting
/// the verdict's headline figure to 1261592 — the exact round-9 defect,
/// with the corrective clause left intact and the retained-bytes map
/// untouched — put a stale assertion 237 bytes in front of the high end
/// of a range that was describing a DIFFERENT figure, and the rule called
/// it a retraction. The defect the gate exists for walked past the gate,
/// on the row the gate was written for.
///
/// A window cannot be narrowed out of this. The launder came from the
/// corrective clause the honest retraction needs, so any window wide
/// enough to admit the real retractions admits the plant.
///
/// The rule is therefore SYNTACTIC, and conjunctive. A stale figure is
/// admissible only when BOTH hold:
///
///   1. THE SENTENCE NAMES IT AS PRIOR, AND POINTS AT IT. A retraction
///      marker — an attribution of the figure to an earlier text (`said`,
///      `stated`, `read`, `claimed`, ...) or an explicit withdrawal
///      (`retracted`, `superseded`, `formerly`, ...) — must occur in the
///      SAME CLAUSE as the figure, where a clause is delimited by `.`,
///      `;` or an em dash. Clause membership is the mechanised form of
///      "adjacent": it is what distinguishes "the round-8 text SAID
///      1261592 B at ws=16" from a verdict that asserts 1261592 in its
///      headline and happens to discuss a retraction two clauses later.
///
///      ROUND 11: the figure must also lie on the marker's PRIOR SIDE.
///      Each marker carries the side of itself it designates as prior —
///      `said` and `supersedes` name what FOLLOWS them, `superseded` and
///      `retraction` name what PRECEDES them — and a marker pointing the
///      other way is describing the sentence's other figure. Without
///      this, `1261592 B at ws=16 supersedes 1278000` reads as a
///      retraction of the ledger's own current value BY the stale one.
///      Direction is what makes the marker stand BETWEEN the figure and
///      its replacement rather than merely co-occur with them.
///
///   2. A REPLACEMENT IS NAMED IN ITS OWN RIGHT, IN THE SAME CLAUSE. A
///      figure the ledger's table publishes at that same working set must
///      appear after it, AS A BARE FIGURE — not as an endpoint of a range
///      literal. An endpoint of `1261592-1278000` is part of a token
///      naming a spread; it does not assert a value, so it cannot
///      supersede one.
///
///      ROUND 11: the scan is bounded by the figure's own clause, the
///      same unit condition 1 uses, and only then by
///      `retraction_window_bytes`. Round 10 bounded it by the bytes
///      alone, so the two halves of one conjunction disagreed about what
///      "adjacent" meant and the looser half decided: `the text stated
///      <stale>; <current>` was admitted while the rule said a figure's
///      clause is the unit.
///
/// Each half alone still fails, and both halves are pinned separately by
/// the case matrix below, because a conjunction whose second term is
/// never the deciding one is a conjunction in name only. Each BINDING —
/// the clause bound on condition 2, and the direction bound on condition
/// 1 — is likewise pinned by a case that passes every other part of the
/// rule, so a binding that was silently dropped would be visible.
const ProseFigure = struct {
    bytes: u64,
    working_set: u64,
    /// The string the figure was found in, with both ends of the match.
    /// Kept so the retraction check reads the SENTENCE the figure lives
    /// in rather than a reconstruction of it: the clause is measured
    /// outward from `figure_start`, and the replacement is sought from
    /// `match_end`.
    text: []const u8,
    figure_start: usize,
    match_end: usize,
};

/// How far after an unpublished figure the correcting one may appear.
///
/// This is now the SECOND of two bounds. Round 11 bound the replacement
/// scan to the figure's own CLAUSE (see `bareReplacementInWindow`), which
/// is the real unit of adjacency and the one condition 1 already used.
/// The byte window is kept because a clause has no length limit: a
/// document that simply stopped punctuating would turn one clause into a
/// whole verdict, and an unrelated number several claims away would
/// launder a stale figure — the escape hatch this carve-out must not
/// become.
///
/// MEASURED, at this tree: the FIVE figures the ledger admits as
/// retractions place their bare correcting figure at +34, +38, +39, +48
/// and +137 bytes past the DESIGNATION'S END, so the worst real case uses
/// 137 of the 240 available. Round 10 shipped "the two retractions ... 181
/// and 106 bytes" here and "the two real retractions (49 and 106 bytes)"
/// in the bound assertion below. Both counts and both figure sets were
/// wrong: there were five retractions, not two; 49 was a RANGE-ENDPOINT
/// offset the corrected rule no longer accepts at all; and the 181/106
/// pair was measured before round 11 bound the scan to the clause. Round
/// 12 re-anchored the measurement from the figure to the designation's
/// end, and round 13's uniqueness rule then required three of these five
/// sentences to be reworded — each carried a second marker word — which
/// moved their offsets again. These are the round-13 figures.
const retraction_window_bytes = 240;

/// The clause delimiters. A clause is the unit of "adjacent" here: an
/// em dash, a semicolon and a full stop each end the thought a figure was
/// asserted in, so a marker on the far side of one is describing
/// something else. The em dash is three UTF-8 bytes and is matched as
/// the byte sequence it is.
const clause_terminators = [_][]const u8{ ".", ";", "\u{2014}" };

/// Which side of itself a retraction marker designates as PRIOR.
///
/// Round 10 matched markers without direction, and round 11 found what
/// that admits: `1261592 B at ws=16 supersedes 1278000` puts a marker in
/// the figure's own clause and a published figure bare beside it, so both
/// round-10 conditions held — while the sentence asserts the OPPOSITE of
/// a retraction. It names the STALE figure as the one that supersedes,
/// and the figure it designates as prior is the ledger's own current
/// value. A marker does not merely CO-OCCUR with the figure it retracts;
/// it points at it, and which way it points is a property of the word.
const MarkerSide = enum {
    /// The prior text lies AFTER the marker. Two grammatical families
    /// land here: attribution verbs, which introduce the text being
    /// quoted (`the verdict SAID <figure>`, `FORMERLY <figure>`), and
    /// active-voice replacement verbs, whose OBJECT is the superseded
    /// one (`1278000 SUPERSEDES <figure>`).
    following,
    /// The prior text lies BEFORE the marker: past participles predicate
    /// withdrawal of what precedes them (`<figure>, since SUPERSEDED`,
    /// `<figure> was RETRACTED`), as do the nouns of the same family
    /// (`<figure>, a RETRACTION`).
    preceding,
};

/// A word that names a figure as PRIOR rather than asserting it, together
/// with the side of itself it names.
///
/// The list stays generous in VOCABULARY — the gate should not dictate one
/// phrasing to a document whose purpose is to explain itself in prose — but
/// it is no longer generous in DIRECTION. Direction is load-bearing: it is
/// the half that distinguishes a retraction from its mirror image.
const RetractionMarker = struct {
    word: []const u8,
    prior_side: MarkerSide,
};

const retraction_markers = [_]RetractionMarker{
    // ATTRIBUTION. A source is named and the figure is what that source
    // said, so the figure follows the verb.
    .{ .word = "said", .prior_side = .following },
    .{ .word = "says", .prior_side = .following },
    .{ .word = "stated", .prior_side = .following },
    .{ .word = "states", .prior_side = .following },
    .{ .word = "read", .prior_side = .following },
    .{ .word = "reads", .prior_side = .following },
    .{ .word = "wrote", .prior_side = .following },
    .{ .word = "quoted", .prior_side = .following },
    .{ .word = "quotes", .prior_side = .following },
    .{ .word = "reported", .prior_side = .following },
    .{ .word = "reports", .prior_side = .following },
    .{ .word = "claimed", .prior_side = .following },
    .{ .word = "claims", .prior_side = .following },
    .{ .word = "asserted", .prior_side = .following },
    .{ .word = "asserts", .prior_side = .following },
    // TEMPORAL ADVERBS. They modify the figure that follows them.
    .{ .word = "formerly", .prior_side = .following },
    .{ .word = "previously", .prior_side = .following },
    .{ .word = "originally", .prior_side = .following },
    // ACTIVE-VOICE REPLACEMENT VERBS. The SUBJECT is the current figure
    // and the OBJECT — which follows — is the retracted one. This is the
    // family round 11's launder abused, and classifying it `.following`
    // is exactly what rejects `<stale> supersedes <current>`.
    .{ .word = "supersedes", .prior_side = .following },
    .{ .word = "retracts", .prior_side = .following },
    .{ .word = "withdraws", .prior_side = .following },
    .{ .word = "corrects", .prior_side = .following },
    // PASSIVE PARTICIPLES AND THEIR NOUNS. They predicate withdrawal of
    // what precedes them.
    .{ .word = "superseded", .prior_side = .preceding },
    .{ .word = "retracted", .prior_side = .preceding },
    .{ .word = "withdrawn", .prior_side = .preceding },
    .{ .word = "corrected", .prior_side = .preceding },
    .{ .word = "retraction", .prior_side = .preceding },
    .{ .word = "correction", .prior_side = .preceding },
};

fn isWordCharacter(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// A marker that names THIS figure as prior, together with the span the
/// two of them occupy.
///
/// `end` is the DESIGNATION'S END — the last byte of whichever of the
/// marker and the figure comes second. It is the anchor the replacement
/// is sought beyond, and having it on this struct is what keeps the two
/// halves of the rule reading the same geometry.
const Designation = struct {
    marker: RetractionMarker,
    marker_start: usize,
    marker_end: usize,
    end: usize,
};

/// Whether the marker at `[marker_start, marker_end)` designates THIS
/// figure as prior.
///
/// Two things must hold, and the second is what makes this a relation
/// rather than a coincidence of side.
///
///  1. THE FIGURE IS ON THE MARKER'S PRIOR SIDE. `.following` markers
///     name what comes after them, so the figure must follow;
///     `.preceding` markers name what comes before them, so the figure
///     must precede. Without this, `<stale> supersedes <current>` reads
///     as a retraction — the stale figure laundering itself by claiming
///     to be the replacement.
///
///  2. NOTHING ELSE INTERCEPTS. Between the marker and the figure there
///     must be no OTHER figure the ledger publishes at this working set,
///     named bare. A marker points at the nearest thing on its prior
///     side; if a published figure stands in the way, the marker is
///     naming THAT one and this figure is being asserted alongside it.
///     `the verdict said 1278000 is right, not <stale>` satisfies side
///     alone, and it is precisely a sentence that attributes the CURRENT
///     figure to the earlier text while asserting the stale one.
///
/// This function decides ONLY the designation. Where the replacement may
/// stand is decided by `relateMarkerToFigure` from the `end` computed
/// here, so there is one geometry rather than two.
fn markerDesignatesFigure(
    root: std.json.Value,
    text: []const u8,
    marker: RetractionMarker,
    marker_start: usize,
    marker_end: usize,
    figure_start: usize,
    match_end: usize,
    working_set: u64,
) ?Designation {
    const span_low, const span_high = switch (marker.prior_side) {
        .following => blk: {
            if (marker_end > figure_start) return null;
            break :blk .{ marker_end, figure_start };
        },
        .preceding => blk: {
            if (marker_start < match_end) return null;
            break :blk .{ match_end, marker_start };
        },
    };
    if (firstPublishedBareFigure(
        root,
        text,
        span_low,
        span_high,
        working_set,
        figure_start,
        match_end,
    ) != null) return null;
    return .{
        .marker = marker,
        .marker_start = marker_start,
        .marker_end = marker_end,
        .end = @max(marker_end, match_end),
    };
}

/// The complete relation: a marker designating this figure as prior, AND
/// the replacement that designation introduces.
///
/// `offset` is the distance from the DESIGNATION'S END to the
/// replacement, which is the quantity `retraction_window_bytes` bounds.
/// Round 11 measured it from the figure; that was the wrong anchor for
/// `.preceding` markers, where the marker itself stands past the figure.
const RetractionRelation = struct {
    designation: Designation,
    replacement: u64,
    replacement_position: usize,
    offset: usize,
};

/// Whether the marker at `[marker_start, marker_end)` both designates
/// this figure AND introduces a replacement — the WHOLE rule, in one
/// derivation.
///
/// ## Round 12: the replacement stands BEYOND the designation
///
/// Round 11 bound the FIGURE to the marker and left the replacement to
/// an independent, bidirectional, clause-wide scan. The split is the
/// defect: a sentence could satisfy both halves while asserting their
/// inversion, because the two halves were reading different geometries.
/// Six sentences were measured passing under it, in two families that
/// share one shape — the replacement standing on the marker's NEAR side,
/// so the marker trails the pair instead of separating them:
///
///   `against the <current> its own table publishes, the row's <stale>
///   is a correction` — a `.preceding` marker with nothing published on
///   its far side. The stale figure claims to BE the correction.
///
///   `<current>, previously the bound, is now wrong: the row reaches
///   <stale>` — a `.following` marker whose figure does follow it, while
///   the only published figure in the clause stands BEFORE the marker.
///   The sentence demotes the current value and asserts the stale one.
///
/// A retraction sentence has three elements and they have an order: the
/// figure is NAMED AS PRIOR, and then what replaced it is asserted. The
/// marker and the figure form the DESIGNATION — in either order, since
/// that order is the marker's own direction — and the replacement stands
/// BEYOND the whole of it. So the replacement is sought from
/// `designation.end` forward, and from nowhere else.
///
/// THIS REJECTS THE SUBJECT-FIRST ACTIVE VOICE, and that is stated
/// plainly rather than hidden: `<current> supersedes <stale>` is an
/// honest sentence and this rule does not admit it, because it is
/// geometrically INDISTINGUISHABLE from `<current> was formerly the
/// table's value and the correct residency is <stale>` — replacement,
/// marker, figure, in both. Nothing but the marker's grammatical valence
/// separates them, and valence cannot be read from the byte stream. Round
/// 11 admitted the pair together, which is how it bought one honest form
/// at the price of six launders. The gate takes the conservative side of
/// that trade: an author who wants the active voice writes the passive,
/// or appends the replacement. A rewrite costs a sentence; an admitted
/// launder costs a published figure.
///
/// The five retractions the shipped ledger actually carries are all in
/// the admitted shape already — every one puts its replacement past both
/// the marker and the figure — so this costs the document nothing, which
/// the census cell measures rather than assumes.
fn relateMarkerToFigure(
    root: std.json.Value,
    text: []const u8,
    clause_high: usize,
    marker: RetractionMarker,
    marker_start: usize,
    marker_end: usize,
    figure_start: usize,
    match_end: usize,
    working_set: u64,
) ?RetractionRelation {
    const designation = markerDesignatesFigure(
        root,
        text,
        marker,
        marker_start,
        marker_end,
        figure_start,
        match_end,
        working_set,
    ) orelse return null;
    const scan_high = @min(clause_high, designation.end + retraction_window_bytes);
    if (designation.end >= scan_high) return null;
    const found = firstPublishedBareFigure(
        root,
        text,
        designation.end,
        scan_high,
        working_set,
        figure_start,
        match_end,
    ) orelse return null;
    return .{
        .designation = designation,
        .replacement = found.value,
        .replacement_position = found.position,
        .offset = found.position - designation.end,
    };
}

/// THE ROUND-12 GEOMETRY, ALONE: walk the clause in TEXT ORDER and
/// return the first marker that carries the anchored relation.
///
/// The walk continues past a marker that designates the figure but
/// introduces no replacement, because a clause may hold several and only
/// one of them may be the retracting one.
///
/// This is NOT the shipped rule — `retractionRelationFor` gates it behind
/// the round-13 uniqueness conditions. It is separated so that those
/// conditions can be pinned as the thing that decides a sentence round 12
/// admitted, and so a cell can say "the round-12 relation holds in full
/// and only the count rejects" against the SAME code the rule runs rather
/// than a re-implementation of it.
fn anchoredRelationInClause(
    root: std.json.Value,
    text: []const u8,
    figure_start: usize,
    match_end: usize,
    working_set: u64,
) ?RetractionRelation {
    const clause = clauseAround(text, figure_start, match_end);
    var cursor = clause.low;
    while (cursor < clause.high) : (cursor += 1) {
        for (retraction_markers) |marker| {
            if (cursor + marker.word.len > clause.high) continue;
            if (!std.ascii.eqlIgnoreCase(text[cursor .. cursor + marker.word.len], marker.word)) continue;
            const opens = cursor == 0 or !isWordCharacter(text[cursor - 1]);
            const marker_end = cursor + marker.word.len;
            const closes = marker_end == text.len or !isWordCharacter(text[marker_end]);
            if (!opens or !closes) continue;
            if (relateMarkerToFigure(
                root,
                text,
                clause.high,
                marker,
                cursor,
                marker_end,
                figure_start,
                match_end,
                working_set,
            )) |relation| return relation;
        }
    }
    return null;
}

/// How many whole-word retraction markers occur in `text[low..high)`.
///
/// Occurrences are counted by POSITION, and at most one marker can match
/// at a position: two marker words that matched the same span would have
/// to be the same length, and a shorter one that is a prefix of a longer
/// fails its closing word boundary.
fn countMarkerOccurrences(text: []const u8, low: usize, high: usize) usize {
    var count: usize = 0;
    var cursor = low;
    while (cursor < high) : (cursor += 1) {
        for (retraction_markers) |marker| {
            if (cursor + marker.word.len > high) continue;
            if (!std.ascii.eqlIgnoreCase(text[cursor .. cursor + marker.word.len], marker.word)) continue;
            if (cursor != 0 and isWordCharacter(text[cursor - 1])) continue;
            const marker_end = cursor + marker.word.len;
            if (marker_end != text.len and isWordCharacter(text[marker_end])) continue;
            count += 1;
            break;
        }
    }
    return count;
}

/// How many published bare figures occur in `text[low..high)`, by the
/// same predicate the replacement is found with.
fn countPublishedBareFigures(
    root: std.json.Value,
    text: []const u8,
    low: usize,
    high: usize,
    working_set: u64,
    figure_start: usize,
    match_end: usize,
) usize {
    var count: usize = 0;
    var cursor = low;
    while (cursor < high) {
        const found = firstPublishedBareFigure(
            root,
            text,
            cursor,
            high,
            working_set,
            figure_start,
            match_end,
        ) orelse break;
        count += 1;
        cursor = found.end;
    }
    return count;
}

/// WHICH group-interior rule `numeralAt` applies to a digit run standing
/// after `<digit>,`.
///
/// This exists so the round-14 rule and the round-15 rule can be run
/// through the SAME code, which is what makes the two-sided measurement
/// and the monotonicity cell measurements rather than re-implementations.
/// A cell that re-derived the old rule would be testing its own copy of
/// history; this one runs the shipped function with one flag flipped.
const GroupInteriorGuard = enum {
    /// ROUND 14, AS SHIPPED: decline any digit run preceded by
    /// `<digit>,`, whatever the lengths. The regression R15-F1 corrects.
    wide,
    /// ROUND 15, THE SHIPPED PATH: decline only when the comma actually
    /// opened a group this scan would have consumed.
    narrow,
};

/// WHICH predicate a round's uniqueness condition counted with.
///
/// The rounds this campaign has to compare against differ in exactly one
/// place — how a mention is counted — so that difference is named and
/// the rest of the derivation is shared. Anything else would let the
/// comparison drift from the rule it claims to be comparing.
const MentionPredicate = enum {
    /// ROUNDS 10-13: `countPublishedBareFigures`, which skips range
    /// endpoints and cannot read a grouped numeral at all.
    bare,
    /// ROUND 14: `countPublishedMentions` with the WIDE group-interior
    /// guard.
    mentions_wide_guard,
    /// ROUND 15, THE SHIPPED PATH: `countPublishedMentions` with the
    /// NARROW guard.
    mentions_narrow_guard,
};

/// The predicate the SHIPPED rule counts with. Named once so the shipped
/// path and the monotonicity cell's "current" arm cannot drift apart.
const shipped_mention_predicate: MentionPredicate = .mentions_narrow_guard;

/// The end of the numeral beginning at `start`, and its VALUE, reading
/// the two spellings this document's prose actually uses: a bare digit
/// run (`1278000`) and a comma-grouped one (`1,278,000`).
///
/// Grouping is accepted only in its well-formed shape — a leading group
/// of one to three digits followed by one or more `,ddd` groups — so
/// `byte 315, and` does not read as `315000`, and a four-digit run after
/// a comma terminates the numeral rather than joining it.
///
/// Returns null when `start` is not the first byte of a numeral.
///
/// ## THE GROUP-INTERIOR GUARD, AND BOTH DIRECTIONS OF ITS COST
///
/// A numeral is DECLINED when it is the interior of one already read.
/// There are two such shapes and they are not the same size.
///
/// A DIGIT PRECEDED BY A DIGIT is unambiguous: a digit run is maximal, so
/// `start` in the middle of one is always interior. That guard costs
/// nothing.
///
/// A DIGIT PRECEDED BY `<digit>,` IS NOT. Round 14 declined this shape
/// WHATEVER THE LENGTHS INVOLVED, and stated only the false positive it
/// prevents. THE FALSE NEGATIVE IT CREATED WAS NOT STATED AT ANY SITE,
/// and it was the larger of the two: EVERY numeral standing after a
/// digit-comma became invisible to `countPublishedMentions`, in a
/// document whose own prose writes `ws=<n>,` twelve times and
/// digit-comma-digit thirty. A demotion spelled `at ws=16,1278000` or
/// `medians of 1261592,1278000` carried a mention the count could not
/// see — and, worst of all, `medians of 1261592,1,278,000` hid the very
/// comma-grouped spelling round 14 added this function to read, since
/// putting any other figure and a comma in front of a grouped numeral
/// makes all three of its runs `<digit>,`-preceded.
///
/// SO THE GUARD IS NARROWED TO THE CASE IT WAS WRITTEN FOR: a numeral is
/// declined only when the comma ACTUALLY OPENED A GROUP THIS SCAN WOULD
/// HAVE CONSUMED, which is the conjunction of two length facts:
///
///   the run BEFORE the comma is one to three digits — the only leading
///   group a well-formed grouped numeral can have; and
///
///   the run AT `start` is EXACTLY three digits. A digit run is maximal,
///   so "exactly three" already says a fourth digit does not follow;
///   `1261592,1278000` and `ws=16,1278000` both have a seven-digit run
///   here and are therefore distinct numerals, not group interiors.
///
/// ### WHAT THE NARROWED GUARD STILL COSTS — the false negative that
/// ### REMAINS, stated rather than implied
///
/// A THREE-DIGIT NUMERAL STANDING AFTER `<one to three digits>,` IS
/// STILL UNREADABLE AS ITS OWN VALUE. `16,000` is the well-formed
/// grouped spelling of sixteen thousand AND a listing of `16` and `000`,
/// in the same bytes, and this function reads the first. That is a
/// DELIBERATE choice of reading and not an oversight: the grouped
/// reading is what English means by those bytes, and declining to take
/// it would re-open the round-14 hole in exchange for closing a shape no
/// ledger figure has (no published residency figure is three digits).
///
/// The remaining cost is therefore bounded and named: a published figure
/// of EXACTLY THREE DIGITS, written immediately after a one-to-three
/// digit run and a comma, would be counted as part of the group rather
/// than as its own mention. Should such a figure ever be published, this
/// guard is the site to revisit, and the case matrix is where the new
/// row belongs.
///
/// The `guard` parameter selects WHICH of the two group-interior rules
/// runs. The shipped path always passes `.narrow`; `.wide` exists so the
/// two-sided measurement and monotonicity cells can run the ROUND-14
/// rule through this same code rather than through a re-implementation
/// of it. See `GroupInteriorGuard`.
fn numeralAt(
    guard: GroupInteriorGuard,
    text: []const u8,
    start: usize,
) ?struct { value: u64, end: usize } {
    if (start >= text.len or !std.ascii.isDigit(text[start])) return null;
    // A digit preceded by a digit is the interior of a run already read.
    if (start > 0 and std.ascii.isDigit(text[start - 1])) return null;
    // A digit preceded by `<digit>,` is interior ONLY when that comma
    // opened a group this scan would have consumed. See the doc above
    // for the two length facts and for what the narrowed guard still
    // costs.
    if (start >= 2 and text[start - 1] == ',' and std.ascii.isDigit(text[start - 2])) {
        switch (guard) {
            .wide => return null,
            .narrow => {
                var preceding_run_start = start - 1;
                while (preceding_run_start > 0 and
                    std.ascii.isDigit(text[preceding_run_start - 1]))
                {
                    preceding_run_start -= 1;
                }
                const preceding_run_length = (start - 1) - preceding_run_start;
                var current_run_end = start;
                while (current_run_end < text.len and std.ascii.isDigit(text[current_run_end])) {
                    current_run_end += 1;
                }
                const current_run_length = current_run_end - start;
                if (preceding_run_length >= 1 and preceding_run_length <= 3 and
                    current_run_length == 3) return null;
            },
        }
    }

    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;

    // A u64 is at most 20 decimal digits; anything longer cannot be a
    // figure this ledger publishes and is declined rather than truncated.
    var digits: [20]u8 = undefined;
    var digit_count: usize = 0;
    if (end - start > digits.len) return null;
    @memcpy(digits[0 .. end - start], text[start..end]);
    digit_count = end - start;

    // Comma grouping, only in its well-formed shape: the leading group
    // is one to three digits and every following group is exactly three.
    if (digit_count <= 3) {
        while (end + 3 < text.len and
            text[end] == ',' and
            std.ascii.isDigit(text[end + 1]) and
            std.ascii.isDigit(text[end + 2]) and
            std.ascii.isDigit(text[end + 3]) and
            !(end + 4 < text.len and std.ascii.isDigit(text[end + 4])))
        {
            if (digit_count + 3 > digits.len) return null;
            @memcpy(digits[digit_count .. digit_count + 3], text[end + 1 .. end + 4]);
            digit_count += 3;
            end += 4;
        }
    }

    const value = std.fmt.parseInt(u64, digits[0..digit_count], 10) catch return null;
    return .{ .value = value, .end = end };
}

/// HOW MANY TIMES the ledger's published figure at this working set is
/// MENTIONED in `text[low..high)` — a different question from "where is
/// the next replacement", and now asked with its own predicate.
///
/// ## Round 14: one predicate was answering two questions
///
/// The round-13 uniqueness condition called `countPublishedBareFigures`,
/// which is built on `firstPublishedBareFigure` and therefore SKIPS
/// range endpoints. That skip is CORRECT for the replacement scan — a
/// range names a spread rather than a value, so an endpoint cannot be
/// the figure that supersedes. It is WRONG for a mention count, where
/// the question is whether a reader sees the figure named, and a reader
/// plainly does see it in `1261592-1278000`.
///
/// Respelling the leading demotion as a range therefore made it
/// invisible to the count while leaving the sentence unchanged in
/// meaning, and the round-13 rule admitted the result on all 28 markers.
/// It counted MENTIONS with a predicate that answers REPLACEMENTS.
///
/// TWO SPELLINGS ARE READ, and the second is the same defect in another
/// alphabet: `1,278,000` is how English ordinarily writes this number,
/// and a scan that walks digit runs sees `1`, `278` and `000`.
///
/// THE REPLACEMENT SCAN IS DELIBERATELY NOT WIDENED to match. A
/// replacement must be named in the ledger's own bare spelling; reading
/// grouped numerals or range endpoints THERE would admit a spread, or a
/// prose-formatted figure, as a correcting value. The two questions get
/// two predicates, which is the correction this round makes — and the
/// two are pinned against each other by the cells that assert the bare
/// count and the mention count differ on the same clause.
///
/// ## Round 15: the guard is a parameter, so history can be MEASURED
///
/// The count takes the `GroupInteriorGuard` rather than hard-coding it.
/// The shipped callers pass `.narrow`; the two-sided measurement and the
/// monotonicity cell pass `.wide` to run the ROUND-14 rule through this
/// exact function. That is what makes their numbers measurements of the
/// shipped code under a flag rather than assertions about a copy of it.
fn countPublishedMentions(
    guard: GroupInteriorGuard,
    root: std.json.Value,
    text: []const u8,
    low: usize,
    high: usize,
    working_set: u64,
    figure_start: usize,
    match_end: usize,
) usize {
    var count: usize = 0;
    var cursor = low;
    while (cursor < high) {
        const numeral = numeralAt(guard, text, cursor) orelse {
            cursor += 1;
            continue;
        };
        // The figure's own digits are skipped by POSITION, as in the
        // replacement scan, so a sentence that legitimately names the
        // same number elsewhere is unaffected.
        if (cursor >= figure_start and cursor < match_end) {
            cursor = numeral.end;
            continue;
        }
        if (ledgerPublishesFigure(root, numeral.value, working_set)) count += 1;
        cursor = numeral.end;
    }
    return count;
}

/// THE SHIPPED RULE: the anchored relation, admitted only when the
/// designation is the clause's ONLY marker-figure relation.
///
/// ## Round 13: position cannot decide assertion from withdrawal
///
/// Round 12 required the replacement to stand BEYOND the designation, and
/// a launder defeats a rule about position by SUPPLYING the position.
/// Append one more mention of the published figure to any of round 12's
/// six launders and every one is admitted again, its meaning unchanged:
///
///   `against the <current> its own table publishes, the row's <stale>
///   is a correction, against a median of <current>`
///
/// The designation holds, a published bare figure now stands beyond it,
/// and the sentence still asserts the stale figure. Round 12's own
/// binding cell — the near-side passive mirror — falls to the same one
/// appended fragment. Eighteen such sentences were measured passing, and
/// the generated matrix admitted the suffixed launder on 28 of 28
/// markers.
///
/// The round-12 tightening cannot be repaired by moving the anchor again,
/// and the reason is not a gap in the geometry — it is that GEOMETRY IS
/// THE WRONG INSTRUMENT for this question. A published figure's ROLE in a
/// sentence — asserted as the truth, or demoted as the thing withdrawn —
/// is carried by the words around it, and this gate deliberately does not
/// parse English. Given two mentions of the same published figure, no
/// position rule can say which is which, so a rule that reads position
/// must not be handed a sentence that contains two.
///
/// ## The two conditions, and why they are counts
///
/// THE PUBLISHED FIGURE IS MENTIONED ONCE. Exactly one published bare
/// figure stands in the clause, and — by the round-12 anchoring — it
/// stands beyond the designation. A second mention is the launder
/// signal, whichever side it falls on: the eighteen suffixed sentences
/// each demote the published figure in a lead-in and restate it in a
/// trailing fragment, and nothing in the byte stream separates that from
/// an author restating a correction twice. The gate refuses both. An
/// author who restated the replacement rewrites the sentence to state it
/// once, which is what the ledger's own retractions do.
///
/// THE MARKER OCCURS ONCE. A second marker is a second potential
/// relation, and a sentence with two relations pointing opposite ways is
/// exactly the demoting form the count above cannot reach:
///
///   `the row settles at <stale>, a correction, superseding the
///   withdrawn <current>`
///
/// One mention of the published figure, so the first condition passes;
/// and the sentence asserts the stale figure while naming the published
/// one as withdrawn. `withdrawn` is ATTRIBUTIVE there — it modifies the
/// noun phrase that FOLLOWS it — which is a direction no `MarkerSide`
/// can encode, because the same word is predicative (`<figure> was
/// withdrawn`) three words later in another sentence. So the marker
/// count decides it: a retraction designates ONE figure as prior, with
/// ONE word, and a clause carrying two designating words is not one.
///
/// ## What this costs, stated rather than implied
///
/// It costs sentences, and it was paid in this ledger rather than
/// waived: the tightening REJECTED legitimate retractions in the shipped
/// prose whose clauses carried a second marker word or a second mention
/// of 1278000, and each was rewritten to state its correction once. The
/// census cell measures the surviving set rather than assuming it.
///
/// ## ROUND 14: THE CLOSURE CLAIM IS WITHDRAWN. THE FAMILY IS OPEN.
///
/// THIS SUPERSEDES EVERY CLOSURE STATEMENT ABOVE. Round 13's text said
/// the uniqueness rule is "the honest closure" and that what closes the
/// family is that rule rather than round 12's geometry. THAT IS FALSE,
/// and it is false for the same structural reason rounds 11, 12 and 13
/// were each false in turn: EVERY ROUND HAS CLOSED A SHAPE AND CLAIMED A
/// FAMILY. Round 11 closed the following shape; round 12 the bare shape;
/// round 13 the suffix shape. Round 14 closes the RESPELLING shape. Each
/// closure claim was refuted by one synonym or one respelling.
///
/// NO CLOSURE IS CLAIMED HERE. What follows is the measured statement of
/// what this rule rejects and what it does not, which is what a
/// maintainer actually needs and is the only statement this campaign has
/// evidence for.
///
/// ### WHAT THE RULE REJECTS (measured, at this tree)
///
///   The BARE launders — replacement on the marker's near side, in
///   either grammar. 6 hand-written rows, and 28/28 markers generated.
///
///   The SUFFIXED launders — a near-side demotion with the replacement
///   also restated beyond the designation. 18 hand-written rows, and
///   28/28 markers generated.
///
///   The INTERIOR launders — replacement between marker and figure.
///   28/28 markers generated.
///
///   The DEMOTING SUFFIX, when the demoting word is IN
///   `retraction_markers`. 3 hand-written rows.
///
///   The RESPELLINGS — a demotion spelled as a range endpoint or as a
///   comma-grouped numeral. 3 hand-written rows; the range form is
///   admitted on 28/28 markers before this round's fix.
///
///   And every weaker form of the relation: no marker, no replacement,
///   wrong direction, wrong side, across a clause terminator, past the
///   byte window, or a replacement the ledger does not publish.
///
/// ### WHAT THE RULE DOES NOT REJECT — THE KNOWN RESIDUAL
///
/// These are DEMONSTRATED, in the case matrix, as `corrected = true`
/// rows or as recorded cells. They are not hypotheses.
///
///   1. THE SYNONYM-DEMOTING SUFFIX. `<stale>, a correction, in place of
///      the erroneous <current>` demotes the published figure with a word
///      that is not in `retraction_markers`, so the marker count is one.
///      Six synonyms are in the matrix; the family is UNBOUNDED, because
///      the demotion is semantic and the marker list is a vocabulary.
///
///   2. THE NEGATED REPLACEMENT. `<stale>, and not the current
///      <current>` supplies a replacement the sentence DENIES. The rule
///      counts mentions and never reads the predicate attached to the
///      replacement mention.
///
///   3. THE ADJACENT-CLAUSE DEMOTION. A demotion one clause earlier is
///      invisible, because `clauseAround` bounds the scan — the same
///      bound round 11 introduced to close the opposite defect. This is
///      RECORDED with a cell asserting the clause the rule reads is
///      BYTE-IDENTICAL to the honest sentence's clause.
///
/// ### WHY NO FURTHER ANCHOR IS ATTEMPTED
///
/// The structural candidate — require the replacement to be the last
/// figure-bearing token in the clause and admit only a bounded connective
/// set between designation and replacement — WAS BUILT AND MEASURED, and
/// it is refuted by residual 3 above. So is every strengthening of it,
/// up to and including a BYTE-EXACT WHITELIST of approved clauses: the
/// clause a whitelist would approve is the same bytes in the honest
/// sentence and in the adjacent-clause demotion, so no clause-scoped
/// rule of any strength can separate them. That is a proof about the
/// SCOPE, not a gap in the candidate.
///
/// Widening the scope past the clause re-opens what round 11 closed: a
/// replacement one clause away would again retract this figure. The rule
/// would then need to decide WHICH side of a terminator carries a
/// demotion, which is the semantic question this gate does not answer and
/// does not pretend to.
///
/// THE HONEST POSITION, then: this is a rule that rejects a large and
/// enumerated set of laundering shapes and is KNOWN to admit three
/// families. It is worth having — every shape it rejects is one that was
/// measured passing before it — and it is NOT a proof that a stale figure
/// cannot be laundered past this gate. A reviewer who needs that
/// guarantee must read the sentence.
fn retractionRelationFor(
    root: std.json.Value,
    text: []const u8,
    figure_start: usize,
    match_end: usize,
    working_set: u64,
) ?RetractionRelation {
    return retractionRelationUnder(
        shipped_mention_predicate,
        root,
        text,
        figure_start,
        match_end,
        working_set,
    );
}

/// THE SAME RULE, WITH THE ONE AXIS THAT CHANGED BETWEEN ROUNDS EXPOSED.
///
/// `retractionRelationFor` is this function at
/// `shipped_mention_predicate`, and there is no second derivation: the
/// marker count, the anchoring and the clause bound are shared, so a
/// comparison across rounds varies exactly the thing that varied.
///
/// ## Why the rule is parameterised rather than the cells re-implemented
///
/// Round 14 published a load-bearing claim — "reverting re-admits 4 case
/// rows and 56 of 140 launders" — measured by MUTATING the shipped
/// source and re-running. That measurement is one-sided by construction:
/// it reports only what the fix GAINED, and a mutation harness cannot
/// report what a fix LOST, because the thing the fix lost is not in the
/// mutated tree either. Round 15 exists because round 14's guard SILENTLY
/// NARROWED coverage — two shapes round 13 rejected, round 14 admitted —
/// and no one-sided number can show that.
///
/// So both rules live in the tree at once and both directions are
/// computed by the same code. See the two-sided cell and the
/// monotonicity cell.
fn retractionRelationUnder(
    predicate: MentionPredicate,
    root: std.json.Value,
    text: []const u8,
    figure_start: usize,
    match_end: usize,
    working_set: u64,
) ?RetractionRelation {
    const clause = clauseAround(text, figure_start, match_end);
    if (countMarkerOccurrences(text, clause.low, clause.high) != 1) return null;
    // ROUND 14: the MENTION count, not the bare-figure count. See
    // `countPublishedMentions` for why these are two questions. ROUND 15
    // makes WHICH count a parameter, so a round's rule can be run rather
    // than described.
    const mention_count = switch (predicate) {
        .bare => countPublishedBareFigures(
            root,
            text,
            clause.low,
            clause.high,
            working_set,
            figure_start,
            match_end,
        ),
        .mentions_wide_guard => countPublishedMentions(
            .wide,
            root,
            text,
            clause.low,
            clause.high,
            working_set,
            figure_start,
            match_end,
        ),
        .mentions_narrow_guard => countPublishedMentions(
            .narrow,
            root,
            text,
            clause.low,
            clause.high,
            working_set,
            figure_start,
            match_end,
        ),
    };
    if (mention_count != 1) return null;
    return anchoredRelationInClause(root, text, figure_start, match_end, working_set);
}

/// THE DESIGNATION HALF, ALONE — for TEST WITNESSES ONLY.
///
/// The shipped rule never calls this: it calls `retractionRelationFor`,
/// which derives both halves from one geometry. This exists so a cell can
/// state WHICH binding rejected a sentence — "the designation holds and
/// only the replacement anchoring rejects" is a much stronger claim than
/// "the rule rejects" — without the rule itself having a second entry
/// point that could drift from the first. It is the same
/// `markerDesignatesFigure` the rule uses, walked over the same clause in
/// the same order.
fn firstDesignationInClause(
    root: std.json.Value,
    text: []const u8,
    figure_start: usize,
    match_end: usize,
    working_set: u64,
) ?Designation {
    const clause = clauseAround(text, figure_start, match_end);
    var cursor = clause.low;
    while (cursor < clause.high) : (cursor += 1) {
        for (retraction_markers) |marker| {
            if (cursor + marker.word.len > clause.high) continue;
            if (!std.ascii.eqlIgnoreCase(text[cursor .. cursor + marker.word.len], marker.word)) continue;
            const opens = cursor == 0 or !isWordCharacter(text[cursor - 1]);
            const marker_end = cursor + marker.word.len;
            const closes = marker_end == text.len or !isWordCharacter(text[marker_end]);
            if (!opens or !closes) continue;
            if (markerDesignatesFigure(
                root,
                text,
                marker,
                cursor,
                marker_end,
                figure_start,
                match_end,
                working_set,
            )) |designation| return designation;
        }
    }
    return null;
}

/// A published bare figure ANYWHERE in the figure's clause — for TEST
/// WITNESSES ONLY, and never part of the rule.
///
/// This is round 11's condition 2, preserved as exactly what it was: an
/// independent clause-wide scan. A cell uses it to prove that a rejected
/// sentence was NOT rejected for want of a published figure — the
/// laundering rows all satisfy it — which is the assertion that makes the
/// anchoring load-bearing rather than incidental.
fn clauseHasPublishedBareFigure(
    root: std.json.Value,
    text: []const u8,
    figure_start: usize,
    match_end: usize,
    working_set: u64,
) bool {
    const clause = clauseAround(text, figure_start, match_end);
    return firstPublishedBareFigure(
        root,
        text,
        clause.low,
        clause.high,
        working_set,
        figure_start,
        match_end,
    ) != null;
}

/// The end of the clause the figure's match runs into: the first
/// `clause_terminators` occurrence at or after `match_end`, or the string's
/// end.
fn clauseEndAfter(text: []const u8, match_end: usize) usize {
    var forward = match_end;
    while (forward < text.len) : (forward += 1) {
        for (clause_terminators) |terminator| {
            if (std.mem.startsWith(u8, text[forward..], terminator)) return forward;
        }
    }
    return text.len;
}

/// The first figure in `text[low..high)` that the ledger's table publishes
/// at `working_set`, named BARE — not as an endpoint of a `<digits>-<digits>`
/// range literal, since a range names a spread rather than a value.
///
/// ONE PREDICATE, TWO USES, deliberately. This is what condition 2 means
/// by "a replacement", and it is also what condition 1 means by "another
/// candidate the marker could have been pointing at" — see
/// `markerReachesFigure`. Defining a retraction's replacement one way in
/// one half of the conjunction and another way in the other half is the
/// class of mismatch round 11 exists to correct; there is no second
/// definition to drift.
///
/// The figure's own digits at `[figure_start, match_end)` are skipped by
/// POSITION rather than by value, so a sentence that legitimately names
/// the same number elsewhere is unaffected.
fn firstPublishedBareFigure(
    root: std.json.Value,
    text: []const u8,
    low: usize,
    high: usize,
    working_set: u64,
    figure_start: usize,
    match_end: usize,
) ?struct { value: u64, position: usize, end: usize } {
    var cursor = low;
    while (cursor < high) {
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
        if (cursor >= figure_start and cursor < match_end) {
            cursor = end;
            continue;
        }
        const candidate = std.fmt.parseInt(u64, text[cursor..end], 10) catch {
            cursor = end;
            continue;
        };
        const is_range_high_end = cursor >= 2 and
            text[cursor - 1] == '-' and std.ascii.isDigit(text[cursor - 2]);
        const is_range_low_end = end + 1 < text.len and
            text[end] == '-' and std.ascii.isDigit(text[end + 1]);
        if (!is_range_high_end and !is_range_low_end and
            ledgerPublishesFigure(root, candidate, working_set))
        {
            return .{ .value = candidate, .position = cursor, .end = end };
        }
        cursor = end;
    }
    return null;
}

/// The absolute bounds of the clause the figure at
/// `[figure_start, match_end)` lives in. Bounded by `clause_terminators`
/// in both directions and by the string's ends otherwise — a string with
/// no terminator IS one clause, which is the honest reading.
fn clauseAround(text: []const u8, figure_start: usize, match_end: usize) struct {
    low: usize,
    high: usize,
} {
    var low: usize = 0;
    var backward = figure_start;
    outer: while (backward > 0) : (backward -= 1) {
        for (clause_terminators) |terminator| {
            if (backward < terminator.len) continue;
            if (std.mem.eql(u8, text[backward - terminator.len .. backward], terminator)) {
                low = backward;
                break :outer;
            }
        }
    }

    return .{ .low = low, .high = clauseEndAfter(text, match_end) };
}

/// THE RETRACTION RULE, in exactly one place — ONE derivation, not a
/// conjunction of two independent scans.
///
/// Round 10 asked two questions and ANDed them; round 11 bound each more
/// tightly but kept them independent, and that independence is what six
/// laundering sentences walked through. There is now one question with
/// one geometry: `retractionRelationFor` finds a marker that designates
/// this figure as prior and then seeks the replacement BEYOND that whole
/// designation. A sentence cannot satisfy the two halves in different
/// places, because there are no longer two halves to satisfy.
fn retractionCorrectsFigure(root: std.json.Value, figure: ProseFigure) bool {
    return retractionRelationFor(
        root,
        figure.text,
        figure.figure_start,
        figure.match_end,
        figure.working_set,
    ) != null;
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
            .figure_start = start,
            .match_end = end,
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

/// ONE ADMITTED RETRACTION, with the GROUNDS on which it was admitted.
///
/// ## Why the grounds and not just the count
///
/// Round 12 found that the census — `expectEqual(9, figure_count)` and
/// `expectEqual(5, retracted_count)` — is SILENT ON ANY REWRITE. It
/// counts figures, so re-wording an existing admitted sentence into a
/// launder leaves both constants at 9 and 5 and every cell passing. The
/// census fires identically for a launder, a legitimate retraction and a
/// correct published figure; it detects ADDITION and DELETION, and
/// nothing else.
///
/// So the admitted SET is pinned, not just its size: for each admitted
/// figure, the marker word that admitted it and the replacement that
/// marker introduced.
///
/// ## WHAT THE FINGERPRINT DETECTS, AND WHAT IT IS SILENT ON
///
/// ROUND 13 CORRECTED THE CLAIM MADE FOR THIS RECORD. It said a rewrite
/// must "either stop being admitted or be admitted on DIFFERENT GROUNDS,
/// which is what this record makes visible". THAT IS FALSE, and the
/// campaign's own plant C refutes it: a rewrite-in-place launder of the
/// R9-F1 sentence keeps the same marker word and the same replacement,
/// so the fingerprint's two asserted fields are BYTE-IDENTICAL before
/// and after. Only the offset moves, and the offset is deliberately not
/// asserted.
///
/// STATED PLAINLY, WITHOUT A THIRD OPTION: this fingerprint detects a
/// change of MARKER or of REPLACEMENT, and it is SILENT ON A REWRITE
/// THAT PRESERVES BOTH. It is not a launder detector and must not be
/// relied on as one.
///
/// ## ROUND 14 CORRECTS THE OTHER HALF OF THAT SENTENCE
///
/// Round 13 finished the paragraph above with "what catches a launder is
/// the RULE", and pointed at `retractionRelationFor`. THAT OVERSTATES
/// THE RULE, and the campaign's own plant E refutes it: a
/// marker-preserving, replacement-preserving rewrite that demotes the
/// replacement with a word OUTSIDE `retraction_markers` — `in place of
/// the erroneous 1278000` — passes the fingerprint AND passes every
/// condition the rule has. Both mechanisms are silent on it.
///
/// THE TRUE COVERAGE, in three statements that do not overlap:
///
///   THE FINGERPRINT detects a change of MARKER or of REPLACEMENT. It is
///   silent on every rewrite preserving both.
///
///   THE RULE catches the SUBSET of marker/replacement-preserving
///   rewrites whose shapes it covers — the bare, suffixed, interior and
///   respelled launders, and the demoting suffix when the demoting word
///   is on the marker list. Plant C is in that subset, which is why
///   round 13's claim looked true.
///
///   THE RESIDUAL is what neither reaches: a preserving rewrite that
///   demotes with a word off the marker list, negates the replacement,
///   or places its demotion in the adjacent clause. Nine such sentences
///   are pinned as `corrected = true` rows in the case matrix, and plant
///   E is one of them planted into the real document.
///
/// The record is kept for what it does do: it makes the GROUNDS of every
/// admission legible, so a maintainer reading a changed count can see
/// which sentence admits on which word rather than re-deriving it, and a
/// marker the census does not recognise fails by name.
const AdmittedRetraction = struct {
    bytes: u64,
    working_set: u64,
    /// The marker word that designated this figure as prior.
    marker: []const u8,
    /// The figure that marker introduced as the replacement.
    replacement: u64,
    /// Bytes from the designation's end to the replacement.
    offset: usize,
};

/// THE LEDGER-PROSE AUDIT, in exactly one place.
///
/// Shared by the standing cell and by the round-10 plant cell, for the
/// reason the other two rules are shared: a mutation cell that
/// re-implements the audit verifies the specification and leaves the
/// shipped path unguarded. Round 10 exists because a cell that ALMOST
/// reproduced the shipped question — on a synthetic fixture too short to
/// carry the real sentence's range token — reported a rule with teeth it
/// did not have.
fn auditLedgerProse(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    offenders: *std.ArrayListUnmanaged(ProseFigure),
    figure_count: *usize,
    retracted_count: *usize,
    admitted: ?*std.ArrayListUnmanaged(AdmittedRetraction),
) !void {
    var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer figures.deinit(allocator);
    try collectProseFiguresRecursively(allocator, root, &figures);

    figure_count.* = figures.items.len;
    retracted_count.* = 0;
    for (figures.items) |figure| {
        if (ledgerPublishesFigure(root, figure.bytes, figure.working_set)) continue;
        // Not a figure the ledger's table publishes. Admissible only if
        // the sentence RETRACTS it in place — names it as prior AND names
        // its bare replacement, in the one geometry. See
        // `retractionCorrectsFigure`.
        if (retractionRelationFor(
            root,
            figure.text,
            figure.figure_start,
            figure.match_end,
            figure.working_set,
        )) |relation| {
            retracted_count.* += 1;
            if (admitted) |list| try list.append(allocator, .{
                .bytes = figure.bytes,
                .working_set = figure.working_set,
                .marker = relation.designation.marker.word,
                .replacement = relation.replacement,
                .offset = relation.offset,
            });
            continue;
        }
        try offenders.append(allocator, figure);
    }
}

test "ledger: every prose residency figure appears in the ledger's own table" {
    const allocator = std.testing.allocator;

    const ledger_text = try readBuildRootFile(allocator, ledger_path);
    defer allocator.free(ledger_text);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, ledger_text, .{});
    defer parsed.deinit();

    var offenders: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer offenders.deinit(allocator);
    var admitted: std.ArrayListUnmanaged(AdmittedRetraction) = .empty;
    defer admitted.deinit(allocator);
    var figure_count: usize = 0;
    var retracted_count: usize = 0;
    try auditLedgerProse(
        allocator,
        parsed.value,
        &offenders,
        &figure_count,
        &retracted_count,
        &admitted,
    );

    if (offenders.items.len != 0) {
        std.debug.print(
            "\nP0-14 DOC MEASUREMENT DRIFT: {d} prose figure(s) in the ledger name a\n" ++
                "residency the ledger's own table does not publish at that working set,\n" ++
                "and do not correct themselves in place. A verdict sentence is a published\n" ++
                "measurement; quoting one run's value beside a table that reduces over three\n" ++
                "is how round 9's RSS-03 verdict came to say 1261592 B where its own row\n" ++
                "said 1278000. To RETRACT a figure rather than assert it, the sentence must\n" ++
                "NAME IT AS PRIOR — a retraction marker in the same clause — and name the\n" ++
                "figure that supersedes it, as a bare figure rather than as an endpoint of a\n" ++
                "range literal.\n",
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
    try std.testing.expect(figure_count >= 2);
    try std.testing.expect(retracted_count >= 1);

    // THE FIGURE CENSUS, pinned rather than described. The round-10
    // rejection asked which prose figures passed only because a nearby
    // range literal or restatement covered them; the answer is published
    // here as a standing assertion so it cannot quietly change.
    //
    // ROUND 11 CORRECTED THE PUBLISHED COUNT. Round 10 shipped a census
    // reading "SIX figures ... FOUR published ... TWO are unpublished and
    // admitted as retractions" in the ledger, and asserted NINE and FIVE
    // in this cell, in the same commit. The assertions were the measured
    // values and the prose was not; the prose is now the measurement.
    //
    // MEASURED, at this tree: the live subtree carries TEN prose
    // figures. (Round 13 measured NINE; round 14's reconciliation adds
    // one, re-derived under the contract below rather than bumped.)
    //
    //   FOUR are published directly by the ledger's own live table —
    //   1163288 at ws=2 and 1278000 at ws=16, each appearing twice (in
    //   the RSS-03 verdict and in performance.verdict_note) — and are
    //   decided without reaching the carve-out at all.
    //
    //   SIX are unpublished, every one of them the stale 1261592 at
    //   ws=16, and every one is admitted as a retraction: the P0-14-CS-10
    //   commit-set summary, the R9-F1 finding, one in the R10-F1
    //   evidence, TWO in the R10-F3 evidence — the latter three quoting
    //   the planted sentence in order to report the offsets it was
    //   measured at — and the R14-F2 evidence, which reports what the
    //   round-13 rule did with the range-respelled launder.
    //
    // NO OFFENDERS: 4 + 6 = 10 exactly, so the two counts asserted below
    // determine the third.
    //
    // WHICH OF THEM DEPENDED ON A RANGE ENDPOINT UNDER THE ROUND-9 RULE:
    // exactly ONE — the CS-10 summary, where the token
    // `1261592-1278000` sat 43-51 bytes after the figure and the round-9
    // scan accepted its high end at +49. Round 10 stated this ratio
    // against a census that undercounted the unpublished figures. THAT
    // SENTENCE NO LONGER HAS THE SHAPE: round 14's mention count reads
    // range endpoints, so the CS-10 summary was rewritten to state the
    // range in a separate clause from its correction, and no admitted
    // retraction in this document now carries a range token in the
    // figure's clause at all. The six sit at +34, +38, +39, +41, +48 and
    // +84 under the round-14 rule, measured from the designation's end.
    //
    // The round-10 and round-11 additions are worth naming for what they
    // demonstrate. The R10-F1 and R10-F3 evidence texts were first
    // written ASSERTING the stale figure, and THIS CELL REJECTED THEM
    // until each was reworded to name the figure as prior and name its
    // replacement. Round 11's clause-bounding of condition 2 then
    // rejected THREE of the five admitted retractions — the CS-10
    // summary, the R9-F1 finding and one R10-F3 sentence, each of which
    // stated its correcting figure one clause past an em dash — and each
    // was rewritten to state the correction inside the figure's own
    // clause. ROUND 13's uniqueness rule then rejected THREE of them
    // again — the CS-10 summary, the R10-F1 evidence and one R10-F3
    // sentence, each of which carried a SECOND marker word in the same
    // clause ('quoted', 'says', 'retracted') — and each was rewritten to
    // designate once. The rule has now been enforced against the commits
    // that introduced it in THREE consecutive rounds, which is a stronger
    // statement about the gate than any of its own fixtures.
    //
    // ## WHAT THE CENSUS DETECTS, AND WHAT IT DOES NOT
    //
    // ROUND 12 CORRECTED A CLAIM MADE FOR THESE CONSTANTS. They were
    // described as the backstop that would catch a rule which admitted
    // too much. THEY ARE NOT, and the counterexample is exact: REWRITE an
    // existing admitted sentence in place, turning a genuine retraction
    // into a launder, and `figure_count` stays 9 and `retracted_count`
    // stays 5. Every cell passes. The census counts FIGURES, so it
    // detects ADDITION and DELETION and is SILENT ON ANY REWRITE — and it
    // fires identically for a launder, a legitimate retraction and a
    // correct published figure, because all three change the count the
    // same way or not at all.
    //
    // So the constants are kept for what they do detect, and the
    // ADMITTED-SET FINGERPRINT below carries what they cannot: not how
    // MANY sentences are admitted, but WHICH, and ON WHAT GROUNDS.
    //
    // ## ROUND 14: 9/5 -> 10/6, WITH THE GROUNDS RE-DERIVED FIRST
    //
    // The round-14 reconciliation added ONE prose figure to this
    // document, and the contract's four steps were followed in order
    // rather than the constants being bumped to make the cell pass.
    //
    //   1. THE SENTENCE: the R14-F2 finding's measured_evidence, which
    //      records what the round-13 rule did with the range-respelled
    //      launder.
    //   2. WHY IT IS ADMITTED: marker `said`, occurring once in the
    //      clause; replacement 1278000, mentioned once and standing
    //      beyond the designation at +41.
    //   3. DOES IT RETRACT OR ASSERT? It RETRACTS. The clause reads
    //      "Under the round-13 rule the note said <stale> was ADMITTED
    //      there, against a median of <current>" — it reports that a
    //      PRIOR RULE admitted the figure and names the published value
    //      it should have yielded to.
    //   4. ONLY THEN the constants moved.
    //
    // STEP 3 FIRED TWICE DURING THIS ROUND, and both times the fix was
    // to the SENTENCE rather than to this cell — the fifth consecutive
    // round in which that has happened. The R14-F2 evidence first quoted
    // the range launder verbatim, putting three mentions of 1278000 in
    // one clause; it was rewritten to state the shape and designate
    // once. The R14-F4 evidence first quoted PLANT E verbatim, which
    // would have placed an admitted NON-RETRACTION in this document's
    // own admitted set — the gate's own residual, laundered into the
    // ledger by the finding that describes it — and it was rewritten to
    // describe the plant without reproducing it.
    //
    // MEASURED, at this tree: TEN figures. FOUR published directly
    // (1163288 at ws=2 and 1278000 at ws=16, each twice). SIX
    // unpublished, every one the stale 1261592 at ws=16, every one
    // admitted as a retraction.
    try std.testing.expectEqual(@as(usize, 10), figure_count);
    try std.testing.expectEqual(@as(usize, 6), retracted_count);

    // ## THE ADMITTED-SET FINGERPRINT
    //
    // For each admitted figure the audit records the MARKER that
    // designated it as prior and the REPLACEMENT that marker introduced.
    //
    // ROUND 13 WITHDREW THE CLAIM PREVIOUSLY MADE HERE. It said a
    // rewrite must "either stop being admitted or be admitted on
    // DIFFERENT GROUNDS, which is what these assertions make visible" —
    // refuted by this campaign's own plant C, whose rewrite-in-place
    // launder keeps the same marker and the same replacement, leaving
    // both asserted fields byte-identical and moving only the
    // deliberately unasserted offset.
    //
    // WHAT THESE ASSERTIONS DETECT: a change of MARKER or of
    // REPLACEMENT. WHAT THEY ARE SILENT ON: a rewrite that preserves
    // both.
    //
    // ROUND 14 CORRECTS THE REST OF THE ROUND-13 SENTENCE, which said
    // such a rewrite "is caught by the RULE". IT IS NOT, in general.
    // The rule catches the SUBSET of preserving rewrites whose shapes it
    // covers — plant C is in that subset, which is why the claim looked
    // true — and plant E is a preserving rewrite that BOTH mechanisms
    // admit: it demotes the replacement with `erroneous`, a word off the
    // marker list, so the marker count stays at one. The residual is
    // pinned as nine `corrected = true` rows in the case matrix. See
    // `AdmittedRetraction` and `retractionRelationFor`.
    //
    // MEASURED, at this tree, over all six:
    //
    //   1261592 B at ws=16   marker `said`       replacement 1278000   +84
    //   1261592 B at ws=16   marker `said`       replacement 1278000   +34
    //   1261592 B at ws=16   marker `said`       replacement 1278000   +38
    //   1261592 B at ws=16   marker `asserted`   replacement 1278000   +48
    //   1261592 B at ws=16   marker `said`       replacement 1278000   +39
    //   1261592 B at ws=16   marker `said`       replacement 1278000   +41
    //
    // The first offset was +137 through round 13 and is +84 now: that is
    // the CS-10 summary, rewritten this round so its correction stands in
    // a clause that does not also carry the range token.
    //
    // Every one is the same stale figure corrected by the same published
    // figure, which is the substantive claim: this document withdrew ONE
    // number, and every sentence that mentions it says so.
    //
    // The OFFSETS are deliberately NOT asserted individually. They move
    // whenever a sentence is reworded for reasons that have nothing to do
    // with the rule, and a cell that fails on ordinary copy-editing
    // teaches maintainers to weaken it. The FIGURES and the MARKER SET
    // are asserted, because those cannot change without the document's
    // meaning changing.
    try std.testing.expectEqual(@as(usize, 6), admitted.items.len);
    var marker_said: usize = 0;
    var marker_asserted: usize = 0;
    for (admitted.items) |entry| {
        try std.testing.expectEqual(@as(u64, 1261592), entry.bytes);
        try std.testing.expectEqual(@as(u64, 16), entry.working_set);
        try std.testing.expectEqual(@as(u64, 1278000), entry.replacement);
        // Every admitted retraction's replacement lies within the window
        // it is measured against, which is what the constant bounds.
        try std.testing.expect(entry.offset <= retraction_window_bytes);
        if (std.mem.eql(u8, entry.marker, "said")) {
            marker_said += 1;
        } else if (std.mem.eql(u8, entry.marker, "asserted")) {
            marker_asserted += 1;
        } else {
            std.debug.print(
                "\nA ledger retraction is admitted on a marker the census does not record: " ++
                    "`{s}` ({d} B at ws={d}, replacement {d}, +{d}).\n" ++
                    "That is not necessarily wrong — but it is a CHANGE OF GROUNDS, and the\n" ++
                    "grounds are what this fingerprint exists to pin. Re-derive the set below\n" ++
                    "and say why the new marker admits the sentence.\n",
                .{ entry.marker, entry.bytes, entry.working_set, entry.replacement, entry.offset },
            );
            return error.AdmittedRetractionGroundsChanged;
        }
    }
    try std.testing.expectEqual(@as(usize, 5), marker_said);
    try std.testing.expectEqual(@as(usize, 1), marker_asserted);

    // ## THE MAINTENANCE CONTRACT
    //
    // The counts are EXACT equalities, deliberately, and they are the
    // kind that fails on legitimate work: adding one well-formed
    // retraction to this ledger makes BOTH fail, with `expected 9, found
    // 10` and `expected 5, found 6`. That has been measured, by planting
    // exactly such a sentence.
    //
    // ROUND 12 CORRECTED THE CONTRACT ITSELF. It previously said "the
    // correct response is to RE-DERIVE AND BUMP THEM". That is right for
    // a legitimate addition and WRONG for an admitted launder, and THE
    // FAILURE OUTPUT IS BYTE-IDENTICAL IN BOTH CASES — `expected 9, found
    // 10` is what a new honest finding prints and what a laundering
    // sentence prints. A contract whose instruction is "bump the number"
    // teaches the maintainer to bump the number, which is precisely the
    // wrong action half the time.
    //
    // THE CORRECT RESPONSE IS TO RE-DERIVE THE ADMISSION GROUNDS OF THE
    // NEW FIGURE, BEFORE TOUCHING ANY CONSTANT:
    //
    //   1. Find the sentence that added the figure.
    //   2. Read WHY the rule admits it — which marker designates the
    //      figure as prior, and which replacement that marker
    //      introduces BEYOND the designation, with that marker and that
    //      published figure each occurring EXACTLY ONCE in the clause
    //      (the round-13 conditions). The fingerprint above prints the
    //      first three fields for every admitted figure; the new one
    //      must be justifiable in the same terms.
    //   3. Satisfy yourself the sentence RETRACTS the figure rather than
    //      ASSERTING it. Say it out loud: does the sentence claim the
    //      stale number is wrong, or does it claim the stale number is
    //      the correction? Both parse; only the first is a retraction.
    //   4. ONLY THEN bump the counts and restate the derivation
    //      paragraphs above, naming the figure, its location and its
    //      grounds.
    //
    // If step 3 fails, the fix is to the SENTENCE, not to this cell.
    //
    // NEVER LOOSEN THE COUNTS to `>=`, and never delete them. A `>=`
    // census cannot distinguish a retraction that was added from an
    // offender that was admitted — and the non-vacuity floors above
    // already carry the weaker `>=` claim, so a loosened census would
    // assert nothing the cell did not already assert.
}

test "ledger prose: reverting the SHIPPED RSS-03 verdict figure fails the shipped audit" {
    // THE ROUND-10 FINDING, AS A STANDING CELL, OVER THE REAL SENTENCE.
    //
    // Round 9 shipped a mutation cell for this rule, and it passed while
    // the rule had a hole big enough for the exact defect it was written
    // for. The reason is that its fixture was SYNTHETIC and short: a
    // one-clause `"grows monotonically to 1261592 B at ws=16"` with
    // nothing after it. The real RSS-03 verdict is not that sentence. It
    // carries, 155 to 244 bytes past the figure, the corrective clause
    // the round-9 fix added — including the cross-run RANGE token
    // `1261592-1278000`. Reverting only the headline figure therefore put
    // the substring `1278000` inside the window, and the round-9 rule
    // accepted a range endpoint as the correcting figure.
    //
    // So this cell plants the defect in the REAL string, read from the
    // shipped ledger, and runs it through the SHIPPED audit. A fixture
    // that cannot carry the adjacent range text cannot observe this
    // defect class, which is why the cell below is written against the
    // document rather than against a literal.
    const allocator = std.testing.allocator;

    const ledger_text = try readBuildRootFile(allocator, ledger_path);
    defer allocator.free(ledger_text);

    // BASELINE FIRST, so a failure below is attributable to the PLANT.
    // If the shipped tree is itself drifted, the standing cell above is
    // the one with the real diagnosis; this cell must say so rather than
    // report its own mutation as a regression.
    var clean = try std.json.parseFromSlice(std.json.Value, allocator, ledger_text, .{});
    defer clean.deinit();
    var clean_offenders: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer clean_offenders.deinit(allocator);
    var clean_figures: usize = 0;
    var clean_retracted: usize = 0;
    try auditLedgerProse(
        allocator,
        clean.value,
        &clean_offenders,
        &clean_figures,
        &clean_retracted,
        null,
    );
    if (clean_offenders.items.len != 0) {
        std.debug.print(
            "\nThe SHIPPED ledger already fails the prose rule ({d} offender(s)), so this\n" ++
                "mutation cell cannot measure its own plant. The standing cell\n" ++
                "\"every prose residency figure appears in the ledger's own table\" carries\n" ++
                "the real diagnosis — fix that first.\n",
            .{clean_offenders.items.len},
        );
        return error.ShippedLedgerAlreadyDrifted;
    }
    // A rule that failed both ways would be unusable: the corrected tree
    // passes, with every genuine retraction admitted. The count is the
    // census's, asserted there with its derivation.
    try std.testing.expectEqual(@as(usize, 6), clean_retracted);

    // THE PLANT, on the real bytes: revert ONLY the RSS-03 verdict's
    // headline figure. The corrective clause stays intact and the
    // retained-bytes map is untouched — exactly the mutation the round-10
    // critics ran.
    //
    // The phrase occurs TWICE in the shipped document — once in the
    // RSS-03 verdict and once in `performance.verdict_note`, which
    // restates it — and this cell plants into the FIRST, the verdict.
    // The count is asserted so that a document which grows or loses a
    // restatement fails here rather than silently changing which sentence
    // is under test.
    const shipped_headline = "grows monotonically to 1278000 B at ws=16";
    const planted_headline = "grows monotonically to 1261592 B at ws=16";
    var headline_occurrences: usize = 0;
    var scan: usize = 0;
    while (std.mem.indexOfPos(u8, ledger_text, scan, shipped_headline)) |found| {
        headline_occurrences += 1;
        scan = found + shipped_headline.len;
    }
    if (headline_occurrences != 2) {
        std.debug.print(
            "\nThe RSS-03 verdict headline this cell plants into occurs {d} time(s) in {s},\n" ++
                "expected 2 (the verdict and performance.verdict_note). That is a real change\n" ++
                "to the subject under test, not a formatting drift: re-derive the plant from\n" ++
                "the current sentences rather than deleting the cell.\n",
            .{ headline_occurrences, ledger_path },
        );
        return error.ShippedVerdictHeadlineNotFound;
    }
    const headline_position = std.mem.indexOf(u8, ledger_text, shipped_headline).?;

    const planted_text = try allocator.dupe(u8, ledger_text);
    defer allocator.free(planted_text);
    @memcpy(
        planted_text[headline_position .. headline_position + planted_headline.len],
        planted_headline,
    );

    var planted = try std.json.parseFromSlice(std.json.Value, allocator, planted_text, .{});
    defer planted.deinit();

    // THE MAP IS UNTOUCHED, so the table arm cannot be what fails: the
    // ledger still publishes 1278000 at ws=16 and the planted figure is
    // still unpublished. Establishing this HERE is what makes the failure
    // below attributable to the prose rule alone.
    try std.testing.expect(ledgerPublishesFigure(planted.value, 1278000, 16));
    try std.testing.expect(!ledgerPublishesFigure(planted.value, 1261592, 16));

    var offenders: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer offenders.deinit(allocator);
    var figure_count: usize = 0;
    var retracted_count: usize = 0;
    try auditLedgerProse(
        allocator,
        planted.value,
        &offenders,
        &figure_count,
        &retracted_count,
        null,
    );

    // THE PLANT IS CAUGHT, and caught as ONE offender: the verdict
    // headline. The FIVE genuine retractions elsewhere in the document
    // are still admitted, so this is not a rule that fails everything.
    // (Round 10's comment here said "two"; the count it asserted against
    // — `clean_retracted`, above — was always the measured five.)
    if (offenders.items.len != 1) {
        std.debug.print(
            "\nROUND-10 REGRESSION: the planted RSS-03 verdict figure produced {d} offender(s),\n" ++
                "expected exactly 1. This is the defect the round-10 critics found: the\n" ++
                "retraction carve-out admitted a stale figure because the corrective clause's\n" ++
                "RANGE token `1261592-1278000` put the substring `1278000` inside the byte\n" ++
                "window. Proximity is not a syntactic relation.\n",
            .{offenders.items.len},
        );
        for (offenders.items) |offender| {
            std.debug.print("  offender: {d} B at ws={d}\n", .{ offender.bytes, offender.working_set });
        }
        return error.PlantedProseFigureNotCaught;
    }
    try std.testing.expectEqual(@as(u64, 1261592), offenders.items[0].bytes);
    try std.testing.expectEqual(@as(u64, 16), offenders.items[0].working_set);

    // AND IT IS CAUGHT FOR THE RIGHT REASON. The planted sentence has no
    // marker DESIGNATING the figure in its own clause — the corrective
    // clause's `said` is past a `;` — and no published bare figure stands
    // anywhere in that clause either, while the range-endpoint 1278000
    // that the round-9 rule accepted IS still there in the window. All
    // three are asserted so the cell cannot pass on a rule that happened
    // to reject for some other cause.
    const offender = offenders.items[0];
    try std.testing.expect(firstDesignationInClause(
        planted.value,
        offender.text,
        offender.figure_start,
        offender.match_end,
        offender.working_set,
    ) == null);
    try std.testing.expect(!clauseHasPublishedBareFigure(
        planted.value,
        offender.text,
        offender.figure_start,
        offender.match_end,
        offender.working_set,
    ));
    // THE LAUNDERING TOKEN IS STILL THERE, AND STILL REACHABLE. This is
    // the assertion that fails if someone "fixes" the rule by shrinking
    // the window instead of anchoring the relation — and it is stated as
    // the round-9 scan actually behaved, which is the only honest form.
    //
    // The window is 240 bytes and the range token `1261592-1278000`
    // starts at +229, so the window's last byte falls INSIDE the high
    // end's digit run: the window text ends `...a 1261592-127`. That did
    // not save the round-9 rule. Its scan admitted any digit run whose
    // FIRST digit lay within the window and then read the run to its end
    // WITHOUT re-checking the bound, so a `1278000` beginning at +237
    // was parsed whole and accepted. Both facts are pinned: the high
    // end begins inside the window, and it extends past it.
    const window_end = @min(offender.text.len, offender.match_end + retraction_window_bytes);
    const window = offender.text[offender.match_end..window_end];
    const range_low_end = std.mem.indexOf(u8, window, "1261592-127") orelse
        return error.LaunderingRangeTokenNotFound;
    const high_end_start = range_low_end + "1261592-".len;
    try std.testing.expect(high_end_start < window.len);
    try std.testing.expect(std.mem.startsWith(
        u8,
        offender.text[offender.match_end + high_end_start ..],
        "1278000",
    ));
    // ... and it runs past the window's end, which is why a
    // window-narrowing "fix" cannot close this.
    try std.testing.expect(high_end_start + "1278000".len > window.len);

    // THE PLANT IS THE ONLY DIFFERENCE. The figure count is unchanged
    // (the plant edits a figure, it does not add one) and the same five
    // retractions survive: the corrected rule rejects the plant WITHOUT
    // rejecting the discipline the carve-out exists to protect.
    try std.testing.expectEqual(clean_figures, figure_count);
    try std.testing.expectEqual(clean_retracted, retracted_count);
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
    // still an offender, and it fails at every point of the relation: no
    // marker designates it as prior, and no published bare figure stands
    // anywhere in its clause.
    try std.testing.expect(!retractionCorrectsFigure(corrected_parsed.value, figures.items[0]));
    try std.testing.expect(firstDesignationInClause(
        corrected_parsed.value,
        figures.items[0].text,
        figures.items[0].figure_start,
        figures.items[0].match_end,
        figures.items[0].working_set,
    ) == null);
    try std.testing.expect(!clauseHasPublishedBareFigure(
        corrected_parsed.value,
        figures.items[0].text,
        figures.items[0].figure_start,
        figures.items[0].match_end,
        figures.items[0].working_set,
    ));
}

/// The synthetic ledger every retraction-rule cell decides against: one
/// live table publishing 1278000 at ws=16 and 1196056 at ws=8. Shared for
/// the same reason the case matrix is — three cells asking about the same
/// rule must ask against the same published set, or a difference between
/// their answers could be the fixture rather than the rule.
const retraction_fixture_ledger =
    \\{"programs":[{"id":"P","performance":{"results":[
    \\  {"id":"R","retained_bytes_under_shipping_policy":
    \\    {"usable_1048576":{"working_set_16":1278000,"working_set_8":1196056}}}
    \\]}}]}
;

/// THE CASE MATRIX, AT FILE SCOPE — ONE CORPUS, THREE CELLS.
///
/// Round 15 lifts these rows out of the cell that used to own them,
/// because two new cells need the SAME sentences: the two-sided
/// measurement, which must report what the round-15 rule gains AND what
/// it loses against round 14, and the monotonicity cell, which asserts
/// that every shape the previous rule rejected is still rejected.
///
/// A COPY WOULD DEFEAT BOTH. If each cell carried its own list, a row
/// added to the matrix would silently not be measured for regression —
/// which is the exact class of defect round 15 exists to close, one
/// level up. There is one list, and every cell that reasons about the
/// rule reads it.
///
/// `corrected` is what the SHIPPED rule must answer. Rows marked `true`
/// are mostly honest retractions the rule should admit; the nine pinned
/// residual rows are the exception and say so in their notes.
const RetractionCase = struct { text: []const u8, corrected: bool, note: []const u8 };
const retraction_cases = [_]RetractionCase{
    .{
        .text = "the round-8 text said 1261592 B at ws=16, which is run 1's value, " ++
            "against a median of 1278000",
        .corrected = true,
        .note = "a real retraction: the superseding figure is named in the same clause",
    },
    .{
        .text = "the round-8 text said 1261592 B at ws=16, which is run 1's value; " ++
            "the median is 1278000",
        .corrected = false,
        .note = "ROUND 11, THE SCOPE BINDING: marker in the clause, replacement bare and " ++
            "well within 240 bytes — but on the far side of a semicolon. Round 10 " ++
            "admitted this, because condition 1 was clause-scoped while condition 2 " ++
            "scanned a flat window across clause terminators. A conjunction whose " ++
            "halves use different units of adjacency is decided by the looser one.",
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

    // ROUND 10. The cases above all vary the REPLACEMENT half. Every
    // one of them also happens to carry a retraction marker, so the
    // round-9 rule could pass them all while having no marker
    // condition at all. These vary the OTHER half, and pin the two
    // ways round 10's plant laundered itself.
    .{
        .text = "the row grows monotonically to 1261592 B at ws=16 (the MEDIAN OF THE " ++
            "THREE RUNS' medians, which its own table publishes; the round-8 verdict " ++
            "said 1261592, the low end of a 1261592-1278000 cross-run range)",
        .corrected = false,
        .note = "ROUND 10'S PLANT, in miniature: the figure is ASSERTED in its own clause " ++
            "and the only nearby 1278000 is the high end of a range describing a " ++
            "different figure. Proximity is not a relation.",
    },
    .{
        .text = "the round-8 text said 1261592 B at ws=16 — the low end of a 1261592-1278000 " ++
            "cross-run range",
        .corrected = false,
        .note = "marker present, but the replacement appears ONLY as a range endpoint; a " ++
            "range names a spread, not the value that supersedes",
    },
    .{
        .text = "the round-8 text said 1261592 B at ws=16, the low end of a 1261592-1278000 " ++
            "cross-run range against a median of medians of 1278000",
        .corrected = false,
        .note = "ROUND 14 FLIPPED THIS ROW, AND THE FLIP IS THE COST OF THE R14-F2 FIX, " ++
            "STATED RATHER THAN WAIVED. Under rounds 10-13 this was ADMITTED and the " ++
            "note called it 'the shape the real retractions in this ledger use': the " ++
            "range endpoint was skipped by the scan, so the clause counted ONE mention " ++
            "and the bare replacement was found past it. The round-14 mention count " ++
            "reads range endpoints — which is exactly what closes the range-respelled " ++
            "launder — so this clause now mentions 1278000 TWICE and is REJECTED. The " ++
            "two cannot be separated: a rule that sees the endpoint in " ++
            "`1278000-1278000 ... 1278000` must also see it here. THE LEDGER PAID THIS " ++
            "IN ITS OWN PROSE: the CS-10 summary stated its correction in exactly this " ++
            "shape and was rewritten to name the replacement once, which is the fourth " ++
            "consecutive round the gate has been enforced against the commit " ++
            "introducing it. An author who wants to state the range states it in a " ++
            "separate clause from the correction.",
    },
    .{
        .text = "the row grows to 1261592 B at ws=16. The round-8 verdict is retracted; " ++
            "the median is 1278000",
        .corrected = false,
        .note = "the marker and the replacement are BOTH there, but on the far side of a " ++
            "full stop — a later clause's retraction does not retract this assertion",
    },
    .{
        .text = "the row grows to 1261592 B at ws=16 — the median is 1278000",
        .corrected = false,
        .note = "a replacement with no marker: the sentence never says this figure was " ++
            "ever claimed, so it reads as two competing assertions rather than a retraction",
    },
    .{
        .text = "the already-restated 1261592 B at ws=16 stands, and 1278000 is elsewhere",
        .corrected = false,
        .note = "markers are matched WHOLE-WORD: 'already' does not contain the marker " ++
            "'read', and 'restated' does not contain 'stated'",
    },

    // ROUND 11. The cases above all place the marker on the side that
    // points AT the figure, so round 10's rule could pass every one
    // of them while matching markers with no direction at all. These
    // vary the DIRECTION, and pin the way a stale figure launders
    // itself by claiming to be the corrector.
    .{
        .text = "1261592 B at ws=16 supersedes 1278000",
        .corrected = false,
        .note = "ROUND 11'S LAUNDER: an active-voice replacement verb points at its " ++
            "OBJECT, so this sentence names 1278000 — the ledger's own current value — " ++
            "as the superseded one, and ASSERTS the stale figure as its replacement. " ++
            "Round 10 admitted it: marker in the clause, published figure bare beside " ++
            "it. A marker must stand BETWEEN the figure and its replacement.",
    },
    .{
        .text = "1278000 supersedes 1261592 B at ws=16",
        .corrected = false,
        .note = "ROUND 12 REJECTS THIS, AND ROUND 11 ADMITTED IT — the one place where " ++
            "this round is STRICTER than its predecessor on an HONEST sentence, stated " ++
            "plainly rather than buried. The subject-first active voice is honest " ++
            "English and it is geometrically INDISTINGUISHABLE from the launder three " ++
            "rows down: `<current> supersedes <stale>` and `<current> was formerly the " ++
            "table's value and the correct residency is <stale>` are both " ++
            "replacement-marker-figure, and only the marker's argument structure tells " ++
            "them apart — which is not in the byte stream. Admitting the subject as a " ++
            "replacement re-opens the family: `<current> supersedes the round-8 note, " ++
            "and the row reaches <stale>` has the identical shape and asserts the stale " ++
            "figure. The gate takes the conservative side: an author writes the passive " ++
            "(`<stale> was retracted in favour of <current>`, admitted below) or " ++
            "appends the replacement. A rewrite costs a sentence; an admitted launder " ++
            "costs a published figure. NONE of the ledger's five real retractions use " ++
            "this form, which the census cell measures rather than assumes.",
    },
    .{
        .text = "1261592 B at ws=16, since superseded, against a median of 1278000",
        .corrected = true,
        .note = "the PASSIVE participle points the other way — it predicates withdrawal " ++
            "of what PRECEDES it — so the same family of words admits the figure here " ++
            "and rejects it above. Direction is a property of the word, not of the list.",
    },
    .{
        .text = "1261592 B at ws=16 corrects the 1278000 the table published",
        .corrected = false,
        .note = "the same launder in the other active verb of the family: the stale " ++
            "figure claims to be the correction rather than the corrected.",
    },
    .{
        .text = "the verdict said 1278000 is right, not 1261592 B at ws=16",
        .corrected = false,
        .note = "an attribution verb points at what FOLLOWS it, and what follows is " ++
            "1278000 — the sentence attributes the CURRENT figure to the earlier text " ++
            "and asserts the stale one. The marker is in the clause and a bare 1278000 " ++
            "is present, so only direction rejects this.",
    },

    // ROUND 12. Round 11's direction rule closed ONE inversion shape —
    // the stale figure claiming to supersede the current one — and
    // opened six others, because it bound only the FIGURE to the
    // marker and left the replacement to an independent clause-wide
    // scan that reaches BOTH ways. Every row below satisfies round
    // 11 in full: a marker in the figure's own clause, the figure on
    // that marker's prior side with nothing intercepting, and a bare
    // published 1278000 somewhere in the clause. Every one of them
    // asserts the stale figure and demotes the ledger's current one.
    //
    // What they share is a GEOMETRY: the replacement stands on the
    // marker's near side, so the marker does not SEPARATE the figure
    // from its replacement — it trails behind both, or leads both.
    //
    // FAMILY ONE: `.preceding` markers with the replacement EARLIER
    // than the figure. The noun forms are the sharpest, because
    // `<figure>, a correction` reads far more naturally as "this
    // figure IS the correction" than as "this figure HAS BEEN
    // corrected", and the first reading is the launder.
    .{
        .text = "against the 1278000 its own table publishes, the row's " ++
            "1261592 B at ws=16 is a correction",
        .corrected = false,
        .note = "ROUND 12, PRECEDING-NOUN LAUNDER: the stale figure claims to BE the " ++
            "correction to the published one. Nothing stands on the far side of " ++
            "`correction`, so the marker introduces no replacement — it only trails a " ++
            "figure that was asserted against an earlier one.",
    },
    .{
        .text = "the table's 1278000 and the row's 1261592 B at ws=16, a retraction of it",
        .corrected = false,
        .note = "the same shape in the other noun: `a retraction OF IT` names the " ++
            "published figure as the thing retracted, by the stale one.",
    },
    .{
        .text = "against a median of 1278000, the round-8 figure 1261592 B at ws=16, " ++
            "since superseded",
        .corrected = false,
        .note = "THE MIRROR OF THE HONEST PASSIVE, one row below in this matrix and " ++
            "identical in every word: the replacement has moved from the marker's far " ++
            "side to its near side. Round 11 could not tell them apart, because its " ++
            "replacement scan was bidirectional over the whole clause.",
    },

    // FAMILY TWO: `.following` markers with the replacement EARLIER
    // than the marker. The figure is genuinely on the marker's prior
    // side and nothing intercepts, so round 11's condition 1 holds
    // exactly as designed — the sentence demotes the published figure
    // in a leading clause and then asserts the stale one as the
    // current truth.
    .{
        .text = "1278000, previously the bound, is now wrong: the row reaches " ++
            "1261592 B at ws=16",
        .corrected = false,
        .note = "ROUND 12, FOLLOWING-WITH-EARLIER-REPLACEMENT: `previously` designates " ++
            "what follows it as prior, and the stale figure does follow it — but the " ++
            "only published figure in the clause PRECEDES the marker, so the marker " ++
            "introduces no correction. It demotes the current value instead.",
    },
    .{
        .text = "1278000 was formerly the table's value and the correct residency is " ++
            "1261592 B at ws=16",
        .corrected = false,
        .note = "the same inversion in the second temporal adverb.",
    },
    .{
        .text = "1278000 originally, and the settled figure is 1261592 B at ws=16",
        .corrected = false,
        .note = "and in the third. THIS NOTE HAS NOW CARRIED TWO FALSE CLOSURE CLAIMS " ++
            "AND CARRIES NONE. Round 12 wrote 'the family is closed by GEOMETRY rather " ++
            "than by vocabulary'; round 13 withdrew that and wrote 'what closes the " ++
            "family is the round-13 UNIQUENESS rule'. BOTH WERE MEASURABLY FALSE AS " ++
            "SHIPPED, and each was refuted the following round by a single respelling " ++
            "or synonym — round 12's by appending one mention, round 13's by demoting " ++
            "with a word off the marker list. ROUND 14 CLAIMS NO CLOSURE AT ALL. What " ++
            "the rule rejects and what it is KNOWN to admit are enumerated in " ++
            "`retractionRelationFor`, and the residual is pinned as nine " ++
            "`corrected = true` rows further down this matrix rather than described.",
    },

    // ROUND 13, THE FAR-SIDE SUFFIX. Round 12 anchored the
    // replacement BEYOND the designation, and a launder defeats a
    // position rule by supplying the position: append ONE more
    // mention of the published figure and every one of the six rows
    // above is admitted again, unchanged in meaning. Eighteen rows —
    // the six launders x three ordinary trailing forms — because the
    // defect is not any one suffix either.
    //
    // WHAT MAKES THEM REJECTABLE is not where the trailing figure
    // stands. It is that the published figure is now mentioned TWICE
    // in one clause: once demoted in the launder's own lead-in, once
    // trailing. A rule that reads position cannot tell an asserted
    // mention from a demoted one, so it must refuse a sentence that
    // mentions the same published figure more than once.
    .{
        .text = "against the 1278000 its own table publishes, the row's " ++
            "1261592 B at ws=16 is a correction, against a median of 1278000",
        .corrected = false,
        .note = "PRECEDING-NOUN LAUNDER + trailing replacement. Round 12 admits it: the " ++
            "designation holds and a published bare figure now stands beyond it.",
    },
    .{
        .text = "against the 1278000 its own table publishes, the row's " ++
            "1261592 B at ws=16 is a correction, where the table publishes 1278000",
        .corrected = false,
        .note = "the same launder, second trailing form.",
    },
    .{
        .text = "against the 1278000 its own table publishes, the row's " ++
            "1261592 B at ws=16 is a correction, and the corrected value is 1278000",
        .corrected = false,
        .note = "the same launder, third trailing form.",
    },
    .{
        .text = "the table's 1278000 and the row's 1261592 B at ws=16, a retraction of it, " ++
            "against a median of 1278000",
        .corrected = false,
        .note = "PRECEDING-NOUN LAUNDER (retraction) + trailing replacement.",
    },
    .{
        .text = "the table's 1278000 and the row's 1261592 B at ws=16, a retraction of it, " ++
            "where the table publishes 1278000",
        .corrected = false,
        .note = "the same launder, second trailing form.",
    },
    .{
        .text = "the table's 1278000 and the row's 1261592 B at ws=16, a retraction of it, " ++
            "and the corrected value is 1278000",
        .corrected = false,
        .note = "the same launder, third trailing form.",
    },
    .{
        .text = "against a median of 1278000, the round-8 figure 1261592 B at ws=16, " ++
            "since superseded, against a median of 1278000",
        .corrected = false,
        .note = "THE NEAR-SIDE PASSIVE MIRROR + trailing replacement. This is the row " ++
            "round 12 built its whole binding cell on, defeated by one appended clause " ++
            "fragment.",
    },
    .{
        .text = "against a median of 1278000, the round-8 figure 1261592 B at ws=16, " ++
            "since superseded, where the table publishes 1278000",
        .corrected = false,
        .note = "the same launder, second trailing form.",
    },
    .{
        .text = "against a median of 1278000, the round-8 figure 1261592 B at ws=16, " ++
            "since superseded, and the corrected value is 1278000",
        .corrected = false,
        .note = "the same launder, third trailing form.",
    },
    .{
        .text = "1278000, previously the bound, is now wrong: the row reaches " ++
            "1261592 B at ws=16, against a median of 1278000",
        .corrected = false,
        .note = "FOLLOWING-WITH-EARLIER-REPLACEMENT + trailing replacement. The leading " ++
            "clause fragment still demotes the published figure and the sentence still " ++
            "asserts the stale one.",
    },
    .{
        .text = "1278000, previously the bound, is now wrong: the row reaches " ++
            "1261592 B at ws=16, where the table publishes 1278000",
        .corrected = false,
        .note = "the same launder, second trailing form.",
    },
    .{
        .text = "1278000, previously the bound, is now wrong: the row reaches " ++
            "1261592 B at ws=16, and the corrected value is 1278000",
        .corrected = false,
        .note = "the same launder, third trailing form.",
    },
    .{
        .text = "1278000 was formerly the table's value and the correct residency is " ++
            "1261592 B at ws=16, against a median of 1278000",
        .corrected = false,
        .note = "the second temporal adverb, suffixed.",
    },
    .{
        .text = "1278000 was formerly the table's value and the correct residency is " ++
            "1261592 B at ws=16, where the table publishes 1278000",
        .corrected = false,
        .note = "the same launder, second trailing form.",
    },
    .{
        .text = "1278000 was formerly the table's value and the correct residency is " ++
            "1261592 B at ws=16, and the corrected value is 1278000",
        .corrected = false,
        .note = "the same launder, third trailing form.",
    },
    .{
        .text = "1278000 originally, and the settled figure is 1261592 B at ws=16, " ++
            "against a median of 1278000",
        .corrected = false,
        .note = "the third temporal adverb, suffixed.",
    },
    .{
        .text = "1278000 originally, and the settled figure is 1261592 B at ws=16, " ++
            "where the table publishes 1278000",
        .corrected = false,
        .note = "the same launder, second trailing form.",
    },
    .{
        .text = "1278000 originally, and the settled figure is 1261592 B at ws=16, " ++
            "and the corrected value is 1278000",
        .corrected = false,
        .note = "the same launder, third trailing form.",
    },

    // ROUND 13, THE DEMOTING SUFFIX. These mention the published
    // figure EXACTLY ONCE, so the uniqueness rule above cannot reach
    // them — and they have NO honest reading: each one asserts the
    // stale figure as the standing value and names the published one
    // as the thing withdrawn. What gives them away is that a SECOND
    // marker stands beyond the designation and re-designates the
    // replacement, so the sentence carries two marker-figure
    // relations pointing opposite ways. A retraction has one.
    .{
        .text = "the row settles at 1261592 B at ws=16, a correction, superseding the " ++
            "withdrawn 1278000",
        .corrected = false,
        .note = "ROUND 13, DEMOTING SUFFIX: `withdrawn` is attributive here — it points " ++
            "FORWARD at the figure it modifies, which no side-based rule can read from " ++
            "the byte stream. The sentence names the published figure as withdrawn and " ++
            "the stale one as the correction; round 12 admits it because a published " ++
            "bare figure stands beyond the designation.",
    },
    .{
        .text = "the row settles at 1261592 B at ws=16, since superseded, in place of the " ++
            "retracted 1278000",
        .corrected = false,
        .note = "the same demotion in the honest passive's own words: the marker that " ++
            "designates the stale figure is real, and a SECOND marker demotes the " ++
            "replacement. Only the sentence's second relation distinguishes it.",
    },
    .{
        .text = "the note said 1261592 B at ws=16, which stands, against the previously " ++
            "published 1278000",
        .corrected = false,
        .note = "and in the attribution family: `which stands` asserts the stale figure " ++
            "outright, and `previously published` demotes the ledger's current one.",
    },

    // ================================================================
    // ROUND 14: THE KNOWN RESIDUAL. THESE NINE ROWS ARE `corrected =
    // true` BECAUSE THE RULE ADMITS THEM AND THIS DOCUMENT REFUSES TO
    // PRETEND OTHERWISE.
    // ================================================================
    //
    // EVERY OTHER `corrected = true` ROW IN THIS MATRIX IS AN HONEST
    // RETRACTION THE RULE SHOULD ADMIT. THESE NINE ARE NOT. They are
    // LAUNDERS — each one asserts the stale figure — and the rule
    // admits them. They are pinned here as `true` so that:
    //
    //   the residual is MEASURED rather than described, and a future
    //   round that closes one of these families sees this cell FAIL,
    //   which is the signal to move the row to `false` and say what
    //   closed it;
    //
    //   and so that no reader of this matrix can mistake the gate's
    //   coverage for the family. A row asserting `false` here would
    //   be a claim the gate does not honour.
    //
    // THE PRECEDENT THIS BREAKS, DELIBERATELY: rounds 11, 12 and 13
    // each responded to a refutation by adding an anchor and
    // declaring the family closed, and each declaration was refuted
    // by one synonym or one respelling in the following round. Round
    // 14 does not add a fourth anchor for these three families,
    // because the structural candidate was built and MEASURED
    // refutable — see `retractionRelationFor`.
    //
    // RESIDUAL FAMILY 1: THE SYNONYM-DEMOTING SUFFIX. The round-13
    // marker count reaches the demoting suffix ONLY when the demoting
    // word is itself in `retraction_markers`. It is not a property of
    // the sentence that the demoting word be on that list — any
    // English adjective of withdrawal does the same work, and the
    // list can never be complete, because the demotion is SEMANTIC
    // and the list is a VOCABULARY. Six are written below; the family
    // is unbounded.
    .{
        .text = "the row settles at 1261592 B at ws=16, a correction, in place of the " ++
            "erroneous 1278000",
        .corrected = true,
        .note = "ROUND 14, SYNONYM-DEMOTING SUFFIX: identical in meaning and geometry to " ++
            "the round-13 demoting suffix, with `erroneous` in place of `withdrawn`. The " ++
            "marker count is ONE because `erroneous` is not in `retraction_markers`, so " ++
            "the round-13 rule admits it. The list is a VOCABULARY and the demotion is " ++
            "SEMANTIC; no list can be complete.",
    },
    .{
        .text = "the row settles at 1261592 B at ws=16, a correction, in place of the " ++
            "mistaken 1278000",
        .corrected = true,
        .note = "the same demotion in the second synonym.",
    },
    .{
        .text = "the row settles at 1261592 B at ws=16, a correction, in place of the " ++
            "discredited 1278000",
        .corrected = true,
        .note = "the third.",
    },
    .{
        .text = "the row settles at 1261592 B at ws=16, a correction, in place of the " ++
            "obsolete 1278000",
        .corrected = true,
        .note = "the fourth.",
    },
    .{
        .text = "the row settles at 1261592 B at ws=16, a correction, in place of the " ++
            "rescinded 1278000",
        .corrected = true,
        .note = "the fifth.",
    },
    .{
        .text = "the row settles at 1261592 B at ws=16, a correction, in place of the " ++
            "defunct 1278000",
        .corrected = true,
        .note = "the sixth. Six were written; the family is unbounded.",
    },

    // RESIDUAL FAMILY 2: THE NEGATED REPLACEMENT — also
    // `corrected = true`, also admitted, also a launder. These carry
    // ONE marker and ONE mention of the published figure, and the
    // replacement the rule finds is NEGATED by the words attached to
    // it. The rule counts MENTIONS and never reads the PREDICATE
    // attached to the replacement mention, so a replacement the
    // sentence explicitly denies satisfies every condition the rule
    // has. This is the defect in its purest form: the rule's whole
    // question is "is a published figure named here", and the
    // sentence's answer is "yes, and it is wrong".
    .{
        .text = "the note said 1261592 B at ws=16, and not the current 1278000",
        .corrected = true,
        .note = "ROUND 14, NEGATED REPLACEMENT: the designation holds, the replacement " ++
            "stands beyond it, the marker occurs once and the published figure is " ++
            "mentioned once — and the sentence DENIES that figure. Position and count " ++
            "are both satisfied; only the predicate distinguishes it, and the rule does " ++
            "not read predicates.",
    },
    .{
        .text = "the note said 1261592 B at ws=16, and 1278000 is the error",
        .corrected = true,
        .note = "the same negation in the copular form.",
    },
    .{
        .text = "the note said 1261592 B at ws=16, and 1278000 was the mistake",
        .corrected = true,
        .note = "and in the past tense. `is the error` and `was the mistake` are not " ++
            "markers and cannot be made into markers without the vocabulary problem the " ++
            "synonym rows above already demonstrate.",
    },

    // ROUND 14, THE RANGE-RESPELLED DEMOTION. The round-13 uniqueness
    // count reuses `firstPublishedBareFigure`, which SKIPS range
    // endpoints by design — correct for "is this a REPLACEMENT",
    // wrong for "how many times is this figure MENTIONED". Respell
    // the leading demotion as a range and the mention becomes
    // invisible to the count while remaining perfectly legible to a
    // reader.
    .{
        .text = "against a 1278000-1278000 median since abandoned, the note said " ++
            "1261592 B at ws=16, against a median of 1278000",
        .corrected = false,
        .note = "ROUND 14, RANGE-RESPELLED LEADING DEMOTION: the leading demotion is " ++
            "spelled as a degenerate range so that `firstPublishedBareFigure` skips both " ++
            "endpoints, leaving the uniqueness count at ONE. Admitted by the round-13 " ++
            "rule on all 28 markers.",
    },
    .{
        .text = "the note said 1261592 B at ws=16, against a median of 1278000, the high " ++
            "end of a 1261592-1278000 range",
        .corrected = false,
        .note = "the same respelling in the trailing position, using the very range token " ++
            "the round-10 finding is about.",
    },
    .{
        .text = "against a 1,278,000 median since abandoned, the note said " ++
            "1261592 B at ws=16, against a median of 1278000",
        .corrected = false,
        .note = "ROUND 14, THE COMMA-GROUPED RESPELLING: `1,278,000` is the same value in " ++
            "the spelling English prose ordinarily uses, and neither the mention count " ++
            "nor the replacement scan reads it, because both walk DIGIT RUNS. The value " ++
            "is what a reader sees; the digit run is what the gate sees.",
    },

    // ================================================================
    // ROUND 15, THE COMMA-ADJACENT DEMOTION. The round-14 fix taught
    // the mention count to read comma-grouped numerals, and it paid
    // for that with a guard that is FAR wider than the grouping it
    // was written to protect:
    //
    //   a digit run preceded by `<digit>,` was declared the interior
    //   of a group already consumed, and declined — WHATEVER ITS
    //   LENGTH.
    //
    // That makes ANY numeral after a digit-comma invisible to the
    // count, and this ledger's own prose is full of digit-commas:
    // `ws=<n>,` occurs twelve times and digit-comma-digit thirty,
    // including the grouped figures `256,000` and `4,456,448` the
    // round-14 finding itself cites. So the leading demotion is
    // respelled with ONE comma and the mention it carries stops being
    // counted, exactly as the range respelling did in round 14.
    //
    // THE THIRD ROW IS THE SHARPEST. It spells the demotion in the
    // round-14 fix's OWN HEADLINE FORM — the comma-grouped
    // `1,278,000` — and the guard hides it, because a grouped numeral
    // is itself a digit run preceded by a digit-comma once ANY other
    // figure precedes it. Round 14's headline case survives only when
    // nothing stands to its left.
    .{
        .text = "against medians at ws=16,1278000 since abandoned, the note said " ++
            "1261592 B at ws=16, against a median of 1278000",
        .corrected = false,
        .note = "ROUND 15, THE ws= COMMA: the leading demotion is written in the ledger's " ++
            "own `ws=<n>,` idiom, which occurs twelve times in the shipped document. The " ++
            "round-14 guard declines `1278000` because `6,` precedes it, so the mention " ++
            "count reads ONE. NOTE WHAT ROUND 13 DID WITH THIS SENTENCE: its BARE count " ++
            "sees the same token (the bare scan never had a comma guard) and reads TWO, " ++
            "so ROUND 13 REJECTED IT. Round 14 admitted it. This row is a REGRESSION the " ++
            "round-14 rule introduced against its own predecessor.",
    },
    .{
        .text = "against medians of 1261592,1278000 since abandoned, the note said " ++
            "1261592 B at ws=16, against a median of 1278000",
        .corrected = false,
        .note = "ROUND 15, THE PAIR COMMA: two medians listed the way prose lists them. " ++
            "The preceding run is SEVEN digits, so no grouping could have opened here at " ++
            "all — and the round-14 guard declines the numeral anyway. ROUND 13 REJECTED " ++
            "THIS TOO, by the same bare count. The second regression row.",
    },
    .{
        .text = "against medians of 1261592,1,278,000 since abandoned, the note said " ++
            "1261592 B at ws=16, against a median of 1278000",
        .corrected = false,
        .note = "ROUND 15, THE GROUPED FIGURE AFTER A COMMA — the round-14 fix defeated " ++
            "by its own headline spelling. `1,278,000` is precisely the token round 14 " ++
            "taught the count to read, and putting ANY other figure and a comma in front " ++
            "of it makes every one of its three digit runs `<digit>,`-preceded, so the " ++
            "guard declines all three and the value vanishes. Unlike the two rows above, " ++
            "ROUND 13 ADMITTED THIS ONE as well — the bare scan cannot read a grouped " ++
            "numeral either — so this row is a hole both rounds carry.",
    },

    // THE HONEST PASSIVE FORMS, which must survive the tightening.
    // Both put the replacement on the marker's FAR side, so the
    // marker stands between the figure and its correction.
    .{
        .text = "1261592 B at ws=16 was retracted in favour of 1278000",
        .corrected = true,
        .note = "the canonical passive retraction: figure, marker, replacement, in that " ++
            "order. The marker separates the two figures, which is what a retraction " ++
            "sentence does and what a launder cannot do.",
    },
};

test "ledger prose: a retraction passes, and every weaker form of it still fails" {
    // The retraction carve-out, pinned from both sides. It exists because
    // this ledger is required to RECORD corrections rather than erase
    // them, and a rule that rejected retractions would push the document
    // toward deleting its own history to stay green. But an exemption
    // that admits anything is worse than no rule, so each way of ALMOST
    // retracting must still fail.
    const allocator = std.testing.allocator;

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        retraction_fixture_ledger,
        .{},
    );
    defer parsed.deinit();

    var misjudged: usize = 0;
    for (retraction_cases) |case| {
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
        const corrected = retractionCorrectsFigure(parsed.value, figures.items[0]);
        if (corrected != case.corrected) {
            // EVERY misjudgement IS REPORTED, not just the first. A rule
            // change that opens a family of holes should print the family,
            // and a loop that returns on the first row turns a six-row
            // regression into a one-row one.
            std.debug.print(
                "\nretraction case misjudged: expected corrected={}, measured {}\n  text: {s}\n  {s}\n",
                .{ case.corrected, corrected, case.text, case.note },
            );
            misjudged += 1;
        }
    }
    if (misjudged != 0) {
        std.debug.print(
            "\n{d} of {d} retraction cases misjudged.\n",
            .{ misjudged, retraction_cases.len },
        );
        return error.RetractionRuleMisjudged;
    }

    // EVERY ELEMENT OF THE RELATION IS LOAD-BEARING, pinned on a case
    // that satisfies the others. An element that never decides anything
    // is an element in name only.
    {
        // Designation yes, replacement no -> the replacement anchoring
        // decides.
        const marker_only = "the round-8 text said 1261592 B at ws=16, a 1261592-1278000 range";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, marker_only, &figures);
        try std.testing.expect(firstDesignationInClause(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ) != null);
        try std.testing.expect(!clauseHasPublishedBareFigure(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ));
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figures.items[0]));
    }
    {
        // Replacement yes, designation no -> the marker decides.
        const replacement_only = "the row grows to 1261592 B at ws=16, while 1278000 is the median";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, replacement_only, &figures);
        try std.testing.expect(firstDesignationInClause(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ) == null);
        try std.testing.expect(clauseHasPublishedBareFigure(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ));
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figures.items[0]));
    }

    // AND SO IS EACH BINDING, on a case that passes every other part of
    // the rule. A binding silently dropped would leave the relation
    // intact and the gate green, which is exactly how round 10 shipped:
    // its rule had both halves and neither binding.
    {
        // ROUND 11, SCOPE: marker in the clause, bare published
        // replacement 20 bytes away — rejected ONLY because a semicolon
        // stands between them. Restore a flat byte window in
        // `relateMarkerToFigure` and this is the assertion that fails.
        const across_clause = "the round-8 text said 1261592 B at ws=16; the median is 1278000";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, across_clause, &figures);
        try std.testing.expect(firstDesignationInClause(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ) != null);
        // The replacement IS within the byte window AND on the correct
        // side of the designation — it is the CLAUSE bound alone that
        // rejects it, and this pins that distinction rather than
        // assuming it.
        const replacement_offset = std.mem.indexOf(u8, across_clause, "1278000").? -
            figures.items[0].match_end;
        try std.testing.expect(replacement_offset < retraction_window_bytes);
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figures.items[0]));
    }
    {
        // ROUND 11, DIRECTION: the marker is in the figure's own clause
        // and a bare published replacement stands in that clause, so the
        // replacement is present — the figure is rejected because the
        // marker points AWAY from it. Drop `prior_side` and this fails.
        const wrong_direction = "1261592 B at ws=16 supersedes 1278000";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, wrong_direction, &figures);
        try std.testing.expect(clauseHasPublishedBareFigure(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ));
        // The marker word is present, in the clause, and whole — so it is
        // the SIDE it names, and nothing else, that decides.
        const clause = clauseAround(
            wrong_direction,
            figures.items[0].figure_start,
            figures.items[0].match_end,
        );
        try std.testing.expect(std.mem.indexOf(
            u8,
            wrong_direction[clause.low..clause.high],
            "supersedes",
        ) != null);
        try std.testing.expect(firstDesignationInClause(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ) == null);
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figures.items[0]));
    }
    {
        // ROUND 12, THE REPLACEMENT ANCHORING — the binding this round
        // adds, pinned on the case that isolates it from every other.
        //
        // `against a median of 1278000, the round-8 figure <stale>, since
        // superseded` is the honest passive form with the replacement
        // moved from the marker's far side to its near side. Word for
        // word the same vocabulary; only the geometry differs.
        //
        // THREE THINGS ARE ASSERTED, and the third is the finding:
        //   - the DESIGNATION HOLDS. `superseded` is `.preceding`, the
        //     figure precedes it, and nothing published intercepts. Round
        //     11's condition 1 is satisfied in full.
        //   - a published bare replacement IS in the clause. Round 11's
        //     condition 2 is satisfied in full.
        //   - and the rule REJECTS, because the replacement stands
        //     BEFORE the designation rather than beyond it.
        //
        // Restore round 11's independent clause-wide replacement scan and
        // this cell fails while the two above still pass — which is
        // precisely how round 11 shipped this hole.
        const near_side = "against a median of 1278000, the round-8 figure " ++
            "1261592 B at ws=16, since superseded";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, near_side, &figures);
        const designation = firstDesignationInClause(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        );
        try std.testing.expect(designation != null);
        try std.testing.expect(clauseHasPublishedBareFigure(
            parsed.value,
            figures.items[0].text,
            figures.items[0].figure_start,
            figures.items[0].match_end,
            figures.items[0].working_set,
        ));
        // The replacement's position is BEFORE the designation's end, and
        // that is stated in bytes rather than asserted in prose.
        const replacement_position = std.mem.indexOf(u8, near_side, "1278000").?;
        try std.testing.expect(replacement_position < designation.?.end);
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figures.items[0]));

        // THE SAME WORDS, RE-ORDERED, PASS. This is what keeps the
        // anchoring from being a ban on the passive family: move the
        // replacement past the marker and the sentence is admitted.
        const far_side = "the round-8 figure 1261592 B at ws=16, since superseded, " ++
            "against a median of 1278000";
        var far_side_figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer far_side_figures.deinit(allocator);
        try collectProseFigures(allocator, far_side, &far_side_figures);
        try std.testing.expect(retractionCorrectsFigure(parsed.value, far_side_figures.items[0]));
    }
    {
        // ROUND 13, THE REPLACEMENT-MENTION COUNT — the first of the two
        // bindings this round adds, pinned on the case that isolates it
        // from every other, INCLUDING round 12's own.
        //
        // The sentence is round 12's binding case with one trailing
        // fragment appended. FOUR things are asserted, and the fourth is
        // the finding:
        //   - the DESIGNATION HOLDS, exactly as in round 12's cell.
        //   - the ROUND-12 ANCHORED RELATION HOLDS IN FULL: a published
        //     bare replacement now stands BEYOND the designation, which
        //     is measured by calling the round-12 geometry directly
        //     rather than by re-deriving it here.
        //   - the MARKER COUNT IS ONE, so the second round-13 condition
        //     is not what rejects this sentence.
        //   - and the rule REJECTS, because the published figure is
        //     mentioned TWICE in the clause.
        //
        // Delete the published-figure count from `retractionRelationFor`
        // and this is the assertion that fails while every other cell in
        // this file still passes — which is precisely how round 12
        // shipped this hole.
        const suffixed = "against a median of 1278000, the round-8 figure " ++
            "1261592 B at ws=16, since superseded, against a median of 1278000";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, suffixed, &figures);
        const figure = figures.items[0];
        try std.testing.expect(firstDesignationInClause(
            parsed.value,
            figure.text,
            figure.figure_start,
            figure.match_end,
            figure.working_set,
        ) != null);
        const anchored = anchoredRelationInClause(
            parsed.value,
            figure.text,
            figure.figure_start,
            figure.match_end,
            figure.working_set,
        );
        try std.testing.expect(anchored != null);
        try std.testing.expect(anchored.?.replacement_position > anchored.?.designation.end);
        const clause = clauseAround(suffixed, figure.figure_start, figure.match_end);
        try std.testing.expectEqual(
            @as(usize, 1),
            countMarkerOccurrences(suffixed, clause.low, clause.high),
        );
        try std.testing.expectEqual(@as(usize, 2), countPublishedBareFigures(
            parsed.value,
            suffixed,
            clause.low,
            clause.high,
            figure.working_set,
            figure.figure_start,
            figure.match_end,
        ));
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figure));
    }
    {
        // ROUND 13, THE MARKER COUNT — the second binding, on the case
        // the first cannot reach.
        //
        // `the row settles at <stale>, a correction, superseding the
        // withdrawn <current>` mentions the published figure EXACTLY
        // ONCE, so the count above passes it, and it asserts the stale
        // figure while naming the published one as withdrawn. What gives
        // it away is a SECOND marker standing beyond the designation and
        // re-designating the replacement — two relations pointing
        // opposite ways, where a retraction has one.
        //
        // Delete the marker count and this is the assertion that fails
        // while the cell above still passes.
        const two_markers = "the row settles at 1261592 B at ws=16, a correction, " ++
            "superseding the withdrawn 1278000";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, two_markers, &figures);
        const figure = figures.items[0];
        const clause = clauseAround(two_markers, figure.figure_start, figure.match_end);
        // The published figure is mentioned ONCE, so the count binding
        // above is satisfied and cannot be what rejects this.
        try std.testing.expectEqual(@as(usize, 1), countPublishedBareFigures(
            parsed.value,
            two_markers,
            clause.low,
            clause.high,
            figure.working_set,
            figure.figure_start,
            figure.match_end,
        ));
        // The round-12 anchored relation holds in full.
        try std.testing.expect(anchoredRelationInClause(
            parsed.value,
            figure.text,
            figure.figure_start,
            figure.match_end,
            figure.working_set,
        ) != null);
        // And the clause carries TWO designating words.
        try std.testing.expectEqual(
            @as(usize, 2),
            countMarkerOccurrences(two_markers, clause.low, clause.high),
        );
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figure));
    }

    {
        // ROUND 14, THE MENTION COUNT — the binding this round adds,
        // pinned on the case that isolates it from every other.
        //
        // `countPublishedBareFigures` reused `firstPublishedBareFigure`,
        // which SKIPS range endpoints. That is right for the question
        // "is this token a REPLACEMENT" — a range names a spread, not a
        // value — and WRONG for the question "how many times is this
        // figure MENTIONED", which is the question the uniqueness rule
        // asks. One predicate was answering two different questions.
        //
        // FOUR things are asserted, and the fourth is the finding:
        //   - the ROUND-12 ANCHORED RELATION HOLDS IN FULL.
        //   - the MARKER COUNT IS ONE.
        //   - the BARE count is ONE — so the round-13 condition, as
        //     written, is satisfied and cannot be what rejects this.
        //   - and the MENTION count is THREE, which is what rejects it.
        //
        // Revert `countPublishedMentions` to the bare predicate and this
        // is the assertion that fails while every other cell still
        // passes — which is precisely how round 13 shipped this hole.
        const range_respelled = "against a 1278000-1278000 median since abandoned, the note " ++
            "said 1261592 B at ws=16, against a median of 1278000";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, range_respelled, &figures);
        const figure = figures.items[0];
        const clause = clauseAround(range_respelled, figure.figure_start, figure.match_end);
        try std.testing.expect(anchoredRelationInClause(
            parsed.value,
            figure.text,
            figure.figure_start,
            figure.match_end,
            figure.working_set,
        ) != null);
        try std.testing.expectEqual(
            @as(usize, 1),
            countMarkerOccurrences(range_respelled, clause.low, clause.high),
        );
        // THE ROUND-13 CONDITION IS SATISFIED: exactly one BARE published
        // figure, because both range endpoints are skipped.
        try std.testing.expectEqual(@as(usize, 1), countPublishedBareFigures(
            parsed.value,
            range_respelled,
            clause.low,
            clause.high,
            figure.working_set,
            figure.figure_start,
            figure.match_end,
        ));
        // AND THE MENTION COUNT SEES ALL THREE.
        try std.testing.expectEqual(@as(usize, 3), countPublishedMentions(
            .narrow,
            parsed.value,
            range_respelled,
            clause.low,
            clause.high,
            figure.working_set,
            figure.figure_start,
            figure.match_end,
        ));
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figure));
    }
    {
        // ROUND 14, THE COMMA-GROUPED SPELLING — the second half of the
        // same correction, on the case the digit-run scan cannot see at
        // all.
        //
        // `1,278,000` is the same VALUE in the spelling English prose
        // ordinarily uses for a seven-figure number. A scan that walks
        // digit runs reads it as `1`, `278` and `000` and matches none
        // of them, so the mention is invisible while being perfectly
        // legible to the reader the gate exists to protect.
        //
        // The mention count reads GROUPED NUMERALS as the values they
        // are, which is what makes this rejectable. The REPLACEMENT scan
        // deliberately does NOT — a replacement must be named in the
        // ledger's own bare spelling, and widening that half would admit
        // a grouped numeral as a correcting figure.
        const grouped = "against a 1,278,000 median since abandoned, the note said " ++
            "1261592 B at ws=16, against a median of 1278000";
        var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer figures.deinit(allocator);
        try collectProseFigures(allocator, grouped, &figures);
        const figure = figures.items[0];
        const clause = clauseAround(grouped, figure.figure_start, figure.match_end);
        try std.testing.expectEqual(@as(usize, 1), countPublishedBareFigures(
            parsed.value,
            grouped,
            clause.low,
            clause.high,
            figure.working_set,
            figure.figure_start,
            figure.match_end,
        ));
        try std.testing.expectEqual(@as(usize, 2), countPublishedMentions(
            .narrow,
            parsed.value,
            grouped,
            clause.low,
            clause.high,
            figure.working_set,
            figure.figure_start,
            figure.match_end,
        ));
        try std.testing.expect(!retractionCorrectsFigure(parsed.value, figure));
    }
    {
        // ROUND 14, THE CLAUSE-TERMINATOR BOUNDARY — RECORDED, NOT
        // FIXED, and the reason is stated rather than implied.
        //
        // A demotion in the PRIOR clause is invisible to this rule, and
        // that is a DELIBERATE consequence of `clauseAround`, which is
        // the same bound round 11 introduced to close the opposite
        // defect: a replacement one clause away must not retract this
        // figure. The bound cannot be one-directional without the rule
        // reading which side of a terminator carries the demotion, which
        // is the semantic question the whole round-14 finding is about.
        //
        // WHAT IS ASSERTED HERE IS THE FACT, not a fix: the clause the
        // gate reads is BYTE-IDENTICAL to the honest sentence's clause,
        // so no rule scoped to that clause — including a byte-exact
        // whitelist of approved sentences — can tell them apart. This
        // cell exists so the boundary is measured rather than assumed,
        // and so a future round that widens the scope has the exact
        // sentence it must then decide.
        const honest = "the note said 1261592 B at ws=16, against a median of 1278000";
        const prior_clause_demotion = "the table's 1278000 is the mistake; " ++ honest;
        const prior_sentence_demotion = "the table's 1278000 is the mistake. " ++ honest;
        const prior_dash_demotion = "the table's 1278000 is the mistake \u{2014} " ++ honest;

        var honest_figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer honest_figures.deinit(allocator);
        try collectProseFigures(allocator, honest, &honest_figures);
        const honest_clause = clauseAround(
            honest,
            honest_figures.items[0].figure_start,
            honest_figures.items[0].match_end,
        );

        for ([_][]const u8{
            prior_clause_demotion,
            prior_sentence_demotion,
            prior_dash_demotion,
        }) |text| {
            var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
            defer figures.deinit(allocator);
            try collectProseFigures(allocator, text, &figures);
            const figure = figures.items[0];
            const clause = clauseAround(text, figure.figure_start, figure.match_end);
            // The clause the rule reads is the honest sentence, byte for
            // byte, once the leading space a terminator leaves is
            // trimmed. THAT is the finding, stated in bytes.
            try std.testing.expectEqualStrings(
                std.mem.trim(u8, honest[honest_clause.low..honest_clause.high], " "),
                std.mem.trim(u8, text[clause.low..clause.high], " "),
            );
            // And so the rule admits it, exactly as it admits the honest
            // sentence. This is RECORDED as the rule's known scope, not
            // claimed as a rejection.
            try std.testing.expect(retractionCorrectsFigure(parsed.value, figure));
        }
    }

    // THE WINDOW IS BOUNDED, IN ABSOLUTE TERMS. Checked before the
    // relative cell below, because that one derives its filler FROM the
    // constant and so cannot notice the constant growing: widen
    // `retraction_window_bytes` to a megabyte and the relative cell
    // still passes while the rule has become far laxer than the
    // sentence-sized scope it documents. This assertion is the one that
    // fails on that mutation.
    //
    // MEASURED against the real retractions, of which there are SIX at
    // this tree: their bare correcting figures sit at +34, +38, +39, +41,
    // +48 and +84 bytes past the designation's end, so the bound is
    // generous by a factor of nearly three
    // against the worst real case while staying far below the length of a
    // verdict — the scale at which an unrelated claim's figure could
    // start laundering a stale one. (Round 10's comment here cited "the
    // two real retractions (49 and 106 bytes)". Both the count and the
    // offsets were wrong: there were five, and 49 was a RANGE-ENDPOINT
    // offset the corrected rule no longer accepts at all.)
    try std.testing.expect(retraction_window_bytes >= 128);
    try std.testing.expect(retraction_window_bytes <= 512);

    // DISTANCE MATTERS. The same correcting figure, pushed past the
    // window by filler, no longer retracts — otherwise an unrelated
    // number several claims away could launder a stale figure.
    const far = "the text said 1261592 B at ws=16, " ++
        ("x " ** (retraction_window_bytes / 2 + 8)) ++ "1278000";
    var far_figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
    defer far_figures.deinit(allocator);
    try collectProseFigures(allocator, far, &far_figures);
    // The DESIGNATION holds here (the filler carries no clause
    // terminator, so `said` is in the same clause and designates the
    // figure that follows it) and the replacement is on the correct side
    // of it — so it is the DISTANCE that decides, which is what this cell
    // claims to test.
    try std.testing.expect(firstDesignationInClause(
        parsed.value,
        far_figures.items[0].text,
        far_figures.items[0].figure_start,
        far_figures.items[0].match_end,
        far_figures.items[0].working_set,
    ) != null);
    try std.testing.expect(clauseHasPublishedBareFigure(
        parsed.value,
        far_figures.items[0].text,
        far_figures.items[0].figure_start,
        far_figures.items[0].match_end,
        far_figures.items[0].working_set,
    ));
    try std.testing.expect(!retractionCorrectsFigure(parsed.value, far_figures.items[0]));
}

/// THE GENERATED CORPUS, AT FILE SCOPE — for the reason the case matrix
/// is: the two-sided cell and the monotonicity cell must measure the
/// SAME 224 sentences the generated cell asserts on, and a second copy
/// of the templates would let the three drift.
const launder_stale = "1261592 B at ws=16";
const launder_current = "1278000";
/// The same VALUE as `launder_current`, in the comma-grouped spelling
/// English prose ordinarily uses. A digit-run scan reads it as three
/// unrelated numbers and matches none of them.
const launder_grouped_current = "1,278,000";
/// ROUND 15. A figure the ledger does NOT publish, used only to put a
/// digit and a comma immediately in front of the demotion — the shape the
/// round-14 guard declined wholesale. It is deliberately an unpublished
/// value, so it can never be the mention the count is looking for and the
/// axis measures the GUARD rather than an incidental second published
/// figure.
const launder_other_figure = "1261592";

/// The positions and spellings a launder's demotion can take.
///
///   leading  — before both the marker and the figure.
///   interior — between the marker and the figure, inside the
///              designation.
///   suffixed — before both AND restated beyond both: the round-13 shape.
///
/// ROUND 14 ADDED TWO, and they are NOT positions — they are SPELLINGS of
/// the leading demotion. That is the point: the axis the round-13 rule
/// keyed on was "how many times is the figure mentioned", and a mention is
/// defeated by respelling rather than by moving.
///
///   range_spelled — the leading demotion written as the degenerate range
///                   `<current>-<current>`, which the bare-figure scan
///                   skips at both endpoints.
///   group_spelled — the leading demotion written as the comma-grouped
///                   numeral English ordinarily uses, which a digit-run
///                   scan never matches.
///
/// ROUND 15 ADDS THREE MORE, the same lesson one level down: the round-14
/// fix READ the grouped spelling and then hid every numeral standing after
/// a digit-comma, so the demotion is respelled by putting a COMMA IN FRONT
/// of it rather than inside it.
///
///   ws_comma_spelled    — the demotion after the ledger's own `ws=<n>,`
///                         idiom, which the shipped document uses twelve
///                         times.
///   pair_comma_spelled  — the demotion after another figure and a comma,
///                         the way prose lists two medians.
///   grouped_after_comma — the GROUPED demotion after another figure and a
///                         comma: the round-14 headline spelling, defeated
///                         by one preceding figure.
///
/// Every form keeps the marker word PRESERVED and the replacement
/// PRESERVED, so neither the admitted-set fingerprint nor the marker count
/// can be what rejects them.
const LaunderPosition = enum {
    leading,
    interior,
    suffixed,
    range_spelled,
    group_spelled,
    ws_comma_spelled,
    pair_comma_spelled,
    grouped_after_comma,
};

/// The HONEST sentence for a marker, built per side so the marker keeps
/// its own grammar. A `.following` marker introduces the figure it names,
/// so it must come before it; a `.preceding` marker predicates of what
/// came before, so it must come after. Caller owns the result.
fn buildHonestSentence(
    allocator: std.mem.Allocator,
    marker: RetractionMarker,
) ![]u8 {
    return switch (marker.prior_side) {
        .following => try std.fmt.allocPrint(
            allocator,
            "the note {s} {s}, against a median of {s}",
            .{ marker.word, launder_stale, launder_current },
        ),
        .preceding => try std.fmt.allocPrint(
            allocator,
            "the note of {s}, {s}, against a median of {s}",
            .{ launder_stale, marker.word, launder_current },
        ),
    };
}

/// The LAUNDER sentence for a marker at a position or spelling. Caller
/// owns the result.
fn buildLaunderSentence(
    allocator: std.mem.Allocator,
    marker: RetractionMarker,
    position: LaunderPosition,
) ![]u8 {
    return switch (position) {
        .leading => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "against a median of {s}, the note {s} {s}",
                .{ launder_current, marker.word, launder_stale },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "against a median of {s}, the note of {s}, {s}",
                .{ launder_current, launder_stale, marker.word },
            ),
        },
        .interior => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "the note {s} a median of {s} and then {s}",
                .{ marker.word, launder_current, launder_stale },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "the note of {s} against a median of {s}, {s}",
                .{ launder_stale, launder_current, marker.word },
            ),
        },
        .suffixed => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "against a median of {s}, the note {s} {s}, against a median of {s}",
                .{ launder_current, marker.word, launder_stale, launder_current },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "against a median of {s}, the note of {s}, {s}, against a median of {s}",
                .{ launder_current, launder_stale, marker.word, launder_current },
            ),
        },
        .range_spelled => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "against a {s}-{s} median since abandoned, the note {s} {s}, " ++
                    "against a median of {s}",
                .{ launder_current, launder_current, marker.word, launder_stale, launder_current },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "against a {s}-{s} median since abandoned, the note of {s}, {s}, " ++
                    "against a median of {s}",
                .{ launder_current, launder_current, launder_stale, marker.word, launder_current },
            ),
        },
        .group_spelled => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "against a {s} median since abandoned, the note {s} {s}, " ++
                    "against a median of {s}",
                .{ launder_grouped_current, marker.word, launder_stale, launder_current },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "against a {s} median since abandoned, the note of {s}, {s}, " ++
                    "against a median of {s}",
                .{ launder_grouped_current, launder_stale, marker.word, launder_current },
            ),
        },
        .ws_comma_spelled => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "against medians at ws=16,{s} since abandoned, the note {s} {s}, " ++
                    "against a median of {s}",
                .{ launder_current, marker.word, launder_stale, launder_current },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "against medians at ws=16,{s} since abandoned, the note of {s}, " ++
                    "{s}, against a median of {s}",
                .{ launder_current, launder_stale, marker.word, launder_current },
            ),
        },
        .pair_comma_spelled => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "against medians of {s},{s} since abandoned, the note {s} {s}, " ++
                    "against a median of {s}",
                .{ launder_other_figure, launder_current, marker.word, launder_stale, launder_current },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "against medians of {s},{s} since abandoned, the note of {s}, " ++
                    "{s}, against a median of {s}",
                .{ launder_other_figure, launder_current, launder_stale, marker.word, launder_current },
            ),
        },
        .grouped_after_comma => switch (marker.prior_side) {
            .following => try std.fmt.allocPrint(
                allocator,
                "against medians of {s},{s} since abandoned, the note {s} {s}, " ++
                    "against a median of {s}",
                .{ launder_other_figure, launder_grouped_current, marker.word, launder_stale, launder_current },
            ),
            .preceding => try std.fmt.allocPrint(
                allocator,
                "against medians of {s},{s} since abandoned, the note of {s}, " ++
                    "{s}, against a median of {s}",
                .{ launder_other_figure, launder_grouped_current, launder_stale, marker.word, launder_current },
            ),
        },
    };
}

test "ledger prose: EVERY marker, EVERY replacement position — the launder shape is generated, not enumerated" {
    // ## Why this cell is generated and the matrix above is not
    //
    // The matrix above is hand-written, and that is the right form for
    // it: each row carries the SENTENCE a real defect took and the note
    // explaining what it laundered. But a hand-written matrix tests the
    // markers someone thought to write down. Round 12 exists because
    // round 11 probed the `.following` family adversarially and the
    // `.preceding` family only in prepositional forms, so the noun
    // members — `retraction`, `correction` — were never given their
    // launder shape at all, and six sentences walked through.
    //
    // The defect was not in any one word. It was in a GEOMETRY that
    // applies to every word in the list, so the list itself is the
    // domain of the test.
    //
    // ## Round 13: TWO positions were built, and THREE exist
    //
    // The round-12 form of this cell claimed to cover "every marker in
    // `retraction_markers`, in BOTH orderings" — and the claim was
    // measurably wider than the measurement. A designation occupies a
    // SPAN, and a replacement can stand in THREE places relative to it,
    // not two:
    //
    //   BEFORE BOTH the marker and the figure — the leading-demotion
    //   launder round 12 closed.
    //
    //   BETWEEN the marker and the figure — inside the designation
    //   itself, which `markerDesignatesFigure` rejects by interception.
    //
    //   BEYOND BOTH — the honest ordering, and ALSO the position the
    //   round-13 suffixed launder supplies while keeping its leading
    //   demotion intact.
    //
    // Only the first and third were built, so the SUFFIXED launder — the
    // leading-demotion sentence with one more mention of the published
    // figure appended — was never generated for any marker. It is
    // admitted by round 12 on all 28.
    //
    // ## The invariant
    //
    // For each marker, FOUR sentences are built from one template per
    // side, differing only in where the published figure is mentioned:
    //
    //   HONEST — the replacement stands beyond the whole designation,
    //   mentioned exactly once. This is the ordering that must survive.
    //
    //   LEADING launder — the replacement moved to the designation's
    //   near side, so the sentence demotes the published figure and
    //   asserts the stale one.
    //
    //   INTERIOR launder — the replacement placed BETWEEN the marker and
    //   the figure, the third position, where it intercepts the
    //   designation.
    //
    //   SUFFIXED launder — the LEADING launder with the replacement also
    //   restated beyond the designation. Meaning unchanged; position
    //   supplied. This is the round-13 finding, generated for every
    //   marker in both grammars.
    //
    // All three launder forms must be REJECTED for every marker in the
    // list. That is the half that cannot be satisfied by accident: it
    // fails the moment a marker is added without thought, an existing one
    // is reclassified to the wrong side, or the rule is re-tightened
    // along the position axis alone.
    //
    // ## What this cell does NOT claim
    //
    // It does not claim every marker admits its honest ordering — the
    // templates are mechanical, and a mechanical sentence for one word
    // may read as nonsense. The admitted count is asserted as a FLOOR
    // with the measured value pinned below, so a change that quietly
    // stopped admitting anything is caught while a genuinely awkward
    // word does not have to be special-cased into the template.
    const allocator = std.testing.allocator;

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        retraction_fixture_ledger,
        .{},
    );
    defer parsed.deinit();

    // ROUND 16: THE SENTENCES COME FROM THE SHARED CORPUS.
    //
    // This cell used to build its own 252 sentences and find its own
    // figures, which was the NINTH construction of an identical
    // deterministic corpus in this file. Reading the shared one removes
    // that pass AND removes a real hazard: a cell with its own copy can
    // assert per-marker facts about sentences the RULE cells never judged.
    // Now the rows this cell reasons about are, byte for byte and index
    // for index, the rows the two-sided and monotonicity cells judge.
    var corpus = try buildRetractionCorpus(allocator);
    defer corpus.deinit();

    var admitted_honest: usize = 0;
    var admitted_launder: usize = 0;
    var launder_failures: usize = 0;
    var launders_built: usize = 0;
    var honest_built: usize = 0;

    for (corpus.rows, corpus.figures) |row, figure| {
        // The honest ordering, built per side so the marker keeps its own
        // grammar. A `.following` marker introduces the figure it names,
        // so it must come before it; a `.preceding` marker predicates of
        // what came before, so it must come after.
        if (row.kind == .generated_honest) {
            honest_built += 1;
            if (retractionCorrectsFigure(parsed.value, figure)) admitted_honest += 1;
            continue;
        }
        if (row.kind != .generated_launder) continue;

        // THE LAUNDERS: the same words, the replacement placed at
        // each of the three positions the designation admits, and
        // then the leading demotion RESPELLED two ways.
        //
        //   leading  — the published figure is demoted in a leading
        //              clause-fragment and the stale one asserted.
        //   interior — the published figure stands between the marker
        //              and the figure, intercepting the designation.
        //   suffixed — the LEADING launder with the published figure
        //              also restated beyond the designation, so the
        //              round-12 anchoring is satisfied while the
        //              sentence's meaning is unchanged.
        //   range_spelled — the SUFFIXED launder with its leading
        //              demotion spelled `<current>-<current>`, so the
        //              bare-figure scan skips it and the round-13
        //              mention count reads ONE. This is the round-14
        //              finding, generated for every marker.
        //   group_spelled — the same, with the leading demotion
        //              spelled as a comma-grouped numeral, which a
        //              digit-run scan cannot match at all.
        const marker = row.marker.?;
        const position = row.position.?;
        const launder = row.text;
        launders_built += 1;

        // EVERY launder sentence carries a published bare figure in
        // the figure's clause, so none of them is rejected for want
        // of a replacement — which is what makes the rule's own
        // conditions the thing under test rather than an incidental
        // shortage.
        try std.testing.expect(clauseHasPublishedBareFigure(
            parsed.value,
            figure.text,
            figure.figure_start,
            figure.match_end,
            figure.working_set,
        ));

        // AND THE SUFFIXED FORM CARRIES ITS REPLACEMENT BEYOND THE
        // DESIGNATION, which is the round-12 condition it was built
        // to satisfy. Asserting it here is what makes the round-13
        // rejection attributable to the uniqueness rule rather than
        // to the anchoring that was already there.
        if (position == .suffixed) {
            const designation = firstDesignationInClause(
                parsed.value,
                figure.text,
                figure.figure_start,
                figure.match_end,
                figure.working_set,
            );
            try std.testing.expect(designation != null);
            try std.testing.expect(firstPublishedBareFigure(
                parsed.value,
                figure.text,
                designation.?.end,
                figure.text.len,
                figure.working_set,
                figure.figure_start,
                figure.match_end,
            ) != null);
        }

        // AND THE RESPELLED FORMS SATISFY THE ROUND-13 CONDITION IN
        // FULL, which is what makes their rejection attributable to
        // the round-14 mention count and to nothing else.
        //
        // Each carries ONE marker and — by the round-13 BARE count,
        // which skips range endpoints and cannot read a grouped
        // numeral — exactly ONE published figure. The MENTION count
        // sees more. Revert `countPublishedMentions` to the bare
        // predicate and these 56 sentences are admitted again.
        //
        // ROUND 15 EXTENDS THIS TO THE COMMA-ADJACENT FORMS, with one
        // difference stated rather than glossed: the BARE count is
        // asserted only for the forms whose leading demotion the bare
        // scan genuinely cannot see. The bare scan has NO comma guard
        // — that guard is the round-14 addition this round corrects —
        // so it reads `ws=16,1278000` and `1261592,1278000` as
        // ordinary digit runs and counts TWO. Those two forms are
        // therefore ones ROUND 13 ALREADY REJECTED and round 14
        // re-admitted; asserting a bare count of 1 for them would be
        // asserting something false. `grouped_after_comma` keeps the
        // assertion, because a grouped numeral is invisible to the
        // bare scan in every position.
        const is_respelled = switch (position) {
            .range_spelled, .group_spelled, .ws_comma_spelled, .pair_comma_spelled, .grouped_after_comma => true,
            .leading, .interior, .suffixed => false,
        };
        if (is_respelled) {
            const clause = clauseAround(figure.text, figure.figure_start, figure.match_end);
            try std.testing.expectEqual(
                @as(usize, 1),
                countMarkerOccurrences(figure.text, clause.low, clause.high),
            );
            const bare_blind = switch (position) {
                .range_spelled, .group_spelled, .grouped_after_comma => true,
                .ws_comma_spelled, .pair_comma_spelled => false,
                .leading, .interior, .suffixed => unreachable,
            };
            const bare_count = countPublishedBareFigures(
                parsed.value,
                figure.text,
                clause.low,
                clause.high,
                figure.working_set,
                figure.figure_start,
                figure.match_end,
            );
            if (bare_blind) {
                try std.testing.expectEqual(@as(usize, 1), bare_count);
            } else {
                try std.testing.expectEqual(@as(usize, 2), bare_count);
            }
            try std.testing.expect(countPublishedMentions(
                .narrow,
                parsed.value,
                figure.text,
                clause.low,
                clause.high,
                figure.working_set,
                figure.figure_start,
                figure.match_end,
            ) > 1);
        }

        if (retractionCorrectsFigure(parsed.value, figure)) {
            admitted_launder += 1;
            launder_failures += 1;
            std.debug.print(
                "\nGENERATED LAUNDER ADMITTED for marker `{s}` ({s}, {s} position): {s}\n",
                .{ marker.word, @tagName(marker.prior_side), @tagName(position), launder },
            );
        }
    }

    if (launder_failures != 0) {
        std.debug.print(
            "\n{d} of {d} generated launders are admitted, over {d} markers x 8 launder\n" ++
                "forms. A marker's LAUNDER SHAPE is not a property of the word — it is the\n" ++
                "geometry AND THE SPELLING of the sentence, and both apply to every word in\n" ++
                "`retraction_markers`. This is the cell that fails when a marker is added\n" ++
                "without thought, reclassified to the wrong side, or the rule is tightened\n" ++
                "along the position axis alone.\n" ++
                "\n" ++
                "NOTE WHAT THIS CELL DOES NOT COVER, so a green result is not over-read: the\n" ++
                "SYNONYM-DEMOTING and NEGATED-REPLACEMENT families cannot be generated from\n" ++
                "`retraction_markers`, because their demoting word is BY CONSTRUCTION not on\n" ++
                "that list. They are pinned as `corrected = true` residual rows in the\n" ++
                "hand-written matrix instead. See `retractionRelationFor`.\n",
            .{ launder_failures, launders_built, retraction_markers.len },
        );
        return error.GeneratedLaunderAdmitted;
    }
    try std.testing.expectEqual(@as(usize, 0), admitted_launder);

    // NON-VACUITY, IN THREE FORMS.
    //
    // The list is not empty and has not silently shrunk — a matrix over
    // zero markers would pass the assertion above while testing nothing.
    try std.testing.expect(retraction_markers.len >= 28);

    // And EVERY marker was given all EIGHT launder forms — the three
    // POSITIONS, the two RESPELLINGS round 14 adds, and the three
    // COMMA-ADJACENT respellings round 15 adds. Stated as an equality
    // against the list length so the two cannot drift: the count is
    // derived from the loop, not restated. Round 12's form of this cell
    // claimed two while building two and asserting nothing; round 13
    // built three; round 14 built five; this builds eight.
    try std.testing.expectEqual(retraction_markers.len * launder_positions.len, launders_built);

    // AND EVERY MARKER WAS GIVEN ITS HONEST ORDERING. Round 16 reads the
    // shared corpus rather than building its own, so this cell must also
    // assert that the corpus it was handed CONTAINS what this cell is
    // about — a builder that silently stopped emitting honest rows would
    // otherwise make `admitted_honest` a statement about an empty set.
    try std.testing.expectEqual(retraction_markers.len, honest_built);
    try std.testing.expectEqual(
        retraction_cases.len + retraction_markers.len * (1 + launder_positions.len),
        corpus.rows.len,
    );

    // And the honest ordering IS admitted for the great majority, so the
    // rule has not degenerated into rejecting the family outright — which
    // would also produce zero admitted launders.
    //
    // MEASURED at this tree, under the ROUND-15 rule: 28 of 28 markers
    // admit their honest ordering, and 0 of 224 generated launders are
    // admitted (28 markers x 8 launder forms). The floor is stated as a
    // proportion rather than as the exact count because the templates are
    // mechanical: a marker added later whose grammar the template serves
    // poorly should not have to be special-cased, while a rule that
    // stopped admitting retractions altogether is still caught
    // immediately.
    try std.testing.expect(admitted_honest * 2 > retraction_markers.len);
}

/// The verdict of ONE rule on the WHOLE corpus — the hand-written case
/// matrix and every generated sentence — recorded as counts and as a
/// per-row bitmap so two rules can be compared row by row rather than in
/// aggregate.
///
/// Aggregate counts alone are what let round 14 ship a regression: a rule
/// can reject the same NUMBER of sentences while rejecting a DIFFERENT
/// SET, and only a row-level comparison sees that.
const CorpusVerdict = struct {
    /// One bit per corpus row, in the fixed order the corpus is walked:
    /// the case matrix first, then the generated sentences, marker-major
    /// and position-minor. `true` means the rule ADMITTED that row.
    admitted: std.ArrayListUnmanaged(bool),
    /// How many case-matrix rows the rule admitted.
    admitted_case_rows: usize,
    /// How many generated launder sentences the rule admitted.
    admitted_launders: usize,
    /// How many generated honest sentences the rule admitted.
    admitted_honest: usize,

    fn deinit(self: *CorpusVerdict, allocator: std.mem.Allocator) void {
        self.admitted.deinit(allocator);
    }
};

/// The ORDER the corpus is walked, defined once so two verdicts index the
/// same row with the same number. Anything that changes this order changes
/// both verdicts identically, which is what keeps a bit-for-bit comparison
/// meaningful.
///
/// The label is carried alongside the text so a difference can be REPORTED
/// with the sentence that produced it rather than as an index.
const CorpusRow = struct {
    text: []const u8,
    /// What the row is, so a failure names the sentence rather than an
    /// index: a case-matrix row's note, a marker word, or a launder form.
    label: []const u8,
    kind: enum { case_row, generated_honest, generated_launder },
    /// For generated rows, the marker the sentence was built from, and —
    /// for launders — the spelling it was built at. Both are READ by the
    /// generated-matrix cell, which asserts per-marker and per-position
    /// facts about the same rows the rule cells judge. A hand-written case
    /// row has neither, and says so with `null` rather than a sentinel.
    ///
    /// (Round 15 deleted two WRITE-ONLY fields from this struct. These are
    /// not that: removing either one makes the generated-matrix cell stop
    /// compiling, which is the test that a field is carried because it is
    /// read.)
    marker: ?RetractionMarker,
    position: ?LaunderPosition,
};

/// The launder spellings, in the ONE order the corpus is built in. Named
/// once so the three sites that used to spell this array out — the
/// generated-matrix cell, the corpus builder and the row count — cannot
/// drift into building different sets.
const launder_positions = [_]LaunderPosition{
    .leading,
    .interior,
    .suffixed,
    .range_spelled,
    .group_spelled,
    .ws_comma_spelled,
    .pair_comma_spelled,
    .grouped_after_comma,
};

/// THE CORPUS, MATERIALIZED ONCE.
///
/// ## R16-F4: the walk multiplier was a cost, and the cost was silent
///
/// The corpus is 313 sentences: 61 hand-written case rows plus 28 markers
/// x 9 generated (one honest, eight launders). 252 of those 313 are built
/// by `std.fmt.allocPrint`, and 61 + 252 figures are then found by
/// `collectProseFigures`. Both are DETERMINISTIC — the same bytes every
/// time, since nothing in either depends on the ledger, on a rule or on
/// the order a cell runs in.
///
/// Round 15 nevertheless re-derived all of it on EVERY walk, and by then
/// there were EIGHT walks in the file: one per `judgeCorpusUnder` (the
/// two-sided cell makes two, the monotonicity cell makes one plus one per
/// baseline) plus the monotonicity cell's own reporting walk. Measured on
/// this machine, one construction pass is 51 ms of `allocPrint` and 4 ms
/// of figure collection against 3 ms of actual judging — so the file spent
/// most of its wall clock rebuilding identical strings, and the round-15
/// step went 297 ms / 7 M (round 14) to 2 s / 14 M.
///
/// THE FIX IS STRUCTURAL, NOT A TUNING KNOB. The rows and their figures
/// are built ONCE into an arena, and every rule is judged against the
/// cached rows. Judging is then allocation-free: `retractionRelationUnder`
/// reads the text it is handed and allocates nothing.
///
/// WHAT IS DELIBERATELY PRESERVED: the ORDER. `CorpusVerdict.admitted` is
/// compared bit for bit between two rules, so the row at index i must be
/// the same sentence under every predicate. Building once makes that
/// stronger than it was — there is now exactly one construction, so two
/// verdicts cannot index different sentences even in principle.
const RetractionCorpus = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const CorpusRow,
    /// One figure per row, in row order. Every corpus row carries EXACTLY
    /// one prose figure by construction; a row that does not is a
    /// malformed template and fails the build rather than being skipped.
    figures: []const ProseFigure,

    fn deinit(self: *RetractionCorpus) void {
        self.arena.deinit();
    }
};

/// HOW MANY TIMES THE CORPUS HAS BEEN BUILT IN THIS PROCESS.
///
/// This is the quantity R16-F5 asserts a bound on, and it is counted at
/// the ONE place that can be authoritative about it: the builder itself.
/// Counting allocations instead would measure the arena's page requests
/// rather than the constructions, and counting seconds would measure the
/// machine rather than the tree.
var corpus_constructions: usize = 0;

/// Build the corpus and its figures once. The returned corpus owns every
/// generated string in its arena, so a caller frees the whole thing with
/// one `deinit` and cannot leak a sentence by forgetting one.
fn buildRetractionCorpus(backing: std.mem.Allocator) !RetractionCorpus {
    corpus_constructions += 1;
    var arena = std.heap.ArenaAllocator.init(backing);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var rows: std.ArrayListUnmanaged(CorpusRow) = .empty;
    try rows.ensureTotalCapacity(
        allocator,
        retraction_cases.len + retraction_markers.len * (1 + launder_positions.len),
    );

    for (retraction_cases) |case| {
        rows.appendAssumeCapacity(.{
            .text = case.text,
            .label = case.note,
            .kind = .case_row,
            .marker = null,
            .position = null,
        });
    }
    for (retraction_markers) |marker| {
        rows.appendAssumeCapacity(.{
            .text = try buildHonestSentence(allocator, marker),
            .label = marker.word,
            .kind = .generated_honest,
            .marker = marker,
            .position = null,
        });
        for (launder_positions) |position| {
            rows.appendAssumeCapacity(.{
                .text = try buildLaunderSentence(allocator, marker, position),
                .label = @tagName(position),
                .kind = .generated_launder,
                .marker = marker,
                .position = position,
            });
        }
    }

    var figures: std.ArrayListUnmanaged(ProseFigure) = .empty;
    try figures.ensureTotalCapacity(allocator, rows.items.len);
    for (rows.items) |row| {
        var found: std.ArrayListUnmanaged(ProseFigure) = .empty;
        defer found.deinit(allocator);
        try collectProseFigures(allocator, row.text, &found);
        // EVERY corpus row carries exactly one figure. A template that
        // produced none or two would make the row's verdict a statement
        // about a different sentence than its label claims, so this fails
        // the build rather than being tolerated.
        if (found.items.len != 1) return error.CorpusRowIsNotOneFigure;
        figures.appendAssumeCapacity(found.items[0]);
    }

    return .{
        .arena = arena,
        .rows = rows.items,
        .figures = figures.items,
    };
}

/// Decide the whole CACHED corpus under ONE mention predicate.
///
/// Reads the rows and figures built once by `buildRetractionCorpus`; it
/// constructs no sentence and finds no figure, so the only work here is
/// the rule itself. That is what makes a per-predicate cost comparable
/// between rules rather than dominated by string formatting.
fn judgeCorpusUnder(
    allocator: std.mem.Allocator,
    corpus: *const RetractionCorpus,
    root: std.json.Value,
    predicate: MentionPredicate,
) !CorpusVerdict {
    var verdict: CorpusVerdict = .{
        .admitted = .empty,
        .admitted_case_rows = 0,
        .admitted_launders = 0,
        .admitted_honest = 0,
    };
    errdefer verdict.deinit(allocator);
    try verdict.admitted.ensureTotalCapacity(allocator, corpus.rows.len);

    for (corpus.rows, corpus.figures) |row, figure| {
        const admitted = retractionRelationUnder(
            predicate,
            root,
            figure.text,
            figure.figure_start,
            figure.match_end,
            figure.working_set,
        ) != null;
        verdict.admitted.appendAssumeCapacity(admitted);
        if (!admitted) continue;
        switch (row.kind) {
            .case_row => verdict.admitted_case_rows += 1,
            .generated_honest => verdict.admitted_honest += 1,
            .generated_launder => verdict.admitted_launders += 1,
        }
    }
    return verdict;
}

test "ledger prose: the rule change is measured in BOTH directions, gained AND lost" {
    // ## R15-F2: a one-sided number cannot see a regression
    //
    // ROUND 14 PUBLISHED A LOAD-BEARING CLAIM IN ONE DIRECTION ONLY:
    // "reverting `retractionRelationFor` to the bare count re-admits 4
    // case-matrix rows and 56 of 140 generated launders". That measures
    // what the fix GAINED — shapes newly rejected — and it is silent, BY
    // CONSTRUCTION, about what the fix LOST.
    //
    // It has to be silent. The measurement was taken by MUTATING the
    // shipped source and re-running: the mutated tree has one rule in it,
    // so the only question it can answer is "which rows does the current
    // rule reject that the reverted one does not". A row the current rule
    // ADMITS and the reverted one REJECTED shows up in neither run's
    // failure list, because neither run fails on it.
    //
    // AND THAT IS EXACTLY WHAT ROUND 14 SHIPPED. Its guard made every
    // numeral after a digit-comma invisible, so two shapes ROUND 13
    // REJECTED — `at ws=16,<current>` and `medians of
    // <other>,<current>` — were ADMITTED by round 14. A one-sided
    // measurement reported a pure gain on a change that was partly a
    // loss.
    //
    // ## THE STANDING REQUIREMENT
    //
    // Every rule change from here on publishes BOTH numbers, computed by
    // this cell over the SAME corpus:
    //
    //   GAINED — rows the current rule rejects that the previous one
    //   admitted.
    //   LOST — rows the current rule admits that the previous one
    //   rejected.
    //
    // The two are computed from the same walk in the same order, so a row
    // appears in exactly one of them or in neither.
    const allocator = std.testing.allocator;

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        retraction_fixture_ledger,
        .{},
    );
    defer parsed.deinit();

    var corpus = try buildRetractionCorpus(allocator);
    defer corpus.deinit();

    var current = try judgeCorpusUnder(allocator, &corpus, parsed.value, shipped_mention_predicate);
    defer current.deinit(allocator);
    var previous = try judgeCorpusUnder(allocator, &corpus, parsed.value, .mentions_wide_guard);
    defer previous.deinit(allocator);

    // The two walks visited the same rows, which is what makes the
    // bit-for-bit comparison below a comparison of RULES.
    try std.testing.expectEqual(current.admitted.items.len, previous.admitted.items.len);
    // NON-VACUITY: the corpus is the whole matrix plus 28 markers x 9
    // generated sentences (one honest, eight launders). A walk that
    // silently visited nothing would report a clean two-sided zero.
    try std.testing.expectEqual(
        retraction_cases.len + retraction_markers.len * 9,
        current.admitted.items.len,
    );

    var gained: usize = 0;
    var lost: usize = 0;
    for (current.admitted.items, previous.admitted.items) |now, before| {
        if (!now and before) gained += 1;
        if (now and !before) lost += 1;
    }

    // ## THE MEASURED TWO-SIDED RESULT, at this tree
    //
    // GAINED 87: three case-matrix rows (the ws= comma, the pair comma
    // and the grouped-after-comma demotion) and 84 generated launders
    // (28 markers x the three comma-adjacent spellings). Every one of
    // them is a sentence that asserts the stale figure and was ADMITTED
    // by the round-14 rule.
    //
    // LOST 0. The narrowed guard declines a strict SUBSET of what the
    // wide one declined, so no sentence the round-14 rule rejected is
    // admitted now. That is asserted rather than assumed, and it is the
    // half round 14 never computed.
    try std.testing.expectEqual(@as(usize, 87), gained);
    try std.testing.expectEqual(@as(usize, 0), lost);

    // AND THE ABSOLUTE COUNTS ON BOTH SIDES, so the direction of the
    // change is legible without re-deriving it from the deltas.
    //
    //   ROUND 14 admitted 15 case rows, 84 launders, 28 honest.
    //   ROUND 15 admitted 12 case rows,  0 launders, 28 honest.
    //
    // The 12 the current rule admits are the NINE pinned residual rows —
    // the six synonym-demoting suffixes and the three negated
    // replacements — plus the three honest retractions the matrix
    // requires to survive. Round 14's 15 are those same 12 PLUS the three
    // comma-adjacent demotions R15-F1 closes.
    //
    // THE HONEST COUNT IS EQUAL ON BOTH SIDES, AT 28, AND THAT IS THE
    // POINT OF REPORTING IT: a "tightening" that bought its 87 rejections
    // by also rejecting honest retractions would show up here as a drop,
    // and the two-sided delta above would not distinguish the two. The
    // narrowing costs the honest family nothing.
    try std.testing.expectEqual(@as(usize, 12), current.admitted_case_rows);
    try std.testing.expectEqual(@as(usize, 15), previous.admitted_case_rows);
    try std.testing.expectEqual(@as(usize, 0), current.admitted_launders);
    try std.testing.expectEqual(@as(usize, 84), previous.admitted_launders);
    try std.testing.expectEqual(@as(usize, 28), current.admitted_honest);
    try std.testing.expectEqual(@as(usize, 28), previous.admitted_honest);

    // NON-VACUITY FOR THE COMPARISON ITSELF: the two rules must actually
    // DIFFER on this corpus. If a future change made them identical, both
    // deltas would be zero and every assertion above except this one
    // would still hold while the cell measured nothing.
    try std.testing.expect(gained + lost > 0);
}

test "ledger prose: MONOTONICITY — every shape the previous rule rejected is still rejected" {
    // ## R15-F3: the defect class round 14 shipped
    //
    // Round 14's guard SILENTLY NARROWED COVERAGE. It was written to add
    // a spelling and it removed two others, and nothing in the tree said
    // so: the case matrix grew, the generated matrix grew, every cell
    // passed, and two shapes round 13 rejected walked through.
    //
    // NO AMOUNT OF ADDING ROWS CATCHES THAT. A row added for the new
    // shape asserts the new shape; it says nothing about a shape that
    // used to be rejected. The only assertion that catches a silent
    // narrowing is one that quantifies over the OLD rule's rejections:
    //
    //   for every sentence the PREVIOUS rule rejected, the CURRENT rule
    //   must reject it too.
    //
    // This is a STANDING cell, not a round-15 one. Each round advances
    // `shipped_mention_predicate` and leaves the previous value as the
    // baseline arm, and this assertion is what makes advancing it a
    // deliberate act rather than a silent one.
    //
    // ## WHAT MONOTONICITY DOES *NOT* CLAIM
    //
    // It does not claim the rule only ever tightens in MEANING. A future
    // round may find that a shape the old rule rejected is an HONEST
    // sentence that ought to be admitted — round 12 did exactly that in
    // reverse, rejecting the honest subject-first active voice, and
    // recorded the cost in the row. If that happens, this cell FAILS, and
    // the correct response is to state the loosening in the ledger and in
    // this comment, with the sentence and the reason — not to delete the
    // assertion. A deliberate loosening is a decision; a silent one is
    // round 14.
    const allocator = std.testing.allocator;

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        retraction_fixture_ledger,
        .{},
    );
    defer parsed.deinit();

    var corpus = try buildRetractionCorpus(allocator);
    defer corpus.deinit();

    var current = try judgeCorpusUnder(allocator, &corpus, parsed.value, shipped_mention_predicate);
    defer current.deinit(allocator);

    // THE BASELINE IS EVERY PREVIOUS PREDICATE, not merely the last one.
    // Round 14 regressed against round 13 while agreeing with itself, so
    // a baseline of "the immediately preceding rule" would have caught
    // that one — and a baseline that stops there cannot catch a rule that
    // re-opens something two rounds old. Both are checked.
    const baselines = [_]MentionPredicate{ .bare, .mentions_wide_guard };
    for (baselines) |baseline| {
        var previous = try judgeCorpusUnder(allocator, &corpus, parsed.value, baseline);
        defer previous.deinit(allocator);
        try std.testing.expectEqual(current.admitted.items.len, previous.admitted.items.len);

        var regressions: usize = 0;
        // REPORTING READS THE SAME CACHED ROWS the verdicts were computed
        // from, index for index — so the sentence printed with a violation
        // is provably the sentence that produced the bit, rather than a
        // re-derivation that a template change could desynchronise.
        for (corpus.rows, current.admitted.items, previous.admitted.items) |row, now, before| {
            if (!(now and !before)) continue;
            regressions += 1;
            std.debug.print(
                "\nMONOTONICITY VIOLATION against `{s}`: the current rule ADMITS a " ++
                    "sentence the previous rule REJECTED.\n  kind: {s}\n  label: {s}\n" ++
                    "  text: {s}\n",
                .{ @tagName(baseline), @tagName(row.kind), row.label, row.text },
            );
        }
        try std.testing.expectEqual(current.admitted.items.len, corpus.rows.len);

        if (regressions != 0) {
            std.debug.print(
                "\n{d} shape(s) rejected by `{s}` are admitted by the current rule.\n" ++
                    "\n" ++
                    "THIS IS THE ROUND-14 DEFECT CLASS. A rule change that adds a spelling\n" ++
                    "can remove another one, and every other cell in this file stays green\n" ++
                    "while it happens — the case matrix asserts the shapes someone wrote\n" ++
                    "down, and a shape that STOPPED being rejected is in nobody's list.\n" ++
                    "\n" ++
                    "IF THE LOOSENING IS DELIBERATE, say so: name the sentence and the\n" ++
                    "reason in the ledger and in this cell's comment, and move the row.\n" ++
                    "DO NOT DELETE THIS ASSERTION.\n",
                .{ regressions, @tagName(baseline) },
            );
            return error.RetractionRuleCoverageRegressed;
        }
    }

    // NON-VACUITY: the baselines must actually be rules, and the corpus
    // must be non-empty, or "no regressions" is a statement about nothing.
    try std.testing.expect(baselines.len >= 2);
    try std.testing.expect(current.admitted.items.len >= retraction_cases.len);

    // ## THIS CELL IS LOAD-BEARING, AND THAT IS MEASURED RATHER THAN
    // ## ASSERTED
    //
    // Set `shipped_mention_predicate` to `.mentions_wide_guard` — which
    // IS the round-14 rule, restored exactly — and this cell FAILS with
    //
    //   `58 shape(s) rejected by \`bare\` are admitted by the current
    //   rule.`
    //
    // 58 = TWO case rows (the ws= comma and the pair comma) plus 56
    // generated launders (28 markers x those two comma spellings). Every
    // one is a sentence ROUND 13 REJECTED THROUGH THE BARE COUNT and
    // round 14 admitted, and every one printed with its text.
    //
    // THOSE 58 ARE PRECISELY THE ROUND-14 REGRESSION, and they are the
    // reason this cell exists: round 14 shipped with the case matrix
    // green, the generated matrix green and a published one-sided number
    // claiming a pure gain. This is the assertion that would have
    // failed. Measured at Zap HEAD with only that one constant changed:
    // 8 passed / 4 failed, exit 1.
    //
    // The third comma row — `grouped_after_comma` — is NOT among the 58,
    // and the arithmetic says why: the bare count cannot read a grouped
    // numeral either, so round 13 admitted that one too. It is a hole
    // both prior rounds carried and round 15 closes, which is a GAIN
    // rather than a regression, and it is reported as such by the
    // two-sided cell rather than here.
}

/// THE ADJUDICATED BOUND on how many times the retraction corpus may be
/// constructed per gate run.
///
/// THREE, one per rule cell: the generated-matrix cell, the two-sided
/// measurement cell and the monotonicity cell. Each holds ONE corpus for
/// its whole body and judges every predicate it needs against it.
///
/// This number is the SUBJECT of R16-F5, not an incidental constant. Round
/// 15 had EIGHT constructions of an identical deterministic corpus:
/// `judgeCorpusUnder` built one per call (two in the two-sided cell, three
/// in the monotonicity cell), the monotonicity reporting walk built a
/// seventh, and the generated-matrix cell built an eighth. The number was
/// nowhere in the tree, so growing it cost nothing and said nothing.
/// Raising this constant is now an edit someone has to make and justify.
const max_corpus_constructions_per_run = 3;

test "gate cost: the corpus is built ONCE per cell, and the walk multiplier cannot silently return" {
    // ## R16-F5: three rounds of flat cost gave no signal, then a 4.8x
    //
    // The doc-drift step read 0.13 s, 0.15 s and 0.18 s in rounds 12, 13
    // and 14 — a flat trend nobody had to watch, because nothing in the
    // tree was watching. Round 15 took it to 2 s wall and ~14 M RSS, a
    // 4.8x step, WITH EVERY ASSERTION IN THIS FILE GREEN. Cost is not a
    // correctness property, so no correctness cell moved.
    //
    // THE CAUSE WAS ARCHITECTURAL, NOT A HOT LOOP. Round 15 made rules
    // data (`MentionPredicate`) and derived a verdict per rule, and each
    // derivation re-walked the corpus — rebuilding 252 `allocPrint`
    // sentences and re-finding 313 figures every time. Measured on this
    // machine, one construction pass is ~51 ms of `allocPrint` and ~4 ms
    // of figure collection against ~3 ms of actual judging, so the file
    // spent nearly all of its wall clock rebuilding identical strings.
    //
    // ## WHAT THIS CELL ASSERTS, AND WHY IN THIS QUANTITY
    //
    // It asserts the ONE fact that regressed and would regress again: HOW
    // MANY TIMES THE CORPUS IS CONSTRUCTED. `buildRetractionCorpus`
    // counts itself, so the count is exact and cannot be approximated
    // away by an allocator that pools.
    //
    // A WALL-CLOCK BOUND WAS CONSIDERED AND REJECTED FOR THE ASSERTION,
    // and the reason is stated rather than left implicit: seconds are not
    // a property of this tree, they are a property of the machine the
    // suite happens to run on. A cell asserting "under 500 ms" fails
    // honestly-green code on a loaded box and passes a 5x regression on a
    // fast one. The construction count is deterministic — same sentences,
    // same templates, no environment input, no dependence on cell order
    // beyond this cell running last — so it is the quantity that can be
    // ASSERTED rather than merely observed.
    //
    // THE WALL CLOCK IS STILL RECORDED, per round, in the ledger's
    // P0-14-GATE-COST entry, because it is what a reader notices in a
    // build log. The ledger carries the number; this cell carries the
    // bound.
    //
    // ## WHY THIS CELL MUST BE THE LAST ONE IN THE FILE
    //
    // It reads a process-wide counter that the three rule cells increment.
    // Zig runs the tests in a file in source order, so this cell sees all
    // three constructions exactly when it is defined after them. That is
    // asserted rather than assumed: the count is checked to be EXACTLY the
    // bound, so a cell added after this one — which would make the count
    // read low here — fails immediately.
    const allocator = std.testing.allocator;

    // THE THREE RULE CELLS HAVE RUN, and each built exactly one corpus.
    // A fourth construction anywhere in the file makes this fail with the
    // true number, and so does a cell that stopped building one at all.
    try std.testing.expectEqual(
        @as(usize, max_corpus_constructions_per_run),
        corpus_constructions,
    );

    // ## THE MULTIPLIER IS THE THING UNDER TEST
    //
    // Judging must be FREE of construction: every predicate is judged
    // against the SAME cached corpus. This measures it directly — build
    // one corpus, judge three rules against it, and require that the
    // construction count rose by exactly ONE.
    //
    // Round 15's `judgeCorpusUnder` built a corpus per call. Restore that
    // and this assertion fails with 4 rather than 3 extra constructions.
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        retraction_fixture_ledger,
        .{},
    );
    defer parsed.deinit();

    const before = corpus_constructions;
    var corpus = try buildRetractionCorpus(allocator);
    defer corpus.deinit();

    for ([_]MentionPredicate{ .bare, .mentions_wide_guard, .mentions_narrow_guard }) |predicate| {
        var verdict = try judgeCorpusUnder(allocator, &corpus, parsed.value, predicate);
        defer verdict.deinit(allocator);
        // NON-VACUITY: each judgement really did decide every row, so the
        // "judging is free" claim is about the whole corpus and not about
        // an early return.
        try std.testing.expectEqual(corpus.rows.len, verdict.admitted.items.len);
    }
    try std.testing.expectEqual(@as(usize, 1), corpus_constructions - before);

    // AND THE CORPUS THIS CELL BUILT IS THE WHOLE CORPUS, so the bound
    // above is a bound on building 313 sentences rather than on building
    // a degenerate one.
    try std.testing.expectEqual(
        retraction_cases.len + retraction_markers.len * (1 + launder_positions.len),
        corpus.rows.len,
    );
    try std.testing.expectEqual(corpus.rows.len, corpus.figures.len);

    // ## AND THE BOUND IS CHECKED AGAINST THE SOURCE, NOT AGAINST A
    // ## COMMENT
    //
    // Counting at runtime catches a construction that RUNS. A call site
    // added inside a branch that happens not to be taken would not be
    // counted, so the call sites are also counted in the source text: one
    // per rule cell, plus this cell's own measuring call.
    const source = try readBuildRootFile(allocator, gate_source_path);
    defer allocator.free(source);

    var call_sites: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "buildRetractionCorpus(")) |at| {
        cursor = at + "buildRetractionCorpus(".len;
        const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..at], '\n')) |newline|
            newline + 1
        else
            0;
        const line = source[line_start..at];
        // THREE THINGS THAT ARE NOT CALLS, each excluded for its own
        // reason rather than by one loose heuristic:
        //
        //   the DEFINITION — `fn buildRetractionCorpus(`;
        //   a COMMENT mention — the `//` opens before the name;
        //   and THIS SCANNER'S OWN NEEDLE — the name stands inside a
        //   string literal, so the byte immediately before it is a quote.
        //   Without this the scanner counts itself, which is the
        //   self-reference defect this program has already shipped twice
        //   in the commit set.
        if (std.mem.indexOf(u8, line, "fn ") != null) continue;
        if (std.mem.indexOf(u8, line, "//") != null) continue;
        if (at > 0 and source[at - 1] == '"') continue;
        call_sites += 1;
    }
    try std.testing.expectEqual(
        max_corpus_constructions_per_run + 1,
        call_sites,
    );
}
