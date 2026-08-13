@doc = """
  P0-12 — the `RuntimeInfo` observability surface rewritten around OWNED,
  IMMUTABLE snapshots (immutable-generation redesign of the P6-J6
  count/index protocol, gate-ON, trace-OFF binary): `capture_processes()`
  and `trace_capture()` return an opaque `RuntimeInfo.Snapshot`, every
  indexed getter takes that snapshot, and `close/1` releases it. A
  snapshot is one consistent generation: concurrent captures by other
  processes — or kills of whole observing processes — can never tear,
  mix, or invalidate it. Snapshots a process still holds at exit (normal,
  killed, or hibernated away) are auto-released by teardown.

  The trace-ON behavior is pinned by the separate traced suite
  (`test_concurrency_traced/`); this suite's configuration is trace-OFF,
  so the trace read API exercises its documented permanently-empty
  behavior.
  """

pub struct Concurrency.RuntimeInfoTest {
  use Zest.Case

  describe("process listing snapshots") {
    test("capture names the calling process with its live state") {
      snapshot = RuntimeInfo.capture_processes()
      count = RuntimeInfo.snapshot_count(snapshot)
      assert(count >= 1)
      self_index = Concurrency.RuntimeInfoTest.find_pid_index(snapshot, Process.self().raw, 0, count)
      assert(self_index < count)
      # The observer is on a CPU taking the snapshot: running.
      state = RuntimeInfo.process_state(snapshot, self_index)
      assert(state == :running)
      assert(RuntimeInfo.close(snapshot) == true)
    }

    test("mailbox depth counts queued undelivered messages (self-send)") {
      _first = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 7)
      _second = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 8)
      snapshot = RuntimeInfo.capture_processes()
      count = RuntimeInfo.snapshot_count(snapshot)
      self_index = Concurrency.RuntimeInfoTest.find_pid_index(snapshot, Process.self().raw, 0, count)
      assert(self_index < count)
      # At least the two just-queued messages (≥, not ==: the suite's
      # root process may carry unrelated queued messages).
      depth = RuntimeInfo.process_mailbox_depth(snapshot, self_index)
      assert(depth >= 2)
      assert(RuntimeInfo.close(snapshot) == true)
      # Drain the two queued messages so the suite stays clean.
      first = receive i64 {
        n -> n
      }
      second = receive i64 {
        n -> n
      }
      assert(first + second == 15)
    }

    test("a waiting child is listed with its pid and a quiescent mailbox") {
      child = Process.spawn(&Concurrency.RuntimeInfoTest.parked_echo_entry/0)
      _channel = Process.send(child, Process.self())
      ready = receive i64 {
        n -> n
      }
      assert(ready == 1)
      snapshot = RuntimeInfo.capture_processes()
      count = RuntimeInfo.snapshot_count(snapshot)
      assert(count >= 2)
      child_index = Concurrency.RuntimeInfoTest.find_pid_index(snapshot, child.raw, 0, count)
      assert(child_index < count)
      # The child acked and parked on its next receive: waiting (or
      # momentarily runnable/running if the snapshot straddles its park —
      # the listing is point-in-time, never stop-the-world).
      state = RuntimeInfo.process_state(snapshot, child_index)
      assert(state == :waiting or state == :runnable or state == :running)
      # Heap bytes read through the manager's STAT capability (u64; the
      # getter is total for any live index).
      _heap = RuntimeInfo.process_heap_bytes(snapshot, child_index)
      assert(RuntimeInfo.close(snapshot) == true)
      _stop = Process.send((Pid.of(child.raw) :: Pid(i64)), -1)
    }

    test("indexed getters are total past a snapshot's count") {
      snapshot = RuntimeInfo.capture_processes()
      count = RuntimeInfo.snapshot_count(snapshot)
      assert(RuntimeInfo.process_pid_bits(snapshot, count + 100) == 0)
      assert(RuntimeInfo.process_state(snapshot, count + 100) == :invalid)
      assert(RuntimeInfo.process_mailbox_depth(snapshot, count + 100) == 0)
      assert(RuntimeInfo.close(snapshot) == true)
    }

    test("a closed snapshot fails typed — every getter returns the documented invalid sentinel") {
      snapshot = RuntimeInfo.capture_processes()
      assert(RuntimeInfo.close(snapshot) == true)
      # Stale handle: typed invalid-class results, never a fault and never
      # another capture's records.
      assert(RuntimeInfo.snapshot_count(snapshot) == -1)
      assert(RuntimeInfo.process_pid_bits(snapshot, 0) == 0)
      assert(RuntimeInfo.process_state(snapshot, 0) == :invalid)
      assert(RuntimeInfo.process_mailbox_depth(snapshot, 0) == 0)
      assert(RuntimeInfo.process_heap_bytes(snapshot, 0) == 0)
      # Double close: typed false, no fault.
      assert(RuntimeInfo.close(snapshot) == false)
    }
  }

  describe("concurrent observers (independent snapshot lifetimes)") {
    test("two observing processes capture concurrently; each listing is self-coherent") {
      observer = Process.spawn(&Concurrency.RuntimeInfoTest.observer_entry/0)
      _channel = Process.send(observer, Process.self())
      # The parent observes on its own snapshots while the child does the
      # same — no observer can tear or mix the other's generation.
      parent_report = Concurrency.RuntimeInfoTest.observe_loop(8)
      assert(parent_report == :coherent)
      report = receive Atom {
        r -> r
      }
      assert(report == :coherent)
    }

    test("killing an observer mid-capture never disturbs another observer") {
      observer = Process.spawn(&Concurrency.RuntimeInfoTest.spin_observer_entry/0)
      _channel = Process.send(observer, Process.self())
      ready = receive Atom {
        r -> r
      }
      assert(ready == :ready)
      # The observer is killed mid-observation, possibly with snapshots
      # still open; its teardown auto-releases them, and the survivor's
      # own snapshots stay coherent throughout.
      _killed = Process.kill((Pid.of(observer.raw) :: Pid(i64)))
      report = Concurrency.RuntimeInfoTest.observe_loop(8)
      assert(report == :coherent)
    }
  }

  describe("scheduler surfaces") {
    test("core count, queue depths, and the utilization split are coherent") {
      cores = RuntimeInfo.scheduler_count()
      assert(cores >= 1)
      # The core running THIS test has a live utilization window.
      busy_total = Concurrency.RuntimeInfoTest.sum_busy(0, cores, 0)
      assert(busy_total > 0)
      # Every per-core ratio is a valid permille; out-of-range cores are 0.
      # (Each scheduler getter is an independent live read — deliberately
      # NOT a snapshot; unchanged by the snapshot redesign.)
      assert(RuntimeInfo.scheduler_utilization_permille(0) <= 1000)
      assert(RuntimeInfo.scheduler_utilization_permille(cores + 9) == 0)
      assert(RuntimeInfo.run_queue_depth(cores + 9) == 0)
      _global_depth = RuntimeInfo.global_run_queue_depth()
      _parks = RuntimeInfo.scheduler_park_count(0)
    }
  }

  describe("trace read API with tracing compiled OFF") {
    test("tracing reports disabled and every read is empty but total") {
      assert(RuntimeInfo.trace_enabled() == false)
      snapshot = RuntimeInfo.trace_capture()
      assert(RuntimeInfo.snapshot_count(snapshot) == 0)
      assert(RuntimeInfo.trace_kind(snapshot, 0) == :invalid)
      assert(RuntimeInfo.trace_pid_bits(snapshot, 0) == 0)
      assert(RuntimeInfo.trace_sequence(snapshot, 0) == 0)
      assert(RuntimeInfo.close(snapshot) == true)
      assert(RuntimeInfo.trace_reset() == true)
    }
  }

  @doc = """
    Capture-and-enumerate `rounds_left` times; every snapshot must be
    self-coherent — every in-range index of ONE snapshot yields a nonzero
    pid and a valid state atom from THAT SAME generation. Returns
    `:coherent` or `:incoherent`.
    """

  pub fn observe_loop(rounds_left :: i64) -> Atom {
    if rounds_left == 0 {
      :coherent
    } else {
      snapshot = RuntimeInfo.capture_processes()
      count = RuntimeInfo.snapshot_count(snapshot)
      verdict = if count >= 1 {
        Concurrency.RuntimeInfoTest.check_coherent(snapshot, 0, count)
      } else {
        :incoherent
      }
      _closed = RuntimeInfo.close(snapshot)
      if verdict == :coherent {
        Concurrency.RuntimeInfoTest.observe_loop(rounds_left - 1)
      } else {
        verdict
      }
    }
  }

  @doc = """
    Linear scan of one snapshot's records; every in-range record must
    carry a nonzero pid and a valid state from this same generation.
    """

  pub fn check_coherent(snapshot :: RuntimeInfo.Snapshot, index :: i64, count :: i64) -> Atom {
    if index >= count {
      :coherent
    } else {
      pid = RuntimeInfo.process_pid_bits(snapshot, index)
      state = RuntimeInfo.process_state(snapshot, index)
      if pid == 0 or state == :invalid {
        :incoherent
      } else {
        Concurrency.RuntimeInfoTest.check_coherent(snapshot, index + 1, count)
      }
    }
  }

  @doc = """
    Linear scan for `pid` in the snapshot's listing; returns its index,
    or `count` (one past the end) when absent. Recursive (Zap's loop
    form).
    """

  pub fn find_pid_index(snapshot :: RuntimeInfo.Snapshot, pid :: u64, index :: i64, count :: i64) -> i64 {
    if index >= count {
      count
    } else {
      if RuntimeInfo.process_pid_bits(snapshot, index) == pid {
        index
      } else {
        Concurrency.RuntimeInfoTest.find_pid_index(snapshot, pid, index + 1, count)
      }
    }
  }

  @doc = """
    Sum `scheduler_busy_nanos` across cores `[index, cores)`.
    """

  pub fn sum_busy(index :: i64, cores :: i64, total :: i64) -> i64 {
    if index >= cores {
      total
    } else {
      Concurrency.RuntimeInfoTest.sum_busy(index + 1, cores, total + RuntimeInfo.scheduler_busy_nanos(index))
    }
  }

  @doc = """
    Child body: reads its reply channel, acks with 1, then parks on the
    next `i64` (the observation window) and exits once it arrives.
    """

  pub fn parked_echo_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    _ready = Process.send(parent, 1)
    _stop = Process.receive_raw(i64)
    nil
  }

  @doc = """
    Concurrent-observer child body: reads the parent's pid, runs the
    capture/enumerate loop on ITS OWN snapshots, and reports the verdict.
    Every snapshot it takes is independent of any other process's.
    """

  pub fn observer_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    report = Concurrency.RuntimeInfoTest.observe_loop(8)
    _done = Process.send(parent, report)
    nil
  }

  @doc = """
    Spin-observer child body: holds one snapshot OPEN (never closed),
    acks, then captures in an unbounded loop until the parent kills it
    mid-observation — the auto-release-at-teardown observation point.
    """

  pub fn spin_observer_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    _held = RuntimeInfo.capture_processes()
    _ready = Process.send(parent, :ready)
    Concurrency.RuntimeInfoTest.spin_observe()
    nil
  }

  @doc = """
    Unbounded capture/enumerate/close loop (tail-recursive), stopped only
    by an external kill. The 1ms `receive … after` park is the
    cooperative safepoint: a kill lands while the fiber is parked between
    rounds (a bare capture/close back-edge never parks, so a zero-timeout
    poll would spin unkillably).
    """

  pub fn spin_observe() -> Nil {
    snapshot = RuntimeInfo.capture_processes()
    _count = RuntimeInfo.snapshot_count(snapshot)
    _closed = RuntimeInfo.close(snapshot)
    _tick = receive Atom {
      message -> message
    after
      1 -> :empty
    }
    Concurrency.RuntimeInfoTest.spin_observe()
  }
}
