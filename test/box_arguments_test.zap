## A method that is called through a protocol value gets its arguments from
## somebody who goes on using them. That holds although another caller of the
## same method gives its arguments away. A struct that becomes a protocol value
## on the way into a function stays its owner's, too.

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

@doc = """
  Something that weighs something.
  """

pub protocol BoxArgumentsTest.Weighed {
  @doc = """
    How much it weighs.
    """

  fn weight(weighed) -> i64
}

@doc = """
  A basket weighs its items.
  """

pub impl BoxArgumentsTest.Weighed for BoxArgumentsTest.Basket {
  pub fn weight(basket :: BoxArgumentsTest.Basket) -> i64 {
    List.length(basket.items) + basket.count
  }
}

@doc = """
  A struct with a map.
  """

pub struct BoxArgumentsTest.Shelf {
  counts :: %{i64 => i64}
}

@doc = """
  A shelf weighs its entries.
  """

pub impl BoxArgumentsTest.Weighed for BoxArgumentsTest.Shelf {
  pub fn weight(shelf :: BoxArgumentsTest.Shelf) -> i64 {
    Map.size(shelf.counts)
  }
}

@doc = """
  A struct with another one that has a list.
  """

pub struct BoxArgumentsTest.Rack {
  basket :: BoxArgumentsTest.Basket
  name :: String
}

@doc = """
  A rack weighs one more than its basket.
  """

pub impl BoxArgumentsTest.Weighed for BoxArgumentsTest.Rack {
  pub fn weight(rack :: BoxArgumentsTest.Rack) -> i64 {
    List.length(rack.basket.items) + 1
  }
}

@doc = """
  Something that works on values of one type.
  """

pub protocol BoxArgumentsTest.Desk(member) {
  @doc = """
    What comes out for a value.
    """

  fn work(desk, value :: member) -> member
}

@doc = """
  A struct with a value of that type.
  """

pub struct BoxArgumentsTest.Tap(member) {
  last :: member
}

@doc = """
  A tap gives back what it gets.
  """

pub impl BoxArgumentsTest.Desk(member) for BoxArgumentsTest.Tap(member) {
  pub fn work(_tap :: BoxArgumentsTest.Tap(member), value :: member) -> member {
    value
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

  describe("a struct that a function gets as a protocol value stays as it was, if it is") {
    test("a parameter of the caller") {
      assert(parameter(%BoxArgumentsTest.Basket{items: [1, 2], count: 1}) == 33921)
    }

    test("a local with a map") {
      assert(local_with_a_map(5) == 11151)
    }

    test("a struct in a struct, and a field of one") {
      assert(rack_and_field(1) == 332921)
    }

    test("passed twice in one call") {
      assert(passed_twice(1) == 4921)
      assert(two_kinds(1) == 32921)
    }

    test("passed to a function that only borrows it") {
      assert(lent_twice(1) == 33921)
    }

    test("passed on by a pipe") {
      assert(piped(1) == 33921)
    }

    test("made for the call, with a type parameter") {
      assert(taps(1) == 222921)
    }
  }

  fn told(weighed :: BoxArgumentsTest.Weighed) -> i64 {
    BoxArgumentsTest.Weighed.weight(weighed)
  }

  fn lent(weighed :: borrowed BoxArgumentsTest.Weighed) -> i64 {
    BoxArgumentsTest.Weighed.weight(weighed)
  }

  fn both(first :: BoxArgumentsTest.Weighed, second :: BoxArgumentsTest.Weighed) -> i64 {
    BoxArgumentsTest.Weighed.weight(first) * 10 + BoxArgumentsTest.Weighed.weight(second)
  }

  # A list of the same size shows whether the one of the struct was freed.
  fn with_another(sum :: i64, items :: [i64]) -> i64 {
    other = [9, 9]
    sum * 1000 + List.get(other, 0) * 100 + List.length(items) * 10 + List.get(items, 0)
  }

  fn parameter(basket :: BoxArgumentsTest.Basket) -> i64 {
    first = told(basket)
    with_another(first * 10 + told(basket), basket.items)
  }

  fn local_with_a_map(value :: i64) -> i64 {
    shelf = %BoxArgumentsTest.Shelf{counts: %{1 => value}}
    first = told(shelf)
    second = told(shelf)
    other = %{1 => 9}
    first * 10000 + second * 1000 + Map.size(other) * 100 + Map.get(shelf.counts, 1, 0) * 10 + Map.size(shelf.counts)
  }

  fn rack_and_field(seed :: i64) -> i64 {
    rack = %BoxArgumentsTest.Rack{basket: %BoxArgumentsTest.Basket{items: [seed, 2], count: 0}, name: "rack"}
    first = told(rack)
    second = told(rack)
    with_another(first * 100 + second * 10 + told(rack.basket), rack.basket.items)
  }

  fn passed_twice(seed :: i64) -> i64 {
    basket = %BoxArgumentsTest.Basket{items: [seed, 2], count: 0}
    with_another(both(basket, basket) - 18, basket.items)
  }

  fn two_kinds(seed :: i64) -> i64 {
    basket = %BoxArgumentsTest.Basket{items: [seed, 2], count: 1}
    rack = %BoxArgumentsTest.Rack{basket: %BoxArgumentsTest.Basket{items: [seed], count: 0}, name: "rack"}
    with_another(both(basket, rack), basket.items)
  }

  fn lent_twice(seed :: i64) -> i64 {
    basket = %BoxArgumentsTest.Basket{items: [seed, 2], count: 1}
    first = lent(basket)
    with_another(first * 10 + lent(basket), basket.items)
  }

  fn piped(seed :: i64) -> i64 {
    basket = %BoxArgumentsTest.Basket{items: [seed, 2], count: 1}
    first = basket |> told()
    second = basket |> told()
    with_another(first * 10 + second, basket.items)
  }

  fn ask(desk :: BoxArgumentsTest.Desk([i64]), value :: [i64]) -> [i64] {
    BoxArgumentsTest.Desk.work(desk, value)
  }

  fn taps(seed :: i64) -> i64 {
    items = [seed, 5]
    first = ask(%BoxArgumentsTest.Tap([i64]){last: [3, 5]}, items)
    tap = %BoxArgumentsTest.Tap([i64]){last: items}
    second = ask(tap, items)
    third = ask(tap, tap.last)
    with_another(List.length(first) * 100 + List.length(second) * 10 + List.length(third), tap.last)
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
