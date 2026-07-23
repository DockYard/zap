@doc = """
  `Process.ExitSignal` — a decoded trapped EXIT signal (`{'EXIT', from,
  reason}`): the pid bits of the exiting process and its reason atom.
  Produced by `Process.take_exit_signal` after `Process.next_event_kind`
  reported the mailbox head is an exit signal (plan item 5.5's typed
  signal-decode surface).
  """

pub struct Process.ExitSignal {
  from :: u64
  reason :: Atom
}
