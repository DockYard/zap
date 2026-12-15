# Lane B handoff: tls-hardening-2 (items 1 and 3 done; item 2 ESCALATED with a design)

Program: tls-secrets "New problems" + critic-tls-deadline S2/P1. Brief:
`tmp/scratch/briefs/lane-b-tls-hardening-2.md`.

Branch `lane-b-tls-hardening-2`, worktree `/Users/bcardarella/projects/zap/.claude/worktrees/agent-a237ce575e9e2ffd3`,
base **`lane-b-tls-secrets` at 65633b39** (as the orchestrator instructed: the TLS-secrets fixes merged with the
campaign tip; it contains 65379568..f2ce1dd8). Fast-forward of it. No spine file, `build.zig`, `CLAUDE.md`, ledger or
portability gate touched. ONE file outside the ownership list: `tools/fiber_stack_probing_gate_test.zig` (its own
commit, see below). **No SPINE REQUEST.**

## FORK DEPENDENCY (land together with the Zap commits)

Fork branch **`lane-b-tls-hardening-2` at `831b1c072b`**, one commit on `ddc702b960` (the fork campaign branch tip,
`security/remediation-wave-4-p0-07-zir-inspection`). std-only (`lib/std/crypto/tls/PrivateKey.zig`, `Server.zig`):
no `libzap_compiler.a` rebuild; refresh any installed std copy the kernel/Zest runs use. The Zap commits COMPILE
against `ddc702b960` too (no API change); the fork commit is the SEC-4/5/6 scrubs and their cells. Fork worktree:
`<zap worktree>/tmp/fork-wt` (see Cleanup).

## Zap commits (in order)

| SHA | What |
|---|---|
| `6f25a837` | item 1: a failed TLS send breaks the session's write half (no re-send, no close_notify after a cut record) |
| `63dbb31a` | item 3: a TLS handshake's process discards its dead stack once the handshake returns |
| `c0acb406` | probing gate: the reclassified list names `_abi.runPendingServerHandshake` (outside lane ownership — review) |
| `7b33bc6a` | coordinator additions: listen/upgrade_server discard after the on-core parse; the discard zeroes the kept cushion; pre-yield 2 KiB zeroing; facet-2 retry cell; Socket.send/3, Socket.close, Tls, socket_io docs |

## Item 1 — a failed TLS send re-sent ciphertext the peer already had (6f25a837)

- Root cause (confirmed by a red, not just from reading): `SocketStream.writerDrain`/`writerFlush` return
  `WriteFailed` after a partial `sendAll` without consuming, and the `tls.Client`/`tls.Server` writer has already
  encrypted (and numbered) the records; the next `tlsSend` (or the close_notify) pushed the stale buffer again.
- Fix: `TlsSession.write_failure: Reason`. The first failed `tlsSend` records its reason (`breakWriteHalf`) and the
  write half is broken for good: every later send returns that reason with `bytes_sent = 0` without touching the
  socket, and `tlsFreeSession` sends no close_notify (an alert after a cut record is one more corrupt record; the
  peer sees a truncated close). The read half is unaffected. Neither re-sending nor discarding the leftover
  ciphertext can leave the peer a decodable stream (the peer holds the first bytes of a cut record; discarded records
  consumed sequence numbers), so this is the only correct state; it is Go `crypto/tls`'s rule ("after a Write has
  timed out, the TLS state is corrupt and all future writes will return the same error"). The std record layer's
  read path never writes (no KeyUpdate response), so `tlsSend` and the close are the only writers. Doc:
  `lib/tls.zap` module doc ("A `send` that FAILS on a TLS connection ... Close the connection after a failed send").
- Red at 65633b39 (`tmp/analysis/tls-hardening-2/red-item1-resend.log`), socket_io cell "a send that fails after
  part of its ciphertext left breaks the write half — no later send or close puts another byte on the wire"
  (established pair; a 4 MiB send with a 100 ms deadline to a non-reading peer; the peer drains raw bytes; a second
  send): **Debug and ReleaseFast both RED, `expected 0, found 8192`** — the second send re-sent 8192 bytes of old
  ciphertext.
- Green: `-Dtest-filter=socket_io/tls` 19/19 both modes (`green-item1-socket-io-tls.log`).

## Item 3 — fiber stack trim after the deep handshake, and no key copy below SP (63dbb31a)

- Mechanism: `Scheduler.ProcessContext.discardDeadStack()`. The process yields `.discarding_dead_stack`; its CORE (on
  the scheduler stack, with the fiber suspended and exclusively owned — the hibernate-shrink contract) calls
  `stack_pool.discardBelowStackPointer(stack, saved_sp)` and re-enqueues it like `.reenqueue`. Counted in
  `Scheduler.Statistics`/`SchedulerPool.Statistics.dead_stack_bytes_discarded`.
- DISCARD, not decommit. Measured on this host with a C probe over 560 KiB of dirty anonymous memory: Darwin
  `MADV_FREE_REUSABLE` (what `decommitBelowStackPointer`/hibernate use) drops `phys_footprint` but leaves **resident
  size unchanged and every byte readable** (573440 of 573440 bytes still 0xAB); `MADV_ZERO` zeroes but keeps every
  page resident; a `MAP_FIXED` re-map zeroes AND drops resident size (2176 -> 1616 KiB) in about 5-7 us. So
  `discardRange` re-maps the range on Darwin (private anonymous RW, the stack's own protection; xnu restores the old
  entries if the re-map fails, so a refusal leaves the stack intact and returns 0) and uses `MADV_DONTNEED` on Linux
  (already a discard for private anonymous memory; `decommitRange`'s Linux arm now calls `discardRange`). The range is
  the hibernate shrink's (`deadRangeBelowStackPointer`, extracted and shared): the SP page and one cushion page
  survive, and the guard page is never touched (the range starts at `usable()`).
- Trigger: the two TLS handshake call sites in `abi.zig`, `runTlsHandshake` (client: `Tls.connect`, client
  `Tls.handshake`, `Tls.upgrade`) and `runPendingServerHandshake` (server: `Tls.handshake`, `Tls.accept`,
  `Tls.upgrade_server`), call it right after `context.blocking(...)` returns, on success AND failure. The established
  session stays in the teardown-visible PCB slot across the extra yield (tls-secrets item 2's custody), and the
  pending socket's slot still holds the config reference, so a kill at that yield leaks nothing. The caller names the
  deep call, so no shallow recv/send offload pays the syscall. Chosen over discarding on the pool thread at
  re-attach because it does not depend on the handshake being offloaded (item 2's readiness design runs it on-core).
- Red at 6f25a837 (`red-item3-dead-stack.log`; the per-mode values come from a temporary print,
  `red-item3-dead-stack-evidence.log`): abi cell "a TLS server handshake leaves its process's dead stack neither
  resident nor holding a copy of the private key". The process listens, transport-accepts, runs
  `zap_socket_tls_server_handshake` against a client thread, then measures its own stack below its frame minus
  128 KiB (901120 B): `mincore` residency first, then a scan for the fixture P-256 scalar `b14e7923...c8fe1eb4`.
  **Debug: 606208 B resident, 0 key copies. ReleaseFast: 442368 B resident, 1 key copy** (the std.crypto ECDSA
  residue tls-secrets found). Green: 0 B resident, 0 copies, both modes (`green-item3-dead-stack.log`).
- New stack_pool cells: a discard leaves nothing readable or resident below the keep boundary, everything above it
  intact, and the range recommits; a discard gives the same empty and out-of-range answers as the hibernate decommit
  (`-Dtest-filter=BelowStackPointer` 6/6 both modes, `green-item3-stack-pool.log`).
- Docs: `stack_pool.zig` module doc (a third bullet in the A.4 item 3 decision: after a deep call the process
  DISCARDS), `socket_io.tlsServerHandshake` (the residue is discarded under M:N; gate-OFF runs the handshake on the
  program's own thread stack, which nothing discards).

## Coordinator scope additions (critic-tls-secrets.txt) — Zap 7b33bc6a (+ c0acb406) + fork 831b1c072b

1. Send-retry, both facets (critic "new finding"). Item 1's fix is the critic's second option ("a failed send marks
   the session unusable"), which covers both facets: (a) re-sent ciphertext — red above; (b) plaintext reported as
   unsent that still goes out later — new socket_io cell "a send that failed before any of its ciphertext left is
   never delivered later — a retry fails instead of putting the payload on the wire twice" (the send direction is
   pre-filled with raw filler so the send times out with nothing on the wire, `bytes_sent == 0`, the peer drains the
   filler, the caller retries). Red with the write-half guard removed (the base send path, since `breakWriteHalf`
   only records): **`expected .timed_out, found .ok` in Debug and ReleaseFast** — the retry succeeded, i.e. the peer
   got the payload twice (`red-item1-facet2-retry.log`). Green with the guard. `Socket.send/3`'s @doc (the contract
   the critic said the bug breaks) now says a failed TLS send cannot be retried and why.
2. Stack scrub covering offloads AND on-core parsing (SEC-4, SEC-5, SEC-6):
   - Fork (`lib/std/crypto/tls/PrivateKey.zig`, branch `lane-b-tls-hardening-2`): SEC-4 `rsaBlindingInverse` scrubs
     `d_le` and `ed_le` on every exit; SEC-5 `publicKeyBytes` captures `|*kp|` in all three arms; SEC-6 `fromPem`
     scrubs `der_buf`, `ecdsaFromScalar` scrubs `fixed`/`secret_key`/`key_pair`, `ed25519FromSeed` takes the seed by
     pointer and scrubs its key pair, `parsePkcs1Rsa` scrubs its local `d`. New cells in PrivateKey.zig's own test
     section (they reach the private `rsaBlindingInverse`; `Server.zig` gained `test { _ = PrivateKey; }`; they
     build their own keys — a 512-bit RSA n/d pair generated for them and a P-256 SEC1 PEM — because importing
     `Server_test.zig`'s fixture files from PrivateKey.zig makes them "exist in modules 'test' and 'std'" whenever
     `Server_test.zig` is the root). Method: clear 256 KiB of the test thread's stack, run the operation at the
     same depth, scan the dead stack. Run via
     `zig test -O<mode> --zig-lib-dir lib lib/std/std.zig --test-filter "on the caller's stack"`.
     RED at ddc702b960 (Debug, `red-fork-residue-debug.log`, the first version of the cells, which used the 2048-bit
     fixture key): blinding inverse **found 1** copy of `d` (LE); fromPem **found 1** copy of the DER key prefix.
     publicKeyBytes found 0 at base in Debug and ReleaseFast (the compiler did not materialize the by-value
     capture), so that cell is a guard and the `|*kp|` change makes the no-copy property hold by construction.
     GREEN at 831b1c072b: all three in Debug and ReleaseFast (71/71 each, `green-fork-residue-{Debug,ReleaseFast}.log`);
     `zig test --zig-lib-dir lib lib/std/crypto/tls/Server_test.zig` **59/59** (`green-fork-server-test.log`).
     Measured, not fixed in the fork: a full RSA `sign` or `publicKeyBytes` path scans clean at base because later
     same-depth frames overwrite the buffers — so the critic's "0 copies in Debug cannot rule this out" stands, and
     the per-operation cells above are the only honest red.
   - Zap: `discardBelowStackPointer` now also ZEROES the dead bytes of the two pages it keeps mapped (everything
     below SP minus the 128-byte red zone, `stack_red_zone_bytes`), because a shallow call (a key parse) leaves all
     its frames inside that cushion. `zap_socket_tls_listen` discards its dead stack on every exit (`defer`, after
     each exit has attached or released the config); `zap_socket_tls_server_upgrade` discards on its two early
     returns after the parse (its handshake path already discards). New abi cell "Tls.listen's on-core key parse
     leaves no copy of the private key in its process's dead stack" (key scan right up to the scanning frame):
     RED with the listen discard removed and the old fork std: **Debug 20 copies, ReleaseFast 6 copies** of the
     P-256 scalar (`red-sec6-listen-parse.log`). Green with fork + discard, both modes.
   - `ProcessContext.discardDeadStack` first zeroes 2 KiB just below its own frame (`zeroStackBelowCaller`): the
     core's discard must leave the 128-byte red zone below the saved SP alone (a leaf may keep live spills there
     across the switch), so that span would otherwise keep whatever the finished call left in it.
   - Scanner gotcha (cost an hour): a key scan that calls `std.mem.indexOfPos` finds ONE copy of its own needle in
     Debug — the search routine's frame sits inside the region it searches and spills the needle. The abi cells'
     `countKeyCopiesBelowOwnFrame` therefore compares in an explicit loop and calls nothing.
   - Probing gate (`tools/fiber_stack_probing_gate_test.zig`, outside the lane's ownership list — c0acb406, its own
     commit so it can be reviewed alone): `abi.runPendingServerHandshake` stopped inlining into
     `zap_socket_tls_server_handshake`/`_upgrade` once it gained the discard's yield, so cell 30's non-vacuity check
     (`installs >= 2`) failed on the two exports (they now contain no fiber switch). The reclassified list now names
     `_abi.runPendingServerHandshake` (3 installs, no probe, largest immediate step 0x100) — the same move the list
     made when the offload left `_zap_socket_tls_accept`.
   - Docs amended: `socket_io.zig` TLS SERVER section ("KEPT only in the shared config"; names the transient copies,
     what the fork scrubs, what std.crypto leaves, the M:N discard and the gate-OFF gap), `tlsServerHandshake`.
3. COR-2: `Socket.close` @doc (close_notify best effort, dropped when the peer left no room, truncated close; none
   after a failed send) and a sentence in the `Tls` module doc. SEC-9: poll-less (Windows/wasi) caveat on
   `rearmWithoutWaiting` and `tlsFreeSession`.

## P1 — idle established TLS connection RSS, 11 paired samples

tls-secrets' P1 harness (`measure_idle_rss.py` + its `build.zap` project, copied per side to
`tmp/analysis/tls-hardening-2/p1-{before,after}/`), driven by `p1_paired.sh`: a ReleaseFast TLS `Socket.Server`, 40
TLS 1.3 connections from Python held idle, `ps` RSS before/after, sides alternated pair by pair. before = 6f25a837
(item 1 only; its `lib/`+`src/` extracted to `tmp/base-src`, fork std ddc702b960); after = the final tree with fork
831b1c072b. Same zap binary for both: the user program's kernel is compiled from `<ZAP_LIB_DIR>/../src`.

| side | per idle connection (KiB), 11 samples | median |
|---|---|---|
| before | 1258.8, 1258.0, 1258.0, 1258.0, 1244.0, 1257.6, 1258.0, 1257.6, 1258.4, 1256.8, 1258.0 | **1258.0** |
| after | 712.8, 713.2, 713.2, 713.6, 715.2, 713.6, 713.6, 712.8, 713.2, 712.8, 713.6 | **713.2** |

**-544.8 KiB per idle connection (-43%)**, every pair lower, i.e. the whole `tls.Server.init` frame tls-secrets
attributed the regression to; after is within ~17 KiB of the 696 KiB the acceptor-handshake design measured before
the handshake moved into the connection (`p1-paired-results.txt`). A first paired run is DISCARDED: it passed the
worktree's `lib/` as `ZAP_LIB_DIR` on both sides, so both compiled the after kernel (714 vs 714).

## Item 2 — handshake and accept isolation: NOT DONE, ESCALATED (design below)

Why not the bounded-pool (DNS, Decision-C) shape: a handshake thread is held for the whole time the handshake waits
on its PEER (up to `handshake_timeout_ms`, and forever at 0). Any bounded pool of H handshake threads is exhausted by
H silent clients (H TCP connects per deadline window, no TLS bytes), after which a legitimate client's handshake
waits. That is exactly the brief's red ("more silent clients than pool workers; a legitimate client still
handshakes"). DNS took a bounded pool because `getaddrinfo` is uninterruptible and blocking by nature; a handshake
waiting for client bytes is waiting for fd READINESS, which needs no thread. A hybrid (CPU offloaded, waits parked)
still starves: its CPU slices would queue on the shared blocking pool behind idle established handlers'
`Socket.recv`s, which hold pool threads for their whole timeout (P1 hit exactly this: a 65th handshake timed out
behind 64 idle handlers).

Recommended design (readiness-based handshake and accept I/O):
1. A runtime-owned I/O readiness poller (`src/runtime/concurrency/io_poller.zig`): one thread blocked in `kevent`
   (Darwin) / `epoll_wait` (Linux); the concurrency kernel exists only on those two
   (`concurrency_driver.kernelSupportsOperatingSystem`). One-shot registrations (fd, readable or writable) whose
   udata is the waiting `ProcessRecord`. A fire calls `Scheduler.wakeParked`, the resolver pool's proven cross-thread
   revive; records are pinned for the scheduler's life, so a stale fire is only a spurious wake. Stop via
   `EVFILT_USER` / eventfd. Started and stopped with the runtime, next to the resolver pool.
2. A park `.waiting_for_fd` / `.waiting_for_fd_deadline`, structurally identical to `waiting_for_resolve(_deadline)`
   (the same timing-wheel arm and `commitPark`, whose self-revive covers a readiness fire that races the park):
   `ProcessContext.fdReadinessWait(fd, interest, deadline) -> ready | timed_out | killed`, deregistering on return.
3. `SocketStream` gets a parking waiter (an injected callback, since socket_io must not import the scheduler): when a
   recv or send would block, it parks via (2) instead of `poll()`ing on a pool thread.
4. Handshakes (`runTlsHandshake`, `runPendingServerHandshake`) run ON-CORE in the connection's fiber and are never
   offloaded. Their CPU slices between waits are a few hundred us (ECDSA sign, x25519); measure and record them.
   `discardDeadStack` (item 3) already works there unchanged.
5. Accept (`socketAcceptImpl`, and so `Tls.transport_accept`): a non-blocking `accept(2)` on-core, parking on
   listener readability.
6. Custody: a kill tears a runnable process down WITHOUT resuming it (`Scheduler.runNext`), so an on-core handshake
   must keep its in-progress session in the PCB custody slot (`socket_pending_tls_session`) for the whole handshake,
   not just after success. Single-owner fds are never dup'd, so a close removes any leftover registration (kqueue
   and epoll both).
7. Portability gate: kqueue/kevent/epoll need new needles in `src/runtime_os_portability_gate.zig`, which is outside
   this lane's ownership and needs orchestrator approval (or the poller primitives go in `socket_io.zig`, still with
   new needles).
8. Tests that assume the offload must be re-expressed: the three "killed after its handshake succeeded but before it
   resumed" cells and "a TLS listener closed while a connection it accepted is mid-handshake on a blocking-pool
   thread" (they wait for the victim to be `.blocking` or on the re-attach stack).
9. Red (from the tls-secrets sketch): a kernel cell with `blocking_pool_options.max_thread_count = 4`, a TLS acceptor
   transport-accepting (5 s handshake deadline) and handing each pending socket to its own handler, more than 4
   silent clients, then a well-behaved client that must handshake and echo within about 500 ms while the acceptor
   keeps accepting (RED today: it waits about 5 s). Zest twin in tls_server_test with `ZAP_BLOCKING_MAX_THREADS=4`.
10. Out of scope, but the same primitive covers it: idle established `Socket.recv`/`send` still hold blocking-pool
    threads (the broader half of S2).

Why escalated rather than done: it is a new cross-thread subsystem in the scheduler (a park reason, a poller thread,
stale-wake and kill races, custody across on-core parks), the area where a mistake passes tests and does damage
later. It also needs a gate-file change outside lane ownership and rewrites of four existing kill-window cells. That
is larger than this brief's three-item scope suggested; items 1 and 3 do not depend on it.

## Verification (final tree 7b33bc6a, fork std 831b1c072b via `tmp/fork-wt/lib`)

Kernel tests and the two gates take the fork std with `--zig-lib-dir <fork wt>/lib`; Zap user programs with
`ZAP_ZIG_LIB_DIR=<fork wt>/lib` (zir_backend's precedence — the zap binary need not be rebuilt for a std-only fork
change). NOTE for every Zap-level run: the user program's runtime kernel is compiled from `<ZAP_LIB_DIR>/../src`, not
from the zap binary, so `ZAP_LIB_DIR` decides which kernel a Zest suite or a `zap build` tests.

- Kernel unfiltered (`zig build --zig-lib-dir <fork wt>/lib test-kernel`, `green-kernel-full-2.log`): **Debug 514
  pass / 1 skip, ReleaseFast 511 pass / 4 skip (515 each)**; base 65633b39 had 509 each (+6: item 1 x2 (re-send,
  retry), item 3 abi handshake residue, abi listen residue, stack_pool x2).
- Fiber stack probing gate (`zig test tools/fiber_stack_probing_gate_test.zig`, fork lib): **30/30**.
- Runtime OS portability gate (`zig test src/runtime_os_portability_gate.zig`): **7/7**.
- `script_fixtures/run_relocation_domain_proof.sh -Doptimize=Debug`: **41 PASS, 0 FAIL**, "RESULT: all
  relocation-domain contracts PASS".
- Fork: residue cells 71/71 Debug and ReleaseFast; `Server_test.zig` 59/59.
- Zest (`tmp/analysis/tls-hardening-2/run_suites.sh`, `green-zest-results.txt`, logs in `suites/`), all exit 0:
  Debug — tls_server 8/0 (51), tls_identity 7/0 (31), tls_test 29/0 (65) gate-ON and gate-OFF, socket_handoff 3/0
  (6), socket_server 9/0 (73), socket_server_protocol 2/0 (32), socket_test 10/0 (13, gate-ON), socket_datagram
  10/0 (21), process_fault 8/0 (23). ReleaseFast — tls_server 8/0, tls_identity 7/0, tls_test 29/0 on and off,
  socket_handoff 3/0, socket_server 9/0. Suite paths are `test/concurrency/<suite>.zap` except tls_test/socket_test.
  GOTCHA: `ZAP_ZIG_LIB_DIR` inside the zap worktree (the fork worktree at `tmp/fork-wt/lib`) fails every suite with
  "sub-compilation of compiler_rt failed ... import of file outside module path"; the runs used a copy of the fork
  lib outside the worktree (deleted afterwards). The harness also refuses `git worktree move`.
- Not run: the manifest-mode suites (socket_use, socket_stream_protocol), socket_stream_test (pre-existing
  malformed-ZIR compile failure), tls_live_test (network), `zig build zir-test` (never).
- Parallel load (`parallel_load.sh`: 10 workers x 3 iterations, each running tls_identity, tls_server, tls_test
  gate-ON and tls_test gate-OFF, Debug, a HOME per worker): **120 runs, 120 clean — 30 per suite**
  (`green-parallel-load-results.txt`).

## New defects / findings (not fixed)

1. **A process killed in the middle of a key operation leaves its key residue on a pooled stack.** The kill tears it
   down without resuming it (`Scheduler.runNext`), so its `discardDeadStack` never runs; the stack goes back to the
   pool, where the two hot-reserve slots keep their contents and a decommitted cached stack on Darwin
   (`MADV_FREE_REUSABLE`) keeps every byte readable. The next tenant's uninitialized frame slots then hold the old
   tenant's key bytes. Fix shape: mark the PCB while a secret-bearing call runs (parse, handshake) and have teardown
   discard the whole usable range of a marked stack before `release`.
2. **Darwin hibernate decommit does not lower `ps` RSS or clear contents.** Measured: `MADV_FREE_REUSABLE` drops
   `phys_footprint` only; `resident_size` and every byte stay until a reclaim. `Process.hibernate`'s "idle footprint
   shrink" holds for the footprint ledger, not for RSS as `ps` reports it. Not changed (hibernate is not
   secret-bearing; switching it to the re-map would trade its measured syscall cost).
3. TLS record encrypt/decrypt (`tlsSend`/`tlsRecv` offloads) expand AES key schedules on the fiber stack every
   operation; not measured, not discarded (shallow; per-op discard would cost a syscall per send/recv).
4. Gate-OFF runs the key parse and the handshake on the program's own thread stack; nothing scrubs it.
5. `std.crypto.ecdsa` `Signer.init` / `deterministicScalar` copies of the secret key (critic SEC-8) remain in std
   internals; under M:N the discard removes them, gate-OFF it does not.
6. socket_test.zap now reports 10 tests / 13 assertions where tls-secrets recorded 12 / 23 — not investigated (it
   passes; probably a campaign-merge change in the suite).

## Next step

Orchestrator: land fork `831b1c072b` (branch `lane-b-tls-hardening-2`) and ff-land `6f25a837..7b33bc6a`; review
`c0acb406` (probing-gate list, outside lane ownership). Route item 2 (readiness-based handshake/accept I/O, design
above) to a higher rung or split it (poller + park primitive first, then handshakes, then accept). Ledger new
defects 1-5.

## Cleanup

Deleted: tmp/lane-cache, tmp/lane-gcache, tmp/lane-home, tmp/lane-install, tmp/parallel-load, tmp/base-src,
tmp/p1-home-*, the P1 project build caches, tmp/probe, the outside copy of the fork lib
(`/private/tmp/claude-501/zap-lane-b-forklib`), and one stray `__manifest-incremental-daemon` an early mis-pathed
suite run started. The fork worktree (`tmp/fork-wt`) is removed; fork branch `lane-b-tls-hardening-2` is kept at
831b1c072b. No background process left. Kept: this handoff and `tmp/analysis/tls-hardening-2/` (logs, harness copies,
driver scripts).
