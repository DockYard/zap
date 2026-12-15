# Lane C / zap-run handoff

Lane: lane-c. Item: zap-run (`zap run <script>` fails for every script at the campaign tip).
Branch: `lane-c-zap-run` (based on 07e8e068), worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a667388f214ed6815`.

## Commits (landing order)

1. `ac4df8b8` fix(script): resolve the root entry through the IR's injective struct encoding
   - src/main.zig, src/ast.zig, src/builder.zig (doc), src/parser.zig (doc),
     script_fixtures/run_script_mode_acceptance.sh + 3 fixtures.
2. `69b34a4f` fix(desugar): a lifted __for_N helper lands in the container of its caller
   - src/desugar.zig.

No spine files touched.

## Root cause (the zap-run failure)

At 07e8e068, `zap run hello.zap` printed a type error (see "residual
diagnostic" below), then failed in the backend with
`root source file struct 'script' has no member named 'main'` (exit 1). The
type error is not what fails the build; the missing `main` is.

The root spec `__ZapScriptMain.main/1` is turned into an IR symbol by a mangler
in `src/main.zig` (two copies: `compileAndLink`, and the incremental watch
path). It predates the P1-02-A injective symbol scheme: it joins struct
segments with `_` and does not escape underscores. Since 20607cc7 (2026-08-06,
"P1-02-A injective symbol mangling end to end") the IR escapes `_` to `__` in
struct names, so the IR names the script's main `____ZapScriptMain__main__1`
while main.zig looked for `__ZapScriptMain__main__1`. `ir_program.entry` stayed
unset, and the backend emitted no `main`. Dotted manifest roots broke the same
way since 32da02bd (same day: segments join with `.`): `Zap.Doc.Runner.main/1`
and `TestConcurrencyTraced.TestRunner.main/1` in build.zap.

Introduced by 20607cc7. This predates the parallel-lane campaign (CS-54 /
efc6b4a1, 2026-11-27) by 408 commits; it is P1-02-A fallout from August. No
bisect build was run: the mismatch follows directly from the code (the main.zig
mangler is unchanged since 397b95c2, and `escapeUnderscoresForSymbol` /
`structNameToPrefix` changed only in 20607cc7 and 32da02bd). Building August
commits against today's fork lib would not link anyway.

Why nothing caught it: the end-to-end script tests live in
`src/zir_integration_tests.zig` ("CLI script: ..."), which runs only under
`zig build zir-test`. The one script-mode test inside `zig build test`,
`tools/zap_addr2line_test.zig`, turns "could not build the crasher" into
`error.SkipZigTest`, so it skipped quietly.

## Fix

- `ast.structSymbolPrefix(allocator, segments)` (src/ast.zig, beside
  `escapeUnderscoresForSymbol`) is the struct half of the injective encoding:
  each segment's underscores are escaped and the segments are joined with `.`.
- main.zig: both copies of the mangler are replaced by `resolveRootEntry` /
  `rootEntryIrSymbol`, which build
  `{ast.structSymbolPrefix(segments)}__{ir.mangleSymbolForZig(fn)}__{arity}`.

## desugarProgram top-level helper flush (the critic's point)

This was not the cause. Script mode hoists `main/1` into the `__ZapScriptMain`
struct in the parser, so a `for` in a script's main goes through
`desugarStruct`, which does flush helpers. Evidence: with only commit 1
applied, `script_mode_for_in_main.zap` passes (`2,4,6`).

It is still a real defect class, fixed in commit 2. Only `desugarStruct`
emitted `pending_helpers`:
- A top-level function's helper was dropped. This is latent: the parser
  produces no top-level functions today.
- A `pub error` method's helper was dropped. This is reachable from source
  (`desugarErrorDecl` desugars the error's own methods).

Each container now opens and closes its own helper list and emits the helpers
beside its functions.

## Red / green evidence

All builds used the lane-common command with my own caches.

Red at 07e8e068 (tip binary):
- `HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib ZAP_LIB_DIR=<wt>/lib zap run tmp/scripts/hello.zap`
  -> exit 1, `root source file struct 'script' has no member named 'main'`.
  The IR dump (`ZAP_DUMP_IR_FN=ZapScriptMain`) shows the function as
  `____ZapScriptMain__main__1`.

Unit tests: `zig build test -Dtest-filter=<f> ...` with the lane flags. The
main.zig test target ignores the filter and runs all 263 tests; the module
target applies it.
- Red (main.zig with the extracted old mangler and the new tests):
  `run test 258 pass, 3 skip, 2 fail (263 total)`:
  - `root entry: the script wrapper's main/1 ...` derived `__ZapScriptMain__main__1`, which names no IR function.
  - `root entry: a dotted manifest root ...` derived `Tool_Entry_Point__main__1`, which names no IR function.
- After commit 1, `-Dtest-filter=P1-02-A`: main.zig 263/263 green. Module
  tests `11 pass, 2 fail (13 total)`; the 2 failures are the new desugar
  tests (red: "expected 1, found 0" for the top-level case and the `pub error`
  case). Build Summary: 406/415 passed, 3 failed (those 2 + the ledger gate).
- After commit 2, `-Dtest-filter=P1-02-A`: Build Summary
  `56/58 steps succeeded (1 failed); 408/415 tests passed (6 skipped, 1 failed)`.
  The only failure is `ledger_commit_set_gate_test` ("the ACTIVE commit set is
  anchored to the BRANCH TIP"): `fdce4d0` and `07e8e06` are unnamed in
  CS-65. That is the orchestrator's ledger state, not this lane's.
  The 3 addr2line skips remain (see defect 2).

Script mode, final binary:
- `ZAP=<wt>/tmp/lane-install/bin/zap script_fixtures/run_script_mode_acceptance.sh`
  -> 3/3 PASS (trivial main; `for` in main; `Process.self` in main). It also
  passed 3/3 with only commit 1 applied.
- `script_fixtures/run_literal_adoption_acceptance.sh` (script-mode corpus)
  -> 36 PASS, 0 FAIL, exit 0.
- An ad-hoc script with a local struct, `System.arg_count`, and `return 3`:
  `zap run s.zap alpha -- beta` -> prints `hello argc=3`, exits 3.
- `zap test -Doptimize=Debug -Druntime-concurrency=on test/for_comprehension_test.zap`
  -> 11 tests, 0 failures.
- Not run (forbidden): `zig build zir-test`. The "CLI script: ..." tests in
  src/zir_integration_tests.zig should go green with commit 1, except where
  defects 2 and 4 below apply.

## New defects found (not fixed: spine files or out of scope)

1. **Residual diagnostic on every `zap run`.** Every script prints
   `error: argument 1 expects callable 'fn() -> Nil', got 'Function'`. The
   primary span is 0..0, attributed to lib/callable.zap; the note points at
   lib/process.zap:238. The build still succeeds and the script runs (exit 0).
   This is the "frontend error at lib/process.zap:238" that the CD-07 lane saw.
   - Source: script mode compiles the whole stdlib (`struct_order = null`), so
     `Socket.Server` (lib/socket/server.zap:157, `use Server`) is type-checked.
     Its generated `start_link` calls
     `Process.spawn_link(&Socket.Server.zap_server_entry/0)`, built by
     `make_call("&", ...)` in lib/server.zap:566.
     `resolveFunctionRefSignature` (types.zig:5289) returns null, so the ref
     types as `Function`.
   - Why it doesn't fail the build: compiler.zig ~7072 drops a struct whose
     type check fails semantically (`compileSingleStructHir(...) orelse
     continue`) and relies on the backend to fail on an undeclared identifier
     (comment ~7320). Nothing references Socket.Server, so a rendered error is
     treated as non-fatal.
   - Not verified whether manifest builds that reach Socket.Server see it.
     Root cause not found. Spine files: types.zig / compiler.zig.
2. **Uncaught `raise` reaching a script's main fails to link.** For example,
   tools/zap_addr2line_test.zig's crasher fails with
   `struct 'Kernel' has no member named 'abort_recoverable_raise__0'`, plus
   `ErrorVTable_for_RuntimeError ... expected type 'zap_runtime.ProtocolBoxVTableHeader'`.
   - Same P1-02-A class: zir_builder.zig:1973 hardcodes
     `emitCrossStructCall("Kernel", "abort_recoverable_raise__0", ...)`, but
     the IR's local name is now `abort__recoverable__raise__0`. ir.zig:22029
     hardcodes `recoverable_raise_sink_call_name = "Kernel__recoverable_raise__1"`
     (IR now: `Kernel__recoverable__raise__1`).
   - The ProtocolBoxVTableHeader error may cascade from the first or be
     separate; not isolated.
   - SPINE REQUEST: derive both symbols through the injective encoding.
     zir_builder.zig:1973 should take the local name
     `ir.mangleSymbolForZig("abort_recoverable_raise") ++ "__0"`, i.e.
     `"abort__recoverable__raise__0"`. ir.zig:22029 should be
     `"Kernel__recoverable__raise__1"`. Both literals also hardcode stdlib
     names in the compiler, against CLAUDE.md, which is pre-existing.
   - Red test available: tools/zap_addr2line_test.zig (currently skips; it
     should then pass).
3. **ctfe.zig:7723 `structNameToPrefix`** still joins segments with `_` and
   does not escape, while its doc says "matching IR builder convention". It is
   another stale P1-02-A consumer and should use `ast.structSymbolPrefix`.
   Not exercised by this item.
4. **Using a script's `main/1` `args` as a list fails in codegen.**
   `String.join(args, "+")` fails with
   `expected type '?*const zap_runtime.List([]const u8)', found '[]const [*:0]const u8'`:
   the entry's `[String]` parameter is the raw argv slice. The existing CLI
   tests only use `System.arg_count/arg_at`. Not investigated.
5. **Shared-helper follow-up (SPINE REQUEST, cleanup).**
   `IrBuilder.structNameToPrefix` (ir.zig:21821) and
   `HirBuilder.structNameToString` (hir.zig:10470) each inline the same
   escape-and-join-with-dots loop. They should call `ast.structSymbolPrefix`
   with the interned segment texts, so all three places share one encoding.
6. tools/zap_addr2line_test.zig turns "fixture did not build" into a skip,
   which hid this item's regression for months.
7. Pre-existing and unrelated: a `zig build test` guard step prints
   `AGGREGATOR for declaration ... has no backticked src/<dir>/ subtree token`
   about src/root.zig:123. It is noise on a passing step.

## Next step

Land `ac4df8b8` and `69b34a4f`. Spine lane: SPINE REQUEST in defect 2 (raise
symbols), then defect 5 (prefix dedupe). Defect 1 needs its own root-cause item.
