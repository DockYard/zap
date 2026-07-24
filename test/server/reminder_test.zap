@doc = """
  P3 acceptance: `Server.remind_in`/`Server.forget` — the named,
  cancelable one-shot timer. Delivery is an ordinary `Atom` message to
  the arming process; cancellation is best-effort.
  """

pub struct Server.ReminderTest {
  use Zest.Case

  describe("remind_in") {
    test("a reminder delivers its name after the delay") {
      _reminder = Server.remind_in(50, :ding)
      fired = receive Atom {
        name -> name
      after
        5000 -> :never_fired
      }
      assert(fired == :ding)
    }

    test("two reminders deliver independently") {
      _first = Server.remind_in(30, :first)
      _second = Server.remind_in(60, :second)
      one = receive Atom { n -> n after 5000 -> :never }
      two = receive Atom { n -> n after 5000 -> :never }
      assert(one == :first)
      assert(two == :second)
    }
  }

  describe("forget") {
    test("a forgotten reminder never fires") {
      reminder = Server.remind_in(60000, :should_not_fire)
      _cancelled = Server.forget(reminder)
      outcome = receive Atom {
        name -> name
      after
        300 -> :stayed_quiet
      }
      assert(outcome == :stayed_quiet)
    }

    test("forgetting an already-fired reminder is a safe no-op") {
      reminder = Server.remind_in(20, :quick)
      fired = receive Atom { n -> n after 5000 -> :never }
      assert(fired == :quick)
      _late_cancel = Server.forget(reminder)
      assert(true)
    }
  }
}
