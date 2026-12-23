# Lane A (spine) handoff -- P0-07 CS-55: union wrap ownership + union-dispatch TCO (+ CTFE union_switch re-critic fix)

Program: P0-07. Item: cs55-union-ownership (critic: tmp/scratch/tv/critic-cs55.txt items 1 union half + 2;
re-critic: tmp/scratch/tv/critic-cs55-followup.txt BLOCKING, added mid-task by the coordinator).
Branch: `lane-a-cs55-union-ownership` (based on campaign tip `2e2d990f`).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a150b7a9045d9722a
Commits (in order):
- `c684a437` fix(ctfe): a union_switch prong's case_break leaves the enclosing case_block
- `ffcf32d6` CS-55 -- the union a dispatch argument is wrapped into owns its payload; union-dispatch tail calls

STATUS: COMPLETE. No SPINE REQUEST (this is the spine lane; only src/ir.zig and src/ctfe.zig changed).

## What changed

### c684a437 -- CTFE union_switch (re-critic BLOCKING)
- `execUnionSwitch` runs every prong (variant AND catch-all) through one helper,
  `execUnionSwitchProngBody`, which propagates `.broke` / `.returned` / `.jumped` to the enclosing stream exactly as
  `guard_block` does. So a prong's `case_break` leaves the enclosing `case_block` (which takes the value), also from
  inside a `guard_block` or an outer prong. A prong that completes (a refutable sub-pattern fell through) writes its
  explicit result -- or void -- to the switch's dest and returns `.continued`, mirroring the ZIR emitter's prong body
  (`emitSwitchProngBody`'s `explicit_result`).
- `UnionSwitchProngOutcome` and `execUnionSwitchProng` are deleted. (The replacement helper has a different name and
  contract; four prong sites would otherwise repeat the same loop.)
- Tests rewritten to the real lowering shape via `makeUnionCaseFunctionForTest`
  (`case_block{dest D, pre_instrs=[union_switch{dest D}]}; ret D`): GAP-P1-05 (catch-all prong ending in
  `case_break`), "comptime case over a union yields the matched prong's case_break value", "... in a guard_block
  leaves the case on a match, skipping the sibling test", "comptime nested union_switch leaves the case from the
  inner prong, skipping the outer prong's next test", "... prong that completes falls through to the case's next
  test" (a regression guard: green at base too). GAP-P1-06 hash fixture: catch-all prongs end in `case_break`,
  `else_result` null, as lowered.
- Not touched: `UnionSwitch.else_result` is always null from the IR builder (ir.zig `else_result = null`); the field
  and its ZIR/CTFE consumers remain. Recorded, not removed (out of the re-critic's scope).

### ffcf32d6 -- item 2 (wrap ownership) + union TCO, all in src/ir.zig
- **Wrap BEFORE prepare, one place.** `prepareCallArgument` now takes the callee's `?UnionDispatchInfo`; it calls
  `wrapUnionDispatchArgument` on the raw lowered argument and prepares the UNION (`prepareCallArgumentLocal`, the old
  body) as an ordinary argument: `share_value` + retain + post-call release, `move_value`, or as-is for borrow mode.
  All four former callers (direct call, named call, `lowerSingleErrorPipeCall`, `lowerErrorPipeTryStep`) go through
  it; `CallArgumentTypes` is deleted. The union stores a freshly lowered argument as is; a local that is read
  elsewhere too (a borrow-mode argument -- `lowerBorrowArgumentExpr` returns the binding itself -- or a `~>` step's
  piped value, which the catch basin receives) is stored through `emitLocalGet`, so arc_ownership makes it a
  `move_value` at last use and `copy_value` + retain otherwise.
- **Callee known before its arguments.** The named-call symbol resolution moved out of the call lowering into
  `resolveNamedCallSymbol` (same logic, same order of candidates) and runs ahead of argument lowering; the two `~>`
  step paths resolve their call name first. `calleeUnionDispatch(target, resolved_name)` is the lookup.
- **Classification from the registry.** `UnionDispatchInfo.arc_managed` (any variant struct type ARC-managed) is
  computed in `registerUnionDispatch`. `unionDispatchInfoByTypeName` (own map, then the program registry) feeds both
  `isArcManagedZigType`'s synthesized-union branch and the new `localIsArcManagedDispatchUnion`, which
  `isArcManagedLocal` consults (the union has no HIR type; the local's tracked ZigType identifies it and is already
  propagated to share/move/local_get dests). `synthesizedUnionVariants` (saw only the current build's unions) is
  deleted. The share branch of `prepareCallArgumentLocal` shares a local with no usable HIR type when it is such a
  union.
- **Union TCO.** `rewriteTailCalls` descends into `union_switch_return` cases.
- **arc_param_convention: no change needed (verified).** Post-drop IR of a self-recursive union loop (probe, both
  managers): `param_conventions=[.owned, .trivial]`; `struct_init %7; union_init %17 <- %7; ...; release %1 (the
  narrowed payload); tail_call(%17, ...)`. Rule 2 accepts the wrap because the share's source is the `union_init`
  dest, a chain root at its last use; the consume rewriter then moves the union into the tail call, and the callee
  releases its payload at every case exit (each case opens with the narrowed `param_get`; a `Done`-only case gets
  `release` of its trivial payload, a no-op at runtime).
- **elideBorrowedPassThroughShares sees the standard shape (verified).** Under a release policy a borrowed-slot call
  is `union_init %3 <- copy; borrow_value %4 <- %3; call(%4); release %3` (dump of `forward_stock`,
  `-Doptimize=ReleaseSafe`). Under `-Doptimize=Debug` the elision pass does not run by design, so the
  `share_value/retain/call/release` quartet stays.

## Tests added / changed
- src/ir.zig: "a self tail call in a union dispatch case becomes a tail call" (restored); "the union a
  union-dispatched argument is wrapped into owns its payload" (managed union, managed and trivial variant: union
  `.owned`, payload not a share, union shared for the call, callee slot `.borrowed`); "a union of unmanaged struct
  types is passed as the plain value it is" (regression guard, green at base); the per-struct registry test now has
  a managed variant and asserts the caller's union is `.owned` through the registry. Test helper
  `unionDispatchArgumentForTest` (replaces the body of `stepArgumentIsUnionWrappedForTest`).
- test/sum_parameter_dispatch_test.zap (+ fixtures counter.zap, done.zap): 27 tests at 2e2d990f, 34 now (+7):
  - "a self-recursive function over a union parameter runs in constant stack": `run` (Counter/Done, the critic's
    shape) 1e6 deep; `tally_steps` (list-owning Tally) 1e6 deep + a reused value twice; `churn` (a FRESH list-owning
    payload each step, the double-free shape) 1000 deep + reused; `skim` (a clause that never reads the payload it
    owns).
  - "a union-dispatched argument is wrapped without leaking": `devour` (`unique` parameter: move mode), `peek`
    (`borrowed` parameter: borrow mode, the `local_get` path), `drain_bag` (moved argument through a self tail call).
- The saved repro `union_tail_call_fresh_payload_test.zap` passes (copy with its second test cut from 1e6 to 3000
  steps -- see defect 3 -- in tmp/lane-handoff/lane-a-cs55-union-ownership/).

## Red evidence (base = 2e2d990f logic, zap built ReleaseSafe in this worktree; commands = lane-common recipes)
- Suite, manifest, Memory.ARC (first three new union-loop tests): `30 tests, 2 failures (2 crashed -- isolated)`,
  89 assertions: bus error (stack overflow) in `run/2` and `tally_steps/2`.
- Unit `zig build test -Dtest-filter='self tail call in a union dispatch'`: zap module 1 pass, 1 fail -- "expected 2,
  found 0" tail calls.
- Unit `-Dtest-filter='union'` (base logic + every new test): zap module 75 pass, 7 fail (82 total):
  ir "a self tail call in a union dispatch case..." (expected 2, found 0); ir "a per-struct build wraps ..."
  (expected .owned, found .trivial); ctfe GAP-P1-05, "comptime case over a union yields ...", "... nested
  union_switch ..." (result not an int: void), "... in a guard_block ..." (expected 1, found 2);
  and ir "the union ... owns its payload", which in THIS red run failed for a harness reason
  (`TestFunctionNotFound`: I had named the test functions `weigh_bag`/`weigh_leaf`, and symbol mangling doubles
  underscores) -- NOT valid red for its assertion. After the rename it asserts the same `.owned` classification the
  registry test showed red; it was not re-run on base.

## Green evidence (commits above; zap built ReleaseSafe from the same sources)
Unit, `zig build test -Dtest-filter=<f>` with the lane flags and caches. Every run's one failure is the
environment-only `ledger_commit_set_gate_test` ("the ACTIVE commit set is anchored to the BRANCH TIP"), which fails
on any lane branch and is identical in the red runs:
- `union`: 476/483 passed (6 skipped, 1 failed); zap module 82/82.
- `ispatch`: 483/490 (6 skipped, 1 failed).
- `tail`: 448/455 (6 skipped, 1 failed).
- `optional`: 425/432 (6 skipped, 1 failed).
- `arc`: 700/707 (6 skipped, 1 failed).
- `drop`: 454/461 (6 skipped, 1 failed).
- `perceus`: 433/440 (6 skipped, 1 failed).
In each, `grep "^error: '"` shows exactly one failing test, the ledger gate. The `union` run was made on the working
tree just before the commits (src/ir.zig and src/ctfe.zig byte-identical to ffcf32d6); the other six on the
committed tree. Not run: `zig build zir-test` and the full `zig build test` (forbidden to lanes).

Zap suites (`-Doptimize=Debug`, Memory.ARC, concurrency on; flags before the path):
- test/sum_parameter_dispatch_test.zap, manifest: 34 tests / 124 assertions, 0 failures.
- catch_basin_exhaustive_step_test + cross_struct_catch_basin_test, manifest: 6 tests / 11 assertions, 0 failures.
- single-file: catch_basin_test 19/38, struct_test 53/87, union_test 34/57, guard_test 44/45,
  pattern_matching_test 145/154, recursion_test 15/17, function_head_match_test 7/13 (tests/assertions), all 0
  failures. (pattern_matching_test's first run died with "could not publish test artifact to the cache:
  FileNotFound" because I deleted the script cache under it from another shell; rerun alone: green.)
- The double-free repro, single-file ARC concurrency on: 2 tests / 3 assertions, 0 failures.

## Leak checks -- which ones REALLY ran
`assert_no_leaks` detects nothing with runtime concurrency on (and is a no-op under Memory.ARC), so only these are
leak evidence. All `-Dmemory=Memory.Tracking`, runtime concurrency OFF:
1. Single-file probe generated from the suite (`make_single_probe.py`: fixture structs nested, the cross-struct
   Pantry test dropped), `-Doptimize=Debug -Dmemory=Memory.Tracking -Druntime-concurrency=off`:
   33 tests / 119 assertions, 1 failure.
2. The suite in MANIFEST mode with `runtime_concurrency: false` patched into the manifest TREE's copy of build.zap
   (`NOCONC=1 run_manifest.sh`; the repo's build.zap is untouched), `zap test -Dmemory=Memory.Tracking`:
   34 tests / 124 assertions, 1 failure. This is leak-sensitive (it reports the failure below) and covers the
   cross-struct Pantry test, which a single file cannot hold.
3. Single-file probe, `-Doptimize=ReleaseSafe -Dmemory=Memory.Tracking -Druntime-concurrency=off`, with
   `link_count` and its three tests dropped (defect 1 makes the file fail to compile in release modes):
   30 tests / 110 assertions, 0 failures. (Same file, ReleaseSafe, Memory.ARC, concurrency on: 30/110, 0 failures.)
4. Probes (Debug, Tracking, off): union_owned_exit 2 tests / 6 assertions; union_modes 3 / 13; borrowed_tail 3 / 7;
   all 0 failures.
The single failure in 1 and 2 is the OPTIONAL-dispatch test "an optional payload, through self-recursion"
(`link_count(make_links(3), 0)`, leaked 3 allocations / 48 bytes) -- the CS-55 lane's defect 4, unchanged: A/B on a
base binary built from 2e2d990f in this worktree with `optional_temp_chain_leak_probe_test.zap` gives the identical
3 allocations / 48 bytes on base and branch. Every union test is leak-free in 1-4.
NOT leak evidence: the manifest Memory.ARC run, and anything run with concurrency on.

## New defects found (for the ledger)
1. **Release builds reject the optional field borrow-through of 2e2d990f (pre-existing, A/B verified).**
   `fn link_count(link :: Link, count) { link_count(link.next, count + 1) }` beside `link_count(nil, count)`:
   `zap test -Doptimize=ReleaseSafe -Druntime-concurrency=off` fails to compile with
   `arc_verifier: function '...__link__count__2' violates ARC invariant V1: borrowed local must not be released
   within its borrow scope (local %1, instruction .release)` -> `error[Z9102] ... IrFailed`. Same failure with the
   base binary (2e2d990f) and with this branch; `-Doptimize=Debug` compiles and passes. The post-drop-insertion dump
   has no release of %1 (the borrowed narrowed payload), so a pass that only runs under release policies adds it
   after the projection borrow. The cs55-followup lane only ever ran `-Doptimize=Debug`. Repro:
   tmp/lane-handoff/lane-a-cs55-union-ownership/optional_field_tail_release_probe_test.zap. Not fixed here (outside
   this brief). The union shapes of this item were run under ReleaseSafe (leak check 3) and are clean.
2. (carried, unchanged) temporary chain passed to a borrowed optional parameter leaks when another caller reuses its
   chain (keeps the slot `.borrowed`); with only last-use callers the slot is inferred `.owned` and nothing leaks.
   Repro: optional_temp_chain_leak_probe_test.zap.
3. `[x | record.items]` in a loop copies the list every step: the tail is read through a retained copy of the
   parameter (refcount > 1), so cons cannot reuse the buffer. `churn` 1e6 deep ran > 5 minutes at 60% CPU before I
   killed it (the saved repro's "million deep" test; at base it overflowed the stack first, so it never completed
   anywhere). Not a regression; the suite uses 1000 steps. An owned union/struct parameter could move the field out
   instead -- an optimization, not done.
4. Observation, not understood: a self tail call handing a FRESH value to an explicitly `borrowed` parameter has no
   release for it (`tail_call(%fresh)`, callee never releases), for a plain function and a union-dispatched one alike
   (borrowed_tail_probe_test.zap; identical lowering), yet `assert_no_leaks` (Tracking, concurrency off) reports no
   leak for either. I did not establish what balances it, or whether Memory.ARC leaks there.
## Notes for the critic
- `unionDispatchInfoByTypeName` is a linear scan over the union-dispatched groups (own map, then the program
  registry); `isArcManagedLocal` runs it for every local whose tracked ZigType is a `struct_ref`. That matches the
  neighbouring `resolveNominalTypeId` (a linear scan of the whole TypeStore), and the registry is small, but a
  name-keyed index beside the group-keyed map would make it O(1) if the registry grows.
- A named call now resolves its symbol before lowering its arguments, including calls that end up as
  `protocol_dispatch` (the symbol is then unused). Resolution has no diagnostics or side effects besides allocation.
- A share of the wrapped union stamps `local_hir_types[share dest] = UNKNOWN` (the pre-existing behaviour of the
  share path for a source with no HIR type); the union check in `isArcManagedLocal` runs before the HIR lookup, so
  the share dest is classified by its ZigType.
- A borrowed-slot call under `-Doptimize=Debug` is `copy into the union` + `share/retain/call/release` + scope-exit
  release of the union: two retain/release pairs (two clones under clone-on-share) where base had one. Release
  policies elide the share (one pair, as before). Borrowing the payload into the union instead of copying it would
  remove the last pair; not done (it is the trivial-union shape that could not survive a tail jump).

## Cleanup
tmp/lane-cache, lane-gcache, lane-home, lane-install, the manifest trees and the base A/B build are deleted; no
`__manifest-incremental-daemon` with a cwd in this worktree is left. Kept: the two commits, this file and
tmp/lane-handoff/lane-a-cs55-union-ownership/ (probes + the three scripts).

## Next step
Orchestrator: land c684a437 then ffcf32d6. Ledger: P0-07 CS-55 critic item 1 (union half) and item 2 closed;
re-critic BLOCKING (CTFE union_switch) closed; add defect 1 (release-mode V1 on the optional field borrow-through,
pre-existing at 2e2d990f -- it blocks any release build of that shape) as the next Lane A item; carry defects 2-4.
