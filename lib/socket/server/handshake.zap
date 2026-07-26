@doc = """
  The configuration one `Socket.Server` acceptor is handed the moment
  it is spawned: the instance process's raw address, the instance
  options, and this acceptor's index in the pool. `Socket.Server`'s
  spawn path sends exactly one of these into the fresh, otherwise-empty
  mailbox before anyone else knows the acceptor's pid, so the untagged
  wire is unambiguous: ONE receive phase, ONE shape.

  The per-connection HANDLER travels in its own second phase, as a bare
  `fn() -> Nil` message, and deliberately NOT as a field here: a
  `fn`-typed struct FIELD resolves to the boxed `Callable` existential
  (the first-class-closure model), whose environment pointer names the
  SENDER's heap and is therefore unsendable. A function in top-level
  message position stays a bare function value — a CODE address, the
  same in every process of this binary — so that is the position it
  crosses the boundary in.
  """

@available_on(:network)

pub struct Socket.Server.Handshake {
  instance :: u64
  options :: Socket.ServerOptions
  index :: i64
}
