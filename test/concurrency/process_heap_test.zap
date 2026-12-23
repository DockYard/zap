@doc = """
  Every process allocates from its own heap, wherever it runs.

  A process that waits for a message may continue on another scheduler core.
  What it allocates there must still land in its own heap. Each of the
  sixty-four collectors below keeps every value it receives in a list that it
  adds to after each wait. A list that lands in another process's heap is
  freed or overwritten along with it, so the totals come back wrong or the run
  crashes.

  The defect behind issue #445 needs `-Doptimize=ReleaseFast` to show here:
  the compiler has to keep the address of the current heap across a wait.
  `fiber_context.zig` checks the same property in every mode.
  """

pub struct Concurrency.ProcessHeapTest {
  use Zest.Case

  describe("processes that allocate between messages") {
    test("each keeps its own list across waits and scheduler cores") {
      collectors = spawn_collectors(64, ([] :: [Pid]))
      _sent = feed_collectors(collectors, 400)
      assert(count_right_totals(64, 0) == 64)
    }
  }

  # -- the parent (runs in the test/root process) -----------------------------

  fn spawn_collectors(0 :: i64, collectors :: [Pid]) -> [Pid] {
    collectors
  }

  fn spawn_collectors(remaining :: i64, collectors :: [Pid]) -> [Pid] {
    collector = Process.spawn(&Concurrency.ProcessHeapTest.collector_entry/0)
    _channel = Process.send(collector, Process.self())
    spawn_collectors(remaining - 1, [collector | collectors])
  }

  # Sends `value`, `value - 1`, ..., 1 to every collector, one round per value.
  fn feed_collectors(_collectors :: [Pid], 0 :: i64) -> i64 {
    0
  }

  fn feed_collectors(collectors :: [Pid], value :: i64) -> i64 {
    _round = send_to_each(collectors, value)
    feed_collectors(collectors, value - 1)
  }

  fn send_to_each([] :: [Pid], value :: i64) -> i64 {
    value
  }

  fn send_to_each([collector | rest] :: [Pid], value :: i64) -> i64 {
    _sent = Process.send((Pid.of(collector.raw) :: Pid(i64)), value)
    send_to_each(rest, value)
  }

  fn count_right_totals(0 :: i64, right :: i64) -> i64 {
    right
  }

  fn count_right_totals(remaining :: i64, right :: i64) -> i64 {
    # 1 + 2 + ... + 400
    case Process.receive_raw(i64) == 80200 {
      true -> count_right_totals(remaining - 1, right + 1)
      false -> count_right_totals(remaining - 1, right)
    }
  }

  # -- a collector (first receives the parent's pid as its reply channel) -----

  # Keeps the next 400 values in a list, then replies with their sum.
  pub fn collector_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    _sent = Process.send(parent, collect_and_sum(400, ([] :: [i64])))
    nil
  }

  fn collect_and_sum(0 :: i64, values :: [i64]) -> i64 {
    sum_values(values, 0)
  }

  fn collect_and_sum(remaining :: i64, values :: [i64]) -> i64 {
    value = Process.receive_raw(i64)
    collect_and_sum(remaining - 1, [value | values])
  }

  fn sum_values([] :: [i64], total :: i64) -> i64 {
    total
  }

  fn sum_values([value | rest] :: [i64], total :: i64) -> i64 {
    sum_values(rest, total + value)
  }
}
