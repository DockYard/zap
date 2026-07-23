@doc = """
  The `Task.async` handshake message: the owner's handle and the monitor/
  correlation reference, sent to a freshly spawned worker so it knows
  where — and under which correlation ref — to send its result.
  INTERNAL to the Task machinery.
  """

pub struct Task.Handshake {
  owner :: Pid
  ref :: Process.Ref
}
