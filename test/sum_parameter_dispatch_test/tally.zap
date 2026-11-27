@doc = """
  Tally fixture for SumParameterDispatchTest: counting-down state that
  owns a list, so a self-recursive function threading it through a
  sum-dispatched parameter must neither leak nor over-release the list.
  """

pub struct SumParameterDispatchTest.Tally {
  n :: i64
  items :: [i64]
}
