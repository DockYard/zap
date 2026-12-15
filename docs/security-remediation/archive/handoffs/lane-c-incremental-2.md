# Lane C — incremental-2: watch-killing silent BackendError on a main-only edit (+ critic B1/B2/B3, sidecar harness)

Program: P0-07 campaign, lane C, item `incremental-2` (+ coordinator scope
additions: critic-incremental B1/B2/B3/Check 5, the daemon-identity sidecar
"regression").
Branch: `lane-c-incremental-2` (base `d3cb2a03`).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a076f01493e454f1f
Fork branch: `lane-c-incremental-2-fork` (base fork `c412090437`), worktree
removed at the end; commit `ab8858c444`.

STATUS: DONE for the item and both scope additions, except lane defect 4
and lane defect 6, which need spine edits (SPINE REQUESTS 1 and 2). Final
numbers in "Final verification".

## Commits (Zap, land in order)
1. `96b606d5` test(incremental): red — a failed incremental backend step renders a diagnostic naming the error, the step and its modules
2. `7051aa18` fix(incremental): a failed backend step of a rebuild renders a located diagnostic naming the error, the step and its modules
3. `7822fd38` test(incremental): red — the symbol side-table merge owns each symbol by the module that emitted it
4. `5293518b` fix(incremental): the symbol side-table merge owns each symbol by the module that emitted it
5. `54689c36` test(incremental): red — an incremental compile keeps the ARC ownership and analysis of every function it does not recompile
6. `2da722c7` fix(incremental): an incremental compile keeps the ARC ownership and analysis of every function it does not recompile   (critic B2)
7. `10873406` fix(incremental): a failed selected update discards the persistent context   (critic B1 = lane defect 3; lands WITH 6, after it)
8. `807a2f80` test(cache): a daemon rebuilds an edit that reaches only the entry function of its struct, and its revert
9. `9544f8af` refactor(incremental): delete the whole-context prepare path and the emitted-graph comparison nothing calls   (critic B3/Check 5, Zap side)
10. `7420482f` test(daemon): the installed-sidecar check matches artifact-cache entries only
11. `d5701ad8` fix(incremental): the cached final analysis allocates from the arena the state keeps   (follow-up to 6, found in self-review)

Fork (land with or after 9; Zap never references the removed exports after 9):
- `ab8858c444` chore(zir_api): remove the whole-context prepare and the injected-file invalidation exports, which no embedder calls

## Defect 1 — root cause (with the real error name)
Made visible by commit 2: the flat repro (Probe { main } calling Crate.get,
edit Crate.get between two daemon builds) printed
`error[Z9101]: incremental rebuild of module `Crate` and the root module failed: DuplicateMangledName`
(base: only `Error: incremental daemon build failed: BackendError`).
The ZIR builder emits the program entry into the ROOT module under a bare
linker name (`main` / `zap_root_process_main`) but records it with its own
struct as `zap_struct` (`recordSymbolMapping`, zir_builder ~6608). The
selected-update merge (`Builder.adoptFromSidecar`) split prior entries by
`zap_struct`, so an edit reaching main and no other function of main's struct
(root re-emitted, `Probe` not selected) kept the prior `main` AND the rebuild
recorded it again -> `encode` -> DuplicateMangledName. Second facet (critic
Check 4): a helper edit next to main (Probe selected, root not) dropped the
prior `main` and nothing recorded it again: the sidecar silently lost main.
Fix: entries belong to the module that EMITTED them (`EmittingModule.of`: a
struct module publishes `<struct>.<local>` with that struct as zap_struct;
anything else is the root module's). Prior entries are dropped only when
their emitting module was re-emitted.

## What changed (by defect)
- Defect 2 (diagnostics): every backend failure of a selected or fresh
  rebuild (prepare selected modules / re-emit+update them / create a fresh
  context / emit the whole program into it) renders a Z9101 ICE in pass
  `incremental_backend`: the step, the modules (`module `A`, `B` and the root
  module`), the declaration the ZIR builder was lowering (failure_attribution
  is now threaded into the incremental backend options), and the error name.
  `IncrementalBackendFailureStage`, `incrementalBackendFailureContext`,
  `describeIncrementalModuleSelection`, `reportIncrementalBackendFailure`;
  `createBackendContext` returns the raw backend error; `backendOptions`
  takes the attribution slot. Session status is still BackendError.
- Defect 1: zap_symbol_table.zig `EmittingModule` + `adoptFromSidecar` rule;
  Entry field docs and zir_backend merge docs describe the module rule.
- Critic B2 (memory safety): `FrontendIncrementalState.final` is now a
  `CachedFinalProgram { program, function_analysis, arc_ownership }` in
  final_arena (`cacheFinalProgram`). compileStructByStructIncrementalFinal
  merges the cached per-function facts/ownership of unaffected functions with
  the component's (scope=selected) and returns the cached ones for every
  function when nothing is affected (scope=none; it returned null analysis
  and null ownership before). New helpers: `AnalysisContext.copyFunctionFacts`
  (escape_lattice.zig: every function-keyed map — escape/region/ownership
  states, field escapes, lambda sets, summaries, closure tiers, call-site
  specializations; site-keyed maps are per-run and consumed by that run's
  frontend passes, not copied), `ArcOwnership.clone` and
  `ProgramArcOwnership.copyFunctions` (arc_liveness.zig), `functionIdsExcept`
  (compiler.zig). The ZIR builder reads exactly escape_states,
  call_specializations, closure_tiers, lambda_sets from the analysis context
  and per-function tables from arc_ownership, so the merged result covers
  everything the backend lowers from.
- Critic B1 / lane defect 3: the selected arm discards the persistent context
  when `injectPreparedSelectedAndUpdate` fails (after the Zig update and the
  output publication, or a Zig failure that consumed prev_zir). A prepare
  failure keeps the context (the fork validates before mutating; abort runs).
- Critic B3 / Check 5 / lane defect 5: deleted zir_backend `prepareUpdate`,
  `injectPreparedAndUpdate`, the `zir_compilation_prepare_update` extern, the
  `.zir_injection` failure context; main.zig `emittedIncrementalGraphChanged`
  and its test; fixed the misplaced injectAndUpdate doc and the
  `Probe_Box` test comment (main.zig ~18222). Fork: removed
  `zir_compilation_prepare_update`, `zir_compilation_invalidate_file/_root`,
  their main.zig refs, `Zcu.File.zir_injected_invalidated` and its
  PerThread handling (force_src_hash_invalidations stays for module_changed),
  and the abort doc's reference; tests now prepare through the selected export
  (`testPrepareRootUpdate`) and no longer force invalidation.
- Sidecar "regression" (coordinator): NOT a product regression and NOT caused
  by the incremental commits. Evidence below. Fixed the harness check.

## The sidecar harness finding
script_fixtures/run_manifest_daemon_identity_acceptance.sh
(`expect_installed_symbols_match_cache`) took the first file named $TARGET
under .zap-cache (minus daemon/ and watch/) that is byte-identical to the
installed binary as "the artifact-cache entry". The backend's Zig
compilations use .zap-cache as their cache root (cache_dir =
global_cache_dir = ".zap-cache"), so their output
`.zap-cache/o/<32-hex Zig digest>/optimize_probe` (no sidecar) is
byte-identical to what the foreground build/daemon/watch session published
from it, and `find` lists it before the real entry
`.zap-cache/o/<64-hex identity key>/` (APFS name-hash order).
- Base d3cb2a03: 16 PASS / 2 FAIL (the two sidecar checks), the failing
  "entry" is `.zap-cache/o/073ddee85a7dec977fcf32034e572d29/optimize_probe`.
- 764476fd (sidecar fix alone, BEFORE the 8 incremental commits), built and
  run the same way on this machine: the SAME 16 PASS / 2 FAIL, same path.
- sidecar_trace (one Debug run + daemon warm, then a daemon-served build) at
  both commits: installed binary, Zap entry, daemon link output and the Zig
  output dir are all byte-identical; installed, entry and link output all
  have the sidecar; only the Zig output dir has none. The backend writes the
  sidecar on the fresh-context and selected paths.
  (The coordinator's 18/0 at 764476fd is an ordering accident of that
  environment: the Zig digest / entry key names differ per environment.)
- Fix: candidates are `.zap-cache/o/<64-hex>/<target>` only (the documented
  artifact-cache layout: build_cache.artifactPath with the SHA-256 hex key).
- No red unit test for "the backend leaves <link_output_path>.zap-symbols
  consistent" was possible: it already does (the traces above), and the
  backend paths need a real Zig context (zir-test territory).

## Red / green evidence
Binaries (ReleaseSafe, lane flags): zap-base = d3cb2a03; zap-diag = + commit 2;
zap-b1only = d3cb2a03 + 1..2 + 3 (red tests) + the B1 change alone (no
side-table fix, no B2); zap-764476fd; zap-final = HEAD against the staged fork
archive.
Probe scripts: tmp/lane-handoff/lane-c-incremental-2-probes/.

- Defect 2: red `zig ast-check src/main.zig`: use of undeclared identifier
  `incrementalBackendFailureContext` / `reportIncrementalBackendFailure`
  (96b606d5). Green: main test binary 287 pass / 3 skip (zig build test
  -Dtest-filter=incremental --summary all; main tests are never filtered);
  flat_edit_repro with zap-diag shows the Z9101 line quoted above.
- Defect 1: red `zig test src/zap_symbol_table.zig`: 17 passed, 2 failed
  (DuplicateMangledName; expected 2, found 1); `zig build test
  -Dtest-filter=mergeAndWriteSelectedSidecar`: 9 pass, 1 fail
  (DuplicateMangledName). Green: zap_symbol_table 19/19; merge filter: see
  final verification. E2E (commit 8) against zap-base: the edit's build exits
  1 (`zig test tools/cache_correctness_test.zig --test-filter "reaches only
  the entry function"`, ZAP_BINARY=zap-base: 0 passed, 1 failed).
- B2: red `zig build test -Dtest-filter="keeps the ARC ownership and analysis"`:
  compiler step 1 pass, 1 fail — after the body edit `Keep.make` (unaffected,
  returns its ARC-managed list) has no ownership table (precondition: the
  clean compile had return_source_locals and escape facts for it, and only
  `flag` was affected). Green: -Dtest-filter=incremental compiler step 70/70.
- B1 / defect 3: flat_revert_repro (edit Crate.get -> fails; revert):
  zap-base: revert build exit 0, binary prints 43 (silent wrong binary);
  zap-b1only: edit still fails (DuplicateMangledName), revert prints 42.
  (zap-b1only's revert emitted the whole program into a fresh context from
  scope=none, i.e. with NO analysis at all — exactly B2; hence B1 lands with B2.)
- Green run on the HEAD-before-9 tree (`zig build test -Dtest-filter=incremental
  --summary all`): Build Summary 55/58 steps succeeded (2 failed);
  495/501 tests passed (3 skipped, 3 failed). Failed = the environment-only
  ledger_commit_set_gate_test + 2 pre-existing zap_addr2line tests (below).
  cache_correctness: 3 pass (3 total), including the new e2e test.
- Fork: `zig build test-unit -Dtest-filter=zir_api --search-prefix
  ~/projects/zig-bootstrap/out/host -Dstatic-llvm -Dversion-string=0.16.0`:
  Build Summary 4/4 steps succeeded; 46/46 tests passed. Archive:
  `zig build lib ... -Doptimize=ReleaseSafe --prefix <worktree>/tmp/fork-install`:
  libzap_compiler.a 429,690,920 bytes (LLVM embedded).

## SPINE REQUESTS
1. Lane defect 4 (zir_builder.zig): under selective emission re-emit ONLY the
   selected modules. Since 86965d0b every type-definition change and every
   module-set change takes a fresh context, so in a selected update every
   type module, dotted empty module, specialization and vtable module already
   exists in the context with identical content; re-injecting them without
   preparing replaces their ZIR with no Zig diff.
   - Step 2 module registration (~4655): `if (selective and std.mem.indexOfScalar(u8, mod_name, '.') == null) continue;`
     -> `if (selective) continue;`
   - Steps 3.5, 3.6 (~4734-4848): run only for a whole-program emission
     (`if (!self.selectiveEmissionEnabled())`), removing both dotted bypasses.
     Step 3.7 already never matches a selection except via the closure check.
   - `shouldEmitStruct` (~4565-4582): delete the `__closure_` always-emit. It
     compares the SOURCE prefix against packed module names (`____closure__N`),
     so it never fires for closure function modules (critic Check 1); it only
     fired for the closure's TYPE module through Step 3.5.
   - Stale comment ~4770-4772 ("function-bearing leaf modules key on the same
     sanitized form"): only a flat struct with no underscore shares its name;
     dotted and underscored structs have a function module (`Probe.Box`,
     `Foo__Bar`) AND a separate type module (`Probe_Box`, `Foo_Bar`).
   Red for it: a fork guard that rejects injecting into an injected module
   that has current ZIR and no prev_zir while a prepared update is pending
   (zir_api addZirToStructImpl / addZirFromFinalized) turns today's silent
   replacement into an error; with the spine change it stays green. Not done
   here (it would break every selected update until the spine change lands).
2. Lane defect 6 (build.zig): `-Dtest-filter` reaches neither `main_tests`
   (~869, so all ~290 main tests run on every filtered run) nor
   `cache_correctness_tests` (~901, ~14 min of daemon builds) nor
   `zap_addr2line_tests` (~917). Add
   `.filters = if (test_filter) |f| &.{f} else &.{},` to those three
   `b.addTest` calls. (The cache-correctness test names avoid "incremental"
   so `-Dtest-filter=incremental` would select unit tests only.)

## New defects found (not fixed)
1. zap_addr2line_test (2 tests) fails in every `zig build test` run at
   d3cb2a03 and here: `zap addr2line` prints `Crasher.blow__up/0`, the test
   expects `Crasher.blow_up/0`. The side table records zap_local from the
   PACKED local name (`recordSymbolMapping` strips the arity from
   `func.local_name`, which P1-02-A packs by doubling underscores). Lane A's
   sidecar-names work may already cover it.
2. The component analysis of affected functions (scope=selected) is computed
   over the component program only, so an affected function's interprocedural
   summaries of unaffected callees come from nowhere (pre-existing design; the
   analyzer's treatment of an absent callee decides whether that is merely
   imprecise or unsound — worth a look by whoever owns escape analysis).
3. The daemon-identity harness had the ordering defect above (fixed here).

## Commit 11 (self-review follow-up to B2)
CachedFinalProgram's analysis/ownership tables keep the allocator of the arena
they were built in; that arena was a local in `prepare` moved BY VALUE into
FrontendIncrementalPrepared and the state, so the kept allocator pointed into
prepare's dead stack frame (reads fine, any allocation through it would write
there). The final arena is now heap-allocated (`createFinalArena` /
`destroyFinalArena`) and moves by pointer. The B2 test asserts after commit
that both cached tables' allocator is `state.final_arena`; with the by-value
arena that is the address of the local in prepare (red by construction; not
run red separately).

## Final verification (HEAD d5701ad8, zap linked against the fork archive
## built from ab8858c444 in <worktree>/tmp/fork-install)
- `zig build test -Dtest-filter=incremental --summary all`: Build Summary
  55/58 steps succeeded (2 failed); 494/500 tests passed (3 skipped, 3
  failed). compiler 70/70, main 286 pass / 3 skip (one test fewer: the dead
  emittedIncrementalGraphChanged test), cache-correctness 3/3 (10 min).
  Failed: ledger_commit_set_gate_test (environment-only, as in every lane run)
  and the 2 pre-existing zap_addr2line tests (new defect 1).
- `zig build test -Dtest-filter=mergeAndWriteSelectedSidecar --summary all`:
  55/58 steps (same 2 failed steps); 434/440 tests passed (3 skipped, 3
  failed, the same three). zir_backend merge tests 10/10.
- `zig test src/zap_symbol_table.zig`: All 19 tests passed.
- script_fixtures/run_manifest_daemon_identity_acceptance.sh (fixed check):
  18/18 PASS, "manifest-daemon identity acceptance: PASS", exit 0.
- script_fixtures/run_script_mode_acceptance.sh: 4/4 PASS, exit 0.
- Probes (zap-final): watch_repro PASS (rebuilt after the unused-struct edit,
  kept watching, SIGTERM 143); flat_revert_repro 42 -> 43 -> 42 (all builds
  exit 0); dotted_edit_repro (Probe has only main) 43 (failed at base and
  after the previous lane); dotted_edit_helper_repro 43; failed_update_repro
  43 after the reverted Zig failure (its broken step re-established the daemon
  because the `:zig.` reference changes the source topology, so it exercised
  the fresh path; the failure printed
  `error[Z9101]: incremental rebuild of the whole program in a fresh Zig
  compilation failed: CompilationFailed` after Zig's own error).
- Every daemon and watch session started was shut down (harness cleanup,
  probe `__manifest-incremental-daemon-shutdown-all`, stopped runs' daemon
  killed by pid); none of this worktree's is left.

## Cleanup
Deleted: tmp/lane-cache, tmp/lane-gcache, tmp/lane-home, tmp/lane-install,
tmp/quick-cache, tmp/quick-gcache, tmp/fork-cache, tmp/fork-gcache,
tmp/fork-install (the staged archive), tmp/scratch (binaries, logs, run
trees), the temporary evidence worktree (tmp/evidence-wt) and the fork
worktree (tmp/fork-wt; its branch `lane-c-incremental-2-fork` with
`ab8858c444` stays in ~/projects/zig), and this worktree's .zig-cache. Kept
(uncommitted): this file and lane-c-incremental-2-probes/ (repro scripts;
they expect to sit in <worktree>/tmp/scratch/probes/).

## Next step
- Orchestrator: land commits 1-10 in order (6 before 7) and the fork commit;
  rebuild the shared fork archive from the fork branch when convenient (Zap
  does not need the removed exports either way).
- Spine: requests 1 and 2.
- Ledger: incremental-2 (defects 1, 2, 3 = critic B1, 5) closed; critic B2,
  B3, Check 5 closed; the sidecar "regression" reclassified as a harness
  defect (fixed); defect 4 and 6 open as SPINE REQUESTS; new defects 1-2.
