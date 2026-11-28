@doc = """
  A protocol whose implementation builds its results with `for`
  comprehensions, so each comprehension is lowered inside a user-written
  impl method rather than a struct function.
  """

pub protocol ForComprehensionScaling {
  fn scaled(scaling) -> [i64]
  fn crossed(scaling) -> [i64]
}

@doc = """
  The values an impl of `ForComprehensionScaling` iterates over.
  """

pub struct ForComprehensionFactor {
  values :: [i64]
  rows :: [[i64]]
}

pub impl ForComprehensionScaling for ForComprehensionFactor {
  pub fn scaled(scaling :: ForComprehensionFactor) -> [i64] {
    for element <- scaling.values { element * 10 }
  }

  pub fn crossed(scaling :: ForComprehensionFactor) -> [i64] {
    for row <- scaling.rows {
      List.last(for column <- row { column * 2 })
    }
  }
}

pub struct ForComprehensionTest {
  use Zest.Case

  fn double_all([] :: [i64]) -> [i64] {
    []
  }

  fn double_all([h | t] :: [i64]) -> [i64] {
    [h * 2 | double_all(t)]
  }

  describe("cons pattern dispatch") {
    test("double_all doubles each element") {
      result = double_all([1, 2, 3])
      assert(List.length(result) == 3)
      assert(List.head(result) == 2)
    }

    test("handles empty list") {
      assert(List.length(double_all([])) == 0)
    }
  }

  describe("for comprehension") {
    test("maps with multiplication") {
      result = for x <- [1, 2, 3] { x * 2 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 2)
    }

    test("maps with addition") {
      result = for x <- [10, 20, 30] { x + 1 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 11)
    }

    test("handles single element") {
      result = for x <- [42] { x + 8 }
      assert(List.length(result) == 1)
      assert(List.head(result) == 50)
    }

    test("identity transformation") {
      result = for x <- [5, 10, 15] { x }
      assert(List.length(result) == 3)
      assert(List.head(result) == 5)
    }

    test("maps over strings through Enumerable") {
      result = for character <- "abc" {
        character <> "!"
      }

      assert(join_strings(result) == "a!b!c!")
    }

    test("filters before mapping") {
      result = for x <- [1, 2, 3, 4, 5, 6], x rem 2 == 0 { x }

      assert(sum(result) == 12)
    }
  }

  describe("for comprehension destructuring") {
    test("type annotation on bare bind") {
      result = for x :: i64 <- [1, 2, 3] { x + 100 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 101)
    }
  }

  describe("for comprehension in an impl method") {
    test("the impl method returns the comprehension's list") {
      result = ForComprehensionScaling.scaled(%ForComprehensionFactor{values: [1, 2], rows: [[5]]})
      assert(List.length(result) == 2)
      assert(List.at(result, 0) == 10)
      assert(List.at(result, 1) == 20)
    }

    test("a nested comprehension in an impl method lowers both levels") {
      result = ForComprehensionScaling.crossed(%ForComprehensionFactor{values: [7], rows: [[10, 20], [20, 40]]})
      assert(List.length(result) == 2)
      assert(List.at(result, 0) == 40)
      assert(List.at(result, 1) == 80)
    }
  }

  describe("variable iterables") {
    test("list bound to variable") {
      xs = [10, 20, 30]
      result = for x <- xs { x + 1 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 11)
    }

    test("map bound to variable") {
      m = %{a: 1, b: 2, c: 3}
      result = for _kv <- m { 1 }
      assert(List.length(result) == 3)
    }
  }

  fn join_strings([] :: [String]) -> String {
    ""
  }

  fn join_strings([head | tail] :: [String]) -> String {
    head <> join_strings(tail)
  }

  fn sum([] :: [i64]) -> i64 {
    0
  }

  fn sum([head | tail] :: [i64]) -> i64 {
    head + sum(tail)
  }
}
