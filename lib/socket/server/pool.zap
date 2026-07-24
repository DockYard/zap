@doc = """
  The `Socket.Server.Manager` server state — the authoritative pool
  bookkeeping that used to be threaded through the acceptor's loop as
  plain data: the live handler pids, the draining flag, and the fixed
  `Socket.ServerOptions`. It lives ONLY inside the manager process now;
  acceptors (and anyone else holding a `Socket.ServerState` handle)
  observe and evolve it exclusively through `Socket.Server.Command`
  requests and their `Socket.Server.Report` replies.
  """

@available_on(:network)

pub struct Socket.Server.Pool {
  live_pids :: List(Pid)
  draining :: Bool
  options :: Socket.ServerOptions
}
