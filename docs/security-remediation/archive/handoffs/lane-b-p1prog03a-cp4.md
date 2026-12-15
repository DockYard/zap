# Lane B — p1prog03a-cp4 — P1-PROG-03a checkpoint 4 (transactional region receive) — COMBINED

Program **P1-PROG-03a**, checkpoint **CP4** (spec §3.3 steps 4-5, §5 row CP4) including the orchestrator's S6
decision **option (B)**. Branch `lane-b-p1prog03a`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a0bec8fd840b89939`. Nothing landed; the orchestrator lands
CP1-CP4 as one unit. Decisions assumed (unconfirmed): Q1-Q7 (a).

**Status: the whole CP1 red set is green** — K1-K12, A1-A3, S1-S6 (four optimize modes), Z1-Z5.

## Commits (on top of CP3 `6fae5ba1`)

| SHA | What |
|---|---|
| `0749a18c` | test: NEW reds — K12 (flight take refuses a region) and the runtime located-fault renderer test |
| `737d3754` | feat: CP4 — begin/commit region adopt, take_flight, transfer kind, validate-before-adopt, located faults, ABI §10.7, `@doc` updates |
| `7ea6fb98` | test: S6 redefined per option (B) — a Blob at a `receive [i64]` must fault located at the receive line |
| `dd825d3f` | fix: the kind fault names container receive types in Zap spelling (`[i64]`); §10.7 + K-section comment record the domain refusal as defense in depth |

## What changed

Kernel (`src/runtime/concurrency/abi.zig`):
- `zap_proc_envelope_transfer_kind(envelope) -> u8` (`ZapEnvelopeTransfer`: copied 0, region 1, flight 2).
- `zap_proc_envelope_begin_region_adopt(process, envelope, *ZapRegionAdoptView) -> i32` (`ZapRegionAdoptStatus`:
  `ready` 0, `not_a_region` 1, `relocation_domain_mismatch` 3): checks kind, then the witness domain against the
  caller's admission through the one helper `process.relocationAdmissible`, BEFORE touching the obligation; the view
  carries the root on `ready` and both domain ids (receiver all-zero if unadmitted).
- `zap_proc_envelope_commit_region_adopt(envelope)`: clears the witness (panics if no region — runtime bug).
- `zap_proc_envelope_take_flight(envelope) -> ?root`: only a flight; null with the obligation intact otherwise.
- **Deleted** `zap_proc_envelope_take_moved` (no alias). K-tests share `relocationBeginAndCommitRegion`; K5 asserts
  `not_a_region`, K6 asserts `relocation_domain_mismatch` and both view domains.

Runtime (`src/runtime.zig`):
- Extern mirror for the four exports, `RegionAdoptView`, the kind/status codes.
- `decodeReceivedEnvelope` dispatches on the transfer kind: Blob/Socket arms take flights; large-String arm takes a
  flight or walks a copy; a flat `List`/`Map` receive adopts a region transactionally (`adoptReceivedRegion`: begin →
  validate the cell header against the receive layout BEFORE adopt → `ArcRuntime.adoptRegion` → commit, nothing between
  adopt and commit); any other kind/type pairing is a located fault.
- Located faults (interim whole-image panic, symbolized trace): `regionReceiveFault` /
  `renderRegionDomainMismatch` ("relocation domain mismatch at a `[i64]` receive: … detached in relocation domain
  <hi>:<lo>, but this process's relocation domain is <hi>:<lo>[ (not relocation-admitted)]");
  `movedPayloadKindFault` ("got a moved Blob/Socket FLIGHT for a `[i64]` receive … nothing was adopted"), naming the
  receive type via `receiveTypeDisplayName` (`[E]` / `%{K => V}` for move-eligible containers).

Docs / Zap: `docs/memory-manager-abi.md` **§10.7 Transactional relocation** (admission, Transfer table, five steps with
the exact exports, I1-I7, `RegionSendOutcome` rationale, and — new — what a program can reach vs. what is defense in
depth); `lib/process.zap` `send_move` `@doc` (one-domain rule); `lib/memory/arc.zap`, `lib/memory/orc.zap` `@doc`
(PageBlock membership).

## S6 (option B)

Old S6 (CP1): a `Custom.ForeignRc` region at an ARC `receive [i64]`, expecting "relocation domain mismatch" + both
domain ids. It can no longer apply: since CP3 the enqueue refuses the cross-domain region (the program copies:
`S6 received=1000`, exit 0), and the witness and the receiver's admission are immutable per pid generation, so no
kernel path can put a foreign-domain region in front of a receive; any injection path would ship a check bypass or a
mode switch (forbidden).

New S6 (`script_fixtures/relocation_domain_proof/lib/relocation_proof/wrong_kind_receive.zap`, struct
`RelocationProof.WrongKindReceive`; `cross_domain_receive.zap` deleted): the parent re-types a `receive [i64]` child's
pid with `Pid.of` and `send_move`s a `Blob`. Checks: faults (exit ≠ 0); "Process.receive got a moved Blob/Socket
FLIGHT"; "`[i64]` receive"; "nothing was adopted"; the trace frame `wrong_kind_receive.zap:<receive line>`; never
"S6 received="; never "corrupt LargeHeader magic". The domain-mismatch receive refusal is covered by K6 and the
renderer unit test (fixture header, `.zap` `@doc`, §10.7 and the kernel K-section comment all say so).

Red against the shape it replaces — `src`+`lib` temporarily checked out at CP3 `6fae5ba1`, zap rebuilt, proof run
(manifest default mode): `exit 1, 25 PASS / 3 FAIL`; S6 output
`** (runtime_error) reached unreachable code … zap_runtime.ArcRuntime.adoptRegion … wrong_kind_receive.zap:42` — the
Blob payload was handed to the ARC manager's `adopt_region` as if it were a list block. Failing checks: "names the
wrong kind", "names the receive type", "says nothing was adopted". (`src`/`lib` restored to HEAD afterwards.)

## Evidence

Flags as in the lane rules. Updated CP1 checkpoint map (all green at `dd825d3f`):

| id | green at | final evidence |
|---|---|---|
| K1 | CP2 | admission minted only from REFC v1.2 + RLOC |
| K2, K3, K7, K8 | CP3 | enqueue refusal / zero domain / detaching-manager reclaim / generation-checked pre-check |
| K4, K9 | guards | same-domain begin/commit; publish OOM rollback |
| K5, K6 | CP4 | begin refuses a flight (`not_a_region`) / a foreign witness (`relocation_domain_mismatch`), obligation kept |
| K10, K11 | CP3 (new) | admissibility compares live domains; receiver-freed region reclaims through the witness |
| K12 | CP4 (new) | flight take refuses a region, obligation kept |
| A1-A3 | CP2 | canonical RLOC decls; ARC/ORC serve PageBlock; others none |
| S1-S5 | CP3 | copies across domains; same-domain move; orphan reclaimed by its own manager |
| S6 | CP4 (redefined, option B) | located wrong-kind fault at the receive line |
| Z1-Z5 | guards | unchanged |

Runs:
- Kernel `zig build test-kernel -Dtest-filter='abi: relocation' --summary all` (Debug + ReleaseFast) at `dd825d3f`:
  `5/5 steps succeeded; 26/26 tests passed`. (Red at `0749a18c`: `20/26, 6 failed` = K5, K6, K12 × 2.)
- Full kernel `zig build test-kernel` (unfiltered, both modes) at `737d3754`: `891/896 passed, 5 skipped, 0 failed`
  (CP3: `885/894, 4 failed`). `dd825d3f` changes only a kernel comment.
- Root `zig build test -Dtest-filter='P1-PROG-03a'`: `398/405, 6 skipped, 1 failed` at `737d3754` — the failure is
  only `ledger_commit_set_gate_test` (orchestrator commit `2e2d990` unnamed on the ledger's named branch). Red at
  `0749a18c`: `397/405, 2 failed` (renderer presence check + ledger gate). Rerun at `dd825d3f`: see the line appended
  at the end of this file.
- Script fixture at `dd825d3f`, four modes (`run_relocation_domain_proof.sh -Doptimize=<mode>`, fresh build per run):
  Debug `28 PASS / 0 FAIL`, ReleaseSafe `28/0`, ReleaseFast `28/0`, ReleaseSmall `28/0` — exit 0 each,
  "RESULT: all relocation-domain contracts PASS". (CP3: `22/8`.)
- Zest at `737d3754` (all `-Doptimize=Debug -Druntime-concurrency=on`, flags before path): relocation_domain 6/0
  (19 assertions/0), move_send 8/0, orc_move 3/0, cross_model_send 3/0, two_manager_proof 1/0,
  per_process_refcount_dispatch 2/0, socket_handoff 1/0, blob 16/0, string_blob 12/0, concurrency/socket 12/0,
  concurrency/socket_server 9/0, test/socket_test.zap 10/0. Z1-Z5 rerun at `dd825d3f`: 6/0, 19 assertions/0.

## Leak evidence

Tracking leak checks are impossible for these Process paths (concurrency required; the region move is compiled only
under a refcounted manifest — shown at CP3: `move_send_test.zap` with `-Dmemory=Memory.Tracking
-Druntime-concurrency=off` fails to compile, "Process operations require the concurrency runtime"). Counter-based
evidence (concurrency on): exact per-manager reclaim counts in K4-K7, K11, K12; ForeignRc sentinel counters S3
`region_detaches=1 region_adopts=1 orphan_reclaims=0`, S4 `region_detaches=1 region_adopts=0 orphan_reclaims=1`
with final `live_contexts=0`, S1/S2/S5 zero detaches/adopts and zero foreign blocks.

## Notes

- `docs/concurrency-implementation-plan.md` still names the deleted exports historically (plan record); untouched.
- One root run in this checkpoint was killed by an external SIGTERM after 7 minutes (not a timeout); reruns completed.
- Root runs recreate `<wt>/zig-out`, `<wt>/.zig-cache` and a manifest daemon (CP2 defect 1); removed/killed each time.

## SPINE REQUEST

None.

## Next step

Orchestrator lands CP1-CP4 (`377c7881` … `dd825d3f`) as one unit and runs CP5 (matrix, performance, critic).

Root rerun at `dd825d3f` (`-Dtest-filter=P1-PROG-03a`): `56/58 steps succeeded (1 failed); 398/405 tests passed (6 skipped, 1 failed)` — the failure is only `ledger_commit_set_gate_test` (orchestrator commit, not this lane).
