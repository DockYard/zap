@doc = """
  Macros that read the outside world while the program is compiled.
  """

pub struct CachedInputs.Baked {
  @doc = """
    The content of a file.
    """

  pub macro note() -> Expr {
    text = read_file("assets/note.txt")
    quote { unquote(text) }
  }

  @doc = """
    The content of another file.
    """

  pub macro other_note() -> Expr {
    text = read_file("assets/other_note.txt")
    quote { unquote(text) }
  }

  @doc = """
    The value of an environment variable.
    """

  pub macro mood() -> Expr {
    value = CachedInputs.Surroundings.mood()
    quote { unquote(value) }
  }

  @doc = """
    The number of files that match a pattern.
    """

  pub macro sheet_count() -> Expr {
    sheets = Path.glob("assets/sheets/*.txt")
    quote { unquote(list_length(sheets)) }
  }
}
