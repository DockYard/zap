# Lane B handoff: tls-secrets (+ TLS-deadline critic additions S1, S2, S3, P1, C1–C4)

Program: the three "New defects" of `lane-b-tls-handshake-deadline` (close_notify after the fd closed; a session
leaked by a kill after a pool-thread handshake; the private key copied by value onto the fiber stack) plus the
TLS-deadline critic's additions (`tmp/scratch/tv/critic-tls-deadline.txt`: S1, S2, S3, P1, C1–C4).

Branch `lane-b-tls-secrets`, worktree `/Users/bcardarella/projects/zap/.claude/worktrees/agent-aef688e715f11c8ab`,
base `security/remediation-wave-4-p0-07-pattern-identity` at **9e68e463** (fast-forward of it; note the campaign
tip has since moved — the main checkout is at f3343a63). No spine file, `build.zig`, `CLAUDE.md` or ledger touched.
**No SPINE REQUEST.**

## FORK DEPENDENCY (land first)

Fork branch **`lane-b-tls-secrets`** at **`ddc702b960`**, one commit on the fork campaign tip `c412090437`
(`security/remediation-wave-4-p0-07-zir-inspection`). Fork worktree removed; branch kept.

- `tls.Server.Options.private_key` is now `*const PrivateKey` (read in place); `Server.init` signs through the
  pointer (the scrubbed working copy, itself a stack copy, is gone); `PrivateKey.sign` captures each key pair by
  pointer. `Server_test.zig` + `tools/bogo/bogo_shim.zig` pass `&key`.
- std-only change (`lib/std/crypto/tls/{Server,PrivateKey,Server_test}.zig`): **no `libzap_compiler.a` rebuild
  needed**, but the zap binary embeds the std at build time, so zap must be rebuilt against the landed fork `lib/`
  (and `~/projects/zig/zig-out/lib/zig` refreshed if kernel tests use the installed std).
- Zap commit `4e278dd2` does **not compile** against an older fork std (`.private_key = &config.private_key`).
- Fork evidence: new cell "Server.Options holds the private key by reference" RED at c412090437
  (TestUnexpectedResult); `zig test --zig-lib-dir lib lib/std/crypto/tls/Server_test.zig` **59/59** after.
- Pre-existing, not this lane: the BoGo shim does not compile at the fork tip (`bogo_shim.zig:527`:
  `Client.Options.Host` has no `explicit` arm since the typed-identity change).

## Zap commits (in order)

| SHA | What |
|---|---|
| `65379568` | item 1: close_notify over its own fd BEFORE the fd closes; never waits on the peer |
| `03abfc19` | item 2: an established session is in PCB teardown custody until its socket binds it |
| `405dfcd7` | S1: `Tls.upgrade_server`'s one-shot config is held by the pending socket for the whole handshake |
| `4e278dd2` | item 3: the server handshake passes the private key by reference (needs fork `ddc702b960`) |
| `f2ce1dd8` | S2/S3/C1–C4: pool-capacity doc qualifications, drain-kill coverage cell, nits |

### 1. close_notify ordering (65379568)

- `socket_io.closeSocketWithTlsState(fd, SocketTlsState)`: the ONE close order both funnels share (gate-ON
  `closeResolvedSocket`, gate-OFF `gateOffCloseResolved` now just map `SocketKind` → `SocketTlsState`): drop the
  TLS state first (session close_notify, or config release), then close the fd exactly once.
- Stall constraint (critic): `tlsFreeSession` pushes the alert **without waiting**: new
  `SocketStream.rearmWithoutWaiting` (`waits_for_readiness = false`: each fill/drain does one zero-timeout poll and
  fails `timed_out` instead of waiting; no kill flag read). The 250 ms `close_notify_budget_ms` is deleted. Trade-off:
  a close right after a bulk send whose kernel send buffer is still full gives the alert up (the peer then sees a
  truncated close, as it always did before); a waited close_notify for an explicit close would need an offloaded
  close (and a "close_notify sent" bit so the sweep does not send a second one) — not done.
- Red (base 9e68e463, `tmp/analysis/tls-secrets/red-item1-close-notify.log`), all four RED in Debug and ReleaseFast:
  - abi "an explicitly closed TLS connection sends its close_notify to the peer before its fd closes" and the
    teardown-sweep twin: peer observed `truncated` (expected `close_notify`).
  - abi stress "closing TLS connections while another thread reuses each freed fd number at once …" (120 closes,
    a racer thread opening socketpairs): **648 (Debug) / 456 (ReleaseFast) stray bytes** written into the racer's
    new sockets — the cross-connection write, reproduced.
  - socket_io "tlsFreeSession never waits on the peer …" (full send buffer): waited 250 ms.
- Green: 6/6 both modes (+ socket_io "closeSocketWithTlsState sends the session's close_notify over the still-open
  fd, then closes the fd" — the gate-OFF order, covered through the shared function).

### 2. session custody across the re-attach window (03abfc19)

- PCB `socket_pending_tls_session` (HIGH-1 `socket_pending_fd` pattern) + `ProcessContext.socketPendingTlsSessionSlot`.
  Both trampolines park the established session there as their final act before re-attach; continuations take it
  (`takeEstablishedSession`, clears the slot) as they bind it; `socketSweepDestructor` frees whatever is parked,
  BEFORE the ledger drain (close_notify over the still-open fd). Requests no longer carry the session.
- `socket_io.tlsSessionLiveCount()` (counter in `TlsSession.create`/`deinit`): the session-leak oracle.
- Red cells (abi, one production core + a "window holder" process that yields until the victim is `.blocking` in its
  handshake offload, then holds the core until the pool thread pushes the victim onto the core's re-attach stack, then
  `zap_proc_kill`s it; cells assert the victim's continuation never ran): Tls.handshake, Tls.connect, Tls.upgrade —
  at base: session count +1 and peer `truncated`. Green after, both modes
  (`tmp/analysis/tls-secrets/red-item2-and-s1-killed-handshake.log`, `green-item2*.log`).

### S1. Tls.upgrade_server config custody (405dfcd7)

- `zap_socket_tls_server_upgrade` makes the plaintext socket PENDING (`attachServerPending`: the config's only
  reference + absolute deadline) BEFORE the offload, runs the shared `runPendingServerHandshake` (also used by
  `zap_socket_tls_server_handshake`), and consumes with a generation bump via the new
  `SocketDomain.completeServerUpgrade` (shares `bindSessionAsSuccessorLocked` with `upgradeToTls`; the retired
  retire-edge slot now keeps no TLS state). After a failed handshake the socket stays pending for the caller's close
  (`Tls.upgrade_server` closes it — unchanged surface). Gate-OFF unchanged (inline, no kill); docs fixed
  (socket_io holder rule + release doc + handshake doc, abi request doc, runtime.zig `tls_server_upgrade`).
- Red at 03abfc19 (`red-s1-upgrade-server-config.log`): "Tls.upgrade_server killed DURING its handshake (silent
  client)" and "killed after it": live configs +1. Green both modes; 3 new socket_table cells.

### 3. private key by reference (4e278dd2 + fork ddc702b960)

- `tlsServerHandshake`: `.private_key = &config.private_key`. Docs say the options value holds no copy and that
  `std.crypto`'s signing routines may still leave key-derived values in their own frames.
- Red (fork c412090437): socket_io structural cell "the server handshake hands tls.Server.init the config's private
  key by reference …" failed (`red-item3-structural.log`).
- Measurement (one-off cell, NOT committed; `measure-*.log`): burn 960 KiB of stack, run a server handshake on the
  thread, scan 900 KiB below sp for the P-256 secret scalar. **Before: 3 copies (Debug and ReleaseFast; Debug one at
  sp-3343 = the Options value). After: 0 (Debug), 1 (ReleaseFast, at sp-547055 — std.crypto ECDSA signer internals).**
  See new defect 1.

### S2 / S3 / C1–C4 (f2ce1dd8)

- S2 docs (`lib/socket/server_options.zap`, `lib/socket/server.zap` module + `accept_next`, `lib/tls.zap` module +
  `Tls.accept`): the acceptor never waits on a client's handshake, but each in-flight handshake holds a thread of the
  shared blocking pool (64, `ZAP_BLOCKING_MAX_THREADS`) that also runs every accept/recv/send.
- **S2 red-test sketch (for its own item, not built):** kernel cell, `runtimeInitProductionForTest(.{ .scheduler_count
  = 2, .blocking_pool_options = .{ .max_thread_count = 4 }, .core_options = .{ .stack_usable_size =
  production_fiber_stack_size } })`; a TLS listener + acceptor process transport-accepting (5 s handshake deadline)
  and moving each pending socket to its own handler that calls `zap_socket_tls_server_handshake`; 4 plain client
  threads connect and stay silent (each handshake parks one of the 4 pool threads); then a 5th well-behaved client
  connects and handshakes + echoes. Assert the 5th completes within ~500 ms — RED today (it waits ~5 s for a silent
  handshake to time out; the acceptor's own accept offload waits too). Zest twin: tls_server_test with
  `ZAP_BLOCKING_MAX_THREADS=4`, 4 `silent_client_entry` + one `insecure_echo` under a latency bound. Note: idle
  established handlers blocked in `Socket.recv` hold pool threads the same way (P1 hit it: a 65th connection's
  handshake timed out behind 64 idle handlers). Fix shape: a dedicated handshake pool (as DNS got) or readiness-based
  (netpoller) socket I/O.
- S3: tls_server_test "a drain whose grace is shorter than the handshake deadline kills a connection process
  mid-handshake …" (30 s deadline, 200 ms grace, silent client): configs and `Socket.live_count` return to baseline,
  the client reads EOF at once. New coverage: green at the tip (not run on the base).
- C1 abi transport_accept doc (non-owned listener → `:unknown` gate-ON, gate-OFF panics); C2 gate-OFF `Tls.listen`
  attach-failure close via `gateOffCloseResolved`; C3 zero/negative `handshake_timeout_ms` (and accept timeout)
  documented as no deadline; C4 `docs/server-design.md` names `Tls.transport_accept` + `Tls.handshake`.

### P1. idle established TLS connection RSS (measurement only)

`tmp/analysis/tls-secrets/p1/` (a `build.zap` project + `measure_idle_rss.py`): a ReleaseFast TLS `Socket.Server`
binary; 40 TLS 1.3 connections from a Python client (no client handshake in the measured process), held idle; RSS via
`ps` before/after (40, not 100: more idle handlers than the 64-thread pool stalls the next handshake — S2).

| build | RSS before | RSS after 40 idle | per connection |
|---|---|---|---|
| 3c88dd08 (acceptor handshakes) | 17328 / 17360 KiB | 45168 / 45152 KiB | **696.0 / 694.8 KiB** |
| tip f2ce1dd8 (connection handshakes) | 17376 / 17328 KiB | 67664 / 67648 KiB | **1257.2 / 1258.0 KiB** |

(One further tip run, `p1-tip-2.log`, is discarded: its RSS after fell BELOW the baseline — pages compressed under
memory pressure from the other lanes — so it measures nothing.) +~562 KiB per idle connection ≈ the `tls.Server.init` frame now left resident on every connection's fiber stack
(critic estimate ~0.5 MiB confirmed). Fix shape (not done): decommit the fiber stack below SP after a deep blocking
offload (also drops the residue of new defect 1), or run the handshake in a short-lived process.

## Verification at f2ce1dd8 (zap built against the fork worktree lib)

- Kernel unfiltered (`zig build --zig-lib-dir <fork>/lib test-kernel`): **Debug 508 pass / 1 skip, ReleaseFast 505
  pass / 4 skip (509 each)**; base was 495 each (+14 cells: 5 item 1, 3 item 2, 2 S1, 3 socket_table, 1 item 3).
- Zest Debug: tls_server 8/0 (51), tls_identity 7/0 (31), tls_test 29/0 (65) gate-ON and gate-OFF, socket_handoff 3/0,
  socket_server 9/0 (73), socket_server_protocol 2/0 (32), socket 12/0 (23; gate-ON only — it uses Process ops),
  socket_datagram 10/0, process_fault 8/0 (23), socket_use 3/0 (26, manifest), socket_stream_protocol 3/0 (11,
  manifest). ReleaseFast: tls_server 8/0, tls_identity 7/0, tls_test 29/0 on and off, socket_handoff 3/0,
  socket_server 9/0. Logs `tmp/analysis/tls-secrets/suites/`, `green-zest-verify-results.txt`.
- Parallel load (`tmp/lane-logs` driver, Debug, 10 workers × 3 iterations, each running tls_identity, tls_server,
  tls_test on, tls_test off): **120 runs, 0 not clean — 30 each** (`green-parallel-load-debug-results.txt`).
- Fiber stack probing gate (fork lib via `ZIG_LIB_DIR`): **30/30**.
- `script_fixtures/run_relocation_domain_proof.sh -Doptimize=Debug`: 41 PASS, "RESULT: all relocation-domain
  contracts PASS".
- Not run: socket_stream_test (pre-existing malformed-ZIR compile failure, spine), tls_live_test (network).

## New defects found (not fixed)

1. **std.crypto signing internals leave key material on the fiber stack.** After the fix, ReleaseFast still leaves one
   copy of the P-256 secret scalar ~534 KiB below sp (ECDSA `Signer.secret_key` / `deterministicScalar`'s `m` buffer),
   and the nonce `k` and scalar forms of the key are not byte-scannable but equally sensitive. Pooled fiber stacks are
   not zeroed. Fix shape: decommit/zero the fiber stack below SP after a deep crypto offload (one runtime mechanism,
   also P1), or scrub in `std.crypto.ecdsa`/`ed25519` signers (fork).
2. **A failed TLS send leaves already-sent ciphertext in the adapter buffer** (read, not tested): `writerDrain`/
   `writerFlush` return `WriteFailed` after a partial `sendAll` without consuming, so a later send or the close_notify
   re-sends bytes the peer already has, corrupting the record stream (the peer fails with a bad record). Not a
   confidentiality issue (identical ciphertext). Owner: socket bridge.
3. BoGo shim stale at the fork tip (see FORK DEPENDENCY).
4. Script mode cannot call a dotted stdlib struct (`Socket.Server.start_link` → "struct 'Socket' has no member named
   'Server.start__link'") and infers `alpn: []` as `List(i64)`; P1 used a `build.zap` project instead (front end).

## Next step

Orchestrator: land fork `ddc702b960` (branch `lane-b-tls-secrets`), rebuild zap against it, then ff-land
`65379568..f2ce1dd8`. Open follow-ups: new defects 1–2, the S2 pool-isolation item (red sketch above), P1 trim.

## Cleanup

Deleted tmp/lane-cache, tmp/lane-gcache, tmp/lane-home, tmp/lane-install, tmp/p1-base(-install), tmp/lane-logs, the
fork worktree (branch kept) and its tmp-lane caches, ~/projects/zig-worktrees (empty), and the P1 project's
build cache (.zap-cache, zap-out). No daemon or background
process left. Kept: this handoff and `tmp/analysis/tls-secrets/`.
