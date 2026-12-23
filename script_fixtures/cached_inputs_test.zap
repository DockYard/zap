# A single test file that is compiled from a file beside it: a macro reads the
# file, and the test prints its content.
#
# `run_cached_program_inputs_acceptance.sh` changes the file and asserts that
# the test is compiled again.

pub struct CachedInputsTest {
  use Zest.Case

  describe("a cached test") {
    test("prints what it was compiled from") {
      IO.puts("file: " <> note())
      assert(true)
    }
  }

  macro note() -> Expr {
    text = read_file("assets/note.txt")
    quote { unquote(text) }
  }
}
