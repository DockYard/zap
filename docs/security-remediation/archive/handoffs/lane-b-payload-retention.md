# Lane B handoff: payload-retention (+ spawn binding allocation, TLS identity root cause, P0-01 CP2 re-critic items)

Programs: **P1-PROG-03a** follow-ups to D1 (lane-b-d1-send-alloc "New defects" 1 and 2) and **P0-01** CP2 re-critic
(`tmp/scratch/tv/critic-cp2-d1.txt`: lane defect 1 incl. the spawn-closure class and the held-copied variant; item 3,
the third whole-image receive `@panic`). Branch `lane-b-payload-retention`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a3319c94a234f1275`.

Base: `security/remediation-wave-4-p0-07-pattern-identity` at **7f1293ea** (still the tip when this was written; the
branch is a fast-forward of it). No spine file, build.zig, CLAUDE.md or ledger touched. **No SPINE REQUEST.**

## Commits (in order)

| SHA | What |
|---|---|
| `aba05908` | fix(concurrency): a dying process frees every copied payload and its unstarted spawn closure before DOWN |
| `17d1ec5b` | perf(concurrency): per-process manager bindings come from libc's allocator, not one mmap per spawn |
| `f4209c54` | fix(concurrency): a moved region that fails receive validation ends only the receiver (re-critic item 3) |
| `3c88dd08` | bench(concurrency): move-bench spawn mode, the process lifecycle through the runtime's spawn path |

## 1. Copied-payload retention (aba05908)

Root cause: `Scheduler.reclaimUndeliveredEnvelope` (scheduler.zig) reclaimed moved payloads (witness/hook) and signal
payloads (payload seam), but for a copied USER payload it only returned the envelope header; the ledger block waited
for `Ledger.sweep` at runtime deinit. It is the one reclaim for both the mailbox drain and the step-4e custody slot,
so both leaked. The spawn closure of a process killed before its first quantum leaked the same way (the trampoline
that frees it never ran).

Fix:
- `reclaimUndeliveredEnvelope` frees every non-null copied payload through the payload seam (the P2-J1 invariant:
  in a seam-wired runtime every copied payload is a ledger block; a seamless standalone kernel scheduler leaves it to
  the test that stamped it). Transfer kinds unchanged: region via witness, flight via hook, copied via seam.
- The mailbox drain moved before the exit signals: new step **5a** (after `closeAndQuiesce`, before 5b). Safe: the
  drain pushes nothing, and 5b never targets the dying process (its pid left the table at step 2). Step numbers
  after it were renumbered (abandon 6, stack 7, heap 8; 4d's reference updated).
- New kernel option `SpawnOptions.reclaim_unstarted_argument` (`UnstartedArgumentReclaimFn`), stored on the record;
  new step **4f** runs it when the fiber is still `.ready` (never resumed), before 5b. abi passes
  `reclaimUnstartedSpawnClosure`. Straggler teardown at shutdown goes through the same path, so the deinit sweep
  now only meets blocks no process consumed.
- Docs: scheduler module doc step 5, `signal.PayloadSeam`, abi module doc payload seam, `LedgerBlock`,
  `SpawnClosure`.

Exactly-once: a block is freed by exactly one of: the receiver's `envelope_free` (custody released first), the
teardown (custody slot or drain), the sender's dead-letter undo (nothing enqueued), the trampoline, or 4f (only when
`.ready`, i.e. the trampoline never ran). Dead-letter forwards are new blocks with their own single owner.

## 2. Spawn binding allocation (17d1ec5b)

`createProcessBinding` used `backing_allocator` (page allocator): an mmap per spawn, a munmap per exit. D1's
allocator constant is reused (no new allocator), renamed `payload_block_allocator` ->
`message_and_process_block_allocator` (still `std.heap.c_allocator`) and documented for both block kinds; it backs
the binding's create/destroy. `backing_allocator`'s doc no longer lists bindings.

## 3. Third whole-image receive @panic (f4209c54)

`adoptReceivedRegion` VALIDATE (runtime.zig): a moved cell whose header does not reproduce the envelope's length
under the receive layout (a `Pid.of`-retyped `send_move` of a `[i32]` region to a `[i64]` receive, same domain)
`@panic`ked the image. New `regionShapeFault` -> `classifiedFault(.panic, "runtime_error", ...)`: ends only the
receiver; nothing was adopted, so the step-4e custody reclaim returns the region through its witness. Not a P0-02
residual: P0-02 replaces the validation (producer descriptor), not the fault sink.

## Red / green evidence

Commands (canonical `-Dzap-compiler-lib/-Dllvm-lib-path/-Dzig-fork-root/-Dzig-lib-dir`, `--cache-dir
<wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache`):
- kernel: `~/projects/zig/zig-out/bin/zig build test-kernel [-Dtest-filter='<f>'] --summary all` (Debug + ReleaseFast)
- Zest: `HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib
  ZAP_LIB_DIR=<wt>/lib <wt>/tmp/lane-install/bin/zap test -Doptimize=<m> -Druntime-concurrency=on <suite>`

| Cell (abi.zig unless noted) | Before | After |
|---|---|---|
| "a copied payload still queued when its receiver ends is freed by the receiver's teardown" (the pinned cell, flipped from 1 to 0, checked before deinit) | RED both modes: expected 0, found 1 | GREEN |
| "teardown: copied payloads queued at and held by a receiver are freed before DOWN reaches a monitor on another core" (exit / fault / kill; 2-core production pool; 8 queued + 1 held; an observing backing allocator flags any retention block freed while DOWN sits in the monitor's mailbox; ledger count read after `await_signal`) | RED both modes x3: expected 9 frees at DOWN, found 0 | GREEN |
| same cells, mutation: drain kept after 5b | — | RED x3 both modes (freed-after-DOWN flag), proving the ordering assert is load-bearing |
| "payloads freed by receiver teardown and dead-letter forwards to a dying sink are each freed exactly once" (seeded 1 core; receiver dies with 5 queued; 4 sends to the dead pid forwarded to a sink killed holding 1 + 3 queued; FailingAllocator counting: allocations == deallocations == 3+5+2*4+2, bytes balance, before deinit) | RED both modes: expected 0 live, found 9 | GREEN |
| K6 "an envelope held mid-decode is reclaimed when the process exits / is killed / faults (copied payload)" | mutation (teardown frees signal payloads only): RED x3 both modes, expected 0 found 1 | GREEN |
| "teardown: a process killed before its first quantum frees its spawn closure before DOWN" (seeded 1 core; victim provably never ran) | RED both modes: expected 0, found 1 | GREEN |
| "per-process manager bindings pack densely, never one OS page per spawn" (64 live bindings span <= 8 pages) | RED both modes (64 pages) | GREEN |
| process_fault_test.zap "a moved region whose cell header does not match the receive layout ends only the child" | RED: image died at the cell (Zig @panic, rc=1, no summary) | GREEN Debug + ReleaseFast: 8 tests / 22 assertions, 0 failures |

Filtered green: `payload` 34/34, `teardown: ` 30/30, `binding` 8/8 (both modes).

Full verification at HEAD `3c88dd08` (kernel/runtime unchanged since f4209c54):
- Full kernel suite unfiltered: **959/964 passed (5 skipped), 0 failed** — Debug 481 pass / 1 skip, ReleaseFast 478
  pass / 4 skip (482 each). (D1 handoff baseline: 941/946.)
- Zest Debug (flags before path; no stale cache hits): process_fault 8/0 (22), dead_letter_sink 5/0 (17), receive
  10/0, move_send 8/0 (21), orc_move 3/0, cross_model_send 3/0 (13), two_manager_proof 1/0, per_process_refcount_dispatch
  2/0, socket_handoff 1/0, blob 16/0 (73), string_blob 12/0 (51), relocation_domain 6/0 (19), supervisor 21/0 (89),
  process 12/0, signal 18/0 (49), tls_identity 7/0 (31), tls_test 23/0 (48), tls_server 4/0 (16).
  ReleaseFast: process_fault 8/0, dead_letter_sink 5/0, move_send 8/0, tls_identity 7/0, tls_server 4/0.
- `script_fixtures/run_relocation_domain_proof.sh -Doptimize=Debug`: 41 PASS, "RESULT: all relocation-domain
  contracts PASS".
- `script_fixtures/run_root_exit_status_proof.sh`: R1-R4 PASS, "RESULT: root exit status proof PASS".
- Logs: `tmp/analysis/payload-retention/` (red/green/mutation kernel logs, kernel-full.log, suites/, proofs).

## Spawn measurement (paired)

Harness: new `move-bench spawn` (runtime spawn path, real ARC manager; spawn -> first quantum -> one copied i64 send
-> exit teardown -> root receive; 20,000 lifecycles x 7 reps) plus the kernel bench `spawn-serial` as the control
(scheduler only, never touches the binding). ReleaseFast, `ZAP_SCHED_CORES=1`, harness from this worktree against
frozen trees BASE = `aba05908` src, CHANGE = `17d1ec5b` src (binding change only). 13 paired samples, order
alternating per sample, load1 19-27 (other lanes running; every file records uptime). Scripts
`tmp/analysis/payload-retention/scripts/`, raw `paired/`, table `paired-stats.md`.

| Row | BASE -> CHANGE (median) | Paired median delta [95% CI] | Sign | Verdict |
|---|---|---|---|---|
| move-bench spawn lifecycle, median per op | 10,387 -> 6,508 ns | -38.3% [-39.2, -36.8] | 0/13, p<0.001 | improvement |
| move-bench spawn lifecycle, min per op | 9,976 -> 5,889 ns | -40.6% [-42.6, -38.6] | 0/13 | improvement |
| kernel spawn-serial (control) | 3,727 -> 3,809 ns | +0.8% [-0.1, +5.6] | 9/4, p=0.27 | within noise |

## TLS identity failure: root cause (not fixed: outside lane B's files)

`tls_identity_test.zap:183` ("legitimate intermediate-issued chain VERIFIES and echoes") is not a chain-building,
fork-crypto or fixture bug. Ruled out: the fixture (openssl verify of the chain against the root with
`-verify_hostname victim.example -purpose sslserver`: OK; certs valid 2026-2036), DNS SAN matching (fork
`verifyReferenceIdentity` is correct and the IP chain uses the same intermediate), and ECDSA P-256 DER (probe: 20,000
sign/toDer/fromDer/verify round trips, 0 failures). At HEAD the suite passes 7/7 in isolation (7 Debug runs).

Reproduced under parallel load: the compiled Debug test binary, 10 concurrent loops: **77/100 and 44/60 runs fail**
(ReleaseFast 6 loops: 0/48). Instrumented (temporary, reverted): the client handshake completes in ~40-70 ms, then
the client's `recv` fails `:econnreset` (51x), occasionally the connect fails `:tls_handshake_failed`/`:econnreset`;
the server's echo handler never sees the connection. With `accept_poll_ms: 5000` in the test's `ServerOptions`:
**0/60 failing**. Evidence: `tmp/analysis/payload-retention/tls-root-cause/`.

Cause: `Socket.Server.accept_next` (lib/socket/server.zap:648-653) calls `Tls.accept(listener,
options.accept_poll_ms)`, and `Tls.accept`'s ONE timeout bounds both the accept wait and the whole TLS server
handshake (lib/tls.zap:436, runtime `tls_accept` passes `timeout_ms` to `tlsServerHandshake`). The default
`accept_poll_ms` is **50 ms** (lib/socket/server_options.zap:64). A Debug server handshake is ~40 ms, so under load it
exceeds 50 ms; the acceptor drops the connection (RST, the client already sent its Finished and data). This is also
the likely cause of the `tls_server_test` flake (cs69/cs71: 3 of 4 clients). It is a production defect, not only a
test flake: a TLS `Socket.Server` drops every client whose handshake takes longer than the accept poll, i.e. any
client more than ~50 ms RTT away.

Fix shape for the owner of lib/socket/server.zap (not a lane-B file, so not touched): separate the handshake from the
accept poll. The robust shape is the Erlang/Go one: the acceptor accepts plaintext, the per-connection handler runs
the server handshake (`Tls.upgrade_server` with its own handshake deadline from `ServerOptions`), so a slow or hostile
handshake neither stalls the acceptor nor is held to the 50 ms heartbeat. Red first: a Zest cell whose client
handshake legitimately takes longer than `accept_poll_ms` (e.g. a client that delays its Finished past the poll, or a
small `accept_poll_ms` with a normal handshake) must still echo.

## New defects found (not fixed)

1. **TLS Socket.Server handshake bounded by the 50 ms accept poll** (above). Owner: lib/socket (Socket.Server).
2. **One OS mapping per spawn remains in the ARC manager.** The per-process ARC context is allocated through the page
   allocator at `init` (src/memory/arc/manager.zig ~1179; the module doc at ~63 says why c_allocator is not used
   there), plus slab pages on first allocation. The spawn lifecycle row is still ~6.5 us against ~3.6 us for the
   kernel's scheduler-only spawn. Out of this item's scope (the brief named the binding); an item of its own if spawn
   latency matters.
3. **The deinit ledger sweep is now only a backstop.** Every block has a consuming event, and shutdown tears
   stragglers down through `teardownProcess` before the sweep, so a correct runtime reaches the sweep with zero
   blocks. It could become a leak oracle (assert empty) like the registry and signal pools; not done (behavior change
   outside the brief).

## Next step

Orchestrator lands the four commits (ff-only from 7f1293ea). Open: the Socket.Server TLS handshake deadline (defect 1,
its owner), the ARC per-process context mapping (defect 2) if spawn latency matters, and the sweep-as-oracle question
(defect 3).

## Cleanup

Deleted tmp/lane-cache, tmp/lane-gcache, tmp/lane-home, tmp/lane-install, tmp/bench (frozen trees + bench binaries)
and tmp/scratch. No daemon or background process of this lane remains. Kept: this handoff and
`tmp/analysis/payload-retention/` (logs, raw bench data, stats, scripts).
