@doc = """
  Payload-bearing UNION messages (the P2-J4 Step-0 enabler): a tagged union
  whose variants carry payloads — a scalar, a `String`, a `List`, a struct —
  is walker-sendable, round-trips `send` → `receive` with the payload deep-
  copied, and its `receive` enforces closed-union exhaustiveness (an arm per
  variant, payload subpatterns irrefutable, or a user catch-all).

  Wire format: the discriminant ordinal (`u32`) followed by the active
  variant's payload bytes — process-local (sender and receiver share the
  exact monomorphized type), not a distribution format. Parametric
  instantiations (`Result(i64, String)`) ride the same walker arm after
  monomorphization.
  """

pub union Reading {
  Sample :: String
  Gap :: i64
  Offline
}

pub struct Batch {
  label :: String
  values :: List(i64)
}

pub union Report {
  Full :: Batch
  Partial :: List(i64)
  Empty
}

pub struct Concurrency.PayloadUnionTest {
  use Zest.Case

  describe("payload-bearing union messages round-trip send → receive") {
    test("a String-payload variant deep-copies its payload") {
      echo = Process.spawn(&Concurrency.PayloadUnionTest.reading_echo_entry/0)
      _hello = Process.send(Process.pid(u64, echo), Process.self())
      _sent = Process.send((Pid.of(echo) :: Pid(Reading)), Reading.Sample("22 celsius"))
      description = receive String { text -> text }
      assert(description == "sample:22 celsius")
    }

    test("an i64-payload variant and a unit variant dispatch by tag") {
      echo = Process.spawn(&Concurrency.PayloadUnionTest.reading_echo_entry/0)
      _hello = Process.send(Process.pid(u64, echo), Process.self())
      _sent = Process.send((Pid.of(echo) :: Pid(Reading)), Reading.Gap(41))
      gap_description = receive String { text -> text }
      assert(gap_description == "gap:41")

      offline_echo = Process.spawn(&Concurrency.PayloadUnionTest.reading_echo_entry/0)
      _hello2 = Process.send(Process.pid(u64, offline_echo), Process.self())
      _sent2 = Process.send((Pid.of(offline_echo) :: Pid(Reading)), Reading.Offline)
      offline_description = receive String { text -> text }
      assert(offline_description == "offline")
    }

    test("a struct payload with a nested List survives the deep copy intact") {
      echo = Process.spawn(&Concurrency.PayloadUnionTest.report_echo_entry/0)
      _hello = Process.send(Process.pid(u64, echo), Process.self())
      batch = %Batch{label: "window", values: [3, 5, 7]}
      _sent = Process.send((Pid.of(echo) :: Pid(Report)), Report.Full(batch))
      # The sender's copy is untouched by the send (deep copy, not a move).
      assert(batch.label == "window")
      assert(List.length(batch.values) == 3)
      summed = receive i64 { total -> total }
      assert(summed == 15)
    }

    test("a List-payload variant reconstructs an independent list") {
      echo = Process.spawn(&Concurrency.PayloadUnionTest.report_echo_entry/0)
      _hello = Process.send(Process.pid(u64, echo), Process.self())
      _sent = Process.send((Pid.of(echo) :: Pid(Report)), Report.Partial([10, 20]))
      summed = receive i64 { total -> total }
      assert(summed == 30)
    }
  }

  describe("the untyped pid (registry/dynamic use, plan 2.1's second half)") {
    test("an untyped pid sends ANY sendable message type through one handle") {
      echo = Process.spawn(&Concurrency.PayloadUnionTest.reading_echo_entry/0)
      _hello = Process.send(Process.pid(u64, echo), Process.self())
      untyped = Pid.Untyped.of(echo)
      _sent = Process.send(untyped, Reading.Sample("dynamic"))
      description = receive String { text -> text }
      assert(description == "sample:dynamic")
    }

    test("erasing a typed handle keeps the same underlying address") {
      echo = Process.spawn(&Concurrency.PayloadUnionTest.reading_echo_entry/0)
      _hello = Process.send(Process.pid(u64, echo), Process.self())
      typed = (Pid.of(echo) :: Pid(Reading))
      untyped = Pid.Untyped.erase(typed)
      assert(untyped.raw == typed.raw)
      _sent = Process.send(untyped, Reading.Gap(7))
      description = receive String { text -> text }
      assert(description == "gap:7")
    }
  }

  describe("parametric union instantiations as messages") {
    test("Result(i64, String) round-trips both variants") {
      echo = Process.spawn(&Concurrency.PayloadUnionTest.result_echo_entry/0)
      _hello = Process.send(Process.pid(u64, echo), Process.self())
      _ok_sent = Process.send((Pid.of(echo) :: Pid(Result(i64, String))), (Result.Ok(41) :: Result(i64, String)))
      ok_description = receive String { text -> text }
      assert(ok_description == "ok:41")

      error_echo = Process.spawn(&Concurrency.PayloadUnionTest.result_echo_entry/0)
      _hello2 = Process.send(Process.pid(u64, error_echo), Process.self())
      _error_sent = Process.send((Pid.of(error_echo) :: Pid(Result(i64, String))), (Result.Error("boom") :: Result(i64, String)))
      error_description = receive String { text -> text }
      assert(error_description == "error:boom")
    }
  }

  # -- echo servers: receive ONE union message, describe it back ------------

  pub fn reading_echo_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(String))
    description = receive Reading {
      Reading.Sample(text) -> "sample:" <> text
      Reading.Gap(missed) -> "gap:" <> Integer.to_string(missed)
      Reading.Offline -> "offline"
    }
    _replied = Process.send(parent, description)
    nil
  }

  pub fn report_echo_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    total = receive Report {
      Report.Full(batch) -> Concurrency.PayloadUnionTest.sum(batch.values, 0, 0)
      Report.Partial(values) -> Concurrency.PayloadUnionTest.sum(values, 0, 0)
      Report.Empty -> 0
    }
    _replied = Process.send(parent, total)
    nil
  }

  pub fn result_echo_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(String))
    description = receive Result(i64, String) {
      Result.Ok(value) -> "ok:" <> Integer.to_string(value)
      Result.Error(reason) -> "error:" <> reason
    }
    _replied = Process.send(parent, description)
    nil
  }

  fn sum(values :: List(i64), index :: i64, accumulated :: i64) -> i64 {
    case index < List.length(values) {
      true -> Concurrency.PayloadUnionTest.sum(values, index + 1, accumulated + List.at(values, index))
      false -> accumulated
    }
  }
}
