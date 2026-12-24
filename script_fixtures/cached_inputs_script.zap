# A script that is compiled from a file beside it: a macro reads the file, and
# the script prints its content.
#
# `run_cached_program_inputs_acceptance.sh` changes the file and asserts that
# the script is compiled again.

pub struct Baked {
  @doc = """
    The content of a file.
    """

  pub macro note() -> Expr {
    text = read_file("assets/note.txt")
    quote { unquote(text) }
  }
}

fn main(_args :: [String]) -> u8 {
  IO.puts("file: " <> Baked.note())
  0
}
