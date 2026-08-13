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
//!   ROUND 17 FOUND THE GATE ITSELF ADMITTING THE SEVENTH RECURRENCE.
//!   The round-16 rule derived BOTH ends of its git range from the
//!   ledger — `previous_last..active_last` — so the range end was the
//!   claim under test. Every PREFIX of the true set is self-consistent
//!   under that rule: drop the last two commits and the range shrinks to
//!   match, and the cell reports a clean pass. It did exactly that.
//!   `P0-14-CS-17` shipped FOUR commits while
//!   `git log --format=%h 2d861cc..HEAD` reported SIX — `5cd35b6` and
//!   `06aa21b` were missing — AND THE ROUND-16 GATE CERTIFIED IT GREEN.
//!   The mechanism failed on its first live test, which is the strongest
//!   possible argument that a rule must be anchored to something outside
//!   the document it judges.
//!
//! Seven rounds is not a run of bad luck. It is a defect the process
//! reproduces, and the only durable answer is to MECHANISE THE CLASS
//! rather than fix the instance an eighth time. That is what this file
//! does, and it runs in `zig build test` alongside the other standing
//! gates rather than living in a review checklist.
//!
//! ## The two rules
//!
//! ### 1. The ACTIVE commit set is what git reports, ANCHORED TO THE TREE
//!
//! For each program that declares a `branch_checkpoint.commit_sets`
//! array and an `active_commit_set_id`, the gate computes
//! `git log <previous set's last SHA>..<END>` and compares it to the
//! active set's `zap_commits`, in landing order.
//!
//! THE END IS NOT TAKEN FROM THE LEDGER. That is the round-17 fix and
//! the whole point of the rule: the end is the BRANCH TIP the program's
//! `branch_checkpoint.zap_branch` names — `HEAD` when that branch is the
//! one checked out. A range whose both ends come from the claim can only
//! ever confirm the claim, because shortening the set shortens the range
//! with it. Anchoring the end to the tree means a TAIL OMISSION — the
//! exact shape rounds 15, 16 and 17 shipped — moves the two sides apart
//! instead of moving them together.
//!
//! THE ONE COMMIT A SET CANNOT NAME IS THE COMMIT THAT WRITES IT, and
//! the rule is shaped around that rather than pretending otherwise. A
//! set may omit AT MOST ONE commit, and only the tip: the reconciliation
//! commit being authored right now, whose SHA does not exist while the
//! array is being typed. Any other omission — a commit before the tip, a
//! second commit at the tip, a commit in the wrong order — fails. That
//! is the weakest rule that is SATISFIABLE (a stricter one would demand
//! a document name its own future SHA) and it is strong enough to have
//! caught the live CS-17 defect, which omitted TWO.
//!
//! ROUND 18 BOUND THAT ALLOWANCE TO THE COMMIT'S PATHS. A count-only
//! allowance admits ANY commit at the tip, and the round-18 critic
//! demonstrated it with one commit that both appended a SHA to a commit
//! set AND edited `src/aarch64_cfg.zig` — reported OK. The unnamed tip
//! commit must now touch only `docs/security-remediation/`, which is
//! exactly the commit the allowance was invented for. Landing that rule
//! immediately found a REAL instance: `d91c000`, a
//! `src/aarch64_cfg.zig` fix, sitting unnamed in P0-03's active set
//! since the program was signed off.
//!
//! AND THE STRICTNESS TIER IS NO LONGER READ FROM THE DOCUMENT. Round 17
//! selected it with `criticIsApproved`, a field of the record under
//! test; it is now the branch that is CHECKED OUT, which is a fact about
//! the repository. See the cell.
//!
//! ONLY THE ACTIVE SET IS CHECKED THIS WAY, and the reason is measured
//! rather than assumed: of P0-14's seventeen sets, most are
//! historically non-contiguous with their predecessor. Those gaps are
//! real — a round's remediation commits are the set, and the round's own
//! critic-response and re-attestation commits often land between sets —
//! and rewriting historical records to satisfy a rule invented later
//! would be falsifying history to make a gate pass. The historical sets
//! are instead checked for the weaker property that every SHA they name
//! EXISTS and is an ancestor of the branch tip, which catches a typo or
//! a fabricated SHA without demanding a shape the past does not have.
//!
//! ### 2. Every `fixed_by` SHA touched a file the finding could be about
//!
//! A `fixed_by` naming a commit that never touched the file the finding
//! is about is a citation that cannot be followed — the R7-F7 defect in
//! its most general form. For every `fixed_by.zap` SHA in every
//! `blocking_findings*` array, the gate requires that
//! `git show --name-only <sha>` names at least one path, AND that at
//! least one of those paths is a path THE PROGRAM'S OWN RECORD NAMES.
//!
//! ROUND 17 IMPLEMENTED THE SECOND HALF OF THAT SENTENCE, which round
//! 16 promised in this header and never wrote: the only assertion was
//! `paths.items.len == 0`, so a citation to any commit that touched
//! anything at all passed. The scope set is now built from the program's
//! own JSON subtree — every path-shaped token anywhere in it, which
//! includes `scope.zap_paths` but also the paths its findings, evidence
//! rows and prose cite — because a finding about `tools/` gates is
//! legitimately fixed by a commit to a `tools/` file that the narrow
//! `scope.zap_paths` array never listed.
//!
//! ROUND 18 REMOVED THE FIGURE THAT WENT WITH THIS RULE rather than
//! updating it. "96 of 96 citations satisfy it" was published here, at
//! the cell, at `ProgramPathSet` and twice in the ledger; three commits
//! later, in the same round, the true figure was 107 of 107 over 52
//! distinct commits, and all five sentences were still saying 96. A
//! figure about a document, written inside that document, is stale on
//! the next edit — which is the drift class the SIBLING gate exists for,
//! reproduced by hand in the gate that judges records.
//!
//! SO THE CELL COMPUTES ITS OWN DENOMINATOR AND ASSERTS AGAINST IT: the
//! number of citations the document declares is counted on this run, the
//! number checked is asserted equal to it, the number that reached the
//! scope comparison is asserted equal to that, and the number of
//! (program, cited commit) pairs the rule REFUSES is asserted non-zero —
//! so "the rule is load-bearing rather than vacuous" is a measurement
//! this run made rather than a sentence a reader has to trust.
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
//!
//! ## The cost discipline this gate is held to
//!
//! ROUND 17 ALSO FOUND THIS GATE COSTING MORE THAN THE ROUND'S OTHER
//! FIX SAVED. It issued 250 git subprocesses per run — one `git show`
//! per citation, one `git merge-base` per historical SHA, one
//! `git rev-parse` per comparison — for ~1.9 s wall, against the ~1.5 s
//! the doc-drift refactor saved. The round's NET effect on suite cost
//! was an INCREASE, undisclosed.
//!
//! Every git question is now asked ONCE, and most are not asked of git
//! at all. Per rule cell: `git log --all --format=%H %P` fetches the
//! whole commit graph, `git show-ref --heads` every branch tip,
//! `git rev-parse --abbrev-ref HEAD` the checked-out branch, and ONE
//! `git show --name-only` every cited commit's paths. Abbreviation
//! expansion, ancestry and range walking are then computed in this
//! process from that graph — which is what makes the count a CONSTANT
//! FOUR rather than a function of how many records the ledger holds.
//!
//! `max_git_invocations_per_rule_cell` bounds it and a cell asserts it,
//! which is the deterministic analogue of the doc-drift gate's
//! construction count — a quantity that is a property of THIS TREE
//! rather than of the machine the suite runs on.
//!
//! ROUND 18 RESTORED THE BOUND'S SEMANTICS TO ITS NAME. Round 17 raised
//! the multiplier from four rule cells to five so the git-absence cell
//! would fit under the ceiling — but that cell is not a rule cell, and
//! the constant's doc and the ledger's standing-bound row both went on
//! describing rule cells. The ceiling is now assembled from two
//! separately-argued allowances: four per RULE cell times four rule
//! cells, plus the git-absence cell's own enumerated five — measured,
//! not reasoned; this header and the cost cell's comment said six until
//! round 19 (R19-P1), two doc sites the round-18 correction missed. The
//! exact own-pass equality — the assertion that actually moves if the
//! batching is reverted — is untouched.

const std = @import("std");

const ledger_relative_path = "docs/security-remediation/ledger.json";

/// THE CAMPAIGN'S DOCUMENT SET — the ledger, the evidence transcripts,
/// the roadmap and the README, all under one directory.
///
/// Rule 1's one allowed omission is bound to this prefix: the commit a
/// set cannot name is the reconciliation commit, and a reconciliation
/// commit edits records and nothing else. Anything else at the tip is a
/// change a reader of the record would never see.
const campaign_document_prefix = "docs/security-remediation/";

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

/// HOW MANY TIMES THIS RUN HAS SPAWNED GIT.
///
/// The counter exists because the round-16 shape of this gate spawned
/// git 250 times — one process per citation, per historical SHA and per
/// comparison — and nothing in the tree said so. It is the deterministic
/// analogue of the doc-drift gate's `corpus_constructions`: a property of
/// this tree and this ledger rather than of the machine, so it can be
/// ASSERTED where a wall-clock bound could only be observed.
var git_invocations: usize = 0;

/// Run a git command in the build root and return stdout, or null when
/// git itself could not run.
///
/// A NON-ZERO EXIT IS NOT NULL. `git log` failing because a SHA does not
/// exist is an ANSWER — the answer this gate is looking for — and
/// collapsing it into "git unavailable" would turn a fabricated SHA into
/// a skip. Only a failure to SPAWN returns null.
///
/// ## R18-F1: WHY THE ENVIRONMENT IS A PARAMETER
///
/// Round 17 closed R17-F9 — the gate ERRORING where its header promised
/// to SKIP — with a cell that built an `Environ.Map` carrying a
/// non-existent `GIT_DIR` and then HANDED IT TO NOTHING. This function
/// took no environment, so the cell's three loader calls ran in the REAL
/// repository and asserted the opposite of what the cell's own comment
/// promised. MEASURED BY THE ROUND-18 CRITIC: reverting all three
/// `catch return null` edits left that cell reporting OK.
///
/// A cell that cannot put the code under test into the state it
/// describes is decoration, and the fix is not a better comment: the
/// environment a git command runs in is now an ARGUMENT, so a cell can
/// name the environment its claim is about. `null` means "inherit this
/// process's environment", which is what every rule cell wants.
fn git(
    allocator: std.mem.Allocator,
    environ: ?*const std.process.Environ.Map,
    argv: []const []const u8,
) !?[]u8 {
    git_invocations += 1;
    const result = std.process.run(allocator, std.testing.io, .{
        .argv = argv,
        .environ_map = environ,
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

/// THE WHOLE COMMIT GRAPH, fetched ONCE, so that every "does this SHA
/// exist", "what is its full name" and "is it an ancestor of that"
/// question is answered in this process rather than by a subprocess.
///
/// Round 16's shape asked git those questions one at a time: 96
/// `git show`, 112 `git merge-base --is-ancestor`, 31 `git rev-parse`.
/// The answers all live in `git log --all --format=%H %P`, which is one
/// invocation over 1747 commits and returns in ~16 ms — the cost is in
/// the process spawns, not in the graph.
const CommitGraph = struct {
    arena: std.heap.ArenaAllocator,
    /// Full object name -> its parents' full object names.
    parents: std.StringHashMapUnmanaged([]const []const u8),
    /// Every full object name, so an abbreviation can be expanded.
    order: std.ArrayListUnmanaged([]const u8),

    fn deinit(self: *CommitGraph) void {
        self.arena.deinit();
    }

    /// The full object name a ledger abbreviation denotes, or null when
    /// no commit in the repository has that prefix.
    ///
    /// AN AMBIGUOUS PREFIX RESOLVES TO NULL rather than to an arbitrary
    /// match: two commits sharing a prefix means the record does not
    /// identify one commit, which is a citation defect of its own.
    fn resolve(self: *const CommitGraph, abbreviation: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        for (self.order.items) |full| {
            if (!std.mem.startsWith(u8, full, abbreviation)) continue;
            if (found != null) return null;
            found = full;
        }
        return found;
    }

    /// True when `ancestor` is reachable from `descendant` — the same
    /// question `git merge-base --is-ancestor` answers, computed here.
    fn isAncestor(
        self: *const CommitGraph,
        allocator: std.mem.Allocator,
        ancestor: []const u8,
        descendant: []const u8,
    ) !bool {
        if (std.mem.eql(u8, ancestor, descendant)) return true;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(allocator);
        var frontier: std.ArrayListUnmanaged([]const u8) = .empty;
        defer frontier.deinit(allocator);
        try frontier.append(allocator, descendant);
        while (frontier.pop()) |current| {
            if (std.mem.eql(u8, current, ancestor)) return true;
            if (seen.contains(current)) continue;
            try seen.put(allocator, current, {});
            const parents = self.parents.get(current) orelse continue;
            for (parents) |parent| try frontier.append(allocator, parent);
        }
        return false;
    }
};

fn loadCommitGraph(
    allocator: std.mem.Allocator,
    environ: ?*const std.process.Environ.Map,
) !?CommitGraph {
    // OUTSIDE A REPOSITORY GIT SPAWNS FINE AND EXITS NON-ZERO, which
    // `git` reports as `error.GitCommandFailed`. That mapping is right
    // for a fabricated SHA and WRONG for an environment probe: this call
    // is asking "is there a repository here at all", and "no" is an
    // answer that means SKIP, not FAIL.
    //
    // ROUND 17 SHIPPED THIS BACKWARDS FOR ONE COMMIT AND CAUGHT IT BY
    // RUNNING THE GATE OUTSIDE THE REPOSITORY: a `git archive`
    // extraction reported '0 passed; 0 skipped; 4 failed', every failure
    // an unhandled GitCommandFailed, while the header two hundred lines
    // above promised "when git is unavailable ... the gate SKIPS rather
    // than passing". A header promising behaviour the body does not have
    // is the R17-F2 defect, in the same file, in the same round.
    const output = (git(allocator, environ, &.{ "git", "log", "--all", "--format=%H %P" }) catch
        return null) orelse return null;
    defer allocator.free(output);

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();

    var parents: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    var order: std.ArrayListUnmanaged([]const u8) = .empty;

    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var fields = std.mem.tokenizeScalar(u8, trimmed, ' ');
        const self_name = try scratch.dupe(u8, fields.next() orelse continue);
        var parent_list: std.ArrayListUnmanaged([]const u8) = .empty;
        while (fields.next()) |parent| {
            try parent_list.append(scratch, try scratch.dupe(u8, parent));
        }
        try parents.put(scratch, self_name, parent_list.items);
        try order.append(scratch, self_name);
    }

    return .{ .arena = arena, .parents = parents, .order = order };
}

/// The paths every cited commit touched, fetched by ONE `git show` over
/// all of them rather than one per citation.
///
/// The `@<full sha>` format line separates the records: `git show`
/// concatenates its revisions in the order given, so the marker is what
/// makes the concatenation parseable back into per-commit path lists.
const TouchedPaths = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged([]const []const u8),

    fn deinit(self: *TouchedPaths) void {
        self.arena.deinit();
    }

    fn get(self: *const TouchedPaths, full_sha: []const u8) ?[]const []const u8 {
        return self.map.get(full_sha);
    }
};

fn loadTouchedPaths(
    allocator: std.mem.Allocator,
    environ: ?*const std.process.Environ.Map,
    full_shas: []const []const u8,
) !?TouchedPaths {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();

    var map: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    if (full_shas.len == 0) return .{ .arena = arena, .map = map };

    // THE ARGUMENT VECTOR IS NOT ARENA-ALLOCATED, because the arena is
    // the RESULT and this list is scaffolding: on the skip path below
    // the arena is released and returning it half-built would be a leak.
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ "git", "show", "--name-only", "--format=@%H" });
    for (full_shas) |sha| try argv.append(allocator, sha);

    // EVERY SHA HERE HAS ALREADY RESOLVED against the commit graph, so a
    // non-zero exit is a real failure rather than the fabricated-SHA
    // answer — that answer was given by `CommitGraph.resolve` before this
    // ran, which is why the batch can be a single invocation at all.
    //
    // ## R18-F1: THE ONE FAILURE THAT IS STILL AN ENVIRONMENT ANSWER
    //
    // "There is no repository here" also makes this exit non-zero, and
    // that is the SKIP case the header promises rather than a failure.
    // The two are distinguished by ASKING, in the same environment,
    // rather than by pattern-matching git's stderr: a probe that costs
    // one process ONLY on the failure path, so the success path is still
    // the single batched invocation the cost bound is about.
    //
    // The sibling loaders take the blunter `catch return null` because
    // the questions they ask — the whole graph, every branch tip, the
    // checked-out branch — have no in-repository failure mode to
    // preserve. This one does, and collapsing it would weaken the rule
    // the batch exists to serve.
    const output = (git(allocator, environ, argv.items) catch |batch_error| {
        if (!gitAvailable(allocator, environ)) {
            arena.deinit();
            return null;
        }
        return batch_error;
    }) orelse {
        arena.deinit();
        return null;
    };
    defer allocator.free(output);

    var current: ?[]const u8 = null;
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '@') {
            if (current) |sha| try map.put(scratch, sha, paths.items);
            current = try scratch.dupe(u8, trimmed[1..]);
            paths = .empty;
            continue;
        }
        try paths.append(scratch, try scratch.dupe(u8, trimmed));
    }
    if (current) |sha| try map.put(scratch, sha, paths.items);

    return .{ .arena = arena, .map = map };
}

/// The branch tips this repository has, fetched by ONE `git show-ref`.
///
/// THE TIP IS THE ANCHOR OUTSIDE THE CLAIM. Rule 1 needs an end for its
/// range that the ledger does not supply, and the branch a program names
/// is that end.
const BranchTips = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged([]const u8),
    checked_out: []const u8,

    fn deinit(self: *BranchTips) void {
        self.arena.deinit();
    }

    fn get(self: *const BranchTips, branch: []const u8) ?[]const u8 {
        return self.map.get(branch);
    }
};

fn loadBranchTips(
    allocator: std.mem.Allocator,
    environ: ?*const std.process.Environ.Map,
) !?BranchTips {
    // Both calls are ENVIRONMENT PROBES, so a non-zero exit means "not a
    // repository" and is a SKIP rather than a failure. See
    // `loadCommitGraph` for the defect this shape was corrected from.
    const refs = (git(allocator, environ, &.{ "git", "show-ref", "--heads" }) catch
        return null) orelse return null;
    defer allocator.free(refs);
    const current = (git(allocator, environ, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" }) catch
        return null) orelse return null;
    defer allocator.free(current);

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const scratch = arena.allocator();

    var map: std.StringHashMapUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, refs, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        var fields = std.mem.tokenizeScalar(u8, trimmed, ' ');
        const sha = fields.next() orelse continue;
        const ref = fields.next() orelse continue;
        const prefix = "refs/heads/";
        if (!std.mem.startsWith(u8, ref, prefix)) continue;
        try map.put(
            scratch,
            try scratch.dupe(u8, ref[prefix.len..]),
            try scratch.dupe(u8, sha),
        );
    }

    return .{
        .arena = arena,
        .map = map,
        .checked_out = try scratch.dupe(u8, std.mem.trim(u8, current, " \t\r\n")),
    };
}

/// True when this working directory is a git repository git can read, in
/// the environment given.
fn gitAvailable(
    allocator: std.mem.Allocator,
    environ: ?*const std.process.Environ.Map,
) bool {
    const output = git(allocator, environ, &.{ "git", "rev-parse", "--git-dir" }) catch return false;
    if (output) |text| {
        allocator.free(text);
        return true;
    }
    return false;
}

/// The commits between two full object names, oldest first, as full
/// object names — computed from the in-process graph rather than by
/// spawning `git log` per program.
///
/// The walk follows FIRST PARENTS. Measured against this repository,
/// every program's active range is a linear chain with no merges in it,
/// so first-parent order and `git log <a>..<b>` order are the same
/// sequence — verified for all seven programs that carry a checkable
/// range. Should a merge ever land inside a range, the first-parent walk
/// reports the mainline, which is the sequence a commit set records.
///
/// Returns null when the walk cannot reach `from` from `to`, which means
/// the previous set's last commit is not an ancestor of the branch tip —
/// a real finding, reported by the caller rather than silently skipped.
fn commitsBetween(
    allocator: std.mem.Allocator,
    graph: *const CommitGraph,
    from_full: []const u8,
    to_full: []const u8,
) !?std.ArrayListUnmanaged([]const u8) {
    var newest_first: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer newest_first.deinit(allocator);

    var cursor = to_full;
    while (!std.mem.eql(u8, cursor, from_full)) {
        try newest_first.append(allocator, cursor);
        const parents = graph.parents.get(cursor) orelse {
            newest_first.deinit(allocator);
            return null;
        };
        if (parents.len == 0) {
            newest_first.deinit(allocator);
            return null;
        }
        cursor = parents[0];
    }

    // The walk is newest-first; the ledger records landing order.
    std.mem.reverse([]const u8, newest_first.items);
    return newest_first;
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
    /// The whole program object, so a cell can read its critic state and
    /// its own path vocabulary without a second traversal.
    program: std.json.ObjectMap,
    commit_sets: []std.json.Value,
    active_commit_set_id: []const u8,
    /// THE ANCHOR OUTSIDE THE CLAIM — the branch whose tip ends rule 1's
    /// range. A program that does not name one is not checkable against
    /// the tree, which is a finding rather than a pass.
    zap_branch: []const u8,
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
            .program = program,
            .commit_sets = sets_value.array.items,
            .active_commit_set_id = active,
            .zap_branch = stringField(checkpoint, "zap_branch") orelse "",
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

/// True when the checkpoint's ACTIVE set is one rule 1's anchor CAN
/// bind: the active id names a set, the set is not the first, both it
/// and its predecessor carry a non-empty `zap_commits` array, and the
/// predecessor's last entry is a string. This is the pure-document half
/// of the cell's pre-anchor guards — everything but the branch-tip
/// lookup, which only the tree can answer. A program whose active set
/// is its FIRST is not anchorable: there is no predecessor to range
/// from, and that is a property of where the work stands, not a defect.
fn activeSetAnchorable(checkpoint: ProgramCheckpoint) bool {
    var active_index: ?usize = null;
    for (checkpoint.commit_sets, 0..) |set_value, index| {
        if (set_value != .object) continue;
        const id = stringField(set_value.object, "id") orelse continue;
        if (std.mem.eql(u8, id, checkpoint.active_commit_set_id)) active_index = index;
    }
    const index = active_index orelse return false;
    if (index == 0) return false;
    const previous_value = checkpoint.commit_sets[index - 1];
    const active_value = checkpoint.commit_sets[index];
    if (previous_value != .object or active_value != .object) return false;
    const previous_commits = zapCommits(previous_value.object) orelse return false;
    const active_commits = zapCommits(active_value.object) orelse return false;
    if (previous_commits.len == 0 or active_commits.len == 0) return false;
    return switch (previous_commits[previous_commits.len - 1]) {
        .string => true,
        else => false,
    };
}


/// Every path-shaped token the ledger's own record for one program
/// names, anywhere in that program's JSON subtree.
///
/// ## Why the whole subtree rather than `scope.zap_paths`
///
/// Rule 2 asks "could this commit be what fixed this finding". The
/// narrow `scope.zap_paths` array answers that badly, and the reason is
/// STRUCTURAL rather than a matter of counting: P0-14's `scope.zap_paths`
/// lists two source files, while a large fraction of its citations point
/// at `tools/` gates and measurement harnesses the program built for
/// itself — the doc-drift gate, the commit-set gate, the RSS harness.
/// Those citations are correct; the scope array is simply not the whole
/// record of what the program touches.
///
/// The program's own subtree IS that record. Every finding, evidence
/// row, performance result and prose paragraph that names a file names
/// it in a path-shaped token, so the union of those tokens is exactly
/// "the files this program's record talks about". A citation to a file
/// the program never mentions anywhere is the unfollowable citation the
/// rule is looking for.
///
/// THE MEASUREMENT THAT USED TO BE WRITTEN HERE IS NOW MADE BY THE CELL.
/// Round 17 wrote "all 96 citations satisfy it, and `611b9b3` is
/// rejected by 8 of the 18 programs" — both true when typed, the first
/// false three commits later (R18-F4). The cell now counts the
/// citations the document declares, asserts it checked every one, and
/// asserts that the (program, cited commit) cross product contains at
/// least one REFUSAL, which is the same claim without a number to age.
const ProgramPathSet = struct {
    arena: std.heap.ArenaAllocator,
    set: std.StringHashMapUnmanaged(void),

    fn deinit(self: *ProgramPathSet) void {
        self.arena.deinit();
    }

    fn contains(self: *const ProgramPathSet, path: []const u8) bool {
        return self.set.contains(path);
    }
};

/// True when `token` looks like a repository path: a known top-level
/// directory, a slash, and an extension.
///
/// The prefixes are the tree's real top-level source directories. They
/// are listed rather than inferred because a rule that accepted any
/// slash-containing token would admit `P0-14/CS-17` and version strings,
/// and a scope set that admits noise is a scope check that passes on
/// anything.
const path_prefixes = [_][]const u8{ "src/", "lib/", "tools/", "test/", "docs/", "build" };

fn looksLikePath(token: []const u8) bool {
    var matched = false;
    for (path_prefixes) |prefix| {
        if (std.mem.startsWith(u8, token, prefix)) {
            matched = true;
            break;
        }
    }
    if (!matched) return false;
    const last_dot = std.mem.lastIndexOfScalar(u8, token, '.') orelse return false;
    return last_dot + 1 < token.len;
}

/// Collect every path-shaped token in one JSON value, recursively,
/// including object KEYS as well as string values.
fn collectPathTokens(
    scratch: std.mem.Allocator,
    value: std.json.Value,
    out: *std.StringHashMapUnmanaged(void),
) !void {
    switch (value) {
        .string => |text| try collectPathTokensInText(scratch, text, out),
        .array => |array| for (array.items) |item| try collectPathTokens(scratch, item, out),
        .object => |object| {
            var fields = object.iterator();
            while (fields.next()) |field| {
                try collectPathTokensInText(scratch, field.key_ptr.*, out);
                try collectPathTokens(scratch, field.value_ptr.*, out);
            }
        },
        else => {},
    }
}

/// The path-shaped tokens inside one string, split on the characters
/// that cannot occur in a path so a path embedded in prose is found.
fn collectPathTokensInText(
    scratch: std.mem.Allocator,
    text: []const u8,
    out: *std.StringHashMapUnmanaged(void),
) !void {
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n(),;:`'\"[]{}<>|*=");
    while (tokens.next()) |raw| {
        // Trailing sentence punctuation is not part of the path.
        const token = std.mem.trimEnd(u8, raw, ".!?");
        if (!looksLikePath(token)) continue;
        if (out.contains(token)) continue;
        try out.put(scratch, try scratch.dupe(u8, token), {});
    }
}

fn buildProgramPathSet(
    allocator: std.mem.Allocator,
    program: std.json.Value,
) !ProgramPathSet {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var set: std.StringHashMapUnmanaged(void) = .empty;
    try collectPathTokens(arena.allocator(), program, &set);
    return .{ .arena = arena, .set = set };
}

/// The state of one program's critic loop, which decides how strictly
/// its active commit set is held.
///
/// AN APPROVED PROGRAM IS FINISHED and its branch has moved on: the
/// closure-evidence commit that lands after a program is signed off is
/// not part of the last remediation round, and back-filling it would be
/// rewriting a closed record. An IN-FLIGHT program is the one being
/// written now, and its set must account for the whole branch.
/// How many loop-state fields one program DECLARES — computed from the
/// document, without checking any of them.
///
/// ## R18-F6: why this exists rather than a literal floor
///
/// The loop-state cell used to end with `checked_fields >= 8`, a literal
/// counted on the machine it was written on. In a FRESH SINGLE-BRANCH
/// CLONE the cell reaches only the programs whose branch that clone has
/// — one of eighteen — and P0-14 alone declares five fields, so the gate
/// HARD-FAILED on a clone that was in no way defective. Reproduced by
/// the round-18 critic with `git clone --local -b <branch>`: 5 passed,
/// 1 failed.
///
/// THAT IS THE SAME CLASS R17-F9 CLOSED one round earlier — a property
/// of the CLONE reported as a defect in the RECORD — and the file
/// already says so twice, at the two `tips.get(...) orelse continue`
/// sites: "a program whose branch is not in this clone is not a finding
/// about the program, it is a statement about the clone".
///
/// So the floor is DERIVED: this function counts what the anchorable
/// programs declare, and the cell asserts it checked exactly that many.
/// The predicates below are deliberately a SECOND spelling of the ones
/// in the cell — the duplication is what makes the assertion two-sided,
/// exactly as the doc-drift gate's two-sided cell recomputes its corpus.
fn declaredLoopStateFieldCount(checkpoint: ProgramCheckpoint) usize {
    var count: usize = 0;
    if (checkpoint.program.get("restart")) |restart| if (restart == .object) {
        if (stringField(restart.object, "zap_head") != null) count += 1;
        if (stringField(restart.object, "branch") != null) count += 1;
        if (stringField(restart.object, "last_good_commit_set") != null) count += 1;
    };
    if (checkpoint.program.get("critic")) |critic| if (critic == .object) {
        if (!criticIsApproved(checkpoint.program) and
            stringField(critic.object, "commit_set_id") != null) count += 1;
        const iterations_value = critic.object.get("iterations");
        const current_value = critic.object.get("current_iteration");
        if (iterations_value != null and current_value != null and
            iterations_value.? == .array and current_value.? == .integer) count += 1;
    };
    return count;
}

fn criticIsApproved(program: std.json.ObjectMap) bool {
    const critic_value = program.get("critic") orelse return false;
    if (critic_value != .object) return false;
    const status = stringField(critic_value.object, "status") orelse return false;
    return std.mem.eql(u8, status, "approved");
}

test "ledger: the ACTIVE commit set is anchored to the BRANCH TIP, not to its own last SHA" {
    // ## R17-F1: the rule that could only ever confirm itself
    //
    // Round 16 computed `git log <previous set's last SHA>..<THIS set's
    // last SHA>`. BOTH ends came from the ledger, and the second one is
    // the claim under test — so dropping commits off the end of the
    // array shortened the range by exactly as much, and every PREFIX of
    // the true set passed. That is not a weak rule, it is a rule with no
    // content in the direction the defect actually travels.
    //
    // IT FAILED ON ITS FIRST LIVE TEST. `P0-14-CS-17` shipped four
    // commits at a HEAD where `git log 2d861cc..HEAD` reported six, and
    // the round-16 cell reported GREEN.
    //
    // ## What anchors the end now
    //
    // The end is the tip of the branch the program's own
    // `branch_checkpoint.zap_branch` names — `HEAD` when that branch is
    // checked out. The tip is a fact about the repository that the
    // document cannot move, so an omission at the end now widens the gap
    // instead of closing it.
    //
    // ## The one omission that is allowed, and why exactly one
    //
    // A commit set cannot name the SHA of the commit that writes it: the
    // SHA does not exist while the array is being typed. Demanding it
    // would make the rule UNSATISFIABLE, and an unsatisfiable rule gets
    // relaxed rather than obeyed — which is how round 16 arrived at a
    // rule with no content. So the in-flight set may omit AT MOST ONE
    // commit, and only at the tip.
    //
    // Everything else fails: two omissions (the live CS-17 defect), an
    // omission anywhere but the tip, a reordering, a SHA that does not
    // resolve.
    //
    // ## ROUND 18: THE ALLOWANCE IS BOUND TO THE COMMIT'S PATHS
    //
    // The round-17 allowance was a COUNT and nothing else, so it admitted
    // ANY single commit at the tip — including one that changes the
    // compiler. THE ROUND-18 CRITIC DEMONSTRATED IT: one commit that both
    // appended a SHA to P0-14-CS-18 and edited `src/aarch64_cfg.zig`, and
    // this cell reported OK. A reader of the ledger would have had no
    // record that the source moved.
    //
    // The allowance now also constrains WHAT the unnamed commit may be:
    // every path it touches must be inside this campaign's document set.
    // That is exactly the commit the allowance was invented for — the
    // reconciliation commit being authored right now, which by
    // construction edits the ledger and the evidence files and nothing
    // else. A source change at the tip is not unnameable; it is simply
    // not yet named, and the next commit names it.
    //
    // ## AND THE STRICTNESS TIER IS NO LONGER READ FROM THE CLAIM
    //
    // Round 17 selected the tier with `criticIsApproved` — a field of the
    // very document under test. Writing `"status": "approved"` into a
    // program's own record downgraded its rule to prefix-only, which is
    // the self-anchoring defect of round 16 in a second location.
    //
    // THE TIER IS NOW A FACT ABOUT THE REPOSITORY: the program whose
    // branch is the CHECKED-OUT one is the program being written now, and
    // it gets the strict rule. Every other program's branch is somewhere
    // nobody is standing, and its set is held to the PREFIX property. No
    // field of the ledger can move a program between tiers.
    const allocator = std.testing.allocator;

    var tips = (try loadBranchTips(allocator, null)) orelse return error.SkipZigTest;
    defer tips.deinit();
    var graph = (try loadCommitGraph(allocator, null)) orelse return error.SkipZigTest;
    defer graph.deinit();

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
    var anchored_to_head: usize = 0;
    var failures: usize = 0;

    // ## ONE `git show` FOR EVERY UNNAMED TAIL COMMIT, GATHERED FIRST
    //
    // The path rule needs to know what each unnamed commit touched, and
    // the cost discipline says git is asked once. So the ranges are
    // walked here first — entirely in-process, from the graph already
    // loaded — the unnamed tails are collected, and ONE batched
    // `git show` answers for all of them. This is the FOURTH and last
    // git question this cell asks.
    //
    // The pre-pass reports nothing: every condition it steps over is
    // reported by the main loop below, so a defect is printed once.
    var unnamed_tail: std.ArrayListUnmanaged([]const u8) = .empty;
    defer unnamed_tail.deinit(allocator);
    for (checkpoints.items) |checkpoint| {
        var index: ?usize = null;
        for (checkpoint.commit_sets, 0..) |set_value, position| {
            if (set_value != .object) continue;
            const id = stringField(set_value.object, "id") orelse continue;
            if (std.mem.eql(u8, id, checkpoint.active_commit_set_id)) index = position;
        }
        const active_index = index orelse continue;
        if (active_index == 0) continue;
        const previous_value = checkpoint.commit_sets[active_index - 1];
        const active_value = checkpoint.commit_sets[active_index];
        if (previous_value != .object or active_value != .object) continue;
        const previous_commits = zapCommits(previous_value.object) orelse continue;
        const active_commits = zapCommits(active_value.object) orelse continue;
        if (previous_commits.len == 0 or active_commits.len == 0) continue;
        const previous_last = switch (previous_commits[previous_commits.len - 1]) {
            .string => |text| text,
            else => continue,
        };
        const tip = tips.get(checkpoint.zap_branch) orelse continue;
        const previous_full = graph.resolve(previous_last) orelse continue;
        var reported = (try commitsBetween(allocator, &graph, previous_full, tip)) orelse continue;
        defer reported.deinit(allocator);
        if (active_commits.len >= reported.items.len) continue;
        // The SHAs belong to the graph's arena and outlive this list.
        for (reported.items[active_commits.len..]) |sha| {
            try unnamed_tail.append(allocator, sha);
        }
    }

    var tail_paths = (try loadTouchedPaths(allocator, null, unnamed_tail.items)) orelse
        return error.SkipZigTest;
    defer tail_paths.deinit();

    for (checkpoints.items) |checkpoint| {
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

        // ## THE ANCHOR
        //
        // A program whose branch is not in this clone is not a finding
        // ABOUT THE PROGRAM — it is a statement about the clone — so it
        // is skipped rather than failed, the same way the file skips
        // when git is absent entirely. What is NOT allowed is falling
        // back to the ledger's own last SHA, because that is precisely
        // the round-16 defect: the fallback would restore the rule that
        // confirms itself, on exactly the programs a reader cannot
        // check.
        const tip = tips.get(checkpoint.zap_branch) orelse continue;
        if (std.mem.eql(u8, checkpoint.zap_branch, tips.checked_out)) anchored_to_head += 1;

        const previous_full = graph.resolve(previous_last) orelse {
            std.debug.print(
                "\n{s} / {s}: the PREVIOUS set's last SHA `{s}` does not resolve.\n",
                .{ checkpoint.program_id, checkpoint.active_commit_set_id, previous_last },
            );
            failures += 1;
            continue;
        };

        var reported = (try commitsBetween(allocator, &graph, previous_full, tip)) orelse {
            std.debug.print(
                "\n{s} / {s}: `{s}` is not an ancestor of branch `{s}`.\n",
                .{
                    checkpoint.program_id,
                    checkpoint.active_commit_set_id,
                    previous_last,
                    checkpoint.zap_branch,
                },
            );
            failures += 1;
            continue;
        };
        defer reported.deinit(allocator);

        checked_programs += 1;

        // ## THE TWO TIERS, SELECTED BY THE TREE RATHER THAN BY THE CLAIM
        //
        // THE PROGRAM BEING WRITTEN NOW is the one whose branch is
        // CHECKED OUT, and that is a fact about the repository. Its set
        // must account for the whole range but for the unwritable tip
        // commit.
        //
        // EVERY OTHER PROGRAM'S branch is somewhere nobody is standing.
        // Measured on this ledger, those programs have between one and
        // four commits after their last set — the
        // `docs(security): ... verified — closure evidence` commit and
        // its checkpoint, which land after sign-off and are not part of
        // any remediation round. Demanding those be back-filled would be
        // rewriting closed records to satisfy a rule invented later,
        // which is the move this campaign has refused at every turn.
        // They are held to the PREFIX property instead: what they DO
        // name must be the true range, in order, from the start — which
        // still catches a reordering, a fabricated SHA and an omission
        // in the middle.
        //
        // ROUND 17 SELECTED THIS TIER WITH `criticIsApproved`, a field of
        // the document under test: writing `"status": "approved"` into a
        // program's own record downgraded its own rule. That is the
        // round-16 self-anchoring defect in a second location, and it is
        // why the selector is now `tips.checked_out`.
        const strict = std.mem.eql(u8, checkpoint.zap_branch, tips.checked_out);
        const allowed_omissions: usize = if (strict) 1 else reported.items.len;

        if (active_commits.len + allowed_omissions < reported.items.len or
            active_commits.len > reported.items.len)
        {
            std.debug.print(
                "\n{s} / {s}: THE COMMIT SET DOES NOT MATCH THE TREE.\n" ++
                    "  branch `{s}` reports {d} commit(s) after `{s}`;\n" ++
                    "  `zap_commits` declares {d}, and this program may omit at most {d}.\n",
                .{
                    checkpoint.program_id,
                    checkpoint.active_commit_set_id,
                    checkpoint.zap_branch,
                    reported.items.len,
                    previous_last,
                    active_commits.len,
                    allowed_omissions,
                },
            );
            for (reported.items) |sha| std.debug.print("    git:    {s}\n", .{sha[0..7]});
            for (active_commits) |value| switch (value) {
                .string => |text| std.debug.print("    ledger: {s}\n", .{text}),
                else => std.debug.print("    ledger: <non-string entry>\n", .{}),
            };
            if (strict and active_commits.len < reported.items.len) {
                std.debug.print(
                    "  THE MISSING COMMIT(S):\n",
                    .{},
                );
                for (reported.items[active_commits.len..]) |sha| {
                    std.debug.print("    {s}\n", .{sha[0..7]});
                }
            }
            failures += 1;
            continue;
        }

        // ## THE ALLOWANCE IS BOUND TO WHAT THE UNNAMED COMMIT TOUCHED
        //
        // See the cell header. An unnamed commit at the tip is admitted
        // because a set cannot name the commit that writes it — and that
        // argument only covers a commit whose whole content IS the
        // reconciliation. A commit that also moves the compiler is a
        // source change no reader of this record would ever see.
        for (reported.items[active_commits.len..]) |unnamed_sha| {
            const paths = tail_paths.get(unnamed_sha) orelse {
                std.debug.print(
                    "\n{s} / {s}: the unnamed tail commit `{s}` could not be shown.\n",
                    .{ checkpoint.program_id, checkpoint.active_commit_set_id, unnamed_sha[0..7] },
                );
                failures += 1;
                continue;
            };
            var outside: ?[]const u8 = null;
            for (paths) |path| {
                if (!std.mem.startsWith(u8, path, campaign_document_prefix)) {
                    outside = path;
                    break;
                }
            }
            if (outside) |path| {
                std.debug.print(
                    "\n{s} / {s}: the commit set leaves `{s}` unnamed, and that commit\n" ++
                        "  touches `{s}` — outside `{s}`.\n" ++
                        "  THE ONE ALLOWED OMISSION IS THE RECONCILIATION COMMIT ITSELF,\n" ++
                        "  whose SHA does not exist while the array is being typed. That\n" ++
                        "  argument does not extend to a commit that changes source: a\n" ++
                        "  source change at the tip is not unnameable, it is unnamed, and\n" ++
                        "  the next commit must name it.\n",
                    .{
                        checkpoint.program_id,
                        checkpoint.active_commit_set_id,
                        unnamed_sha[0..7],
                        path,
                        campaign_document_prefix,
                    },
                );
                failures += 1;
            }
        }

        // ## ORDER AND IDENTITY, position by position
        //
        // Comparison is by PREFIX against the full object name, so a
        // ledger entry written at any abbreviation width still matches,
        // and a SHA that does not resolve is a FAILURE rather than a
        // skip: that is the fabricated-citation case.
        for (active_commits, reported.items[0..active_commits.len]) |declared_value, reported_sha| {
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
            const resolved = graph.resolve(declared) orelse {
                std.debug.print(
                    "\n{s} / {s}: zap_commits names `{s}`, which git cannot resolve.\n" ++
                        "  A commit set that names a commit the repository does not have is\n" ++
                        "  the R7-F7 unfollowable-citation defect in its plainest form.\n",
                    .{ checkpoint.program_id, checkpoint.active_commit_set_id, declared },
                );
                failures += 1;
                continue;
            };
            if (!std.mem.eql(u8, resolved, reported_sha)) {
                std.debug.print(
                    "\n{s} / {s}: order or membership differs — ledger `{s}` where\n" ++
                        "  branch `{s}` reports `{s}` at the same position.\n",
                    .{
                        checkpoint.program_id,
                        checkpoint.active_commit_set_id,
                        declared,
                        checkpoint.zap_branch,
                        reported_sha[0..7],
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
                "THIS IS THE DEFECT CLASS OF ROUNDS 7, 9, 12, 14, 15, 16 AND 17. The set\n" ++
                "is the commits between the previous set's last SHA and THE BRANCH TIP, in\n" ++
                "landing order. THE END COMES FROM THE TREE, NOT FROM THE DOCUMENT: round\n" ++
                "16 took it from the set's own last entry, which made every prefix of the\n" ++
                "true set pass, and the seventh recurrence shipped GREEN through it.\n" ++
                "\n" ++
                "THE ONE ALLOWED OMISSION is the commit being authored right now, at the\n" ++
                "tip, because its SHA does not exist yet. Resolve it in the next commit.\n" ++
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

    // NON-VACUITY, THIRD FORM AND THE POINT OF THE ROUND: when a
    // range-checkable program's branch IS the checked-out one, the loop
    // above must have anchored to it — the strongest anchor there is,
    // and the one the live CS-17 defect escaped. A future edit that
    // made every program fall into the "branch not in this clone" skip
    // would pass the two counters above having checked nothing against
    // HEAD, and this assertion is what keeps that edit red.
    //
    // BUT THE ANCHOR CAN ONLY EXIST WHEN THE CHECKOUT NAMES A PROGRAM.
    // On `main` between waves — or on a detached HEAD — no program's
    // branch is the checked-out one, no program CAN anchor, and the
    // count being zero is a statement about the checkout rather than
    // about the record: the same class as git's absence, which the
    // header promises is a SKIP, and the same class as R17-F9 and
    // R18-F6, where an environment property was reported as a failure.
    // The first merge of any campaign work to main ran this cell there
    // for the first time, and it FAILED on exactly that confusion. The
    // range checks above still ran — every program whose branch is in
    // this clone was held to its tier, and a discrepancy still fails
    // BEFORE this point — so the skip costs the anchor and nothing
    // else.
    var checked_out_anchorable = false;
    for (checkpoints.items) |checkpoint| {
        if (!std.mem.eql(u8, checkpoint.zap_branch, tips.checked_out)) continue;
        if (activeSetAnchorable(checkpoint)) checked_out_anchorable = true;
    }
    if (!checked_out_anchorable) {
        std.debug.print(
            "\nthe checked-out branch `{s}` names no range-checkable program, so no\n" ++
                "  commit set can anchor to HEAD here. That is a property of the\n" ++
                "  checkout, not of the record: SKIPPING rather than reporting a\n" ++
                "  defect. The per-program range checks above still ran for every\n" ++
                "  branch present in this clone.\n",
            .{tips.checked_out},
        );
        return error.SkipZigTest;
    }
    try std.testing.expect(anchored_to_head > 0);
}

test "ledger: every fixed_by SHA exists, changed something, and touched a file its program names" {
    // ## R17-F2: the rule the header promised and the file did not have
    //
    // Round 16's header said this cell required "at least one of those
    // paths is a file the ledger's own program scope or this campaign's
    // document set covers". The only assertion in the body was
    // `paths.items.len == 0`. A citation to ANY commit that touched ANY
    // file passed — including a citation filed under the wrong program
    // entirely, which is the shape the promise was written to catch.
    //
    // The scope check is now implemented. See `ProgramPathSet` for what
    // "the program's own record names" means and for the measurement
    // showing the rule is neither vacuous nor false.
    const allocator = std.testing.allocator;

    var graph = (try loadCommitGraph(allocator, null)) orelse return error.SkipZigTest;
    defer graph.deinit();

    const bytes = try readLedger(allocator);
    defer allocator.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.LedgerHasNoPrograms;
    const programs = parsed.value.object.get("programs") orelse return error.LedgerHasNoPrograms;
    if (programs != .array) return error.LedgerHasNoPrograms;

    // ## ONE `git show` FOR EVERY CITATION
    //
    // The full set of cited SHAs is gathered first, resolved against the
    // in-process graph, and fetched in a single invocation. Round 16
    // spawned ONE PROCESS PER CITATION to answer one question per
    // DISTINCT commit; both counts are computed below rather than
    // written here, for the R18-F4 reason.
    var cited: std.ArrayListUnmanaged([]const u8) = .empty;
    defer cited.deinit(allocator);
    var already: std.StringHashMapUnmanaged(void) = .empty;
    defer already.deinit(allocator);

    // ## R18-F4: THE COUNT THE CELL CHECKS ITSELF AGAINST
    //
    // Round 17 published "96 of 96 citations satisfy it" in this file's
    // header, at this cell, at `ProgramPathSet` and twice in the ledger.
    // At the round-18 HEAD the true figure is 107 of 107 over 52 distinct
    // commits — the document grew and five prose sentences did not. A
    // figure about a document, written into that same document, goes
    // stale by the next edit; that is the drift class the SIBLING gate
    // exists for, reproduced here by hand.
    //
    // SO THE NUMBER IS NOT WRITTEN DOWN. This counter is the number of
    // citations the document DECLARES, computed on the way past, and the
    // cell asserts that the number it CHECKED equals it. A traversal that
    // silently skipped citations now fails instead of quietly shrinking
    // its own denominator, and no sentence anywhere has to be updated
    // when the ledger gains a finding.
    var declared_citations: usize = 0;

    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const critic_value = program_value.object.get("critic") orelse continue;
        if (critic_value != .object) continue;
        var critic_fields = critic_value.object.iterator();
        while (critic_fields.next()) |field| {
            if (!std.mem.startsWith(u8, field.key_ptr.*, "blocking_findings")) continue;
            if (field.value_ptr.* != .array) continue;
            for (field.value_ptr.array.items) |finding_value| {
                if (finding_value != .object) continue;
                const fixed_by_value = finding_value.object.get("fixed_by") orelse continue;
                if (fixed_by_value != .object) continue;
                const zap_value = fixed_by_value.object.get("zap") orelse continue;
                if (zap_value != .array) continue;
                for (zap_value.array.items) |sha_value| {
                    const sha = switch (sha_value) {
                        .string => |text| text,
                        else => continue,
                    };
                    declared_citations += 1;
                    const full = graph.resolve(sha) orelse continue;
                    if (already.contains(full)) continue;
                    try already.put(allocator, full, {});
                    try cited.append(allocator, full);
                }
            }
        }
    }

    var touched = (try loadTouchedPaths(allocator, null, cited.items)) orelse return error.SkipZigTest;
    defer touched.deinit();

    var checked: usize = 0;
    var scope_checked: usize = 0;
    var failures: usize = 0;

    // ## R18-F4, SECOND HALF: THE REJECTION IS ASSERTED, NOT ASSERTED-IN-PROSE
    //
    // "The rule is load-bearing because `611b9b3` is rejected by 8 of the
    // 18 programs" was a sentence. A sentence is exactly what goes stale,
    // and a reader cannot tell whether it was ever true. Every program's
    // path set is now tested against EVERY cited commit as the loop goes
    // past — 18 x 52 pairs at the round-18 HEAD, all of it in-process and
    // free — and the count of pairs the rule REFUSES is asserted to be
    // non-zero below. If `looksLikePath` were edited to accept anything,
    // or the path sets were to become universal, that count goes to zero
    // and the cell says so.
    var cross_pairs: usize = 0;
    var cross_rejections: usize = 0;

    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const program = program_value.object;
        const program_id = stringField(program, "id") orelse "<unnamed program>";

        const critic_value = program.get("critic") orelse continue;
        if (critic_value != .object) continue;

        var path_set = try buildProgramPathSet(allocator, program_value);
        defer path_set.deinit();

        // THE CROSS PRODUCT, walked here because the path set is built
        // here and nowhere else. Every cited commit is offered to every
        // program's vocabulary; the pairs that are refused are what make
        // the rule content rather than decoration.
        for (cited.items) |full| {
            const paths = touched.get(full) orelse continue;
            cross_pairs += 1;
            var accepted = false;
            for (paths) |path| {
                if (path_set.contains(path)) {
                    accepted = true;
                    break;
                }
            }
            if (!accepted) cross_rejections += 1;
        }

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

                    const full = graph.resolve(sha) orelse {
                        std.debug.print(
                            "\n{s} / {s}: fixed_by.zap names `{s}`, which git cannot resolve.\n",
                            .{ program_id, finding_id, sha },
                        );
                        failures += 1;
                        continue;
                    };

                    const paths = touched.get(full) orelse {
                        std.debug.print(
                            "\n{s} / {s}: fixed_by.zap names `{s}`, which git cannot show.\n",
                            .{ program_id, finding_id, sha },
                        );
                        failures += 1;
                        continue;
                    };

                    // A COMMIT THAT TOUCHED NOTHING cannot have fixed
                    // anything.
                    if (paths.len == 0) {
                        std.debug.print(
                            "\n{s} / {s}: fixed_by.zap names `{s}`, which touched NO files.\n" ++
                                "  A commit that changed nothing cannot be what fixed a finding.\n",
                            .{ program_id, finding_id, sha },
                        );
                        failures += 1;
                        continue;
                    }

                    // ## THE SCOPE CHECK ITSELF
                    scope_checked += 1;
                    var in_scope = false;
                    for (paths) |path| {
                        if (path_set.contains(path)) {
                            in_scope = true;
                            break;
                        }
                    }
                    if (!in_scope) {
                        std.debug.print(
                            "\n{s} / {s}: fixed_by.zap names `{s}`, which touched NO file this\n" ++
                                "  program's record names anywhere. The commit is real and the\n" ++
                                "  citation is still unfollowable: a reader cannot get from the\n" ++
                                "  finding to the change. It touched:\n",
                            .{ program_id, finding_id, sha },
                        );
                        for (paths) |path| std.debug.print("    {s}\n", .{path});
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
                "EVERY `fixed_by` SHA MUST RESOLVE, MUST HAVE CHANGED SOMETHING, AND MUST\n" ++
                "HAVE TOUCHED A FILE ITS OWN PROGRAM'S RECORD NAMES. A record whose\n" ++
                "citation cannot be followed is the R7-F7 defect, and this program has\n" ++
                "shipped it in five spellings across seven rounds.\n" ++
                "\n" ++
                "IF THE CITATION IS RIGHT AND THE SCOPE IS INCOMPLETE, the fix is to say\n" ++
                "in the program's record which file the change lives in — that sentence is\n" ++
                "what makes the citation followable for a reader too.\n",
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

    // ## R18-F4: EVERY CITATION THE DOCUMENT DECLARES WAS CHECKED
    //
    // Not "96 of 96", which was true when it was written and false three
    // commits later. The denominator is computed from the document on
    // this run, so the claim cannot go stale and no reader has to trust a
    // sentence. The two counts are produced by two separate traversals of
    // the same JSON, which is the point: a traversal that quietly stopped
    // descending would move one and not the other.
    try std.testing.expectEqual(declared_citations, checked);

    // NON-VACUITY, SECOND FORM, AND THE R17-F2 CLOSURE: the scope check
    // itself ran on EVERY citation, not merely on most of them. A future
    // edit that made `looksLikePath` reject everything would leave
    // `checked` untouched while silently answering nothing, so the count
    // of citations that reached the scope comparison is asserted equal.
    try std.testing.expectEqual(checked, scope_checked);

    // ## R18-F4: AND THE RULE STILL REFUSES SOMETHING
    //
    // The cross product was walked above. A rule that accepted every
    // (program, commit) pair would be indistinguishable from no rule at
    // all, and this is the assertion that tells the difference — computed
    // rather than recited.
    try std.testing.expect(cross_pairs > 0);
    try std.testing.expect(cross_rejections > 0);
}

test "ledger: every historical commit-set SHA exists and is an ancestor of the branch tip" {
    // ## Why the historical sets get a WEAKER rule, stated rather than
    // ## glossed
    //
    // MEASURED against this ledger: most of P0-14's seventeen commit
    // sets are non-contiguous with their predecessor —
    // `git log <previous last>..<this last>` reports commits the set does
    // not name. Those gaps are real history: a round's remediation
    // commits are the set, and its critic-response, evidence and
    // re-attestation commits often land between sets.
    //
    // REWRITING HISTORICAL RECORDS TO SATISFY A RULE INVENTED LATER
    // WOULD BE FALSIFYING HISTORY TO MAKE A GATE PASS, which is the
    // exact move this campaign has refused at every prior turn. So the
    // past is held to what it can honestly satisfy: every SHA it names
    // must EXIST and must be an ANCESTOR of the branch tip. That catches
    // a typo, a fabricated SHA and a citation to another branch, without
    // demanding a shape the past does not have.
    //
    // THE TIP IS THE BRANCH'S, NOT THE ACTIVE SET'S. Round 16 measured
    // ancestry against the active set's own last commit — the same
    // self-anchoring that made rule 1 vacuous — so a SHA that landed
    // after the set was written could not be checked at all.
    const allocator = std.testing.allocator;

    var tips = (try loadBranchTips(allocator, null)) orelse return error.SkipZigTest;
    defer tips.deinit();
    var graph = (try loadCommitGraph(allocator, null)) orelse return error.SkipZigTest;
    defer graph.deinit();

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
        // A program whose branch is not present in this clone is not a
        // finding about this program — it is a statement about the
        // clone. Skip the program rather than failing it.
        const tip = tips.get(checkpoint.zap_branch) orelse continue;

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

                const full = graph.resolve(sha) orelse {
                    std.debug.print(
                        "\n{s} / {s}: `{s}` does not resolve to a commit in this repository.\n",
                        .{ checkpoint.program_id, set_id, sha },
                    );
                    failures += 1;
                    continue;
                };
                if (!try graph.isAncestor(allocator, full, tip)) {
                    std.debug.print(
                        "\n{s} / {s}: `{s}` is not an ancestor of branch `{s}`.\n" ++
                            "  It belongs to another branch, or the branch record is wrong.\n",
                        .{ checkpoint.program_id, set_id, sha, checkpoint.zap_branch },
                    );
                    failures += 1;
                }
            }
        }
    }

    if (failures != 0) {
        std.debug.print(
            "\n{d} commit-set SHA(s) that do not resolve into their branch's history.\n",
            .{failures},
        );
        return error.CommitSetShaUnresolvable;
    }

    // NON-VACUITY: this ledger names dozens of commit-set SHAs across
    // its programs, so a traversal that checked none of them is broken
    // rather than clean.
    try std.testing.expect(checked >= 32);
}

test "ledger: the LOOP STATE fields agree with the active commit set" {
    // ## R17-F6: four fields that describe the round, describing a
    // ## different round
    //
    // At the round-16 HEAD, `restart.zap_head` read `5ebe8a4` while HEAD
    // was `06aa21b`, `restart.last_good_commit_set` read `P0-14-CS-16`
    // while the active set was CS-17, and `critic.verdict` still named
    // round 15. Rules 1 and 2 check the COMMIT LISTS; nothing checked the
    // fields a restarting agent actually reads to find out where it is.
    //
    // THIS IS THE SAME DEFECT CLASS ONE LEVEL UP. A commit set that
    // disagrees with git is unfollowable; a restart block that disagrees
    // with the commit set sends the next agent to the wrong commit. Both
    // are records that do not match the thing they describe, and the
    // answer is the same: ask the tree.
    //
    // ## What is checked, and what deliberately is not
    //
    // CHECKED, because each has one right answer that can be computed:
    //
    //   `restart.zap_head`             == the branch tip, or its parent
    //                                     (the commit writing the field
    //                                     cannot name its own SHA — the
    //                                     same one-commit allowance rule
    //                                     1 makes, spelled the same way)
    //   `restart.last_good_commit_set` == a set that EXISTS
    //   `restart.branch`               == the checkpoint's zap_branch
    //   `critic.commit_set_id`         == the active set id, FOR AN
    //                                     IN-FLIGHT PROGRAM ONLY
    //   `critic.current_iteration`     >= the iterations array length
    //
    // ## Two rules deliberately WEAKER than they first look, each for a
    // ## measured reason
    //
    // `critic.commit_set_id` IS ONLY BOUND FOR AN IN-FLIGHT PROGRAM.
    // For an APPROVED one the field records the set the critic actually
    // reviewed, and a fix set legitimately lands after that review —
    // P0-03 reviewed CS-03 and shipped CS-04. Demanding they be equal
    // would force a rewrite of a true record to satisfy a rule invented
    // in round 17, which is the move this campaign refuses.
    //
    // `critic.current_iteration` IS A FLOOR, NOT AN EQUALITY, and the
    // reason is measured rather than assumed: of the seven programs
    // carrying a critic loop, only P0-14 records EVERY round in
    // `iterations`. P0-08 is at round 4 with one entry; P0-17 at round 2
    // with none. Recording every round is P0-14's own discipline, not a
    // ledger-wide invariant, and asserting it here would be inventing a
    // convention and then editing six sibling programs to match it. What
    // IS invariant is that the array cannot hold MORE rounds than have
    // happened — that would mean a round was recorded twice, or the
    // counter was never advanced.
    //
    // NOT CHECKED: `critic.verdict`, which is free prose. A cell that
    // pattern-matched an English sentence for a round number would be
    // asserting a spelling rather than a fact, and this program has
    // already spent three rounds on the difference between a rule about
    // text and a rule about facts. The verdict is reconciled by hand.
    const allocator = std.testing.allocator;

    var tips = (try loadBranchTips(allocator, null)) orelse return error.SkipZigTest;
    defer tips.deinit();
    var graph = (try loadCommitGraph(allocator, null)) orelse return error.SkipZigTest;
    defer graph.deinit();

    const bytes = try readLedger(allocator);
    defer allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    var checkpoints: std.ArrayListUnmanaged(ProgramCheckpoint) = .empty;
    defer checkpoints.deinit(allocator);
    try collectCheckpoints(allocator, parsed.value, &checkpoints);
    try std.testing.expect(checkpoints.items.len > 0);

    var checked_fields: usize = 0;
    var failures: usize = 0;

    // ## R18-F6: THE FLOOR IS DERIVED FROM THIS CLONE, NOT FROM A LITERAL
    //
    // See `declaredLoopStateFieldCount`. Three counters, each answering a
    // different question:
    //
    //   `declaring_programs`  — a DOCUMENT property: does this ledger
    //                           carry loop-state fields at all? A renamed
    //                           key drives it to zero in every clone.
    //   `anchorable_programs` — a CLONE property: how many programs'
    //                           branches does this clone have? Zero is a
    //                           statement about the clone, so the cell
    //                           SKIPS rather than failing.
    //   `declared_fields`     — the floor itself: what the anchorable
    //                           programs declare, which is exactly what
    //                           the loop below must check.
    var declaring_programs: usize = 0;
    var anchorable_programs: usize = 0;
    var declared_fields: usize = 0;
    for (checkpoints.items) |checkpoint| {
        const declared = declaredLoopStateFieldCount(checkpoint);
        if (declared > 0) declaring_programs += 1;
        if (tips.get(checkpoint.zap_branch) == null) continue;
        anchorable_programs += 1;
        declared_fields += declared;
    }

    for (checkpoints.items) |checkpoint| {
        const tip = tips.get(checkpoint.zap_branch) orelse continue;

        // ## restart.zap_head == the branch tip, or its immediate parent
        //
        // The field is OPTIONAL — six of this ledger's eight programs
        // leave it null, and a null is honest — but a field that carries
        // a SHA is making a claim, and the claim must be true.
        //
        // ## THE SAME ONE-COMMIT ALLOWANCE AS THE COMMIT-SET RULE, AND
        // ## FOR THE IDENTICAL REASON
        //
        // The commit that WRITES this field cannot name its own SHA, so
        // a strict `== tip` rule is UNSATISFIABLE for the reconciliation
        // commit itself — exactly the trap round 16 fell into by
        // building a rule nothing could satisfy and then relaxing it
        // into vacuity. The parent is admitted, and NOTHING FURTHER: two
        // commits behind is a stale field, which is the defect.
        //
        // The allowance is spelled the same way in both rules on
        // purpose. A reader who has understood one has understood both,
        // and a future round that changes the convention has to change
        // it in two places that say the same sentence.
        const restart_value = checkpoint.program.get("restart");
        if (restart_value) |restart| if (restart == .object) {
            if (stringField(restart.object, "zap_head")) |declared_head| {
                checked_fields += 1;
                const resolved = graph.resolve(declared_head);
                const tip_parents = graph.parents.get(tip);
                const tip_parent: ?[]const u8 = if (tip_parents) |parents|
                    (if (parents.len > 0) parents[0] else null)
                else
                    null;
                const at_tip = resolved != null and std.mem.eql(u8, resolved.?, tip);
                const at_parent = resolved != null and tip_parent != null and
                    std.mem.eql(u8, resolved.?, tip_parent.?);
                if (!at_tip and !at_parent) {
                    std.debug.print(
                        "\n{s}: restart.zap_head is `{s}`, but branch `{s}` is at `{s}`\n" ++
                            "  and its parent is `{s}`. A restarting agent reads this field to\n" ++
                            "  find out where the work stopped; a stale SHA sends it to the\n" ++
                            "  wrong commit. ONE commit behind is allowed, because the commit\n" ++
                            "  that writes this field cannot name its own SHA; two is stale.\n",
                        .{
                            checkpoint.program_id,
                            declared_head,
                            checkpoint.zap_branch,
                            tip[0..7],
                            if (tip_parent) |parent| parent[0..7] else "<root>",
                        },
                    );
                    failures += 1;
                }
            }

            // ## restart.branch == branch_checkpoint.zap_branch
            if (stringField(restart.object, "branch")) |declared_branch| {
                checked_fields += 1;
                if (!std.mem.eql(u8, declared_branch, checkpoint.zap_branch)) {
                    std.debug.print(
                        "\n{s}: restart.branch is `{s}` but branch_checkpoint.zap_branch is `{s}`.\n",
                        .{ checkpoint.program_id, declared_branch, checkpoint.zap_branch },
                    );
                    failures += 1;
                }
            }

            // ## restart.last_good_commit_set names a set that EXISTS
            if (stringField(restart.object, "last_good_commit_set")) |declared_set| {
                checked_fields += 1;
                var found = false;
                for (checkpoint.commit_sets) |set_value| {
                    if (set_value != .object) continue;
                    const id = stringField(set_value.object, "id") orelse continue;
                    if (std.mem.eql(u8, id, declared_set)) found = true;
                }
                if (!found) {
                    std.debug.print(
                        "\n{s}: restart.last_good_commit_set names `{s}`, which is not a set\n" ++
                            "  in this program's commit_sets.\n",
                        .{ checkpoint.program_id, declared_set },
                    );
                    failures += 1;
                }
            }
        };

        // ## critic.commit_set_id == the active set, WHILE IN FLIGHT
        //
        // A program still under review is claiming the critic is looking
        // at that set, and the set under review is by definition the
        // active one. Once APPROVED, the field is a historical record of
        // what was reviewed and a later fix set is legitimate — see the
        // header for the measurement.
        const critic_value = checkpoint.program.get("critic");
        if (critic_value) |critic| if (critic == .object) {
            const approved = criticIsApproved(checkpoint.program);
            if (!approved) {
                if (stringField(critic.object, "commit_set_id")) |declared_set| {
                    checked_fields += 1;
                    if (!std.mem.eql(u8, declared_set, checkpoint.active_commit_set_id)) {
                        std.debug.print(
                            "\n{s}: critic.commit_set_id is `{s}` but the active set is `{s}`,\n" ++
                                "  and this program is still under review. The critic is reading a\n" ++
                                "  set the checkpoint says is not current.\n",
                            .{
                                checkpoint.program_id,
                                declared_set,
                                checkpoint.active_commit_set_id,
                            },
                        );
                        failures += 1;
                    }
                }
            }

            // ## critic.current_iteration >= the iterations array length
            //
            // The round number appears in prose all over this document.
            // This is the one place it is structured, so it is the one
            // place a machine can check it at all. A FLOOR rather than an
            // equality — see the header for why the stronger rule is a
            // convention of one program rather than a fact about the
            // document. An array longer than the round count means a
            // round was recorded twice or the counter never advanced.
            const iterations_value = critic.object.get("iterations");
            const current_value = critic.object.get("current_iteration");
            if (iterations_value != null and current_value != null and
                iterations_value.? == .array and current_value.? == .integer)
            {
                checked_fields += 1;
                const declared: i64 = current_value.?.integer;
                const recorded: i64 = @intCast(iterations_value.?.array.items.len);
                if (declared < recorded) {
                    std.debug.print(
                        "\n{s}: critic.current_iteration is {d} but critic.iterations holds {d}\n" ++
                            "  entries — more rounds recorded than have happened.\n",
                        .{ checkpoint.program_id, declared, recorded },
                    );
                    failures += 1;
                }
            }
        };
    }

    if (failures != 0) {
        std.debug.print(
            "\n{d} loop-state field(s) that disagree with the tree or with the\n" ++
                "commit set they describe.\n" ++
                "\n" ++
                "THESE ARE THE FIELDS A RESTARTING AGENT READS FIRST. A commit set that\n" ++
                "does not match git is unfollowable; a restart block that does not match\n" ++
                "the commit set is worse, because it is confidently wrong about where the\n" ++
                "work stopped.\n",
            .{failures},
        );
        return error.LoopStateDisagreesWithTree;
    }

    // NON-VACUITY, AS A DOCUMENT PROPERTY: these fields are optional, so
    // a ledger that carried none of them — a renamed key, a restructured
    // restart block — would pass having compared nothing. This counter is
    // independent of which branches the clone has, so it holds in every
    // environment the gate runs in.
    try std.testing.expect(declaring_programs > 0);

    // AND AS A CLONE PROPERTY: a clone with none of these branches cannot
    // answer the question at all. That is a statement about the clone,
    // and the file's own doctrine — stated at both `tips.get` sites and
    // executed by the git-absence cell — is that such a statement is a
    // SKIP. The round-17 spelling FAILED instead, on a `git clone -b`
    // of this very branch.
    if (anchorable_programs == 0) {
        std.debug.print(
            "\nno program's branch is present in this clone, so no loop-state\n" ++
                "field is anchorable here. That is a property of the clone, not of\n" ++
                "the record: SKIPPING rather than reporting a defect.\n",
            .{},
        );
        return error.SkipZigTest;
    }

    // THE FLOOR, DERIVED: every field the anchorable programs declare was
    // checked. Two independent traversals produce the two numbers, so a
    // future edit that made the checking loop `continue` early moves one
    // and not the other.
    try std.testing.expectEqual(declared_fields, checked_fields);
}

/// THE STANDING BOUND ON THIS GATE'S OWN COST.
///
/// ## R17-F4: the round that spent more than it saved
///
/// Round 16 landed two things: a doc-drift refactor that saved ~1.5 s of
/// suite time, and THIS GATE, which cost 250 git subprocesses and ~1.9 s
/// — so the round's NET effect on suite cost was an increase, and the
/// ledger said nothing about it.
///
/// The count is now four, and it is a CONSTANT rather than a function of
/// how many citations the ledger carries:
///
///   1. `git show-ref --heads`      — every branch tip, once.
///   2. `git rev-parse --abbrev-ref HEAD` — which branch is checked out.
///   3. `git log --all --format=%H %P`    — the whole commit graph.
///   4. `git show --name-only`      — every cited commit's paths, once.
///
/// Ancestry, abbreviation expansion and range walking are computed from
/// the graph in this process. That is why the number does not grow with
/// the document: round 16's 250 was 96 + 112 + 31 + 8 + 3, every term of
/// which scaled with the ledger.
///
/// A WALL-CLOCK BOUND WAS CONSIDERED AND REJECTED for the same reason
/// the doc-drift gate rejected one: seconds are a property of the
/// machine, not of the tree. The invocation count is deterministic — it
/// depends on neither the ledger's size nor the machine — so it is the
/// quantity that can be ASSERTED. It is the exact analogue of that
/// gate's `max_corpus_constructions_per_run`.
///
/// ## R18-P5: THE NAME SAYS PER RULE CELL BECAUSE THAT IS WHAT IT BOUNDS
///
/// Round 17 called this `max_git_invocations_per_run` and multiplied it
/// by a "rule cells" count that had been raised to include a cell which
/// is NOT a rule cell. Two of this file's cells now sit exactly at four
/// — the active-set cell (tips, checked-out branch, graph, and the ONE
/// batched `git show` for the unnamed tails) and the cost cell's own
/// measured pass — so the allowance is tight where it matters.
const max_git_invocations_per_rule_cell = 4;

test "git absence is a SKIP, not a failure — the header's promise, executed" {
    // ## R17-F9: the second header-versus-body mismatch, in the same
    // ## round that closed the first
    //
    // The header promises: "When git is unavailable — a source tarball,
    // a build from an export — the gate SKIPS rather than passing."
    // FOR ONE COMMIT IT DID NEITHER. It FAILED.
    //
    // MEASURED, and the measurement is what found it: extracting this
    // round's own tree with `git archive` into a directory outside any
    // repository and running the gate there reported
    //
    //     0 passed; 0 skipped; 4 failed
    //
    // every failure an unhandled `error.GitCommandFailed` out of
    // `loadBranchTips` and `loadCommitGraph`. The cause is a real
    // distinction the code had collapsed: OUTSIDE A REPOSITORY GIT
    // SPAWNS FINE AND EXITS NON-ZERO, and `git` maps non-zero to an
    // error — which is exactly right for a fabricated SHA and exactly
    // wrong for the question "is there a repository here".
    //
    // A tarball build failing this gate is not a defect in the tarball.
    // It is the gate answering a question it was never asked.
    //
    // ## WHY THIS CELL EXISTS RATHER THAN A COMMENT SAYING IT IS FIXED
    //
    // The round that found a header promising an unimplemented scope
    // check (R17-F2) does not get to close by writing another promise in
    // the same header. THE PROMISE IS EXECUTED HERE: all three loaders
    // are called in an environment with no repository in it, and each
    // must answer null — the value every cell turns into
    // `error.SkipZigTest`.
    //
    // ## R18-F1: AND ROUND 17 WROTE THE PROMISE A THIRD TIME
    //
    // The round-17 spelling of this cell built the environment below and
    // HANDED IT TO NOTHING. `git()` took no environment, so the loader
    // call at the end of the cell ran in the REAL repository, returned a
    // real graph, and asserted `graph.order.items.len > 0` — the exact
    // OPPOSITE of the null this cell's own comment said it was proving.
    // Only ONE of the three loaders was called at all.
    //
    // THE CRITIC'S MUTATION IS THE PROOF, and it is the acceptance test
    // for this rewrite: reverting all three `catch return null` edits —
    // the entire R17-F9 fix — left the round-17 cell reporting OK. A cell
    // that passes with its subject deleted is not evidence of anything.
    //
    // The environment is now a PARAMETER of `git()` (see its doc), so the
    // cell can put the loaders where its claim is, and all three are
    // called: `loadCommitGraph`, `loadBranchTips`, `loadTouchedPaths`.
    const allocator = std.testing.allocator;

    // ## WHICH ARM THIS CELL EXERCISES, STATED RATHER THAN BLURRED
    //
    // "git unavailable" has two arms. The SPAWN-FAILURE arm (no git on
    // PATH at all) was already handled correctly — `std.process.run`
    // fails, `git` returns null, every cell skips. THE ARM THAT
    // REGRESSED is the other one: git present, repository absent, exit
    // non-zero. That is the tarball case, and it is the one exercised
    // here, in a real directory that is really not a repository.
    // ## HOW THE TARBALL CASE IS PRODUCED HERE
    //
    // Pointing `GIT_DIR` at a path that does not exist makes EVERY git
    // command answer "fatal: not a git repository" and exit non-zero,
    // from the same working directory, without touching the real one.
    // Measured on `rev-parse --git-dir`, `show-ref --heads` and
    // `log --all` — the three calls the loaders make.
    //
    // A DIRECTORY THAT IS MERELY IGNORED WOULD NOT DO, and the reason is
    // worth stating because it is the obvious wrong way to write this
    // cell: `.zig-cache` is in `.gitignore`, but `git rev-parse` WALKS
    // UPWARD and finds the build root's `.git` anyway — measured, it
    // answers with the real git dir and exits 0. A cell built on "it is
    // ignored, so git will find nothing" would assert nothing at all.
    var environment: std.process.Environ.Map = .init(allocator);
    defer environment.deinit();
    try environment.put("GIT_DIR", "/nonexistent-directory-for-the-tarball-case");
    try environment.put("PATH", "/usr/bin:/bin:/usr/local/bin");

    // THE PREMISE, ASSERTED RATHER THAN ASSUMED, AND COUNTED. `git()`
    // already separates the two arms this cell has to tell apart: null
    // is a SPAWN failure, `error.GitCommandFailed` is a process that ran
    // and exited non-zero. The probe goes through it rather than around
    // it so that EVERY git spawn in this file passes the counter — the
    // round-17 spelling used `std.process.run` directly, which left one
    // subprocess out of the published total. (R18-F2.)
    if (git(allocator, &environment, &.{ "git", "rev-parse", "--git-dir" })) |maybe_output| {
        if (maybe_output) |text| {
            // Git found a repository despite `GIT_DIR`. The premise of
            // the cell is broken, and the loaders' `catch return null`
            // would be dead code; say so rather than pass.
            allocator.free(text);
            return error.GitFoundARepositoryWhereThereIsNone;
        }
        // No git on this machine at all: the premise cannot be set up,
        // so the cell skips rather than pretending to have tested.
        return error.SkipZigTest;
    } else |_| {
        // Exactly the tarball case: git spawned and exited non-zero.
    }

    // ## ALL THREE LOADERS, IN THE ENVIRONMENT THE CELL DESCRIBES
    //
    // Each must answer null. A loader that instead propagates
    // `error.GitCommandFailed` fails this cell with that error, which is
    // precisely what the archive reproduction reported before the fix
    // and precisely what the critic's mutation restores.
    if (try loadCommitGraph(allocator, &environment)) |loaded| {
        var graph = loaded;
        graph.deinit();
        return error.CommitGraphLoadedWithoutARepository;
    }
    if (try loadBranchTips(allocator, &environment)) |loaded| {
        var tips = loaded;
        tips.deinit();
        return error.BranchTipsLoadedWithoutARepository;
    }
    // A NON-EMPTY SHA LIST IS REQUIRED HERE, and the reason is the shape
    // of the loader: it returns an empty map WITHOUT SPAWNING ANYTHING
    // when the list is empty, so an empty list would exercise nothing
    // and this cell would be vacuous in the same way the round-17 one
    // was. The name is the all-zero object — deliberately not a real
    // commit, so it can never read as a citation — and it does not
    // matter which name it is: the environment makes git fail before it
    // looks any object up.
    if (try loadTouchedPaths(allocator, &environment, &.{
        "0000000000000000000000000000000000000000",
    })) |loaded| {
        var touched = loaded;
        touched.deinit();
        return error.TouchedPathsLoadedWithoutARepository;
    }
}

/// HOW MANY RULE CELLS PRECEDE THE COST CELL.
///
/// Stated as a named constant rather than left as a literal in the
/// multiplication, because it is the number that changes when a rule is
/// added: a fifth rule cell must raise this deliberately, which is the
/// same discipline `max_corpus_constructions_per_run` imposes on the
/// doc-drift gate.
///
/// ## R18-P5: RESTORED TO FOUR, BECAUSE FOUR IS HOW MANY RULE CELLS
/// ## THERE ARE
///
/// Round 17 raised this 4 -> 5 to make room for the git-absence cell,
/// which is not a rule cell — it is a cell about the gate's own
/// behaviour outside a repository. The constant's name and its doc went
/// on describing rule cells while its VALUE counted something else, and
/// the standing bound in the ledger described the old semantics too.
///
/// The four rule cells are: the active-set cell, the fixed_by citation
/// cell, the historical-SHA cell and the loop-state cell.
const rule_cells_before_the_cost_cell = 4;

/// THE GIT-ABSENCE CELL'S OWN ALLOWANCE, ACCOUNTED SEPARATELY AND
/// ENUMERATED, because it is not a rule cell and folding it into the
/// rule-cell multiplication is what made the round-17 bound describe
/// something other than what it counted.
///
///   1  `git rev-parse --git-dir`  — the premise: git spawns and exits
///                                   non-zero where there is no
///                                   repository.
///   1  `loadCommitGraph`          — `git log --all`.
///   1  `loadBranchTips`           — `git show-ref` ONLY. Its second
///                                   call never happens, because the
///                                   first already answered null. That
///                                   is measured rather than reasoned:
///                                   a PATH shim over this cell alone
///                                   logs five lines, not six.
///   2  `loadTouchedPaths`         — the batched `git show`, plus the
///                                   one probe that distinguishes "no
///                                   repository" from a real failure.
///   -
///   5
///
/// Every one of them runs in the cell's own doctored environment, so
/// none of them touches the repository this gate is judging.
const git_invocations_by_the_git_absence_cell = 5;

/// THE CEILING THE COST CELL ENFORCES, assembled from the two
/// allowances above rather than from one number that means neither.
const git_invocation_ceiling_before_the_cost_cell =
    max_git_invocations_per_rule_cell * rule_cells_before_the_cost_cell +
    git_invocations_by_the_git_absence_cell;

test "gate cost: the whole ledger is answered in a BOUNDED number of git invocations" {
    // ## Why this cell must be LAST in the file
    //
    // It reads a process-wide counter the rule cells increment. Zig runs
    // a file's tests in source order, so this cell sees every invocation
    // exactly when it is defined after them. That is asserted rather
    // than assumed: the count is checked against the bound, so a cell
    // added after this one — which would make the count read low — fails
    // immediately.
    //
    // ## The counter is per-CELL, not per-file
    //
    // Each rule cell loads what it needs independently, so the bound is
    // stated per cell and multiplied here. Sharing one graph across
    // cells was considered and rejected: a lazily-shared global would
    // make each cell's result depend on which cells ran before it, and
    // this file exists because state that depends on invisible ordering
    // is how wrong records survive.
    const allocator = std.testing.allocator;

    // THE CELLS BEFORE THIS ONE HAVE RUN, and the ceiling they are held
    // to is assembled from two separately-argued allowances: four per
    // RULE cell, times four rule cells, plus the git-absence cell's own
    // enumerated five. See both constants.
    //
    // THE CEILING IS NOT TIGHT AND SAYING SO IS THE POINT. Three of the
    // four rule cells ask fewer than four questions because their rules
    // need fewer; the bound is per cell, and a cell under its allowance
    // is a cell asking less rather than slack in the bound. The
    // measurement that WOULD move if the batching were reverted is the
    // exact own-pass equality below, which is where the tightness lives.
    try std.testing.expect(git_invocations > 0);
    try std.testing.expect(git_invocations <= git_invocation_ceiling_before_the_cost_cell);

    // ## THE BOUND IS MEASURED DIRECTLY, not inferred from the total
    //
    // One full pass of the most expensive rule — the citation cell's
    // graph plus batched `git show` — is run here with the counter
    // watched, so the per-pass figure is asserted rather than divided
    // out of a sum.
    const before = git_invocations;

    var graph = (try loadCommitGraph(allocator, null)) orelse return error.SkipZigTest;
    defer graph.deinit();
    var tips = (try loadBranchTips(allocator, null)) orelse return error.SkipZigTest;
    defer tips.deinit();

    const bytes = try readLedger(allocator);
    defer allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    var cited: std.ArrayListUnmanaged([]const u8) = .empty;
    defer cited.deinit(allocator);
    var already: std.StringHashMapUnmanaged(void) = .empty;
    defer already.deinit(allocator);

    const programs = parsed.value.object.get("programs").?;
    for (programs.array.items) |program_value| {
        if (program_value != .object) continue;
        const critic_value = program_value.object.get("critic") orelse continue;
        if (critic_value != .object) continue;
        var critic_fields = critic_value.object.iterator();
        while (critic_fields.next()) |field| {
            if (!std.mem.startsWith(u8, field.key_ptr.*, "blocking_findings")) continue;
            if (field.value_ptr.* != .array) continue;
            for (field.value_ptr.array.items) |finding_value| {
                if (finding_value != .object) continue;
                const fixed_by_value = finding_value.object.get("fixed_by") orelse continue;
                if (fixed_by_value != .object) continue;
                const zap_value = fixed_by_value.object.get("zap") orelse continue;
                if (zap_value != .array) continue;
                for (zap_value.array.items) |sha_value| {
                    const sha = switch (sha_value) {
                        .string => |text| text,
                        else => continue,
                    };
                    const full = graph.resolve(sha) orelse continue;
                    if (already.contains(full)) continue;
                    try already.put(allocator, full, {});
                    try cited.append(allocator, full);
                }
            }
        }
    }

    var touched = (try loadTouchedPaths(allocator, null, cited.items)) orelse return error.SkipZigTest;
    defer touched.deinit();

    // ## THE ASSERTION, AND WHAT WOULD BREAK IT
    //
    // Four: the graph, show-ref, rev-parse, and the ONE batched
    // `git show`. Reverting the batch to a `git show` per citation makes
    // this read 3 + 46 rather than 4, which is the round-16 shape and is
    // exactly what the cell exists to refuse.
    try std.testing.expectEqual(
        @as(usize, max_git_invocations_per_rule_cell),
        git_invocations - before,
    );

    // ## NON-VACUITY: the pass this cell measured was the REAL one
    //
    // A batch that resolved nothing would also spawn one process. The
    // work is asserted: dozens of distinct citations were resolved from
    // the graph, and the batched `git show` answered for every one of
    // them.
    try std.testing.expect(cited.items.len >= 32);
    for (cited.items) |full| {
        const paths = touched.get(full) orelse {
            std.debug.print("\nthe batched `git show` did not answer for {s}\n", .{full});
            return error.BatchedShowIncomplete;
        };
        try std.testing.expect(paths.len > 0);
    }

    // AND THE GRAPH REALLY IS THE WHOLE GRAPH, so "ancestry is computed
    // in-process" is a claim about this repository rather than about an
    // empty map.
    try std.testing.expect(graph.order.items.len >= 1000);
    try std.testing.expect(tips.map.count() > 0);
}
