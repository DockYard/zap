@doc = """
  A program that comes in three editions. The manifest selects one by its entry
  point.
  """

pub struct EditionsProject {
  @doc = """
    The entry point of the full edition.
    """

  pub fn main(_args :: [String]) -> u8 {
    IO.puts("edition: full")
    0
  }

  @doc = """
    The entry point of the trial edition.
    """

  pub fn trial(_args :: [String]) -> u8 {
    IO.puts("edition: trial")
    0
  }

  @doc = """
    The entry point of the student edition.
    """

  pub fn student(_args :: [String]) -> u8 {
    IO.puts("edition: student")
    0
  }
}
