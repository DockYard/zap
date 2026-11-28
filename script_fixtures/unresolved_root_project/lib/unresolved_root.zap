@doc = """
  The program of the unresolved-root fixture project. It compiles cleanly;
  only the manifest's root (`mian/1`) names nothing.
  """

pub struct UnresolvedRoot {
  @doc = """
    The entry point the manifest root misspells.
    """

  pub fn main(_args :: [String]) -> u8 {
    0
  }
}
