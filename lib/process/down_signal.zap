@doc = """
  `Process.DownSignal` — a decoded monitor DOWN (`{'DOWN', ref, pid,
  reason}`): the monitor reference minted by `Process.monitor`/
  `spawn_monitor`, the monitored process's handle, and the exit reason
  atom (`:noproc` for an already-dead monitoree). Produced by
  `Process.take_down_signal` after `Process.next_event_kind` reported the
  mailbox head is a DOWN (plan item 5.5's typed signal-decode surface).
  """

pub struct Process.DownSignal {
  ref :: Process.Ref
  pid :: Pid
  reason :: Atom
}
