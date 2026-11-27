@doc = """
  A `~>` step calling another struct's function whose clauses can fail
  to match runs the matching clause, and hands the value to the catch
  basin when no clause matches -- whichever struct's build emits the
  function.
  """

pub struct CrossStructCatchBasinTest {
  use Zest.Case

  describe("a catch-basin step into another struct") {
    test("runs the other struct's matching clause") {
      assert(word_value("one") == 1)
      assert(word_value("two") == 2)
    }

    test("reaches the catch basin when no clause matches") {
      assert(word_value("nope") == -1)
    }

    test("runs a stdlib struct's clauses") {
      assert(flipped(true) == false)
      assert(flipped(false) == true)
    }
  }

  fn word_value(input :: String) -> i64 {
    input
    |> CrossStructCatchBasinTest.Words.value_of()
    ~> {
      _ -> -1
    }
  }

  fn flipped(flag :: Bool) -> Bool {
    flag
    |> Bool.negate()
    ~> {
      _ -> true
    }
  }
}
