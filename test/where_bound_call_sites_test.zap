@doc = """
  Every call into a family with `where` bounds is specialized with its
  bounds judged, wherever the call sits: in a guard (a local function's
  included), with defaulted arguments left out, and in the body of a
  specialization that stays generic in another variable. An error-pipe
  step, whose call omits its piped-in argument, is still called at its
  piped arity.
  """

pub struct WhereBoundCallSitesTest {
  use Zest.Case

  describe("a call into a bounded family") {
    test("runs from a guard") {
      assert(label(3) == "small")
      assert(label(30) == "big")
    }

    test("fills a defaulted argument the call leaves out") {
      assert(prefixed(5) == "n=")
      assert(prefixed(5, "x=") == "x=")
      assert(WhereBoundCallSitesTest.prefixed(7) == "n=")
    }

    test("runs from a specialization another variable leaves generic") {
      assert(pass_any(:anything) == "integer")
    }

    test("runs from the guard of a local function") {
      # A local function's guard reaching a bounded family compiles: the
      # call is specialized. (A local function's guarded clause is never
      # chosen today -- P0-07-REPRO-LOCAL-FUNCTION-GUARD -- so only the
      # fallback clause is asserted.)
      assert(local_label(30) == "big")
    }
  }

  describe("an error-pipe step") {
    test("calls its function at the piped arity when a shorter call would reach it through defaults") {
      assert(pipe_bump(1) == 6)
    }
  }

  fn small?(value :: width) -> Bool where width :: Integer {
    value < 10
  }

  fn label(value :: i64) -> String if small?(value) {
    "small"
  }

  fn label(_value :: i64) -> String {
    "big"
  }

  pub fn prefixed(_value :: width, prefix :: String = "n=") -> String where width :: Integer {
    prefix
  }

  fn kind_of(_value :: whole) -> String where whole :: Integer {
    "integer"
  }

  fn relay(value :: element, _other :: other) -> String where element :: Integer {
    kind_of(value)
  }

  fn pass_any(other :: any) -> String {
    relay(5, other)
  }

  fn local_label(value :: i64) -> String {
    fn classify(candidate :: i64) -> String if small?(candidate) {
      "small"
    }

    fn classify(_candidate :: i64) -> String {
      "big"
    }

    classify(value)
  }

  fn bump(value :: i64, amount :: i64 = 1) -> i64 {
    value + amount
  }

  fn pipe_bump(input :: i64) -> i64 {
    input
    |> bump(5)
    ~> {
      _rejected -> 0
    }
  }
}
