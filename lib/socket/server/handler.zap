@doc = """
  One tracked connection handler in the `Socket.Server` pool: the
  handler process (`pid`) and the acceptor that `spawn_link`ed it
  (`owner`). The owner is recorded because drain choreography is
  PER-ACCEPTOR — an acceptor waits out the grace for ITS OWN handlers
  and force-closes ITS OWN stragglers (`ForceClose` kills only the
  sender's handlers), while capacity is enforced against the POOL-WIDE
  live count. Internal to the instance process's `Socket.Server.Pool`
  state; never crosses the wire.
  """

@available_on(:network)

pub struct Socket.Server.Handler {
  owner :: Pid
  pid :: Pid
}
