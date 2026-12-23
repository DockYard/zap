# Lane A (spine) handoff -- P0-07 optional-release-v1 (+ CS-55 union critic B1/N1/N2/N3)

Program: P0-07. Item: optional-release-v1 (brief: tmp/scratch/briefs/lane-a-optional-release-v1.md), plus the
coordinator's scope addition from tmp/scratch/tv/critic-cs55-union.txt (B1 BLOCKING, N1, N2, N3; N4 noted only).
Branch: `lane-a-optional-release-v1` (based on campaign tip `44290933`).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a5b488f3be75fb7bd

STATUS: PARTIAL -- ESCALATE B1(b). Landable on the branch: the release-mode V1 fix, B1(a), N1, N3.
B1(b) (owned-entry split + V12) is implemented and works for codegen, but it breaks the incremental frontend
(cache correctness); it is parked on `lane-a-optional-release-v1-b1b-wip` (NOT for landing). Details below.

## Commits on `lane-a-optional-release-v1` (land in order)
- `72935ec3` fix(perceus): the narrowed optional payload is released only by the standard drop machinery
- `87a3d6d4` fix(arc_ownership): a union wrapping a borrowed parameter or its projection is borrowed through a self tail call
- `ff496fda` refactor(ir): name-indexed union dispatch registry; inline the step-argument test alias
Not for landing: `5334a1ed` on `lane-a-optional-release-v1-b1b-wip` (full B1 incl. the split, V12, the
cross-function tail-call emission, N1/N3). Patch copy: tmp/lane-handoff/lane-a-optional-release-v1-b1-full.patch.

## 1. Release builds rejected the optional field borrow-through (the item) -- FIXED (`72935ec3`)
Root cause: Perceus (a release-policy pass that runs in the analysis pipeline, before parameter conventions are
inferred) recorded every `optional_dispatch` as a deconstruction site and emitted a drop specialization that
releases the narrowed payload (`param_get` dest) AFTER the dispatch, regardless of the parameter's convention.
Since CS-55 the payload is an ordinary parameter local that the standard drop machinery releases at its branch's
exits when the parameter is owned (never when borrowed), in every policy; since the dispatch results were removed
(2e2d990f), the position after the dispatch is unreachable. So the Perceus release was a convention-blind duplicate:
dead code for an owned payload, a V1 violation for a borrowed one. Dumps: post-drop IR of `link_count` has no
release of %1; the post-materialize IR (temporary dump, not committed) has `release %1` after the dispatch.
Fix: delete the optional_dispatch deconstruction site + drop specialization from perceus.zig, and with them the
destructive-optional-dispatch detector (its only effects were that drop's `.shallow` kind and a ZIR
`destructive_scrutinee_locals` set no code read), its AnalysisResult/AnalysisContext plumbing
(analysis_pipeline.zig, escape_lattice.zig) and the ZIR set + `markDestructiveScrutineeIfApplicable` +
`currentParamConvention` + `current_function_param_conventions` (zir_builder.zig). No release-mode special case,
no verifier change. NOTE: escape_lattice.zig and analysis_pipeline.zig are outside the brief's file list (3-line /
20-line deletions of the destructive map).
The same root cause also broke `StructTest.classify` (an unused borrowed payload) in release builds (sweep below).

Red (base = 44290933, ReleaseSafe zap built in this worktree):
- Sweep `-Doptimize=ReleaseSafe` (concurrency on, Memory.ARC): sum_parameter_dispatch_test manifest -> `arc_verifier:
  function 'SumParameterDispatchTest__link__count__2' violates ARC invariant V1 ... (local %1, instruction .release)`,
  IrFailed; struct_test -> same V1 in `StructTest__classify__1` (local %0). The repro probe: same V1.
- Unit `zig build test -Dtest-filter='optional payload'` (2 new perceus tests): both "expected 0, found 1";
  run total 395/404 (6 skipped, 3 failed = the 2 + the environment-only ledger gate).
Green (`72935ec3`):
- Unit `-Dtest-filter=perceus`: 431/438 (6 skipped, 1 failed = ledger gate).
- Sweep ReleaseSafe: sum_parameter_dispatch manifest 34/0, struct_test 53/0, catch_basin pair 6/0, catch_basin 19/0,
  union 34/0, guard 44/0, pattern_matching 145/0, recursion 15/1 (the 1 is pre-existing, identical at base: new defect 1).
- Sweep Debug: all green (sum_parameter_dispatch 37/0 including the new tests then in the tree).
Tests: perceus "a borrowed optional payload passing a field to its own tail call gets no Perceus release" and
"an owned optional payload gets no Perceus release beside its branch-exit drops" (link_count's release-policy IR).
The Zap repro shape was already in test/sum_parameter_dispatch_test.zap ("a tail call passing a field of the
borrowed payload"); it is the suite's red under ReleaseSafe above.

## 2. Defect 4 (borrowed self tail call handed a FRESH value) -- ESTABLISHED: a real leak under Memory.ARC
Nothing balances it. `leaks --atExit` on the test binary (Debug, Memory.ARC, concurrency off), V1 binary:
- tmp/lane-handoff/lane-a-cs55-union-ownership/borrowed_tail_probe_test.zap: 3 leaks / 144 bytes.
- fresh-list variant (`plain/sip(%Tally{n: tally.n - 1, items: [steps | tally.items]})`, n=5, 4 calls): 20 leaks /
  1472 bytes -- one per back-edge.
- runtime-list variant (`items: tally.items`, make_items(3)): 3 leaks; scaling probe: 1 call -> 1 leak, 3 calls ->
  3, n=50 -> 1 (one list kept alive by the accumulated +1s).
Why Tracking cannot see it: list cells are not allocated through the Tracking manager (V3's "bump-allocated"
cells), and a `.persistent` re-share of a plain-list struct allocates nothing under clone-on-share; so the
critic's `[steps | tally.items]` is ALSO invisible to Tracking (verified: 0 failures under Tracking, 20 ARC
leaks). A boxed recursive payload IS visible: `relink(%Link{value: link.value - 1, next: make_links(1)})` with
`link :: borrowed Link` leaked 2200 allocations / 35200 bytes in the suite (manifest, Tracking, concurrency off,
V1 binary). The union-dispatched fresh form cannot be made Tracking-visible today (new defects 2 and 3 block
boxed payloads in a union or in another struct).
Fix: B1(b) below (parked). With the WIP binary all four ARC probes report 0 leaks.

## 3. B1(a): union look-through borrow-through -- DONE (`87a3d6d4`)
arc_ownership: `resolveSelfTailBorrowedProjections` walks a self-tail argument that is a `union_init` dest (or a
field_get dest) down a chain of `local_get`/`borrow_value` aliases and `field_get` projections, interleaved, to a
`.borrowed` parameter (each intermediate read once). The union dest is marked `.borrowed` (a view that owns
nothing), the projections lose their extraction retain, the aliases become `borrow_value`
(`borrowed_projection_objects` generalised to `borrowed_chain_aliases`). `BorrowedResultPromoter` does not promote
the operand of a `.borrowed` union. arc_verifier V3: a `.union_init` whose dest is `.borrowed` may hold a borrowed
operand (it is itself held to V1/V3/V5). Covers `last(fork.right)` and passing the borrowed payload itself.
Red (new tests appended to a HEAD copy, run against HEAD's implementation; tree = `git archive` copy, so the
doc/ledger gate tests fail there for environment reasons):
- arc_ownership "a field of a borrowed parameter wrapped into a union for the function's own tail call is a borrow"
  and "a borrowed parameter wrapped into a union ... is a borrow": "expected .borrowed, found .owned".
- arc_verifier "accepts a borrowed union of a borrowed payload passed to a borrowed slot of a tail call (V3)": V3 rejected.
- Guards green at base by design: "a fresh payload wrapped into a union ... stays owned", "rejects an owned union
  holding a borrowed payload (V3)".
Green: unit filters below; ARC leaks (Debug, ARC, concurrency off): d4_union_field_probe (runtime lists,
`last(fork.right)` with `borrowed`) 2 leaks -> 0; borrowed_tail_probe 3 -> 2 (the two left are the fresh-value
forms = B1(b)). Zap test: sum_parameter_dispatch "a field of the borrowed payload handed to a borrowed
union-dispatched parameter" (correctness under both modes; the leak itself is ARC-only, see 2).

## 4. B1(b): owned-entry split + V12 -- IMPLEMENTED, NOT LANDABLE (escalation)
On `lane-a-optional-release-v1-b1b-wip` (5334a1ed):
- arc_ownership `collectSelfTailOwnedBorrowedSlotArguments`: tail-call arguments in `.borrowed` slots that are not
  borrow-throughs (and not trivial). The collector resolves a tail call's target conventions (self, or the
  variant via the program).
- arc_param_convention `specializeSelfTailOwnedEntryVariants` (whole-program passes only, every manager): clone F as
  `F$owned_tail` with those slots `.owned`; F's tail calls handing an owned argument jump into the variant; EVERY
  self tail call of the variant stays in the variant (so F enters it at most once per activation); a `.borrowed`
  parameter a retargeted call passes to an owned slot gets its own `local_get`+`retain` read. Runs before the
  gap-#302 split; one recompute + fixpoint re-run for both.
- arc_verifier V12: a `tail_call` argument in a `.borrowed` slot of its callee must not be `.owned`.
- zir_builder: a tail call to another function is emitted as an ordinary call + ret (NOT `always_tail`):
  `always_tail` with an aggregate argument Zig passes by reference points into the frame the tail call reuses.
  Found as a ReleaseSafe-only crash (`arcDeallocate` slab-magic assert, "incorrect alignment") in the union fresh
  test; fixed by this emission (verified on the probe).
Evidence (WIP binary): ARC leaks 0 on all four probes (from 3/20/3/2); Debug sweep all green; ReleaseSafe sweep
green except the pre-existing recursion_test failure (after the emission fix: probe verified; full RS sweep not
re-run with the final WIP state); unit 'tail call' and 'tail' green except the ledger gate AND
`cache_correctness_test` "manifest cache invalidates dependency edits consistently with clean test builds".
WHY IT CANNOT LAND -- the escalation: the split creates functions inside `finishMergedIr`. The incremental
frontend (compiler.zig ~7454, `finalFunctionLayoutStable` / `unaffectedFunctionIdentitiesStable`) compares the
NEW pre-final program with the CACHED FINAL program, assuming the ARC stage never changes the function layout.
With variants in the cached final program every incremental rebuild of a program with a split function goes
force-full (`reason=function-layout-or-identity-change`), and the force-full path then selects a module the
persistent Zig context does not have: `zir_api: prepare_update selected unknown module 'Stream_Unfold'`,
`incremental daemon build failed: BackendError`. Reproduced outside the test with
tmp/ore/cachebug.sh (V1 binary: incremental rebuild reports the 2 BoolDep failures; WIP binary: the error above;
B1(a) tree: correct, `scope=selected force_full=false`). A trivial test project splits 28 stdlib functions
(Zap.Doc render/collect/sort loops, Supervisor wait/reap/terminate loops, Markdown.render_lines_loop), so every
incremental rebuild is affected. A correct landing needs incremental-frontend work this brief did not cover:
stable variant identity (ids are max+1 today, like gap-#302's), a layout comparison that accounts for
ARC-stage variants (or variants created before the pre-final program), variant handling in
`mergeCachedAndAffectedFinalProgram`, and the separate force-full unknown-module defect (new defect 4). The
gap-#302 split has the same latent layout problem under clone-on-share managers.
V12 cannot land without the split (it would reject those 28 stdlib functions in every program).

## 5. N1 -- DONE (`ff496fda`)
`IrBuilder.UnionDispatchRegistry` {by_group, group_by_union_type_name}: filled by `registerUnionDispatch`
(`put` writes both), handed to per-struct builds as `program_union_dispatches: ?*const UnionDispatchRegistry`;
`unionDispatchInfoByTypeName` is two O(1) lookups instead of scans of every registered group (own map, then the
program registry). compiler.zig signatures follow. Behaviour-preserving (covered by the existing registry and
union tests; no red possible for a pure index).
## 6. N2 -- does NOT fall out of B1(a) (confirmed)
B1(a) is self-tail only. Dump of `bag = ...; peek(bag); peek(bag)` (borrowed union-dispatched `peek`, B1(a)
binary): `copy_value %13 <- %0; retain %13 (persistent); union_init(%13); call_direct peek(%14) [.borrow];
... release %14`. Removing it needs a borrowed union for NON-tail borrow positions: the union_init operand
counted as a borrow use when every use of the union is a borrow position, the dest `.borrowed`, and
arc_liveness's `union_init` arm must stop consuming its operand for a borrowed dest (today it clears the
operand's owns bit unconditionally). Not done (non-blocking perf item).
## 7. N3 -- DONE (`ff496fda`): `stepArgumentIsUnionWrappedForTest` inlined at its three call sites.
## 8. N4 -- noted: `UnionSwitch.else_result` is never set by the builder but still read by CTFE and ZIR (pre-existing).

## Unit filters (B1(a) tree = landable tip), `zig build test -Dtest-filter=<f>` with the lane flags
Every run's one failure is the environment-only `ledger_commit_set_gate_test` ("the ACTIVE commit set is anchored
to the BRANCH TIP"), identical on any lane branch. `cache_correctness_test` passes on this tree (it failed with
the WIP B1(b) binary).
- `tail call`: 411/418 (6 skipped, 1 failed)
- `arc`: 705/712 (6 skipped, 1 failed)
- `perceus`: 431/438 (6 skipped, 1 failed)
- `drop`: 455/462 (6 skipped, 1 failed)
- `tail`: 453/460 (6 skipped, 1 failed)
- `optional`: 423/430 (6 skipped, 1 failed)
- `union`: 483/490 (6 skipped, 1 failed)
- `ispatch`: 479/486 (6 skipped, 1 failed)
Not run (forbidden to lanes): the full `zig build test`, `zig build zir-test`.

## Zap suites (B1(a) tree), flags before the path
Memory.ARC, runtime concurrency on (manifest default), zap built ReleaseSafe from ff496fda's sources:
| suite | `-Doptimize=Debug` | `-Doptimize=ReleaseSafe` |
|---|---|---|
| sum_parameter_dispatch_test (manifest) | 35/0 | 35/0 (base: V1 compile failure) |
| catch_basin_exhaustive_step_test + cross_struct_catch_basin_test (manifest) | 6/0 | 6/0 |
| catch_basin_test | 19/0 | 19/0 |
| union_test | 34/0 | 34/0 |
| struct_test | 53/0 | 53/0 (base: V1 compile failure) |
| recursion_test | 15/0 | 15/1 (pre-existing at base: new defect 1) |
| guard_test | 44/0 | 44/0 |
| pattern_matching_test | 145/0 | 145/0 |
(tests/failures). No other release-only verifier failure in these suites.

## Leak checks that really ran (Memory.Tracking, runtime concurrency off)
sum_parameter_dispatch_test, manifest tree with `runtime_concurrency: false` patched into the tree's build.zap
(tmp/ore/run_manifest.sh with NOCONC=1; the repo's build.zap untouched), `-Dmemory=Memory.Tracking`:
- Debug: 35 tests, 1 failure -- the carried optional-dispatch defect ("an optional payload, through
  self-recursion", 3 allocations / 48 bytes), unchanged from 44290933.
- `-Doptimize=ReleaseSafe`: 35 tests, 0 failures.
- Red evidence for defect 4 (V1 binary, WIP tests in the tree): `relink` leaked 2200 allocations / 35200 bytes.
Plus Memory.ARC `leaks --atExit` evidence above (Tracking cannot see list leaks).

## New defects found (for the ledger)
1. recursion_test "a self-call that swaps its callbacks runs the swapped callbacks" fails under
   `-Doptimize=ReleaseSafe` (assertion failed), identical at base 44290933; Debug passes. Release-only, in the
   loopify direct-slot path for comptime fn params (`alternate(second, first, ...)`), not ARC.
2. Union dispatch over a recursive (boxed) struct type does not compile: `expected type 'Link', found '*Link'`
   (probe tmp/ore/d4_fresh_link_probe_test.zap, `relink_union`).
3. A boxed recursive optional (`Link | nil`, `?*const Link`) stored into a field of a non-recursive struct does not
   compile: `expected type '?Link', found '?*const Link'` (tmp/ore/d4_fresh_holder_probe_test.zap).
4. Incremental force-full rebuild selects a module the persistent Zig context lacks
   (`prepare_update selected unknown module 'Stream_Unfold'`) -- exposed by any force-full, e.g. B1(b)'s layout change.
5. 28 stdlib functions hand owned values to borrowed self-tail slots (B1(b)'s leak class) -> one leak per
   back-edge under Memory.ARC today (Zap.Doc, Supervisor, Markdown).
6. After `72935ec3`, `FieldDrop.Kind.shallow` and `ReleaseKind.free` have no producer (vocabulary and docs left;
   ir.zig's ReleaseKind.free doc still names the removed destructive path).
7. `always_tail` with aggregate arguments is unsafe; gap-#302's F -> F$owned302 tail calls are safe today only
   because their arguments are boxed pointers.

## Next step
Orchestrator: land `72935ec3`, `87a3d6d4`, `ff496fda`. Ledger: optional-release-v1 closed (release V1 on the
optional field borrow-through and on StructTest.classify); CS-55 union critic B1(a), N1, N3 closed; N2 open
(design above); N4 recorded; B1(b)/defect 4 open -- needs an item covering the incremental-frontend invariants
(the WIP branch is the implementation to build on).

## Cleanup
tmp/lane-cache, lane-gcache, lane-home*, lane-install, zap copies, manifest trees and the red tree are deleted;
no `__manifest-incremental-daemon` with a cwd in this worktree is left. Kept: commits, the WIP branch, this file,
the full-B1 patch, and tmp/ore (probes and scripts).
