# Lane A handoff: optional-release critic follow-up + impl-for-silent-nil

Branch `lane-a-impl-for-silent-nil` in worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a1f92d9cddb42e0a7`.

The harness created the worktree at 5669fd28 (main). The branch had no commits
yet, so it was reset to the campaign tip e1035565 before any work. Both commits
sit on e1035565.

| Commit | Program | Subject |
|---|---|---|
| bdb6d12b | optional-release-v1 (critic-optrel B1/B2 + non-blocking) | fix(arc_ownership): settle self-tail borrow chains before the stream rewrite; V3 rejects an owned payload in a borrowed union |
| 2da0f7d7 | P0-07-REPRO-IMPL-METHOD-FOR-SILENT-NIL | fix(desugar): impl methods are desugared in the impl; HIR and IR fail closed on unlowered forms |

Common harness facts used below:
- Unit tests: `zig build test -Dtest-filter=<f> -Doptimize=Debug` with the
  lane -D flags and caches. Every filtered run also runs the tools steps. The
  one failure in every run below is `ledger_commit_set_gate_test: the ACTIVE
  commit set is anchored to the BRANCH TIP`. That is expected on any lane
  branch whose tip is not the ledger's anchor; it is the same cell in every run,
  red and green.
- Zap suites: `zap test -Doptimize=<O> -Druntime-concurrency=on <suite>` with
  the isolated HOME and XDG_CACHE_HOME. Fixture suites ran in manifest mode
  from a scratch tree holding only that suite.
- "HEAD" means a zap built from e1035565 (`tmp/zap-head`). "new" means a zap
  built from the branch tip.

## 1. Optional-release follow-up (bdb6d12b)

### B1: order-dependent self-tail chain classification (BLOCKING), fixed
- Root cause, as the critic found it: `StreamRewriter` rewrites child streams
  first. A chain whose `field_get` is in the entry stream but whose wrap
  `local_get`, `union_init` and `tail_call` are in an arm had its wrap read
  classified as a move out of a still-`.owned` projection. Later the outer
  `field_get` flipped that projection to `.borrowed`, which is a V6 violation.
- Fix: new `markSelfTailBorrowedChainsBorrowed`, called at the end of
  `collectSelfTailBorrowThroughInfo` and therefore before `rewriteStream`. It
  sets every resolved chain projection, alias and union to `.borrowed`. The
  `field_get` and `union_init` rewriter arms no longer flip ownership; the
  `field_get` arm still strips the extraction retain.
- Red: `-Dtest-filter="wrapped into a union"`. The new unit test "a field bound
  outside an if arm and wrapped into a union for the function's own tail call
  inside it is a borrow" failed with `expected .borrowed, found .owned`.
  Summary: 401/409, 2 failed (this test and the ledger cell).
- Green: `-Dtest-filter="arc_"` gave 667/674 (6 skipped, 1 failed = ledger
  cell).
- Suite case added to test/sum_parameter_dispatch_test.zap: "a field bound
  before a case and handed to a borrowed union-dispatched parameter inside an
  arm" (`borrowed_arm_last_twig`, a guarded clause with `right = fork.right`
  and the tail call in a `case` arm).
  - It is **green on HEAD too** (Debug 36/0, ReleaseSafe 36/0).
  - Reason, from the IR dump: the source binding lowers through `local_set`,
    and `local_set` ends the chain. So the critic's shape is not reachable from
    source today. The unit test is the real red.
  - New binary: Debug 36/0, ReleaseSafe 36/0.

### B2: V3 relaxation too broad (BLOCKING), fixed
- Fix: a `.borrowed` `union_init` dest now goes through
  `checkBorrowedUnionOperand`, which rejects an `.owned` operand. Non-borrowed
  dests keep `checkAggregateOperand`.
- Red: `-Dtest-filter="(V3)"` with the HEAD verifier plus the new test "rejects
  a borrowed union holding an owned payload (V3)". The test failed; summary
  402/410, 2 failed.
- Green: inside the `arc_` run above.

### Non-blocking items, all done
- Removed: `FieldDrop.kind` / `Kind`, the `.shallow => .free` mapping,
  `ReleaseKind.free` and its docs, and the ZIR `.free => "freeAny"` arm. The
  vtable adapter's `freeAny` stays.
- V10 catalogue item 4 dropped and `v10_expected_total` lowered from 7 to 6.
  The V10 test passed in the `arc_` run.
- arc_param_convention comment fixed.
- The fresh-payload test comment now says the owned union in a borrowed slot is
  the open B1(b) leak.
- Perceus test renamed to "an owned optional payload gets no Perceus release".
- `-Dtest-filter=perceus`: see "Unit runs at the tip" below.

## 2. impl-for-silent-nil (2da0f7d7)

### Reds (HEAD binary)
- `test/for_comprehension_test.zap`: the new impl-method tests raise
  `(index_error) List.get: index out of bounds` at
  `ForComprehensionScaling.scaled(...)`. The for silently became nil.
  Command: `zap test -Doptimize=Debug ... test/for_comprehension_test.zap`.
- `test/error_override_for_test.zap` (new suite) fails to compile on HEAD:
  - `this function returns the wrong type` for `labels`: its `if`-wrapped `for`
    helper became a second clause of the pre-pass `__for_0` returning `[i64]`.
    This is the duplicate-counter defect, reproduced.
  - `ErrorOverrideForDigits has no member named message`.
- A first red attempt inside pub_error_test failed with arc_verifier V11 in
  `ScaledDigitsError__message__1`. pub_error_test cannot compile at HEAD
  (CD-16), so the Error cases live in the new suite instead.
- Unit reds, `-Dtest-filter=impl-for-silent-nil`, failing on HEAD code:
  - desugar "a for comprehension in a user impl method is lifted into a private
    helper of the impl"
  - desugar "two staged desugarers sharing counters never mint the same __for_N
    helper name" (written first against the old shared-closure API)
  - hir "a for comprehension that reaches HIR fails closed with a located
    diagnostic"
  - hir "an attribute reference left in a body fails closed in HIR"

### What changed
- **desugar.zig**
  - `desugarTopItem` desugars `impl_decl` / `priv_impl_decl` through the new
    `desugarImplDecl`. The impl is the helper container, reusing
    `openHelperContainer` / `closeHelperContainer` (the 227476d0 mechanism).
    Lifted `__for_N` helpers become private impl functions.
  - `desugarErrorDecl` / `desugarErrorDecls` are now purely structural: no body
    desugaring, no helper containers. compiler.zig's `applyErrorDeclDesugar`
    doc already described it that way.
  - Justification for the ordering: applyErrorDeclDesugar runs before
    collection and macro expansion, with a null graph. Desugaring there cannot
    see a `for` that a macro expansion produces. Its per-instance counter also
    collided with the per-struct desugarer (the red above). The post-expansion
    desugar already desugars the generated struct and now desugars the
    generated impl, so the bodies are desugared exactly once, after expansion,
    in their containers.
  - `desugarProgram`'s surviving-`pub error` branch (script mode, or a
    macro-emitted error) rewrites and then desugars the pieces via
    `desugarGeneratedErrorItem`: the struct through `desugarStruct`, the impl
    through `desugarImplDecl`.
  - `Desugarer.SharedCounters` (closure, for_comprehension,
    function_reference_wrapper, anonymous_function) and
    `initWithSharedCounters` replace `shared_closure_counter` /
    `initWithSharedClosureCounter`. This is the same pattern, extended to every
    synthesized name that must be unique program-wide. The eta and anon-fn
    counters are included because impl bodies are now desugared by more
    instances.
- **compiler.zig**
  - Shared counters threaded through every staged desugarer, including the
    graph-impl pass. `applyErrorDeclDesugar` is now a plain `try`.
  - `expandGraphImplsForProgram` changes:
    - skips impls the struct pass already carried (`programDeclaresImpl`);
    - desugars the rest with shared counters;
    - calls `collector.refreshImplDeclaration` and reports collector errors,
      instead of assigning `entry.decl` directly;
    - returns any synthesized closure structs and impls, which the caller
      appends to the struct program and registers.
  - `findUndesugaredMacroFormInExpr` reports `for`.
- **hir.zig**
  - The `buildExprDispatch` catch-all is replaced by explicit arms. These forms
    now call `reportUnloweredExpression`, a located error "internal compiler
    error: a `<kind>` expression reached HIR lowering without being lowered"
    with label and help (the same "this is a compiler bug" convention as the IR
    builder):
    - string_interpolation, cond, for, with, quote/unquote/unquote_splicing,
      intrinsic, binary_literal;
    - an unresolved struct_ref;
    - a non-`@target` attr_ref.
  - `poison` lowers to the ERROR type without a second report, because the
    parser already reported it.
- **ir.zig**: the `lowerExpr` catch-all becomes an explicit `.match` arm that
  records an internal-compiler error. No HIR path produces `match`; the switch
  is now exhaustive.

### Remaining same-shape fallbacks (audited, not converted)
- hir `buildFunctionReferenceValueExpr`: with no current struct it fabricates
  `nil`. A `&f/n` without a struct context only occurs in top-level functions,
  which Zap rejects; script `main` is hoisted into a struct. Not reachable today.
- hir `nil_lit` placeholders returned right after a recorded error (unknown
  variable, nested binding with no storage, bad tuple field or index, unknown
  `@target` field): these are already fail-closed, because the error fails the
  build.
- hir enum-type `nil_lit` placeholder objects for `field_get` (typed with the
  union TypeId) and the NIL void payload of a nullary `union_init`: real
  representations, not fallbacks.

### Green (new binary; Debug unless noted)
- for_comprehension_test: 13/0 Debug, 13/0 ReleaseSafe.
- error_override_for_test: 3/0 Debug, 3/0 ReleaseSafe.
- protocol_test: 12/0.
- pub_error_test: fails exactly as HEAD. Its normalized error set is
  identical: ErrorVTable ProtocolBoxVTableHeader mismatch, plus
  `Kernel.abort_recoverable_raise__0` missing.
- Impl-bearing and fixture suites:
  - bounded_type_variable_test (manifest): 15/0.
  - empty_list_inference_test: 9/0.
  - boxed_result_element_callback_test: 8/0.
  - sum_parameter_dispatch_test (manifest): 36/0 in Debug and ReleaseSafe.
  - concurrency/socket_stream_protocol_test (manifest): fails identically to
    HEAD (5 Socket.Stream vtable errors).
  - These fail identically to HEAD in single-file mode (normalized
    error-signature diff empty): stage_test, stream_test,
    stream_partial_move_test, multi_instantiation_boxed_adapter_test,
    parametric_multiparam_protocol_box_test, protocol_box_composite_test,
    return_position_boxing_test, result_output_stage_test,
    parametric_adapter_test, closure_noncap_boxed_test,
    stream_step0_probe_test, closure_boxed_test.
- Broad sample (every suite uses lib impls, which are now desugared):
  - Pass: hello_world 1/0, case_expression 21/0, function 13/0, guard 44/0,
    pattern_matching 145/0, pipes 5/0, option 13/0, struct 53/0, union 34/0,
    cond 12/0, zap/string 75/0, zap/range 21/0.
  - Identical to HEAD: macro_test 12/1 (same "quote union type tags"
    failure); result_test, with_test, closure_test, zap/list, zap/map and
    zap/enum fail identically.
- Unit runs at the tip:
  - `desugar`: 433/440 (only the ledger cell fails).
  - `hir`: 512/519 (only the ledger cell fails).
  - `RESIDUAL-0`, `perceus` and `for` ran concurrently, with no Build Summary
    line. Each filtered build also runs a full `zap test --seed 123` step,
    about 36 minutes under load, and I stopped those steps after the root
    unit-test step had finished and printed its results.
    - `RESIDUAL-0` and `perceus`: no failure other than the ledger cell.
    - `for`: the ledger cell, plus two test_child_process cells ("child
      process runner enforces one absolute timeout" and "rejects forged
      protocol outcomes") failing with `error.TestNotFound` in
      `resolveExactIndex`. Those cells re-run a child test by exact name, and
      the filter compiles that child out. This is a filter artifact;
      test_child_process.zig is unchanged.

## New defects found (not fixed; outside this item)
1. **`for` comprehensions cannot capture enclosing bindings, in any container.**
   - In a struct function, `for e <- [1, 2] { e * factor }` fails with "I
     cannot find a variable named `factor`" (HEAD).
   - In an impl method, the error text is the misleading "nested pattern
     binding ... no extractable storage".
   - The lifted helper takes only `__state`.
2. **`Enum.sum(for ...)` emits malformed ZIR**, `Enumerable_i64VTable`
   ("operand references instruction %10 (extended tuple_decl) not in scope").
   This is on HEAD, in a plain struct function. The `Enumerable(i64)`
   overload is selected for the comprehension's result.
3. **Script mode V7 abort.** A `borrowed`-param union-dispatched guarded group
   called from script `main` makes `zap run` abort with arc_verifier V7 in
   `____ZapScriptMain__main__1` ("callee convention is .owned, caller's
   producer is none"). The group's convention was retargeted to `.owned`
   (HEAD).
4. **B1(b)-class leak through a binding.** A binding read moved into an owned
   union and handed to a borrowed self-tail slot is unreleased. Shape:
   `right = fork.right` then `f(right)` in a case arm, IR
   `move_value %20 <- %0; union_init; tail_call`. No verifier check catches it
   (V12 pending).
5. **attr_substitute never visits impl bodies.** An `@attr` in an impl method
   used to lower to `nil`. It now fails closed in HIR with the internal
   diagnostic; the real fix is substitution in impls.
6. **`registerSynthesizedClosureTypes` returns CollectFailed silently**, with
   no diagnostic.
7. **Latent closure leak, now moot.** `desugarErrorDecls` never flushed
   `pending_closure_structs`, so a boxed closure in an error method would have
   lost its struct. It is moot now that the pass is structural.
8. **Empty-list literal mis-inferred.** A `[]` literal for a `[[i64]]` struct
   field is inferred as `List(i64)` ("expected List(List(i64)), found
   List(i64)"), on HEAD.
9. **Many single-file suites fail at HEAD.** Several test/zap suites and
   stage/stream fail with CollectFailed or vtable ZIR errors, identically
   before and after this change.

## Next step
Land bdb6d12b and 2da0f7d7. Defects 1 and 2 are the first ones a user hits once
impl-method comprehensions work.
