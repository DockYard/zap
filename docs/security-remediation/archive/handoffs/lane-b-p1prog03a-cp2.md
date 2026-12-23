# Lane B — p1prog03a-cp2 — P1-PROG-03a checkpoint 2 (ABI and admission)

Program: **P1-PROG-03a** (relocation-domain and manager-binding authority), checkpoint **CP2 "ABI and admission"**
(spec `tmp/lane-handoff/lane-b-p1prog03a-spec.md` §3.1, §5).
Branch: `lane-b-p1prog03a` = CP1 (`377c7881`, `a5bbb8b4`) + CP2 `f9641801`.
Worktree: `/Users/bcardarella/projects/zap/.claude/worktrees/agent-a0bec8fd840b89939`.
Land the program as one unit once CP3-CP5 are green (CP1 reds still red on purpose, see below).

Decisions assumed (spec options, NOT yet confirmed by the user): Q1-Q5 and Q7 option (a). CP2 does not depend on Q6.

## What changed (commit `f9641801`)

| Area | Change |
|---|---|
| `src/memory/abi.zig` | Canonical `RLOC_TAG`, `ZapRelocationDomainIdV1 {high, low}`, `ZapRelocationCapabilityV1 {domain}`, `RELOCATION_V1_SIZE` (16), `ZAP_RELOCATION_DOMAIN_PAGE_BLOCK_V1 = {0xfe91067948d2f9b3, 0x2e980592b314a47e}` (fresh random constant) + comptime layout asserts. A2 test un-gated (canonical names). |
| `src/memory/arc/manager.zig`, `orc/manager.zig` | Local RLOC mirrors, `pub const RELOCATION_DOMAIN` (= PageBlock), a static RLOC descriptor served by `get_capability_desc` (descriptor-only, not embedded in `.zapmem`, no `declared_caps` bit). |
| `src/memory/region_move_header_abi_test.zig` | A1/A3 use the canonical names; `@hasDecl` gating and test-local tag/view removed. |
| `src/runtime/concurrency/process.zig` | `RelocationDomainId`, `RegionReclaimFn`, `RelocationAdmission {domain, free_detached_region}`, `ManagerAdmission {version, model, relocation}` (+ `current_version = 1`, `withoutRelocation(model)`); `ManagerContext.admission` (no default value: production cannot forget it). Stored in `PCB.manager` through the existing `ManagerContext`. |
| `src/runtime/concurrency/scheduler.zig` | `SpawnOptions.model` deleted; `spawn` registers the pid with `options.manager.admission.model`. Unused `ReclamationModel` alias removed. |
| `src/runtime/concurrency/abi.zig` | Kernel mirrors `REFC_TAG`, `RLOC_TAG`, `ZapRefcountCapabilityV1` (v1.2, 9 slots), `ZapRelocationDomainIdV1` (alias of the process.zig type), `ZapRelocationCapabilityV1` + layout asserts. `createProcessBinding` is the single mint point: decodes the model (`reclamationModelForCaps`), checks `managerModelSoundOnTarget` BEFORE `init` (moved out of `spawnAtWith`, see note), mints the admission; `mintRelocationAdmission` = REFC declared AND REFC desc v1 with size >= 9 slots AND RLOC v1, size >= 16, domain != 0 (all via the existing `discoverCapabilityVtable`). `spawnAtWith` no longer decodes the model. K1 shim (`testReadManagerAdmission`, `TestManagerAdmission`) and every test-local mirror (`test_relocation_capability_tag`, `test_refcount_capability_tag`, `TestRelocationDomainId`, `TestRelocationCapability`, `TestRefcountCapabilityV1_2`) deleted; K1 reads `pcb.manager.admission` and also asserts `version` and that `free_detached_region` is the domain-A core's own function. |
| 10 scheduler-test files (`blocking_stress`, `deterministic`, `deterministic_mn`, `e7_manager_blocking`, `introspection`, `mn_refcount_stress`, `panic_guards`, `scheduler_pool`, `signal_stress`, `test_support`) | `managerContext()` returns `.admission = .withoutRelocation(.refcounted)`; 35 `.model = .refcounted` SpawnOptions literals removed (all were the old default). |
| `src/runtime.zig` (test manager only) | `AbiV1.RLOC_TAG`, `ZapRelocationDomainIdV1`, `ZapRelocationCapabilityV1` mirrors + asserts; the test-only ARC manager serves RLOC with its OWN test domain `{0xbcfb75a36489c745, 0xbb9db2f03541eb52}` (its standalone large format is not PageBlock). New test `P1-PROG-03a: test-only ARC manager attests its own relocation domain through RLOC`. The runtime does not read RLOC yet (CP3). |
| `docs/memory-manager-abi.md` | §5.5 descriptor-only exception; §7.2 lists ARSR/STAT/RLOC; §8.6 "Relocation domain" paragraph (admission rule, detaching-manager reclaim authority); new §8.9 RLOC + §8.9.1 normative PageBlock format (block, `largeLeadingFor`, `LargeHeader` layout, detach/adopt/free-detached semantics, lockstep rule); §10.5 manager-admission bullet + soundness check now precedes `init`; Appendix A.2 descriptor-only tag table (CYCL/ARSR/STAT/RLOC with LE/BE hex). |
| `script_fixtures/run_relocation_domain_proof.sh` | S6 also checks the receiver's PageBlock domain hex (high and low), as CP1 asked. |

Note on `managerModelSoundOnTarget`: it moved from `spawnAtWith` into `createProcessBinding`, still before `init`, so an
unsound manager never gets a heap and the spawn still returns the invalid pid. This was needed so the model has one
decode point (the spec moves `reclamationModelForCaps` into the mint). P0-09 still owns "spawn fails closed when no
admission can be minted" with root-provider fields; this does not pre-empt that.

## Red/green evidence

Common flags: `-Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache`.

### Kernel, `zig build test-kernel -Dtest-filter='abi: relocation'` (Debug + ReleaseFast)

- Before (CP1 tip `a5bbb8b4`, run in this worktree): `2/5 steps succeeded (2 failed); 6/20 tests passed (14 failed)`.
- After (`f9641801`): `2/5 steps succeeded (2 failed); 8/20 tests passed (12 failed)`.
- K1 now passes in both modes. The remaining 12 failures are exactly K2, K3, K5, K6, K7, K8 × 2 modes, with the SAME
  failure text as before: K2 `expected 3, found 0`; K3 `expected 3, found 0`; K5 `expected null, found u8@<addr>`;
  K6 `expected null, found u8@<addr>`; K7 `expected 1, found 0`; K8 `expected false, found true`. K4 and K9 stay green.

### Full kernel suite, `zig build test-kernel` (no filter; run because SpawnOptions/ManagerContext changed in every kernel test file)

- After: `2/5 steps succeeded (2 failed); 873/890 tests passed (5 skipped, 12 failed)` — the 12 failures are exactly
  the six CP3/CP4 reds above × 2 modes; every other kernel test passes in Debug and ReleaseFast.

### Root module, `zig build test -Dtest-filter='P1-PROG-03a'`

- Before (CP1 handoff, same commit `a5bbb8b4`): `56/58 steps succeeded (1 failed); 393/403 tests passed (7 skipped, 3 failed)` — A1-A3.
- After: `56/58 steps succeeded (1 failed); 397/404 tests passed (6 skipped, 1 failed)`. A1, A2, A3 pass; the new
  runtime test passes (404th). The ONE failure is NOT CP2: `ledger_commit_set_gate_test` "the ACTIVE commit set is
  anchored to the BRANCH TIP" reports `P0-07 / P0-07-CS-64: the commit set leaves 2e2d990 unnamed` — `2e2d990` is an
  orchestrator commit on `security/remediation-wave-4-p0-07-pattern-identity` (also on lane-a/lane-c branches), not
  on this branch; the gate reads the ledger's named branch tip, which moved after CP1 was measured. The orchestrator's
  ledger reconciliation clears it.

### Zest guards Z1-Z5, `test/concurrency/relocation_domain_test.zap` (Debug, `-Druntime-concurrency=on`, flags before path)

- After: `6 tests, 0 failures`, `19 assertions, 0 failures` (same as CP1).

### Script fixture `script_fixtures/run_relocation_domain_proof.sh` (manifest default mode, `ZAP_NO_MANIFEST_DAEMON=1`)

- Before (CP1): exit 1, `6 PASS / 22 FAIL`.
- After: exit 1, `6 PASS / 24 FAIL`. The same six PASS (binary built, S3 ×3, S5-legacy exit 0, S6 faulted); the two
  extra FAILs are the new S6 PageBlock-hex checks (red until CP4). Failure texts unchanged: S1 `relocation-sentinel:
  foreign region (Custom.ForeignRc adopt_region ...)`; S2 and S6 `zap.arc: adoptRegion: corrupt LargeHeader magic`;
  S4 `zap.arc: freeDetachedRegion: corrupt LargeHeader magic`; S5 legacy `moves=1`, ARC→Legacy sentinel panic.

### Concurrency regression suites (spec CP5 list), each `zap test -Doptimize=Debug -Druntime-concurrency=on test/concurrency/<suite>_test.zap`

| suite | result |
|---|---|
| move_send | 8 tests, 0 failures |
| orc_move | 3 tests, 0 failures |
| cross_model_send | 3 tests, 0 failures |
| two_manager_proof | 1 test, 0 failures |
| per_process_refcount_dispatch | 2 tests, 0 failures |
| socket_handoff | 1 test, 0 failures |
| blob | 16 tests, 0 failures |
| string_blob | 12 tests, 0 failures |

### Build

`zig build -Doptimize=ReleaseSafe ... --prefix <wt>/tmp/lane-install install` at `f9641801`: exit 0.

## TDD note

K1 and A1-A3 were the CP1 reds and were shown red before the change (kernel run above; root counts from CP1). The new
runtime test for the test-only manager's RLOC was written with the implementation and only seen green (a separate red
run would have cost another full root-module compile).

## New defects / observations (not fixed)

1. The root-module `P1-PROG-03a` run builds `zap` into `<worktree>/zig-out` and creates `<worktree>/.zig-cache`
   regardless of `--cache-dir`, and leaves a `zig-out/bin/zap __manifest-incremental-daemon` running (killed and
   deleted here). Same family as CP1 defect 4.
2. `ledger_commit_set_gate_test` depends on the live tip of the ledger's named branch, so a lane branch measured at
   different times gets different results with no change of its own (see root evidence).

## SPINE REQUEST

None. No spine file was touched.

## Next step

CP3 (authoritative publish and region/flight split): `Fragment.Transfer`, the `sendEnvelope` domain check +
`SendOutcome.relocation_domain_mismatch`, `zap_proc_send_region` / `send_flight` / `region_move_admissible` reading
`pcb.manager.admission`, a single `relocationAdmissible` helper (zero never matches), witness reclaim through
`admission.relocation.free_detached_region`, deletion of `pid_is_refcounted` / `movedOrphanReclaim` /
`ArcRuntime.freeDetachedRegion`. Expected greens K2, K3, K7, K8, S1-S5.
