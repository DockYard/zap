# Lane A handoff: S1 + S2 + gate-triage integration (item s1-gate-integrate)

Program: P0-07 campaign. Branch `s1-gate-integrate` in worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a30c6c90fd4e47125`, built on
`security/remediation-wave-4-p0-07-pattern-identity` at 3c88dd08 (ff-only landable).

## Commits (3c88dd08..s1-gate-integrate)

| sha | what |
|---|---|
| e5668496 | merge --no-ff of `gate-triage` (e041aa1a, aa31edc9, f25bcd2f, 37550948, 3a62f874, 5e13ddae). Clean merge, no conflicts |
| 7c1a032d | fix(compiler): S1 + S2 (src/compiler.zig only) |
| bd735176 | test(script-mode): any compiler `error:` line fails a fixture; new fixture `script_fixtures/script_mode_use_server_struct.zap` |

The merge commit e5668496 alone carries aa31edc9 without S1, so every `zap run` fails
there; 7c1a032d fixes it. Land the branch as a whole, never stop at e5668496.

## What changed

S1 (`legacyMacroExpandAndDesugar`, script mode): after the MacroExpansionFailed check it
now calls `reCollectFunctionsInProgram` + `updateImplDeclsInProgram` on the expanded
program before desugaring (the same calls `expandAndDesugarStagedStruct` makes). The
bogus `argument 1 expects callable fn() -> Nil, got Function` is gone from every script.

S2 (`registerSynthesizedClosureTypes`):
- Root cause: `Desugarer.desugarEscapingClosure` (desugar.zig ~2422) puts the closure
  literal's own `param.pattern` nodes into the synthesized `__closure_N.call` prelude
  (`p_i = args.i`), and leaves non-captured references in the body. The struct's
  pre-desugar re-collection (`reCollectFunctionsInProgram(expanded)`) already recorded
  those nodes as the literal's bindings. Registering the closure type then recorded the
  same pattern node under the `call` clause scope -> `ConflictingPatternOccurrence`.
  The fix: the registration walk runs with `collector.occurrence_refresh = true`
  (saved/restored). That is the collector's documented rule for a declaration rebuilt
  from reused desugar subtrees: the new walk replaces the superseded walk's records. No
  change in scope.zig/collector.zig. The superseded make_adder clause scopes are retired
  by the `reCollectFunctionsInProgram(desugared)` that follows.
- Reporting: the function now takes `diag_engine`. Collection goes through the existing
  `collectProgramSurfaceForProject` (-> `handleCollectorPhaseError`: collector
  diagnostics via `reportCollectorErrorsSince`, else the infrastructure diagnostic).
  Collector errors recorded without a thrown error are drained the same way
  (reCollectFunctionsInProgram / CD-19 shape). All 5 call sites + the N1 test updated.
- Residual: when `collectProgramSurface` throws with no collector error, the infrastructure
  diagnostic is reported at span 0 ("closure type registration failed with internal
  compiler error: <err>"). It is no longer silent, but it has no location. A located
  occurrence-conflict diagnostic would need the collector to record an Error carrying the
  pattern span when `recordPatternOccurrence` fails (collector.zig). Not done; not needed
  by any current case.

Script acceptance (item 4): `run_script_mode_acceptance.sh` fails any fixture whose combined
output has a line matching `^error(\[[A-Za-z0-9]+\])?:`, even when the expected line and the
exit status are right. It also has a new case 5, a script-declared `use Server` struct.

## Red / green evidence

Unit tests, all in src/compiler.zig, run with
`zig build test --summary all -Dtest-filter=<f> -Doptimize=ReleaseSafe -Dzap-compiler-lib=... -Dllvm-lib-path=... -Dzig-fork-root=... -Dzig-lib-dir=...`
(private caches, `ZAP_ZIG_LIB_DIR` set):
- `script-mode macro expand: a use-generated function referenced as a callable is
  re-collected before desugar`. Red: `unexpected diagnostic: argument 1 expects callable
  fn() -> Nil, got Function`. Green after S1. (Its first draft passed while still
  unfixed, because it did not declare the `Type`/`Function` structs. Without
  `Function` the checker types an unexpanded `&f/0` as UNKNOWN. Those structs are now in
  the test.)
- `staged desugar: an escaping capturing closure registers its closure type over the
  reused parameter pattern`. Red: `error.ConflictingPatternOccurrence` at
  scope.zig:964 <- collector.zig:1877 <- registerSynthesizedClosureTypes. Green after the
  refresh fix. The test also needs a `Callable` protocol unit.
- `desugar closure type registration reports the collector's located diagnostic instead
  of a silent collect failure` (two `__closure_9` structs -> "struct '__closure_9' is
  already defined" at the duplicate's span). Red: `expected error.CollectFailed, found
  void`. Green after the reporting change.
- Filter `desugar`: red run 37 pass / 2 fail (39). Green: compiler module 40/40.
- Filter `macro`: 648/652 (3 skip, 1 fail). Filter `compiler`: 587/591 (3 skip, 1 fail).
  Filter `gate-triage`: 426/430 (3 skip, 1 fail). In every run the single failure is
  `ledger_commit_set_gate_test ... ACTIVE commit set is anchored to the BRANCH TIP`. That
  is a branch-state check for the orchestrator's ledger commit (pre-existing, also in the
  gate-triage handoff). Main test binary: 286 pass, 3 skip.
- `zap_addr2line_test` now passes 3/3. It was 0/3 on the bare merge (the callable error
  + FIX B). The gate-triage handoff's 2/3 `blow__up` symbol failure is also gone (fixed on
  the tip by Lane A stale-symbols).

Script harnesses (branch snapshot binary, `ZAP=<snap>/zig-out/bin/zap`):
- `run_script_mode_acceptance.sh`: 5/5 PASS (it includes the new strict error-line check
  and the use-Server case).
- `run_compile_failure_report_acceptance.sh`: 2/2 PASS.

## Gates (git-archive snapshot of bd735176, `zig build <gate>` + flags
-Doptimize=ReleaseSafe -Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a
-Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig
-Dzig-lib-dir=$HOME/projects/zig/lib, fresh caches, private HOME)

| gate | result | remaining items -> owner |
|---|---|---|
| abort-json-acceptance | **PASS 3/3** | -- |
| golden-corpus | 6/14 PASS (parse_error, type_error_two_sided, undefined_name, txt+json) | runtime_raise / arithmetic_overflow / index_error txt+json: root-process fiber frames (`RootProcessTrampoline.run`, `abi.spawnTrampoline`, `scheduler.processFiberEntry`, `fiber_context.fiberMain`) + `script.zap_root_process_main` for `script.main` -> **runtime** (crash-report backtrace for the root process). leak_report txt+json: raw `LEAK: ptr=0xADDR, size=40, alignment=8` -> **runtime/memory** (per-process Tracking teardown has no leak sink). index_error.txt: `OutOfBoundsRead.List__get____i64__2__anon_N at <FIXTURE>:67` vs golden `List_get__i64__2__anon_N at <FIXTURE>:57` -> **symbols/backtrace** (`read_past_end/0` is fixed on the tip). NEW: arithmetic_overflow now renders `Integer.+/2` where the golden has `Integer._plus__2__clause_3/2` -> **symbols** (a rendering change on the tip; `Integer.+/2` reads as the more correct name; the golden needs that owner's decision) |
| crash-portability-acceptance | FAIL | native Phase-2.b: stack overflow is `** (bus_error)`, not `segmentation_fault` -> **runtime**. WASI 1) and 2): build-halting target_capability errors (`Server.zap_server_entry/0`, `zap_server_boot/0`, `init/1`, `respond/3`, `zap_server_loop/1`, `zap_server_close/2`, `Socket.connect/2`, `Socket.connect_host/3`, `Socket.close/1`, `Tls.connect/3`, `Tls.connect_host/3`, `ReferenceIdentity.dns/1`, `.kind_code/1`, `.wire_payload/1`, `Error.reason_from_code/1` "unavailable on wasm32-wasi") -> **target-capability gate**. Windows 3): `error[Z9100] ... CompilationCreateFailed` -> **fork / zir_backend**. All unchanged from the triage; the callable error is gone from every capture |
| tracking-leak-freedom | FAIL ("0 failures" checks) | Corpus now gets PAST collection: the Point blocker (e041aa1a) and the S2 Z9101 are both gone. Next blocker (`ZAP_NO_MANIFEST_DAEMON=1 zap test -Dmemory=Memory.Tracking`): type errors in `test/binary_pattern_test.zap`, `cannot perform arithmetic on u8 and i64` at 616:61 (`a * 256 + b`, `a::u8`) and `this function returns the wrong type` (expected `i64`, got `u8`) at 653:16 (`need_three` returns `a::u8`). **Pre-existing**: the same two errors at the campaign tip 3c88dd08, with the suite run alone (`zap test ... test/binary_pattern_test.zap`). -> **owner: P0-07 binary-pattern / types** (decide: the suite's u8 segments into i64 arithmetic/returns are ill-typed under the numeric rules and the test must change, or segment typing regressed) |

Gate notes: the leak-freedom gate shows only its summary, so run the command directly with
`ZAP_NO_MANIFEST_DAEMON=1` to see diagnostics. The golden runner normalizes only
`$HOME/.cache/zap` paths, so run it with a private HOME and NO `XDG_CACHE_HOME`. Also keep
that HOME from starting with the snapshot path (a HOME of `<snap>-home` is rewritten by the
`<REPO>` substitution).

## New defects found
1. test/binary_pattern_test.zap ill-typed (above). Pre-existing at 3c88dd08. It is masked
   in the merged corpus until S2 + the Point rename. Owner: P0-07 binary-pattern/types.
2. Golden arithmetic_overflow frame name `Integer.+/2` vs `Integer._plus__2__clause_3/2`.
   Owner: symbols.
3. `registerSynthesizedClosureTypes` maps every `registerImplFunctionsInTargetScopes`
   failure to `error.OutOfMemory` (`catch return error.OutOfMemory`). Not changed, because
   no current case needs it. `validateAndRegisterImplConformanceForProject` already shows
   the correct shape for it.

## Next step
Land the branch (ff-only). The orchestrator's ledger commit resolves the
ledger_commit_set_gate_test branch-tip cell. Route the binary_pattern_test typing to the
binary-pattern owner to unblock tracking-leak-freedom.
