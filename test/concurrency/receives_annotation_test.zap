@doc = """
  The `@receives(M)` function annotation + token-less `receive { … }`
  (plan item 2.2a's block-annotation form): a process entry declares its
  message type ONCE, and every `receive` in that function drops its
  explicit token — the annotation is the single source of truth (a
  token-less receive outside a `@receives` function, or a re-declared
  token inside one, is a compile error).

  The annotation scopes to the FUNCTION it precedes, exactly like
  `@doc`; message-union exhaustiveness and sendability rules apply to
  the substituted type unchanged.
  """

pub union Command {
  Increment :: i64
  Describe :: String
  Halt
}

pub struct Concurrency.ReceivesAnnotationTest {
  use Zest.Case

  describe("@receives(M) + token-less receive (plan 2.2a)") {
    test("a token-less receive decodes the annotated scalar type") {
      # `scalar_entry` declares `@receives(i64)`, so the spawn itself
      # yields a TYPED `Pid(i64)` (Wave 2): the payload send needs no
      # ascription, and the untyped handshake goes through an explicit
      # `Pid.erase`.
      echo = Process.spawn(&Concurrency.ReceivesAnnotationTest.scalar_entry/0)
      _hello = Process.send(Pid.erase(echo), Process.self())
      _sent = Process.send(echo, 41)
      reply = receive i64 { value -> value }
      assert(reply == 42)
    }

    test("a token-less receive decodes the annotated message UNION with exhaustiveness") {
      echo = Process.spawn(&Concurrency.ReceivesAnnotationTest.command_entry/0)
      _hello = Process.send(Pid.erase(echo), Process.self())
      _sent = Process.send(echo, Command.Describe("status"))
      description = receive String { text -> text }
      assert(description == "describe:status")
    }

    test("a fully token-less receive INFERS the union from its qualified patterns") {
      echo = Process.spawn(&Concurrency.ReceivesAnnotationTest.inferred_entry/0)
      _hello = Process.send(echo, Process.self())
      _sent = Process.send((Pid.of(echo.raw) :: Pid(Command)), Command.Increment(9))
      description = receive String { text -> text }
      assert(description == "increment:9")
    }

    test("multiple token-less receives in one annotated function share the type") {
      echo = Process.spawn(&Concurrency.ReceivesAnnotationTest.summing_entry/0)
      _hello = Process.send(Pid.erase(echo), Process.self())
      _first = Process.send(echo, 30)
      _second = Process.send(echo, 12)
      total = receive i64 { value -> value }
      assert(total == 42)
    }
  }

  @receives(i64)

  pub fn scalar_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    value = receive { n -> n }
    _replied = Process.send(parent, value + 1)
    nil
  }

  @receives(Command)

  pub fn command_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(String))
    description = receive {
      Command.Increment(amount) -> "increment:" <> Integer.to_string(amount)
      Command.Describe(text) -> "describe:" <> text
      Command.Halt -> "halt"
    }
    _replied = Process.send(parent, description)
    nil
  }

  # NO annotation and NO token: the message type is inferred from the
  # qualified variant patterns (all name `Command`).
  pub fn inferred_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(String))
    description = receive {
      Command.Increment(amount) -> "increment:" <> Integer.to_string(amount)
      Command.Describe(text) -> "describe:" <> text
      Command.Halt -> "halt"
    }
    _replied = Process.send(parent, description)
    nil
  }

  @receives(i64)

  pub fn summing_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    first = receive { n -> n }
    second = receive { n -> n }
    _replied = Process.send(parent, first + second)
    nil
  }
}
