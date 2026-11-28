@doc = """
  Options for a `Socket.Server` instance — everything
  `Socket.Server.start_link` needs to own its listener(s) and acceptor
  pool. Only `address` is required; every other field has the sensible
  default shown.

  - `address` — the endpoint to bind (`Socket.Address.loopback(8080)`,
    `Socket.Address.ip4(0, 0, 0, 0, 443)`, …). A port of `0` binds an
    ephemeral port; read the OS-assigned port back with
    `Socket.Server.port`.
  - `transport` — `Socket.Server.Transport.Tcp` (default) or
    `Socket.Server.Transport.Tls(config)` for a TLS 1.3 listener: the
    acceptor accepts each TCP connection and hands it on, and the
    connection's own process completes the server handshake (bounded by
    `handshake_timeout_ms`) before the handler sees the connection.
  - `pool_size` — how many acceptor processes the instance runs
    (default `1`; non-positive is treated as `1`). A pool larger than
    one binds every acceptor's OWN listener to the SAME port via
    `SO_REUSEPORT` (Linux hash-balances connections across the pool;
    Darwin accepts the multi-bind but does not guarantee balance —
    assert TOTALS, never distribution). TLS transports support a single
    acceptor only.
  - `backlog` — the kernel `listen` backlog per listener (default
    `128`, capped by `somaxconn`).
  - `accept_poll_ms` — the bounded-`accept` deadline each acceptor
    loops on (default `50`). It is NOT a connection timeout: it is how
    often an acceptor WAKES from a quiet `accept` to reap dead handlers
    and observe a `Drain`/`Stop` order, so it bounds how promptly the
    instance drains. Small values (25–100 ms) trade a little idle
    wakeup for prompt shutdown.
  - `max_connections` — the POOL-WIDE admission cap (default `0` =
    unbounded). At the cap every acceptor STOPS ACCEPTING, resuming
    only when a handler exit frees a slot — the Ranch-style
    load-shedding, so a burst is absorbed by the kernel backlog rather
    than accepted-then-reset. The cap is served by the one instance
    process, so it is an exact shared budget across the whole
    acceptor pool (an acceptor that has already accepted a connection
    in the same poll turn a sibling fills the last slot can transiently
    overshoot by at most `pool_size - 1`).
  - `shutdown_timeout_ms` — the drain grace (default `5000`):
    `Socket.Server.drain` gives in-flight handlers this long to finish
    before force-closing the stragglers (`Socket.Server.stop` uses a
    zero grace instead).
  - `handshake_timeout_ms` — the TLS server handshake deadline for a `Tls`
    transport (default `5000`, Ranch's value; ignored by `Tcp`). Each
    connection must finish its TLS handshake within this many milliseconds
    of being ACCEPTED, or it is closed before any handler code runs. The
    deadline is fixed at the accept and travels with the connection
    (`Tls.transport_accept`), and the handshake runs in the connection's
    own process, so the acceptor never waits on a client's handshake: a
    slow, distant, or silent client holds its own connection process, for
    at most this long, and its handshake is never cut short by
    `accept_poll_ms`. `0` (or any negative value) means no deadline: a
    client that never speaks then holds its connection process until it
    disconnects.
    The handshake itself occupies one thread of the runtime's shared
    blocking pool (64 threads by default, `ZAP_BLOCKING_MAX_THREADS`) for
    as long as it runs, and that pool also runs every socket accept,
    `recv` and `send`: while more handshakes are in flight than the pool
    has threads — many slow or silent clients at once — the acceptor's
    next accept, and all other socket I/O in the program, wait behind
    them until handshakes finish or reach their deadlines.

  It lives in its own file per one-struct-per-file, and the file
  graph stays acyclic by rule: `Socket.Server` (a `use Server` struct
  whose `init/1` config is this type) references this file, so this
  file must never reference `Socket.Server` back — a `use Server`
  host's config type must not live in, or depend on, a file that
  references the host (the `Socket.RecvDecoder` neutral-home
  pattern).

  ## Examples

      %Socket.ServerOptions{address: Socket.Address.loopback(8080)}
      %Socket.ServerOptions{address: Socket.Address.loopback(0), pool_size: 3}
  """

@available_on(:network)

pub struct Socket.ServerOptions {
  address :: Socket.Address
  transport :: Socket.Server.Transport = Socket.Server.Transport.Tcp
  pool_size :: i64 = 1
  backlog :: i64 = 128
  accept_poll_ms :: i64 = 50
  max_connections :: i64 = 0
  shutdown_timeout_ms :: i64 = 5000
  handshake_timeout_ms :: i64 = 5000
}
