@doc = """
  The `Socket.Server` instance's reply — the pool's observable state
  after a `Socket.Server.Command` was applied. EVERY command is answered
  with this one snapshot shape, so the instance protocol has exactly one
  request type and one reply type (no per-command reply unions to
  unwrap, no impossible-variant arms at the call sites).

  - `live` — the number of handlers currently serving a connection
    across the WHOLE instance (the pool-wide live set);
  - `sender_live` — the number of live handlers owned by the REQUESTING
    process (an acceptor's own share — what its drain waits on; `0` for
    any consumer-side request);
  - `draining` — whether a shutdown order has been observed (a `Drain`
    or `Stop` command, or an exit signal reaped from a non-handler);
  - `at_capacity` — whether `live` has reached the `max_connections`
    admission cap; always `false` when the cap is `0`/non-positive
    (unbounded). The cap is POOL-WIDE and served by the one instance
    process, so it is an exact shared budget across every acceptor;
  - `grace_ms` — the drain grace currently in force: the configured
    `shutdown_timeout_ms` (which `Drain` keeps) or `0` (a `Stop`);
  - `port` — the first acceptor's bound listener port (`0` until the
    `Bound` report arrives). For an ephemeral bind (`port 0` in the
    options' address) this is where the OS-assigned port surfaces;
    `Socket.Server.port` polls it.
  """

@available_on(:network)

pub struct Socket.Server.Report {
  live :: i64
  sender_live :: i64
  draining :: Bool
  at_capacity :: Bool
  grace_ms :: i64
  port :: i64
}
