@doc = """
  `Process.Event(message_type)` — one STREAM-ORDERED mailbox event for a
  loop that handles user messages and signals together (plan item 5.5,
  research §6.7's "a trapping process sees exits as ordinary messages"):
  either a decoded user `Message`, a trapped `Exit`, or a monitor `Down`,
  in exact arrival order.

  The canonical loop dispatches on `Process.next_event_kind()` — a
  blocking, NON-consuming peek of the mailbox head's kind — then consumes
  the head through the matching surface:

      event = case Process.next_event_kind() {
        0 -> Process.Event.Message(receive MyMsg { m -> m })
        1 -> Process.Event.Exit(Process.take_exit_signal())
        _ -> Process.Event.Down(Process.take_down_signal())
      }
      case event {
        Process.Event.Message(m) -> handle(m)
        Process.Event.Exit(exit) -> reap(exit.from, exit.reason)
        Process.Event.Down(down) -> forget(down.ref)
      }

  Exit events require `Process.trap_exit(true)` (an untrapped exit tears
  the process down instead of queueing). The peek-then-consume pair is
  race-free: the mailbox is single-consumer, so the head cannot change
  between the peek and the consume.
  """

pub union Process.Event(message_type) {
  Message :: message_type
  Exit :: Process.ExitSignal
  Down :: Process.DownSignal
}
