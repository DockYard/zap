@doc = """
  Runs a process under a memory manager of this project.
  """

pub struct SpawnedManager {
  @doc = """
    Starts the process and waits for its end.
    """

  pub fn main(_args :: [String]) -> u8 {
    child = Process.spawn(&SpawnedManager.child/0, SpawnedManager.Labelled)
    _reference = Process.monitor(child)
    _start = Process.send(child, Process.self())
    IO.puts("child ended: " <> Atom.to_string(Process.await_signal()))
    0
  }

  @doc = """
    Waits for the start.
    """

  pub fn child() -> Nil {
    _start = Process.receive_raw(u64)
    nil
  }
}
