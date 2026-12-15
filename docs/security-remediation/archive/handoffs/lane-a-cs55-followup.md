# Lane A (spine) handoff -- P0-07 CS-55 follow-up (critic fixes)

Program: P0-07. Item: cs55-followup (critic: tmp/scratch/tv/critic-cs55.txt).
Branch: `lane-a-cs55-followup` (based on `c57b99dd`). Commit: `1a2f0eb8` (wip: per the escalation rule).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-acd99159f0d28357e

STATUS: ESCALATED. The blocking item is done for OPTIONAL dispatch only.
Union-dispatch TCO is NOT enabled: enabling it is a memory-safety regression
(double free under the default Memory.ARC manager, demonstrated below) until
the union wrap owns its payload -- critic item 2, which turns out to be a
prerequisite of union TCO, not a non-blocking extra. Items 3, 4, 5 are done;
item 6 is tested; item 2 is designed (below) but not implemented.

EVIDENCE: see "Red evidence" / "Green evidence" (filled at the end of the run).

## What changed

### 1. TCO in sum-dispatch branches (BLOCKING) -- optional dispatch only
- `ir.zig rewriteTailCalls` descends into both `optional_dispatch` branches
  (as it does into `guard_block`): a self-call in tail position there becomes
  a `tail_call`; the loop head re-runs the dispatch. `union_switch_return`
  cases are deliberately NOT descended (comment at the optional arm says why).
- `arc_ownership`: the self-tail borrow-through now covers a FIELD PROJECTION
  of a `.borrowed` parameter (`link_count(link.next, n + 1)`,
  `walk(tree.left.right, d)`), the root of the leak the CS-55 lane hit.
  `resolveSelfTailBorrowedProjections` (run by
  `collectSelfTailBorrowThroughInfo`, which now takes the use summary) walks
  each self-tail argument in a `.borrowed` slot back through `field_get`s to a
  `.borrowed` parameter local -- directly or through `local_get` /
  `borrow_value` aliases -- requiring every intermediate local to be read only
  by the next step. The chain's `field_get` dests become borrows (the
  extraction retain after the read is stripped, ownership `.borrowed`), and
  the parameter alias the first field is read through becomes a
  `borrow_value` (`shouldBorrowThroughSelfTailArg` returns true for it): the
  ordinary lowering COPIES that alias (field_get's object is a non-borrow
  use), and under clone-on-share a borrowed field of a copy would dangle once
  the copy's scope-exit release runs ahead of the jump.
  Measured IR before the fix (TCO on, Tracking): `copy_value %4 <- %1;
  retain %4; field_get %3 <- %4.next; retain %3; ...; release %4;
  tail_call(%3, %6)` -- %3's retain could never be released.

### 2. Wrapped union local ARC classification (non-blocking per critic) -- NOT DONE, see "Escalation"

### 3. Synthesized union names carry the arity
`unionDispatchTypeName` = `groupSymbolName(group, null, prefix) ++ "_Union"`
(`Test__f__1_Union`, a local group's `__local_<id>` included). Before, two
union-dispatched groups `f/1` and `f/2` both synthesized `Test__f_Union`.

### 4. Union-dispatch registry computed once per program
- `IrBuilder.program_union_dispatches: ?*const AutoHashMap(FunctionId,
  UnionDispatchInfo)`; `unionDispatchInfo(group_id)` reads this build's own
  map, then the program registry; `wrapUnionDispatchArgument` and
  `registerUnionDispatch` (idempotence) go through it.
- `registerProgramUnionDispatches()` is pub, takes no program, and iterates
  `function_groups_by_id` (filled by `registerProgramFunctionNames`), using the
  struct prefix stored there: the per-build `structNameToPrefix` allocation
  (the leak) is gone. `buildProgram` runs it only when no registry is handed
  in (single-program builds, unit tests).
- compiler.zig: the `try_variant_scan` builder (already one per program) runs
  `registerProgramUnionDispatches()` after `registerProgramFunctionNames`, and
  `compileHirToIr` -> `runIrLoweringWithTryIdSeed` pass
  `&try_variant_scan.union_dispatch_map` to every per-struct build (the
  `requested_try_variants` pattern). Nested (local) groups are still
  registered by `buildFunctionGroup` into the build's own map.

### 5. Dead fields removed, every consumer updated
`OptionalDispatch.nil_result` / `.struct_result` and `UnionCase.return_value`
(always null: every dispatch branch / union case ends in its own terminator,
every `union_switch` prong yields through `case_break`) are deleted with every
consumer: ir.zig (defs, clone, builders, docs), zir_builder (emitter
`ret`-after-branch paths; `emitUnionSwitchReturn` / `emitOptionalDispatch`
docs; the union_switch prong now passes `null`), arc_drop_insertion
(union_switch_return arm-retain + implicit-return path deleted -- it now goes
through `ir.mapChildStreams` like `optional_dispatch`), arc_liveness
(return-source recording, `forEachArmResult`, the union_switch_return
return-arm snapshot, the stale optional_dispatch comments, docs), arc_verifier
(return-value check, V8 arm-end checks), arc_ownership (BorrowedResultPromoter
arms), arc_param_convention, contification_rewrite, compiler.zig IR dump,
ctfe (hash, dispatch execution, union_switch prongs), lambda_sets,
generalized_escape, interprocedural, region_solver, receive_reset,
uniqueness_fixpoint, perceus (the payload-returned exemption) and the test
fixtures. Stale header fixed: ir.zig "audit ir-1--05" now says only the
integer-literal switch_return fast path bails on guards.
- CTFE: a dispatch branch that runs off its end is now an error (malformed IR)
  instead of returning void, and a `union_switch` prong now yields its
  `case_break` value (`execUnionSwitchProng`). Before, the prong loop ignored
  `.broke` and then wrote `return_value`-or-void into `dest`, i.e. every
  comptime `union_switch` prong value was `void` (pre-existing CTFE defect,
  exposed by removing the dead read; new ctfe test "comptime union_switch
  yields the matched prong's case_break value").

### 6. Cross-struct and function-reference union dispatch
Suite tests: `SumParameterDispatchTest.Pantry.stock/1` (union-dispatched,
fixture struct) called from the test struct with temporaries and a reused bag,
plus `Pantry.restock` forwarding; `&heft/1(...)` (static reference call) and
`apply_to_leaf(&heft/1, leaf)` (a callback value). Result: (filled below).
Out of scope, recorded: a callback whose declared type is a LATER clause's
signature (`apply_to_bag(&heft/1, bag)` with `fn(Bag) -> i64`) is rejected by
the TYPE CHECKER ("argument 1 expects callable `fn(Bag) -> i64`, got callable
`fn(Leaf) -> i64`"): a multi-clause function reference has its first clause's
callable type. Storing a function value in a variable is "dynamic Function
dispatch is not supported". Neither reaches ZIR; both are type-system scope.

## Escalation: union-dispatch TCO needs item 2 first

With `rewriteTailCalls` descending into `union_switch_return` (built and run
on this branch, then removed), this program crashes under Memory.ARC and
passes at base:

    fn churn(tally :: Tally, steps) if tally.n > 0 {
      churn(%Tally{n: tally.n - 1, items: [tally.n | tally.items]}, steps + 1) }
    fn churn(tally :: Tally, steps) { churn(%Done{...}, steps) }
    fn churn(done :: Done, _steps) { done.steps }

    ** (runtime_error) reached unreachable code
      manager.slabFreeSlot (src/memory/arc/manager.zig:971) <- arcDeallocate
      <- List(i64).bufferFreeDeep <- arcRelease <- releaseFieldChildAny ...

Repro: tmp/lane-handoff/lane-a-cs55-followup/union_tail_call_fresh_payload_test.zap
(single-file, `-Druntime-concurrency=on`). The post-drop IR of the guarded
case (union TCO on) shows why:

    struct_init %7 = Tally{n: %8, items: %12}
    share_value %14 <- %7 ; retain %14
    union_init  %18 <- %14            // the wrapped argument (trivial)
    release %14 ; ... ; release %7    // payload owners released ...
    tail_call churn(%18, %15)         // ... ahead of the jump

`wrapUnionDispatchArgument` wraps the already-prepared (shared) argument, so
the union local is `.trivial` and owns nothing; the payload is kept alive only
by the share dest and its source, whose releases the call used to run AFTER
the call returned. A tail call has no "after": the releases move ahead of the
jump and the next iteration reads a freed payload. With only borrowed fields
in the payload it happens to survive under ARC (the ancestor still holds the
cells), which is why the critic's Counter/Done shape and the suite's `stock`
cases do not show it; under clone-on-share the payload is a freed clone
either way.

### Item 2 design (the prerequisite)
Wrap BEFORE preparing the argument, so the union is an ordinary owned
argument:
1. At every call into a union-dispatched group (direct, named, both `~>` step
   paths -- the four `wrapUnionDispatchArgument` callers), emit
   `union_init W <- arg` on the RAW lowered argument, ahead of
   `prepareCallArgument`, and prepare W as the call argument (share +
   post-call release, or move), instead of wrapping the prepared share dest.
   `union_init` is already an aggregate-store (consume) position in
   arc_ownership/arc_liveness, so the argument's `local_get` lowers to
   `move_value` at last use and `copy_value` + retain otherwise.
2. Classify W: a construction-site set (the `boxed_existential_locals`
   precedent) consulted by `isArcManagedLocal`, filled with W when the
   callee's union is ARC-managed. The registry needs that fact for unions
   another struct synthesizes: add `arc_managed: bool` to `UnionDispatchInfo`
   (any variant's struct type ARC-managed, computed at registration), and let
   `isArcManagedZigType`'s synthesized-union branch read it instead of
   `synthesizedUnionVariants` (which only sees this build's own unions).
3. Then `elideBorrowedPassThroughShares` sees the standard
   `share_value S <- W; retain S; call(.., S, ..); release S` shape directly
   (today it cannot: the share dest feeds `union_init`, not the call -- not
   fixable without step 1).
4. Union TCO: with W owned, a self tail call moves W; arc_param_convention's
   self-recursion rule should then promote the union slot to `.owned` as it
   does for `spin`/`drain_tally` (verify: rule 2 must accept a `union_init`
   dest at last use), and the owned payload is released at every branch exit
   by the existing drop machinery. Then re-add the `union_switch_return` arm
   to `rewriteTailCalls` and the tests saved in
   tmp/lane-handoff/lane-a-cs55-followup/ (union_tail_call_ir_test.zig,
   union_tail_call_functions.zap.txt = the critic's Counter/Done and a
   list-owning Tally loop, union_tail_call_fresh_payload_test.zap).
Verification must use a leak-SENSITIVE configuration (next section).

## New defects found (record in the ledger)
1. assert_no_leaks is BLIND under runtime concurrency ON. A block that keeps
   9 allocations live past its end PASSES with `-Druntime-concurrency=on` and
   FAILS (correctly, "leaked: 9 allocation(s), 144 bytes") with `=off`, same
   binary, same file (repro:
   tmp/lane-handoff/lane-a-cs55-followup/assert_no_leaks_concurrency_probe_test.zap).
   Manifest mode builds with `runtime_concurrency: true` (build.zap), so every
   manifest-mode Tracking `assert_no_leaks` result -- including the CS-55
   lane's sum-suite evidence -- proved nothing about leaks. Explains the CS-55
   handoff's defect 4 (manifest "survivors" vs single-file 0). Likely root:
   per-process memory managers; `Memory.live_allocation_count` reads a manager
   the test process does not allocate from. All leak evidence below uses
   `-Dmemory=Memory.Tracking -Druntime-concurrency=off`.
2. Tail-recursive accumulation of a recursive struct leaks under Tracking at
   base: `build_links(count, links) -> build_links(count - 1, %Link{value:
   count, next: links})` (the borrowed `links` stored into a struct field)
   leaks 9 allocations for 3 links (clone-on-share `cloneEagerChildValue` via
   `shareAnyPersistent`), and is O(n^2) clones. Same probe as defect 1.
3. Union-dispatch TCO memory-safety hazard (the escalation above): not
   introduced on this branch (union TCO stays off), but it is what item 2 must
   fix before union TCO can land.
4. A multi-clause function reference has its first clause's callable type
   (item 6 note): `fn(Bag) -> i64` callbacks of a union-dispatched function
   are rejected by the checker.
5. Type-only overload groups (clauses differing only in parameter types, no
   pattern/guard) never reach union dispatch: each call resolves to one clause
   entrypoint statically (`isTypeOnlyOverloadGroup`). Not a defect, but
   several critic/brief shapes (e.g. a bare `stock(bag :: Bag)` /
   `stock(shelf :: Shelf)` pair) never exercise union dispatch; the suite's
   union groups now each carry a pattern or guard clause.

## Tests added / changed
- test/sum_parameter_dispatch_test.zap (+ fixtures tally, twig, fork, pantry):
  - "a self-recursive function over an optional parameter runs in constant
    stack": `count_down_to_nil` 1e6 deep (i64 payload), `drain_tally` 1e6 deep
    (struct payload owning a list) plus a reused value called twice,
    `grow_tally` (a struct owning a FRESH list each step; 1000 deep under both
    managers, O(n^2) clones under clone-on-share), `link_count` over a 20-link
    chain borrowed twice (the field-borrow-through shape; 20 because the
    non-tail `make_links` builder overflows a concurrency fiber stack at 1000).
  - "a union-dispatched argument is wrapped without leaking": a self-call
    passing a field of the borrowed union payload (`last_twig(fork.right)`),
    repeated calls with one value, forwarding (`forward_stock`), a fixture
    struct's union-dispatched `Pantry.stock` called with temporaries and a
    reused bag + `Pantry.restock` forwarding (cross-struct), a self-recursive
    union tree walk (`tree_items`), a trivial variant beside a managed one
    (`heft` Leaf + Bag), `&heft/1(...)` and `apply_to_leaf(&heft/1, leaf)`.
  - "groups of one name at different arities": `measure/1` over Leaf/Node and
    `measure/2` over Leaf/Bag.
  Every union group carries a pattern or guard clause (type-only groups never
  union-dispatch).
- src/ir.zig: "a self tail call in either branch of an optional dispatch
  becomes a tail call"; "a self-call outside tail position in a union
  dispatch case stays a call"; "union-dispatched groups of one name at
  different arities each get their own union"; "a per-struct build wraps
  union dispatch arguments from the program's registry without building its
  own".
- src/arc_ownership.zig: "a field of a borrowed parameter passed to the
  function's own tail call is a borrow"; "a field of a field of ... is a
  borrow"; "a field of a borrowed parameter read again besides the tail call
  keeps its retain".
- src/ctfe.zig: "comptime union_switch yields the matched prong's case_break
  value"; GAP-P1-05 / GAP-P1-06 / arc_liveness / generalized_escape /
  perceus / receive_reset fixtures moved off the deleted fields (prong values
  via `case_break`, branch values via `ret`); the arc_liveness
  "union_switch_return ... return_source_locals" test now returns through
  each case's own `ret`.
- Saved for the union-TCO follow-up (NOT in the tree):
  tmp/lane-handoff/lane-a-cs55-followup/union_tail_call_ir_test.zig,
  union_tail_call_functions.zap.txt (critic Counter/Done + Tally loops, 1e6),
  union_tail_call_fresh_payload_test.zap (the double-free repro).

## Red evidence (base = c57b99dd, built ReleaseSafe in this worktree)
Commands: lane-common recipes; manifest tree tmp/msum (src, lib, build.zap,
zap.lock, test/{suite, fixture dir, test_runner.zap}); flags before the path.
- Suite, manifest, base, first revision of the new tests: ARC 28 tests / 4
  crashed (bus error = stack overflow in `run`, `drain_tally`,
  `tally_steps`, `count_down_to_nil`); Tracking 28 / 5 crashed (the same four
  + the 1000-link walk timing out, SIGALRM).
- Suite, manifest, base, final revision: does not compile -- `arc_verifier:
  function 'SumParameterDispatchTest__measure__2' violates ARC invariant V11:
  local %11 appears as source of .copy_value but local_ownership classifies
  it as .trivial` -> IrFailed: the arity collision (both groups synthesized
  `SumParameterDispatchTest__measure_Union`, so measure/2's Bag payload was
  classified through measure/1's Leaf/Node union).
- Unit, base code + new tests (snapshot), `-Dtest-filter='self tail call'`:
  ir 2 pass / 2 fail (both optional+union TCO tests: "expected 2, found 0"
  tail_calls); `-Dtest-filter='tail call'`: 10 pass / 4 fail (the two TCO
  tests and the two arc_ownership borrow tests: alias %4 is a copy, not a
  borrow; the "read again" negative test passes at base, as it must).
  `-Dtest-filter="program's registry"`: compile error (no
  `program_union_dispatches` / no-arg `registerProgramUnionDispatches`).
- Union TCO double free (enabled, then removed): see Escalation.

## Green evidence (branch working tree = the commit; zap built ReleaseSafe from it)
- test/sum_parameter_dispatch_test.zap, manifest (tmp/msum, fresh tree cache
  per run, runs in one tree strictly sequential -- concurrent runs in one tree
  race on its zap-out/.zap-cache and report "0 tests" / "error.InvalidExe"):
  - Memory.ARC: 27 tests / 97 assertions, 0 failures.
  - `-Dmemory=Memory.Tracking` (manifest = concurrency ON): every test passes
    (27 dots), but the `zap test` wrapper prints "0 tests, 0 failures" because
    the child's deinit report is 2,006,336 `LEAK:` lines; the same binary run
    directly (`zap-out/bin/zap_test`): 27 tests / 97 assertions, 0 failures.
    The survivors are the pre-existing concurrency-ON class: a 1000-step
    `drain_tally` probe leaves 2002 survivors on base AND branch alike
    (tmp probe, single-file, `-Dmemory=Memory.Tracking -Druntime-concurrency=on`),
    so `drain_tally(1e6)` accounts for ~2e6 of them.
  - `-Dmemory=Memory.Tracking -Druntime-concurrency=off` (leak-SENSITIVE):
    27 tests / 97 assertions, 1 failure: "an owned payload is released on
    every exit - an optional payload, through self-recursion", leaked 3
    allocations / 48 bytes = the TEMPORARY chain in
    `link_count(make_links(3), 0)`. Pre-existing and unchanged: a single-file
    probe of exactly that call fails identically on base and branch ("leaked:
    3 allocation(s), 48 bytes"), while the reused-chain walk passes on both.
    This is the CS-55 handoff's defect 4 (temporaries passed to borrowed
    parameters), which its concurrency-ON evidence could not see.
- catch_basin_exhaustive_step_test + cross_struct_catch_basin_test, manifest:
  ARC 6 tests / 11 assertions, 0 failures; Tracking 6 / 11, 0 failures (base
  identical).
- Single-file, `-Doptimize=Debug -Druntime-concurrency=on`, Memory.ARC, all 0
  failures: catch_basin_test 19/38, function_head_match_test 7/13,
  guard_test 44/45 (also Tracking: 44/45, base identical),
  pattern_matching_test 145/154, recursion_test 15/17, struct_test 49/81,
  union_test 34/57 (tests/assertions).
- Unit, `zig build test -Dtest-filter=<f>` with the lane flags and caches
  (each run's only failure is the pre-existing, environment-only
  `ledger_commit_set_gate_test` "ACTIVE commit set is anchored to the BRANCH
  TIP", identical to the CS-55 lane's runs): tail 442/448, union 461/467,
  optional 420/426, arc 695/701, drop 449/455, perceus 428/434 (5 skipped
  each); ispatch 476/482 (rerun after fixing a parse error in the new "outside tail position" test fixture; the first run was 475/482 with that test failing to parse).
- IR after the fix (single-file probe, Tracking): the walk's payload branch is
  `param_get %1; borrow_value %4 <- %1; field_get %3 <- %4.next;
  borrow_value %7 <- %0; ...; tail_call(%3, %6)` -- no retain, no release.
- Optional-dispatch TCO with a fresh owned payload (`grow_tally` shape, a
  reused external argument keeping the slot `.borrowed`) and `drain_tally`
  (slot inferred `.owned`): no crash under ARC, no leak under sensitive
  Tracking (probes, single-file).

## Next step
Orchestrator: decide on the split. This branch is landable as-is (optional
TCO + field borrow-through, items 3/4/5, item-6 tests) -- the
union-dispatch TCO half of the blocking item is the follow-up, gated on item
2's ownership redesign above, with the saved red tests. Ledger: add defects
1, 2, 4 (above) and the union-TCO hazard as the follow-up's repro; P0-07
CS-55 critic items 3, 4, 5, 6 closed, 1 partially (optional), 2 open.
