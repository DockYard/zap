@doc = """
  P0-01 CP1a cells P5, P6 and P10 (spec section 7.4, CD-05 folded into
  P0-01): a classified fault in a child process ends ONLY that process.

  A failed `case` match, an explicit `panic` and a receive kind or shape fault are
  classified faults (assumed decision Q1: they are not rescuable). In a
  non-root process each one renders its report and then exits the process
  abnormally with the fault's kind atom as the reason, through the same
  teardown an exit signal uses: monitors see one `DOWN`, a trapping linked
  parent sees one `EXIT`, every resource the child held is reclaimed, and the
  rest of the program keeps running.

  Red at the P0-01 base: every one of these sinks ends the whole image
  (`abortProcess(1)` for `match_error`/`panic`, a Zig `@panic` for the
  receive kind fault), so the suite dies at the first cell [CP2].

  These cells raise nothing, so they compile at the base. The raise-driven
  process cells live in `process_raise_test.zap`, so that its compile
  failure at the base cannot hide these.
  """

pub struct Concurrency.ProcessFaultTest {
  use Zest.Case

  describe("P5: a match_error in a child") {
    test("ends only the child; the monitor sees DOWN :match_error") {
      child = Process.spawn(&Concurrency.ProcessFaultTest.match_error_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)
      _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)

      reason = Process.await_signal()
      assert(reason == :match_error)
      assert(Process.last_signal_kind() == 2)
      assert(Process.last_signal_from().raw == child.raw)
    }

    test("a trapping linked parent receives EXIT :match_error and keeps running") {
      _trap = Process.trap_exit(true)
      child = Process.spawn(&Concurrency.ProcessFaultTest.match_error_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _linked = Process.link(child)
      _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)

      reason = Process.await_signal()
      assert(reason == :match_error)
      assert(Process.last_signal_kind() == 1)
      assert(Process.last_signal_from().raw == child.raw)
      _untrap = Process.trap_exit(false)
    }

    test("a sibling of the faulted child keeps serving") {
      sibling = Process.spawn(&Concurrency.ProcessFaultTest.echo_entry/0)
      _sibling_channel = Process.send(sibling, Process.self())
      child = Process.spawn(&Concurrency.ProcessFaultTest.match_error_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)
      _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)
      _reason = Process.await_signal()

      _ping = Process.send((Pid.of(sibling.raw) :: Pid(i64)), 41)
      reply = Process.receive_raw(i64)
      assert(reply == 42)
    }
  }

  describe("P6: a panic in a child") {
    test("ends only the child; the monitor sees DOWN :runtime_error") {
      child = Process.spawn(&Concurrency.ProcessFaultTest.panic_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)
      _go = Process.send((Pid.of(child.raw) :: Pid(Atom)), :go)

      reason = Process.await_signal()
      assert(reason == :runtime_error)
      assert(Process.last_signal_kind() == 2)
    }
  }

  describe("P10: a receive kind fault in a child") {
    test("a Blob at a [i64] receive ends only the child and reclaims the flight once") {
      base = Blob.live_count()
      child = Process.spawn(&Concurrency.ProcessFaultTest.list_receiver_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)

      blob = Blob.new("a blob is not a list of integers")
      _sent = Process.send_move((Pid.of(child.raw) :: Pid(Blob)), blob)

      reason = Process.await_signal()
      assert(reason == :runtime_error)
      assert(Process.last_signal_kind() == 2)
      # The child faulted while holding the flight's envelope; its teardown
      # reclaimed the flight through the PCB's envelope custody, exactly once.
      assert(Blob.live_count() == base)
    }

    test("a copied payload that does not decode as the receive type ends only the child") {
      child = Process.spawn(&Concurrency.ProcessFaultTest.list_receiver_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)

      # An `i64` reaches a `[i64]` receive through a retyped pid: eight
      # copied bytes that are not a serialized list.
      _sent = Process.send((Pid.of(child.raw) :: Pid(i64)), 7)

      reason = Process.await_signal()
      assert(reason == :runtime_error)
      assert(Process.last_signal_kind() == 2)
      assert(Process.last_signal_from().raw == child.raw)
    }

    test("a moved region whose cell header does not match the receive layout ends only the child") {
      child = Process.spawn(&Concurrency.ProcessFaultTest.list_receiver_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)

      # A `[i32]` of 2000 elements (8000 bytes, above the 4 KiB slab
      # ceiling, so page-backed) moves as a region and reaches the child's
      # `[i64]` receive through a retyped pid in the same relocation domain:
      # the cell's header does not reproduce the region's length under the
      # `[i64]` layout.
      narrow = List.new_filled(2000, 7 :: i32)
      moves_before = RuntimeInfo.region_move_send_count()
      adopts_before = RuntimeInfo.region_move_adopt_count()
      _sent = Process.send_move((Pid.of(child.raw) :: Pid([i32])), narrow)
      assert(RuntimeInfo.region_move_send_count() == moves_before + 1)

      reason = Process.await_signal()
      assert(reason == :runtime_error)
      assert(Process.last_signal_kind() == 2)
      assert(Process.last_signal_from().raw == child.raw)
      # The fault came before the adopt: the child never linked the region
      # into its heap (the teardown reclaimed it through its witness).
      assert(RuntimeInfo.region_move_adopt_count() == adopts_before)
    }

    test("a receive_raw whose payload size differs from the receive type ends only the child") {
      child = Process.spawn(&Concurrency.ProcessFaultTest.raw_integer_receiver_entry/0)
      _channel = Process.send(child, Process.self())
      _ready = receive Atom { :ready -> :ready }
      _ref = Process.monitor(child)

      # An `Atom` (four bytes) reaches an `i64` raw receive through a
      # retyped pid.
      _sent = Process.send((Pid.of(child.raw) :: Pid(Atom)), :not_an_integer)

      reason = Process.await_signal()
      assert(reason == :runtime_error)
      assert(Process.last_signal_kind() == 2)
      assert(Process.last_signal_from().raw == child.raw)
    }
  }

  @doc = """
    Child for P5: take the parent's pid, report ready, wait for the go,
    then run a `case` that matches none of its clauses.
    """

  pub fn match_error_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _ready = Process.send(parent, :ready)
    _go = receive Atom { :go -> :go }
    _never = Concurrency.ProcessFaultTest.classify(99)
    _after = Process.send(parent, :continued_after_match_error)
    nil
  }

  @doc = """
    A two-clause classifier; any other value is a `match_error`.
    """

  pub fn classify(value :: i64) -> Atom {
    case value {
      1 -> :one
      2 -> :two
    }
  }

  @doc = """
    Child for P6: take the parent's pid, report ready, wait for the go,
    then `panic`.
    """

  pub fn panic_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _ready = Process.send(parent, :ready)
    _go = receive Atom { :go -> :go }
    panic("the child panicked")
  }

  @doc = """
    Child for P10: take the parent's pid, report ready, then receive a
    `[i64]` (the parent sends a moved Blob instead).
    """

  pub fn list_receiver_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _ready = Process.send(parent, :ready)
    received = receive [i64] {
      list -> list
    }
    _after = Process.send(parent, :continued_after_kind_fault)
    _length = List.length(received)
    nil
  }

  @doc = """
    Child for the raw receive size fault: take the parent's pid, report
    ready, then raw-receive an `i64` (the parent sends an `Atom` instead).
    """

  pub fn raw_integer_receiver_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _ready = Process.send(parent, :ready)
    value = Process.receive_raw(i64)
    _after = Process.send(parent, :continued_after_size_fault)
    _successor = value + 1
    nil
  }

  @doc = """
    Sibling for P5: take the parent's pid, then answer one integer with its
    successor.
    """

  pub fn echo_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    value = Process.receive_raw(i64)
    _reply = Process.send(parent, value + 1)
    nil
  }
}
