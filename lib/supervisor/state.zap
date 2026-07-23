@doc = """
  The supervisor's live state, threaded through your loop as plain data (no
  function values). `specs` and `options` are fixed; `live_pids` is index-aligned
  with `specs` (`0` = not currently running); `restart_history` is the sliding
  intensity window of restart timestamps (ms); `pending_starts` is the queue of
  child ids `Supervisor.step` will hand you to (re)start, in order. Construct it
  with `Supervisor.init` and evolve it only through `Supervisor.step` /
  `Supervisor.installed`.
  """

pub struct Supervisor.State {
  specs :: List(Supervisor.ChildSpec)
  live_pids :: List(u64)
  restart_history :: List(i64)
  pending_starts :: List(Atom)
  options :: Supervisor.Options
}
