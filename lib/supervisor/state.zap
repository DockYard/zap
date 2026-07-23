@doc = """
  The supervisor's live state, threaded through your loop as plain data (no
  function values). `specs` and `options` are fixed; `live_pids` is index-aligned
  with `specs` (a `Pid.none?` slot = not currently running); `restart_history` is the sliding
  intensity window of restart timestamps (ms); `pending_starts` is the queue of
  child ids `Supervisor.step` will hand you to (re)start, in order; `parent` is
  the raw pid bits of the process that STARTED this supervisor (recorded by
  `Supervisor.init` from the `Supervisor.start`/`start_link` handshake) — the
  ONE non-child whose exit signal is honored as a shutdown order; signals from
  any other unknown pid are ignored, OTP's exit-from-unknown-pid rule (plan
  item 5.9). Construct it with `Supervisor.init` and evolve it only through
  `Supervisor.step` / `Supervisor.installed`. `dynamic` marks a
  `Supervisor.init_dynamic` supervisor (plan item 5.6): `specs` then holds the
  ONE template every instance shares, `live_pids` is the pid-keyed instance
  pool (slots are recycled, so a zero is an open slot, and the pool may be
  longer than `specs`), and instances are added/removed at runtime with
  `Supervisor.start_instance` / `Supervisor.terminate_instance`.
  """

pub struct Supervisor.State {
  specs :: List(Supervisor.ChildSpec)
  live_pids :: List(Pid)
  restart_history :: List(i64)
  pending_starts :: List(Atom)
  options :: Supervisor.Options
  parent :: Pid
  dynamic :: Bool
}
