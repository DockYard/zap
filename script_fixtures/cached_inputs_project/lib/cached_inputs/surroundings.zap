@doc = """
  Looks at the environment of the process that runs it, which is the compiler
  when a macro calls it.
  """

pub struct CachedInputs.Surroundings {
  @doc = """
    Returns the mood that the environment is in.
    """

  pub fn mood() -> String {
    System.get_env("CACHED_INPUTS_MOOD")
  }
}
