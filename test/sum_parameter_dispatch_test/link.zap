@doc = """
  Link fixture for SumParameterDispatchTest: a recursive struct whose
  `next` is another link or nil, walked by a function whose clauses take
  nil or a link.
  """

pub struct SumParameterDispatchTest.Link {
  value :: i64
  next :: SumParameterDispatchTest.Link | nil
}
