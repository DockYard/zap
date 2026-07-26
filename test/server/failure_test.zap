@doc = """
  P2 acceptance: the Server request failure surface (Elixir-aligned
  exits, inherited from Process.call) plus by-name addressing. Failure
  observations use the spawn_monitor-observer idiom: the observer's
  exit reason IS the assertion surface.
  """

pub struct Server.FailureTest {
  use Zest.Case

  describe("by-name addressing") {
    test("a REGISTERED server answers requests by name") {
      counter = Process.spawn(&Server.FailureTest.named_counter_entry/0)
      _hello = Process.send(Pid.erase(counter), Process.self())
      _registered_ack = Process.receive_raw(u64)
      first = (Server.request(:failure_test_counter, 5) :: i64)
      assert(first == 5)
      total = (Server.request(:failure_test_counter, 1) :: i64)
      assert(total == 6)
      farewell = (Server.request(:failure_test_counter, -1) :: i64)
      assert(farewell == -1)
    }

    test("a REGISTERED consumer receives notifications by name") {
      consumer = Process.spawn(&Server.FailureTest.named_consumer_entry/0)
      _hello = Process.send(Pid.erase(consumer), Process.self())
      _registered_ack = Process.receive_raw(u64)
      _first = Server.notify(:failure_test_consumer, 30)
      _second = Server.notify(:failure_test_consumer, 12)
      total = Process.receive_raw(i64)
      assert(total == 42)
    }

    test("a request to an UNREGISTERED name exits :noproc immediately") {
      _observer = Process.spawn_monitor(&Server.FailureTest.requests_unregistered_entry/0)
      reason = Process.await_signal()
      assert(reason == :noproc)
    }
  }

  describe("request failure surface") {
    test("a request to a dead server exits :noproc (monitor, not timeout)") {
      _observer = Process.spawn_monitor(&Server.FailureTest.requests_dead_server_entry/0)
      reason = Process.await_signal()
      assert(reason == :noproc)
    }

    test("a server dying mid-request exits the caller with the server's reason") {
      _observer = Process.spawn_monitor(&Server.FailureTest.requests_crashing_server_entry/0)
      reason = Process.await_signal()
      assert(reason == :server_abort)
    }

    test("a silent-but-alive server exits the caller with :timeout") {
      _observer = Process.spawn_monitor(&Server.FailureTest.requests_silent_server_entry/0)
      reason = Process.await_signal()
      assert(reason == :timeout)
    }

    test("an async response against a dead server exits with its reason") {
      _observer = Process.spawn_monitor(&Server.FailureTest.collects_from_crashing_server_entry/0)
      reason = Process.await_signal()
      assert(reason == :server_abort)
    }
  }

  # -- servers ------------------------------------------------------------

  @doc = """
    Registered counter: register FIRST, ack the parent, then serve
    requests through the verdict loop (positive adds, -1 closes).
    Notifications add without replying.
    """

  pub fn named_counter_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    _registered = Process.register(:failure_test_counter)
    _acked = Process.send(parent, Process.self().raw)
    Server.FailureTest.counter_loop(0)
  }

  pub fn counter_loop(total :: i64) -> Nil {
    envelope = receive Call(i64) { c -> c }
    case envelope.request {
      -1 ->
        {
          _replied = Process.reply(envelope, -1)
          nil
        }
      _ ->
        {
          bumped = total + envelope.request
          _replied = Process.reply(envelope, bumped)
          Server.FailureTest.counter_loop(bumped)
        }
    }
  }

  @doc = """
    Registered notification consumer: registers, acks the parent, sums
    two notified integers, reports the total.
    """

  pub fn named_consumer_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    _registered = Process.register(:failure_test_consumer)
    _acked = Process.send(Pid.erase(parent), Process.self().raw)
    first = receive i64 { n -> n }
    second = receive i64 { n -> n }
    _reported = Process.send(parent, first + second)
    nil
  }

  pub fn crashing_server_entry() -> Nil {
    _envelope = receive Call(i64) { c -> c }
    Process.exit_with(:server_abort)
  }

  pub fn silent_server_entry() -> Nil {
    _envelope = receive Call(i64) { c -> c }
    _hold = receive i64 { n -> n }
    nil
  }

  pub fn immediate_exit_entry() -> Nil {
    nil
  }

  # -- observer entries (exit reason = assertion surface) -----------------

  pub fn requests_unregistered_entry() -> Nil {
    _never = (Server.request(:failure_test_never_registered, 1, 60000) :: i64)
    nil
  }

  pub fn requests_dead_server_entry() -> Nil {
    {dead, _ref} = Process.spawn_monitor(&Server.FailureTest.immediate_exit_entry/0)
    _down = Process.await_signal()
    server = (Pid.of(dead.raw) :: Pid(Call(i64)))
    _never = (Server.request(server, 1, 60000) :: i64)
    nil
  }

  pub fn requests_crashing_server_entry() -> Nil {
    crasher = Process.spawn(&Server.FailureTest.crashing_server_entry/0)
    server = (Pid.of(crasher.raw) :: Pid(Call(i64)))
    _never = (Server.request(server, 1, 60000) :: i64)
    nil
  }

  pub fn requests_silent_server_entry() -> Nil {
    silent = Process.spawn(&Server.FailureTest.silent_server_entry/0)
    server = (Pid.of(silent.raw) :: Pid(Call(i64)))
    _never = (Server.request(server, 1, 30) :: i64)
    nil
  }

  pub fn collects_from_crashing_server_entry() -> Nil {
    crasher = Process.spawn(&Server.FailureTest.crashing_server_entry/0)
    server = (Pid.of(crasher.raw) :: Pid(Call(i64)))
    pending = (Server.request(server, 1, :async) :: Server.Pending(i64))
    _never = (Server.response(pending, 60000) :: i64)
    nil
  }
}
