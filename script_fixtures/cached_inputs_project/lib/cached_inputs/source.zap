@doc = """
  A struct whose source text the acceptance script edits.
  """

pub struct CachedInputs.Source {
  @doc = """
    Returns the version of this file.
    """

  pub fn version() -> String {
    "1"
  }
}
