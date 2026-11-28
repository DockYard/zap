@doc = """
  P0-09 S5 daemon-incremental admission program.

  The root process spawns one child under the per-spawn manager named on the
  `Process.spawn` line below and prints the sum the child sends back. The
  fixture runner rewrites that manager to `Memory.GC`, which a build with
  concurrency on must reject at the spawn site, then restores it.
  """

pub struct GcDaemonProof {
  @doc = """
    Spawns the summing child and prints its reply.
    """

  pub fn main(_args :: [String]) -> u8 {
    child = Process.spawn(&GcDaemonProof.summing_child/0, Memory.Arena)
    _channel = Process.send(child, Process.self())
    total = receive i64 {
      sum -> sum
    }
    IO.puts(Integer.to_string(total))
    0
  }

  @doc = """
    Receives the parent's pid, sums a short list on its own heap and sends
    the sum back.
    """

  pub fn summing_child() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    total = Enum.sum([4, 3, 2, 1])
    _sent = Process.send((Pid.of(parent.raw) :: Pid(i64)), total)
    nil
  }
}
