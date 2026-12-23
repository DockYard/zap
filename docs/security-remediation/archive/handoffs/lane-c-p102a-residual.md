# lane-c / p102a-residual — P1-02-A RESIDUAL-05 and RESIDUAL-07

Program: P1-02-A (canonical semantic identity), re-critic findings B2 (RESIDUAL-05) and N2 (RESIDUAL-07).
Branch: `lane-c-p102a-residual` (based on fbb41980). Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a90fe284c374a8c58

## Commit
- `6f6f0940` fix(collector): reserve __for_ by provenance; one owner per protocol/type name (P1-02-A RESIDUAL-05, RESIDUAL-07)
  Files: src/ast.zig, src/ast_data.zig (test only), src/collector.zig, src/desugar.zig, test/pattern_binary_case_fallthrough_test.zap

## RESIDUAL-05 (B2): what changed
- The reserved list in `Collector.isGeneratedNamespaceName` had `__comprehension_`, which nothing generates. That entry is gone. `__for_` is now reserved; desugar mints its helper `__for_{N}` as a private struct function and calls it by name.
- Plain reservation was not enough. The final collection (compiler.zig "final struct collection") and the staged `refreshStructFunctionDeclarations` both collect the desugared struct items. They see `__for_N` as an ordinary `priv_function` with origin `.source`, so reserving the name alone would reject every comprehension. Renaming into another reserved prefix fails the same way, and types.zig `isSyntheticHelperName` (spine) keys on `__for_`.
- Root fix: the declaration records its provenance (coordinator approved this, including the edit to src/ast.zig).
  - `ast.FunctionDecl.origin: Origin = .source`, with `Origin = enum { source, compiler_generated }`. The field is defaulted, which is fail-safe: a missed propagation rejects the helper loudly instead of admitting a forgery.
  - desugar sets `.compiler_generated` on the `__for_N` helper, and `desugarFunctionDecl` propagates it. These are the only two production construction sites that must carry it. The helper is minted after macro expansion and attribute substitution, and `extends` copies families by reference, not decls.
  - The collector's private `DeclOrigin { source, synthesized }` is deleted and replaced by `ast.FunctionDecl.Origin`, so there is one enum. Struct, block and impl paths pass `func.origin`. The anonymous-function path passes `.compiler_generated` by syntactic position, as before.
  - Macro codec: `ast_data` encode/decode has no representation for `origin`. A decoded `fn`/`priv_fn` is always `.source` (ast_data.zig ~6352), so a quoted or macro-built function cannot forge compiler ownership. The guard test is in ast_data.zig. macro_eval/ctfe only build FunctionDecls in test helpers.
- Collision behaviour before the fix (asked by the brief), probed with a Zest suite on the fbb41980 binary. Source `fn __for_0` merges into the generated helper's `__for_0/1` family, with the source clause first.
  - `fn __for_0(state :: [i64]) -> [i64]`: the build breaks with a type error ("first argument to protocol `Enumerable` does not satisfy `Enumerable`").
  - `fn __for_0(state :: anything) -> [i64]`: the build breaks with an ICE ("ZIR emit failed ... (call_named): EmitFailed").
  - Control (same suite, non-reserved name): 1 test, 0 failures, prints 3/2.
  - No silent redirect was observed. But the source clause sits first in the merged family, so a type-compatible clause is a redirect hazard; that is why this is security-relevant, not cosmetic.
  - These probes used `-Doptimize=Debug` AFTER the path (the old recipe), i.e. default mode. Mode does not affect a collection/type-check outcome.
- After the fix, the same source gives a located diagnostic at test/zz_reserved_for_probe_test.zap:4:13: "function `__for_0` uses a compiler-generated helper namespace ... rename the function". The probe file has been deleted.

## RESIDUAL-07 (N2): what changed
- `collectProtocol`: a transactional name claim, checked before any scope or registry mutation (same shape as `collectStruct`). On a clash it reports a located "protocol 'X' is already defined" and nothing is appended.
- New `Collector.rejectDuplicateTypeName`, a single helper. It runs before registration in:
  - `collectUnion`, which now returns `?TypeId`. The top-level caller only attaches attributes when the union registered.
  - `collectStruct`, for nominal structs (data structs and empty markers). The canonical type name is now computed and checked before `createScope`/`registerStruct`/`registerType`, so a rejected struct claims nothing.
- Covers union-after-struct, union-after-union, and struct-after-union. The last case happens across programs, i.e. per-struct-program final collection; within one program, structs are collected before top-level unions.
- Function-only structs are still not types, so the `lib/option.zap` shape (union + function-only struct under one name) still composes. There is a test for it.
- Located diagnostic, end to end: a nested `pub union Option(t)` in a test struct now reports "type 'Option' is already defined" with a span. Before, it silently replaced stdlib `Option`'s type identity.
- Test change: `test/pattern_binary_case_fallthrough_test.zap` nested `pub union Reading` -> `LevelReading`. It shared the bare canonical name `Reading` with top-level `pub union Reading` in test/concurrency/payload_union_test.zap. Under a merged run, one silently replaced the other (the live N2 instance); with this fix it would be a hard error.

## Red evidence (before the fix)
Unit tests, all with the lane -D flags and caches:
- `zig build test -Dtest-filter='RESIDUAL-07'`
  - Main module step: "2 pass, 4 fail (6 total)". These four failed with "expected 1, found 0": duplicate protocol, union-after-struct, struct-after-union, union-after-union. The union + function-only-struct test passed.
- `zig build test -Dtest-filter='P1-02-A RESIDUAL-05'`
  - Main module step: "1 pass, 1 fail (2 total)". `collector.test.P1-02-A RESIDUAL-05: source cannot claim generated helper namespaces` failed at collector.zig:4321 (`errors.len > 0`), because `fn __for_0(state)` was accepted.
- The desugar provenance test and the ast_data codec test reference `ast.FunctionDecl.Origin`, which did not exist (compile-red).
- Honesty note: the first versions of the union-vs-struct tests used the `struct { value :: i64 }` block form. That form is an anonymous nested struct item, not fields (see new defect 2), so one test passed by coincidence. Both tests were rewritten to direct field syntax. Baseline has no type-name check at all, so they are red at baseline by construction.

## Green evidence (after the fix, commit 6f6f0940)
- `zig build test --summary all -Dtest-filter=<f>`, main-module step:
  - `RESIDUAL-0` -> "9 pass (9 total)": collector 05 + five 07 tests, desugar 05, ast_data 05.
  - `collector.test` -> "55 pass (55 total)"
  - `desugar.test` -> "19 pass (19 total)"
  - `scope.test` -> "34 pass (34 total)"
  - `ast_data.test` -> "103 pass (103 total)"
- In every run, the only failing step is `ledger_commit_set_gate_test` ("the ACTIVE commit set is anchored to the BRANCH TIP": P0-07-CS-59 leaves 5e3b3f6 / c57b99d unnamed). That is pre-existing ledger state on the campaign tip, not this change. Build Summary for the RESIDUAL-0 run: 56/58 steps, 396/402 tests (5 skipped, 1 failed = that ledger test).
- Zap suites: `zap test -Doptimize=Debug -Druntime-concurrency=on test/<suite>.zap`, lane HOME/XDG/ZAP_* env, -D flags before the path.
  - for_comprehension_test: 11 tests, 0 failures
  - union_test: 34/0
  - pattern_binary_case_fallthrough_test: 10/0
  - concurrency/payload_union_test: 7/0
  - empty_list_inference_test: 9/0
  - tuple_test: 23/0
  - The second batch ran on a binary that differed from 6f6f0940 only by a temporary `std.debug.print` in `Collector.addError`, which fires only when a collector error is recorded. That print is now removed; the tree is clean.
- Suites that FAIL IDENTICALLY AT BASELINE fbb41980 (baseline binary built from fbb41980 sources and run with the same command):
  - stream_test, zap/map_test, zap/parametric_multiparam_protocol_box_test: `error[Z9102] code generation / link failed: CollectFailed`. With a debug print in `Collector.addError`, the collector records NO error for these, so the failure comes from outside the collector.
  - bounded_type_variable_test: "I cannot find a type named `BoundedTypeVariableTest.Overloads`". Normalized output is identical to baseline.
  - pub_error_test: ErrorVTable_for_NotConnected type mismatch + missing `Kernel.abort_recoverable_raise__0`.
  - zap/protocol_box_composite_test: Sema.resolveInst null panic (exit 134).
  - framer_test and zap/return_position_boxing_test: the same Sema.resolveInst null panic (exit 134).
  - reflection_test: "I cannot find a function named `add_doc/0`". It needs manifest mode with its fixture.
  - zap/combinator_map_boxed_test: exit 1.
  - The last four have normalized output byte-identical to baseline.

## SPINE REQUEST
- None required for correctness.
- Optional cleanup for one source of truth: types.zig `isSyntheticHelperName` (types.zig ~5243) recognises helpers by the `__for_` spelling. It could read `FunctionDecl.origin == .compiler_generated` from the resolved decl instead, so the eager-recursion privilege follows provenance. Since source can no longer declare `__for_*`, the spelling check is now sound, so this is cleanup only.

## New defects found (not fixed; outside this item)
1. `__eta_` in the reserved list is also dead. The real eta wrapper prefix is `__fnref_eta_` (desugar.zig ~3692), which is not reserved. Eta wrappers are anonymous-function decls (admitted by position), so a source `fn __fnref_eta_0_foo` is not rejected. This is the same helper-prediction class as B2.
2. `collectNestedStruct` (collector.zig) registers an anonymous nested `struct { ... }` item under StringId 0, the "sentinel". Id 0 is whatever string the interner saw first, so it aliases a real name and overwrites `type_name_to_id` for it. Named nested structs register under their bare `parts[0]` (not qualified). Both bypass the new type-name claim.
3. Nested unions register under their bare name (collector.zig `.union_decl => collectUnion(ed, mod_scope)`), so two structs cannot each nest a union with the same name, and a nested union cannot share a stdlib union's name. This is now a hard located error instead of silent replacement. The root fix is to qualify nested type identities by their enclosing struct, which needs a type-resolution change (types/hir, spine).
4. The duplicate diagnostic blames the later-collected declaration, which can be the stdlib one (lib/option.zap:28 when a user struct nests `union Option`). The collector error has no secondary "first defined here" span. The struct duplicate check behaves the same way.
5. Type aliases/opaques still overwrite `type_name_to_id` silently (`type Next(state)` is declared in both lib/server.zap and test/zap/tagged_tuple_union_test.zap). Not in N2's scope.
6. The anonymous-function decl name comes from macro data (ast_data.zig ~4346) and is admitted as compiler-generated by position. A macro can mint an anonymous function under any reserved spelling. Lower risk (anon decls are not struct-level, called-by-name families), but it is the same trust gap.
7. `zap run <script>.zap` fails for every script at fbb41980 ("root source file struct 'script' has no member named 'main'" + an `fn() -> Nil` callable mismatch in lib/process.zap:238). Reproduced with a trivial control script.

## Next step
Orchestrator: land 6f6f0940 and record RESIDUAL-05/07 closed against B2/N2. Then decide whether defects 1 and 3 become residuals (defect 1 is the same class as B2).
