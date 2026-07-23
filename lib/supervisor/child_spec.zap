@doc = """
  One child's supervision policy — the data half of an OTP child spec (the "how
  to start it" half is your module's `dispatch`, keyed by `child_id`).

  - `child_id`   — the atom your `dispatch` starts a child for.
  - `restart`    — `:permanent` | `:temporary` | `:transient` (when to restart).
  - `shutdown_kind` — `:brutal_kill` | `:timeout` | `:infinity` (how to stop it).
  - `shutdown_timeout_ms` — grace period for `:timeout` before the `kill`.
  - `child_type` — `:worker` | `:supervisor` (a supervisor child nests a subtree).

  Prefer the `Supervisor.worker/1`, `Supervisor.supervisor/1`, and
  `Supervisor.child_spec/*` constructors over building this struct directly.
  """

pub struct Supervisor.ChildSpec {
  child_id :: Atom
  restart :: Atom
  shutdown_kind :: Atom
  shutdown_timeout_ms :: i64
  child_type :: Atom
}
