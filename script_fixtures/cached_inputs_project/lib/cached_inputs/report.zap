@doc = """
  Prints what macros have read. It is a struct of its own, so an incremental
  build that changes only a source does not expand the macros again.
  """

pub struct CachedInputs.Report {
  @doc = """
    Prints one line for each input.
    """

  pub fn print() -> String {
    IO.puts("file: " <> CachedInputs.Baked.note())
    IO.puts("variable: " <> CachedInputs.Baked.mood())
    IO.puts("sheets: " <> Integer.to_string(CachedInputs.Baked.sheet_count()))
  }
}
