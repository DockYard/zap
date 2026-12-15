# Lane B — p1prog03a-followup — P1-PROG-03a critic follow-up (+ P1-05-F sweep doc fix)

Program **P1-PROG-03a** (critic `tmp/scratch/tv/critic-p1prog03a.txt`), plus the coordinator's mid-task addition:
**P1-05-F sweep** critic (`tmp/scratch/tv/critic-sweep-cd21.txt`) Item 1 BLOCKING finding 1 (doc-only) and the two
cheap non-blocking items. Branch `lane-b-p1prog03a-followup`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a9366853e0056558f`, on top of `ecf08a4e`
(tip of `lane-b-p105f-sweep`). Nothing landed.

## Commits (on top of `ecf08a4e`)

| SHA | What |
|---|---|
| `f2d6af68` | test: reds — K13 (one dead letter per move send), kernel sink-forwarding cell, Zest dead_letter_sink (Blob red + large-List guard), relocation proof S7 (raw receive) and S2/S5 rollback expectations |
| `d9b3d3cb` | docs(socket): P1-05-F sweep finding 1 — `Socket.local_port`, `Socket.Listener.local_address`, both struct-doc exception lists; `get_option` out-of-range sentence; `gateOffOwnedFd` helper |
| `0914550e` | fix: C1/P1 — delete the advisory pre-check; #8 — region and flight publishes forward dead letters to the sink |
| `48a96fa6` | fix: S2 — receive_raw refuses a moved payload; P3 — Blob/Socket arms read the kind only on the fault path; P4 — one non-generic kind fault |
| `a8d10efc` | docs: ABI §10.7/§8.6 (S1, S3, C2, C3, S7); C2 wording in runtime; nits (`RelocationDomainId.isZero`, `RegionAdoptView` layout assert, mismatch-code mirror moved in `0914550e`); `lib/process.zap` receive_raw `@doc` |

## What changed, by critic item

- **C1 (blocking) + decision P1.** Deleted `zap_proc_region_move_admissible` (kernel export),
  `ProcessContext.regionMoveAdmissible` (scheduler) and the runtime extern. `attemptRegionMoveSend` now: rc==1 check →
  `ArcRuntime.detachRegion` → `zap_proc_send_region` (the one authority) → on `relocation_domain_mismatch` re-adopt and
  return null (caller copies); on dead-letter/OOM re-adopt and release. The target is resolved exactly once per move.
  K8 rewritten (the publish dead-letters a stale pid whose slot a domain-B process recycled — never compared against
  the occupant), K10 rewritten (publish statuses `ok` / `relocation_domain_mismatch` ×2, region enqueued only into A′,
  reclaimed once through the witness). New K13 asserts `dead_letter_count` +1 and the hook fires once.
- **#8 (pre-existing).** `zap_proc_send_region` and `zap_proc_send_flight` now forward dead letters through the one
  `forwardDeadLetterToSink`; all three user send exports enter through `enterUserSend` (clears the thread-local reason).
  This had to land with C1: once the pre-check is gone a dead move send no longer reaches the copy path, so without #8
  the sink would have gone silent for it. Blob / large-String / Socket moves (all flights) now reach the sink too.
- **S2.** `receiveScalarMessage` refuses any non-`copied` transfer with `movedPayloadKindFault` before the size check;
  each `receive_*` passes the Zap spelling (`i64`, `u64`, `f64`, `Bool`, `Atom`). Reachable from safe Zap: proof S7.
- **S3.** ABI §10.7 Abort step reworded (nothing is reclaimed on the interim whole-image panic: `defer` is skipped and the
  envelope has left the mailbox) + an explicit **Duty for P0-01** paragraph (free the held envelope or park it on the
  PCB; covers decode, correlated decode, raw scalar receive).
- **S1.** Documented in §10.7 as a known gap owned by P0-02 (both shapes, the kind-specific take that closes it). **No
  red test**: both shapes are memory-unsafe (shape 1 fabricates a `BlobHeader` in front of the socket's 8-byte ledger
  cell; shape 2 runs `socket_domain.close` on Blob bytes and `ledger.free`s a Blob payload before panicking), so running
  either corrupts the heap of the process that runs it. Exact shapes for the P0-02 ledger entry:
  - Shape 1: `receiver = Process.spawn(&blob_receiver/0)` where `blob_receiver` does `receive Blob { b -> b }`; the
    parent opens a `Socket` and `Process.send_move((Pid.of(receiver.raw) :: Pid(Socket)), socket)`. Reaches
    `zap_blob_adopt(flight_root)` (abi.zig `zap_blob_adopt`, `BlobDomain.handleForPayloadPointer`) with the socket
    flight cell; the socket's reclaim obligation is dropped (take_flight cleared it).
  - Shape 2: `receiver` does `receive Socket { s -> s }`; the parent `send_move`s `Blob.new("<8+ attacker bytes>")`
    through `Pid.of(receiver.raw) :: Pid(Blob)`. Reaches `zap_socket_adopt`, which reads the Blob bytes as successor
    handle bits, closes them in the socket domain if live, `ledger.free`s the Blob payload, then panics.
  - Red to add with the P0-02 fix: both shapes as relocation-proof-style fixture cases expecting a located kind fault
    ("got a Socket FLIGHT for a `Blob` receive" / vice versa), obligation intact.
- **C2.** "same-model"/"cross-model" → "a receiver admitted to the sender's relocation domain" at `send_message_moved`
  doc + its eligibility comment, `attemptRegionMoveSend`, `ArcRuntime.detachRegion`, ABI §8.6 (both paragraphs).
- **C3.** Now reachable from safe Zap (the pre-check no longer short-circuits): proof S1/S2/S5 run rollback-then-copy;
  S2 and S5 now assert the fixture manager's `region_detaches=1 region_adopts=1 orphan_reclaims=0` (recorded in §10.7).
- **P3.** Blob and Socket arms take the flight directly; `zap_proc_envelope_transfer_kind` is read only on their fault
  path (inside `movedPayloadKindFault`). String/container/copied arms read it once, after them.
- **P4.** `movedPayloadKindFault(receive_type_name: []const u8, envelope)` — one non-generic cold function; it reads the
  transfer kind itself.
- **Nits.** `RelocationDomainId.isZero` (mailbox.zig) used at `relocationAdmissible` and the admission mint; the
  `relocation_domain_mismatch` code mirror moved into `ZapConcurrencyKernel` (`region_send_relocation_domain_mismatch`);
  `RegionAdoptView` mirror layout-asserted (root@0, domains at the domain id's alignment; 40 B / 0 / 8 / 24 on 64-bit —
  written alignment-derived so 32-bit targets with 4-byte `u64` alignment still compile).
- **P2 (envelope 64→88 bytes): NOT changed**, per the brief — the CP5 numbers decide (compact witness vs. amend I7).

## Behaviour change to note (decision P1 consequence)

An unadmitted-but-refcounted sender (e.g. `Custom.LegacyRc`, any REFC v1.2 manager without RLOC) and an admitted
sender targeting another domain now pay **one detach + one re-adopt** (both O(1), own heap) per large `send_move`
before the copy. Previously the pre-check skipped the detach. Proof S5 shows it (`region_detaches=1 region_adopts=1`).
If CP5 shows it matters, a no-lookup self-admission query (reads only the sender's own PCB) would remove the
unadmitted-sender half without reintroducing a second target resolution — not done here (not asked; would be a new
export).

## P1-05-F sweep follow-up (coordinator addition, `d9b3d3cb`)

- Finding 1 (blocking, doc-only): `Socket.local_port` — "A closed or stale handle reads as the `:unavailable` address's
  port, `0`." (peer_port wording); `Socket.Listener.local_address` — "or `:unavailable` when `listener` is a closed or
  stale handle"; `Socket` struct doc exception list now `local_address`, `local_port`, `peer_address`, `peer_port`;
  `Socket.Listener` struct doc excepts `local_address`. `Listener.local_port` / `Listener.close` untouched (still panic).
- Non-blocking: `Socket.get_option` doc — "A code outside `0..7` names no option and also returns `-1`."; private
  `gateOffOwnedFd(handle_bits) ?socket_io.Fd` used by `set_option`, `get_option`, `gateOffOwnedEndpoint`;
  `gateOffFd = gateOffOwnedFd(h) orelse @panic(...)`. `gateOffDomain().fd(` now appears once in runtime.zig.

## Red → green evidence

Flags (all builds): `-Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a
-Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig
-Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache`.
Zest: `HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib
ZAP_LIB_DIR=<wt>/lib zap test -Doptimize=Debug -Druntime-concurrency=on <suite>` (flags before path).

### Reds (at `f2d6af68`)

- Kernel `zig build test-kernel -Dtest-filter='dead-letter'`: `2/5 steps succeeded (2 failed); 26/30 tests passed
  (4 failed)` — K13 `expected 1, found 2` (Debug + ReleaseFast); sink cell `expected 2, found 0` (both modes).
- Zest `test/concurrency/dead_letter_sink_test.zap`: `5 tests, 1 failures` — "a send_move of a Blob to a dead pid
  forwards DeadLetter metadata" (`forwarded_target = 0`); the large-List guard passes (its debug log shows the dead
  letter logged TWICE for one send — C1 visible).
- Relocation proof (`ZAP_NO_MANIFEST_DAEMON=1 ZAP=<wt>/tmp/lane-install/bin/zap script_fixtures/run_relocation_domain_proof.sh
  -Doptimize=Debug`): `exit 1, 27 PASS / 8 FAIL` — S2 rollback (`region_detaches=0 region_adopts=0`), S5 rollback (same),
  S7 ×6: `S7 received=2410381776500432952` (= "8 bytes!" little-endian), exit 0.

### Greens (at `a8d10efc`, zap rebuilt ReleaseSafe from it)

- Kernel filters: `-Dtest-filter='abi: relocation'` `5/5 steps succeeded; 28/28 tests passed`;
  `-Dtest-filter='dead-letter'` `5/5 steps succeeded; 30/30 tests passed` (both Debug + ReleaseFast).
- **Full kernel suite, unfiltered** (`zig build test-kernel`, Debug + ReleaseFast): `5/5 steps succeeded; 897/902 tests
  passed (5 skipped)`, 0 failed — Debug 450 pass / 1 skip, ReleaseFast 447 pass / 4 skip. (CP4: 891/896.) The
  `failed command:` lines in the log are the usual diagnostic stderr of passing `run test` steps.
- Root `zig build test -Dtest-filter='P1-PROG-03a'`: `56/58 steps succeeded (1 failed); 403/410 tests passed
  (6 skipped, 1 failed)` (CP4: 398/405). The one failure is only `ledger_commit_set_gate_test` ("the ACTIVE commit set
  is anchored to the BRANCH TIP"): the ledger's P0-07-CS-69 set does not name the campaign-branch commits under this
  lane's base (`01b9d35`, `3023b5d`, `76ad500`, `907da3d`, `b704942`, `e7b15d8`, `ea7def4`, `ffa5399`, … — the
  P1-PROG-03a and sweep commits). Ledger territory (lanes never edit it); the same category as CP4's single failure.
- Relocation proof, fresh build per mode: Debug `35 PASS / 0 FAIL`, ReleaseFast `35 PASS / 0 FAIL`, exit 0, "RESULT: all
  relocation-domain contracts PASS" (CP4 had 28 checks; +6 S7, +1 S2 rollback). S2 counters
  `region_detaches=1 region_adopts=1 orphan_reclaims=0`; S5 LegacyRc the same; S7:
  `** (runtime_error) zap: Process.receive got a moved Blob/Socket FLIGHT for a \`u64\` receive (... nothing was adopted)`,
  trace frame `raw_receive_flight.zap:39` (the receive line), exit 1.
- Zest, gate ON (`-Doptimize=Debug -Druntime-concurrency=on`, flags before path):

  | suite | result |
  |---|---|
  | concurrency/dead_letter_sink | 5 / 0 (17 assertions / 0) |
  | concurrency/relocation_domain (Z1-Z5) | 6 / 0 (19 / 0) |
  | concurrency/move_send | 8 / 0 (21 / 0) |
  | concurrency/orc_move | 3 / 0 |
  | concurrency/cross_model_send | 3 / 0 |
  | concurrency/two_manager_proof | 1 / 0 |
  | concurrency/per_process_refcount_dispatch | 2 / 0 |
  | concurrency/socket_handoff | 1 / 0 |
  | concurrency/blob | 16 / 0 (73 / 0) |
  | concurrency/string_blob | 12 / 0 (51 / 0) |
  | concurrency/receive | 10 / 0 |
  | concurrency/socket | 12 / 0 |
  | concurrency/socket_server | 9 / 0 (73 / 0) |
  | concurrency/socket_datagram | 10 / 0 |
  | test/socket_test.zap | 10 / 0 |
  | concurrency/socket_stream | exit 1, PRE-EXISTING compile failure (see below) |

- Zest, gate OFF (`-Druntime-concurrency=off`, for `gateOffOwnedFd`): socket_test 10/0, socket_endpoint_kind 15/0,
  socket_address 14/0, socket_datagram 9/0.
- `concurrency/socket_stream_test.zap` fails to COMPILE: `malformed ZIR: an operand references instruction %10
  (extended tuple_decl), which is not in scope` in the generated `Enumerable_i64VTable.zig`. This is the recorded
  pre-existing family (lane-b-p105f-ipv6.md: same suite exit 134 Sema `resolveInst` panic with a baseline check;
  after the CD-03 fork fix that panic is reported as this malformed-ZIR compile error — lane-c-p102a-res3.md records the
  identical `Enumerable_StringVTable %10` shape for framer_test; owners CD-03/CD-20). This item touches no compiler or
  protocol-vtable code; I did not rebuild a baseline zap to re-prove it.

## Leak evidence

Tracking leak checks remain impossible for these Process paths (concurrency required; region move compiled only under a
refcounted manifest — CP3 handoff). Counter evidence: K13/K8/K10/sink cell exact reclaim counts (A's
`free_detached_region` 0 on every dead-letter/refusal, exactly 1 for the one delivered-then-dropped region in K10);
fixture S2/S5 `region_detaches=1 region_adopts=1 orphan_reclaims=0` (the rollback re-homes the block, nothing orphaned);
S4 unchanged `live_contexts=0 ... orphan_reclaims=1`.

## New defects / observations

- `zap_proc_send_correlated` (the `call`/`Task` reply send) also never forwards a dead letter to the sink. Not in this
  item's scope (the brief named region and flight); it can enter through `enterUserSend` + `forwardDeadLetterToSink` the
  same way if the ledger wants replies to dead callers observable.
- Manifest daemons: the relocation proof run left two `zap __manifest-incremental-daemon` processes in
  `script_fixtures/relocation_domain_proof` despite `ZAP_NO_MANIFEST_DAEMON=1` (the known warm-daemon gap from the
  CD-21 handoff, defect 3). Killed.
- The runtime still has two inline zero-domain tests on the separate `AbiV1.ZapRelocationDomainIdV1` type
  (`renderRegionDomainMismatch`, the RLOC test); the critic noted the runtime mirror would need its own `isZero` — not
  asked, left.

## SPINE REQUEST

None.

## Next step

Orchestrator lands `f2d6af68..a8d10efc` with the P1-PROG-03a unit; CP5 decides P2 (envelope size) and whether the
unadmitted-sender detach/re-adopt cost needs the self-admission query noted above. Ledger: P1-PROG-03a
`current_state_note` should drop `zap_proc_pid_is_refcounted` and the pre-check; P0-02 gains the S1 red (shapes above);
P0-01 gains the envelope-reclaim duty (ABI §10.7).
