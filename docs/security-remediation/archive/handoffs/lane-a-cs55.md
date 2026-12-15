# Lane A (spine) handoff -- P0-07 CS-55: sum-parameter dispatch selects the branch, then decides among that branch's clauses

Program: P0-07. Repros: P0-07-REPRO-SUM-PARAMETER-DISPATCH (absorbs CD-11, CD-12) and
P0-07-REPRO-UNION-DISPATCH-FIELD-BINDINGS. Branch: `lane-a-cs55` (based on `ba1b8172`).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a07d80a02934d36de

STATUS: done on the branch. Commits: `a1a57d8f` (implementation + tests), `f0566cc8`
(pre-pass skips single-clause groups; semantics-neutral, re-verified: sum suite 15/50,
catch_basin_test 19/38, union_test 34/57 on a fresh build), then this handoff.
Ready for the orchestrator's full unit run, 166-suite regression and critic.

## Design as built

### One classifier (`groupDispatch`, `groupCallCanFailToMatch`)
- `canOptionalDispatch` accepts any parameter whose clauses take nil (the `nil` literal or a
  nil-typed binding) or one payload type, in any number and order, with guards, patterns on
  other parameters and any payload pattern. The guard / other-parameter rejections are gone.
- `unionDispatchTypeNames` accepts any parameter whose clauses all take struct types, at
  least two distinct ones, several clauses per type allowed, with guards and any patterns.
  Variant names come from ONE source, `unionDispatchVariantName` -- the struct type the
  parameter declares (the TypeStore struct name, which is also what call-site wrapping and
  `typeIdToZigTypeWithStore` use) -- never from the pattern's spelling.
- `groupCallCanFailToMatch`: optional and union are "can fail" exactly when some branch
  (nil / payload / one per variant) has no clause that accepts every value of the branch's
  type without a guard (`sumDispatchCanFailToMatch`, `clauseCanFailToMatchAfterNilColumn`:
  the nil literal at the dispatch column is total inside the nil branch).

### Lowering (`lowerGroupDispatch` -> `lowerSumDispatchBranch` -> `lowerClauseDecisionTree`)
- The sum-dispatch parameter gets no entry local (`emitCanonicalParamLocals` skips it for
  `optional_variant` AND `union_variant`).
- `optional_dispatch`: splits on is-null. Each branch (`lowerSumDispatchBranch`) opens with
  the parameter's local for the branch -- a `param_get` of the parameter in the payload branch
  (typed `T`; the dispatch narrows it to the payload), `const_nil` in the nil branch -- makes
  it `current_param_locals[k]`, then runs a decision tree over ONLY that branch's clauses
  (`sumDispatchBranchClauses`, source order) whose scrutinee for column k is that local. In
  the nil branch the `nil` literal at column k becomes a wildcard; a `x :: nil` binding binds
  the nil local. Each tree ends in `clauseNoMatchInstruction()`. `nil_result` /
  `struct_result` are null (every branch ends in a terminator).
- `union_switch_return`: one case per variant (first-appearance order), each case a branch
  with the variant's struct as the narrowed parameter, same helper. Cases carry no
  `field_bindings` and no `return_value`; the per-case named-field binding path is deleted
  (IR builder, ZIR emitter, CTFE). The synthesized union has exactly one variant per case,
  so the switch is exhaustive: no missing-variant fallthrough exists.
- The general decision tree (fallback) goes through the same `lowerClauseDecisionTree`.
- `payload_local` is allocated before the trees now. Verified: `maxBindingLocalForClauses`
  reserves every HIR-allocated local of every clause body (`local_set`, case-arm bindings,
  match decisions, ...; Phase E.5 Gap 3), so the old "allocate AFTER the bodies" comment no
  longer applies. Covered by the IR test "optional dispatch's payload local is distinct from
  every local a clause body assigns".

### Payload local representation (deviation from the brief, with reason)
The brief suggested teaching every ARC consumer a new definition (as for
`optional_dispatch.payload_local`). Built instead: the payload is defined by an ordinary
`param_get` of the dispatched parameter at the start of the branch, and the dispatch narrows
`param_get(k)` to the payload while the branch runs (ZIR `ZirDriver.narrowed_param`, CTFE
`Frame.narrowed_param`). HEAD already relied on that narrowing for every raw `param_get` in
the struct arm (by overwriting `param_refs`, which a loopified function's slot loads
bypassed); this makes it the single mechanism, loopification included. Reason: the ARC pipeline's
parameter-rooted analyses (`refineParamGetOwnership`, param alias groups, borrowed-param
release suppression, `arc_param_convention`'s param-rooted chains, the #302
`specializeRecursiveOwnershipVariants` recursive-descent detection) all key on `param_get`
dests; a payload defined any other way would silently fall out of all of them (owned
payloads unreleased, borrowed payloads double-released, #302 leak back). With a `param_get`
dest the payload is an ordinary parameter local to every pass. Consequences:
- `OptionalDispatch.payload_local` is DELETED (it was an unread def). Consumers updated:
  arc_liveness collectDefs, region_solver, receive_reset, contification, ctfe (hash, scan,
  exec), compiler IR dump, perceus (deconstruction site + drop spec now read the branch's
  `param_get` dest via `optionalDispatchPayloadLocal`), test fixtures in arc_verifier /
  arc_ownership / perceus. The arc_ownership test "refuses optional_dispatch payload_local
  reuse of share dest" was deleted: its subject (a second definition of the local by the
  dispatch) no longer exists.
- ARC: `optionalDispatchPayloadRelease` (ONE end-of-arm release, lost after the arm's
  terminators) and its fast-path exception are DELETED. An `.owned` payload is now released
  by the standard drop machinery at every return-equivalent exit of the branch (`ret`,
  `match_error_return`, `tail_call`; `arc_liveness.isReturnEquivalentTerminator`), and a
  returned/moved payload is not released (standard move tracking). `match_fail` aborts and
  is not return-equivalent, so nothing is released there (unchanged rule for every function).
- A synthesized dispatch union has no TypeStore entry, so `isArcManagedZigType` now reads its
  variants (`synthesizedUnionVariants`): the union parameter's convention is `.borrowed` /
  `.owned` when any variant is ARC-managed (it was `.trivial`, which made the payload local
  `.trivial` and tripped ARC verifier V11).
- `rewriteTailCalls` still does NOT recurse into `optional_dispatch` branches or
  `union_switch_return` cases (unchanged from the base: a self-call there stays `call` +
  `ret`). Tried and reverted: rewriting them exposes a pre-existing ARC gap -- a self tail
  call passing a field extracted from a BORROWED parameter (`link_count(link.next, n + 1)`)
  hands a retained (Tracking: cloned) value to a borrowed slot with no post-call position;
  `arc_ownership.shouldBorrowThroughSelfTailArg` covers only the parameter itself, not field
  descent. Measured: 3 Tracking survivors for `link_count(make_links(3), 0)` with the rewrite,
  0 without it and 0 at the base commit. Recorded as a new defect; no tail_call therefore
  occurs in a sum-dispatch branch today (the drop machinery would release at one, as at every
  `tail_call`).

### Variant-name seam (root fix)
`hir.zig` compiled a struct pattern's type name as `sp.struct_name.parts[0]`, so
`%X.Leaf{}` and `%X.Node{}` both named `X`: union dispatch saw a "duplicate" type, rejected
the group, and the decision tree (no struct-type test) extracted every clause's fields from
every argument -> "no field named 'value' in struct 'X_Leaf'". The pattern now carries its
full dotted name (`internDottedStructName`, as struct literals do); single-segment names are
unchanged. Struct bindings' `struct_type` inherit the fix.

### Step arguments
`wrapUnionDispatchArgument` (one helper, `CallArgumentTypes` for the piped-value offset) wraps
the dispatch argument into the callee's union for ordinary named calls, `lowerSingleErrorPipeCall`
and `lowerErrorPipeTryStep`. The inline copy in `lowerExpr` is gone.

### Union call-site wrapping (root fix, found while making union dispatch work)
`union_dispatch_map` was filled only AFTER the callee's body was built and was consulted
only by named calls. Same-struct calls are `.direct` HIR targets, so every direct call, every
call placed ahead of its callee (Zest test bodies precede the functions they test), and every
self-recursive call passed the bare struct to the union parameter ("expected type
'X__f_Union', found 'X_Leaf'"). Now `registerProgramUnionDispatches` registers every
union-dispatched group of the (whole) name program before any body is lowered (and
`buildFunctionGroup` registers a nested group before its body), keyed by group id; direct
calls, named calls (`calleeGroupId` maps the resolved symbol to its group) and both step
paths wrap through `wrapUnionDispatchArgument`. The old registration also took the FIRST
struct-typed parameter as the union -- wrong when an earlier parameter is a struct.

### union_switch_return emission (root fix)
The innermost `else` of the variant chain was an empty, falling-through body. A function
whose cases all `ret` has no fall-through return (`has_explicit_return`), so Sema walked off
the end of the body (`index out of bounds` in `analyzeBodyInner`). The chain is exhaustive by
construction, so the innermost else is now `unreachable`.

## Integer literal to an optional parameter: a SEPARATE defect (recorded, not fixed)
`zir_builder.emitOptionalParam` lowers every optional parameter whose payload is not a struct
to `anytype`, so a bare literal (or any non-optional value) instantiates the function at the
argument's own type and its null test / payload unwrap reject it. Proven independent of
dispatch: a single-clause `fn describe_count(count :: i64 | nil)` called as
`describe_count(7)` fails the same way ("comparison of 'comptime_int' with null"); an
optional-dispatched `seven_or_other(7)` fails "expected optional type, found 'comptime_int'"
(the base red log's three such errors). Same root cause as
P0-07-REPRO-STRING-LITERAL-TO-OPTIONAL-PARAM (`*const [N:0]u8` into the `anytype` param).
Proposed id: P0-07-REPRO-INT-LITERAL-TO-OPTIONAL-PARAM. Repro:
tmp/lane-handoff/lane-a-cs55/int_literal_to_optional_param_test.zap (single file). The red
suite's literal-argument assertions were changed to `i64 | nil` arguments (`maybe_number`),
with a comment pointing at this record; every clause-pattern literal stays.

## Tests added
- test/sum_parameter_dispatch_test.zap (+ fixtures leaf, node, bag, shelf, link): the brief's red
  suite, extended -- several clauses of one struct type with a guard, a pattern on another
  parameter, a guarded nil clause, a nil-typed binding, and four `assert_no_leaks` cases for
  owned payloads (optional list payload on a clause return and on the `~>` basin, a recursive
  optional payload through self-recursion, a borrowed one called twice, a union payload owning a
  list / map on a clause return and on the basin). 15 tests, 50 assertions.
- src/ir.zig unit tests (P0-07 CS-55 block): classifier facts (optional with literal + binding,
  with literal + guard, guarded nil clause, other-parameter patterns; union with guard, literal
  field, several clauses per type, dotted names) and lowering shapes (both payload clauses kept
  and checked, guard + no-match at the branch end, payload local defined once by the branch's
  `param_get`, union cases binding their payload and checking a struct sub-pattern, step and
  ahead-of-callee call wrapping into the union). Two older tests that asserted the REMOVED
  rejection of guarded optional/union groups were replaced by facts tests.
- Extended decision-tree-narrowing repro: tmp/lane-handoff/lane-a-cs55/nil_guarded_decision_tree_test.zap
  (copy over tmp/analysis/try-variant-coverage-2026-09-25/repro/; the lane cannot write there).

## Red evidence
- Suite, base `ba1b8172`, manifest mode: 11 compilation errors, identical to
  tmp/scratch/briefs/cs55/red-c55ff197.log (tmp/red-ba1b8172.log in the lane worktree).
- Unit, base code + new tests, `-Dtest-filter=dispatch`: 72 pass / 8 fail -- every new
  classifier/lowering test red for the expected reason (`.decision_tree` instead of
  `.optional_variant`/`.union_variant`, 0 instead of 2 payload rets, missing payload binding).
- Extended nil repro, base compiler: 2 compile errors ("expected type 'i64', found '?i64'").

## Green evidence (commit a1a57d8f, zap built ReleaseSafe from the lane worktree)
Commands: the lane-common recipes verbatim -- `zig build ... install` (ReleaseSafe, lane caches),
`zap test test/<suite>.zap -Doptimize=Debug [-Dmemory=Memory.Tracking]` with HOME /
XDG_CACHE_HOME / ZAP_ZIG_LIB_DIR / ZAP_LIB_DIR set (one HOME per parallel run,
ZAP_NO_MANIFEST_DAEMON=1), manifest mode for fixture suites (tree = src/ lib/ build.zap
zap.lock + test/ holding the suite, its fixture dir and test_runner.zap; `zap test` with no
path), and `zig build test -Dtest-filter='<filter>'` with the lane -D flags.
- sum_parameter_dispatch_test, manifest, default manager: 15 tests / 50 assertions, 0 failures.
- same, `-Dmemory=Memory.Tracking`: 15 / 50, 0 failures (deinit survivors: see below).
- same suite as one file with inlined fixtures, Tracking: 15 / 50, 0 failures, 0 survivors.
- The brief's ORIGINAL red file (literal arguments) with the new compiler: 11 errors -> 5,
  all "expected optional type, found 'comptime_int'" (the separate literal gap above).
- catch_basin_exhaustive_step_test + cross_struct_catch_basin_test (manifest): 6 tests, 0 failures.
- Non-manifest, default AND Tracking, all 0 failures, 0 survivors: catch_basin_test 19/38,
  function_head_match_test 7/13, struct_test 41/68, union_test 34/57, guard_test 44/45,
  pattern_matching_test 145/154, pattern_binary_exact_frame_test 4/20,
  catch_basin_step_binding_test 9/20 (tests/assertions). lib/zest/runner.zap's four
  `fn x(nil)` functions compile in every one of these runs.
- Extended nil repro: 4 tests / 11 assertions, 0 failures.
- Zig unit filters (each run: every test passes except the pre-existing, environment-only
  `ledger_commit_set_gate_test` "ACTIVE commit set is anchored to the BRANCH TIP" failure, which
  fails identically on the untouched base -- it checks the campaign ledger's commit set against
  the tip): ispatch 450/454, ZirDriver 403/407, union 436/440, optional 398/402,
  fail to match 381/385, try variant 369/373, drop 428/432, arc 671/675 (3 skipped each).
  Re-run on the committed code (a1a57d8f, every new test included): ispatch 451/455,
  fail to match 381/385, wraps 372/376 -- again only the ledger-gate test fails.
- The full module unit run harness (.scratchpad/verify-task475-layer.py) hardcodes the main
  checkout as its repository and writes under it, so it cannot run from the lane worktree;
  left to the orchestrator as planned.

## Memory.Tracking survivors (base vs new, measured with a base build of ba1b8172)
Manifest-mode Tracking runs report deinit survivors for TEMPORARIES passed to borrowed
parameters -- identically on the base compiler, so they are pre-existing and not CS-55's:
- struct_test (manifest, Tracking): base 10 survivors, new 10, same sizes (6x344, 4x72).
- probe `count_items(maybe_items(3))` (optional list temp): base 3, new 3.
- probe `bag_len(make_bag(3))` + `(1)` (struct owning a list, single clause, NO dispatch):
  base 6; `shelf_size(make_shelf())` (struct owning a map): base 3.
- The sum suite's 23 manifest-mode survivors are exactly these shapes (optional list temps 6,
  Bag/Shelf temps 17); the single-file run of the same suite reports 0, as do the base and new
  single-file runs of the same probes.
- The tail-call experiment (reverted, see above) was the one CS-55-caused difference: 3
  survivors for `link_count(make_links(3), 0)`; 0 without it and 0 at base.

## New defects found (record in the ledger)
1. P0-07-REPRO-INT-LITERAL-TO-OPTIONAL-PARAM (proposed): see the section above; repro
   int_literal_to_optional_param_test.zap. Same root cause as
   P0-07-REPRO-STRING-LITERAL-TO-OPTIONAL-PARAM (`emitOptionalParam` -> `anytype`).
2. Self tail call passing a field of a BORROWED parameter leaks under Tracking once the call is a
   `tail_call` (`shouldBorrowThroughSelfTailArg` covers only the parameter itself). Latent
   wherever a self tail call descends a borrowed recursive struct; blocks TCO in sum-dispatch
   branches (kept off).
3. Tail-recursive walk of a borrowed chain in a `case` arm SEGFAULTS under Tracking, base and
   new alike: `fn case_count(link :: Link | nil, n) { case link { nil -> n; present ->
   case_count(present.next, n + 1) } }` called twice on one chain -> crash in
   `freeAnyNonRefcountedImpl` from `case_count`. Probe: tmp/leakprobe in the lane worktree
   (deleted at cleanup; the shape above is the whole repro).
4. Manifest-mode Tracking survivors for temporaries passed to borrowed parameters (optional
   list, struct owning a list or map), pre-existing (numbers above). Either the Tracking gate
   does not cover these shapes or manifest-mode accounting differs from single-file runs;
   needs its own investigation.
5. Pre-existing, fixed here (they blocked union dispatch, so in scope): union_switch_return's
   fall-through innermost else (Sema index-out-of-bounds panic for any union-dispatched
   function), union call-site wrapping missing for direct / forward / self calls, the old
   registration taking the first struct-typed parameter as the union.
6. Inert machinery noticed, unchanged: perceus records the optional-dispatch drop specialization
   `.after` the dispatch instruction, i.e. after both branches have returned (dead code), and
   `ZirDriver.destructive_scrutinee_locals` is written but never read.
7. Remaining fallback gap: a group whose sum parameter mixes nil with several struct types, or a
   second sum-typed parameter in the same group, still reaches the decision tree on an
   `anytype` parameter (no nil narrowing, no struct-type test). Not reached by any current suite.

## CD-11 / CD-12
- CD-11 (union head admitted without inspecting field sub-patterns): CLOSED. Field sub-patterns
  are checked by the per-variant decision tree; `%Alpha{value: 0}` no longer runs for every
  Alpha (suite "checks a literal field inside a struct pattern", unit "a literal field inside a
  struct pattern can fail to match", "union dispatch binds the variant payload and checks a
  struct sub-pattern").
- CD-12 (optional dispatch admitting a refutable literal payload): CLOSED for the defect as
  ledgered -- the literal clause is checked in the payload branch (suite "checks a literal clause
  beside the binding clause", unit "optional dispatch keeps every payload clause and checks its
  pattern"). Its recorded OBSERVATION ("expected optional type, found 'comptime_int'") came from
  the literal ARGUMENT, which is the separate defect 1 above.

## Next step
Orchestrator: full module unit run, 166-suite regression, critic; ledger: close
P0-07-REPRO-SUM-PARAMETER-DISPATCH, P0-07-REPRO-UNION-DISPATCH-FIELD-BINDINGS, CD-11, CD-12;
add defects 1-4 and 7.
