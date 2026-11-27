@doc = """
  Bag fixture for SumParameterDispatchTest: a struct owning a list, so a
  function selecting its clause by struct type receives an ARC-managed
  payload it must release.
  """

pub struct SumParameterDispatchTest.Bag {
  items :: [i64]
}
