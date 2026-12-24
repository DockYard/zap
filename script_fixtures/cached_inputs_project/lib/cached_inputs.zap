@doc = """
  Prints what this program was compiled from, one line for each input.
  """

pub struct CachedInputs {
  @doc = """
    The entry point.
    """

  pub fn main(_args :: [String]) -> u8 {
    CachedInputs.print()
    0
  }

  @doc = """
    Prints every input.
    """

  pub fn print() -> String {
    IO.puts("source: " <> CachedInputs.Source.version())
    IO.puts("dependency: " <> Neighbor.name())
    CachedInputs.Report.print()
  }

  @doc = """
    The entry point that the manifest selects by an environment variable.
    """

  pub fn short(_args :: [String]) -> u8 {
    IO.puts("short")
    0
  }
}
