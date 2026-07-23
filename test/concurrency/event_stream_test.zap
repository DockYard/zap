@doc = """
  Typed signal-decode in stream order (plan item 5.5): a trapping process
  handles user messages AND signals in ONE loop, in exact arrival order,
  via `Process.next_event_kind` (a blocking non-consuming peek of the
  mailbox head's kind) + the matching consume surfaces (`receive` /
  `Process.take_exit_signal` / `Process.take_down_signal`), packaged as
  `Process.Event(m)` values — research §6.7's "a trapping process sees
  exits as ordinary messages", fully.

  Ordering is made deterministic by driving a SINGLE process's own
  mailbox: the process sends itself a user message and then signals
  itself (`exit_signal` from self while trapping queues, it does not
  tear down), so the arrival order is exactly the send order.
  """

pub struct Concurrency.EventStreamTest {
  use Zest.Case

  describe("stream-ordered user-message + signal dispatch (plan 5.5)") {
    test("a user message queued BEFORE a trapped exit is dispatched first") {
      _trapped = Process.trap_exit(true)
      _message_sent = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 41)
      _signaled = Process.exit_signal(Process.self(), :stream_boom)

      first_kind = Process.next_event_kind()
      assert(first_kind == 0)
      first_value = receive i64 { value -> value }
      assert(first_value == 41)

      second_kind = Process.next_event_kind()
      assert(second_kind == 1)
      exit = Process.take_exit_signal()
      assert(exit.reason == :stream_boom)
      assert(exit.from.raw == Process.self().raw)
      _untrapped = Process.trap_exit(false)
    }

    test("a trapped exit queued BEFORE a user message is dispatched first") {
      _trapped = Process.trap_exit(true)
      _signaled = Process.exit_signal(Process.self(), :stream_first)
      _message_sent = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 7)

      first_kind = Process.next_event_kind()
      assert(first_kind == 1)
      exit = Process.take_exit_signal()
      assert(exit.reason == :stream_first)

      second_kind = Process.next_event_kind()
      assert(second_kind == 0)
      second_value = receive i64 { value -> value }
      assert(second_value == 7)
      _untrapped = Process.trap_exit(false)
    }

    test("a monitor DOWN decodes with its ref, pid, and reason") {
      {child, ref} = Process.spawn_monitor(&Concurrency.EventStreamTest.immediate_exit_entry/0)
      kind = Process.next_event_kind()
      assert(kind == 2)
      down = Process.take_down_signal()
      assert(down.ref.raw == ref.raw)
      assert(down.pid.raw == child.raw)
      assert(down.reason == :normal)
    }

    test("the canonical Process.Event loop dispatches a mixed stream in order") {
      _trapped = Process.trap_exit(true)
      _message_sent = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 10)
      _signaled = Process.exit_signal(Process.self(), :mixed_exit)
      _second_message = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 20)

      first = Concurrency.EventStreamTest.next_event()
      first_description = case first {
        Process.Event.Message(value) -> "message:" <> Integer.to_string(value)
        Process.Event.Exit(exit) -> "exit:" <> Atom.to_string(exit.reason)
        Process.Event.Down(_down) -> "down"
      }
      assert(first_description == "message:10")

      second = Concurrency.EventStreamTest.next_event()
      second_description = case second {
        Process.Event.Message(value) -> "message:" <> Integer.to_string(value)
        Process.Event.Exit(exit) -> "exit:" <> Atom.to_string(exit.reason)
        Process.Event.Down(_down) -> "down"
      }
      assert(second_description == "exit:mixed_exit")

      third = Concurrency.EventStreamTest.next_event()
      third_description = case third {
        Process.Event.Message(value) -> "message:" <> Integer.to_string(value)
        Process.Event.Exit(exit) -> "exit:" <> Atom.to_string(exit.reason)
        Process.Event.Down(_down) -> "down"
      }
      assert(third_description == "message:20")
      _untrapped = Process.trap_exit(false)
    }
  }

  # The canonical Process.Event(m) dispatch (the struct-doc loop, m = i64).
  fn next_event() -> Process.Event(i64) {
    case Process.next_event_kind() {
      0 -> Process.Event.Message(receive i64 { value -> value })
      1 -> Process.Event.Exit(Process.take_exit_signal())
      _ -> Process.Event.Down(Process.take_down_signal())
    }
  }

  pub fn immediate_exit_entry() -> Nil {
    nil
  }
}
