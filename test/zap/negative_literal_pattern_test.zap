@doc = """
  Negative integer literals as case-arm patterns. A fork C-ABI defect
  (`addInt` bit-casting negatives into unsigned ZIR payloads) made
  `case n { -1 -> ... }` arms silently NEVER match — every negative
  literal case value compared as a huge positive comptime_int. The fix
  emits `negate(int(magnitude))`, the AstGen contract. This is the
  first test in the corpus whose assertion actually distinguishes the
  negative arm from the catch-all.
  """

pub struct Zap.NegativeLiteralPatternTest {
  use Zest.Case

  describe("negative literal case arms") {
    test("a two-arm case matches -1") {
      value = case Zap.NegativeLiteralPatternTest.classify(-1) {
        :closed -> 1
        :other -> 2
      }
      assert(value == 1)
    }

    test("the catch-all still takes non-matching values") {
      value = case Zap.NegativeLiteralPatternTest.classify(3) {
        :closed -> 1
        :other -> 2
      }
      assert(value == 2)
    }

    test("i64 minimum matches its own arm") {
      # The MIN literal is parseable in PATTERN position (sign+digits
      # parse together); in expression position it is built
      # arithmetically to sidestep the unary-negate magnitude overflow.
      minimum = (0 - 9223372036854775807) - 1
      assert(Zap.NegativeLiteralPatternTest.is_min(minimum))
      assert(Zap.NegativeLiteralPatternTest.is_min(-1) == false)
    }
  }

  @doc = """
    Two-arm case over a negative literal — the minimal shape that was
    silently broken.
    """

  pub fn classify(n :: i64) -> Atom {
    case n {
      -1 -> :closed
      _ -> :other
    }
  }

  @doc = """
    The i64-MIN boundary: `-9223372036854775808` is a valid i64 whose
    magnitude overflows — the parser parses sign+digits together and
    the emitter's negate path handles the boundary.
    """

  pub fn is_min(n :: i64) -> Bool {
    case n {
      -9223372036854775808 -> true
      _ -> false
    }
  }
}
