@doc = """
  One turn of the supervisor loop, returned by `Supervisor.step` /
  `Supervisor.step_timeout`. `action` is
  `:start` (call your `dispatch(child_id)` then `Supervisor.installed`),
  `:continue` (just loop with `state`), `:idle` (only from `step_timeout`:
  the wait timed out with nothing to do — service your own mailbox, then
  loop), or `:stop` (the supervisor is done — its
  children are already terminated; your loop must `Process.exit_with(reason)` so
  the supervisor process dies with the right reason, e.g. `:shutdown`). `child_id`
  is the child to (re)start when `action` is `:start`; `reason` is the exit reason
  when `action` is `:stop`; `state` is the state to carry forward.
  """

pub struct Supervisor.Step {
  action :: Atom
  child_id :: Atom
  reason :: Atom
  state :: Supervisor.State
}
