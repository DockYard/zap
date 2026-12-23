# Lane A handoff: silent-nil critic follow-up + stale-symbols

Branch `lane-a-stale-symbols`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a7a4776bef84ea87a`,
based on 20417270 (`security/remediation-wave-4-p0-07-pattern-identity`).

| Commit | Program | Subject |
|---|---|---|
| 1f287020 | P0-07-REPRO-IMPL-METHOD-FOR-SILENT-NIL (critic-silent-nil follow-up) | fix(desugar,hir): bare function references in impl methods resolve in the impl; manifest compile refreshes impl entries |
| 1d7c5384 | Lane A queue items 1 + 7 (zap-run critic 3/5, critic-37 non-blocking (a) + SPINE REQUEST 4), P0-01 CP0 prerequisite | fix(symbols): one qualified-function-symbol packer; every old-encoding symbol derived through it |

Harness facts:
- "base" = zap built from 20417270 (`tmp/lane-install-base`). "new" = zap
  built from the branch tip (silent-nil: `tmp/lane-install`; stale-symbols:
  `tmp/lane-install-stale`).
- Unit tests: `zig build test -Dtest-filter=<f> -Doptimize=Debug` (lane -D
  flags, fresh `--cache-dir`). The filtered module-test binary was then run
  directly for the counts; the rest of the test step (unfiltered tool and
  cache suites, ~40 min) was stopped. The ledger cell
  (`ledger_commit_set_gate_test: the ACTIVE commit set is anchored to the
  BRANCH TIP`) fails on every lane branch and is the only failure besides the
  ones named below.
- GOTCHA: a red run from a copied tree that shares `--cache-dir` with the
  worktree can be served back to the worktree's next run: the green run
  executed the red tree's test binary (paths in the failure trace pointed into
  the copy). Use a separate cache dir for any red tree.
- Suites: `zap test -Doptimize=<O> -Druntime-concurrency=on <suite>`, isolated
  HOME/XDG_CACHE_HOME; fixture suites in manifest mode from a scratch tree.

## 1. silent-nil critic follow-up (1f287020)

### S1 (BLOCKING, silent miscompile): fixed
- Red (base): `test/impl_function_reference_test.zap` (new). Argument
  position `Enum.map(pair.values, &double/1)` in an impl method: type error
  `argument 2 expects callable ..., got Function`; value position
  `reference = &double/1; reference.arity`: Zig backend
  `type '@TypeOf(null)' does not support field access` (the nil reached
  codegen).
- Fix:
  - `ScopeGraph.implScopeForDecl` (scope.zig): the impl entry's scope for a
    decl: pointer identity, else the single entry with that protocol and
    target, else the entry whose scope the collector recorded for the decl's
    span (node_scope_map) — span keys collide for macro-generated code, so it
    is the tie-breaker only.
  - `desugarImplDecl` resolves in that scope, so bare refs eta-expand as in
    structs (and calleeParamTypeAnnotation / resolveImportedStruct see the
    impl's own families).
  - HIR `currentStructName` names the impl's target struct (its groups are
    spliced onto it); with no struct, `reportUnownedFunctionReference`
    records a located internal-compiler error instead of a nil.
- Green: impl_function_reference_test Debug 2/0, ReleaseSafe 2/0.

### S2: change made, but the regression does NOT reproduce
- compileForCtfe now refreshes impl entries after expansion and after
  desugar (`updateImplDeclsInProgram`) and registers synthesized closure
  types, mirroring `expandAndDesugarStagedStruct`.
- Probes (`zap build` on a project whose build.zap has a `pub error` with an
  interpolating override and a `for` override; and the same build.zap with a
  stub stdlib dir): base and new both compile; with the manifest calling the
  interpolating override, base and new both evaluate it identically. So the
  critic's S2 shape compiled at 20417270 already; I could not find a red.
  The new builder test (`silent-nil S2: the manifest compile lowers pub error
  overrides...`, via `ctfeManifestDetailed` with a stub stdlib, asserting the
  manifest name `bad label app` produced by the interpolating override) is a
  guard, not a red. Why the raw-impl path did not bite at base was not
  traced.
- New defect (see below): `case for x <- ... { ... } { ... }` inside an impl
  method fails IR lowering with no diagnostic.

### S3 (duplication): fixed
SynthesizedClosureItems and concatSlices deleted; the graph-impl pass appends
one `ast.Program` per impl that synthesized closures, and the caller builds
`with_closures` with `mergePrograms`.

### Non-blocking
- O1: suite case "a field bound by the clause head's struct pattern and handed
  to a borrowed union-dispatched parameter inside an arm"
  (`borrowed_head_last_twig`, `%Fork{right: right, items: items}` head, tail
  call in an `if` arm). Green on base too (Debug 37/0) and new (Debug 37/0,
  ReleaseSafe 37/0): the predicted cross-stream B1 shape does not fail today.
- O2: ReleaseKind doc reworded. N2: programDeclaresImpl skip comment fixed.
  N3: SharedCounters doc now says unique within one compilation only.
- N1: registerSynthesizedClosureTypes collects only the impls whose target is
  among the closure structs it registers in that call. Unit test (red at base:
  ConflictingPatternOccurrence -> CollectFailed on the second registration).
- N4/N5/N6: for the ledger, unchanged.

### Silent-nil red/green (unit, filter `silent-nil`)
- Red (tests on base implementation, separate tree + cache): module tests
  6 pass, 5 fail: desugar S1 (`call.args[1] == .anonymous_function`), hir S1
  target struct (`lowered.kind == .struct_init`), hir S1 no-struct
  (`expected 1, found 0`), compiler N1 (ConflictingPatternOccurrence), builder
  S2 (older inline-stdlib version; failed on its own missing List type).
- Green: `All 11 tests passed.`; main.zig tests `269 passed; 3 skipped; 0
  failed`.
- Suites (silent-nil binary): for_comprehension 13/0, error_override_for
  3/0, protocol 12/0, bounded_type_variable 15/0, empty_list_inference 9/0,
  sum_parameter_dispatch 37/0 (Debug + ReleaseSafe). closure_test
  (CollectFailed) and boxed_result_element_callback_test ("struct 'Point' is
  already defined") fail identically on base and new.

## 2. stale-symbols (1d7c5384)

### Item 1: one packer
- `ir.qualifiedFunctionSymbol(allocator, FunctionSymbolParts)` packs
  `[{prefix}__]{mangled}[__local_{id}]__{arity}[__clause_{i}]`;
  `ir.structFunctionSymbol(allocator, segments, name, arity)` derives the
  prefix through `ast.structSymbolPrefix`.
- `ast.StructName.symbolPrefix` (part texts -> structSymbolPrefix).
  IrBuilder.structNameToPrefix, HirBuilder.structNameToString, ctfe and
  types.zig all call it; the escape-and-join loop now exists only in
  `ast.structSymbolPrefix`.
- Through the packer: groupLocalSymbolName/groupSymbolName (and the two
  `{prefix}__{local}` sites in function building), resolveQualifiedCall,
  resolveNamedCallSymbol's clause candidates, resolveBareCall, main.zig
  rootEntryIrSymbol (a non-numeric arity is now a located "`x` is not an
  arity" diagnostic), compiler.zig frontendAstFunctionKey.

### Item 2: old-encoding symbols
- zir_builder emitAbortRecoverableRaise: `abort__recoverable__raise__0` via
  the packer. Red: script fixture + addr2line (below).
- ir recoverable sink: `recoverableRaiseSinkSymbol` (structFunctionSymbol of
  Kernel.recoverable_raise/1) replaces the literal
  `Kernel__recoverable_raise__1`. Red: IR unit test "a rescue arm that
  re-raises inside an enclosing try is a recoverable dead edge" (`expected 0,
  found 1`). Effect on suites: rescue_literal_arms_test loses the CD-03
  "malformed ZIR: control reaches the end of a 5-instruction body whose last
  instruction ... (call) is not noreturn" error.
- runtime.zig: `raise_plumbing_linkage_names` (`Kernel.raise__1`,
  `Kernel.do__raise__1`, `Kernel.recoverable__raise__1`,
  `Kernel.abort__recoverable__raise__0`) plus the runtime Zig sink substring.
  The dead `match_fail`/`nil_access`/`panic` names are gone (no such Kernel
  functions). ir.zig drift test holds the table equal to the packer's output
  (runtime.zig cannot import ir.zig). Red: runtime unit test.
- ctfe resolveCalleeName: packs through the packer with the call's arity;
  the stale `_`-joining structNameToPrefix, StructNamePrefix and
  ResolvedCalleeName are deleted. The three fixtures that named
  `App__compute` now name `App__compute__0/1`. Red: "a constant call to a
  dotted struct's underscored function folds" (NotComputable at base).
  Attribute evaluation maps NotComputable and CtfeFailed alike to "not
  folded", so newly folding calls cannot turn into errors.
- Same class, found by grep, also fixed:
  - macro_eval compiledFunctionName (joined segments with `_`): now
    structFunctionSymbol; test expectation `Math_Ops___lt_gt__2` ->
    `Math.Ops___lt_gt__2`.
  - types.zig analysisFunctionIdByName had its own copy of the pre-P1-02-A
    mangler (mangleNameForIr, no `_` escaping) and a `_` joiner
    (joinStructNameWithUnderscore): both deleted, lookups use the packer.
    No direct unit test (it feeds closure-escape analysis); covered by the
    suites only.
  - zir_builder vtable adapters named a concrete impl method `<method>__<arity>`
    unmangled (`display_label__1` vs `display__label__1`):
    `implMethodLocalSymbol` (packer, or the spec's impl_local_symbol). Red:
    a boxed protocol with method `display_label` -> "struct ... has no member
    named 'display_label__1'" at base; that error is gone on new (unit test in
    zir_builder; the Zap repro below stays red on CD-16).
  - monomorphize BoxedImplSpec.local_symbol was `{name}__{arity}` unmangled
    for specialized groups (`List_next__i64__1` vs the IR's
    `List__next____i64__1`): now the packer; test expectation updated.
- ErrorVTable_for_RuntimeError ProtocolBoxVTableHeader error: NOT a
  consequence. With every symbol fix in place it remains the ONLY error in the
  uncaught-raise script, the addr2line crasher, pub_error_test,
  rescue_literal_arms_test and case_literal_raise_arms_test, and it also hits
  a fresh boxed user protocol (`ProtocolBoxUnderscoredLabelVTable_for_...`).
  It is CD-16: the `.__box_header__` anonymous struct init
  (zir_builder emitVTableInstanceConst) does not coerce to
  `zap_runtime.ProtocolBoxVTableHeader` (3 fn-pointer extern struct). Not
  investigated further.

### Items 3 and 4: NOT done — ESCALATED (see "Escalation")

### Item 5: done
ast.escapeUnderscoresForSymbol doc and the ir.mangleSymbolForZig comment now
give the real argument (underscore-run parity, operator words begin with a
letter, trailing-`_` struct segment rule, arity after the last `__`).

### Item 6: done
parser.zig anonymous-function names and types.zig's anonymous check use
`ast.anonymous_function_name_prefix`.

### Stale-symbols red/green
- Red (tests on the 1f287020 implementation, separate tree and cache, filter
  `stale-symbols`): module tests 1 pass, 3 fail (IR sink `expected 0, found
  1`; runtime encoded names; ctfe NotComputable); main.zig `269 pass, 3 skip,
  1 fail` (non-numeric arity diagnostic).
- Green, filter `stale-symbols`: module `All 5 tests passed.` (plus the zir
  test added after: see filter table); main.zig `270 passed; 3 skipped; 0
  failed`.
- Filters at the tip (1d7c5384 tree), module-test binary run directly:
  - `P1-02-A` 26/26; `RESIDUAL-0` 22/22; `compiledFunctionName` 2/2
    (macro_eval); `boxed instantiation of a type-only` 2/2 (monomorphize
    local_symbol); `desugar` 37/37; `silent-nil` 11/11; `stale-symbols`
    6/6 (incl. the zir_builder adapter-symbol test); `ir` 546/547 — the one failure is
    `test_child_process: P0-07 task 474 child process runner clones configured
    cwd and environment` with `error.TestNotFound` in `resolveExactIndex`, the
    known filter artifact (the cell re-runs a child test by exact name that the
    filter compiled out). That `ir` run went to completion: Build Summary
    54/58 steps, 1075/1083 tests (3 skipped, 5 failed: the ledger cell, that
    artifact, and the 3 zap_addr2line cases failing on CD-16 by design); the
    cache_correctness step passed.
  - `zir` and `ctfe` match no test name besides `root.test_0` (test names
    do not carry the file name): 1/1 each. The ctfe change is covered by
    `stale-symbols`; `constant-call` (the three renamed `App__compute__N`
    fixture tests and two more) 5/5.
  - main.zig tests (unfiltered): 270 passed, 3 skipped, 0 failed.
- Script acceptance (`ZAP=<new> script_fixtures/run_script_mode_acceptance.sh`):
  base 3 PASS / 1 FAIL (uncaught raise: `Kernel` has no member
  `abort_recoverable_raise__0` + CD-16 header); new 3 PASS / 1 FAIL (CD-16
  header only).
- tools/zap_addr2line_test.zig (`ZAP_BINARY=<zap> zig test
  tools/zap_addr2line_test.zig`): it skipped before; now base `0 passed; 3
  failed` (CrasherScriptFailedToBuild: abort symbol + CD-16), new `0 passed;
  3 failed` (CD-16 only). It is wired into `zig build test`, so that step
  stays red until CD-16 is fixed — by design (the brief: fail, not skip).

### Suites, base -> new (Debug)
| Suite | base (20417270) | new (1d7c5384) |
|---|---|---|
| pub_error_test | CD-16 header (`ErrorVTable_for_NotConnected`) + `Kernel` has no `abort_recoverable_raise__0` | CD-16 header only |
| rescue_literal_arms_test | CD-16 x3 + CD-03 malformed ZIR "control reaches the end ... (call) is not noreturn" + abort symbol | CD-16 x3 only |
| case_literal_raise_arms_test | CD-16 x2 + abort symbol | CD-16 x2 only |
| catch_basin_test | 19/0 | 19/0 |
| protocol_test | 12/0 | 12/0 |
| concurrency/socket_stream_protocol_test (manifest) | CD-16 x2 + `Concurrency_SocketStreamProtocolTest_Scripted` has no `close__1`/`recv__3`/`send__3` | identical (module-naming class, items 3/4) |
| for_comprehension_test | 13/0 | 13/0 |
| error_override_for_test | 3/0 | 3/0 |
| impl_function_reference_test | fails (S1) | 2/0 |
| stage_test, stream_test | CollectFailed | identical |
| socket_stream_test | CompilationFailed | identical |
| script acceptance | 3 PASS, uncaught raise FAIL (abort symbol + CD-16) | 3 PASS, uncaught raise FAIL (CD-16 only) |
| zap_addr2line_test | skipped before; 0/3 (abort symbol + CD-16) | 0/3 (CD-16 only) |

## SPINE REQUESTS
None (this lane owned the spine for this item).

## Escalation: items 3 and 4 need the native module naming redesigned
- Native module names are the dot-SANITIZED form (`structToImportName` /
  `dottedPrefixToImportName`: `Zap.Env` -> `Zap_Env`; vtable modules
  `{protocolNamePrefix}VTable[_for_{target}]` with `_`-joined parts and
  `dotSanitizeModuleNameInPlace`), while IR function prefixes are the
  injective form (`Zap.Env`, `Foo__Bar`). The `.`->`_` normalizers exist to
  bridge the two: zir_builder `moduleNamesMatchIgnoringDots`, ir
  `namesEqlDotSanitized` (vtable/protocol lookups), compiler.zig
  `incrementalStructNamesEqual` (7863) and main.zig `incrementalModuleNamesEqual`
  (5915) (incremental invalidation and backend module selection), types.zig
  raises-key normalization (~851). types.zig `appendDotSanitized` (~2540) and
  ir `dotSanitizedName` are name BUILDERS (specialization/vtable names), not
  comparisons, and are equally non-injective.
- Replacing them with exact comparison needs one canonical form on both
  sides, i.e. module names, vtable type/instance names, `impl_function_name`,
  and specialization names in the injective encoding. That touches module
  registration and imports in zir_builder, the incremental frontend/backend
  selection (cache invalidation: data integrity), and the many IR tests that
  pin `Domain_Protocols_RenderableVTable`-style names. Item 3
  (protocolNamePrefix) is the same change: its result IS a module name.
- Observed consequence today: concurrency/socket_stream_protocol_test fails
  identically on base and new with "struct
  'Concurrency_SocketStreamProtocolTest_Scripted' has no member named
  'close__1'/'recv__3'/'send__3'" (dotted impl target, sanitized module).
- Suspected (not verified): for a struct named with an underscore
  (`Foo_Bar`), the incremental normalizers compare the source name
  `Foo_Bar` with the IR prefix `Foo__Bar` and never match, so an edit could
  miss invalidation.

## New defects found
1. `case for x <- xs { ... } { ... }` (a case whose scrutinee is a
   comprehension) inside an impl method (seen in an Error override) fails
   with "Error during IR lowering" and no diagnostic, single-file and
   manifest, base and new. The same shape in a struct function works; the
   helper-call shape (`E.first_label(for ...)`) works in the override.
2. CD-16 also breaks every boxed user protocol vtable (fresh repro:
   protocol with one method, struct impl, value passed to a
   protocol-typed parameter). Repro kept out of the commit because it cannot
   pass until CD-16: tmp/lane-handoff/lane-a-stale-symbols-repros/protocol_box_underscored_method_test.zap (and case_over_for_in_error_override_test.zap for defect 1).
3. impl_function_name in the vtable instance defs (ir.zig ~17272/17480/17741)
   is `{target}__{method}__{arity}` unmangled; nothing links against it today
   (zir uses implMethodLocalSymbol), but it is stale and is part of item 3/4.
4. Running `zig test tools/zap_addr2line_test.zig` and the zap test tool
   steps create `.zig-cache/` in the repo root (std.testing.tmpDir); cleaned.

## Next step
Land 1f287020 and 1d7c5384. Route items 3 and 4 (module-naming redesign) as
their own escalated item. CD-16 is now the single remaining blocker of the
P0-01 raise repro suites.
