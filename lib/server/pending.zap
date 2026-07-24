@doc = """
  An in-flight asynchronous request — what `Server.request(server,
  req, :async)` returns. Collect the reply with
  `Server.response(pending)` (or the timeout arity). Many pendings may
  be outstanding at once; each is correlated independently (the same
  O(1) receive-mark machinery `Server.request`'s synchronous form
  uses), and only the process that issued the request may collect it.
  """

pub struct Server.Pending(reply_type) {
  server :: Pid
  ref :: Process.Ref
  owner :: Pid
}
