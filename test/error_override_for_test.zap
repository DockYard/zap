## `for` comprehensions inside a `pub error` body.
##
## The pre-collect `pub error` rewrite is structural: the error's own
## methods land on the generated struct and its `Error` overrides on the
## generated impl, both with their bodies as written. The post-expansion
## desugar then lowers each comprehension in its container — including one
## that only appears once a macro (`if`) has expanded, which the earlier
## rewrite could never see.

@code Z7404
pub error ErrorOverrideForDigits {
  digits :: [i64] = [1, 2]

  pub fn message(self :: ErrorOverrideForDigits) -> String {
    if List.length(self.digits) > 0 {
      String.join(for digit <- self.digits { Integer.to_string(digit * 10) }, ",")
    } else {
      "none"
    }
  }

  pub fn tens(values :: [i64]) -> [i64] {
    for value <- values { value * 10 }
  }

  pub fn labels(values :: [i64]) -> [String] {
    if List.length(values) > 0 {
      for value <- values { Integer.to_string(value) }
    } else {
      ["none"]
    }
  }
}

pub struct ErrorOverrideForTest {
  use Zest.Case

  describe("a for comprehension in an Error override reached through a macro") {
    test("Error.message returns the comprehension's joined result") {
      assert(Error.message(%ErrorOverrideForDigits{}) == "10,20")
    }
  }

  describe("for comprehensions in an error's own methods") {
    test("a direct comprehension returns its list") {
      result = ErrorOverrideForDigits.tens([1, 2])
      assert(List.length(result) == 2)
      assert(List.at(result, 1) == 20)
    }

    test("a comprehension inside an if keeps its own lifted helper") {
      result = ErrorOverrideForDigits.labels([3, 4])
      assert(List.length(result) == 2)
      assert(List.at(result, 0) == "3")
      assert(List.at(result, 1) == "4")
    }
  }
}
