@doc = """
  The dead-letter SINK (plan item 5.3's keep-alive sink): a process that
  installs itself via `Process.dead_letter_sink()` receives one
  `%Process.DeadLetter{target, reason}` metadata message per
  dead-lettered user send, interleaved with its ordinary mail. The dead
  send itself still returns `false` to its sender (Erlang semantics
  unchanged); only observability is added.
  """

pub struct Concurrency.DeadLetterSinkTest {
  use Zest.Case

  describe("the dead-letter sink (plan 5.3)") {
    test("a send to a dead pid forwards DeadLetter metadata to the sink") {
      _installed = Process.dead_letter_sink()
      {dead_bits, _ref} = Process.spawn_monitor(&Concurrency.DeadLetterSinkTest.immediate_exit_entry/0)
      # Consume the DOWN so the target is PROVABLY dead before the send.
      _down = Process.await_signal()
      sent = Process.send((Pid.of(dead_bits.raw) :: Pid(i64)), 42)
      assert(sent == false)
      letter = receive Process.DeadLetter { l -> l }
      assert(letter.target.raw == dead_bits.raw)
      assert(letter.reason == :generation_mismatch)
      assert(Process.release_dead_letter_sink())
    }

    test("sink metadata interleaves with ordinary mail in arrival order") {
      _installed = Process.dead_letter_sink()
      {dead_bits, _ref} = Process.spawn_monitor(&Concurrency.DeadLetterSinkTest.immediate_exit_entry/0)
      _down = Process.await_signal()
      _first = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 1)
      _dead = Process.send((Pid.of(dead_bits.raw) :: Pid(i64)), 99)
      _second = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 2)

      first = receive i64 { n -> n }
      assert(first == 1)
      letter = receive Process.DeadLetter { l -> l }
      assert(letter.target.raw == dead_bits.raw)
      second = receive i64 { n -> n }
      assert(second == 2)
      assert(Process.release_dead_letter_sink())
    }

    test("a send_move of a Blob to a dead pid forwards DeadLetter metadata to the sink") {
      _installed = Process.dead_letter_sink()
      {dead_bits, _ref} = Process.spawn_monitor(&Concurrency.DeadLetterSinkTest.immediate_exit_entry/0)
      _down = Process.await_signal()
      blob = Blob.new("a blob with no receiver")
      sent = Process.send_move((Pid.of(dead_bits.raw) :: Pid(Blob)), blob)
      assert(sent == false)
      # The Blob rides a FLIGHT publish; its dead letter reaches the sink like
      # a copy send's does.
      forwarded_target = receive Process.DeadLetter {
        letter -> letter.target.raw
      after
        0 -> 0 :: u64
      }
      assert(forwarded_target == dead_bits.raw)
      assert(Process.release_dead_letter_sink())
    }

    test("a LARGE List send_move to a dead pid forwards exactly one DeadLetter") {
      _installed = Process.dead_letter_sink()
      {dead_bits, _ref} = Process.spawn_monitor(&Concurrency.DeadLetterSinkTest.immediate_exit_entry/0)
      _down = Process.await_signal()
      # 1000 i64s is page-backed: the region-move path runs (not a copy), and
      # one failed send is one dead letter, whichever path it took.
      data = List.new_filled(1000, 42 :: i64)
      sent = Process.send_move((Pid.of(dead_bits.raw) :: Pid([i64])), data)
      assert(sent == false)
      forwarded_target = receive Process.DeadLetter {
        letter -> letter.target.raw
      after
        0 -> 0 :: u64
      }
      assert(forwarded_target == dead_bits.raw)
      second = receive Process.DeadLetter { _ -> :letter after 0 -> :silent }
      assert(second == :silent)
      assert(Process.release_dead_letter_sink())
    }

    test("a dead-lettered send with NO sink installed stays silent (returns false only)") {
      # Prior tests released their registrations; with no sink installed a
      # dead send returns false and NOTHING lands in any mailbox.
      _released = Process.release_dead_letter_sink()
      {dead_bits, _ref} = Process.spawn_monitor(&Concurrency.DeadLetterSinkTest.immediate_exit_entry/0)
      _down = Process.await_signal()
      sent = Process.send((Pid.of(dead_bits.raw) :: Pid(i64)), 7)
      assert(sent == false)
      observed = receive Process.DeadLetter { _ -> :letter after 0 -> :silent }
      assert(observed == :silent)
    }
  }

  pub fn immediate_exit_entry() -> Nil {
    nil
  }
}
