# Lane B, p001-cp2: P0-01 CP1a (Lane B half) reds + CP2 runtime record and process terminus

Program **P0-01** (CD-05 folded in, spec §5). Checkpoints **CP1a** (Lane B share: K1-K8, R1-R3,
`test/concurrency/process_raise_test.zap`) and **CP2** (spec §8 row CP2). Branch `lane-b-p001-cp2`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a1cdee91c283cdfd1`, base
`security/remediation-wave-4-p0-07-pattern-identity` at `28a84923` (record CS-75). Spec
`tmp/lane-handoff/p0-01-spec.md`. No spine file, `build.zig`, CLAUDE.md or ledger touched. Lane C's CP1a share
(`lane-c-p001-cp1a`) not duplicated.

Decisions assumed (the user's answers are pending; spec-recommended options): Q1 match_error/panic/nil_error are
not rescuable (process-local fault); Q2 exit reason = the fault/error kind atom; Q5 `after` does not run on a
terminated process (frames abandoned); Q6 root crash unchanged (report, exit 1, no atexit).

## Commits

| SHA | What |
|---|---|
| `964afc74` | test: CP1a reds — kernel K1/K2/R1 guards (`panic_guards.zig`), K3-K8 + R2 cells (`abi.zig`), R3 (`runtime.zig`), `test/concurrency/process_fault_test.zap` (P5, P6, P10), `test/concurrency/process_raise_test.zap` (P1-P4, P7-P9, P11) |
| `7ed83265` | feat: CP2 — raise record in PCB + image state, thread-locals deleted, classified-fault terminus, envelope custody, root status, `ExitReason.faulted` |
| `39c33895` | test: CP2 blocking-phase publication cell (red without the publication, green with it) |

## What changed (CP2)

Kernel (`src/runtime/concurrency/`):
- `process.zig`: `RaiseRecord` (box, origin `{pid_bits, manager}`, trace, pending) with `stash`/`take`/`peek`/
  `traceView`/`discard`; contract violations are kernel invariant panics with exported diagnostics
  (`raise_record_stash_occupied_panic_message`, `..._take_empty_...`, `..._peek_empty_...`,
  `..._take_foreign_origin_...`). `RaisedBox` (extern, layout = runtime `ProtocolBox`). `RaiseTracePool`:
  page-allocator backed, bounded (1024 buffers, 16 per chunk), spin-locked, exhausted -> no trace. PCB field
  `raise_record` reset in `ProcessControlBlock.init` (every spawn). `pub threadlocal var blocking_phase_process`
  (WHICH process a pool thread is running, not raise state).
- `scheduler.zig`: `ExitReason.faulted`, `TraceEvent.Kind.fault`, `faulted_exit_total` (scheduler + pool stats).
  `ProcessRecord.pending_correlated_envelope` generalized into `held_envelope` (+ `held_reply_awaiting_take`
  for the two-call correlated protocol, + `exit_faulted`). `receiveUser` and `awaitCorrelated` put the popped
  envelope in custody (`holdEnvelope`, panics if occupied); `releaseHeldEnvelope` (panics on a foreign free);
  teardown step 5c reclaims `held_envelope`; new step 4d `raise_record.discard(raise_trace_pool)`.
  `ProcessContext.exitFaulted(reason)` (sets `exit_faulted`, then the existing yield-then-teardown self-exit).
  `runBlockingPhase` publishes/restores `blocking_phase_process`. `PoolHooks.onProcessExit` gains the exit
  status. `Options.raise_trace_pool`.
- `scheduler_pool.zig`, `deterministic_mn.zig`: record `root_exit_status` in the exit hook; `runUntilRootExits`
  returns `?ExitStatus`. MnSimulator forwards `raise_trace_pool`.
- `abi.zig`: exports `zap_proc_raise_stash/take/pending/peek/trace`, `zap_proc_fault_exit`,
  `zap_proc_root_exit_category` (+ `ZapRootExitCategory`), `currentRaiseRecord()` (core's running process, else
  `blocking_phase_process`, else null -> `raise_transport_outside_process_panic_message`).
  **ABI change**: `zap_proc_envelope_free(process, envelope)` (names the holder; releases custody); internal
  `freeReceivedEnvelope` used by `zap_proc_mailbox_flush`. Runtime state gains `raise_trace_pool`,
  `root_exit_category`; all four init paths wire the pool.
- `adversarial_stress.zig`: the teardown tally handles `.faulted` and asserts zero.

Runtime (`src/runtime.zig`):
- The four `threadlocal` raise slots are DELETED. `RaiseRecordAccess` = `ProcessRaiseRecord` (kernel ABI) when
  the concurrency gate is on, `ImageRaiseRecord` (image state, same contract + diagnostics) when off.
  `Kernel.recoverable_raise/raise_occurred/take_recoverable_raise/peek_recoverable_raise` re-pointed (old
  compiler surface unchanged until CP3); a double raise is now the K1 fault. ERT text/JSON render reads the
  record's trace (total query).
- `classifiedFault(domain, kind, message)`: `Kernel.match_fail`, `Kernel.panic`, `Kernel.nil_access`,
  `regionReceiveFault`, `movedPayloadKindFault`. Non-root process on a core -> `renderCrashReport` (serialized by
  a spin lock) then `zap_proc_fault_exit(process, atomIntern(kind))`. Root / gate-off / off-core (blocking pool)
  -> today's image-ending report (exit 1, no atexit). `emitCrashReportWithBacktrace` split into guard + render +
  exit; render-only half is `renderCrashReport`.
- `runRootProcessMain`: records `root_process_pid_bits`; an abnormal root exit category ->
  `std.process.exit(1)` (ordinary exit path, atexit runs).
- F3: stale `Kernel.match_fail__1`/`nil_access__1`/`panic__1` dropped from `isRaisePlumbingSymbol` (no Zap
  declaration of those names exists; the sinks are runtime Zig frames skipped by `classifiedFault`'s count).

Zap / fixtures: `lib/process.zap` docs (spawn, spawn_link, spawn_monitor, monitor: faulted exit reasons).
`script_fixtures/relocation_domain_proof` S6/S7 + runner: the receive kind fault now ends only the child, so the
parent monitors it and asserts `DOWN :runtime_error` and `Blob.live_count() == 0` (the old fixtures would hang:
the parent waited forever for a reply from a child that no longer takes the image down).

## Red / green table

Commands (all with `--cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache` and the canonical
`-Dzap-compiler-lib/-Dllvm-lib-path/-Dzig-fork-root/-Dzig-lib-dir`):
- kernel: `~/projects/zig/zig-out/bin/zig build test-kernel -Dtest-filter='<f>' --summary all` (Debug + ReleaseFast)
- root: `~/projects/zig/zig-out/bin/zig build test -Dtest-filter='<f>' --summary all`
- Zest: `HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib
  ZAP_LIB_DIR=<wt>/lib zap test -Doptimize=<m> -Druntime-concurrency=on test/concurrency/<suite>.zap`

| Cell | Where | Base (964afc74 on 28a84923) | CP2 (7ed83265 / 39c33895) |
|---|---|---|---|
| K1 stash into occupied = invariant fault | `panic_guards.zig` | RED (scenario ran to completion) | GREEN |
| K2 take from empty = invariant fault | `panic_guards.zig` | RED | GREEN |
| R1 take with foreign origin pid / manager (2 cells) | `panic_guards.zig` | RED | GREEN |
| K3 independent records across a yield (1 seeded core) | `abi.zig` | RED (presence) | GREEN |
| K4 record follows migration (2 seeded cores, 16 seeds, >=1 migration) | `abi.zig` | RED (presence) | GREEN |
| K5 recycled PCB starts empty (same record reused) | `abi.zig` | RED (presence) | GREEN |
| R2 trace released at take and teardown (kernel half) | `abi.zig` | RED (presence) | GREEN |
| R2 runtime half (image record; ERT cells adapted) | `runtime.zig` | adapted | GREEN (root `raise` run) |
| K6 held envelope reclaimed: exit / kill / fault (flight hook), exit (region witness) | `abi.zig` | RED: Debug 3 crash ("reached unreachable code" at deinit), ReleaseFast reclaim count 0; fault variant presence | GREEN |
| K7 faulted process: EXIT then DOWN once, sibling runs, `faulted_exit_total == 1` | `abi.zig` | RED (presence) | GREEN |
| K8 abnormal root -> `ZapRootExitCategory.abnormal` (normal root -> normal) | `abi.zig` | RED (presence) | GREEN |
| (new) blocking operation resolves its process's record | `abi.zig` | RED with publication removed: "kernel invariant: raise transport outside a process" | GREEN |
| R3 terminus detaches before reporter; reporter fault does not recurse | `runtime.zig` | RED (presence) | RED by design (CP6 writes the body) |
| P5 match_error in child: DOWN / trapped EXIT / sibling serves (3 tests) | `process_fault_test.zap` | RED: whole image exit 1 at the first child fault | GREEN |
| P6 panic in child: DOWN :runtime_error | `process_fault_test.zap` | RED | GREEN |
| P10 Blob at `receive [i64]` in child: DOWN :runtime_error, `Blob.live_count()` back to base | `process_fault_test.zap` | RED | GREEN |
| P1-P4, P7-P9, P11 | `process_raise_test.zap` | compile-blocked | still compile-blocked (same errors) |
| S-ROOT2 (Lane C fixture) | `lane-c-p001-cp1a` | compile-blocked (raising child) | blocked (needs a raising spawn entry: T7/CP6) |

Counts:
- Kernel `raise ` filter: base `2/18 passed (16 failed)` (8 cells x 2 modes + 1 pre-existing pass per mode);
  CP2 `20/20` (10 per mode).
- Kernel `teardown: ` filter: base Debug `1 pass, 2 fail, 3 crash`, ReleaseFast `1 pass, 5 fail`; CP2 `12/12`.
- Kernel `root: an abnormally`: base `1 pass, 1 fail` per mode; CP2 `4/4`.
- Full kernel unfiltered (Debug + ReleaseFast) at `7ed83265`: `925/930 passed, 5 skipped, 0 failed`.
- Root `zig build test -Dtest-filter=raise` at `7ed83265`: `449/456 passed, 6 skipped, 1 failed` — the failure
  is only `ledger_commit_set_gate_test` ("ACTIVE commit set is anchored to the BRANCH TIP"): this branch carries
  commits the ledger does not name (expected for a lane branch; same as prior lanes).
- Root `-Dtest-filter=P0-01` and `-Dtest-filter='terminus: the reporter'`: see the lines appended at the end.
- Zest Debug at `7ed83265` (flags before path): process_fault 5/0 (12 assertions), move_send 8/0, orc_move 3/0,
  cross_model_send 3/0, two_manager_proof 1/0, per_process_refcount_dispatch 2/0, socket_handoff 1/0, blob 16/0,
  string_blob 12/0, relocation_domain 6/0, dead_letter_sink 5/0, receive 10/0, supervisor 21/0, process 12/0,
  signal 18/0. ReleaseFast: process_fault 5/0.
- `script_fixtures/run_relocation_domain_proof.sh -Doptimize=Debug` (ZAP=<wt>/tmp/lane-install/bin/zap):
  `42 PASS / 0 FAIL`, "RESULT: all relocation-domain contracts PASS".
- T8 sanity (scratch, not committed): a root linked to a child that `Process.exit_with(:boom)`s now exits 1
  (spec T8: 0 at base).

process_raise_test blockers (base and CP2, Debug): CD-16 `ErrorVTable_for_*: expected type
'zap_runtime.ProtocolBoxVTableHeader'` (x4); T7 `zap_runtime.zig: error union is discarded` (raising spawn
entry); `Process.blocking entry fn () anyerror!i64 must return i64` (P11; Q7/CP6); 10 x `function with non-void
return type 'anyerror!u0' implicitly returns`; `ErrorVTable_for_ProcessRaiseMessageRaises: expected []const u8,
found anyerror![]const u8` (raising `Error.message` — the C8/CP4 protocol-slot join); `incompatible types:
'[]const u8' and 'bool'` (not yet attributed; P8's `assert(false)` arms are the likely source — re-check once
CD-16 lands).

## Deviations from the spec, with reasons

1. R1 is a kernel child-process guard (`panic_guards.zig`), not a `runtime.zig` test: host runtime tests build
   gate-off (one image record, no origin variation) and have no child harness, so the origin check is only
   testable on the kernel record.
2. The fault cells P5, P6, P10 live in their own suite `test/concurrency/process_fault_test.zap` (spec put them
   in `process_raise_test.zap`): they raise nothing and compile at the base, and the raise suite's compile
   failure would otherwise hide them (same reasoning as the spec's Z-CF8 split).
3. `RaiseRecord` has no `terminating` field yet: only the CP6 entry terminus runs user code (the reporter), so
   the re-entry guard belongs there. The fault terminus runs no Zap code.
4. The record contract exists twice — the kernel `RaiseRecord` and the gate-off `ImageRaiseRecord` in
   runtime.zig — because runtime.zig and the kernel are separate compilation units and a shared module needs a
   new named module in `build.zig` (host tests) and `src/zir_backend.zig` (user binaries). **Non-spine request
   (build.zig is off-limits to lanes):** register `src/runtime/concurrency/raise_record.zig` (the record + pool
   split out of process.zig) as a sibling module `zap_raise_record` of `zap_runtime`, then delete
   `ImageRaiseRecord`'s duplicated checks.
5. The custody slot is filled by the KERNEL at the pop (`receiveUser`, `awaitCorrelated`) rather than by a
   runtime registration call, and the free takes the holder (`zap_proc_envelope_free(process, envelope)`), so
   custody cannot be skipped by a runtime path.
6. `docs/memory-manager-abi.md` §10.7 (duty discharged; interim text) is not edited: outside this lane's
   ownership list. CP7 (Lane C) should replace the interim text: custody is now `ProcessRecord.held_envelope`,
   filled at the kernel pop, released by `zap_proc_envelope_free(process, envelope)`, reclaimed at teardown 5c.
7. Root abnormal status goes through `std.process.exit(1)` inside `runRootProcessMain` because a void user
   `main` makes the generated wrapper return void. **SPINE REQUEST (optional, cleanliness):**
   `zir_builder.zig` `emitRootProcessMainWrapper` could always return `u8` and `runRootProcessMain` always return
   the status; then the explicit exit goes away.

## SPINE REQUEST

Only the optional item 7 above. Nothing blocks CP2.

## New defects found (not fixed)

- D-B1 (front end): a `try` whose body is only a `raise` types the body as `Never`, and joining it with a
  rescue arm value fails: `argument 2 expects {type_var}, got Never` at the use of the `try` result
  (`own_kind = try { raise %E{} } rescue { e -> Error.kind(e) }`; worked around in the suite with a raising
  callee). CP3 (Lane A) territory: the `RaiseHir` NEVER typing must join to the arms' type.
- D-B2 (pre-existing, noted): `pending_spawn_monitor_ref` in runtime.zig is another per-thread out-slot
  (spawn_monitor ref). It relies on "no yield between the two calls"; not raise state, not touched.

## Leak / reclamation evidence

Process faults need concurrency on, so the evidence is kernel/runtime accounting (spec §7.1): K6 flight hook
count exactly 1 (exit, kill, fault) and region witness `free_detached_region_count == 1`; R2 trace pool
outstanding 0 after take and after teardown; `raise_trace_pool.deinit` asserts zero outstanding at every
runtime deinit (all kernel cells); P10 and relocation S6/S7 `Blob.live_count()` back to base after the faulted
child; the full kernel suite's ledger/accounting oracles stayed green.

## Next step

Orchestrator lands `964afc74`, `7ed83265`, `39c33895`. CP3 (Lane A) renames the re-pointed Kernel functions into
`RaiseTransport` over these ABI entries. Once CD-16 + Lane A item 1 land, re-run `process_raise_test.zap` and
Lane C's S-ROOT2 to record their first runtime reds.

## Appended run results

- Root `zig build test -Dtest-filter=P0-01` at `39c33895`: `56/58 steps succeeded (1 failed); 410/417 tests
  passed (6 skipped, 1 failed)` — the failure is only `ledger_commit_set_gate_test` (branch tip not on the
  ledger, as above).
- Gate-off runtime sanity: `zap test -Doptimize=Debug -Druntime-concurrency=off test/case_expression_test.zap`
  -> 21 tests, 0 failures (the image record compiles and runs in a real gate-off build).
- Root `zig build test -Dtest-filter='terminus: the reporter'` at `39c33895`: `55/58 steps succeeded (2 failed);
  410/418 tests passed (6 skipped, 2 failed)` — R3 fails with `error.EntryTerminusAbsent` (red by design until
  CP6) and the ledger gate as above.
