@doc = """
  The `Socket.Server` server state — the authoritative bookkeeping of
  one `Socket.Server` instance: the live handlers (each tagged with
  the acceptor that owns it), the draining flag and the grace in
  force, the first acceptor's bound port, how many acceptors are
  still draining, and the instance's fixed `Socket.ServerOptions`.
  It lives ONLY inside the instance process (the `use Server` state
  behind `Socket.Server.respond`); acceptors and consumers observe
  and evolve it exclusively through `Socket.Server.Command` requests
  and their `Socket.Server.Report` replies.
  """

@available_on(:network)

pub struct Socket.Server.Pool {
  handlers :: List(Socket.Server.Handler)
  draining :: Bool
  grace_ms :: i64
  port :: i64
  acceptors_live :: i64
  options :: Socket.ServerOptions
}
