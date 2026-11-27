@doc = """
  Shelf fixture for SumParameterDispatchTest: a second struct type owning
  a map, beside the bag, for a function selecting its clause by struct
  type.
  """

pub struct SumParameterDispatchTest.Shelf {
  counts :: %{Atom => i64}
}
