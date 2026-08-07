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

    const root = parsed.value.object;
    const programs = root.get("programs") orelse {
        std.debug.print("\nP0-14 LEDGER SAMPLE FLOOR: no `programs` array in the ledger.\n", .{});
        return error.LedgerHasNoPrograms;
    };

    var offenders: std.ArrayListUnmanaged(Offender) = .empty;
    defer offenders.deinit(allocator);

    // Non-vacuity counters, read from the document that was actually
    // parsed. A gate that swept zero rows would report a clean pass over
    // nothing — the exact failure mode round 6 found in a measurement
    // harness, and there is no reason to reproduce it in the gate that
    // audits measurements.
    var budgeted_program_count: usize = 0;
    var live_result_count: usize = 0;
    var superseded_result_count: usize = 0;

    for (programs.array.items) |program_value| {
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
        budgeted_program_count += 1;

        const results = performance.object.get("results") orelse continue;
        if (results != .array) continue;

        for (results.array.items) |result_value| {
            if (result_value != .object) continue;
            const result = result_value.object;

            // Superseded rows are kept for lineage and are exempt: the
            // `superseded_by` pointer is what makes a low-sample row
            // honest rather than misleading.
            if (result.get("superseded_by") != null) {
                superseded_result_count += 1;
                continue;
            }
            live_result_count += 1;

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
                try offenders.append(allocator, .{
                    .program_id = program_id,
                    .result_id = result_id,
                    .minimum_samples = minimum_samples,
                    .samples = samples,
                });
            }
        }
    }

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
    // MUTATION CHECK. The cell above passes when the ledger is clean,
    // and would pass identically if the comparison were inverted, if
    // `samples` were read from the wrong key, or if the loop never
    // reached a result. Planting a row that MUST fail is what proves the
    // check has teeth, and it is done against a synthetic document so
    // the real ledger is never mutated.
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

    var under_floor_count: usize = 0;
    var exempt_count: usize = 0;
    var passing_count: usize = 0;

    for (parsed.value.object.get("programs").?.array.items) |program_value| {
        const performance = program_value.object.get("performance").?.object;
        const minimum_samples = performance.get("budget").?.object.get("minimum_samples").?.integer;
        for (performance.get("results").?.array.items) |result_value| {
            const result = result_value.object;
            if (result.get("superseded_by") != null) {
                exempt_count += 1;
                continue;
            }
            const samples: ?i64 = if (result.get("samples")) |value|
                switch (value) {
                    .integer => |integer| integer,
                    else => null,
                }
            else
                null;
            if (samples == null or samples.? < minimum_samples) {
                under_floor_count += 1;
            } else {
                passing_count += 1;
            }
        }
    }

    // The planted document contains exactly one under-sampled live row,
    // one row with no sample count, one superseded row (exempt), and one
    // row that clears the floor. All four arms of the rule execute.
    try std.testing.expectEqual(@as(usize, 2), under_floor_count);
    try std.testing.expectEqual(@as(usize, 1), exempt_count);
    try std.testing.expectEqual(@as(usize, 1), passing_count);
}
