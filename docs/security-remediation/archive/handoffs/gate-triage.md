# gate-triage handoff (Lane C, item gate-triage)

Program: P0-07 campaign, red regression gates golden-corpus, abort-json-acceptance,
crash-portability-acceptance, tracking-leak-freedom at d3cb2a03.

Branch `gate-triage` in worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a1038cbedc0041900`, based on
`security/remediation-wave-4-p0-07-pattern-identity` (d3cb2a03).

## Commits (d3cb2a03..gate-triage)

| sha | what |
|---|---|
| e041aa1a | test(protocol): protocol_test's `Point` -> `ReturnedPoint` (struct_test owns `Point` in the merged corpus) |
| aa31edc9 | fix(cli): `compileProjectFrontend` returns `error.FrontendError` once the front end recorded an error (FIX B, **needs S1 first**) |
| f25bcd2f | fix(cli): `compileAndLinkOrIce` exits 1 on an already-reported failure instead of returning it out of `main` (FIX A) + `script_fixtures/run_compile_failure_report_acceptance.sh` |
| 37550948 | test(golden): type_error_two_sided / undefined_name captures end at their diagnostics |
| 3a62f874 | test(golden): runtime_raise has no `Kernel.abort_recoverable_raise/0` frame (P0-01 CP2 intent) |
| 5e13ddae | test(golden): index_error fixture struct `IndexError` -> `OutOfBoundsRead` (stdlib owns `IndexError`) |

**LANDING ORDER: aa31edc9 must land together with or after SPINE REQUEST S1.** Without S1
every script-mode compile records the spurious stdlib error (below), and aa31edc9 turns it
into a failed build for every `zap run`, single-file `zap test` and anything that builds a
script (e.g. tools/zap_addr2line_test.zig). All other commits are independent.

## Probe points used

Builds per probe from `git archive` snapshots, Debug, own caches under tmp/.

- 6e7c913d (CS-53, 09-25): builds; script mode itself broken there (hello: "struct 'script'
  has no member named 'main'"), so only used to show the callable error is older.
- 37d86067 (CS-68, before 4c688c0f and 227476d0): range-start reference.
- 0fb7be27 (CS-69): after 4c688c0f + 227476d0.
- d3cb2a03 (HEAD).
- 00676d9f (campaign base on main) does NOT build against the current fork
  (`Io.File.Atomic.OwnedResult`, zir_backend.zig:812/936), so nothing older than 09-25
  can be probed with today's fork.
- "pre-existing" below = present at 37d86067 (CS-68), i.e. before the brief's whole range.

## Table: gate -> failure -> first bad -> root cause -> fixed / owner

| gate | failure | first bad | root cause | fixed / owner |
|---|---|---|---|---|
| all script gates | first diagnostic of every `zap run`: `argument 1 expects callable fn() -> Nil, got Function` (process.zap:252, span callable.zap:0) | pre-existing (present at 6e7c913d 09-25 and CS-68) | Script mode passes `struct_order = null` (main.zig:1775), so `collectAllFromUnits` uses `legacyMacroExpandAndDesugar` (compiler.zig:5764), which desugars the macro-expanded program against the PRE-expansion scope graph: unlike `expandAndDesugarStagedStruct` (compiler.zig:6481-6482) it never calls `reCollectFunctionsInProgram` / `updateImplDeclsInProgram`. `Desugarer.etaExpandFunctionRefArg` resolves `&zap_server_entry/0` through the struct scope's function families; the `use Server`-generated functions are not there (instrumented: Socket.Server's scope held its 32 hand-written families, none generated), so the ref stays a `function_ref`, types as the reflective `Function` struct and fails against `fn() -> Nil`. Hits EVERY `use Server` struct in a script (verified with user structs `Foo.Counter`, `PlainCounter`, `Bar.Server`; the identical zero-span diagnostic is rendered once). The failing struct is then dropped from the merged program by the per-struct continue, so a script that USES Socket.Server or its own use-Server struct fails in the backend. | **SPINE REQUEST S1** (compiler.zig). Verified in a scratch build: callable error gone (hello, user use-Server struct, all gates) |
| golden type_error_two_sided txt/json; harness | after the type errors: `root __ZapScriptMain.main/1 ... names no function` + `error: RootEntryUnresolved` + Zig error-return trace | 227476d0 (CS-69 set; absent at CS-68, present at 0fb7be27) | (a) `compileProjectFrontend` handed on a program after the front end rendered errors (compiler.zig:7484 says "callers gate on errorCount()"; main.zig never did) -- pre-existing, it used to surface as backend noise; (b) 227476d0 made the dropped `main` a fail-closed RootEntryUnresolved, and `compileAndLinkOrIce` returned that already-reported error out of `main` -> Zig trace | aa31edc9 (gate) + f25bcd2f (boundary). Golden 37550948 |
| golden undefined_name txt/json | backend `use of undeclared identifier 'UndefinedName__greet__0'` block + ICE `Z9100 ... CompilationFailed` instead of golden's `Error: compilation failed` | pre-existing (CS-68 already ICE Z9100) | same as (a) above: the backend compiled a program missing the failed function | aa31edc9 + golden 37550948 (output is now the diagnostic only) |
| golden runtime_raise | no `Kernel.abort_recoverable_raise/0` frame | 13b9c5af (P0-01 CP2), intended (09f7bb4c pins it) | intended behaviour change | golden 3a62f874 |
| golden runtime_raise, arithmetic_overflow, index_error (txt+json); crash-portability native frames | backtrace/ERT name the root as `script.zap_root_process_main` and add 4 runtime frames: `zap_runtime.RootProcessTrampoline(...).run`, `abi.spawnTrampoline`, `scheduler.processFiberEntry`, `fiber_context.fiberMain` | pre-existing (CS-68 div_zero shows them) | concurrency is on by default; the root process runs on a fiber and the crash renderer neither trims frames below the user entry nor names the entry as the user's `main`. With `-Druntime-concurrency=off` runtime_raise, arithmetic_overflow and leak_report match the goldens byte for byte | **owner: runtime** (crash-report backtrace for the root process) |
| golden leak_report txt/json | raw `LEAK: ptr=0xADDR, size=40, alignment=8` (before `done`) instead of the rendered warning + summary / JSON record | not determinable in range: at CS-68/69 the fixture did not compile (CD-16 vtable header, fixed by d8e6a485) | under concurrency-on the root process's Tracking manager is deinit'd with no leak sink installed, so `trackingDeinit` -> `dispatchLeakRecord` (src/memory/tracking/manager.zig ~774-812) falls back to the legacy raw line; `-Druntime-concurrency=off` matches the golden exactly | **owner: runtime/memory** (per-process manager teardown must install the runtime leak renderer sink) |
| golden + abort-json index_error | `struct 'IndexError' is already defined` (name domain), fixture vs lib/error.zap:187 | pre-existing (CS-68; 4c688c0f only added the "first defined here" note) | the fixture declared `pub struct IndexError`; the stdlib owns `IndexError`. One owner per type-level name is correct | fixture rename 5e13ddae (abort-json index_error PASSES) |
| golden index_error txt (remaining) | `OutOfBoundsRead.read__past__end/0`, `OutOfBoundsRead.List__get____i64__2__anon_N at <FIXTURE>:67` instead of `read_past_end/0`, `List_get__i64__2__anon_N at <FIXTURE>:57` | pre-existing (CS-68 renders `read__past__end/0` too) | backtrace symbols show the IR's injective encoding (`_` escaped as `__`) for function names with underscores; the List.get specialization frame is attributed to the fixture file | **owner: symbols/backtrace** (runtime symbolizer or the emitted DWARF names); golden keeps the correct spellings |
| abort-json runtime_raise, arithmetic_overflow | first diagnostic is the typecheck callable error | pre-existing | S1 | with S1: PASS 3/3 |
| crash-portability native (Phase-2.b) | stack overflow reports `** (bus_error)` not `** (segmentation_fault)` | pre-existing (CS-68) | the fiber stack guard-page hit arrives as SIGBUS on macOS and the handler classifies by signal number | **owner: runtime** (classify a guard-page fault address as stack overflow / segmentation_fault whatever the signal) |
| crash-portability WASI 1) and 2) | no artifact ("failed to open wasm module ''") | pre-existing (CS-68) | `zap run -Dtarget=wasm32-wasi` fails with build-halting target_capability errors: `Server.zap_server_entry/0`, `zap_server_boot/0`, `init/1`, `respond/3`, `zap_server_loop/1`, `zap_server_close/2` (Socket.Server's use-Server code, server.zap:399-514), `Tls.connect/3`, `ReferenceIdentity.dns/1`, `Socket.connect/2`, `Socket.close/1`, `Error.reason_from_code/1`, `Tls.connect_host/3` ... The struct-level `@available_on(:network)` does not cover these callers (generated members and dotted stdlib structs); display names also lose the namespace (`Server.` for `Socket.Server`). Persists with S1. Not root-caused further | **owner: target-capability gate** (types.zig gatedOutForFamilyId / gatedOutForStructScope, compiler.zig gate application) |
| crash-portability Windows 3) | `error[Z9100]: code generation / link failed: CompilationCreateFailed` | pre-existing (CS-68) | `zir_compilation_create_v4` returns null for `x86_64-windows-gnu` (zir_backend.zig:556); the fork prints no reason | **owner: fork / zir_backend**; not root-caused |
| tracking-leak-freedom | corpus build stops at collection: `struct 'Point' is already defined` (protocol_test.zap:1 vs struct_test.zap:1) | pre-existing (CS-68) | two test files declared top-level `pub struct Point` in one merged program | e041aa1a |
| tracking-leak-freedom | next: silent `error[Z9101]: code generation / link failed: CollectFailed` (nothing else printed) | pre-existing (CS-68 shows the same Z9101 once Point is renamed) | instrumented: `registerSynthesizedClosureTypes` (compiler.zig:7040-7064) -> `collector.collectProgramSurface` fails with `error.ConflictingPatternOccurrence` (scope.zig:957 `recordPatternOccurrence`) for `__closure_0` from test/zap/boxed_param_maker.zap:15 (`make_adder`'s capturing closure) and its `impl Callable`; the collector records no error, the catch maps it to `CollectFailed`, nothing is rendered, the CLI reports an ICE. The closure's pattern nodes were already given a different occurrence (the same AST collected twice under different scopes). Reproduces in a 3-file manifest tree (below) | **owner: spine (compiler.zig) + identity substrate (scope.zig)** -- SPINE REQUEST S2 |
| tracking-leak-freedom (gate script) | with the daemon (gate default) the failure is only `Initial incremental build failed (FrontendError)` | -- | the manifest daemon hides diagnostics | noted; run with `ZAP_NO_MANIFEST_DAEMON=1` to see them |

## SPINE REQUEST S1 (compiler.zig, minimal correct fix)

`legacyMacroExpandAndDesugar` must re-collect what macro expansion produced before
desugaring, exactly as `expandAndDesugarStagedStruct` does at compiler.zig:6481-6482:

```zig
    if (diag_engine.hasErrors()) return error.MacroExpansionFailed;

    try reCollectFunctionsInProgram(diag_engine, collector, &expanded_program);
    try updateImplDeclsInProgram(collector, &expanded_program);

    var desugarer = zap.Desugarer.init(alloc, interner, &collector.graph);
    return desugarer.desugarProgram(&expanded_program) catch |err| {
```

Evidence (scratch build of this branch + exactly that patch, tmp/gt/snap-s1):
- `zap run` hello: prints `hi`, no `error:` line (HEAD: the callable error).
- abort-json-acceptance: 3/3 PASS (HEAD: 0/3).
- golden-corpus: compile cases match the goldens committed here; runtime cases drift only on
  the runtime-owned items in the table.
- crash-portability: callable error gone from every capture; remaining failures are the
  bus_error / WASI / Windows rows.

Red test sketch for S1 (script fixture, the spine owner can drop it into
run_script_mode_acceptance.sh): a script declaring
`pub struct Foo.Counter { use Server; pub fn init(config :: i64) -> Server.Boot(i64) { {:up, config} }; pub fn respond(request :: i64, _responder :: Server.Responder(i64), total :: i64) -> Server.Response(i64, i64) { {:reply, total + request, total + request} } }`
and a top-level `main/1` that prints a line; `zap run` must exit 0, print the line and print
no line starting with `error:`. Red at d3cb2a03 (the callable error is printed); repro file:
tmp/gt/repro/use_server_dotted.zap (scratch, deleted at cleanup; the text above is the file).
With aa31edc9 applied and S1 missing the same fixture fails to build, so the check is red
until S1 lands either way.

## SPINE REQUEST S2 (silent CollectFailed in the merged test corpus)

Two defects:
1. `registerSynthesizedClosureTypes` (compiler.zig ~7058) maps every non-OOM
   `collectProgramSurface` failure to `error.CollectFailed` without reporting collector
   errors or the error itself, so the CLI can only say ICE Z9101. A failure there must be a
   located diagnostic.
2. The underlying `error.ConflictingPatternOccurrence` for `__closure_0`
   (test/zap/boxed_param_maker.zap:15): the closure struct/impl is collected a second time
   with different pattern occurrences. Not root-caused (identity-substrate territory; I did
   not push into it).

Repro (fails in about 3 minutes, no full corpus): a manifest tree with `src/`, `lib/`,
`build.zap`, `test/test_runner.zap` and only
`test/zap/boxed_param_{test,maker,higher}.zap`; run
`ZAP_NO_MANIFEST_DAEMON=1 zap test -Dmemory=Memory.Tracking` -> `error[Z9101]: code
generation / link failed: CollectFailed`, nothing else. Red test sketch: that tree as a
script_fixtures manifest project (like optimize_probe_project) asserting exit 0 and
`0 failures`.

## Red / green evidence

- FIX B unit test `main.test.gate-triage: a front end that reported an error fails the build
  instead of handing on the program`:
  `zig build test -Dtest-filter=gate-triage` (caches under tmp/gt). Red: main test binary
  `285 pass, 3 skip, 1 fail` ("expected error.FrontendError, found .{ .ir_program = ... }").
  Green: `286 pass, 3 skip (289 total)`.
- `script_fixtures/run_compile_failure_report_acceptance.sh`: red with the d3cb2a03 binary
  (2/2 FAIL: `error: RootEntryUnresolved` + main.zig trace after the diagnostic in both
  cases); green with the branch binary (2/2 PASS).
- Point rename: red = full corpus stops at `struct 'Point' is already defined`; after the
  rename the corpus passes collection of that name and stops at the S2 Z9101.
- Other test binaries in the filtered `zig build test` run, NOT caused by this branch:
  `ledger_commit_set_gate_test` (5 pass, 1 fail: "ACTIVE commit set is anchored to the
  BRANCH TIP" -- branch-state check), the `run test w` guard ("AGGREGATOR for declaration
  ... has no backticked src/<dir>/ subtree token"), and `zap_addr2line_test` 0/3 (red at
  d3cb2a03 too in this environment: "import of file outside module path" with HOME under
  the worktree; on the branch alone it fails because the crasher script hits the callable
  error and FIX B -- the S1 dependency).

- Branch + S1 (scratch snapshot, fresh caches), `zig build test -Dtest-filter=gate-triage`
  with `ZAP_ZIG_LIB_DIR` set: main tests `286 pass, 3 skip`; `zap_addr2line_test` now builds
  its crasher and fails 2/3 only on `Crasher.blow__up/0` vs expected `Crasher.blow_up/0` --
  the same encoded-underscore symbol defect as the index_error row (owner symbols).

## Gate results (re-run from snapshots, gate scripts run directly with a private HOME)

| gate | d3cb2a03 | this branch alone | this branch + S1 |
|---|---|---|---|
| golden-corpus | 2/14 PASS | 2/14 PASS (every script now stops at the spurious stdlib error: FIX B without S1) | **6/14 PASS**: parse_error, type_error_two_sided, undefined_name (txt+json). The 8 runtime captures drift ONLY on: root-process runtime frames + `script.zap_root_process_main` (runtime_raise, arithmetic_overflow, index_error txt+json), encoded underscore names in index_error.txt (symbols), raw `LEAK:` line in leak_report txt+json (runtime/memory). With `-Druntime-concurrency=off` runtime_raise, arithmetic_overflow and leak_report match the committed goldens byte for byte |
| abort-json-acceptance | 0/3 PASS | 0/3 (same reason) | **3/3 PASS** |
| crash-portability-acceptance | FAIL | FAIL (scripts fail to build) | FAIL only on: stack overflow `bus_error` (runtime), WASI capability errors (gate owner), Windows CompilationCreateFailed (fork/zir_backend). Callable error gone from every capture |
| tracking-leak-freedom | FAIL at collection (`Point`) | FAIL at the next blocker: silent ICE Z9101 (S2) | same as branch alone (S1 does not touch manifest builds) |

Gate status after this branch lands with S1: abort-json green; golden-corpus, crash-portability
and tracking-leak-freedom still red, every remaining item owned outside Lane C (table above).

## Gotchas found

- Two snapshots of the same commit built with one shared `--cache-dir`: after editing
  src/compiler.zig in the second (and `touch`ing it) the build still reported `compile exe
  zap Debug native cached` and produced the first snapshot's binary (identical md5). A fresh
  `--cache-dir` was needed. Possible stale-artifact defect in the fork's build cache.
- `run_tracking_leak_freedom.sh` captures `zap test` output in a variable and prints only
  the summary; to name failures run the command itself with `ZAP_NO_MANIFEST_DAEMON=1`.
- The golden/abort-json runners `rm -rf "$HOME/.cache/zap/scripts"`: run them with a private
  HOME.
