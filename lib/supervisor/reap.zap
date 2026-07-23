@doc = """
  Outcome of a timed wait for one child's exit (`wait_exit`): whether the
  child's exit was consumed before the deadline (`exited`), plus every stray
  signal collected while waiting. Internal.
  """

pub struct Supervisor.Reap {
  exited :: Bool
  strays :: Supervisor.Strays
}
