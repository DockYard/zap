@doc = """
  A named, cancelable timer handle — what `Server.remind_in` returns.
  The reminder is a dedicated sleeper process; `Server.forget` cancels
  it (best-effort: a reminder already in flight may still deliver,
  exactly like Erlang's `cancel_timer` without flush). When the timer
  fires, the arming process receives the reminder's `Atom` name as an
  ordinary message — a serve loop consumes it via its reminder arm
  (`Server.Signal.Reminder`; envelope routing arrives with the
  `use Server` layer).
  """

pub struct Server.Reminder {
  pid :: Pid
}
