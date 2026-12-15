# Lane B handoff: tls-handshake-deadline (+ payload-retention critic nits)

Program: the TLS `Socket.Server` handshake bounded by the 50 ms accept poll (lane-b payload-retention
"New defects" 1; payload-retention critic item 5, HIGH: availability + cheap DoS); the ledger flake
P0-07-REPRO-TLS-SERVER-N-CLIENTS-LOAD-FLAKE ("3 of 4 clients"). Branch `lane-b-tls-handshake-deadline`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-aa9fc0b511f1d3af7`.

Base: `security/remediation-wave-4-p0-07-pattern-identity` at **3c88dd08**; the branch is a fast-forward of it.
No spine file, `build.zig`, `CLAUDE.md` or ledger touched. **No SPINE REQUEST** (see "Compiler findings" for two
spine-side defects found, neither blocking).

## Commits (in order)

| SHA | What |
|---|---|
| `eeded849` | chore(concurrency): payload-retention critic nits (the coordinator's separate commit) |
| `9e68e463` | fix(tls): a TLS Socket.Server handshake runs in the connection's own process under handshake_timeout_ms, never under the accept poll |

## 1. Critic nits (eeded849)

From `tmp/scratch/tv/critic-payload-retention.txt` "Non-blocking findings":
1. `reclaimUndeliveredEnvelope` (scheduler.zig, the teardown free of a copied payload) asserts
   `payload_origin_page == null`, as `freeReceivedEnvelope` (abi.zig) does. No producer sets an origin page.
2. abi.zig module doc and `LedgerBlock` doc: deinit tears stragglers down first (each frees its own blocks), then
   sweeps only what no consuming event reached.
3. Scheduler module doc teardown list: step labels as in `teardownProcess`, including 4f and 5b, and why 5b runs after
   4e/4f/5a.
4. `classifiedFault` doc lists `regionShapeFault`.
5. `process_fault_test` region-shape cell asserts `RuntimeInfo.region_move_adopt_count()` unchanged.

Not done: critic item 6 (the "bindings pack densely" cell asserts a malloc layout property) — no change was asked.

Evidence: kernel `teardown: ` filter 15/15 Debug + 15/15 ReleaseFast; process_fault_test 8 tests / 23 assertions
(was 22), 0 failures, Debug and ReleaseFast.

## 2. The TLS handshake deadline (9e68e463)

### Design (as decided in the escalation: option R + option W)

- **Two steps** (Erlang `ssl:transport_accept`/`ssl:handshake`, Ranch's TLS transport):
  - `Tls.transport_accept(listener, timeout_ms, handshake_timeout_ms)` accepts the TCP connection and returns it
    PENDING: new `SocketKind.tls_server_pending`; `tls_state` = ONE retained reference to the listener's config; new
    slot field `handshake_deadline_ms` = absolute monotonic deadline fixed at the accept (carried by `beginHandoff`,
    in place and at the retire edge, so a move never resets it).
  - `Tls.handshake(socket)` completes it in whichever process owns it, under that deadline
    (`completeServerHandshake`: config reference swapped for the session in place, no gen bump — a pending socket
    can do no I/O); on failure the socket is closed (reference released).
  - `Tls.accept/2` = the two steps back to back (same public API); `zap_socket_tls_accept` and
    `SocketRuntime.tls_accept` are deleted (no second path).
- **(R) shared config**: `TlsServerConfig.reference_count` (atomic, created at 1);
  `tlsServerConfigRetain` (`.monotonic`) / `tlsServerConfigRelease` (`.acq_rel`; the last release runs the
  now-private `deinit`, which scrubs the key). `tlsFreeServerConfig` is renamed to `tlsServerConfigRelease` at every
  call site. Live counter `tlsServerConfigLiveCount` → `zap_socket_tls_server_config_live_count` →
  `Tls.server_config_live_count()` (the private-key leak oracle, used as the counter evidence).
  - Both close funnels release for `.tls_listener` and `.tls_server_pending`: abi `closeResolvedSocket` (exhaustive
    switch, `.plain => unreachable`) and gate-OFF `SocketRuntime.close` through the new `gateOffCloseResolved`.
  - **TLS state binds once, onto a plaintext socket** (socket_table module doc): `attachTls`,
    `attachServerConfig`, `attachServerPending`, `upgradeToTls` refuse a non-`.plain` slot. Bridge level (both gates):
    `tlsHandshakeBind`/`tlsHandshakeGateOff` (Tls.connect*), `tls_upgrade`, `tls_server_upgrade` refuse a non-plain
    socket with `invalid_argument` (`:einval`) before any byte; `tls_server_handshake` refuses a non-pending socket.
  - `recv`/`send` (gate-ON exports and gate-OFF twins) refuse a pending socket with new
    `Reason.tls_handshake_pending = 18` → `:tls_handshake_pending` (pinned ABI test + `Socket.Error.reason_from_code`).
  - `tlsServerHandshake` takes an ABSOLUTE deadline (`deadline_ms`); `SocketStream.rearmUntil`; new
    `socket_io.absoluteDeadline` (extracted from `SocketStream.init`/`rearm`). An already-passed deadline fails the
    first read at once.
- **(W) for the two-argument form**: the TLS acceptor only transport-accepts; `hand_off` spawn_links the
  `Socket.Server`-owned `tls_connection_main/0`, sends it the handler, then send_moves the pending socket;
  `serve_tls_connection(handler)` runs `Tls.handshake`, send_moves the established socket to ITSELF and calls the
  handler, whose `receive Socket` adopts it — contract unchanged. A failed/timed-out handshake returns `:normal`; the
  acceptor reaps it like any handler. `Socket.ServerOptions.handshake_timeout_ms` (default 5000, documented; `0` =
  none).
  - The self-handoff was verified FIRST (socket_handoff_test, two new cells): a socket moved to the calling process
    is adopted by an ordinary `receive Socket` and echoes; one moved to itself and never received is closed by the
    process's teardown (mailbox-drain flight reclaim). Both green on the base runtime → sound.
  - The handler is called through a function-typed PARAMETER (`serve_tls_connection(connection_handler :: fn() ->
    Nil)`), the `Task.serve` shape: calling the receive-bound local directly does not compile (see Compiler
    findings).

### DEVIATION for the orchestrator to confirm: the `use Socket.Server` form

The decision said "the generated `use Socket.Server` entry (zap_socket_entry/0) does the handshake directly". I did
**not** do that: the use form goes through the same TLS connection entry as the two-argument form, and
`zap_socket_entry/0` is unchanged (it adopts an already-established socket; docs updated). Reason: the generated
starters are thin over `start_link/2`, so the acceptor receives the same `fn() -> Nil` for both forms and cannot tell a
generated entry from a user handler. Making the generated entry handshake directly needs the instance to know the
entry's contract — a second public starter pair or a contract flag in `Socket.Server.Handshake` — only to save one
in-process self-move per TLS connection (microseconds against a millisecond handshake). One establishment path seemed
the better trade. If you want the direct path, the change is: generated starters call a new documented primitive (or
pass a contract bit), the acceptor skips `tls_connection_main` for it, and `zap_socket_entry` calls `Tls.handshake`
after its `receive Socket`. New use-form TLS coverage: socket_use_test "start_link(options) with a Tls transport".

### Red / green evidence

Commands (canonical flags; caches under `<wt>/tmp/lane-cache`, `<wt>/tmp/lane-gcache`):
- kernel: `~/projects/zig/zig-out/bin/zig build test-kernel [-Dtest-filter='<f>'] --summary all`
- Zest: `HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib
  ZAP_LIB_DIR=<wt>/lib <wt>/tmp/lane-install/bin/zap test -Doptimize=<m> -Druntime-concurrency=<on|off> <suite>`
- socket_table standalone: `zig test src/runtime/concurrency/socket_table.zig`
- gate: `ZAP_GATE_ZIG_EXE=... ZAP_GATE_REPO_ROOT=<wt> zig test tools/fiber_stack_probing_gate_test.zig`

| Cell | Before | After |
|---|---|---|
| tls_server_test "a client that holds its ClientHello back past the 50 ms accept poll still completes the handshake and echoes (default options)" (client connects plain, waits 300 ms, `Tls.upgrade_anchor`) | RED (base runtime, Debug): echo verdict 0 | GREEN |
| tls_server_test "a client that never speaks is dropped at handshake_timeout_ms and never holds the acceptor" (`accept_poll_ms: 3000, handshake_timeout_ms: 500`) | RED: client behind the silent one took 3025 ms (bound < 1500); silent one dropped at 3001 ms (bound 400..2000) | GREEN |
| tls_server_test "draining while a connection's handshake is in flight keeps the shared configuration alive for it…" (client delays 1500 ms; drain closes the listener mid-handshake; live configs stay +1 until the handshake ends, echo succeeds, then baseline) | compile-red (`Tls.server_config_live_count` did not exist); the scenario cannot pass on the base (50 ms handshake) | GREEN |
| abi.zig "a TLS listener closed while a connection it accepted is mid-handshake on a blocking-pool thread keeps the shared configuration alive…" (acceptor closes the listener after the handler signals its handshake is starting; the client thread holds the ClientHello until 100 ms after the close) | mutation (no retain at transport accept): SIGSEGV, Debug and ReleaseFast (freed config is unmapped) | GREEN both modes |
| abi.zig "a pending TLS server connection whose owner dies without completing it is closed by the owner's teardown, releasing the configuration's last reference" | new | GREEN both modes |
| tls_test (gate-ON AND gate-OFF): recv/send on a pending socket refused with `:tls_handshake_pending`, client receives nothing; silent client → `Tls.handshake` `:etimedout` + client sees close; `Tls.upgrade_server`/`Tls.upgrade` on pending → `:einval` + closed; `Tls.handshake` on plain → `:einval`; listener closed first keeps the config until the pending closes; `18 -> :tls_handshake_pending` | compile-red (new API) | GREEN (29 tests, 65 assertions, both gates) |
| socket_table: 7 new cells (pending attach/complete, plain-only binding for all four attaches, handoff carry in place + retire edge, recycled slot) | compile-red | GREEN (33/33) |
| socket_io: refcount single-thread, 8 racing releases, absolute-deadline handshake, `absoluteDeadline`, pinned Reason 18 | compile-red | GREEN (86 + 1 pre-existing skip, both modes) |
| socket_handoff_test self-handoff (2 cells) | GREEN on the base runtime (the verification) | GREEN |
| socket_use_test TLS use-form cell | new | GREEN (manifest mode) |

Full verification at `9e68e463`:
- Kernel suite unfiltered: **985/990 passed (5 skipped), 0 failed** — Debug 494 pass / 1 skip, ReleaseFast 491 pass /
  4 skip (495 each; baseline 959/964 with 482 each — the 13 new cells).
- **Parallel load** (`tmp/analysis/tls-handshake-deadline/run_parallel_load.sh Debug 10 3`): 10 workers, each
  alternating tls_identity_test and tls_server_test 3 times — **30/30 tls_identity_test and 30/30 tls_server_test
  clean** (7 tests, 0 failures each) with 10 test binaries running concurrently. (Base: 77/100 tls_identity runs
  failed under this load — payload-retention handoff.)
- Zest Debug: tls_server 7/0 (41), tls_identity 7/0 (31), tls_test 29/0 (65) gate-ON and gate-OFF, socket_server 9/0
  (73), socket_server_protocol 2/0 (32), socket 12/0 (23), socket_handoff 3/0 (6), socket_datagram 10/0 (21),
  socket_use 3/0 (26, manifest), socket_stream_protocol 3/0 (11, manifest), process_fault 8/0 (23).
- Zest ReleaseFast (fresh compiles): tls_server 7/0, tls_identity 7/0, tls_test 29/0, socket_server 9/0,
  socket_handoff 3/0.
- `script_fixtures/run_relocation_domain_proof.sh -Doptimize=Debug`: 41 PASS, "RESULT: all relocation-domain
  contracts PASS".
- Fiber stack probing gate: 30/30 (see below for the list change).
- Logs: `tmp/analysis/tls-handshake-deadline/` (red, mutation, kernel, suites/, parallel-load results, proof).

### Files outside my listed ownership

- `tools/fiber_stack_probing_gate_test.zig`: its "reclassified kernel entry points" cell named
  `_zap_socket_tls_accept`, which no longer exists (the cell failed `found`). It now names
  `_zap_socket_tls_server_handshake`, which holds that handshake offload and has the cell's stated shape (one
  positive-offset `str xzr`, no SP+0 access, 0x120-byte immediate frame, two fiber-switch installs — checked in the
  ReleaseFast `-fstack-check` object). `_zap_socket_tls_transport_accept` has no installs, so it does not belong
  there. Gate 30/30 after.
- Not updated (design docs, not my files): `docs/server-design.md:742` still says the Socket.Server TLS bind/accept
  pair is `Tls.listen`/`Tls.accept`.

## New defects found (not fixed)

1. **close_notify is written to an already-closed fd (pre-existing).** abi `closeResolvedSocket` and the gate-OFF
   twin call `closeFd` BEFORE `tlsFreeSession`, whose best-effort `close_notify` flush writes to `session.stream.handle`
   — the fd just closed. So the alert never reaches the peer (EBADF), and on the multi-threaded runtime another
   thread can reuse that fd number in between, so the alert record is written into an unrelated connection. The
   `tlsFreeSession` doc says the fd is closed after it. Fix shape: drop the session (close_notify) before `closeFd`,
   with care that the 250 ms best-effort write does not stall a core/teardown thread. Owner: socket bridge.
2. **A session established on a blocking-pool thread is orphaned if its process is killed in the re-attach window
   (pre-existing, every TLS offload).** A kill during the offload is deferred; after the handshake succeeds,
   `runNext` tears the re-attached process down before its continuation runs, so the session the pool thread stored in
   the request (on the fiber stack) is never bound or freed — a ~66 KiB leak with unscrubbed traffic secrets. Applies
   to `tlsHandshakeBind` (Tls.connect*), `zap_socket_tls_upgrade`, `zap_socket_tls_server_upgrade`, and the new
   `zap_socket_tls_server_handshake` (formerly `zap_socket_tls_accept`). The pending socket's config reference is NOT
   affected (the socket stays in the ledger; the sweep releases it). Fix shape: the HIGH-1 pattern — record the
   established session in a teardown-visible PCB slot before re-attach, freed by the socket sweep.
3. **The handshake's `tls.Server.Options` keeps an unscrubbed copy of the private key on the fiber stack
   (pre-existing).** `tlsServerHandshake` passes `.private_key = config.private_key` by value; the fork's
   `Server.init` scrubs its own signing copy, but the Options value on the caller's stack is never scrubbed (pooled
   fiber stacks are reused). Fix shape: pass the key by pointer through a fork API change, or a scrubbed named options
   value (does not cover compiler temporaries).
4. **socket_stream_test does not compile at the campaign tip (pre-existing, spine).** `malformed ZIR: an operand
   references instruction %10 (extended tuple_decl), which is not in scope` in `Enumerable_i64VTable` (the `for` over
   `Socket.chunks`). Reproduced with the base commit's `lib/` (3c88dd08), so not this lane. Log:
   `tmp/analysis/tls-handshake-deadline/preexisting-socket_stream_test-malformed-zir*.log`.

### Compiler findings (spine, not blocking)

- Calling a `fn() -> Nil` LOCAL bound from `receive fn() -> Nil` fails: `type 'fn () void' does not support field
  access` (lowered as a `Callable` dispatch). Calling it through a function-typed parameter works (function_send_test,
  `Task.serve`), which is what `serve_tls_connection` does.
- A `case` whose every arm yields the bare `nil` literal fails with "value with comptime-only type '@TypeOf(null)'
  depends on runtime control flow" (the known lowering limit `set_option_flag`'s doc mentions); the new test clients
  return a typed `i64` from the `case` instead.

## Next step

Orchestrator: confirm or reverse the use-form deviation above, then land `eeded849` and `9e68e463` (ff-only from
3c88dd08). Open follow-ups: defects 1-3 (TLS bridge lifetimes and key residue), 4 (spine), and the removed item 3 (ARC
per-spawn page, queued separately per the escalation decisions).

## Cleanup

Deleted tmp/lane-cache, tmp/lane-gcache, tmp/lane-home, tmp/lane-install, tmp/lane-logs and tmp/scratch (manifest
trees, gate object, parallel-load run dirs). No daemon (manifest runs used `ZAP_NO_MANIFEST_DAEMON=1`) or background
process remains. Kept: this handoff and `tmp/analysis/tls-handshake-deadline/`.
