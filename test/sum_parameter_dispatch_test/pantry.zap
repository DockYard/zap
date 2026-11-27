@doc = """
  Pantry fixture for SumParameterDispatchTest: a struct whose public
  function selects its clause by the struct type of its argument, called
  from another struct.
  """

pub struct SumParameterDispatchTest.Pantry {
  @doc = """
    Counts what a bag holds (an empty bag counts as none), or ten times
    the kinds of goods a shelf holds.
    """

  pub fn stock(%SumParameterDispatchTest.Bag{items: []} :: SumParameterDispatchTest.Bag) -> i64 {
    0
  }

  pub fn stock(bag :: SumParameterDispatchTest.Bag) -> i64 {
    List.length(bag.items)
  }

  pub fn stock(shelf :: SumParameterDispatchTest.Shelf) -> i64 {
    Map.size(shelf.counts) * 10
  }

  @doc = """
    Counts what `bag` holds, plus one, by forwarding the bag it only
    borrows to `stock/1`.
    """

  pub fn restock(bag :: SumParameterDispatchTest.Bag) -> i64 {
    stock(bag) + 1
  }
}
