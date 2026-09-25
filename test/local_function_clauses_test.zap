@doc = """
  A local function declared by several `fn` statements in one block is
  one function: a call tries every clause in order and runs the first
  whose patterns and guard accept the arguments, as for a function
  declared in a struct.
  """

pub struct LocalFunctionClausesTest {
  use Zest.Case

  describe("a local function declared in several clauses") {
    test("chooses a clause by a comparison guard") {
      assert(by_comparison(3) == "small")
      assert(by_comparison(30) == "big")
    }

    test("chooses a clause by a guard calling a function") {
      assert(by_call(3) == "small")
      assert(by_call(30) == "big")
    }

    test("chooses a clause by a parameter pattern") {
      assert(by_pattern(0) == "zero")
      assert(by_pattern(7) == "other")
    }

    test("binds the locals of a clause after the first") {
      assert(later_clause_local(-4) == 0)
      assert(later_clause_local(4) == 8)
    }

    test("reads the enclosing function's parameter from every clause") {
      assert(above_limit(5, 2) == "above 2")
      assert(above_limit(5, 10) == "not above 10")
    }

    test("reads the enclosing function's parameters from only some clauses") {
      assert(pick_side(0, "L", "R") == "zero")
      assert(pick_side(1, "L", "R") == "L")
      assert(pick_side(2, "L", "R") == "RL")
    }

    test("guards a later clause on a value the first clause does not read") {
      assert(against_limit(0, 5) == "zero")
      assert(against_limit(9, 5) == "above")
      assert(against_limit(3, 5) == "below")
    }

    test("recurses from one clause into another") {
      assert(local_factorial(0) == 1)
      assert(local_factorial(5) == 120)
    }

    test("keeps a declaration at another arity a separate function") {
      assert(pick_by_arity(0) == "zero/pair 1")
      assert(pick_by_arity(3) == "one/pair 4")
    }

    test("gathers clauses separated by other statements") {
      assert(separated_clauses(0) == "nzero")
      assert(separated_clauses(5) == "nnonzero")
    }

    test("gathers clauses declared inside an if body") {
      assert(inside_if(0, true) == "zero")
      assert(inside_if(4, true) == "some")
      assert(inside_if(4, false) == "none")
    }

    test("captures the enclosing parameter from a local function nested in a later clause") {
      assert(nested_in_later_clause(0, 7) == 7)
      assert(nested_in_later_clause(3, 7) == 10)
    }

    test("keeps same-named locals of different enclosing functions apart") {
      assert(first_owner(1) == "first 1")
      assert(second_owner(1) == "second 1")
    }

    test("stays out of calls outside its enclosing function") {
      assert(LocalFunctionClausesTest.padded(5) == 6)
      assert(scaled_by_local_padded(5) == 50)
    }
  }

  fn small?(value :: i64) -> Bool {
    value < 10
  }

  fn by_comparison(value :: i64) -> String {
    fn classify(candidate :: i64) -> String if candidate < 10 {
      "small"
    }

    fn classify(_candidate :: i64) -> String {
      "big"
    }

    classify(value)
  }

  fn by_call(value :: i64) -> String {
    fn classify_by_call(candidate :: i64) -> String if small?(candidate) {
      "small"
    }

    fn classify_by_call(_candidate :: i64) -> String {
      "big"
    }

    classify_by_call(value)
  }

  fn by_pattern(value :: i64) -> String {
    fn describe_count(0 :: i64) -> String {
      "zero"
    }

    fn describe_count(_count :: i64) -> String {
      "other"
    }

    describe_count(value)
  }

  fn later_clause_local(value :: i64) -> i64 {
    fn doubled_positive(candidate :: i64) -> i64 if candidate < 0 {
      0
    }

    fn doubled_positive(candidate :: i64) -> i64 {
      doubled = candidate * 2
      doubled
    }

    doubled_positive(value)
  }

  fn above_limit(value :: i64, limit :: i64) -> String {
    fn compare(candidate :: i64) -> String if candidate > limit {
      "above #{Integer.to_string(limit)}"
    }

    fn compare(_candidate :: i64) -> String {
      "not above #{Integer.to_string(limit)}"
    }

    compare(value)
  }

  fn pick_side(value :: i64, left :: String, right :: String) -> String {
    fn choose(0 :: i64) -> String {
      "zero"
    }

    fn choose(1 :: i64) -> String {
      left
    }

    fn choose(_other :: i64) -> String {
      right <> left
    }

    choose(value)
  }

  fn against_limit(value :: i64, limit :: i64) -> String {
    fn position(0 :: i64) -> String {
      "zero"
    }

    fn position(candidate :: i64) -> String if candidate > limit {
      "above"
    }

    fn position(_candidate :: i64) -> String {
      "below"
    }

    position(value)
  }

  fn local_factorial(value :: i64) -> i64 {
    fn factorial(0 :: i64) -> i64 {
      1
    }

    fn factorial(count :: i64) -> i64 {
      count * factorial(count - 1)
    }

    factorial(value)
  }

  fn pick_by_arity(value :: i64) -> String {
    fn pick(0 :: i64) -> String {
      "zero"
    }

    fn pick(first :: i64, second :: i64) -> String {
      "pair #{Integer.to_string(first + second)}"
    }

    fn pick(_other :: i64) -> String {
      "one"
    }

    pick(value) <> "/" <> pick(value, 1)
  }

  fn separated_clauses(value :: i64) -> String {
    fn label(0 :: i64) -> String {
      "zero"
    }

    prefix = "n"

    fn label(_other :: i64) -> String {
      "nonzero"
    }

    prefix <> label(value)
  }

  fn inside_if(value :: i64, enabled :: Bool) -> String {
    if enabled {
      fn describe_value(0 :: i64) -> String {
        "zero"
      }

      fn describe_value(_other :: i64) -> String {
        "some"
      }

      describe_value(value)
    } else {
      "none"
    }
  }

  fn nested_in_later_clause(value :: i64, base :: i64) -> i64 {
    fn outer(0 :: i64) -> i64 {
      base
    }

    fn outer(count :: i64) -> i64 {
      fn add_base(amount :: i64) -> i64 {
        amount + base
      }

      add_base(count)
    }

    outer(value)
  }

  @doc = """
    Adds `amount`, one unless given, to `value`.
    """

  pub fn padded(value :: i64, amount :: i64 = 1) -> i64 {
    value + amount
  }

  fn scaled_by_local_padded(value :: i64) -> i64 {
    fn padded(candidate :: i64) -> i64 {
      candidate * 10
    }

    padded(value)
  }

  fn first_owner(value :: i64) -> String {
    fn helper(candidate :: i64) -> String {
      "first #{Integer.to_string(candidate)}"
    }

    helper(value)
  }

  fn second_owner(value :: i64) -> String {
    fn helper(candidate :: i64) -> String {
      "second #{Integer.to_string(candidate)}"
    }

    helper(value)
  }
}
