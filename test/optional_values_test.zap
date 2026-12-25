## A value that may be nil keeps what it holds for as long as it has a name. An
## arm behind `nil` gives the value that is there a name of its own, and what
## happens to it under that name changes nothing in the other.
##
## A list that has only one name is changed in place by `List.push`. So these
## tests take a list out of a value that may be nil, push to it, and look
## whether the value still holds what it held.

@doc = """
  A struct that holds a list.
  """

pub struct OptionalValuesTest.Basket {
  items :: [i64]
  count :: i64
}

@doc = """
  A struct with a list that may be missing.
  """

pub struct OptionalValuesTest.Shelf {
  items :: [i64] | nil
}

@doc = """
  A struct that holds itself: its children are cells of their own.
  """

pub struct OptionalValuesTest.Tree {
  value :: i64
  left :: OptionalValuesTest.Tree | nil
  right :: OptionalValuesTest.Tree | nil
}

pub struct OptionalValuesTest {
  use Zest.Case

  describe("a list or nil is as it was after a case has found the list") {
    test("in functions that it was passed to") {
      assert(found_in_calls(1) == 443)
    }

    test("in patterns only") {
      assert(found_in_patterns(1) == 443)
    }

    test("under a second name") {
      assert(found_under_two_names(1) == 443)
    }

    test("when a function has passed it through") {
      assert(found_after_pass(1) == 443)
    }

    test("in each round of a function that calls itself") {
      assert(found_in_rounds(3) == 443)
    }

    test("in a closure that is called again") {
      assert(found_in_closure(1) == 443)
    }

    test("in a function with a clause for nil") {
      assert(found_in_clauses(1) == 443)
    }
  }

  describe("a list or nil is as it was when it came out of") {
    test("a struct") {
      assert(found_in_struct(1) == 443)
    }

    test("a tuple") {
      assert(found_in_tuple(1) == 443)
    }
  }

  describe("what may be nil can be") {
    test("a map") {
      assert(map_or_nil(1) == 221)
      assert(map_or_nil(0) == 0)
    }

    test("a struct with a list") {
      assert(struct_or_nil(1) == 443)
      assert(struct_or_nil(-1) == 0)
    }

    test("a tuple, which the pattern takes apart") {
      assert(tuple_or_nil(1) == 443)
      assert(tuple_or_nil(-1) == 0)
    }

    test("a list, which the pattern takes apart") {
      assert(first_or_nothing(numbers(4)) == 4)
      assert(first_or_nothing(numbers(0)) == 0)
    }

    test("a number") {
      assert(number_or_nil(nil) == 0)
      assert(number_or_nil(7) == 8)
    }

    test("nil itself, for a function that takes it over") {
      assert(given_away(4) == 121)
    }
  }

  describe("a case over a tree or nil") {
    test("can read the same tree again") {
      tree = branch(3, nil, nil)
      assert(value_of(tree) + value_of(tree) == 6)
    }

    test("goes down to the leaves, twice") {
      tree = branch(1, branch(2, nil, nil), branch(3, branch(4, nil, nil), nil))
      assert(sum(tree) == 10)
      assert(sum(tree) == 10)
    }

    test("looks at a child and at the same child again") {
      tree = branch(1, branch(2, nil, nil), nil)
      assert(left_twice(tree) == 22)
      assert(left_twice(branch(1, nil, nil)) == 0)
    }

    test("gives a child back") {
      tree = branch(1, branch(2, branch(5, nil, nil), nil), nil)
      child = left_of(tree)
      assert(sum(child) == 7)
      assert(sum(tree) == 8)
    }
  }

  describe("nothing is left over of a tree or nil") {
    test("that a case has looked at") {
      assert_no_leaks {
        tree = branch(1, branch(2, nil, nil), branch(3, nil, nil))
        first = sum(tree)
        second = sum(tree)
        assert(first + second == 12)
      }
    }

    test("that nothing has looked at") {
      assert_no_leaks {
        tree = branch(1, branch(2, nil, nil), nil)
        assert(sum(nil) == 0)
      }
    }
  }

  fn numbers(0 :: i64) -> [i64] | nil {
    nil
  }

  fn numbers(seed :: i64) -> [i64] | nil {
    [seed, 2, 3]
  }

  fn longer(maybe :: [i64] | nil) -> i64 {
    case maybe {
      nil -> 0
      items -> List.length(List.push(items, 9))
    }
  }

  fn length(maybe :: [i64] | nil) -> i64 {
    case maybe {
      nil -> 0
      items -> List.length(items)
    }
  }

  fn same(maybe :: [i64] | nil) -> [i64] | nil {
    maybe
  }

  fn found_in_calls(seed :: i64) -> i64 {
    maybe = numbers(seed)
    longer(maybe) * 100 + longer(maybe) * 10 + length(maybe)
  }

  fn found_in_patterns(seed :: i64) -> i64 {
    maybe = numbers(seed)
    grown = case maybe {
      nil -> [0]
      items -> List.push(items, 9)
    }
    again = case maybe {
      nil -> [0]
      items -> List.push(items, 8)
    }
    kept = case maybe {
      nil -> [0]
      items -> items
    }
    List.length(grown) * 100 + List.length(again) * 10 + List.length(kept)
  }

  fn found_under_two_names(seed :: i64) -> i64 {
    maybe = numbers(seed)
    other = maybe
    longer(maybe) * 100 + longer(other) * 10 + length(maybe)
  }

  fn found_after_pass(seed :: i64) -> i64 {
    maybe = numbers(seed)
    first = case same(maybe) {
      nil -> 0
      items -> List.length(List.push(items, 9))
    }
    second = case same(maybe) {
      nil -> 0
      items -> List.length(List.push(items, 8))
    }
    first * 100 + second * 10 + length(maybe)
  }

  fn found_in_rounds(times :: i64) -> i64 {
    maybe = numbers(times)
    rounds(maybe, times, 0) * 111 - 1
  }

  fn rounds(maybe :: [i64] | nil, times :: i64, last :: i64) -> i64 {
    case times {
      0 -> last
      _ -> rounds(maybe, times - 1, longer(maybe))
    }
  }

  fn found_in_closure(seed :: i64) -> i64 {
    maybe = numbers(seed)
    grown = fn(value :: i64) -> i64 {
      case maybe {
        nil -> 0
        items -> List.length(List.push(items, value))
      }
    }
    grown(9) * 100 + grown(8) * 10 + length(maybe)
  }

  fn grown_in_clause(nil) -> i64 {
    0
  }

  fn grown_in_clause(items :: [i64]) -> i64 {
    List.length(List.push(items, 9))
  }

  fn found_in_clauses(seed :: i64) -> i64 {
    maybe = numbers(seed)
    grown_in_clause(maybe) * 100 + grown_in_clause(maybe) * 10 + length(maybe)
  }

  fn found_in_struct(seed :: i64) -> i64 {
    shelf = %OptionalValuesTest.Shelf{items: numbers(seed)}
    longer(shelf.items) * 100 + longer(shelf.items) * 10 + length(shelf.items)
  }

  fn found_in_tuple(seed :: i64) -> i64 {
    pair = {numbers(seed), seed}
    {first, _} = pair
    {second, _} = pair
    {third, _} = pair
    longer(first) * 100 + longer(second) * 10 + length(third)
  }

  fn scores(0 :: i64) -> %{i64 => i64} | nil {
    nil
  }

  fn scores(seed :: i64) -> %{i64 => i64} | nil {
    %{seed => 2}
  }

  fn larger(maybe :: %{i64 => i64} | nil, key :: i64) -> i64 {
    case maybe {
      nil -> 0
      map -> Map.size(Map.put(map, key, 1))
    }
  }

  fn map_or_nil(seed :: i64) -> i64 {
    maybe = scores(seed)
    kept = case maybe {
      nil -> 0
      map -> Map.size(map)
    }
    larger(maybe, 8) * 100 + larger(maybe, 9) * 10 + kept
  }

  fn basket(seed :: i64) -> OptionalValuesTest.Basket | nil {
    if seed > 0 { %OptionalValuesTest.Basket{items: [seed, 2, 3], count: seed} } else { nil }
  }

  fn struct_or_nil(seed :: i64) -> i64 {
    maybe = basket(seed)
    first = case maybe {
      nil -> 0
      found -> List.length(List.push(found.items, 9))
    }
    second = case maybe {
      nil -> 0
      found -> List.length(List.push(found.items, 8))
    }
    third = case maybe {
      nil -> 0
      found -> List.length(found.items)
    }
    first * 100 + second * 10 + third
  }

  fn pair_or_nil(seed :: i64) -> {[i64], i64} | nil {
    if seed > 0 { {[seed, 2, 3], seed} } else { nil }
  }

  fn tuple_or_nil(seed :: i64) -> i64 {
    maybe = pair_or_nil(seed)
    first = case maybe {
      nil -> 0
      {items, _} -> List.length(List.push(items, 9))
    }
    second = case maybe {
      nil -> 0
      {items, _} -> List.length(List.push(items, 8))
    }
    third = case maybe {
      nil -> 0
      {items, _} -> List.length(items)
    }
    first * 100 + second * 10 + third
  }

  fn first_or_nothing(maybe :: [i64] | nil) -> i64 {
    case maybe {
      nil -> 0
      [first | _] -> first
      _ -> -1
    }
  }

  fn number_or_nil(maybe :: i64 | nil) -> i64 {
    case maybe {
      nil -> 0
      number -> number + 1
    }
  }

  fn with_one_more(maybe :: unique [i64] | nil, number :: i64) -> [i64] | nil {
    case maybe {
      nil -> [number]
      items -> List.push(items, number)
    }
  }

  fn given_away(number :: i64) -> i64 {
    nothing = nil
    first = with_one_more(nil, number)
    before = length(first)
    second = with_one_more(first, 2)
    third = with_one_more(nothing, 3)
    before * 100 + length(second) * 10 + length(third)
  }

  fn branch(value :: i64, left :: OptionalValuesTest.Tree | nil, right :: OptionalValuesTest.Tree | nil) -> OptionalValuesTest.Tree {
    %OptionalValuesTest.Tree{value: value, left: left, right: right}
  }

  fn value_of(tree :: OptionalValuesTest.Tree | nil) -> i64 {
    case tree {
      nil -> 0
      node -> node.value
    }
  }

  fn sum(tree :: OptionalValuesTest.Tree | nil) -> i64 {
    case tree {
      nil -> 0
      node -> node.value + sum(node.left) + sum(node.right)
    }
  }

  fn left_twice(tree :: OptionalValuesTest.Tree) -> i64 {
    first = case tree.left {
      nil -> 0
      node -> node.value
    }
    second = case tree.left {
      nil -> 0
      node -> node.value
    }
    first * 10 + second
  }

  fn left_of(tree :: OptionalValuesTest.Tree) -> OptionalValuesTest.Tree | nil {
    case tree.left {
      nil -> nil
      node -> node
    }
  }
}
