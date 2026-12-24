@doc = """
  A program that knows what it was compiled for. It also needs a terminal, so
  it does not compile for a target that has none.
  """

pub struct TargetProbe {
  @doc = """
    Says which ABI the program was compiled for.
    """

  pub fn main(_args :: [String]) -> u8 {
    case @target.abi {
      :musl -> IO.puts("compiled for musl")
      _ -> IO.puts("compiled for another ABI")
    }
    0
  }

  @doc = """
    Waits for a key.
    """

  pub fn read_key() -> String {
    IO.get_char()
  }
}
