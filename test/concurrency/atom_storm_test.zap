pub struct Concurrency.AtomStormTest {
  use Zest.Case

  # P0-11 (spec test T10, Zap-level): concurrent atom interning from real
  # spawned processes against the live scheduler pool. Four workers race
  # interning the SAME shared name set plus per-worker unique names through
  # String.to_atom/1 — the production dynamic-admission path lowered to the
  # runtime interner — verifying id->name round-trips locally under
  # sustained table growth, then report probe atoms to the parent. Every
  # worker's SHARED probe must be the identical atom (one name, one id —
  # the bijection under concurrency), and every UNIQUE probe must be
  # distinct from the shared probe and from every other worker's (no
  # duplicate insert, no lost update). A worker whose local verification
  # fails exits non-:normal, which the parent's final await_signal asserts
  # catch.

  describe("concurrent atom interning holds the name/id bijection (P0-11)") {
    test("four processes interning the same names observe identical atoms") {
      {w1, _m1} = Process.spawn_monitor(&Concurrency.AtomStormTest.storm_worker_entry/0)
      {w2, _m2} = Process.spawn_monitor(&Concurrency.AtomStormTest.storm_worker_entry/0)
      {w3, _m3} = Process.spawn_monitor(&Concurrency.AtomStormTest.storm_worker_entry/0)
      {w4, _m4} = Process.spawn_monitor(&Concurrency.AtomStormTest.storm_worker_entry/0)

      self_pid = Process.self()
      _s1 = Process.send(w1, self_pid)
      _s2 = Process.send(w2, self_pid)
      _s3 = Process.send(w3, self_pid)
      _s4 = Process.send(w4, self_pid)
      _i1 = Process.send(w1, 1)
      _i2 = Process.send(w2, 2)
      _i3 = Process.send(w3, 3)
      _i4 = Process.send(w4, 4)

      # Phase 1: every worker interned the SAME shared probe name; all four
      # observed the one identical atom.
      expected_shared = String.to_atom("atom_storm_shared_probe")
      p1 = receive Atom { a -> a }
      p2 = receive Atom { a -> a }
      p3 = receive Atom { a -> a }
      p4 = receive Atom { a -> a }
      assert(p1 == expected_shared)
      assert(p2 == expected_shared)
      assert(p3 == expected_shared)
      assert(p4 == expected_shared)

      # Phase 2: unique probes — distinct from the shared atom and from
      # each other (distinct names can never share an id).
      _r1 = Process.send(w1, :phase2)
      _r2 = Process.send(w2, :phase2)
      _r3 = Process.send(w3, :phase2)
      _r4 = Process.send(w4, :phase2)
      u1 = receive Atom { a -> a }
      u2 = receive Atom { a -> a }
      u3 = receive Atom { a -> a }
      u4 = receive Atom { a -> a }
      reject(u1 == expected_shared)
      reject(u2 == expected_shared)
      reject(u3 == expected_shared)
      reject(u4 == expected_shared)
      reject(u1 == u2)
      reject(u1 == u3)
      reject(u1 == u4)
      reject(u2 == u3)
      reject(u2 == u4)
      reject(u3 == u4)

      # Every worker exited :normal — all local round-trip and
      # existing-only-miss verifications held under the storm.
      assert(Process.await_signal() == :normal)
      assert(Process.await_signal() == :normal)
      assert(Process.await_signal() == :normal)
      assert(Process.await_signal() == :normal)
    }
  }

  pub fn storm_worker_entry() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Atom))
    index = Process.receive_raw(i64)
    storm_result = storm_loop(0, index)
    if storm_result == :ok {
      _probe = Process.send(parent, String.to_atom("atom_storm_shared_probe"))
      _phase2 = receive Atom { :phase2 -> :phase2 }
      _unique = Process.send(parent, String.to_atom("atom_storm_unique_" <> Integer.to_string(index)))
      nil
    } else {
      Process.exit_with(storm_result)
    }
  }

  # 32 rounds of shared + unique interning with local id->name round-trip
  # verification, plus existing-only miss probes (a miss is never :nil and
  # never inserts — the never_ names stay uninterned).
  fn storm_loop(round :: i64, index :: i64) -> Atom {
    if round < 32 {
      shared_name = "atom_storm_shared_" <> Integer.to_string(round)
      unique_name = "atom_storm_w" <> Integer.to_string(index) <> "_n" <> Integer.to_string(round)
      miss_name = "atom_storm_never_" <> Integer.to_string(round)
      shared_ok = Atom.to_string(String.to_atom(shared_name)) == shared_name
      unique_ok = Atom.to_string(String.to_atom(unique_name)) == unique_name
      miss_ok = String.to_existing_atom(miss_name) != :nil
      if shared_ok and unique_ok and miss_ok {
        storm_loop(round + 1, index)
      } else {
        :round_trip_failed
      }
    } else {
      :ok
    }
  }
}
