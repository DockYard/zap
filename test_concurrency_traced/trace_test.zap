@doc = """
  P6-J6 (plan item 6.5) + P0-12 (immutable snapshot generations) — the
  message-flow trace ring in a gate-ON, TRACE-ON binary
  (`runtime_tracing: true`, this suite's manifest): the ring records the
  spawn → send → receive → exit lifecycle IN ORDER with correct pids,
  `trace_enabled()` reports the compiled-in gate, and reset restarts the
  window. Trace captures are OWNED, IMMUTABLE `RuntimeInfo.Snapshot`s:
  every getter takes `(snapshot, index)` and reads exactly that
  generation; `close/1` releases it. The trace-OFF behavior (empty,
  total reads) is pinned by the main gate suite
  (`test_concurrency/runtime_info_test.zap`).
  """

pub struct TestConcurrencyTraced.TraceTest {
  use Zest.Case

  describe("message-flow trace ring") {
    test("tracing reports enabled") {
      assert(RuntimeInfo.trace_enabled() == true)
    }

    test("spawn, send, receive, and exit are captured in order with correct pids") {
      _reset = RuntimeInfo.trace_reset()

      child = Process.spawn(&TestConcurrencyTraced.TraceTest.echo_once_entry/0)
      _channel = Process.send(child, Process.self())
      _work = Process.send((Pid.of(child.raw) :: Pid(i64)), 41)
      echoed = receive i64 {
        n -> n
      }
      assert(echoed == 42)

      # The child replied and exits; its teardown finishes asynchronously
      # on its core — poll until the exit event lands in the ring.
      snapshot = TestConcurrencyTraced.TraceTest.capture_until_exit(child.raw, 200)
      count = RuntimeInfo.snapshot_count(snapshot)
      assert(count > 0)

      spawn_index = TestConcurrencyTraced.TraceTest.find_event(snapshot, :spawn, child.raw, 0, 0, count)
      send_index = TestConcurrencyTraced.TraceTest.find_event(snapshot, :send, Process.self().raw, child.raw, 0, count)
      receive_index = TestConcurrencyTraced.TraceTest.find_event(snapshot, :receive, child.raw, 0, 0, count)
      exit_index = TestConcurrencyTraced.TraceTest.find_event(snapshot, :exit, child.raw, 0, 0, count)
      reply_send_index = TestConcurrencyTraced.TraceTest.find_event(snapshot, :send, child.raw, Process.self().raw, 0, count)
      reply_receive_index = TestConcurrencyTraced.TraceTest.find_event(snapshot, :receive, Process.self().raw, 0, 0, count)

      # Every lifecycle event is present…
      assert(spawn_index < count)
      assert(send_index < count)
      assert(receive_index < count)
      assert(exit_index < count)
      assert(reply_send_index < count)
      assert(reply_receive_index < count)

      # …in causal order (captures are oldest-first, so index order IS
      # sequence order): the child is spawned before the parent's send is
      # recorded, the send before the child consumes it, the child's
      # reply-send before its exit.
      assert(spawn_index < send_index)
      assert(send_index < receive_index)
      assert(receive_index < reply_send_index)
      assert(reply_send_index < exit_index)

      # Sequence numbers are strictly increasing alongside the indexes.
      assert(RuntimeInfo.trace_sequence(snapshot, spawn_index) < RuntimeInfo.trace_sequence(snapshot, send_index))
      assert(RuntimeInfo.trace_sequence(snapshot, send_index) < RuntimeInfo.trace_sequence(snapshot, receive_index))
      assert(RuntimeInfo.trace_sequence(snapshot, receive_index) < RuntimeInfo.trace_sequence(snapshot, exit_index))

      # Detail codes: the send was delivered (0) and the exit normal (0).
      assert(RuntimeInfo.trace_detail(snapshot, send_index) == 0)
      assert(RuntimeInfo.trace_detail(snapshot, exit_index) == 0)
      assert(RuntimeInfo.close(snapshot) == true)
    }

    test("reset discards the retained window") {
      _reset = RuntimeInfo.trace_reset()
      snapshot = RuntimeInfo.trace_capture()
      count = RuntimeInfo.snapshot_count(snapshot)
      # At most this process's own just-emitted activity can trickle in
      # between reset and capture; the child lifecycle above is gone.
      assert(count <= 2)
      assert(RuntimeInfo.close(snapshot) == true)
    }
  }

  @doc = """
    Capture the ring, retrying (bounded) until an `:exit` event for
    `child` is present — the child's teardown races the parent's
    capture, and each retry parks 1 ms via `receive … after`. Returns
    the final snapshot (a fresh capture without the exit when the
    attempts run out — the caller's `find_event` assertions then fail
    loudly). Intermediate snapshots are closed before retrying so the
    poll never accumulates retained generations.
    """

  pub fn capture_until_exit(child :: u64, attempts_left :: i64) -> RuntimeInfo.Snapshot {
    snapshot = RuntimeInfo.trace_capture()
    count = RuntimeInfo.snapshot_count(snapshot)
    exit_index = TestConcurrencyTraced.TraceTest.find_event(snapshot, :exit, child, 0, 0, count)
    if exit_index < count {
      snapshot
    } else {
      _closed = RuntimeInfo.close(snapshot)
      if attempts_left == 0 {
        RuntimeInfo.trace_capture()
      } else {
        _pause = receive i64 {
          n -> n
        after
          1 -> 0
        }
        TestConcurrencyTraced.TraceTest.capture_until_exit(child, attempts_left - 1)
      }
    }
  }

  @doc = """
    Linear scan of one snapshot's events for the first event of `kind`
    with acting pid `pid` and — when `peer` is nonzero — counterparty
    `peer`. Returns its index, or `count` (one past the end) when
    absent.
    """

  pub fn find_event(snapshot :: RuntimeInfo.Snapshot, kind :: Atom, pid :: u64, peer :: u64, index :: i64, count :: i64) -> i64 {
    if index >= count {
      count
    } else {
      if RuntimeInfo.trace_kind(snapshot, index) == kind and RuntimeInfo.trace_pid_bits(snapshot, index) == pid and (peer == 0 or RuntimeInfo.trace_peer_bits(snapshot, index) == peer) {
        index
      } else {
        TestConcurrencyTraced.TraceTest.find_event(snapshot, kind, pid, peer, index + 1, count)
      }
    }
  }

  @doc = """
    Child body: reads its reply channel, receives one `i64`, replies
    with the value plus one, and exits normally.
    """

  pub fn echo_once_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    value = Process.receive_raw(i64)
    _reply = Process.send(parent, value + 1)
    nil
  }
}
