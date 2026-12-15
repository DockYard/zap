ESCALATE: Both items need decisions on object lifetimes, concurrency and security, plus a manager C-ABI change, none of which the brief anticipated. The handler-side handshake has to share or clone the parsed private-key config across processes and pool threads, and the ARC manager has no way to reach the allocator the brief names.

## Where things stand
- Branch `lane-b-tls-handshake-deadline` is at 3c88dd08 (the campaign tip), with no commits and no file changes.
- Worktree: `/Users/bcardarella/projects/zap/.claude/worktrees/agent-aeb4a916c15c033e7`.
- Nothing was built, no tmp/ artifacts were created and no background processes are running. There is no handoff file, because there is nothing to land.
- No SPINE REQUEST.

## Item 1/2: TLS handshake deadline
**Facts confirmed in code:**
- `Socket.Server.accept_next` (lib/socket/server.zap:648-653) passes `accept_poll_ms` (default 50, lib/socket/server_options.zap:64) to `Tls.accept`.
- The runtime `zap_socket_tls_accept` (abi.zig:4402) runs the accept and then the handshake, each with a fresh `timeout_ms` deadline. So the 50 ms applies to the whole handshake, as the payload-retention handoff found.
- `Socket.accept` on a `.tls_listener` already returns a `.plain` socket; `socketAcceptImpl` (abi.zig:4608) does not check the kind.

**Why this is not a lib-only change:** the handler process needs the server config (cert chain plus private key). There are three ways to get it there:
- **(P) `Tls.upgrade_server(conn, config, handshake_timeout_ms)` in the handler.** This needs only Zap changes, and it is what the payload-retention handoff suggested. But it re-parses the cert and key for every connection, copies the private-key PEM into every connection process's heap (never scrubbed), and leaves the listener's parsed config used only for bind-time validation. I judge it lower quality.
- **(R) One shared, atomically refcounted `TlsServerConfig`** (the rustls `Arc<ServerConfig>` shape). It needs:
  - a new `SocketKind` for a pending server connection that holds a retained config;
  - a transport-accept primitive and a server-handshake primitive, gate-ON in abi.zig and gate-OFF in runtime.zig ~8720;
  - a release of the config in both close funnels for the new kind (abi `closeResolvedSocket` ~3123 and gate-OFF `SocketRuntime.close`);
  - `tls_upgrade` and `tls_server_upgrade` to refuse any socket that is not `.plain`, or they overwrite `tls_state` and leak a reference to the private key, which is then never scrubbed;
  - `zap_socket_recv` and `zap_socket_send` (3889, 4008) to refuse a pending socket; today they branch only on `.tls_session`, so a pending socket would do raw plaintext I/O.

  The risk: drain closes the listener on one core while a handler's handshake reads the same config on a blocking-pool thread. A refcount mistake passes every test as long as the listener stays open, then becomes a use-after-free of the private key.
- **(C) Deep-clone the config per connection.** Each copy keeps a single owner, which fits the socket domain's no-shared-ownership rule. But every `Certificate.buffer` slice and every `alpn_protocols` slice must be rebased into the copy, and a missed rebase also passes tests until a listener closes mid-handshake.

**Handing the socket to the handler:** with the two-argument `start_link/2` form, the handler is user code whose first act is `receive Socket`, so no library code runs in that process before it. The options:
- **(W)** A Socket.Server-owned TLS entry receives the handler function and the plain socket, does the handshake, then `send_move`s the established socket to itself and calls the handler. This keeps the contract, but the self-handoff is unverified.
- **(L)** Lazy handshake on the first recv or send, as Go's crypto/tls does. This needs a failed-handshake socket state and interacts badly with short recv timeouts.
- **(E)** Ranch-style: every two-argument TLS handler calls the handshake explicitly. This changes the contract for those handlers.
- **(A)** Change `start_link/2` to take `fn(Socket) -> Nil`. This changes a public API used at 16 call sites.

The generated `use Socket.Server` entry (`zap_socket_entry/0`) can run the handshake directly if the pending socket carries its own absolute deadline.

**My recommendation:** (R), plus `handshake_timeout_ms` in `Socket.ServerOptions` (default 5000, Ranch's value), with the generated entry doing the handshake. The orchestrator should pick (W), (E) or (A) for the two-argument form.

**Red tests to write first:**
- **(a) Slow client still completes.** Default options. The client connects plain with `Socket.connect`, waits 300 ms (longer than the 50 ms poll), then runs `Tls.upgrade_anchor` and echoes. This is red today. For fixtures, tls_identity_test has a root CA and a good chain; it is unverified whether tls_server_test's self-signed localhost cert works as its own anchor.
- **(b) Silent client neither holds the acceptor nor outlives the deadline.** Use `{accept_poll_ms: 2000, handshake_timeout_ms: 500}`. A raw TCP client connects and sends nothing.
  - A real TLS client must still echo within about 1 s. Today the acceptor is stuck up to 2 s inside `Tls.accept`.
  - The silent client must see the connection closed after about 500 ms, well before the handler's 5 s recv timeout.

## Item 3: one page per spawn for the ARC manager context
- `arcInit` (src/memory/arc/manager.zig:1333) gets the context with `std.heap.page_allocator.create`.
- The manager is compiled with `link_libc = false` (module doc ~63), so `message_and_process_block_allocator` (`std.heap.c_allocator`, abi.zig:156) is out of reach from inside it.
- The manager's C-ABI init options carry only `{size, reserved}`, so the host passes it no allocator. "Allocate it like D1/17d1ec5b" therefore does not fit as briefed.
- The choices are a host allocation hook added to the manager ABI (it touches every manager, the third-party contract and the drift tests), host-provided storage, or carving the context out of the manager's own first slab mapping. That is a memory-manager ABI decision, and it should be its own brief.