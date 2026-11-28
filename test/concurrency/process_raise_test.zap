@doc = """
  P0-01 CP1a cells P1-P4, P7-P9 and P11 (spec section 7.4): an error that
  reaches a process entry unhandled ends ONLY that process.

  A raise that no `try` catches propagates to the process entry, where the
  process terminus detaches the raise record, renders the report through
  the Zap reporting policy and exits the process abnormally. Assumed
  decisions (the user's answers are pending; the spec's recommended options
  are encoded): Q2 the exit reason is the error's kind atom (a reserved
  reason is reported as `:raised`); Q5 `after` does not run on a terminated
  process; Q7 a raise escaping a `Process.blocking` entry is a compile
  error, while a raise rescued INSIDE one is ordinary control flow.

  Red at the P0-01 base, and why (owner checkpoint in brackets):

    - A raising spawn entry does not compile: the spawn trampoline discards
      the entry's `anyerror!T` (threat T7) [CP6].
    - Even with that fixed, an unhandled raise ends the whole image through
      `abortProcess(1)` (T6) [CP6 entry terminus over the CP2 record].
    - P7: the raise slots were per OS thread, so another process on the same
      core could observe and release a pending box (T5) [CP2 record + CP6].
    - P11: a raise inside a `Process.blocking` entry had no current process
      to hold its record on the pool thread [CP2 blocking publication, CP6].

  Blocked at the base: a program with a `pub error` does not compile there
  (CD-16 `ProtocolBoxVTableHeader` mismatch; the stale
  `Kernel.abort_recoverable_raise__0` symbol, Lane A queue item 1), so every
  cell reads as compile-blocked until those land. The classified-fault
  cells (P5, P6, P10) live in `process_fault_test.zap` so this file's
  compile failure cannot hide them.
  """

@code Z7571
pub error ProcessRaiseDenied {}

@code Z7572
pub error ProcessRaiseOwnError {}

@code Z7573
pub error ProcessRaiseYieldingError {
  pub fn message(self :: ProcessRaiseYieldingError) -> String {
    # Park inside Error.message long enough for a sibling to run on this core.
    _parked = receive Atom {
      :never -> :never
    after
      50 -> :resumed
    }
    "A's message, produced after yielding"
  }
}

@code Z7574
pub error ProcessRaiseMessageRaises {
  pub fn message(self :: ProcessRaiseMessageRaises) -> String raises ProcessRaiseDenied {
    raise %ProcessRaiseDenied{message: "the message itself raised"}
  }
}

pub struct Concurrency.ProcessRaiseTest {
  use Zest.Case

  describe("P1: a child's unhandled raise") {
    test("ends only the child; the monitor sees DOWN with the error's kind") {
      child = Process.spawn(&Concurrency.ProcessRaiseTest.raising_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)
      _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)

      reason = Process.await_signal()
      assert(reason == :process_raise_denied)
      assert(Process.last_signal_kind() == 2)
      assert(Process.last_signal_from().raw == child.raw)
    }
  }

  describe("P2: a trapping parent") {
    test("receives EXIT with the error's kind and keeps running") {
      _trap = Process.trap_exit(true)
      child = Process.spawn(&Concurrency.ProcessRaiseTest.raising_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _linked = Process.link(child)
      _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)

      reason = Process.await_signal()
      assert(reason == :process_raise_denied)
      assert(Process.last_signal_kind() == 1)
      _untrap = Process.trap_exit(false)
    }
  }

  describe("P3: a non-trapping linked pair under a monitoring grandparent") {
    test("both die and the grandparent sees both DOWNs") {
      partner = Process.spawn(&Concurrency.ProcessRaiseTest.linked_partner_entry/0)
      _partner_channel = Process.send(partner, Process.self())
      _partner_ready = receive Atom { :ready -> :ready }
      raiser = Process.spawn(&Concurrency.ProcessRaiseTest.raising_entry/0)
      _raiser_channel = Process.send(raiser, Process.self())
      _raiser_ready = receive Atom { :ready -> :ready }
      _link_order = Process.send((Pid.of(partner.raw) :: Pid(u64)), raiser.raw)
      _linked = receive Atom { :linked -> :linked }
      _partner_ref = Process.monitor(partner)
      _raiser_ref = Process.monitor(raiser)
      _go = Process.send((Pid.of(raiser.raw) :: Pid(Atom)), :go)

      first = Process.await_signal()
      second = Process.await_signal()
      assert(first == :process_raise_denied)
      assert(second == :process_raise_denied)
    }
  }

  describe("P4: supervision") {
    test("a supervisor restarts a child that raises") {
      assert(Process.register(:p4_observer))
      supervisor = Supervisor.start(&Concurrency.ProcessRaiseTest.p4_supervisor/0)
      _started = receive Atom { :p4_raiser -> :p4_raiser }
      first = Process.whereis(:p4_raiser)
      _go = Process.send((Pid.of(first.raw) :: Pid(Atom)), :go)
      _restarted = receive Atom { :p4_raiser -> :p4_raiser }
      second = Process.whereis(:p4_raiser)
      assert(second.raw != 0)
      assert(second.raw != first.raw)
      _kill = Process.kill(supervisor)
      _park = receive Atom { _ -> :message after 20 -> :timeout }
      _unregistered = Process.unregister(:p4_observer)
    }
  }

  describe("P7: raise, yield, cleanup, survival") {
    test("a sibling never observes a raise pending in another process") {
      raiser = Process.spawn(&Concurrency.ProcessRaiseTest.yielding_raiser_entry/0)
      _ref = Process.monitor(raiser)
      observer = Process.spawn(&Concurrency.ProcessRaiseTest.observer_entry/0)
      _observer_channel = Process.send((Pid.of(observer.raw) :: Pid(u64)), Process.self().raw)

      normal_edge = receive Atom { value -> value }
      own_kind = receive Atom { value -> value }
      raiser_reason = Process.await_signal()
      assert(normal_edge == :normal)
      assert(own_kind == :process_raise_own_error)
      assert(raiser_reason == :process_raise_yielding_error)
    }
  }

  describe("P8: reclamation") {
    test("a raising child that holds a socket and a blob: the peer sees EOF and no blob survives") {
      blob_base = Blob.live_count()
      case Socket.listen(Socket.Address.loopback(0), 8) {
        Result.Error(_error) -> assert(false)
        Result.Ok(listener) ->
          {
            port = Socket.Listener.local_port(listener)
            child = Process.spawn(&Concurrency.ProcessRaiseTest.socket_holder_entry/0)
            _channel = Process.send(child, Process.self())
            _port = Process.send((Pid.of(child.raw) :: Pid(i64)), port)
            _ready = receive Atom { :ready -> :ready }
            _ref = Process.monitor(child)
            case Socket.accept(listener, 5000) {
              Result.Error(_accept_error) -> assert(false)
              Result.Ok(peer) ->
                {
                  _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)
                  reason = Process.await_signal()
                  assert(reason == :process_raise_denied)
                  eof = case Socket.recv(peer, 1, 5000) {
                    Socket.Recv.Closed -> true
                    _ -> false
                  }
                  assert(eof)
                  _closed_peer = Socket.close(peer)
                }
            }
            _closed_listener = Socket.Listener.close(listener)
            assert(Blob.live_count() == blob_base)
          }
      }
    }
  }

  describe("P9: a raising Error.message during the terminus") {
    test("the child still exits process-locally with its kind") {
      child = Process.spawn(&Concurrency.ProcessRaiseTest.message_raising_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)
      _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)

      reason = Process.await_signal()
      assert(reason == :process_raise_message_raises)
    }
  }

  describe("P11: a raise rescued inside a Process.blocking entry") {
    test("is ordinary control flow on the blocking pool thread") {
      result = Process.blocking(&Concurrency.ProcessRaiseTest.blocking_rescue_entry/0)
      assert(result == 7)
    }
  }

  @doc = """
    Child for P1-P3: take the parent's pid, report ready, wait for the go,
    then raise an error nothing rescues.
    """

  pub fn raising_entry() -> Nil raises ProcessRaiseDenied {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _ready = Process.send(parent, :ready)
    _go = receive Atom { :go -> :go }
    raise %ProcessRaiseDenied{message: "the child raised"}
  }

  @doc = """
    Partner for P3: take the grandparent's pid, report ready, link to the
    raiser whose pid arrives next, confirm, then block.
    """

  pub fn linked_partner_entry() -> Nil {
    grandparent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _ready = Process.send(grandparent, :ready)
    raiser = Process.receive_raw(u64)
    _linked = Process.link((Pid.of(raiser) :: Pid(Atom)))
    _confirmed = Process.send(grandparent, :linked)
    _block = receive Atom { :never -> :never }
    nil
  }

  @doc = """
    The P4 supervisor: one worker, one_for_one, restarted on abnormal exit.
    """

  pub fn p4_supervisor() -> Nil {
    state = Supervisor.init([Supervisor.worker(:p4_raiser)], Supervisor.options(:one_for_one, 9, 5000))
    Concurrency.ProcessRaiseTest.p4_loop(state)
  }

  @doc = """
    The P4 supervisor loop: start the worker on demand, otherwise keep
    supervising.
    """

  pub fn p4_loop(state :: Supervisor.State) -> Nil {
    current = Supervisor.step(state)
    case current.action {
      :start ->
        Concurrency.ProcessRaiseTest.p4_loop(Supervisor.installed(current.state, current.child_id, Concurrency.ProcessRaiseTest.p4_start_raiser()))
      :stop ->
        Process.exit_with(current.reason)
      _ ->
        Concurrency.ProcessRaiseTest.p4_loop(current.state)
    }
  }

  @doc = """
    Start (or restart) the P4 worker and tell the observer once it is ready.
    """

  pub fn p4_start_raiser() -> Pid {
    child = Process.spawn_link(&Concurrency.ProcessRaiseTest.p4_raiser_entry/0)
    _channel = Process.send(child, Process.self())
    _ready = receive Atom { :ready -> :ready }
    _notified = Process.send((Pid.of(Process.whereis(:p4_observer).raw) :: Pid(Atom)), :p4_raiser)
    child
  }

  @doc = """
    The P4 worker: register, report ready to the supervisor, wait for the
    go, then raise.
    """

  pub fn p4_raiser_entry() -> Nil raises ProcessRaiseDenied {
    supervisor = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _registered = Process.register(:p4_raiser)
    _ready = Process.send(supervisor, :ready)
    _go = receive Atom { :go -> :go }
    raise %ProcessRaiseDenied{message: "the supervised child raised"}
  }

  @doc = """
    Raiser for P7: its error's `message/1` yields, so a sibling runs on the
    same core while the raise is pending.
    """

  pub fn yielding_raiser_entry() -> Nil raises ProcessRaiseYieldingError {
    raise %ProcessRaiseYieldingError{message: "A raised"}
  }

  @doc = """
    Observer for P7: a `try` that raises nothing must take its normal edge,
    and a `try` around its own raise must rescue its own kind.
    """

  pub fn observer_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    normal_edge = try {
      :normal
    } rescue {
      _ -> :stolen
    }
    _first = Process.send(parent, normal_edge)
    own_kind = try {
      Concurrency.ProcessRaiseTest.own_error_callee()
    } rescue {
      e -> Error.kind(e)
    }
    _second = Process.send(parent, own_kind)
    nil
  }

  @doc = """
    The P7 observer's own raising callee.
    """

  pub fn own_error_callee() -> Atom raises ProcessRaiseOwnError {
    raise %ProcessRaiseOwnError{message: "the observer's own error"}
  }

  @doc = """
    Child for P8: connect to the parent's listener, hold the socket and a
    blob, report ready, wait for the go, then raise.
    """

  pub fn socket_holder_entry() -> Nil raises ProcessRaiseDenied {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    port = Process.receive_raw(i64)
    _held_blob = Blob.new("held by a raising child")
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_error) -> nil
      Result.Ok(_client) ->
        {
          _ready = Process.send(parent, :ready)
          _go = receive Atom { :go -> :go }
          raise %ProcessRaiseDenied{message: "the socket holder raised"}
        }
    }
  }

  @doc = """
    Child for P9: its error's `message/1` itself raises while the terminus
    renders the report.
    """

  pub fn message_raising_entry() -> Nil raises ProcessRaiseMessageRaises {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _ready = Process.send(parent, :ready)
    _go = receive Atom { :go -> :go }
    raise %ProcessRaiseMessageRaises{message: "unused"}
  }

  @doc = """
    Blocking entry for P11: rescue a raising callee on the pool thread.
    """

  pub fn blocking_rescue_entry() -> i64 {
    try {
      Concurrency.ProcessRaiseTest.denying_callee()
    } rescue {
      _ -> 7
    }
  }

  @doc = """
    A callee that always raises.
    """

  pub fn denying_callee() -> i64 raises ProcessRaiseDenied {
    raise %ProcessRaiseDenied{message: "denied on the blocking pool"}
  }
}
