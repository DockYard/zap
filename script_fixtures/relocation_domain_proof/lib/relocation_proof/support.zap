@doc = """
Shared case bodies and child processes for the P1-PROG-03a relocation-domain
proof (`RelocationProof`). Kept apart from the dispatcher so the case structs
can use them without a struct dependency cycle.
"""

pub struct RelocationProof.Support {
  # -- shared case bodies ------------------------------------------------------

  @doc = """
    Send a 1000-element list of 42s to `child` (a `list_verifier`), wait for
    its verdict, and print `<label> verified=<bool> moves=<delta>`.
    """

  pub fn send_list_and_report(label :: String, child :: Pid) -> u8 {
    _channel = Process.send(child, Process.self())
    data = List.new_filled(1000, 42 :: i64)
    moves_before = RuntimeInfo.region_move_send_count()
    _sent = Process.send_move((Pid.of(child.raw) :: Pid([i64])), data)
    verified = receive Bool {
      ok -> ok
    }
    RelocationProof.Support.report_verified(label, verified, RuntimeInfo.region_move_send_count() - moves_before)
  }

  @doc = """
    Hand `receiver` (a `list_summer`) the reply channel and wait for its
    readiness acknowledgement, so its typed receives can never interleave
    with the moved payload.
    """

  pub fn await_ready(receiver :: Pid) -> Bool {
    _channel = Process.send(receiver, Process.self())
    receive Bool {
      ok -> ok
    }
  }

  @doc = """
    Point `producer` (a `summed_list_producer`) at `receiver`, wait for the
    receiver's sum of the moved 1200-element list of 5s, and print
    `<label> ready=<bool> total=<sum> moves=<delta>`.
    """

  pub fn report_round_trip(label :: String, ready :: Bool, producer :: Pid, receiver :: Pid, moves_before :: i64) -> u8 {
    _target = Process.send(producer, receiver.raw)
    total = receive i64 {
      sum -> sum
    }
    moves = RuntimeInfo.region_move_send_count() - moves_before
    IO.puts(label <> " ready=" <> RelocationProof.Support.bool_text(ready) <> " total=" <> Integer.to_string(total) <> " moves=" <> Integer.to_string(moves))
    0
  }

  @doc = """
    Print `<label> verified=<bool> moves=<delta>` and return exit status 0.
    """

  pub fn report_verified(label :: String, verified :: Bool, moves :: i64) -> u8 {
    IO.puts(label <> " verified=" <> RelocationProof.Support.bool_text(verified) <> " moves=" <> Integer.to_string(moves))
    0
  }

  @doc = """
    `"true"` or `"false"`.
    """

  pub fn bool_text(true) -> String {
    "true"
  }

  pub fn bool_text(false) -> String {
    "false"
  }

  # -- children ----------------------------------------------------------------

  @doc = """
    Verify that the first `remaining` elements of `list` all equal `expected`.
    """

  pub fn verify_filled(list :: [i64], 0 :: i64, expected :: i64) -> Bool {
    true
  }

  pub fn verify_filled(list :: [i64], remaining :: i64, expected :: i64) -> Bool {
    List.get(list, remaining - 1) == expected and RelocationProof.Support.verify_filled(list, remaining - 1, expected)
  }

  @doc = """
    Sum the first `remaining` elements of `list` onto `accumulator`.
    """

  pub fn sum_list(list :: [i64], 0 :: i64, accumulator :: i64) -> i64 {
    accumulator
  }

  pub fn sum_list(list :: [i64], remaining :: i64, accumulator :: i64) -> i64 {
    RelocationProof.Support.sum_list(list, remaining - 1, accumulator + List.get(list, remaining - 1))
  }

  @doc = """
    Child: take the parent's reply channel, then a `[i64]`; report whether it
    holds exactly 1000 elements, all 42.
    """

  pub fn list_verifier() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    got = receive [i64] {
      list -> list
    }
    ok = List.length(got) == 1000 and RelocationProof.Support.verify_filled(got, 1000, 42)
    _sent = Process.send((Pid.of(parent.raw) :: Pid(Bool)), ok)
    nil
  }

  @doc = """
    Child: take the parent's reply channel, then `send_move` a 1000-element
    list of 42s built on this process's own heap to the parent.
    """

  pub fn list_producer() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    data = List.new_filled(1000, 42 :: i64)
    _sent = Process.send_move((Pid.of(parent.raw) :: Pid([i64])), data)
    nil
  }

  @doc = """
    Child: take the parent's reply channel, acknowledge readiness, then
    receive a `[i64]` and report its sum to the parent.
    """

  pub fn list_summer() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    _ready = Process.send((Pid.of(parent.raw) :: Pid(Bool)), true)
    values = receive [i64] {
      list -> list
    }
    total = RelocationProof.Support.sum_list(values, List.length(values), 0)
    _sent = Process.send((Pid.of(parent.raw) :: Pid(i64)), total)
    nil
  }

  @doc = """
    Child: take a target pid, then `send_move` a 1200-element list of 5s
    built on this process's own heap to it.
    """

  pub fn summed_list_producer() -> Nil {
    target = (Pid.of(Process.receive_raw(u64)) :: Pid([i64]))
    data = List.new_filled(1200, 5 :: i64)
    _sent = Process.send_move(target, data)
    nil
  }

  @doc = """
    Child: park without consuming user messages (only a signal wakes it) so a
    region moved to it stays queued until it is killed.
    """

  pub fn orphan_holder() -> Nil {
    _signal = Process.await_signal()
    nil
  }

  @doc = """
    Child: take the holder's pid and the parent's pid, `send_move` a
    1000-element list to the holder, and report whether it was delivered.
    """

  pub fn orphan_producer() -> Nil {
    holder = (Pid.of(Process.receive_raw(u64)) :: Pid([i64]))
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(Bool))
    data = List.new_filled(1000, 42 :: i64)
    delivered = Process.send_move(holder, data)
    _sent = Process.send(parent, delivered)
    nil
  }
}
