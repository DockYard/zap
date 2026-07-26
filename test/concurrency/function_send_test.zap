pub struct Concurrency.FunctionSendTest {
  use Zest.Case

  # Zap processes are fibers sharing ONE address space with SEPARATE heaps,
  # so a bare function value is a CODE address: identical and valid in every
  # process of this binary. The message walker therefore copies it exactly
  # like an integer, and a child can CALL a function its parent sent.
  #
  # NOTE the position rule (the FCC unified model): a bare `fn(..) -> R` is a
  # function POINTER only in a top-level message / parameter position. A
  # `fn`-typed struct FIELD or container ELEMENT resolves to the boxed
  # `Callable` existential (`resolveFieldTypeExpr`), whose `data_ptr` names
  # the SENDER's heap — that stays unsendable by design. So a function rides
  # its own receive phase, never a field of a handshake struct.

  # The functions that travel: plain named zero-parameter functions whose
  # addresses the parent sends and the child CALLS.
  pub fn seventeen() -> i64 {
    17
  }

  pub fn ninety_nine() -> i64 {
    99
  }

  # Call a received function value — the `Task.serve` shape (a `fn() -> i64`
  # parameter invoked directly).
  pub fn invoke(action :: fn() -> i64) -> i64 {
    action()
  }

  # The child process: receives a reply address and then a FUNCTION, CALLS
  # the function that rode in, and reports the result. If the code address
  # did not survive the copy this either crashes or reports garbage.
  pub fn worker() -> Nil {
    reply_to = Process.receive_raw(u64)
    action = receive fn() -> i64 {
      received_action -> received_action
    }
    computed = invoke(action)
    _reported = Process.send((Pid.of(reply_to) :: Pid(i64)), computed)
    nil
  }

  describe("function values cross a process boundary") {
    test("a named function reference survives the send and the child CALLS it") {
      first_child = Process.spawn(&Concurrency.FunctionSendTest.worker/0)
      _first_address = Process.send((Pid.of(first_child.raw) :: Pid(u64)), Process.self().raw)
      _first_action = Process.send((Pid.of(first_child.raw) :: Pid(fn() -> i64)), &Concurrency.FunctionSendTest.seventeen/0)
      first_result = receive i64 {
        reported -> reported
      }
      assert(first_result == 17)

      # A SECOND function to the same entry proves the child calls what it
      # was SENT, not something statically baked into its body.
      second_child = Process.spawn(&Concurrency.FunctionSendTest.worker/0)
      _second_address = Process.send((Pid.of(second_child.raw) :: Pid(u64)), Process.self().raw)
      _second_action = Process.send((Pid.of(second_child.raw) :: Pid(fn() -> i64)), &Concurrency.FunctionSendTest.ninety_nine/0)
      second_result = receive i64 {
        reported -> reported
      }
      assert(second_result == 99)
    }

    test("a function value round-trips through the caller's own mailbox") {
      self_channel = (Pid.of(Process.self().raw) :: Pid(fn() -> i64))
      _sent = Process.send(self_channel, &Concurrency.FunctionSendTest.seventeen/0)
      received = receive fn() -> i64 {
        got -> got
      }
      assert(invoke(received) == 17)
    }
  }
}
