## A method that is called through a protocol value gets its arguments from
## somebody who goes on using them. That holds although another caller of the
## same method gives its arguments away.

@doc = """
  Something that puts numbers into what it is given.
  """

pub protocol BoxArgumentsTest.Filler {
  @doc = """
    The list with more numbers.
    """

  fn filled(filler, items :: [i64]) -> [i64]

  @doc = """
    The map with one more entry.
    """

  fn stored(filler, counts :: %{i64 => i64}) -> %{i64 => i64}

  @doc = """
    How many numbers there are after filling the basket.
    """

  fn packed(filler, basket :: BoxArgumentsTest.Basket) -> i64
}

@doc = """
  A struct with a list.
  """

pub struct BoxArgumentsTest.Basket {
  items :: [i64]
  count :: i64
}

@doc = """
  Fills with one number, again and again.
  """

pub struct BoxArgumentsTest.ByOne {
  step :: i64
}

@doc = """
  Loops that take over what they get.
  """

pub struct BoxArgumentsTest.Loops {
  @doc = """
    A list of at least four numbers.
    """

  pub fn filled(items :: [i64], step :: i64) -> [i64] {
    if List.length(items) >= 4 { items } else { filled(List.push(items, step), step) }
  }
}

@doc = """
  Puts the same number in until there are four.
  """

pub impl BoxArgumentsTest.Filler for BoxArgumentsTest.ByOne {
  pub fn filled(filler :: BoxArgumentsTest.ByOne, items :: [i64]) -> [i64] {
    BoxArgumentsTest.Loops.filled(items, filler.step)
  }

  pub fn stored(filler :: BoxArgumentsTest.ByOne, counts :: %{i64 => i64}) -> %{i64 => i64} {
    Map.put(counts, 100, filler.step)
  }

  pub fn packed(filler :: BoxArgumentsTest.ByOne, basket :: BoxArgumentsTest.Basket) -> i64 {
    List.length(BoxArgumentsTest.Loops.filled(basket.items, filler.step)) + basket.count
  }
}

pub struct BoxArgumentsTest {
  use Zest.Case

  describe("what a method gets through a protocol value stays as it was, if it is") {
    test("a list") {
      assert(list_twice(1) == 4411)
      assert(list_twice(2) == 4412)
    }

    test("a map") {
      assert(map_twice(1) == 221)
    }

    test("a struct with a list") {
      assert(basket_twice(1) == 551)
    }

    test("a list that somebody else has, too") {
      assert(list_of_lists(1) == 4121)
    }
  }

  fn boxed(step :: i64) -> BoxArgumentsTest.Filler {
    %BoxArgumentsTest.ByOne{step: step}
  }

  # The direct calls give their argument away.
  fn list_twice(seed :: i64) -> i64 {
    filler = boxed(seed)
    items = [seed]
    first = BoxArgumentsTest.Filler.filled(filler, items)
    second = BoxArgumentsTest.Filler.filled(filler, items)
    direct = BoxArgumentsTest.Filler.filled(%BoxArgumentsTest.ByOne{step: 2}, [seed, 2])
    others = [7, 7]
    List.length(first) * 1000 + List.length(second) * 100 + List.length(items) * 10 + List.get(items, 0) + List.length(direct) + List.length(others) - 6
  }

  fn map_twice(seed :: i64) -> i64 {
    filler = boxed(seed)
    counts = %{seed => 1}
    first = BoxArgumentsTest.Filler.stored(filler, counts)
    second = BoxArgumentsTest.Filler.stored(filler, counts)
    direct = BoxArgumentsTest.Filler.stored(%BoxArgumentsTest.ByOne{step: 2}, %{seed => 2})
    Map.size(first) * 100 + Map.size(second) * 10 + Map.size(counts) + Map.size(direct) - 2
  }

  fn basket_twice(seed :: i64) -> i64 {
    filler = boxed(seed)
    basket = %BoxArgumentsTest.Basket{items: [seed], count: 1}
    first = BoxArgumentsTest.Filler.packed(filler, basket)
    second = BoxArgumentsTest.Filler.packed(filler, basket)
    direct = BoxArgumentsTest.Filler.packed(%BoxArgumentsTest.ByOne{step: 2}, %BoxArgumentsTest.Basket{items: [seed], count: 2})
    first * 100 + second * 10 + List.length(basket.items) + direct - 6
  }

  fn list_of_lists(seed :: i64) -> i64 {
    filler = boxed(seed)
    rows = [[seed], [seed, 2]]
    first = BoxArgumentsTest.Filler.filled(filler, List.get(rows, 0))
    direct = BoxArgumentsTest.Filler.filled(%BoxArgumentsTest.ByOne{step: 2}, [seed])
    List.length(first) * 1000 + List.length(List.get(rows, 0)) * 100 + List.length(List.get(rows, 1)) * 10 + List.get(List.get(rows, 0), 0) + List.length(direct) - 4
  }
}
