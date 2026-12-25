## A tuple keeps what it holds for as long as it has a name. Taking it apart
## gives each part a name of its own, and what happens to the part under that
## name changes nothing in the tuple.
##
## A list that has only one name is changed in place by `List.push`. So every
## test here takes a list out of a tuple, pushes to it, and looks whether the
## tuple still holds what it held.

@doc = """
  A struct that holds a tuple.
  """

pub struct TupleValuesTest.Holder {
  pair :: {[i64], i64}
}

@doc = """
  A struct that holds a list.
  """

pub struct TupleValuesTest.Basket {
  items :: [i64]
  count :: i64
}

@doc = """
  A union that can hold a tuple.
  """

pub union TupleValuesTest.Found {
  Nothing,
  Pair :: {[i64], i64}
}

@doc = """
  What a function of these tests raises.
  """

@code Z9549

pub error TupleValuesTest.Refused {
  message :: String = "refused"
}

pub struct TupleValuesTest {
  use Zest.Case

  describe("a tuple is as it was after it has been taken apart") {
    test("by the functions that it was passed to") {
      assert(apart_in_calls(1) == 443)
    }

    test("in a pattern, after a function has done so") {
      assert(apart_after_call(1) == 443)
    }

    test("in patterns only") {
      assert(apart_in_patterns(1) == 443)
    }

    test("in the arms of a case") {
      assert(apart_in_cases(1) == 443)
    }

    test("under a second name") {
      assert(apart_under_two_names(1) == 443)
    }

    test("when a function has made it") {
      assert(apart_after_return(1) == 443)
    }

    test("when a function has passed it through") {
      assert(apart_after_pass(1) == 443)
    }

    test("when a branch has chosen it") {
      assert(apart_after_branch(1) == 443)
      assert(apart_after_branch(-1) == 221)
    }

    test("in an arm and behind the branch") {
      assert(apart_in_arm_and_behind(1) == 443)
      assert(apart_in_arm_and_behind(-1) == 143)
    }

    test("in each round of a function that calls itself") {
      assert(apart_in_rounds(3) == 443)
    }

    test("in a closure that is called again") {
      assert(apart_in_closure(1) == 443)
    }

    test("and changed one of its lists") {
      assert(apart_and_rebuilt(3) == 63)
    }
  }

  describe("a tuple is as it was after it has been taken apart when it came out of") {
    test("a list") {
      assert(apart_from_list(1) == 443)
    }

    test("a list that holds it twice") {
      assert(apart_from_list_with_both(1) == 443)
    }

    test("a map") {
      assert(apart_from_map(1) == 443)
    }

    test("a struct") {
      assert(apart_from_struct(1) == 443)
    }

    test("a union") {
      assert(apart_from_union(1) == 443)
    }

    test("another tuple") {
      assert(apart_from_tuple(1) == 443)
    }
  }

  describe("each part of a tuple keeps its own list") {
    test("two lists") {
      assert(two_lists(1) == 4332)
    }

    test("a map") {
      assert(map_part(1) == 221)
    }

    test("a struct with a list") {
      assert(struct_part(1) == 443)
    }

    test("a list that has a name of its own") {
      assert(part_with_a_name(1) == 4433)
    }
  }

  describe("the head of a function takes a tuple apart") {
    test("in its only clause") {
      assert(only_clause(1) == 443)
    }

    test("in one of its clauses") {
      assert(several_clauses(0) == 443)
      assert(several_clauses(1) == 443)
      assert(several_clauses(2) == 553)
    }

    test("and gives a part back") {
      assert(part_given_back(0) == 443)
      assert(part_given_back(5) == 553)
    }
  }

  describe("a call inside a try that raises leaves nothing to release") {
    test("where a tuple was expected") {
      assert(tuple_or_raise(1) == 4)
      assert(tuple_or_raise(-1) == 100)
    }

    test("where a tuple in a tuple was expected") {
      assert(nested_or_raise(1) == 5)
      assert(nested_or_raise(-1) == 100)
    }

    test("where a struct was expected") {
      assert(struct_or_raise(1) == 4)
      assert(struct_or_raise(-1) == 100)
    }
  }

  # -- helpers ----------------------------------------------------------------

  fn grown(items :: [i64]) -> i64 {
    List.length(List.push(items, 0))
  }

  fn grown_in(pair :: {[i64], i64}) -> i64 {
    {items, _} = pair
    List.length(List.push(items, 0))
  }

  fn apart_in_calls(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    first = grown_in(pair)
    second = grown_in(pair)
    {items, _} = pair
    first * 100 + second * 10 + List.length(items)
  }

  fn apart_after_call(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    first = grown_in(pair)
    {items, _} = pair
    second = grown(items)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_in_patterns(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    {items, _} = pair
    first = grown(items)
    {others, _} = pair
    second = grown(others)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_in_cases(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    first = case pair {
      {items, 1} -> grown(items)
      {_, count} -> count
    }
    second = case pair {
      {_, 5} -> 0
      {items, _} -> grown(items)
    }
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_under_two_names(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    other = pair
    {items, _} = pair
    first = grown(items)
    {others, _} = other
    second = grown(others)
    {again, _} = other
    first * 100 + second * 10 + List.length(again)
  }

  fn made(seed :: i64) -> {[i64], i64} {
    {[seed, 2, 3], seed}
  }

  fn apart_after_return(seed :: i64) -> i64 {
    pair = made(seed)
    {items, _} = pair
    first = grown(items)
    second = grown_in(pair)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn same(pair :: {[i64], i64}) -> {[i64], i64} {
    pair
  }

  fn apart_after_pass(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    other = same(pair)
    first = grown_in(other)
    second = grown_in(pair)
    {again, _} = other
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_after_branch(seed :: i64) -> i64 {
    pair = if seed > 0 { {[seed, 2, 3], seed} } else { {[9], 9} }
    first = grown_in(pair)
    second = grown_in(pair)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_in_arm_and_behind(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    first = if seed > 0 {
      {items, _} = pair
      grown(items)
    } else {
      1
    }
    second = grown_in(pair)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_in_rounds(times :: i64) -> i64 {
    rounds({[1, 2, 3], 1}, times, 0)
  }

  fn rounds(pair :: {[i64], i64}, times :: i64, seen :: i64) -> i64 {
    {items, _} = pair
    case times {
      0 -> seen + List.length(items)
      3 -> rounds(pair, 2, grown(items) * 100)
      2 -> rounds(pair, 1, seen + grown(items) * 10)
      _ -> rounds(pair, times - 1, seen)
    }
  }

  fn called(callback :: fn(i64) -> i64, value :: i64) -> i64 {
    callback(value)
  }

  fn apart_in_closure(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    callback = fn(_value :: i64) -> i64 {
      {items, _} = pair
      List.length(List.push(items, 0))
    }
    first = called(callback, 1)
    second = called(callback, 2)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_and_rebuilt(times :: i64) -> i64 {
    start = {[1, 2, 3], 0}
    {items, count} = rebuilt(start, times)
    {again, _} = start
    added = List.length(items) + count - times
    added * 10 + List.length(again)
  }

  fn rebuilt(pair :: {[i64], i64}, times :: i64) -> {[i64], i64} {
    {items, count} = pair
    if times == 0 {
      {items, count}
    } else {
      rebuilt({List.push(items, times), count + 1}, times - 1)
    }
  }

  fn apart_from_list(seed :: i64) -> i64 {
    pairs = [{[seed, 2, 3], seed}]
    first = grown_in(List.get(pairs, 0))
    {items, _} = List.get(pairs, 0)
    second = grown(items)
    {again, _} = List.get(pairs, 0)
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_from_list_with_both(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    pairs = [pair, pair]
    first = grown_in(List.get(pairs, 0))
    second = grown_in(List.get(pairs, 1))
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_from_map(seed :: i64) -> i64 {
    pairs = %{one: {[seed, 2, 3], seed}}
    first = grown_in(Map.get(pairs, :one, {[], 0}))
    {items, _} = Map.get(pairs, :one, {[], 0})
    second = grown(items)
    {again, _} = Map.get(pairs, :one, {[], 0})
    first * 100 + second * 10 + List.length(again)
  }

  fn apart_from_struct(seed :: i64) -> i64 {
    holder = %TupleValuesTest.Holder{pair: {[seed, 2, 3], seed}}
    {items, _} = holder.pair
    first = grown(items)
    second = grown_in(holder.pair)
    {again, _} = holder.pair
    first * 100 + second * 10 + List.length(again)
  }

  fn grown_in_found(found :: TupleValuesTest.Found) -> i64 {
    case found {
      TupleValuesTest.Found.Pair(pair) -> grown_in(pair)
      TupleValuesTest.Found.Nothing -> 0
    }
  }

  fn apart_from_union(seed :: i64) -> i64 {
    found = TupleValuesTest.Found.Pair({[seed, 2, 3], seed})
    first = grown_in_found(found)
    second = grown_in_found(found)
    again = case found {
      TupleValuesTest.Found.Pair(pair) -> {
        {items, _} = pair
        List.length(items)
      }
      TupleValuesTest.Found.Nothing -> 0
    }
    first * 100 + second * 10 + again
  }

  fn apart_from_tuple(seed :: i64) -> i64 {
    outer = {{[seed, 2, 3], seed}, 5}
    {inner, _} = outer
    first = grown_in(inner)
    {{items, _}, _} = outer
    second = grown(items)
    {again, _} = inner
    first * 100 + second * 10 + List.length(again)
  }

  fn two_lists(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], [5, 6]}
    {left, _} = pair
    first = grown(left)
    {_, right} = pair
    second = grown(right)
    {again, others} = pair
    first * 1000 + second * 100 + List.length(again) * 10 + List.length(others)
  }

  fn map_part(seed :: i64) -> i64 {
    pair = {%{one: seed}, seed}
    {items, _} = pair
    first = Map.size(Map.put(items, :two, 2))
    {others, _} = pair
    second = Map.size(Map.put(others, :three, 3))
    {again, _} = pair
    first * 100 + second * 10 + Map.size(again)
  }

  fn struct_part(seed :: i64) -> i64 {
    pair = {%TupleValuesTest.Basket{items: [seed, 2, 3], count: seed}, seed}
    {basket, _} = pair
    first = grown(basket.items)
    {other, _} = pair
    second = grown(other.items)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again.items)
  }

  fn part_with_a_name(seed :: i64) -> i64 {
    items = [seed, 2, 3]
    pair = {items, seed}
    first = grown_in(pair)
    second = grown(items)
    {again, _} = pair
    first * 1000 + second * 100 + List.length(items) * 10 + List.length(again)
  }

  fn grown_in_head({items, _} :: {[i64], i64}) -> i64 {
    List.length(List.push(items, 0))
  }

  fn only_clause(seed :: i64) -> i64 {
    pair = {[seed, 2, 3], seed}
    first = grown_in_head(pair)
    second = grown_in_head(pair)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn grown_by_kind({items, 0} :: {[i64], i64}) -> i64 {
    List.length(List.push(items, 0))
  }

  fn grown_by_kind({items, 1} :: {[i64], i64}) -> i64 {
    List.length(List.push(items, 1))
  }

  fn grown_by_kind({items, count} :: {[i64], i64}) -> i64 {
    List.length(List.push(List.push(items, count), count))
  }

  fn several_clauses(kind :: i64) -> i64 {
    pair = {[7, 2, 3], kind}
    first = grown_by_kind(pair)
    second = grown_by_kind(pair)
    {again, _} = pair
    first * 100 + second * 10 + List.length(again)
  }

  fn list_of({0, items} :: {i64, [i64]}) -> [i64] {
    items
  }

  fn list_of({count, items} :: {i64, [i64]}) -> [i64] {
    List.push(items, count)
  }

  fn part_given_back(count :: i64) -> i64 {
    pair = {count, [7, 2, 3]}
    first = list_of(pair)
    second = list_of(pair)
    {_, again} = pair
    grown(first) * 100 + grown(second) * 10 + List.length(again)
  }

  fn risky(seed :: i64) -> {[i64], i64} {
    if seed < 0 {
      raise %TupleValuesTest.Refused{message: "negative"}
    } else {
      {[seed, 2, 3], seed}
    }
  }

  fn tuple_or_raise(seed :: i64) -> i64 {
    try {
      {items, count} = risky(seed)
      List.length(items) + count
    } rescue {
      _refused :: TupleValuesTest.Refused -> 100
    }
  }

  fn risky_nested(seed :: i64) -> {{Atom, [i64]}, %{i64 => i64}} {
    if seed < 0 {
      raise %TupleValuesTest.Refused{message: "negative"}
    } else {
      {{:ok, [seed, 2, 3]}, %{1 => 2}}
    }
  }

  fn nested_or_raise(seed :: i64) -> i64 {
    try {
      {{_, items}, counts} = risky_nested(seed)
      List.length(items) + Map.get(counts, 1, 0)
    } rescue {
      _refused :: TupleValuesTest.Refused -> 100
    }
  }

  fn risky_struct(seed :: i64) -> TupleValuesTest.Basket {
    if seed < 0 {
      raise %TupleValuesTest.Refused{message: "negative"}
    } else {
      %TupleValuesTest.Basket{items: [seed, 2, 3], count: seed}
    }
  }

  fn struct_or_raise(seed :: i64) -> i64 {
    try {
      basket = risky_struct(seed)
      List.length(basket.items) + basket.count
    } rescue {
      _refused :: TupleValuesTest.Refused -> 100
    }
  }
}
