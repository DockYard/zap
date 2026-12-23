@doc = """
  The process half of the root-provider proof.

  The root process allocates, then spawns two children under the probe, one
  after the other, and prints why each of them ended. The first allocates on a
  core, the second only in a blocking operation, on a thread of the blocking
  pool.
  """

pub struct ProviderProof.Processes {
  @doc = """
    Allocates a chain, runs both children and prints how they ended.
    """

  pub fn main(_args :: [String]) -> u8 {
    IO.puts("root sum=" <> Integer.to_string(ProviderProof.Chain.sum_of_four()))
    allocating = Process.spawn(&ProviderProof.Processes.allocating_child/0, Custom.ProviderProbe)
    IO.puts("allocating child ended: " <> ProviderProof.Processes.outcome(allocating))
    blocking = Process.spawn(&ProviderProof.Processes.blocking_child/0, Custom.ProviderProbe)
    IO.puts("blocking child ended: " <> ProviderProof.Processes.outcome(blocking))
    0
  }

  @doc = """
    Starts a waiting child and returns the reason with which it ended.
    """

  pub fn outcome(child :: Pid) -> String {
    _reference = Process.monitor(child)
    _start = Process.send(child, Process.self())
    Atom.to_string(Process.await_signal())
  }

  @doc = """
    Waits for the start, then allocates a chain on a core.
    """

  pub fn allocating_child() -> Nil {
    _start = Process.receive_raw(u64)
    IO.puts("allocating child sum=" <> Integer.to_string(ProviderProof.Chain.sum_of_four()))
    nil
  }

  @doc = """
    Waits for the start, then allocates a chain in a blocking operation.
    """

  pub fn blocking_child() -> Nil {
    _start = Process.receive_raw(u64)
    sum = Process.blocking(&ProviderProof.Chain.sum_of_four/0)
    IO.puts("blocking child sum=" <> Integer.to_string(sum))
    nil
  }
}
