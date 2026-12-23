# Lane B — p1prog03a-cp3 — P1-PROG-03a checkpoint 3 (authoritative publish and the region/flight split)

Program: **P1-PROG-03a**, checkpoint **CP3** (spec `tmp/lane-handoff/lane-b-p1prog03a-spec.md` §3.1 "How it is checked",
§3.3, §5 row CP3). Branch `lane-b-p1prog03a`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a0bec8fd840b89939`.
Decisions assumed (unconfirmed): Q1-Q7 option (a).

## Commits (on top of CP2 `f9641801`)

| SHA | What |
|---|---|
| `e67373c6` | test: two NEW reds (K10, K11), written against the old exports so they fail by assertion |
| `6fae5ba1` | feat: CP3 implementation; K-test call sites swapped to the new exports |

## What changed (`6fae5ba1`)

Kernel (`src/runtime/concurrency/`):
- `mailbox.zig`: `Fragment.transfer: Transfer = .copied` replaces `moved_reclaim`.
  `Transfer = union(enum) { copied, region: RegionWitness{domain, reclaim}, flight: {reclaim: MovedReclaimFn} }`.
  `RelocationDomainId` and `RegionReclaimFn` moved here from `process.zig` (the witness carries them; mailbox is the
  lower layer). `Fragment.reclaimUntakenMove()` runs the obligation: region → `witness.reclaim` (the DETACHING
  manager's `free_detached_region`), flight → its hook. Used by both `zap_proc_envelope_free` and the teardown drain
  (`reclaimUndeliveredEnvelope`).
- `process.zig`: `relocationAdmissible(witness_domain, receiver: ManagerAdmission) bool` — the ONE comparison
  helper (zero never matches, unadmitted receiver never matches).
- `scheduler.zig`: `ProcessContext.sendRegion(target, root, len)` stamps the witness from the SENDER's admission
  (unadmitted sender → `relocation_domain_mismatch` immediately), resolves the target under pin
  (`pinLiveTarget` = lookup + `beginSend` + `isAlive`), refuses unless `relocationAdmissible`, and only then
  allocates/pushes (`pushEnvelope`). `regionMoveAdmissible(target)` = same pin + same comparison.
  `send()` now carries copied/flight only (debug-asserted). `traceSend` shared; trace send detail `2` = region refused
  (documented in `trace.zig`).
- `abi.zig`: new exports `zap_proc_send_region(process, target, root, len) -> i32`,
  `zap_proc_send_flight(process, target, root, len, reclaim) -> i32`,
  `zap_proc_region_move_admissible(process, target) -> bool`; `ZapProcStatus.relocation_domain_mismatch = 3`.
  **Deleted** `zap_proc_send_moved` and `zap_proc_pid_is_refcounted` (no aliases). Socket handoff
  (`zap_socket_handoff_send`) publishes a flight. `zap_proc_envelope_take_moved` stays (CP4 replaces it) and still
  accepts any non-copied fragment — that is why K5/K6 stay red with the same text.

Runtime (`src/runtime.zig`): extern mirror updated (send_region / send_flight / region_move_admissible; send_moved and
pid_is_refcounted removed). `attemptRegionMoveSend`: rc==1 check, then `zap_proc_region_move_admissible`, detach,
`zap_proc_send_region`; on any non-ok it re-adopts first (I1), and on `relocation_domain_mismatch` returns null so
`send_message_moved` COPIES (rollback-then-copy); dead-letter/OOM release as before. `sendBlobMessage` and
`sendLargeStringMessage` use `zap_proc_send_flight`. **Deleted** `movedOrphanReclaim` and
`ArcRuntime.freeDetachedRegion` (the manifest-dispatch reclaim, G2). Two stale "same-model gate" comments in
`adoptRegion` updated.

Tests (`abi.zig`): K2/K3/K4/K7/K8/K9/K10/K11 publish via `zap_proc_send_region` (no hook), K5 via
`zap_proc_send_flight`, K8/K10 pre-check via `zap_proc_region_move_admissible`; K6 now stamps a real domain-B witness
and its final assertion expects B's `free_detached_region` (CP4 green condition). The test-local status constant is
replaced by `ZapProcStatus.relocation_domain_mismatch`. The three old "send_moved" reclaim-contract tests and the four
Blob/String-tier tests now use `zap_proc_send_flight`; the contract tests were renamed to "send_flight ..." / "flight
envelope ...".

## Design note: `RegionSendOutcome` instead of a third `SendOutcome` variant

The spec says "the new `SendOutcome` variant". `SendOutcome` is also returned by `signalExit`/`signalKill` and
switched on exhaustively by `zap_proc_send`, `zap_proc_send_correlated`, `zap_proc_exit_signal`, `zap_proc_kill` and
the trace point — none of which can ever see a domain refusal. Adding the variant there would force `unreachable`
arms in all of them. Instead the region publish returns its own `RegionSendOutcome {delivered, dead_lettered,
relocation_domain_mismatch}`, and the lookup/pin/push code is shared (`pinLiveTarget`, `pushEnvelope`), so nothing is
duplicated and no impossible arm exists. The C ABI is exactly the spec's (`relocation_domain_mismatch` = 3).

## Red → green evidence

Flags: `-Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache`.

### New tests, shown red first (`e67373c6`, `zig build test-kernel -Dtest-filter='abi: relocation'`)

- K10 `abi: relocation — region_move_admissible admits only a live same-domain target`: RED `expected false, found true`
  (both modes) — `pid_is_refcounted` said yes for a live domain-B target.
- K11 `abi: relocation — an unadopted region freed by its receiver is reclaimed through the witness`: RED
  `expected 1, found 0` (both modes) — the caller hook ran, not the detaching manager's free function.
- Run summary at `e67373c6`: `2/5 steps succeeded (2 failed); 8/24 tests passed (16 failed)`.

### Kernel, filter `abi: relocation` (Debug + ReleaseFast)

- Before (CP2 `f9641801`): `8/20 tests passed (12 failed)`; with the two new reds (`e67373c6`): `8/24 (16 failed)`.
- After (`6fae5ba1`): `2/5 steps succeeded (2 failed); 20/24 tests passed (4 failed)`.
- Green now: K2, K3, K7, K8, K10, K11 (both modes); K1, K4, K9 still green.
- Still red, SAME text as CP1/CP2: K5 `expected null, found u8@<addr>`; K6 `expected null, found u8@<addr>` (both modes).

### Full kernel suite, `zig build test-kernel` (no filter, Debug + ReleaseFast)

- Before (CP2): `873/890 tests passed (5 skipped, 12 failed)`.
- After: `2/5 steps succeeded (2 failed); 885/894 tests passed (5 skipped, 4 failed)` — the 4 are exactly K5 and K6
  × 2 modes; every other kernel test (including the renamed flight-contract, Blob/String-tier and socket-handoff
  crash-matrix tests) passes.

### Root, `zig build test -Dtest-filter='P1-PROG-03a'`

- Before (CP2) and after: `56/58 steps succeeded (1 failed); 397/404 tests passed (6 skipped, 1 failed)`. The one
  failure is unchanged and not this lane's: `ledger_commit_set_gate_test` reports orchestrator commit `2e2d990`
  unnamed on the ledger's named branch (see CP2 handoff).

### Script fixture `script_fixtures/run_relocation_domain_proof.sh` (manifest default, `ZAP_NO_MANIFEST_DAEMON=1`)

- Before (CP2): exit 1, `6 PASS / 24 FAIL`.
- After: exit 1, `22 PASS / 8 FAIL`. **S1-S5 all green**:
  - S1 ARC→ForeignRc: `S1 verified=true moves=0`, ForeignRc counters all zero.
  - S2 ForeignRc→ARC: `S2 verified=true moves=0`, no ARC magic panic.
  - S3 ForeignRc→ForeignRc: still moves (`moves=1`, one detach, one adopt, no foreign context).
  - S4 orphan: `region_detaches=1 region_adopts=0 orphan_reclaims=1 foreign_regions=0`, final `live_contexts=0`;
    the ARC manifest never touched it.
  - S5 Legacy→Legacy `moves=0`, ARC→Legacy `verified=true moves=0`, no sentinel.
- S6 is the only red, as the CP1 handoff predicted: the enqueue check now turns the cross-domain send into a COPY, so
  the program runs to `S6 received=1000`, exit 0, and the located-fault checks fail ("S6 must fault, but exited 0",
  plus the 7 message checks). Its failure text therefore changed from the bare ARC magic panic to "exited 0" — the
  expected CP3 state; CP4 adds the replay mechanism that reaches the receive-side check.

### Zest (`zap test -Doptimize=Debug -Druntime-concurrency=on <suite>`, flags before the path, ReleaseSafe zap from `6fae5ba1`)

| suite | result |
|---|---|
| concurrency/relocation_domain (Z1-Z5) | 6 tests, 0 failures; 19 assertions, 0 failures |
| concurrency/move_send | 8 / 0 |
| concurrency/orc_move | 3 / 0 |
| concurrency/cross_model_send | 3 / 0 |
| concurrency/two_manager_proof | 1 / 0 |
| concurrency/per_process_refcount_dispatch | 2 / 0 |
| concurrency/socket_handoff | 1 / 0 |
| concurrency/blob | 16 / 0 |
| concurrency/string_blob | 12 / 0 |
| concurrency/socket | 12 / 0 |
| concurrency/socket_server | 9 / 0 |
| socket (test/socket_test.zap) | 10 / 0 |

### Leak check of the region-move mismatch path — NOT possible with Tracking / concurrency off

`zap test -Doptimize=Debug -Dmemory=Memory.Tracking -Druntime-concurrency=off test/concurrency/move_send_test.zap`
fails to compile: 14 × `Process operations require the concurrency runtime, which is compiled out of this binary`.
The region path is doubly unreachable there: `Process.send_move` needs processes (concurrency on), and the move
branch in `send_message_moved` is compiled only under a refcounted manifest (`comptime refcount_v1_active`), so a
Tracking manifest compiles it out. The only leak evidence for this path is concurrency-on and therefore NOT Tracking
evidence: the ForeignRc sentinel counters in S1-S5 (S4: the orphan reclaimed exactly once by its own manager,
`live_contexts=0` at the end; S1/S2/S5: zero detaches, zero foreign blocks) and the kernel K-cells' exact reclaim
counts. The rollback-then-copy branch after a `relocation_domain_mismatch` from `zap_proc_send_region` is not
reachable from safe Zap at all (a positive pre-check cannot be followed by a mismatch: domains are immutable per pid
generation); its kernel half is covered by K2/K3, the runtime branch only by review.

## Notes for the orchestrator

- `docs/concurrency-implementation-plan.md` still names `zap_proc_send_moved` / `pid_is_refcounted` historically;
  left untouched (plan record, not a contract). `docs/memory-manager-abi.md` gets the transactional contract in CP4
  (§10.7) per the spec.
- The root-module run again recreated `<wt>/zig-out`, `<wt>/.zig-cache` and a `zig-out/bin/zap` manifest daemon
  (CP2 defect 1); the script left `script_fixtures/relocation_domain_proof/zap-out`. All removed and killed here.

## SPINE REQUEST

None.

## Next step

CP4: `zap_proc_envelope_begin_region_adopt` / `..._commit_region_adopt` (refuse `.flight`/`.copied` with
`not_a_region`, refuse a foreign witness with `relocation_domain_mismatch`, keep the obligation), `zap_proc_envelope_take_flight`
(refuses `.region`), delete `take_moved`, reorder `decodeReceivedEnvelope` (validate before adopt), the located-fault
message, the S6 replay mechanism, ABI doc §10.7, `lib/process.zap` / `lib/memory/{arc,orc}.zap` `@doc`. Expected greens
K5, K6, S6.
