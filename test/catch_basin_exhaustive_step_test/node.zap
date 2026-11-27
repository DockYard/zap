@doc = """
  Node fixture for CatchBasinExhaustiveStepTest: a struct whose
  optional value another struct's `~>` step reads.
  """

pub struct CatchBasinExhaustiveStepTest.Node {
  value :: i64

  @doc = """
    The value of `nil` (zero) or of a node.
    """

  pub fn value_or_zero(nil) -> i64 {
    0 :: i64
  }

  pub fn value_or_zero(node :: CatchBasinExhaustiveStepTest.Node) -> i64 {
    node.value
  }
}
