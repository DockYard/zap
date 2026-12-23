# lane-c / p102a-res2 — critic follow-up for P1-02-A RESIDUAL-05 / RESIDUAL-07

Program: P1-02-A (RESIDUAL-05, RESIDUAL-07), the critic's CHANGES REQUESTED on db7487ad
(tmp/scratch/tv/critic-p102a-res.txt).
Branch: `lane-c-p102a-res2` (based on db7487ad).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a58ee07a16881e448

## Commits (landing order)
- `dafeef72` fix(collector): one claim point for every type name; anonymous-function names are compiler-owned (P1-02-A RESIDUAL-05, RESIDUAL-07 critic follow-up)
- `2bc3ba87` test(collector): move the legacy anonymous nested struct fixture to the data-struct form; default TypeEntry.declaration_span for directly-built entries

## What changed
### B1 (blocking, RESIDUAL-07) and N3, N5, N7
- `ScopeGraph.registerType` (src/scope.zig) is the single claim point for every type name: data structs, nested structs, unions, aliases and opaques.
  - It returns `TypeClaim = union(enum) { registered: TypeId, already_defined: TypeId }`.
  - A refused claim mutates nothing (capacity is reserved before the append; no overwrite of `type_name_to_id`).
  - Signature gained `declaration_span: ast.SourceSpan`.
  - `TypeEntry.declaration_span` records it. It defaults to the zero span ("no known location") only so fixtures that build `TypeEntry` literals directly keep compiling, including 7 in spine-owned types.zig tests.
- Collector:
  - `claimTypeName` replaces `rejectDuplicateTypeName`. Every registering caller (`collectStruct`, `collectNestedStruct`, `collectUnion`, `collectType`, `collectOpaque`) goes through it.
  - The duplicate diagnostic `type 'X' is already defined` now carries a related span, `first defined here`, at the admitted owner (N5). It renders as `= note: first defined here (./lib/server.zap:59:3)`.
  - `collectStruct` now creates its scope, then claims, then maps the scope and registers the struct. A refused claim leaves only an unreferenced scope and no struct-registry entry, which keeps db7487ad's "rejected struct claimed nothing" test true.
- Named nested structs claim under their bare name (`parts[0]`).
- N7: an anonymous nested struct is rejected ("nested struct declaration needs a name ...").
  - Justification: no constructor, annotation, pattern or `extends` can name it, so it has no type identity to register.
  - Registering it under StringId 0 aliased whatever the interner held first. The legacy collector fixture "collect struct declaration" only passed because id 0 happened to be its enclosing struct's name. That fixture now uses the data-struct form (commit 2).
  - The parser still accepts the syntax (parser.zig is not mine). Its "parse struct declaration" test still covers parsing.
- Renames so a merged run has one owner per name:
  - test/concurrency/cross_model_send_test.zap: nested `Payload` -> `CrossModelPayload`.
  - test/zap/tagged_tuple_union_test.zap: `type Next` -> `TickVerdict` (lib/server.zap owns `Next`).
  - A scan of lib/ and test/ for type-name claim collisions found nothing else that is compiled together. Two leftovers are top-level struct names already covered by the existing struct-name check: `Point` in test/protocol_test.zap and test/struct_test.zap, and `Handler` in 3 raise_closure fixtures.

### B2 (blocking, RESIDUAL-05)
- Decoding `{:fn, meta, [name, ...]}` (src/ast_data.zig) ignores the name atom.
  - It mints a fresh `__anon_fn_quoted_N` through the new `StringInterner.internFresh(prefix)` gensym (src/ast.zig). The gensym probes past any spelling already interned and holds the interner mutex.
  - It marks the decl `.compiler_generated`.
  - The `quoted_` sub-namespace never collides with the parser's `__anon_fn_{N}`.
  - `intern` and `internFresh` share one private `appendOwnedAssumeLocked`.
- The collector's anonymous position no longer admits by position. `anonymousFunctionOrigin` admits a decl only if it is `.compiler_generated` or carries a name in the compiler-minted `__anon_fn_` namespace (minted by the parser and the decoder; neither takes a caller-supplied name). Anything else is judged `.source`, so an anonymous `__for_0` is rejected.
- How decoded anonymous-function names flow through consumers (checked):
  - desugar `uniquifyAnonymousFunctionDecl` keys on `__anon_fn_`, so decoded names are now uniquified too (before, a decoded non-`__anon_fn_` name was not).
  - desugar's eta wrapper is now `.compiler_generated`.
  - The collector is as above.
  - types.zig `isAnonymousFunctionDecl` (spelling `__anon_fn_`) now also recognises decoded anonymous functions, which is consistent.
  - types.zig `isSyntheticHelperName` (spelling `__for_`) is unchanged; see SPINE REQUEST 2.
  - No consumer parses the digits after the prefix.
  - The encoder still emits the name atom so the form's shape is unchanged; no lib/ or test/ Zap code builds `{:fn, ...}` by hand.

### N1
Four sites now copy the whole `FunctionDecl` and override only what changes, so `origin` survives (and `name_expr`, which macro.zig used to drop):
- `MacroEngine.expandFunctionDecl` (macro.zig)
- `substituteInFunctionDepth` (attr_substitute.zig)
- desugar's closure-capture rewrite
- `uniquifyAnonymousFunctionDecl`

### N6
- The reserved list, the message and the test now name `__fnref_eta_` (desugar's real eta prefix). The dead `__eta_` is dropped.
- The eta wrapper decl is `.compiler_generated`.

### Also touched
src/ctfe.zig: two test-only `registerType` call sites gained the span argument. These are mechanical, inside test blocks, and forced by the scope.zig API.

## Red / green evidence
Build flags as in lane-common.md (`-Doptimize=ReleaseSafe`, the fork archive, the LLVM lib path, and the lane caches).

### RED
- `zig build test -Dtest-filter=RES2` (temporary tag), on the unchanged implementation.
- Three tests need the new API and were temporarily held out for this run; they are red by compile failure (API absent):
  - the `internFresh` test
  - the `registerType` claim test
  - the `declaration_span` assertion in the alias test
- The 11 behavioral tests all failed on their assertions:
  - collector: nested struct vs union; N7 anonymous nested struct; N3 alias vs alias; N3 opaque vs union (each `expected 1 error, found 0`)
  - collector: anonymous `__for_0` admitted by position (expected 1 error)
  - collector: the critic's `{:fn, [], [:__for_0, [:state], body]}` beside a comprehension (a second `__for_0` family with `.source` origin)
  - macro N1, desugar N1, attr_substitute N1 (origin dropped to `.source`)
  - desugar N6 (eta wrapper origin `.source`)
  - ast_data decode (the decoded name was `__for_0`)

### GREEN
- Same filter after the fix: 14/14 passed (root + 13 new tests). Run directly from the filtered test binary.
- Tests were then renamed to permanent names, all carrying `RESIDUAL-05` or `RESIDUAL-07`.
- Brief's filters. Every one fails only the ledger gate described below:

| Filter | Tests passed | Skipped | Failed |
|---|---|---|---|
| `collector.test` | 453/460 | 6 | 1 |
| `desugar.test` | 413/420 | 6 | 1 |
| `scope.test` | 427/434 | 6 | 1 |
| `ast_data.test` | 496/503 | 6 | 1 |
| `macro` | 614/621 | 6 | 1 |
| `RESIDUAL-0` | 414/421 | 6 | 1 |

- The one failure in every run is `ledger_commit_set_gate_test` ("commit set leaves `db7487a` unnamed"). This is expected on a lane branch before the orchestrator records the commit set; it was already failing before my change.
- Zap suites (lane install, `-Doptimize=Debug -Druntime-concurrency=on`, flags before the path), all exit 0:

| Suite | Assertions | Failures |
|---|---|---|
| pattern_binary_case_fallthrough_test | 29 | 0 |
| concurrency/cross_model_send_test | 13 | 0 |
| concurrency/rich_message_test | 24 | 0 |
| zap/tagged_tuple_union_test | 5 | 0 |
| union_test | 57 | 0 |
| concurrency/payload_union_test | 12 | 0 |
| for_comprehension_test | 18 | 0 |
| server/core_test | 7 | 0 |

- Merged manifest run, `ZAP_NO_MANIFEST_DAEMON=1`, with one test/ tree holding:
  - server/use_test plus its fixtures (which use `Server.Next`)
  - rich_message_test and cross_model_send_test
  - payload_union_test and pattern_binary_case_fallthrough_test
  - tagged_tuple_union_test
- Result: 36 tests, 94 assertions, 0 failures.
- Negative control: the same merged tree with the OLD fixture names fails with `type 'Payload' is already defined` and `type 'Next' is already defined`, each with a "first defined here" note pointing at the other file.
- Two suites fail, both pre-existing and identical on a baseline zap built at db7487ad:
  - macro_test: 18 assertions, 1 failure — "macro-interned union tag splices as a literal with parser parity", test/macro_test.zap:141.
  - closure_test: `error[Z9102] code generation / link failed: CollectFailed`, in single-file and manifest modes.

## SPINE REQUESTS
1. **N4 (decision): delete the co-naming code in types.zig `registerUserTypes`.**
   - What to delete:
     - sub-pass 1a's "earlier union with the same name" reuse
     - sub-pass 1b's `co_named_union` slot split
     - the struct+struct "pass 2 will surface a diagnostic" branch
   - Replace them with the invariant that names in `graph.types` are unique.
   - Reasons:
     - (a) After B1 the collector admits exactly one type owner per name through `registerType`, so a union and a data struct can never share a name in `graph.types`. The code is dead.
     - (b) Its motivating case never shipped: "`pub error` will desugar to union + struct". `pub error` desugars to struct + `impl Error`.
     - (c) The lib/option.zap shape is a union plus a FUNCTION-ONLY struct, which never registers a type, so it is unaffected.
     - (d) Relaxing the collector rule instead would bring back the identity ambiguity this residual closes: which declaration does `Foo` mean in a constructor, pattern or annotation?
2. **N2: decide provenance by the field, not by spelling, in types.zig.**
   - `isSyntheticHelperName` (`__for_`) and `isAnonymousFunctionDecl` (`__anon_fn_`) should read `FunctionDecl.origin`. For call-site names, resolve the family and read the decl's origin.
   - Paired request outside spine (parser.zig, not lane-c-owned): `parseAnonymousFunctionExpr` should set `.origin = .compiler_generated`. The collector's `anonymousFunctionOrigin` could then drop its `__anon_fn_` spelling clause and be provenance-only.
3. **N5 rest: qualify nested type names.**
   - Nested structs and unions still register under bare names (`Kind`, not `Alpha.Kind`), so two structs cannot each nest a same-named type. That is now a located error with a first-defined span, not a silent overwrite.
   - Qualifying them needs the collector to register `Outer.Inner` and types.zig/hir.zig to resolve it.
   - Related: hir.zig ~5733 still emits nested struct type_defs as `if (parts.len > 0) parts[0] else 0`. The `0` arm is now unreachable (the collector rejects anonymous nested structs); simplify to `parts[0]`.

## New defects / findings
- **Pre-existing:** closure_test fails at db7487ad and on this branch with an unlocated `CollectFailed` in `compile_and_link`.
  - The likely swallow site is compiler.zig `registerSynthesizedClosureTypes` (~6971): it maps every collector error to `error.CollectFailed` without reporting `collector.errors`, so the real diagnostic is hidden.
  - Not investigated further (spine and out of scope).
- **Pre-existing:** macro_test "macro-interned union tag splices as a literal with parser parity" fails at db7487ad too.
- **Nested dotted struct names:** `struct Foo.Bar` nested inside another struct registers its type under `parts[0]` (`Foo`) in both the collector and hir. This is pre-existing; I left it out of scope.
- **Parser still accepts the anonymous nested `struct { ... }` form.** The collector now rejects it. Removing it from the parser is a parser.zig follow-up.
- **Tool tests ignore the filter:** `zig build test -Dtest-filter=...` still runs the tools gate tests. `fiber_stack_probing_gate_test` compiles kernel objects for minutes, so every filtered run takes about 15 minutes.

## Next step
- The orchestrator lands dafeef72 and 2bc3ba87, records the commit set, and decides SPINE REQUESTS 1 to 3.
- RESIDUAL-05 and RESIDUAL-07 are ready for critic re-review.
