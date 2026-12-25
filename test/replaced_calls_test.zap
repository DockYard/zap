## A call does everything that the called function does, also when that function
## calls the runtime to change a list or map. In release modes the compiler can
## call the runtime function itself, but only where the called function does
## nothing else. script_fixtures/run_kept_values.sh runs this suite there.
##
## The functions here only get lists and maps that nothing else uses. A call with
## any other value is never replaced, and it can keep the function from taking its
## argument over, so that its other calls are not replaced either.

@code Z7801
pub error ReplacedCallsTest.Negative {}

pub struct ReplacedCallsTest {
  use Zest.Case

  describe("a function that calls the runtime") {
    test("and does nothing else") {
      assert(set([seven(), 8, 9], 0, 5) == [5, 8, 9])
    }

    test("with a value that it computes") {
      assert(set_next([seven(), 8, 9], 0, 5) == [6, 8, 9])
    }

    test("with its parameters in another order") {
      assert(set_value_first([seven(), 8, 9], 0, 2) == [7, 8, 0])
    }

    test("with one parameter twice") {
      assert(set_own_index([seven(), 8, 9], 2, 5) == [7, 8, 2])
    }

    test("and goes on with the result") {
      assert(push_twice([seven(), 8, 9], 5) == [7, 8, 9, 5, 5])
    }

    test("and returns something else") {
      assert(push_for_nothing([seven(), 8, 9], 5) == [7, 8, 9])
    }

    test("in one of its clauses, chosen by a guard") {
      assert(set_large([seven(), 8, 9], 0, 5) == [5, 8, 9])
      assert(set_large([seven(), 8, 9], 0, 1) == [7, 8, 9])
    }

    test("in one of its clauses, chosen by a pattern") {
      assert(set_after_first([seven(), 8, 9], 1, 5) == [7, 5, 9])
      assert(set_after_first([seven(), 8, 9], 0, 5) == [7, 8, 9])
    }

    test("in one arm of a branch") {
      assert(Map.get(put_new(%{1 => one()}, 1, 9), 1, 0) == 1)
      assert(Map.get(put_new(%{1 => one()}, 2, 9), 2, 0) == 9)
    }

    test("and has a parameter with a default") {
      assert(push_or_four([seven(), 8, 9]) == [7, 8, 9, 4])
      assert(push_or_four([seven(), 8, 9], 5) == [7, 8, 9, 5])
    }

    test("and takes a narrower number") {
      assert(push_small([seven(), 8, 9], 5) == [7, 8, 9, 5])
    }

    # The list is used again: a call that can raise releases a list that it has
    # given away (#625).
    test("and can raise") {
      values = [seven(), 8, 9]
      assert(first_or_rescued(values, 5) == 5)
      assert(first_or_rescued(values, 0 - 5) == 0)
      assert(values == [7, 8, 9])
    }
  }

  # The lists and maps are literals, which the compiler knows to be new. These
  # make them depend on something at run time.
  fn one() -> i64 {
    String.length(System.arg_at(-1)) + 1
  }

  fn seven() -> i64 {
    one() + 6
  }

  fn set(values :: [i64], index :: i64, value :: i64) -> [i64] {
    :zig.List.set(values, index, value)
  }

  fn set_next(values :: [i64], index :: i64, value :: i64) -> [i64] {
    :zig.List.set(values, index, value + 1)
  }

  fn set_value_first(values :: [i64], value :: i64, index :: i64) -> [i64] {
    :zig.List.set(values, index, value)
  }

  fn set_own_index(values :: [i64], index :: i64, _value :: i64) -> [i64] {
    :zig.List.set(values, index, index)
  }

  fn push_twice(values :: [i64], value :: i64) -> [i64] {
    longer = :zig.List.push(values, value)
    :zig.List.push(longer, value)
  }

  fn push_for_nothing(values :: [i64], value :: i64) -> [i64] {
    _longer = :zig.List.push(values, value)
    values
  }

  fn set_large(values :: [i64], index :: i64, value :: i64) -> [i64] if value > 3 {
    :zig.List.set(values, index, value)
  }

  fn set_large(values :: [i64], _index :: i64, _value :: i64) -> [i64] {
    values
  }

  fn set_after_first(values :: [i64], 0 :: i64, _value :: i64) -> [i64] {
    values
  }

  fn set_after_first(values :: [i64], index :: i64, value :: i64) -> [i64] {
    :zig.List.set(values, index, value)
  }

  fn put_new(counts :: %{i64 => i64}, key :: i64, value :: i64) -> %{i64 => i64} {
    if Map.has_key?(counts, key) {
      counts
    } else {
      :zig.Map.put(counts, key, value)
    }
  }

  fn push_or_four(values :: [i64], value :: i64 = 4) -> [i64] {
    :zig.List.push(values, value)
  }

  fn push_small(values :: [i64], value :: i32) -> [i64] {
    :zig.List.push(values, value)
  }

  fn set_positive(values :: [i64], index :: i64, value :: i64) -> [i64] {
    if value < 0 {
      raise %ReplacedCallsTest.Negative{message: "negative"}
    } else {
      :zig.List.set(values, index, value)
    }
  }

  fn first_or_rescued(values :: [i64], value :: i64) -> i64 {
    try { List.head(set_positive(values, 0, value)) } rescue {
      _error :: ReplacedCallsTest.Negative -> 0
    }
  }
}
