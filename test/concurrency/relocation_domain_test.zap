pub struct Concurrency.RelocationDomainTest {
  use Zest.Case

  # P1-PROG-03a (relocation-domain and manager-binding authority): the O(1)
  # region-move send re-parents a container block by pointer, which is sound
  # only when the receiver's manager writes the SAME block format as the
  # sender's — the same relocation domain. Every other receiver must get an
  # identical COPY (the `Process.send_move` contract). These are the
  # first-party guards the domain work must keep green: no relocation-
  # unadmitted manager (Tracking, Arena, GC) ever adopts a region, a forged
  # model claim never reaches a foreign heap, and same-domain ARC→ARC still
  # moves. The two-custom-manager cross-domain reds live in the script fixture
  # `script_fixtures/relocation_domain_proof/`.

  describe("send_move only relocates within one relocation domain") {
    test("ARC→Tracking: a LARGE flat List send_move copies and the Tracking child verifies every element") {
      child = Process.spawn(&Concurrency.RelocationDomainTest.list_verifier/0, Memory.Tracking)
      _channel = Process.send(child, Process.self())
      data = List.new_filled(1000, 42 :: i64)
      moves_before = RuntimeInfo.region_move_send_count()
      sent = Process.send_move((Pid.of(child.raw) :: Pid([i64])), data)
      verified = receive Bool {
        ok -> ok
      }
      assert(sent)
      assert(verified)
      # Tracking is not relocation-admitted: the value was copied, never moved.
      assert(RuntimeInfo.region_move_send_count() == moves_before)
    }

    test("Tracking→ARC: a LARGE flat Map send_move from a relocation-unadmitted sender copies") {
      moves_before = RuntimeInfo.region_move_send_count()
      producer = Process.spawn(&Concurrency.RelocationDomainTest.map_producer/0, Memory.Tracking)
      _channel = Process.send(producer, Process.self())
      received = receive %{i64 => i64} {
        got -> got
      }
      assert(Map.size(received) == 400)
      assert(Concurrency.RelocationDomainTest.verify_map(received, 400))
      assert(RuntimeInfo.region_move_send_count() == moves_before)
    }

    test("Arena→ARC: a LARGE flat Map send_move from a relocation-unadmitted sender copies") {
      moves_before = RuntimeInfo.region_move_send_count()
      producer = Process.spawn(&Concurrency.RelocationDomainTest.map_producer/0, Memory.Arena)
      _channel = Process.send(producer, Process.self())
      received = receive %{i64 => i64} {
        got -> got
      }
      assert(Map.size(received) == 400)
      assert(Concurrency.RelocationDomainTest.verify_map(received, 400))
      assert(RuntimeInfo.region_move_send_count() == moves_before)
    }

    test("ARC→GC: a LARGE flat List send_move to a traced process copies — a traced heap never adopts a region") {
      child = Process.spawn(&Concurrency.RelocationDomainTest.list_verifier/0, Memory.GC)
      _channel = Process.send(child, Process.self())
      data = List.new_filled(1000, 42 :: i64)
      moves_before = RuntimeInfo.region_move_send_count()
      sent = Process.send_move((Pid.of(child.raw) :: Pid([i64])), data)
      verified = receive Bool {
        ok -> ok
      }
      assert(sent)
      assert(verified)
      assert(RuntimeInfo.region_move_send_count() == moves_before)
    }

    test("a forged refcounted model claim naming a live Arena child dead-letters instead of moving") {
      child = Process.spawn(&Concurrency.RelocationDomainTest.stop_waiter/0, Memory.Arena)
      # Pid layout: the 2-bit reclamation model occupies bits 54..55
      # (src/runtime/concurrency/pid_table.zig). Clearing it claims
      # `refcounted` (0) for a `bulk_or_never` (1) Arena process.
      model_bits = Integer.bsl(3 :: u64, 54 :: u64)
      forged_raw = Integer.band(child.raw, Integer.bnot(model_bits))
      assert(forged_raw != child.raw)
      data = List.new_filled(1000, 7 :: i64)
      moves_before = RuntimeInfo.region_move_send_count()
      sent = Process.send_move((Pid.of(forged_raw) :: Pid([i64])), data)
      # The lookup validates the model with the generation, so the forged pid
      # resolves to no process: the send dead-letters and the sender reclaims.
      assert(sent == false)
      assert(RuntimeInfo.region_move_send_count() == moves_before)
      _stop = Process.send((Pid.of(child.raw) :: Pid(i64)), 0)
    }

    test("ARC→ARC: a LARGE flat List still MOVES within the PageBlock domain") {
      child = Process.spawn(&Concurrency.RelocationDomainTest.list_verifier/0)
      _channel = Process.send(child, Process.self())
      data = List.new_filled(1000, 42 :: i64)
      moves_before = RuntimeInfo.region_move_send_count()
      adopts_before = RuntimeInfo.region_move_adopt_count()
      sent = Process.send_move((Pid.of(child.raw) :: Pid([i64])), data)
      verified = receive Bool {
        ok -> ok
      }
      assert(sent)
      assert(verified)
      assert(RuntimeInfo.region_move_send_count() == moves_before + 1)
      assert(RuntimeInfo.region_move_adopt_count() == adopts_before + 1)
    }
  }

  # -- helpers ----------------------------------------------------------------

  @doc = """
    Build a flat `%{i64 => i64}` map with entries `n => n * 3` for
    `n = 1..count` (tail-recursive; the Zap loop idiom).
    """

  pub fn build_map(acc :: %{i64 => i64}, 0 :: i64) -> %{i64 => i64} {
    acc
  }

  pub fn build_map(acc :: %{i64 => i64}, count :: i64) -> %{i64 => i64} {
    Concurrency.RelocationDomainTest.build_map(Map.put(acc, count, count * 3), count - 1)
  }

  @doc = """
    Verify EVERY entry `n => n * 3` for `n = 1..count` is present and correct.
    """

  pub fn verify_map(map :: %{i64 => i64}, 0 :: i64) -> Bool {
    true
  }

  pub fn verify_map(map :: %{i64 => i64}, count :: i64) -> Bool {
    Map.get(map, count, -1) == count * 3 and Concurrency.RelocationDomainTest.verify_map(map, count - 1)
  }

  @doc = """
    Verify that the first `remaining` elements of `list` all equal `expected`.
    """

  pub fn verify_filled(list :: [i64], 0 :: i64, expected :: i64) -> Bool {
    true
  }

  pub fn verify_filled(list :: [i64], remaining :: i64, expected :: i64) -> Bool {
    List.get(list, remaining - 1) == expected and Concurrency.RelocationDomainTest.verify_filled(list, remaining - 1, expected)
  }

  @doc = """
    Receiver child: takes the parent's reply channel, then a `[i64]` list,
    checks that it holds exactly 1000 elements all equal to 42, and reports
    the verdict to the parent.
    """

  pub fn list_verifier() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    got = receive [i64] {
      list -> list
    }
    ok = List.length(got) == 1000 and Concurrency.RelocationDomainTest.verify_filled(got, 1000, 42)
    _sent = Process.send((Pid.of(parent.raw) :: Pid(Bool)), ok)
    nil
  }

  @doc = """
    Producer child: takes the parent's reply channel, builds a 400-entry flat
    map on its own heap, and `send_move`s it to the parent.
    """

  pub fn map_producer() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    data = Concurrency.RelocationDomainTest.build_map(%{}, 400)
    _sent = Process.send_move((Pid.of(parent.raw) :: Pid(%{i64 => i64})), data)
    nil
  }

  @doc = """
    Child that waits for a single `i64` stop message and exits.
    """

  pub fn stop_waiter() -> Nil {
    _stop = receive i64 {
      value -> value
    }
    nil
  }
}
