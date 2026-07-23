@doc = """
  The stray signals a supervisor's blocking waits collected while waiting for
  a SPECIFIC child's exit (`reap_exit`/`wait_exit` during a shutdown
  protocol). `Process.await_signal` is DESTRUCTIVE — unlike OTP's selective
  receive it cannot leave a non-matching signal queued — so every signal
  popped while awaiting a particular pid is RECORDED here (never discarded)
  and folded back into supervisor state once the wait completes: a collected
  child death is handled as if its exit had arrived at the loop (restart
  policy, intensity charge), and a collected non-child signal (the
  supervisor's own parent terminating it) is honored as a shutdown order.
  Two index-aligned lists: `froms` holds each signal's sender pid bits,
  `reasons` its reason atom. Practically bounded by the supervisor's
  link/monitor fan-in (its children plus the parent's one shutdown signal);
  an adversarial `exit_signal` spammed at the supervisor during a sweep
  window folds to a stop order on the first such stray (plan item 5.9
  tracks the parent-vs-unknown classification refinement), so the list
  cannot grow past that turn. Internal to the supervisor machinery.
  """

pub struct Supervisor.Strays {
  froms :: List(u64)
  reasons :: List(Atom)
}
