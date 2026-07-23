@doc = """
  Outcome of a termination sweep over a child-index range
  (`terminate_scope`): the live-pid list with the swept children zeroed, plus
  every stray signal collected during the sweep. Internal.
  """

pub struct Supervisor.Sweep {
  live_pids :: List(Pid)
  strays :: Supervisor.Strays
}
