@doc = """
  Fork fixture for SumParameterDispatchTest: a tree node holding two twigs
  and a list, the second struct type a tree walk selects its clause by.
  """

pub struct SumParameterDispatchTest.Fork {
  left :: SumParameterDispatchTest.Twig
  right :: SumParameterDispatchTest.Twig
  items :: [i64]
}
