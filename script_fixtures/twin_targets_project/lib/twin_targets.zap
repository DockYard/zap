@doc = """
  The two programs.
  """

pub struct TwinTargets {
  @doc = """
    The program of the first target.
    """

  pub fn one(_args :: [String]) -> u8 {
    IO.puts("one")
    0
  }

  @doc = """
    The program of the second target.
    """

  pub fn two(_args :: [String]) -> u8 {
    IO.puts("two")
    0
  }
}
