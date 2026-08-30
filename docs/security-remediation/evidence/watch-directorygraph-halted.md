# `std.Build.Watch` DirectoryGraph excursion — halted, off-ledger

Date: 2026-08-30

## Status: HALTED, work preserved, not committed

## What it was

A generic `DirectoryGraph(comptime Backend: type)` in the Zig fork's
`lib/std/Build/Watch.zig` — a logical-path/physical-resource graph intended to make
directory identity replacement (rename + recreate at the same path) invalidate and
rearm watches, replacing the legacy path-keyed `dir_table`/`handle_table` tables.

Tracked out-of-band as tasks #518 / #591 / #592 / #593 / #595.

## Why it was halted

1. **It is not in the committed ledger.** `docs/security-remediation/ledger.json`
   has 39 programs; none covers `std.Build.Watch`. The only in-flight program is
   P0-07 (`implementing`), whose persisted next action is R4-F3 → R4-F4 → R4-F5.
   The standing campaign instruction is to execute *only the current unblocked
   ledger program*. The work had drifted onto the P0-07-named fork branch
   `security/remediation-wave-4-p0-07-zir-inspection` without a ledger entry.

2. **Two successive frozen snapshots were REJECTed by independent critics.**
   - v2 (`task591-final-target-*`): HIGH performance (Θ(E·A·D) basename scan) and
     MEDIUM lifecycle (finish-before-close on abort).
   - v3 (`task591-v3-*`, Watch `88b27edc…`, DirectoryGraph `4b326d07…`): fixed both,
     but reviewers converged on a blocker neither snapshot could clear.

3. **The blocker is architectural: `DirectoryGraph` has no production caller.**
   `Os` and the public `init`/`update`/`wait` route straight to the legacy
   path-keyed implementation; every `DirectoryGraph(...)` reference is in tests.
   The platform-binding test gates on adapters (`WindowsDirectoryGraphBackend`,
   `KqueueDirectoryGraphBackend`, `watchDirectoryGraphBackendFor`,
   `watchDirectoryGraphStateFor`) that are not defined. So the graph's guarantees
   are unreachable and committing it would land dead code.

## Open findings on v3 (if resumed)

Correctness:
- Opportunistic shared-resource refresh: `publishCandidate` stages a refresh for
  any new alias; `commit` swaps the shared `Resource` globally and clears
  `refresh_required`, but `prepareCommit` rebuilds event indexes only for its own
  entries. A pre-existing alias queued by guard invalidation later full-scans with
  `refreshed == false` and never rebuilds its old-hash buckets, so new-hash named
  events are silently dropped for that alias.
- `removeEventChild` unwraps `getPtr(hash).?` and `indexOfScalar(...).?`
  unconditionally, so any hash/index desync panics in the steady-state prune path
  rather than degrading.

Reuse duplications (CLAUDE.md "a duplicated helper is exactly as forbidden as a
duplicated public function"):
- `basenameHash` duplicates the `BasenameContext.hash` contract.
- `buildEventIndex` and `addEventChild` each implement bucket lookup/create/
  rollback/append/insert.
- Event-index node teardown copied across three destruction paths.
- Staged-index disposal duplicated across abort and commit.
- Duplicated replacement predicate governs `appendAssumeCapacity` reservation.

Coverage gaps (the test backend cannot observe them, so regressions pass):
- abort → close → finish ordering is not asserted; `closeResource` ignores
  transaction state.
- Success-path activate → close retired → finish equally unobserved.
- Non-committing transactions have no begin/abort/finish counters, so a scope leak
  per no-op event would not fail.
- No test forces two unequal basenames into one hash bucket.
- No test combines a hash-context change with a collision and concurrent add/prune.

## Where the work is

- The implementation is committed on branch **`wip/watch-directory-graph`** in
  the fork at `/Users/bcardarella/projects/zig`. 4,573 insertions across nine
  files: `lib/std/Build/Watch.zig`, `lib/compiler/build_runner.zig`,
  `lib/std/Build/Watch/FsEvents.zig`, `lib/std/Io/{Dispatch,Threaded,Uring}.zig`
  and `test/standalone/child_process/*`.

  It was originally held in a git stash. That was moved onto a branch because a
  stash is local-only, invisible to `git log`, and one stray command from being
  gone.

- The eight committed red-test commits that specified this work were reverted on
  `security/remediation-wave-4-p0-07-zir-inspection` (commit `93625991`), because
  the fork suite was reporting 24 failures with no path to green and no
  implementation behind them. To resume: revert that revert, then continue on the
  wip branch.

- The frozen review snapshots were scratch copies of a superseded revision and
  have been deleted.

## Separately: legacy backend findings worth a real ledger program

A max-effort review of the legacy (pre-existing, committed) platform backends in
`Watch.zig` produced findings independent of the graph — publication before
fallible setup on Linux/Windows/kqueue, unbounded per-mount fanotify fd growth,
`std.process.fatal` on transient filesystem errors during `update`, mount_id
dropped from the Linux handle key, unbounded kernel-supplied offsets in the
Windows notification parser, and missing attribute-change bits in both masks.
These are pre-existing defects in the fork, not regressions from this excursion.

## Recommendation

Do not resume without a ledger program that states the acceptance boundary —
specifically whether landing the graph and migrating the platform backends onto it
are one deliverable or two. The reachability blocker is unresolvable inside the
"graph only" framing, because a graph with no caller cannot be committed.
