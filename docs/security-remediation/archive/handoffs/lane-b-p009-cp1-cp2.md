# Lane B, p009-cp1-cp2: P0-09 CP1a spike, CP1b reds (Lane B share + S cells), CP2 traced-heap admission

Program **P0-09** (tracing-GC root coverage is explicit and fails closed). Checkpoints **CP1a** (spike SP-1..SP-6),
**CP1b** (reds, Lane B share plus the S2/S5 fixture cells and the G9 guard), **CP2** (admission). Branch
`lane-b-p009`, worktree `/Users/bcardarella/projects/zap/.claude/worktrees/agent-a2d14c3d76b7919e2`.

**Base:** `lane-b-tls-secrets` at `65633b39`, because the campaign tip
`security/remediation-wave-4-p0-07-pattern-identity` (`1288eec0`) did not contain `65379568` (`git merge-base
--is-ancestor` exit 1). Spec `tmp/lane-handoff/p0-09-spec.md`. User decisions Q1 (reject GC under concurrency
now), Q2 (refusal policy), Q3-Q7 spec defaults. Orchestrator ruling **(C)**: CP2 lands the class table only; the
`abi_minor >= 2` requirement (D2, K8 ABI half, S3) lands in CP4 with Memory.GC's own bump.

Spine: `src/monomorphize.zig` touched only by the brief-allowed micro-commit `6df6fdda`. Not touched: ir/hir/
zir_builder/compiler/types, `build.zig`, CLAUDE.md, the ledger.

## Commits (on `lane-b-p009`, in order)

| SHA | What |
|---|---|
| `916e9131` | test: CP1b reds — D1, D3, D4, K8 (class half), K9, the startup refusal, `script_fixtures/run_gc_root_proof.sh` + `script_fixtures/gc_root_proof/**` (S2, Q1, S5) |
| `3f1d4edc` | feat: CP2 — canonical table, `admitManagerSelection`, `gate_target_support` deleted, `execution_model` on every path, kernel + runtime admission, runtime_os caps, D4 drift test, proof-script and doc updates |
| `6df6fdda` | fix(spawn): Lane A micro-commit — the refusal is one diagnostic located at the user's manager option |
| `46d24fee` | test: CP1b reds — G4, G6, G9 (`tools/gc_sweep_gate_guard_test.zig`), G10, G11, K1, K4, K5, R2 (+ a CP2 guard on the posix root-query caps) |

## What changed (CP2)

- `src/memory/abi.zig` (canonical): `RootClass`, `RootClassSet`, `ExecutionModel` (+ `fromConcurrencyGate`),
  `traced_root_contract_abi_minor = 2`, `tracedRootContractAttested` (defined and unit-tested, NOT yet required —
  ruling C), `tracedRootSupport`, `missingTracedRootClasses`. Table: execution_stack = image_thread on darwin or
  linux-gnu/musl, process_fibers never (CP3 flips it); registers = aarch64/x86_64; image_globals = darwin or
  linux-gnu/musl; runtime_roots always. Refinement vs the spec text: linux **libc-less (`-none`)** has neither
  `pthread_getattr_np` nor `dl_iterate_phdr`, so it is refused (the spec's row said "linux").
- `src/memory/driver.zig`: `admitManagerSelection` replaces `enforceManagerTargetSupport` on all three resolve
  paths (sidecar hit, keyed object, compile). Native host evaluated (early return deleted); unparseable triple
  refused; model decoded through `elision.reclamationModel`; diagnostic
  `<Manager> cannot be selected for <triple> with concurrency <on|off>: no root provider for <classes>; select a
  manager whose reclamation model is not TRACED` (no stdlib names; F1 fixed). `ResolveOptions.gate_target_support`
  deleted; `execution_model` is a REQUIRED field. Error renamed `ManagerTargetUnsupported` ->
  `ManagerSelectionNotAdmitted`.
- `src/main.zig`: `execution_model` set on the build/script/single-file-test path (`compileAndLink`, which is also
  the per-spawn template), watch init and the daemon-rebuild template. The per-spawn resolver no longer disables
  the gate; with `6df6fdda` it reports refusals through `SpawnManagerResolveFailure`.
- `src/monomorphize.zig` (`6df6fdda`): `SpawnManagerResolver.resolveFn` gains the failure out-parameter; the error
  carries the resolver's text and is located at `options_arg.span`. **Deviation from the spec:** the spec said the
  call span is the spawn site; it is not — the managed-spawn intrinsic is quoted by `Process.spawn/2` in
  `lib/process.zap`, so its span is `lib/process.zap:220`. The manager option keeps the user's span.
- Kernel: `managerModelSoundOnTarget` deleted; `processHeapAdmitted` (comptime, mirror in the new leaf
  `src/runtime/concurrency/traced_root_admission.zig`) refuses a TRACED core in `zap_proc_register_manager` /
  `zap_proc_bind_manager` (new `ZapProcStatus.manager_root_classes_missing = -8`, slot unchanged) and in
  `createProcessBinding` before `init`. No "installed root provider" check yet (CP3 adds the provider).
- `src/runtime.zig`: `TracedRootAdmission` (pub, mirror of the runtime-provided classes) — `zapMemoryStartup`
  panics before `init` for a TRACED manifest whose model lacks a class; `concurrencyStartupForEntry` turns a
  `-8` registration into a precise panic before user code. Registers are the manager's class, not mirrored in the
  runtime.
- `src/runtime_os/{posix,windows,wasi}.zig` + runtime.zig's inline posix copy: `caps.supports_thread_stack_bounds`,
  `caps.supports_image_global_ranges`; posix decides per OS through `caps.rootQueriesAvailable(os, abi)`.
- `src/memory/traced_root_matrix_test.zig` (D4, aggregated in `root.zig`): kernel row + admission decision,
  runtime_os caps through the backend the seam selects per OS, the runtime's startup set (host), and the
  implication "process_fibers execution stack => kernelTargetSupported". Mutation-checked: flipping the kernel
  mirror's darwin execution_stack reports 4 disagreements and fails. The GC manager's `registerSpillSupported`
  mirror is NOT added: its only consumer is CP4's collector; CP4 adds it and its D4 row.
- Docs: `lib/memory/gc.zap` (where Memory.GC can be selected), `lib/process.zap` spawn/2 doc,
  `docs/guides/concurrency.md` roster + latency note, `docs/memory-manager-abi.md` §10.5 (traced-heap admission).
- Tests moved: `test/concurrency/relocation_domain_test.zap` ARC→GC case removed (Memory.GC per spawn is now a
  compile error with concurrency on; the file cannot compile otherwise). **CP4 restores it.**
- `script_fixtures/run_custom_manager_proof.sh`: every GC cell names the gate; gate-on cells assert the refusal;
  `ZAP` overridable; stale "942/0" comments refreshed; calls `run_gc_root_proof.sh`.

## Interim residual (record in the ledger)

A stale third-party TRACED manager (core ABI < 1.2) is still ADMITTED with concurrency off on darwin and
linux-gnu/musl until CP4 — exactly as before P0-09. `tracedRootContractAttested` exists; CP4 must call it in
`admitManagerSelection`, `TracedRootAdmission.manifestRefusal` and `processHeapAdmitted` (registration + binding)
together with Memory.GC's `abi_minor = 2`, and add `manager_root_contract_missing` (K8 ABI half), D2 and S3.
Memory.GC itself (abi_minor 0) stays admitted with concurrency off until then (user's Q1 intent).

## Red / green evidence

Probe roots (symlinked `tmp/probe/src -> ../../src`, deleted) were used for fast standalone runs; the build-system
runs are listed separately.

| Cell | Command | Base (before CP2) | After |
|---|---|---|---|
| D1, D3, non-TRACED guard (driver) | `zig test tmp/probe/driver_root.zig --test-filter P0-09` | 2 pass, 2 fail (D1 `TracedSelectionAdmittedWithoutRootProvider` at x86_64-linux-none/off; D3 `NativeHostAdmissionSkipped`) | 7/7 pass (+3 abi cells) |
| D4 drift | same, `--test-filter traced_root_matrix` | FAIL `CanonicalTracedRootTableAbsent` | pass; mutation -> 4 disagreements, FAIL |
| driver full | same, no filter | — | 134 pass, 1 fail — the run predates the D4 body (the only failure was the then-placeholder D4); D4 was then verified with its own filter. D4's name does not contain "P0-09", so the build-system run below did not include it: a `-Dtest-filter=traced_root_matrix` run is owed |
| K8 (class half), K9 | `zig build test-kernel -Dtest-filter='P0-09'` | 1 pass, 2 fail x 2 modes (`TracedRootRefusalStatusAbsent`, `KernelTracedRootClassSetAbsent`) | 3/3 pass, Debug and ReleaseFast |
| startup refusal | `zig test tmp/probe/runtime_root.zig -lc --test-filter P0-09` | FAIL `StartupTracedAdmissionAbsent` | pass |
| spawn-site message | `zig test tmp/probe/mono_root.zig --test-filter pawn` | compile red (no `SpawnManagerResolveFailure`), then `expected 120, found 40` (macro-body span) | 11/11 spawn tests pass |
| full kernel suite | `zig build test-kernel` (no filter) at `3f1d4edc` | — | Debug 510 pass / 1 skip; ReleaseFast 507 pass / 4 skip; 0 fail |
| build-system filtered | `zig build test -Dtest-filter='P0-09' -Doptimize=ReleaseSafe` | — | 438/442 (3 skip, 1 fail = `ledger_commit_set_gate_test`: the lane branch's commits are not in the ledger — expected for any lane branch; orchestrator reconciles) |
| S2/Q1/S5 | `ZAP=... script_fixtures/run_gc_root_proof.sh` (HOME isolated) | 1 PASS / 13 FAIL (`tmp/analysis/p0-09-spike/s-cells-base.txt`) | 14/14 PASS |
| S5 (fixed fixture, base) | `tmp/spike/run_s5_base.sh` | build with Memory.GC spawn: exit 0, binary prints 10 (accepted = red) | refused located at `gc_daemon_proof.zap:16`, revert builds and prints 10 |
| custom-manager proof | `ZAP=... script_fixtures/run_custom_manager_proof.sh` (HOME outside the worktree — the script unsets ZAP_ZIG_LIB_DIR) | — | see "Custom-manager proof" below |

CP1b reds added in `46d24fee` (all fail at the CP2 tip by assertion):
- G4/G6/G10/G11: `zig test src/memory/gc/manager.zig -O{Debug,ReleaseSafe,ReleaseFast} --test-filter P0-09` ->
  4 fail (G10 skipped in ReleaseFast by design). G6 drives the mark step with one root word (deterministic); G10
  scrubs stale stack/caller-saved registers before the collection.
- G9: `zig test tools/gc_sweep_gate_guard_test.zig` (from the repo root) -> 2 fail. **Not wired into `zig build
  test`** (build.zig is off-limits to lanes) — see requests.
- K1/K4/K5: `zig build test-kernel -Dtest-filter='P0-09 execution'` -> 3 fail (`ExecutionContextNotPublished`),
  both modes.
- R2: `zig test src/runtime_os/posix.zig -lc` -> fails `ThreadStackSegmentParsersAbsent`. The cell fixes the CP3
  parser API: `Backend.segmentFromPthreadAttributes(rc, low, size, sp) ?{low, high}` and
  `Backend.segmentFromDarwinStack(base_high, size, sp) ?{low, high}`.
- CP4 note: G6/G10/G11 call `gcInit(null)`, which G4 makes return null; CP4 rewrites them to pass a provider.

## Custom-manager proof (final compiler, `6df6fdda` tree)

`ZAP=<lane zap> script_fixtures/run_custom_manager_proof.sh` with HOME outside the worktree (the script unsets
`ZAP_ZIG_LIB_DIR`): **55 PASS, 3 FAIL**; log `tmp/analysis/p0-09-spike/custom-manager-proof-cp2.txt`.
- Every GC cell passes. Concurrency off: allocating program 10 / exit 0; live-graph stress 125250 / exit 0 / no
  segfault; bounded RSS GC 3,342,336 B vs Leak 7,469,563,904 B. Concurrency on: `custom_manager_alloc` and
  `gc_live_graph_stress` REFUSED (`Memory.GC cannot be selected for aarch64-macos-none with concurrency on: no
  root provider for execution_stack; ...`, exit 1) — asserted, not skipped. The embedded
  `run_gc_root_proof.sh`: every cell passes.
- The 3 failures are pre-existing and unrelated: `Custom.TrackingPool` leaks 1 allocation (reproduces with the
  base compiler, defect 6), and the COW suite (`test/generic_list_test.zap`) fails to COMPILE (`ZIR emit failed
  ... call_named: EmitFailed`) under both GC and Arena — the same EmitFailed SP-3 saw under GC at the base.
  (Its "identical failure count 0 = 0" parity cell passes vacuously because neither suite ran.)

GC suites that ran with concurrency off at the base still pass with the final compiler: the 18 single-file suites
that compile at this base (SP-3 list), `zap test -Dmemory=Memory.GC -Druntime-concurrency=off -Doptimize=Debug`,
**636 tests, 0 failures** (`tmp/analysis/p0-09-spike/gc-gate-off-cp2-*.txt`).

## CP1a spike

Decision record: `tmp/analysis/p0-09-spike/decision-record.md` (logs alongside). Summary:
- SP-1: T1 confirmed — every gate-on GC run (both programs, Debug and ReleaseFast) segfaults in
  `manager.scanRange` at the first collection (1.7 GB span from the root fiber to the driver's pthread base).
  Gate off correct. S1 red = SEGV, exit 1.
- SP-2: T5 confirmed on aarch64 ReleaseFast — a sole reference in d8 is swept (SEGV reading it); Debug survives.
- SP-3: no optimizer pointer hiding found; Q7 exit NOT triggered. Partial: 18 compiled suites x 3 modes, stride 16
  + poison + quarantine; 12 suites don't compile single-file at this base (also under ARC). Positive control shows
  suite-dependent sensitivity (list/string tests perform zero manager allocations). CP6's S4 must count
  collections per suite.
- SP-4: writable image ~1.4 MiB gate off, ~1.7 MiB gate on (runtime bss) -> ~1.4-1.7 ms per collection.
- SP-5: **Memory.GC does not compile for any Linux target** (`extern "c"` pthread decls in a `link_libc = false`
  manager). Fails closed; CP4's deletions fix it; S6 then proves the links.
- SP-6: Rosetta 2 available.

## New defects found (not fixed here)

1. Memory.GC fails to compile for x86_64/aarch64 linux-gnu/musl (`gc/manager.zig:677`, "dependency on libc must be
   explicitly specified"). Owner: P0-09 CP4 (deletes the externs).
2. No first-party manager compiles for freestanding (`std/heap.zig:57` page_size_max). ARC too. S2's freestanding
   cells therefore assert the manager-compile refusal; admission's freestanding verdict is pinned by D1.
3. Macro-expanded intrinsic calls carry the macro body's span: every spawn-site diagnostic still located at
   `call_expr.span` (e.g. Decision Gate 0, "no manager resolver wired") points at `lib/process.zap:220`. Root
   cause is macro expansion spans (Lane C, `src/macro.zig`).
4. With the current shared fork archive, Callable/Enumerable vtable emission fails `malformed ZIR: ... tuple_decl
   ... not in scope` (`zap test test/zap/map_test.zap` under ARC; enum_test, stream_test, stage_test; and the
   manifest daemon's initial build of a program calling `Enum.sum([i64])`). Likely Zap tip vs fork drift.
5. `test/recursion_test.zap` "a self-call that swaps its callbacks runs the swapped callbacks" returns 4 instead of
   21 in ReleaseFast/ReleaseSmall under ARC (pre-existing optimized-codegen defect).
6. `Custom.TrackingPool` proof cell: "1 live allocation(s), 40 byte(s) survived to deinit" — reproduces with the
   base compiler (`tmp/spike/run_tracking_pool_cell.sh`). Unrelated to P0-09.
7. Any script cross-built for x86_64-windows-gnu here ICEs `Z9100 CompilationCreateFailed` (plain scripts too);
   any Process program fails `:network` capability checks for wasm32-wasi (Process pulls lib/socket, tls,
   server). The S5 cell runs native gate-on instead of the spec's wasm32-wasi project for that reason.
8. Possible cache-identity gap: a single-file `zap test` served `[script-cache hit]` after the GC backend source
   changed (spike stride edit) — the script/test cache key may not include the manager backend source digest.
   Needs a focused repro before filing.
9. `zap build` of a gate-off program using Process reports the gate error as `Z9101 internal compiler error`.

## Requests

- **build.zig (not editable by lanes):** wire `tools/gc_sweep_gate_guard_test.zig` into `zig build test` (G9), and
  add the kernel-test-only `zap_gc_backend` import (`src/memory/gc/manager.zig`, imported only from
  `concurrency.zig`'s `test {}`) that K7 and K12 need.
- **Lane C:** macro-expansion spans should be the caller's (defect 3).

## Not done in this item (and why)

- G1, G2, G3, G7: need the CP3 root-provider ABI (`ZapInitOptions` 1.2, `ZapRootProviderV1`) and a non-returning
  `refuse` observable in a unit test (child-process harness); writing test-local copies now would be replaced
  wholesale in CP3.
- G5 (d8 sole reference) and G8 (mark-stack exhaustion): their base failure is a fault (SP-2 shows SEGV), which
  would kill the shared test runner; they need the `test_child_process.zig` harness.
- K2, K3, K6, K10: need CP3's blocking-phase/driver publication and the provider accessor
  (`zap_proc_execution_roots`). K7, K12: need the build.zig `zap_gc_backend` import. K11: CP5 field classification.
- R1, R4: need the CP3 provider/discovery; R3: child-process harness (Q5a).
- D2 / K8-ABI-half / S3: ruling C, CP4. D5 (init-options mirrors prefix): with CP3's ZapInitOptions growth.
- Lane C share not done: C1-C6 (`test/gc_root_coverage_test.zap`), Z1-Z9 and the socket peer suite, S1, S4, S6,
  T-G2 (`tools/runtime_heap_reference_guard_test.zig`), `bench/gc-roots/`.

## Owed verification

- The full sequential `zig build test` (P0-09-TEST-FULL) — user-run only.
- `zig build test -Dtest-filter=traced_root_matrix` through the build system (D4 ran through a standalone probe
  root only).
- The full kernel suite was run at `3f1d4edc` (0 failures). From `46d24fee` on it carries the three intended
  K1/K4/K5 reds.

## Next step

CP3 (provider ABI + execution publication): flip the canonical `process_fibers` execution_stack entry in
`tracedRootSupport` AND the kernel mirror in the commit that lands the publication; add the "installed root
provider" check to `processHeapAdmitted`; extend D4 with `concurrency_driver.kernelTargetSupported` equality.
