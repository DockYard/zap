## What a pattern takes out of a value is as good as the value: it can be changed,
## returned and kept, and the value stays what it was. That holds in the head of a
## function and in an arm, and for a part of a part.
##
## The pattern of a generic struct names only the struct. What is in its fields
## stands in the type of the value.

@doc = """
  A generic struct.
  """

pub struct PatternPartsTest.Crate(item) {
  value :: item
  size :: i64
}

@doc = """
  A generic struct with a name without a dot. An update of one with a dot sets the
  fields that it does not name to their defaults (#459).
  """

pub struct PatternPartsCrate(item) {
  value :: item
  size :: i64
}

@doc = """
  A struct with a list and a map.
  """

pub struct PatternPartsTest.Shelf {
  items :: [i64]
  counts :: %{i64 => i64}
}

pub struct PatternPartsTest {
  use Zest.Case

  describe("a list pattern of an exact length binds") {
    test("lists in a list") {
      rows = [[1, 2], [3]]
      assert(joined(rows) == 21)
      assert(joined([[1, 2]]) == 1)
      assert(joined([]) == 0)
      assert(List.length(List.get(rows, 0)) == 2)
      assert(List.length(List.get(rows, 1)) == 1)
    }

    test("lists in tuples in a list") {
      assert(told_of_one(1) == 473)
      assert(told_of_two(1) == 412)
    }

    test("lists in the head of a function") {
      rows = [[1, 2], [3]]
      assert(two_rows(rows) == 31)
      assert(two_rows([[1]]) == 0)
      assert(two_rows(rows) == 31)
    }
  }

  describe("a list pattern with a rest binds") {
    test("tuples and the rest") {
      pairs = [{[1, 2], 5}, {[3], 6}, {[4], 7}]
      assert(first_and_rest(pairs) == 2522)
      assert(first_and_rest(pairs) == 2522)
    }

    test("structs and the rest") {
      crates = [crate([1, 2]), crate([3])]
      assert(first_crate(crates) == 321)
      assert(List.length(List.get(crates, 0).value) == 2)
    }
  }

  describe("the pattern of a generic struct binds what is in this one") {
    test("in an arm") {
      full = crate([1, 2])
      assert(opened_in_an_arm(full) == 322)
      assert(List.length(any_in_an_arm(full)) == 2)
      assert(any_in_an_arm(words("a")) == "a!")
      assert(List.length(full.value) == 2)
    }

    test("in a tuple") {
      full = crate([1, 2])
      assert(in_a_tuple_in_an_arm({full, 5}) == 325)
      assert(List.length(full.value) == 2)
    }

    test("in another one") {
      full = crate([1, 2])
      outer = %PatternPartsTest.Crate(PatternPartsTest.Crate([i64])){value: full, size: 6}
      assert(in_a_crate_in_an_arm(outer) == 326)
      assert(List.length(full.value) == 2)
      assert(List.length(outer.value.value) == 2)
    }

    test("when a tuple or a map is in it") {
      pair = %PatternPartsTest.Crate({[i64], i64}){value: {[1, 2], 7}, size: 1}
      assert(pair_in_a_crate(pair) == 327)
      counts = %PatternPartsTest.Crate(%{i64 => i64}){value: %{1 => 5}, size: 1}
      assert(map_in_a_crate(counts) == 21)
      assert(Map.size(counts.value) == 1)
    }

    test("when it may be nil") {
      assert(crate_or_nil(crate([1, 2])) == 32)
      assert(crate_or_nil(nil) == 0)
    }

    test("in the payload of a union") {
      assert(crate_in_an_option(Option(PatternPartsTest.Crate([i64])).Some(crate([1, 2]))) == 32)
      assert(crate_in_an_option(Option(PatternPartsTest.Crate([i64])).None) == 0)
    }

    test("in the parameter of a closure") {
      size = fn(%PatternPartsTest.Crate{value: value} :: PatternPartsTest.Crate([i64])) -> i64 { List.length(value) }
      assert(size(crate([1, 2])) == 2)
      assert(size(crate([1])) == 1)
    }
  }

  describe("an update of a generic struct") {
    test("keeps the fields that it does not name") {
      assert(updated_number(1) == 2215)
      assert(updated_list(1) == 3321)
      assert(updated_twice(1) == 3325)
    }
  }

  describe("a literal of a generic struct without type arguments") {
    test("holds what its fields say") {
      assert(literal_without_arguments(1) == 213)
      assert(literal_of_a_call(1) == 313)
      assert(literal_in_a_tuple(1) == 215)
      assert(literal_for_a_generic_function(1) == 21)
    }

    test("is what its place asks for") {
      small = small_number()
      assert(small.value == (7 :: u8))
      assert(small.size == 1)
    }
  }

  # The result of a generic function has a type only once the function has been
  # made for its arguments.
  describe("a pattern takes a collection apart that a generic call is part of") {
    test("a list") {
      assert(call_in_a_list(1) == 4326)
      assert(call_first_in_a_list(1) == 4226)
      assert(calls_alone_in_a_list(1) == 3215)
      assert(call_in_a_cons(1) == 4226)
    }

    test("a map") {
      assert(call_in_a_map(1) == 3221)
    }
  }

  describe("a map pattern binds") {
    test("a list in an arm") {
      rows = %{inner: [1, 2], outer: [3]}
      assert(list_in_a_map(rows) == 32)
      assert(list_in_a_map(rows) == 32)
      assert(list_in_a_map(%{outer: [3]}) == 0)
      assert(List.length(Map.get(rows, :inner, [])) == 2)
    }

    test("a list in the head of a function") {
      rows = %{inner: [1, 2]}
      assert(list_in_a_map_in_a_head(rows) == 32)
      assert(list_in_a_map_in_a_head(%{outer: [3]}) == 0)
      assert(List.length(Map.get(rows, :inner, [])) == 2)
    }

    test("what is in a tuple or a struct in the map") {
      assert(tuple_in_a_map(%{1 => {[1, 2], 5}}) == 325)
      assert(crate_in_a_map(%{1 => crate([1, 2])}) == 32)
    }
  }

  describe("a pattern behind an arm for nil binds") {
    test("lists in a list") {
      assert(rows_or_nil(1) == 32)
      assert(rows_or_nil(0) == 22)
    }

    test("lists in a map") {
      assert(map_or_nil(1) == 32)
      assert(map_or_nil(0) == 22)
    }
  }

  describe("a second name in a pattern keeps what it stands for") {
    test("when the first name of a list is used up") {
      assert(second_name_of_a_list(1) == 23)
    }

    test("when the first name of a map is used up") {
      assert(second_name_of_a_map(1) == 12)
    }

    test("when it stands for a value that was made there") {
      assert(name_of_a_new_list(1) == 224)
      assert(name_of_a_new_list(5) == 224)
    }

    test("when a part has it") {
      shelf = %PatternPartsTest.Shelf{items: [1, 2], counts: %{1 => 5}}
      assert(second_name_of_a_part(shelf) == 232)
      assert(List.length(shelf.items) == 2)
      assert(Map.size(shelf.counts) == 1)
    }

    test("in a loop") {
      assert(names_in_a_loop([1], 4) == 2345)
    }

    test("behind a guard") {
      assert(name_behind_a_guard([1, 2]) == 23)
      assert(name_behind_a_guard([1, 2, 3]) == 3)
    }
  }

  fn crate(items :: [i64]) -> PatternPartsTest.Crate([i64]) {
    %PatternPartsTest.Crate([i64]){value: items, size: 2}
  }

  fn words(text :: String) -> PatternPartsTest.Crate(String) {
    %PatternPartsTest.Crate(String){value: text <> "!", size: 2}
  }

  # The lists that a pattern has taken out grow. They must not grow in the list
  # that they came from.
  fn joined(rows :: [[i64]]) -> i64 {
    case rows {
      [] -> 0
      [first] -> List.length(List.push(first, 9)) - List.length(first)
      [first, second] -> {
        longer = List.append(first, second)
        List.length(first) * 10 + List.length(longer) - List.length(second) - 1
      }
      _ -> -1
    }
  }

  # These lists are no parameters: an arm with a fixed number of elements does
  # not compile for a parameter with lists in its tuples (#688).
  fn told_of_one(seed :: i64) -> i64 {
    items = [seed, 2, 3]
    pairs = [{items, 7}]
    case pairs {
      [{list, count}] -> List.length(List.push(list, 9)) * 100 + count * 10 + List.length(items)
      _ -> 0
    }
  }

  fn told_of_two(seed :: i64) -> i64 {
    items = [seed, 2]
    pairs = [{items, 5}, {[3], 6}]
    case pairs {
      [{list, count}, {others, more}] -> {
        both = List.append(list, others)
        (List.length(both) * 10 + count + more) * 10 + List.length(items)
      }
      _ -> 0
    }
  }

  fn two_rows([first, second] :: [[i64]]) -> i64 {
    List.length(List.push(first, 9)) * 10 + List.length(second)
  }

  fn two_rows(_rows :: [[i64]]) -> i64 {
    0
  }

  fn first_and_rest(pairs :: [{[i64], i64}]) -> i64 {
    case pairs {
      [{items, count} | rest] -> List.length(items) * 1000 + count * 100 + List.length(rest) * 10 + List.length(items)
      _ -> 0
    }
  }

  fn first_crate(crates :: [PatternPartsTest.Crate([i64])]) -> i64 {
    case crates {
      [%PatternPartsTest.Crate{value: value} | rest] -> {
        longer = List.push(value, 9)
        List.length(longer) * 100 + List.length(value) * 10 + List.length(rest)
      }
      _ -> 0
    }
  }

  fn opened_in_an_arm(crate :: PatternPartsTest.Crate([i64])) -> i64 {
    case crate {
      %PatternPartsTest.Crate{value: value, size: size} -> {
        longer = List.push(value, 9)
        List.length(longer) * 100 + List.length(value) * 10 + size
      }
    }
  }

  fn any_in_an_arm(crate :: PatternPartsTest.Crate(anything)) -> anything {
    case crate { %PatternPartsTest.Crate{value: value} -> value }
  }

  fn in_a_tuple_in_an_arm(pair :: {PatternPartsTest.Crate([i64]), i64}) -> i64 {
    case pair {
      {%PatternPartsTest.Crate{value: value}, number} -> {
        longer = List.push(value, 9)
        List.length(longer) * 100 + List.length(value) * 10 + number
      }
    }
  }

  fn in_a_crate_in_an_arm(crate :: PatternPartsTest.Crate(PatternPartsTest.Crate([i64]))) -> i64 {
    case crate {
      %PatternPartsTest.Crate{value: %PatternPartsTest.Crate{value: value}, size: size} -> {
        longer = List.push(value, 9)
        List.length(longer) * 100 + List.length(value) * 10 + size
      }
    }
  }

  fn plain_crate(items :: [i64]) -> PatternPartsCrate([i64]) {
    %PatternPartsCrate([i64]){value: items, size: 2}
  }

  fn updated_number(seed :: i64) -> i64 {
    first = plain_crate([seed, 2])
    second = %PatternPartsCrate([i64]){first | size: 5}
    List.length(first.value) * 1000 + List.length(second.value) * 100 + List.get(second.value, 0) * 10 + second.size
  }

  fn updated_list(seed :: i64) -> i64 {
    first = plain_crate([seed, 2])
    second = %PatternPartsCrate([i64]){first | value: List.push(first.value, 9)}
    third = List.push(second.value, 4)
    List.length(second.value) * 1000 + (List.length(third) - 1) * 100 + List.length(first.value) * 10 + List.get(first.value, 0)
  }

  fn updated_twice(seed :: i64) -> i64 {
    first = plain_crate([seed, 2])
    second = %PatternPartsCrate([i64]){first | value: List.push(first.value, 9)}
    third = %PatternPartsCrate([i64]){second | size: 5}
    List.length(third.value) * 1000 + List.length(second.value) * 100 + List.length(first.value) * 10 + third.size
  }

  fn literal_without_arguments(seed :: i64) -> i64 {
    crate = %PatternPartsTest.Crate{value: [seed, 1], size: seed}
    other = [9, 9, 9]
    List.length(crate.value) * 100 + List.get(crate.value, 0) * 10 + List.length(other)
  }

  fn literal_of_a_call(seed :: i64) -> i64 {
    items = [seed, 1]
    crate = %PatternPartsTest.Crate{value: List.push(items, 2), size: seed}
    longer = List.push(crate.value, 3)
    List.length(crate.value) * 100 + (List.length(longer) - 3) * 10 + List.length(items) + 1
  }

  fn literal_in_a_tuple(seed :: i64) -> i64 {
    items = [seed, 1]
    {crate, number} = {%PatternPartsTest.Crate{value: items, size: seed}, 5}
    longer = List.push(crate.value, 3)
    List.length(items) * 100 + (List.length(longer) - 2) * 10 + number
  }

  fn literal_for_a_generic_function(seed :: i64) -> i64 {
    items = [seed, 1]
    value = any_in_an_arm(%PatternPartsTest.Crate{value: items, size: seed})
    longer = List.push(value, 3)
    List.length(items) * 10 + List.length(longer) - 2
  }

  fn small_number() -> PatternPartsTest.Crate(u8) {
    %PatternPartsTest.Crate{value: 7, size: 1}
  }

  fn same(value :: anything) -> anything {
    value
  }

  # The list of the first pair grows, and stays what it was in the pair.
  fn first_pair(pairs :: [{[i64], i64}]) -> i64 {
    case pairs {
      [{items, count} | rest] -> {
        longer = List.push(List.push(items, 8), 9)
        List.length(longer) * 1000 + (List.length(rest) + 1) * 100 + List.length(items) * 10 + count
      }
      _ -> 0
    }
  }

  fn call_in_a_list(seed :: i64) -> i64 {
    pairs = [{[seed, 4], 6}, same({[6], 2}), {[7], 1}]
    first_pair(pairs)
  }

  fn call_first_in_a_list(seed :: i64) -> i64 {
    pairs = [same({[seed, 4], 6}), {[6], 2}]
    first_pair(pairs)
  }

  fn calls_alone_in_a_list(seed :: i64) -> i64 {
    pairs = [same({[seed], 5}), same({[6], 2})]
    first_pair(pairs)
  }

  fn call_in_a_cons(seed :: i64) -> i64 {
    rest = [{[6], 2}]
    pairs = [same({[seed, 4], 6}) | rest]
    first_pair(pairs)
  }

  fn call_in_a_map(seed :: i64) -> i64 {
    rows = %{1 => same([seed, 4]), 2 => [5]}
    case rows {
      %{1 => items} -> {
        longer = List.push(items, 9)
        List.length(longer) * 1000 + Map.size(rows) * 100 + List.length(items) * 10 + List.get(items, 0)
      }
      _ -> 0
    }
  }

  fn pair_in_a_crate(crate :: PatternPartsTest.Crate({[i64], i64})) -> i64 {
    case crate {
      %PatternPartsTest.Crate{value: {items, count}} -> {
        longer = List.push(items, 9)
        List.length(longer) * 100 + List.length(items) * 10 + count
      }
    }
  }

  fn map_in_a_crate(crate :: PatternPartsTest.Crate(%{i64 => i64})) -> i64 {
    case crate {
      %PatternPartsTest.Crate{value: counts} -> {
        more = Map.put(counts, 2, 6)
        Map.size(more) * 10 + Map.size(counts)
      }
    }
  }

  fn crate_or_nil(maybe :: PatternPartsTest.Crate([i64]) | nil) -> i64 {
    case maybe {
      nil -> 0
      %PatternPartsTest.Crate{value: value} -> {
        longer = List.push(value, 9)
        List.length(longer) * 10 + List.length(value)
      }
    }
  }

  fn crate_in_an_option(maybe :: Option(PatternPartsTest.Crate([i64]))) -> i64 {
    case maybe {
      Option.Some(%PatternPartsTest.Crate{value: value}) -> {
        longer = List.push(value, 9)
        List.length(longer) * 10 + List.length(value)
      }
      Option.None -> 0
    }
  }

  fn list_in_a_map(rows :: %{Atom => [i64]}) -> i64 {
    case rows {
      %{inner: items} -> {
        longer = List.push(items, 9)
        List.length(longer) * 10 + List.length(items)
      }
      _ -> 0
    }
  }

  fn list_in_a_map_in_a_head(%{inner: items} :: %{Atom => [i64]}) -> i64 {
    longer = List.push(items, 9)
    List.length(longer) * 10 + List.length(items)
  }

  fn list_in_a_map_in_a_head(_rows :: %{Atom => [i64]}) -> i64 {
    0
  }

  fn tuple_in_a_map(pairs :: %{i64 => {[i64], i64}}) -> i64 {
    case pairs {
      %{1 => {items, count}} -> {
        longer = List.push(items, 9)
        List.length(longer) * 100 + List.length(items) * 10 + count
      }
      _ -> 0
    }
  }

  fn crate_in_a_map(crates :: %{i64 => PatternPartsTest.Crate([i64])}) -> i64 {
    case crates {
      %{1 => %PatternPartsTest.Crate{value: value}} -> {
        longer = List.push(value, 9)
        List.length(longer) * 10 + List.length(value)
      }
      _ -> 0
    }
  }

  fn rows_or_nil(seed :: i64) -> i64 {
    first = [seed, 2]
    maybe = if seed > 0 { [List.push(first, 5), first] } else { nil }
    one = case maybe {
      nil -> first
      [items, _] -> items
    }
    List.length(one) * 10 + List.length(first)
  }

  fn map_or_nil(seed :: i64) -> i64 {
    first = [seed, 2]
    maybe = if seed > 0 { %{inner: List.push(first, 5)} } else { nil }
    one = case maybe {
      nil -> first
      %{inner: items} -> items
    }
    List.length(one) * 10 + List.length(first)
  }

  fn second_name_of_a_list(first :: i64) -> i64 {
    items = [first, 2]
    case items {
      same -> {
        longer = List.push(items, 7)
        List.length(same) * 10 + List.length(longer)
      }
    }
  }

  fn second_name_of_a_map(first :: i64) -> i64 {
    counts = %{1 => first}
    case counts {
      same -> {
        more = Map.put(counts, 2, 5)
        Map.size(same) * 10 + Map.size(more)
      }
    }
  }

  # The tuple is the last one that gets the list, but not the last one that looks
  # at it.
  fn with_two(first :: i64) -> [i64] {
    List.push([first], 2)
  }

  fn name_of_a_new_list(first :: i64) -> i64 {
    case with_two(first) {
      [] -> 0
      items -> {
        pair = {items, first}
        size = case pair { {inside, _} -> List.length(inside) }
        other = [9, 9, 9, 9]
        List.length(items) * 100 + size * 10 + List.length(other)
      }
    }
  }

  fn second_name_of_a_part(shelf :: PatternPartsTest.Shelf) -> i64 {
    case shelf {
      %PatternPartsTest.Shelf{items: items, counts: counts} -> case items {
        same -> {
          longer = List.push(items, 7)
          more = Map.put(counts, 2, 6)
          List.length(same) * 100 + List.length(longer) * 10 + Map.size(more)
        }
      }
    }
  }

  fn names_in_a_loop(items :: [i64], times :: i64) -> i64 {
    case items {
      same -> {
        longer = List.push(items, times)
        if times > 1 {
          names_in_a_loop(longer, times - 1) + power(times) * List.length(longer)
        } else {
          List.length(longer) + List.length(same) - List.length(same)
        }
      }
    }
  }

  # 1000, 100 and 10 for 4, 3 and 2.
  fn power(times :: i64) -> i64 {
    case times {
      4 -> 1000
      3 -> 100
      _ -> 10
    }
  }

  fn name_behind_a_guard(items :: [i64]) -> i64 {
    case items {
      same if List.length(same) < 3 -> {
        longer = List.push(items, 7)
        List.length(same) * 10 + List.length(longer)
      }
      other -> List.length(other)
    }
  }
}
