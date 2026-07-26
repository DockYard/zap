@doc = """
  The reply-channel idiom the `Process` struct doc teaches, compiled.

  This suite exists because the doc example previously showed a BARE-LOCAL
  ascription (`(child :: Pid(i64))`), which does not survive monomorphize
  local-type tracking — it failed with `expected 'Pid_i64', found
  'Pid_Pid_Any'`, so the documentation taught code that could not compile
  and nothing in the corpus caught it. The working form ascribes a FRESH
  `Pid.of(...)` expression; this pins both halves of the documented
  round-trip so the doc and the language cannot drift again.
  """

pub struct Concurrency.DocIdiomTest {
  use Zest.Case

  describe("the documented reply-channel idiom") {
    test("a fresh Pid.of ascription types both the handshake and the send") {
      child = Process.spawn(&Concurrency.DocIdiomTest.echo_entry/0)
      _hello = Process.send(child, Process.self())
      _ping = Process.send((Pid.of(child.raw) :: Pid(i64)), 42)
      assert(Process.receive_raw(i64) == 42)
    }
  }

  @doc = """
    The child half of the documented example: adopt the reply channel by
    re-typing the received handle through a fresh `Pid.of`, then echo.
    """

  pub fn echo_entry() -> Nil {
    parent = receive Pid { p -> (Pid.of(p.raw) :: Pid(i64)) }
    value = Process.receive_raw(i64)
    _sent = Process.send(parent, value)
    nil
  }
}
