//! Standing sample-floor gate over the security-remediation ledger.
//!
//! Every program in `docs/security-remediation/ledger.json` that
//! declares a performance budget declares a `minimum_samples` in it —
//! the number of paired samples a measurement must carry before its
//! figure is a measurement rather than an anecdote. Round 6 of P0-14
//! found a harness calling its measurement function exactly ONCE per
//! point while the program mandated at least five, fixed the harness,
//! and left the identical defect in the RECORDED ARTIFACT: the ledger
//! row still read `"samples": 1`.
//!
//! That is the failure this gate exists to make impossible. A defect
//! closed in the code and left standing in the published number is
//! worse than one closed in neither, because the artifact is what a
//! reader trusts and the reader has no way to tell it apart from a
//! sound one. So the check is MECHANICAL and runs in `zig build test`
//! alongside the other standing gates rather than living in a review
//! checklist.
//!
//! ## The rule
//!
//! For every program's `performance.results[]` entry whose
//! `superseded_by` is ABSENT — i.e. every result the ledger still
//! stands behind — `samples` must be present and at least the enclosing
//! program's `performance.budget.minimum_samples`.
//!
//! Superseded rows are exempt on purpose. They are kept for lineage: a
//! reader following how a number was corrected needs to see the flawed
//! one, and demanding it meet today's floor would mean either deleting
//! the history or falsifying it. The `superseded_by` pointer is what
//! makes a low-sample row honest — it says "this was replaced and here
//! is by what" — so the gate keys on exactly that.
//!
//! A result with no `samples` key at all FAILS rather than passing: an
//! absent sample count on a live result is a number whose weight nobody
//! recorded, which is the same defect one step earlier.
//!
//! ## Why a JSON parse rather than a text scan
//!
//! The other standing gates in this directory read source as TEXT
//! because their subject is Zig code and the property is "this pattern
//! must not reappear". Here the subject is structured data with a real
//! schema, and the property is a per-row numeric comparison against a
//! value declared elsewhere in the same document. A text scan could
//! only approximate that — it could not associate a `samples` value
//! with the budget of the program that encloses it, which is the whole
//! question.

const std = @import("std");

const ledger_relative_path = "docs/security-remediation/ledger.json";

/// The ledger is a few hundred KiB of JSON; the limit is generous
/// enough that growth does not trip it and bounded so a corrupt or
/// truncated read fails rather than exhausting memory.
const ledger_read_limit = 8 * 1024 * 1024;

fn readLedger(allocator: std.mem.Allocator) ![]u8 {
    var docs_dir = try std.Io.Dir.cwd().openDir(std.Options.debug_io, "docs/security-remediation", .{});
    defer docs_dir.close(std.Options.debug_io);
    return docs_dir.readFileAlloc(
        std.Options.debug_io,
        "ledger.json",
        allocator,
        .limited(ledger_read_limit),
    );
}

/// One live result that fails the floor, named so the failure message
/// can point at the row a maintainer has to fix.
const Offender = struct {
    program_id: []const u8,
    result_id: []const u8,
    minimum_samples: i64,
    /// Null when the row carries no `samples` key at all.
    samples: ?i64,
};

/// What one traversal of a ledger document found. Borrows its string
/// slices from the caller's parsed JSON, which must outlive it.
const Audit = struct {
    offenders: std.ArrayListUnmanaged(Offender),
    /// Programs that declare `performance.budget.minimum_samples`.
    budgeted_program_count: usize,
    /// Results the ledger still stands behind (no `superseded_by`).
    live_result_count: usize,
    /// Results exempted by a `superseded_by` pointer.
    superseded_result_count: usize,
    /// Live results that met the floor.
    passing_result_count: usize,

    fn deinit(audit: *Audit, allocator: std.mem.Allocator) void {
        audit.offenders.deinit(allocator);
    }
};

/// THE RULE, in exactly one place (P0-14 round 8).
///
/// Both cells below call THIS function: the standing cell on the real
/// ledger, the mutation cell on a planted document. That is the point of
/// the refactor. The round-7 mutation cell re-implemented the traversal
/// inline against its synthetic document, so it verified the SPECIFICATION
/// and not the shipped code path — invert the comparison here, read
/// `samples` from the wrong key, or fail to descend into `results`, and
/// the planted row would still have been "caught" by the cell's own
/// private copy while the real audit sailed past. A mutation check that
/// cannot fail when the code it guards is broken is decoration.
///
/// Now the planted document is fed through the same descent, the same key
/// lookups, the same exemption test and the same comparison that judge the
/// real ledger, so breaking any of them breaks the mutation cell too.
fn auditLedger(allocator: std.mem.Allocator, root: std.json.Value) !Audit {
    var audit: Audit = .{
        .offenders = .empty,
        .budgeted_program_count = 0,
        .live_result_count = 0,
        .superseded_result_count = 0,
        .passing_result_count = 0,
    };
    errdefer audit.deinit(allocator);

    if (root != .object) return error.LedgerHasNoPrograms;
    const programs = root.object.get("programs") orelse return error.LedgerHasNoPrograms;
    if (programs != .array) return error.LedgerHasNoPrograms;

    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const program = program_value.object;
        const program_id = if (program.get("id")) |value|
            switch (value) {
                .string => |text| text,
                else => "<unnamed program>",
            }
        else
            "<unnamed program>";

        const performance = program.get("performance") orelse continue;
        if (performance != .object) continue;
        const budget = performance.object.get("budget") orelse continue;
        if (budget != .object) continue;
        const minimum_value = budget.object.get("minimum_samples") orelse continue;
        const minimum_samples = switch (minimum_value) {
            .integer => |value| value,
            else => continue,
        };
        audit.budgeted_program_count += 1;

        const results = performance.object.get("results") orelse continue;
        if (results != .array) continue;

        for (results.array.items) |result_value| {
            if (result_value != .object) continue;
            const result = result_value.object;

            // Superseded rows are kept for lineage and are exempt: the
            // `superseded_by` pointer is what makes a low-sample row
            // honest rather than misleading.
            if (result.get("superseded_by") != null) {
                audit.superseded_result_count += 1;
                continue;
            }
            audit.live_result_count += 1;

            const result_id = if (result.get("id")) |value|
                switch (value) {
                    .string => |text| text,
                    else => "<unnamed result>",
                }
            else
                "<unnamed result>";

            const samples: ?i64 = if (result.get("samples")) |value|
                switch (value) {
                    .integer => |integer| integer,
                    else => null,
                }
            else
                null;

            if (samples == null or samples.? < minimum_samples) {
                try audit.offenders.append(allocator, .{
                    .program_id = program_id,
                    .result_id = result_id,
                    .minimum_samples = minimum_samples,
                    .samples = samples,
                });
            } else {
                audit.passing_result_count += 1;
            }
        }
    }

    return audit;
}

test "ledger: every live performance result meets its program's sample floor" {
    const allocator = std.testing.allocator;

    const ledger_text = readLedger(allocator) catch |err| {
        // A gate that cannot find its subject must say so rather than
        // pass. `zig build test` runs from the build root, so the only
        // way this fails is a moved or deleted ledger — which is itself
        // a finding.
        std.debug.print(
            "\nP0-14 LEDGER SAMPLE FLOOR: cannot read {s} ({s}). The gate audits that\n" ++
                "file; if it moved, update `ledger_relative_path` here.\n",
            .{ ledger_relative_path, @errorName(err) },
        );
        return err;
    };
    defer allocator.free(ledger_text);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, ledger_text, .{});
    defer parsed.deinit();

    // The SAME traversal the mutation cell exercises.
    var audit = auditLedger(allocator, parsed.value) catch |err| {
        std.debug.print(
            "\nP0-14 LEDGER SAMPLE FLOOR: cannot audit {s} ({s}).\n",
            .{ ledger_relative_path, @errorName(err) },
        );
        return err;
    };
    defer audit.deinit(allocator);

    const offenders = audit.offenders;
    // Non-vacuity counters, read from the document that was actually
    // parsed. A gate that swept zero rows would report a clean pass over
    // nothing — the exact failure mode round 6 found in a measurement
    // harness, and there is no reason to reproduce it in the gate that
    // audits measurements.
    const budgeted_program_count = audit.budgeted_program_count;
    const live_result_count = audit.live_result_count;
    const superseded_result_count = audit.superseded_result_count;

    if (offenders.items.len != 0) {
        std.debug.print(
            "\nP0-14 LEDGER SAMPLE FLOOR: {d} performance result(s) the ledger still\n" ++
                "stands behind carry fewer samples than their program's own\n" ++
                "`budget.minimum_samples` — or carry no sample count at all. A figure\n" ++
                "below the floor is an anecdote published as a measurement. Either\n" ++
                "REGENERATE the artifact from a run that meets the floor, or supersede\n" ++
                "the row with one that does and record the `superseded_by` pointer.\n",
            .{offenders.items.len},
        );
        for (offenders.items) |offender| {
            if (offender.samples) |samples| {
                std.debug.print(
                    "  {s} / {s}: samples={d}, minimum={d}\n",
                    .{ offender.program_id, offender.result_id, samples, offender.minimum_samples },
                );
            } else {
                std.debug.print(
                    "  {s} / {s}: NO `samples` key, minimum={d}\n",
                    .{ offender.program_id, offender.result_id, offender.minimum_samples },
                );
            }
        }
        return error.LedgerResultBelowSampleFloor;
    }

    // NON-VACUITY. The floors are deliberately at 1 rather than at the
    // measured counts: the cell's job is to catch a ledger that stopped
    // carrying budgeted programs or live results at all, not to pin
    // numbers that move with every program the campaign closes.
    if (budgeted_program_count == 0) {
        std.debug.print(
            "\nP0-14 LEDGER SAMPLE FLOOR: no program declares `performance.budget.minimum_samples`,\n" ++
                "so this gate swept nothing. That is a finding, not a pass.\n",
            .{},
        );
        return error.LedgerHasNoBudgetedProgram;
    }
    if (live_result_count == 0) {
        std.debug.print(
            "\nP0-14 LEDGER SAMPLE FLOOR: every performance result is superseded, so this\n" ++
                "gate swept nothing. That is a finding, not a pass.\n",
            .{},
        );
        return error.LedgerHasNoLiveResult;
    }
    // The superseded population is what makes the exemption meaningful.
    // Zero of them would mean the exemption arm never executes, and a
    // rule whose exemption is never taken is untested.
    try std.testing.expect(superseded_result_count >= 1);
}

test "ledger: the sample floor is enforced against a planted under-sampled row" {
    // MUTATION CHECK, THROUGH THE GATE'S OWN TRAVERSAL. The cell above
    // passes when the ledger is clean, and would pass identically if the
    // comparison were inverted, if `samples` were read from the wrong key,
    // or if the loop never reached a result. Planting a row that MUST fail
    // is what proves the check has teeth — but only if the planted
    // document is judged by the SHIPPED code.
    //
    // Round 7's form of this cell re-implemented the descent, the key
    // lookups and the comparison inline, so it verified the specification
    // and left `auditLedger` unguarded: every mutation named above would
    // have been caught by this cell's private copy while the real audit
    // waved it through. It now calls `auditLedger` — the same function the
    // standing cell runs against the real ledger — so any such mutation
    // fails HERE as well.
    const allocator = std.testing.allocator;

    const planted_ledger =
        \\{
        \\  "programs": [
        \\    {
        \\      "id": "PLANTED-01",
        \\      "performance": {
        \\        "budget": { "minimum_samples": 5 },
        \\        "results": [
        \\          { "id": "PLANTED-01-LIVE-UNDER", "samples": 1 },
        \\          { "id": "PLANTED-01-LIVE-OK", "samples": 7 },
        \\          { "id": "PLANTED-01-SUPERSEDED", "samples": 1,
        \\            "superseded_by": "PLANTED-01-LIVE-OK" },
        \\          { "id": "PLANTED-01-NO-SAMPLES" }
        \\        ]
        \\      }
        \\    }
        \\  ]
        \\}
    ;

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, planted_ledger, .{});
    defer parsed.deinit();

    var audit = try auditLedger(allocator, parsed.value);
    defer audit.deinit(allocator);

    // The planted document contains exactly one under-sampled live row,
    // one row with no sample count, one superseded row (exempt), and one
    // row that clears the floor. All four arms of the rule execute.
    try std.testing.expectEqual(@as(usize, 1), audit.budgeted_program_count);
    try std.testing.expectEqual(@as(usize, 2), audit.offenders.items.len);
    try std.testing.expectEqual(@as(usize, 1), audit.superseded_result_count);
    try std.testing.expectEqual(@as(usize, 1), audit.passing_result_count);
    try std.testing.expectEqual(@as(usize, 3), audit.live_result_count);

    // The offenders are named, and for the RIGHT reasons: the gate must
    // distinguish "below the floor" from "no sample count at all", because
    // the remedies differ (re-run vs record the count). Reading the wrong
    // key would still produce two offenders, so the cell checks WHICH rows
    // and WHY, not merely how many.
    try std.testing.expectEqualStrings("PLANTED-01-LIVE-UNDER", audit.offenders.items[0].result_id);
    try std.testing.expectEqual(@as(?i64, 1), audit.offenders.items[0].samples);
    try std.testing.expectEqual(@as(i64, 5), audit.offenders.items[0].minimum_samples);
    try std.testing.expectEqualStrings("PLANTED-01-NO-SAMPLES", audit.offenders.items[1].result_id);
    try std.testing.expectEqual(@as(?i64, null), audit.offenders.items[1].samples);
    try std.testing.expectEqualStrings("PLANTED-01", audit.offenders.items[0].program_id);
}

test "ledger: the sample-floor audit exempts a superseded row and only a superseded row" {
    // The exemption is the arm most likely to rot into a blanket pass: a
    // mutation that treats EVERY row as exempt leaves the standing cell
    // green (no offenders) and the mutation cell above green on its
    // offender count only if that count is also checked — which it is, but
    // the converse mutation (exempting nothing) would misreport lineage
    // rows as violations without any cell noticing. This document differs
    // from the one above in exactly one bit: the same under-sampled row,
    // once live and once superseded.
    const allocator = std.testing.allocator;

    const live_form =
        \\{"programs":[{"id":"EXEMPT-01","performance":{"budget":{"minimum_samples":5},
        \\ "results":[{"id":"R","samples":1},{"id":"OK","samples":5}]}}]}
    ;
    const superseded_form =
        \\{"programs":[{"id":"EXEMPT-01","performance":{"budget":{"minimum_samples":5},
        \\ "results":[{"id":"R","samples":1,"superseded_by":"OK"},{"id":"OK","samples":5}]}}]}
    ;

    var live_parsed = try std.json.parseFromSlice(std.json.Value, allocator, live_form, .{});
    defer live_parsed.deinit();
    var live_audit = try auditLedger(allocator, live_parsed.value);
    defer live_audit.deinit(allocator);

    var superseded_parsed = try std.json.parseFromSlice(std.json.Value, allocator, superseded_form, .{});
    defer superseded_parsed.deinit();
    var superseded_audit = try auditLedger(allocator, superseded_parsed.value);
    defer superseded_audit.deinit(allocator);

    // Live: the under-sampled row is an offender. Superseded: it is not,
    // and it is counted as exempt rather than silently dropped.
    try std.testing.expectEqual(@as(usize, 1), live_audit.offenders.items.len);
    try std.testing.expectEqual(@as(usize, 0), live_audit.superseded_result_count);
    try std.testing.expectEqual(@as(usize, 0), superseded_audit.offenders.items.len);
    try std.testing.expectEqual(@as(usize, 1), superseded_audit.superseded_result_count);
}
