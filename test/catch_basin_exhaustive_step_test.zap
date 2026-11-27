@doc = """
  A `~>` step calling a function whose clauses always select one for
  its argument -- integer literals ending in a fallback clause, or `nil`
  beside a struct -- runs the selected clause as an ordinary call, in
  its own struct or another.
  """

pub struct CatchBasinExhaustiveStepTest {
  use Zest.Case

  describe("a catch-basin step whose callee always selects a clause") {
    test("runs integer-literal clauses that end in a fallback clause") {
      assert(digit_named(1) == "one")
      assert(digit_named(7) == "other")
    }

    test("runs the nil clause and the struct clause of its own struct") {
      assert(node_described(nil) == 0)
      assert(node_described(%CatchBasinExhaustiveStepTest.Node{value: 9}) == 9)
    }

    test("runs the nil clause and the struct clause of another struct") {
      assert(other_node_described(nil) == 0)
      assert(other_node_described(%CatchBasinExhaustiveStepTest.Node{value: 4}) == 4)
    }
  }

  fn digit_name(1 :: i64) -> String {
    "one"
  }

  fn digit_name(_other :: i64) -> String {
    "other"
  }

  fn digit_named(value :: i64) -> String {
    value
    |> digit_name()
    ~> {
      _ -> "basin"
    }
  }

  fn node_value(nil) -> i64 {
    0 :: i64
  }

  fn node_value(node :: CatchBasinExhaustiveStepTest.Node) -> i64 {
    node.value
  }

  fn node_described(maybe_node :: CatchBasinExhaustiveStepTest.Node | nil) -> i64 {
    maybe_node
    |> node_value()
    ~> {
      _ -> -1
    }
  }

  fn other_node_described(maybe_node :: CatchBasinExhaustiveStepTest.Node | nil) -> i64 {
    maybe_node
    |> CatchBasinExhaustiveStepTest.Node.value_or_zero()
    ~> {
      _ -> -1
    }
  }
}
