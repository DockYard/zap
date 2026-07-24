@doc = """
  P5 acceptance: a `use Server` server running as a SUPERVISOR child.
  The supervisor's `dispatch` starts the child exactly as the
  generated `start_link` does — `Process.spawn_link` of the generated
  `zap_server_entry`, then the config handshake — proving the
  generated entry is supervisable with no extra API surface. The
  server is crashed through its own protocol (an `{:abort, :boom, …}`
  verdict exits the requesting client AND closes the server
  abnormally), and the supervisor restarts it: a fresh pid serves a
  fresh request round-trip against freshly-booted state.
  """

pub struct Server.SupervisedTest {
  use Zest.Case

  describe("a server as a supervisor child") {
    test("a crashed server is restarted and serves again") {
      assert(Process.register(:sup_observer))
      sup = Supervisor.start(&Server.SupervisedTest.sup_entry/0)
      first_bits = Process.receive_raw(u64)
      counter = (Pid.of(first_bits) :: Pid(Call(i64)))
      primed = (Server.request(counter, 5) :: i64)
      assert(primed == 5)

      # Crash the server through its own protocol: a sacrificial
      # client sends the poison request; the {:abort, :boom, …}
      # verdict exits the client with :boom (no response, mid-death
      # request semantics) and closes the server abnormally, so the
      # linked supervisor observes :boom.
      {crasher, _watch} = Process.spawn_monitor(&Server.SupervisedTest.crasher_entry/0)
      _target_sent = Process.send((Pid.of(crasher.raw) :: Pid(u64)), first_bits)
      crash_reason = Process.await_signal()
      assert(crash_reason == :boom)

      # The restart: a FRESH pid arrives from the supervisor's
      # dispatch, and a request round-trips against freshly-booted
      # state (7, not the pre-crash 5 + 7).
      fresh_bits = Process.receive_raw(u64)
      assert(fresh_bits != first_bits)
      restarted = (Pid.of(fresh_bits) :: Pid(Call(i64)))
      served = (Server.request(restarted, 7) :: i64)
      assert(served == 7)

      Server.SupervisedTest.cleanup(sup)
    }
  }

  @doc = """
    Supervisor entry: one permanent `use Server` counter child under
    `:one_for_one` (intensity 9 so the deliberate crash never trips
    the breaker).
    """

  pub fn sup_entry() -> Nil {
    children = [Supervisor.worker(:counter)]
    state = Supervisor.init(children, Supervisor.options(:one_for_one, 9, 5000))
    Server.SupervisedTest.sup_loop(state)
  }

  @doc = """
    The inverted-control supervisor loop (the `lib/supervisor.zap`
    shape): drive `Supervisor.step`, start each `:start` turn through
    the local `dispatch`, and feed the pid back with
    `Supervisor.installed`.
    """

  fn sup_loop(state :: Supervisor.State) -> Nil {
    current = Supervisor.step(state)
    case current.action {
      :start ->
        Server.SupervisedTest.sup_loop(Supervisor.installed(current.state, current.child_id, Server.SupervisedTest.dispatch(current.child_id)))
      :stop ->
        Process.exit_with(current.reason)
      _ ->
        Server.SupervisedTest.sup_loop(current.state)
    }
  }

  @doc = """
    The child starter — the generated `start_link`'s body, inverted
    into the supervisor's dispatch: `spawn_link` the GENERATED server
    entry (so the supervisor is linked to it), send the config
    handshake (strictly before anyone else knows the pid — the wire
    discipline the boot stage relies on), then publish the pid bits
    to the observing test.
    """

  pub fn dispatch(_child_id :: Atom) -> Pid {
    child = Process.spawn_link(&Server.SupervisedTest.Counter.zap_server_entry/0)
    _config_sent = Process.send((Pid.of(child.raw) :: Pid(i64)), 0)
    _published = Process.send(:sup_observer, child.raw)
    child
  }

  @doc = """
    The sacrificial client: requests the poison pill and exits with
    the server's abort reason (`Server.request`'s mid-death failure
    surface) — observed by the test through its monitor.
    """

  pub fn crasher_entry() -> Nil {
    counter_bits = Process.receive_raw(u64)
    target = (Pid.of(counter_bits) :: Pid(Call(i64)))
    _never = (Server.request(target, -2) :: i64)
    nil
  }

  @doc = """
    End-of-case hygiene: kill the supervisor (the link cascade takes
    the counter down with it), park so the teardown runs, then
    release the observer name for sibling tests.
    """

  fn cleanup(sup :: Pid) -> Nil {
    _killed = Process.kill(sup)
    _parked = receive Atom { _ -> :message after 20 -> :waited }
    _released = Process.unregister(:sup_observer)
    nil
  }
}
