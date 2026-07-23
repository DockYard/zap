@doc = """
  Outcome of applying ONE child death to supervisor state
  (`apply_child_death`): either the supervisor must stop (`stopped` with
  `stop_reason` — the restart-intensity breaker tripped and the survivors
  were already terminated), or the updated `state` (slots zeroed, restarts
  queued, intensity recorded) plus the strays still awaiting resolution
  (`resolve_strays` folds them in). Internal.
  """

pub struct Supervisor.DeathOutcome {
  stopped :: Bool
  stop_reason :: Atom
  state :: Supervisor.State
  strays :: Supervisor.Strays
}
