@doc = """
  The pool manager's reply — the pool's observable state after a
  `Socket.Server.Command` was applied. EVERY command is answered with
  this one snapshot shape, so the manager protocol has exactly one
  request type and one reply type (no per-command reply unions to
  unwrap, no impossible-variant arms at the call sites).

  - `live` — the number of handlers currently serving a connection (the
    length of the manager's live set);
  - `draining` — whether a shutdown order has been observed (an exit
    signal reaped from a non-handler);
  - `at_capacity` — whether `live` has reached the `max_connections`
    admission cap; always `false` when the cap is `0`/non-positive
    (unbounded).
  """

@available_on(:network)

pub struct Socket.Server.Report {
  live :: i64
  draining :: Bool
  at_capacity :: Bool
}
