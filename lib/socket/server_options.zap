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
    `Socket.Server.Transport.Tls(config)` for a TLS 1.3 listener whose
    accepts complete the server handshake before handoff.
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
}
