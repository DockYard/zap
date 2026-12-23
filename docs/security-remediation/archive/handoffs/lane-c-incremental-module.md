# Lane C — incremental-module: incremental rebuild selects a module the Zig compilation does not have

Program: P0-07 campaign, lane C, item `incremental-module`.
Branch: `lane-c-incremental-module` (base `3bf2596c`, campaign branch
`security/remediation-wave-4-p0-07-pattern-identity`).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a3dfd77c0be732e63

STATUS: DONE for the item and for the coordinator's scope addition
(frontend graph owner encoding, "Foo_Bar miss"; section "Scope addition").
No fork change was needed (see "Fork"). One new defect in the same subsystem
found and NOT fixed (new defect 1: a selected update that re-emits the root
but not the entry function's struct fails with a silent BackendError — it
kills a watch session too).

## Commits (land in order)
- `7101f303` test(incremental): red — a selected update names a dotted struct's module by its dotted name, and a dotted type's namespace prefix is no module
- `07c836b9` fix(incremental): a selected update names each module as the ZIR backend emits it
- `e93273c6` test(incremental): red — a structural rebuild emits the whole program into a fresh Zig context
- `c57a075d` test(cache): red — daemon rebuilds of dotted structs and structural edits report what clean builds report
- `ff62f87b` fix(incremental): a structural rebuild emits the whole program into a fresh Zig context
- `9479ef46` test(cache): stop the daemon before the clean build deletes .zap-cache
- `9f611c8f` test(incremental): red — a body edit in a struct with an underscore in a segment is compiled
- `ca4d8baf` fix(incremental): IR function nodes key their struct by its source name, like every other frontend graph key

Files: src/main.zig, src/zir_backend.zig, tools/cache_correctness_test.zig;
for the scope addition src/compiler.zig (incremental-graph code only, as the
coordinator allowed) and src/ast.zig (the decoder beside the encoder).

## Root cause (two independent defects behind the three sightings)

1. **Wrong module names.** The ZIR backend emits a struct's functions into
   the module named by the functions' `struct_name` verbatim. Since the
   P1-02-A injective prefix (IR `structNameToPrefix`), a dotted struct's
   prefix is dotted: functions of `OptimizeProbe.Note` live in module
   `OptimizeProbe.Note` (`emitCrossStructCall` imports `@import("Probe.Box")`).
   The incremental session (`normalizeIncrementalSelectionForBackend`, from
   042b3729, May 2026) dot-sanitized every selected name (`OptimizeProbe_Note`)
   and matched names dot/underscore-blind. The sanitized name is either
   - no module at all (a field-less dotted struct): `prepare_update selected
     unknown module 'OptimizeProbe_Note'` → BackendError (sighting 1, the
     watch session), or
   - the struct's SEPARATE type-only module (Step 3.5 `Probe_Box`), which
     prepares fine while the selected emission (`shouldEmitStruct`, exact
     compare) never re-emits the function module `Probe.Box`: **the build
     succeeds and the binary still runs the old code** (silent stale binary;
     repro below prints 42 instead of 43 at base).
   Type definitions were also hashed into the module of their namespace
   prefix (`typeDefOwnerName`: `Probe` for `Probe.Box`, `Stream` for
   `Stream.Unfold`) — names of no module (leftover of the deleted `.nested`
   layout; under the ratified design every dotted type is a standalone module).
2. **In-place force-full.** A frontend force-full rebuild (function layout
   change: any added/removed function; B1(b)'s ARC-stage variants; a changed
   type definition) prepared every hash-key module of the persistent context
   in place with force-all source-hash invalidation. With the sanitized names
   this selected `Stream_Unfold` (sighting 2 / lane A B1(b): reproduced at
   base WITHOUT B1(b) by adding one function to BoolDep). With correct names
   it is still wrong: the backend also emits type, specialization and vtable
   modules no function selection names, so they are re-injected without
   preparation (Step 3.5/3.6 dotted bypass) or not re-emitted at all, and Zig
   keeps their old analysis: after adding a field, `no field named 'bonus' in
   struct 'Probe_Box'`.

The fork's zir_api is correct: it resolves modules through the root module's
dependency table, rejects a name it never created, and validates every
selected file before mutating any state.

## What changed
- Module identity = the backend's emitted name. Removed the normalization
  (`normalizeIncrementalSelectionForBackend`, `OwnedIncrementalModuleSelection`,
  `incrementalModuleNamesEqual`, fuzzy `...ContainsIncrementalName`) and
  `typeDefOwnerName`. Type definitions feed one
  `ComputedIncrementalHashes.type_definitions_hash` (stored as
  `IncrementalWatchState.type_definitions_hash`).
- `IncrementalBackendPlan = union { selected: IncrementalModuleSelection,
  fresh_context }` (`planIncrementalBackendUpdate`). `fresh_context` when the
  frontend forced a full rebuild, the type-definition hash changed, a
  function module appeared/disappeared, or the root went away
  (`incrementalEmittedLayoutChanged`). Module-set changes used to return
  `ContextInvalidated` (tearing down the frontend state too); they now take a
  fresh backend context inside the same rebuild.
- Fresh context: `IncrementalWatchState.zir_ctx` is optional; `init` no longer
  creates the context, it pins what creation needs (new field
  `concurrency_kernel_object_path`). `backendContextOptions` is the single
  source of the creation options (and the base of `backendOptions`);
  `createBackendContext` / `discardBackendContext`. The first rebuild and
  every `fresh_context` rebuild discard the old context, create one, and
  inject the whole program. A failed fresh-context update discards the
  context (it holds a program the stored hashes do not describe), so the
  next rebuild starts fresh. Contexts are strictly sequential (the Zig
  compilation's thread-id pool is process-global; one link directory).
- zir_backend: `prepareSelectedUpdate` loses the invalidation parameter;
  `SelectedUpdateInvalidationPolicy`, `forceInvalidatePreparedFile/Root` and the
  `zir_compilation_invalidate_file/root` externs are removed (no producer left).
- Trace lines: `backend-selection prepared=… invalidation=…` →
  `backend-plan plan=selected|fresh_context force_full=… affected_functions=…`;
  `rebuild-summary` carries `plan=` instead of `invalidation=`; selection items
  are labelled `selected`.

## Red / green evidence
Binaries: base = 3bf2596c (`tmp/scratch/zap-base`), cycle 1 = 07c836b9,
cycle 2 = ff62f87b (zap built `-Doptimize=ReleaseSafe` with the lane flags).

Unit (`zig build test -Dtest-filter=incremental`, lane flags, --prefix in tmp):
- red (7101f303): 476/485 passed, 6 skipped, 3 failed = the two new tests
  ("expected 1, found 2"; dotted selection `OptimizeProbe_Note`) + the
  environment-only `ledger_commit_set_gate_test`.
- green (07c836b9): 478/485, 6 skipped, 1 failed (ledger gate only).
- red (e93273c6): `zig ast-check src/main.zig` — use of undeclared identifier
  `IncrementalEmittedBaseline` / `planIncrementalBackendUpdate` (plan API absent).
- green (ff62f87b): 483/490, 6 skipped, 1 failed (ledger gate only). The main
  test binary run directly lists all 19 incremental tests OK
  (280 passed; 3 skipped; 0 failed), including the 5
  "incremental backend plan takes a fresh context for …" tests.

tools/cache_correctness_test.zig (both tests, compiled binary run with
`ZAP_BINARY=<binary>`, HOME/XDG in tmp):
- base: "manifest cache invalidates …" OK; new "manifest daemon rebuilds of
  dotted structs and structural edits match clean builds" FAIL at the
  unused-struct step: `zir_api: prepare_update selected unknown module
  'CacheBug_Note'` / `incremental daemon build failed: BackendError`.
- cycle 1: first OK; new FAIL at the field-change step: `CacheBug.Box.zig:1:1:
  error: no field named 'bonus' in struct 'CacheBug_Box'`.
- cycle 2: "All 2 tests passed."
(The new test was named "manifest incremental rebuilds …" in the binary that
ran; renamed afterwards so `-Dtest-filter=incremental` selects only unit tests.
Final tree: `zig build test -Dtest-filter='manifest daemon rebuilds'` — see
"Final e2e" below.)

Daemon repro scripts (kept in tmp/lane-handoff/lane-c-incremental-module-probes/;
they expect to sit in this worktree's tmp/scratch/ with cachebug-template beside
them; one daemon session each):
| repro | base | cycle 1 | cycle 2 |
|---|---|---|---|
| unused dotted struct doc edit (watch sighting, daemon shape) | `unknown module 'OptimizeProbe_Note'`, BackendError | OK | OK (plan=selected, 1 module) |
| dotted struct method edit, main reaches it via `Probe.read` | build exit 0, **prints 42 (stale)** | prints 43 | prints 43 (plan=selected: Probe.Box, Probe, root) |
| add a function to BoolDep (force-full; lane A's shape without B1(b)) | `unknown module 'Stream_Unfold'` | 2 tests, 2 failures (correct) | 2 tests, 2 failures (plan=fresh_context) |
| add a field to Probe.Box (type definition change) | — | `no field named 'bonus' in struct 'Probe_Box'` | prints 43 (plan=fresh_context) |
| dotted (or flat) struct method edit, struct used only by main | BackendError (silent) | BackendError (silent) | BackendError (silent) = new defect 1 |

Watch session (`zap build optimize_probe --watch`, then edit the doc string of
unused `OptimizeProbe.Note`; watch_repro.sh):
- base: "zir_api: prepare_update selected unknown module 'OptimizeProbe_Note'",
  "Incremental build failed (BackendError)", "error: BackendError", the session
  exits with status 1 (the sighting, reproduced).
- ff62f87b: "PASS: the session rebuilt after the unused-struct edit and keeps
  watching"; SIGTERM ends it with 143.

Acceptance (HOME/XDG/TMPDIR inside the worktree), with the ff62f87b binary and
again with the final ca4d8baf binary:
- script_fixtures/run_manifest_daemon_identity_acceptance.sh: PASS (16 PASS lines, 0 FAIL) both times.
- script_fixtures/run_script_mode_acceptance.sh: PASS (3/3 cells) both times.
- watch_repro.sh with the final binary: PASS (rebuilt, kept watching, SIGTERM 143).

## Scope addition: frontend graph owner encoding (critic-stale-symbols Check 4)
Defect (confirmed by red, not only by reading): the frontend incremental graph
keys struct surfaces, declaration owners and the invalidated-struct sets by the
struct's SOURCE name (`Foo_Bar`, `Tool.Entry_Point`), while IR function nodes
took their owner from `ir.Function.struct_name`, the packed symbol prefix
(`Foo__Bar`, `Tool.Entry__Point`). For a struct with `_` in a segment, a body
edit's changed root mapped to no IR function (`unmapped_function_body_node`),
the fallback seeding's `.`/`_` normalizer could not bridge `Foo_Bar` and
`Foo__Bar`, nothing was affected, and the rebuild returned the cached final
program: the edit was silently not compiled.
Fix (`ca4d8baf`): the graph keeps source names everywhere (they also feed the
frontend's struct caches through `invalidated_structs`, so encoding the AST
side instead would have needed decoding there). The IR side decodes
`struct_name` through `ast.structSourceNameFromSymbolPrefix`, the exact inverse
of the one encoder `ast.structSymbolPrefix` (doubling of every underscore
makes it injective; an odd underscore run is rejected → IrFailed), at the three
IR→graph points: `frontendFunctionOwnerKey` (all function body/signature keys,
which now take the allocator), the struct-surface edge in
`augmentFrontendGraphWithFunctions`, and `seedAffectedFunctionsFromStructs`
(exact comparison). `incrementalStructNameByte`, `incrementalStructNamesEqual`
and `structSetContainsIncrementalName` are deleted. No ir.zig change (the
alternative of carrying the source name on `ir.Function` would be a spine edit).
The backend side needs nothing: module names stay the IR prefix verbatim
(`Foo__Bar`), which is what the ZIR builder registers.
Reachability: `validateOneStructPerFile` rejects `Foo_Bar` in project files
(`foo_bar.zap` expects `FooBar`), so the shape arises from dependency packages
(validation skipped) and synthesized structs (`__ZapScriptMain`,
`__closure_N`).
Red (`9f611c8f`, `zig build test -Dtest-filter='recompiles a body edit'`):
"incremental frontend recompiles a body edit in a struct whose name has an
underscore" and "... in a dotted struct whose segment has an underscore": both
`expected false, found true` (FrontendIncrementalState.prepare, then the CTFE
interpreter runs the rebuilt `flag/0`).
Green (`ca4d8baf`): `-Dtest-filter=incremental` 485/492 passed, 6 skipped,
1 failed (ledger gate only); `-Dtest-filter=P1-02-A` 441/448, 6 skipped,
1 failed (ledger gate only; includes the new decoder round-trip test); the
compiler test binary run directly: "All 69 tests passed", both new tests OK.
Note: `-Dtest-filter` does not filter tools/cache_correctness_test.zig, so each
of these runs also ran both cache-correctness tests against the freshly built
zap; they passed every time.

## B1(b) check (brief step 3)
The B1(b)-only diff is `git diff ff496fda 5334a1ed` (lane A's landable tip vs
its WIP). Applied on ff62f87b it conflicts with the landed a683230d in two
places; resolution (check build only): the B1(b) query
`collectSelfTailOwnedBorrowedSlotArguments` reads a `*const ir.Function`, so
a683230d's mutating `markSelfTailBorrowedChainsBorrowed` moves from the shared
`collectSelfTailBorrowThroughInfo` to its classifying caller; the verifier keeps
a683230d's `checkBorrowedUnionOperand` arm. Rebased diff kept at
tmp/lane-handoff/lane-c-incremental-module-b1b-rebased.patch (not committed;
temp branch deleted).
cachebug (lane A's script, this worktree's paths, plus a restore step), B1(b)
binary: clean 2 tests, 0 failures → broken: `frontend-final-summary scope=all
reason=function-layout-or-identity-change … force_full=true`,
`backend-plan plan=fresh_context`, "BoolDepTest - negate flips true/false",
2 tests, 2 failures → restored: plan=fresh_context, 2 tests, 0 failures.
tools/cache_correctness_test.zig with the B1(b) binary: "All 2 tests passed"
(lane A's failing "manifest cache invalidates dependency edits consistently
with clean test builds" now passes, and so does the new test).
So B1(b) is CORRECT on top of this fix, but every rebuild of a program with a
split function is a fresh-context full backend rebuild (no incremental reuse)
until the SPINE REQUEST below lands.

## SPINE REQUEST (compiler.zig) — needed before B1(b) lands, not for this item
`compileStructByStructIncrementalFinal` compares the NEW pre-final program with
the CACHED FINAL program (`finalFunctionLayoutStable`,
`unaffectedFunctionIdentitiesStable`) and `mergeCachedAndAffectedFinalProgram`
looks affected/unaffected functions up by id in pre-final vs final. Any
function the ARC stage creates inside `finishMergedIr` (B1(b)'s
`F$owned_tail` variants; gap-#302's `F$owned302` under clone-on-share
managers) makes the cached final layout differ from every pre-final layout, so
every rebuild goes force-full. Required change: keep the cached PRE-final
layout (function ids/names/structs) beside the cached final program in
`FrontendIncrementalState` and compare pre-final with pre-final; make the merge
carry each affected function's ARC-stage variants from the component result and
each unaffected function's variants from the cached final program; give
variants a stable identity derived from their source function (not max+1).
With this lane's fix a force-full is correct (fresh context), so this request
is about incremental speed under B1(b), not correctness.

## New defects found (not fixed)
1. **Selected update with the root but not the entry function's struct fails
   silently (BackendError; kills a watch session).** The ZIR builder records
   the entry function in the symbol-table side table with `zap_struct` = its
   struct (`recordSymbolMapping`, mangled `main`/root-process entry); the
   selected sidecar merge (`zir_backend.mergeAndWriteSelectedSidecar` →
   `Builder.adoptFromSidecar`) drops prior entries only for selected structs
   and, with `include_root`, for NULL-struct entries (its doc still says entry
   entries are null-struct). When an edit affects `main` (root re-emitted) but
   no other function of main's struct, the prior `main` entry is adopted AND
   re-recorded → `encode` → `error.DuplicateMangledName` (by code reading; the
   daemon only reports BackendError, no diagnostic). Repro:
   tmp/scratch/flat_edit_repro.sh and dotted_edit_repro.sh (struct Probe has
   only `main`, which calls the edited struct): build exit 1, BackendError, at
   base and after this fix; passes when main's struct also has an affected
   function (dotted_edit_helper_repro.sh). Suggested fix: the rebuild is
   authoritative for every mangled symbol it re-recorded — adopt a prior entry
   only when its mangled name is absent from the rebuilt set (and its struct is
   not selected / it is not a root entry when the root is re-emitted).
2. Backend failures in a selected update carry no diagnostic: sidecar merge,
   injection and output-publication errors surface only as
   `incremental daemon build failed: BackendError`.
3. A failed selected update (Zig update failure after `updateZirRefs`
   consumed `prev_zir`) leaves the persistent context holding the failed
   program's ZIR while the stored hashes describe the last success; a later
   selected update keeps that ZIR in modules it does not select (stale if the
   failed edit was reverted). The fresh-context path now discards its context
   on failure; the selected path does not (pre-existing).
4. In every selected update the backend re-injects all dotted type modules
   (Step 3.5/3.6 dotted bypass) and unselected `__closure_N` modules without
   preparing them, replacing their ZIR without a Zig diff. Harmless only while
   that ZIR is byte-identical (type definitions are stable in a selected
   update now that type changes take a fresh context). The fork could reject
   injecting into an injected, unprepared module during an incremental update.
5. Dead code left alone: `emittedIncrementalGraphChanged` (main.zig, test-only),
   `zir_backend.prepareUpdate` / `injectPreparedAndUpdate` (no callers), the
   fork's `zir_compilation_invalidate_file` / `_root` exports (no Zap caller
   after this item; still covered by fork tests).
6. The incremental session's function-module naming rule ("module =
   `struct_name` verbatim") lives in `zir_builder` Step 3 only implicitly;
   a spine-owned `zir_builder` helper naming a function's module would make it
   a single source of truth (suggestion, not required).
7. `zig build test -Dtest-filter=<f>` does not filter
   tools/cache_correctness_test.zig (build.zig's `cache_correctness_tests`
   gets no filter), so every filtered run also runs both cache-correctness
   tests (about 10 minutes, daemons in .zig-cache/tmp).
8. Both cache-correctness tests delete `.zap-cache` under a running daemon
   before their clean builds; the existing test still does, so its first
   daemon is orphaned until the 5-minute idle timeout (the new test now shuts
   its daemon down first, `9479ef46`).

## Cleanup
Deleted: tmp/lane-cache, tmp/lane-gcache, tmp/lane-home, tmp/lane-install,
tmp/scratch (zap binaries, logs, run trees), the worktree's .zig-cache, the
B1(b) staging prefix and the temporary branch. No daemon or build of this
worktree is left running. Kept (uncommitted): this file,
lane-c-incremental-module-b1b-rebased.patch and
lane-c-incremental-module-probes/ (repro scripts + cachebug template).

## Fork
No fork change: zir_api's module resolution was never wrong (the defect was the
Zap session asking for modules the backend never emits, and preparing in place
what needed a fresh context). No fork worktree or staging archive was created.

## Next step
- Orchestrator: land the eight commits.
- Ledger: incremental-module closed (unknown-module selection, stale dotted
  re-emission, in-place force-full) and the critic's frontend-graph owner
  item closed; new defect 1 as an item (watch-killing).
- Lane A / B1(b): rebase the WIP over a683230d as described, then land after
  the SPINE REQUEST (or accept fresh-context rebuilds meanwhile).
