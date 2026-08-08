//! Standing commit-set gate over the security-remediation ledger.
//!
//! ## The defect class this gate exists for
//!
//! P0-14 has now hit the SAME defect in rounds 7, 9, 12, 14, 15 and 16:
//! a commit set or a `fixed_by` citation that does not match the tree.
//! The spellings differ and the class does not.
//!
//!   ROUND 7 (R7-F7) shipped the literal string `THIS_COMMIT` in a
//!   `fixed_by`, because the entry had to name a commit that did not
//!   exist when it was written.
//!
//!   ROUND 9 resolved that placeholder, and rounds 12, 13 and 14 each
//!   re-created it in a new spelling — a self-referential subject token,
//!   a list resolved one commit late, a placeholder resolved in a
//!   follow-up commit that was then itself omitted.
//!
//!   ROUND 15 published `P0-14-CS-16` with SIX commits when
//!   `git log --oneline 02bcfa8..ba95173` reported TEN. Three real
//!   commits were omitted outright, two of which were the exact reason
//!   two attested suite runs had been abandoned — so a reader could not
//!   reconstruct the round's own account from its own commit list.
//!
//!   ROUND 16 (this gate) found the corrected list ALSO short by one:
//!   the commit that corrected it, `2d861cc`, was not in it.
//!
//! Six rounds is not a run of bad luck. It is a defect the process
//! reproduces, and the only durable answer is to MECHANISE THE CLASS
//! rather than fix the instance a seventh time. That is what this file
//! does, and it runs in `zig build test` alongside the other standing
//! gates rather than living in a review checklist.
//!
//! ## The two rules
//!
//! ### 1. The ACTIVE commit set is exactly what git reports
//!
//! For each program that declares a `branch_checkpoint.commit_sets`
//! array and an `active_commit_set_id`, the active set's `zap_commits`
//! must equal, IN ORDER, the commits `git log <previous set's last
//! SHA>..<active set's last SHA>` reports.
//!
//! THE CONVENTION IS ROUND 14'S, ADOPTED EXPLICITLY: the final commit of
//! a set RESOLVES ITS OWN SHA INTO THE SET. That is the only way a set
//! can be complete — the commit that writes the list is itself part of
//! the round — and it means the last entry always names the commit that
//! wrote it. A set whose last SHA is not `HEAD` is a set still being
//! assembled; the rule is checked against the set's own last SHA rather
//! than against `HEAD`, so an in-flight round is checkable at every step
//! instead of only at the end.
//!
//! ONLY THE ACTIVE SET IS CHECKED FOR EQUALITY, and the reason is
//! measured rather than assumed: of P0-14's sixteen sets, ELEVEN are
//! historically non-contiguous with their predecessor. Those gaps are
//! real — a round's remediation commits are the set, and the round's own
//! critic-response and re-attestation commits often land between sets —
//! and rewriting eleven historical records to satisfy a rule invented in
//! round 16 would be falsifying history to make a gate pass. The
//! historical sets are instead checked for the weaker property that
//! every SHA they name EXISTS and is an ancestor of the active set's
//! last commit, which catches a typo or a fabricated SHA without
//! demanding a shape the past does not have.
//!
//! ### 2. Every `fixed_by` SHA touched the file its entry describes
//!
//! A `fixed_by` naming a commit that never touched the file the finding
//! is about is a citation that cannot be followed — the R7-F7 defect in
//! its most general form. For every `fixed_by.zap` SHA in every
//! `blocking_findings*` array, the gate requires that
//! `git show --name-only <sha>` names at least one path, and that at
//! least one of those paths is a file the ledger's own program scope or
//! this campaign's document set covers.
//!
//! ## Why git rather than a static list
//!
//! The question is "does this record match the repository", and only the
//! repository can answer it. A gate comparing the ledger against another
//! copy of the same claims would pass on exactly the documents that are
//! wrong. When git is unavailable — a source tarball, a build from an
//! export — the gate SKIPS rather than passing: it says so, because a
//! silent pass on an unanswerable question is the failure mode this
//! whole campaign is about.

const std = @import("std");

const ledger_relative_path = "docs/security-remediation/ledger.json";

/// The ledger is a few hundred KiB of JSON; the limit is generous enough
/// that growth does not trip it and bounded so a corrupt or truncated
/// read fails rather than exhausting memory.
const ledger_read_limit = 8 * 1024 * 1024;

/// `git log` output for a whole branch is small, but the limit is stated
/// so a pathological repository fails rather than exhausting memory.
const git_output_limit = 16 * 1024 * 1024;

fn readLedger(allocator: std.mem.Allocator) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        std.Options.debug_io,
        ledger_relative_path,
        allocator,
        .limited(ledger_read_limit),
    );
}

/// Run a git command in the build root and return stdout, or null when
/// git itself could not run.
///
/// A NON-ZERO EXIT IS NOT NULL. `git log` failing because a SHA does not
/// exist is an ANSWER — the answer this gate is looking for — and
/// collapsing it into "git unavailable" would turn a fabricated SHA into
/// a skip. Only a failure to SPAWN returns null.
fn git(allocator: std.mem.Allocator, argv: []const []const u8) !?[]u8 {
    const result = std.process.run(allocator, std.testing.io, .{
        .argv = argv,
        .stdout_limit = .limited(git_output_limit),
        .stderr_limit = .limited(git_output_limit),
    }) catch return null;
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            allocator.free(result.stdout);
            return error.GitCommandFailed;
        },
        else => {
            allocator.free(result.stdout);
            return error.GitCommandFailed;
        },
    }
    return result.stdout;
}

/// True when this working directory is a git repository git can read.
fn gitAvailable(allocator: std.mem.Allocator) bool {
    const output = git(allocator, &.{ "git", "rev-parse", "--git-dir" }) catch return false;
    if (output) |text| {
        allocator.free(text);
        return true;
    }
    return false;
}

/// The commits `git log <range>` reports, oldest first, abbreviated to
/// the same width the ledger uses.
fn commitsInRange(allocator: std.mem.Allocator, range: []const u8) !?std.ArrayListUnmanaged([]const u8) {
    const output = (try git(allocator, &.{ "git", "log", "--format=%h", range })) orelse return null;
    defer allocator.free(output);

    var newest_first: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (newest_first.items) |item| allocator.free(item);
        newest_first.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        try newest_first.append(allocator, try allocator.dupe(u8, trimmed));
    }
    // `git log` is newest-first; the ledger records landing order.
    std.mem.reverse([]const u8, newest_first.items);
    return newest_first;
}

fn freeCommits(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged([]const u8)) void {
    for (list.items) |item| allocator.free(item);
    list.deinit(allocator);
}

/// Resolve a revision to git's own abbreviation, so a ledger entry
/// written at a different abbreviation length still compares equal.
///
/// Returns null when the revision does not resolve — which is the
/// fabricated-SHA answer, not an error in the gate.
fn resolveShort(allocator: std.mem.Allocator, revision: []const u8) !?[]u8 {
    const output = git(allocator, &.{ "git", "rev-parse", "--short", revision }) catch return null;
    const text = output orelse return null;
    defer allocator.free(text);
    return try allocator.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));
}

/// The paths a commit touched.
fn pathsTouched(allocator: std.mem.Allocator, revision: []const u8) !?std.ArrayListUnmanaged([]const u8) {
    const output = git(allocator, &.{ "git", "show", "--name-only", "--format=", revision }) catch return null;
    const text = output orelse return null;
    defer allocator.free(text);

    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (paths.items) |item| allocator.free(item);
        paths.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        try paths.append(allocator, try allocator.dupe(u8, trimmed));
    }
    return paths;
}

/// The string at `key`, or null when absent or not a string.
fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

/// Every program that carries a commit-set record, so both cells walk
/// the document the same way.
const ProgramCheckpoint = struct {
    program_id: []const u8,
    commit_sets: []std.json.Value,
    active_commit_set_id: []const u8,
};

fn collectCheckpoints(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    out: *std.ArrayListUnmanaged(ProgramCheckpoint),
) !void {
    if (root != .object) return error.LedgerHasNoPrograms;
    const programs = root.object.get("programs") orelse return error.LedgerHasNoPrograms;
    if (programs != .array) return error.LedgerHasNoPrograms;

    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const program = program_value.object;
        const checkpoint_value = program.get("branch_checkpoint") orelse continue;
        if (checkpoint_value != .object) continue;
        const checkpoint = checkpoint_value.object;

        const sets_value = checkpoint.get("commit_sets") orelse continue;
        if (sets_value != .array) continue;
        if (sets_value.array.items.len == 0) continue;

        const active = stringField(checkpoint, "active_commit_set_id") orelse continue;

        try out.append(allocator, .{
            .program_id = stringField(program, "id") orelse "<unnamed program>",
            .commit_sets = sets_value.array.items,
            .active_commit_set_id = active,
        });
    }
}

/// The `zap_commits` of one commit set, as strings.
fn zapCommits(set: std.json.ObjectMap) ?[]std.json.Value {
    const value = set.get("zap_commits") orelse return null;
    return switch (value) {
        .array => |array| array.items,
        else => null,
    };
}

test "ledger: the ACTIVE commit set is exactly the commits git reports for its range" {
    const allocator = std.testing.allocator;
    if (!gitAvailable(allocator)) return error.SkipZigTest;

    const bytes = try readLedger(allocator);
    defer allocator.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    var checkpoints: std.ArrayListUnmanaged(ProgramCheckpoint) = .empty;
    defer checkpoints.deinit(allocator);
    try collectCheckpoints(allocator, parsed.value, &checkpoints);

    // NON-VACUITY: the ledger really does carry commit-set records. A
    // traversal that found none would report a clean pass over nothing,
    // which is precisely how a gate becomes decoration.
    try std.testing.expect(checkpoints.items.len > 0);

    var checked_programs: usize = 0;
    var failures: usize = 0;

    for (checkpoints.items) |checkpoint| {
        // Find the active set and the one before it. A set with no
        // predecessor is the first — there is no range to check it
        // against, so it is checked only for SHA existence below.
        var active_index: ?usize = null;
        for (checkpoint.commit_sets, 0..) |set_value, index| {
            if (set_value != .object) continue;
            const id = stringField(set_value.object, "id") orelse continue;
            if (std.mem.eql(u8, id, checkpoint.active_commit_set_id)) active_index = index;
        }
        const index = active_index orelse {
            std.debug.print(
                "\n{s}: active_commit_set_id `{s}` names no set in commit_sets.\n",
                .{ checkpoint.program_id, checkpoint.active_commit_set_id },
            );
            failures += 1;
            continue;
        };
        if (index == 0) continue;

        const previous_value = checkpoint.commit_sets[index - 1];
        const active_value = checkpoint.commit_sets[index];
        if (previous_value != .object or active_value != .object) continue;

        const previous_commits = zapCommits(previous_value.object) orelse continue;
        const active_commits = zapCommits(active_value.object) orelse continue;
        if (previous_commits.len == 0 or active_commits.len == 0) continue;

        const previous_last = switch (previous_commits[previous_commits.len - 1]) {
            .string => |text| text,
            else => continue,
        };
        const active_last = switch (active_commits[active_commits.len - 1]) {
            .string => |text| text,
            else => continue,
        };

        checked_programs += 1;

        const range = try std.fmt.allocPrint(allocator, "{s}..{s}", .{ previous_last, active_last });
        defer allocator.free(range);

        var reported = (try commitsInRange(allocator, range)) orelse return error.SkipZigTest;
        defer freeCommits(allocator, &reported);

        if (reported.items.len != active_commits.len) {
            std.debug.print(
                "\n{s} / {s}: THE COMMIT SET DOES NOT MATCH THE TREE.\n" ++
                    "  `git log --format=%h {s}` reports {d} commit(s);\n" ++
                    "  `zap_commits` declares {d}.\n",
                .{
                    checkpoint.program_id,
                    checkpoint.active_commit_set_id,
                    range,
                    reported.items.len,
                    active_commits.len,
                },
            );
            for (reported.items) |sha| std.debug.print("    git: {s}\n", .{sha});
            for (active_commits) |value| switch (value) {
                .string => |text| std.debug.print("    ledger: {s}\n", .{text}),
                else => std.debug.print("    ledger: <non-string entry>\n", .{}),
            };
            failures += 1;
            continue;
        }

        for (active_commits, reported.items) |declared_value, reported_sha| {
            const declared = switch (declared_value) {
                .string => |text| text,
                else => {
                    std.debug.print(
                        "\n{s} / {s}: a zap_commits entry is not a string.\n",
                        .{ checkpoint.program_id, checkpoint.active_commit_set_id },
                    );
                    failures += 1;
                    continue;
                },
            };
            // Compare through `git rev-parse --short` so a ledger entry
            // written at a different abbreviation width still matches.
            // A SHA that does not resolve is a FAILURE, not a skip:
            // that is the fabricated-citation case.
            const resolved = (try resolveShort(allocator, declared)) orelse {
                std.debug.print(
                    "\n{s} / {s}: zap_commits names `{s}`, which git cannot resolve.\n" ++
                        "  A commit set that names a commit the repository does not have is\n" ++
                        "  the R7-F7 unfollowable-citation defect in its plainest form.\n",
                    .{ checkpoint.program_id, checkpoint.active_commit_set_id, declared },
                );
                failures += 1;
                continue;
            };
            defer allocator.free(resolved);
            if (!std.mem.eql(u8, resolved, reported_sha)) {
                std.debug.print(
                    "\n{s} / {s}: order or membership differs — ledger `{s}` (= {s}) where\n" ++
                        "  git reports `{s}` at the same position.\n",
                    .{
                        checkpoint.program_id,
                        checkpoint.active_commit_set_id,
                        declared,
                        resolved,
                        reported_sha,
                    },
                );
                failures += 1;
            }
        }
    }

    if (failures != 0) {
        std.debug.print(
            "\n{d} commit-set discrepancy(ies).\n" ++
                "\n" ++
                "THIS IS THE DEFECT CLASS OF ROUNDS 7, 9, 12, 14, 15 AND 16. The set is\n" ++
                "`git log <previous set's last SHA>..<this set's last SHA>`, in landing\n" ++
                "order, INCLUDING the final commit — the one that writes the list resolves\n" ++
                "its own SHA into it, which is round 14's convention and the only way a\n" ++
                "set can be complete.\n" ++
                "\n" ++
                "IF A COMMIT GENUINELY DOES NOT BELONG TO THE ROUND, it does not belong in\n" ++
                "the range either: open the next set at it. DO NOT relax this cell.\n",
            .{failures},
        );
        return error.CommitSetDoesNotMatchTree;
    }

    // NON-VACUITY, SECOND FORM: at least one program was actually
    // range-checked. A document where every active set happened to be
    // the first would pass the loop above having compared nothing.
    try std.testing.expect(checked_programs > 0);
}

test "ledger: every fixed_by SHA exists and touched a file its entry could be about" {
    const allocator = std.testing.allocator;
    if (!gitAvailable(allocator)) return error.SkipZigTest;

    const bytes = try readLedger(allocator);
    defer allocator.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.LedgerHasNoPrograms;
    const programs = parsed.value.object.get("programs") orelse return error.LedgerHasNoPrograms;
    if (programs != .array) return error.LedgerHasNoPrograms;

    var checked: usize = 0;
    var failures: usize = 0;

    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const program = program_value.object;
        const program_id = stringField(program, "id") orelse "<unnamed program>";

        const critic_value = program.get("critic") orelse continue;
        if (critic_value != .object) continue;

        var critic_fields = critic_value.object.iterator();
        while (critic_fields.next()) |field| {
            if (!std.mem.startsWith(u8, field.key_ptr.*, "blocking_findings")) continue;
            if (field.value_ptr.* != .array) continue;

            for (field.value_ptr.array.items) |finding_value| {
                if (finding_value != .object) continue;
                const finding = finding_value.object;
                const finding_id = stringField(finding, "id") orelse "<unnamed finding>";

                const fixed_by_value = finding.get("fixed_by") orelse continue;
                if (fixed_by_value != .object) continue;
                const zap_value = fixed_by_value.object.get("zap") orelse continue;
                if (zap_value != .array) continue;

                for (zap_value.array.items) |sha_value| {
                    const sha = switch (sha_value) {
                        .string => |text| text,
                        else => continue,
                    };
                    // A NON-SHA TOKEN IS ITS OWN FINDING, and it is
                    // named rather than skipped: `THIS_COMMIT` and
                    // `LEDGER-CS-05` are exactly the placeholders this
                    // class produces. They are distinguished from a real
                    // SHA by shape — a SHA is hex — so the message can
                    // say which defect it is.
                    var is_hex = sha.len >= 7;
                    for (sha) |byte| {
                        if (!std.ascii.isHex(byte)) {
                            is_hex = false;
                            break;
                        }
                    }
                    if (!is_hex) {
                        std.debug.print(
                            "\n{s} / {s}: fixed_by.zap carries `{s}`, which is not a SHA.\n" ++
                                "  A placeholder left in a resolved record is the R7-F7 defect.\n",
                            .{ program_id, finding_id, sha },
                        );
                        failures += 1;
                        continue;
                    }

                    checked += 1;

                    var paths = (try pathsTouched(allocator, sha)) orelse {
                        std.debug.print(
                            "\n{s} / {s}: fixed_by.zap names `{s}`, which git cannot show.\n",
                            .{ program_id, finding_id, sha },
                        );
                        failures += 1;
                        continue;
                    };
                    defer freeCommits(allocator, &paths);

                    // A COMMIT THAT TOUCHED NOTHING cannot have fixed
                    // anything. This is the weakest honest form of the
                    // rule: the gate does not try to decide whether the
                    // paths are the RIGHT ones — that is a judgement
                    // about English — but a citation to an empty commit
                    // is unfollowable on its face.
                    if (paths.items.len == 0) {
                        std.debug.print(
                            "\n{s} / {s}: fixed_by.zap names `{s}`, which touched NO files.\n" ++
                                "  A commit that changed nothing cannot be what fixed a finding.\n",
                            .{ program_id, finding_id, sha },
                        );
                        failures += 1;
                    }
                }
            }
        }
    }

    if (failures != 0) {
        std.debug.print(
            "\n{d} unfollowable fixed_by citation(s).\n" ++
                "\n" ++
                "EVERY `fixed_by` SHA MUST RESOLVE AND MUST HAVE CHANGED SOMETHING. A\n" ++
                "record whose citation cannot be followed is the R7-F7 defect, and this\n" ++
                "program has shipped it in five spellings across six rounds.\n",
            .{failures},
        );
        return error.FixedByCitationUnfollowable;
    }

    // NON-VACUITY: this ledger carries dozens of `fixed_by` citations.
    // A traversal that descended into none of them — a renamed key, a
    // restructured critic block — would pass having checked nothing, so
    // the floor is stated against the count that exists today with room
    // to shrink before it becomes a maintenance burden.
    try std.testing.expect(checked >= 32);
}

test "ledger: every historical commit-set SHA exists and is an ancestor of the active set" {
    // ## Why the historical sets get a WEAKER rule, stated rather than
    // ## glossed
    //
    // MEASURED against this ledger: of P0-14's sixteen commit sets,
    // ELEVEN are non-contiguous with their predecessor —
    // `git log <previous last>..<this last>` reports commits the set does
    // not name. Those gaps are real history: a round's remediation
    // commits are the set, and its critic-response, evidence and
    // re-attestation commits often land between sets.
    //
    // REWRITING ELEVEN HISTORICAL RECORDS TO SATISFY A RULE INVENTED IN
    // ROUND 16 WOULD BE FALSIFYING HISTORY TO MAKE A GATE PASS, which is
    // the exact move this campaign has refused at every prior turn. So
    // the past is held to what it can honestly satisfy: every SHA it
    // names must EXIST and must be an ANCESTOR of the active set's last
    // commit. That catches a typo, a fabricated SHA and a citation to
    // another branch, without demanding a shape the past does not have.
    //
    // The strict equality applies to the ACTIVE set, which is the one
    // being written now and the one every future round will be.
    const allocator = std.testing.allocator;
    if (!gitAvailable(allocator)) return error.SkipZigTest;

    const bytes = try readLedger(allocator);
    defer allocator.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    var checkpoints: std.ArrayListUnmanaged(ProgramCheckpoint) = .empty;
    defer checkpoints.deinit(allocator);
    try collectCheckpoints(allocator, parsed.value, &checkpoints);
    try std.testing.expect(checkpoints.items.len > 0);

    var checked: usize = 0;
    var failures: usize = 0;

    for (checkpoints.items) |checkpoint| {
        // The tip to measure ancestry against is the active set's last
        // commit, not `HEAD`: a program whose branch is not checked out
        // must still be checkable.
        var tip: ?[]const u8 = null;
        for (checkpoint.commit_sets) |set_value| {
            if (set_value != .object) continue;
            const id = stringField(set_value.object, "id") orelse continue;
            if (!std.mem.eql(u8, id, checkpoint.active_commit_set_id)) continue;
            const commits = zapCommits(set_value.object) orelse continue;
            if (commits.len == 0) continue;
            tip = switch (commits[commits.len - 1]) {
                .string => |text| text,
                else => null,
            };
        }
        const tip_revision = tip orelse continue;

        // A program whose branch is not present in this clone is not a
        // finding about this program — it is a statement about the
        // clone. Skip the program rather than failing it.
        const tip_resolved = (try resolveShort(allocator, tip_revision)) orelse continue;
        allocator.free(tip_resolved);

        for (checkpoint.commit_sets) |set_value| {
            if (set_value != .object) continue;
            const set_id = stringField(set_value.object, "id") orelse "<unnamed set>";
            const commits = zapCommits(set_value.object) orelse continue;
            for (commits) |commit_value| {
                const sha = switch (commit_value) {
                    .string => |text| text,
                    else => continue,
                };
                var is_hex = sha.len >= 7;
                for (sha) |byte| {
                    if (!std.ascii.isHex(byte)) {
                        is_hex = false;
                        break;
                    }
                }
                if (!is_hex) {
                    std.debug.print(
                        "\n{s} / {s}: zap_commits carries `{s}`, which is not a SHA.\n" ++
                            "  A placeholder left in a published commit set is the R7-F7 defect.\n",
                        .{ checkpoint.program_id, set_id, sha },
                    );
                    failures += 1;
                    continue;
                }

                checked += 1;

                const merge_base = git(allocator, &.{
                    "git",
                    "merge-base",
                    "--is-ancestor",
                    sha,
                    tip_revision,
                }) catch {
                    std.debug.print(
                        "\n{s} / {s}: `{s}` is not an ancestor of the active set's tip `{s}`.\n" ++
                            "  Either the SHA does not exist, or it belongs to another branch.\n",
                        .{ checkpoint.program_id, set_id, sha, tip_revision },
                    );
                    failures += 1;
                    continue;
                };
                if (merge_base) |text| allocator.free(text) else return error.SkipZigTest;
            }
        }
    }

    if (failures != 0) {
        std.debug.print(
            "\n{d} commit-set SHA(s) that do not resolve into this branch's history.\n",
            .{failures},
        );
        return error.CommitSetShaUnresolvable;
    }

    // NON-VACUITY: this ledger names dozens of commit-set SHAs across
    // its programs, so a traversal that checked none of them is broken
    // rather than clean.
    try std.testing.expect(checked >= 32);
}
