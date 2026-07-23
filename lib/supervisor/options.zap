@doc = """
  A supervisor's strategy configuration.

  - `strategy`   — `:one_for_one` | `:rest_for_one` | `:one_for_all` |
    `:simple_one_for_one`.
  - `intensity`  — the maximum number of restarts tolerated within `period_ms`;
    exceeding it terminates the supervisor (the crash-loop breaker).
  - `period_ms`  — the restart-intensity window, in milliseconds.

  Build with `Supervisor.options/3` or `Supervisor.default_options/0` (the OTP
  defaults: `:one_for_one`, intensity 1, period 5000 ms).
  """

pub struct Supervisor.Options {
  strategy :: Atom
  intensity :: i64
  period_ms :: i64
}
