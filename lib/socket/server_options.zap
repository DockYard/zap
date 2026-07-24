@doc = """
  Options for a `Socket.Server` acceptor loop.

  - `accept_poll_ms` — the bounded-`accept` deadline the acceptor loops on
    (`Socket.accept(listener, accept_poll_ms)`). It is NOT a connection timeout:
    it is how often the acceptor WAKES from a quiet `accept` to reap dead handlers
    and observe a cooperative `:shutdown`. A trapping acceptor parked in an
    infinite `accept` would never see a trapped signal (a trapped signal sets no
    pending-kill), so the poll deadline is what makes shutdown responsive. Small
    values (25–100 ms) trade a little idle wakeup for prompt shutdown.
  - `max_connections` — the per-acceptor admission cap (`0` = unbounded). At the
    cap the acceptor STOPS ACCEPTING (`Socket.Server.at_capacity?` /
    `wait_for_slot`), resuming only when a handler EXIT frees a slot — the Job 5
    Ranch-style load-shedding, so a burst is absorbed by the kernel backlog
    rather than accepted-then-reset.
  - `shutdown_timeout_ms` — the drain grace period (`Socket.Server.drain`) an
    acceptor gives its in-flight handlers to finish before force-killing the
    stragglers — the Job 4 coordinated graceful drain.

  Build with `Socket.Server.options/3` or `Socket.Server.default_options/0`.
  It lives in its own file (not beside `Socket.Server`) so the
  `Socket.Server.Manager` server can carry it without a
  `Socket.Server ↔ Socket.Server.Manager` struct cycle — the same neutral-home
  pattern `Socket.RecvDecoder` uses.
  """

@available_on(:network)

pub struct Socket.ServerOptions {
  accept_poll_ms :: i64
  max_connections :: i64
  shutdown_timeout_ms :: i64
}
