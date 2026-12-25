## `List.new_filled` puts one value into every place of a new list. Each place
## owns it, and whoever made the value still has it.

@doc = """
  A struct with a list.
  """

pub struct FilledListTest.Basket {
  items :: [i64]
  count :: i64
}

@doc = """
  Fills a list with a list of strings. In one struct with a list of lists of
  numbers this does not compile yet (#155).
  """

pub struct FilledListTest.Names {
  @doc = """
    How many places there are, the name in the last one, and the name itself.
    """

  pub fn filled(count :: i64, number :: i64) -> String {
    names = ["n" <> Integer.to_string(number)]
    rows = List.new_filled(count, names)
    last = if List.empty?(rows) { "" } else { List.head(List.last(rows)) }
    Integer.to_string(List.length(rows)) <> " " <> last <> List.head(names)
  }
}

pub struct FilledListTest {
  use Zest.Case

  describe("a list that is filled with a value that has a list in it") {
    test("releases a list once for each element, and the value stays") {
      assert(filled_with_a_list(0, 1) == 12)
      assert(filled_with_a_list(1, 1) == 312)
      assert(filled_with_a_list(3, 1) == 912)
    }

    test("does the same with a map") {
      assert(filled_with_a_map(0, 1) == 1)
      assert(filled_with_a_map(1, 1) == 151)
      assert(filled_with_a_map(3, 1) == 151)
    }

    test("does the same with a list of strings") {
      assert(FilledListTest.Names.filled(0, 7) == "0 n7")
      assert(FilledListTest.Names.filled(3, 7) == "3 n7n7")
    }

    test("does the same with a struct") {
      assert(filled_with_a_struct(0, 1) == 12)
      assert(filled_with_a_struct(3, 1) == 912)
    }
  }

  # The elements go one after the other. New lists of the same size show whether
  # the value was freed that is still there.
  fn filled_with_a_list(count :: i64, first :: i64) -> i64 {
    row = [first, 2]
    total = summed(List.new_filled(count, row), 0)
    others = [7, 7]
    total * 100 + List.get(row, 0) * 10 + List.length(row) + List.length(others) - 2
  }

  fn summed(rows :: unique [[i64]], sum :: i64) -> i64 {
    case Enumerable.next(rows) {
      {:cont, row, rest} -> summed(rest, sum + List.get(row, 0) + List.length(row))
      {:done, _, _} -> sum
    }
  }

  fn filled_with_a_map(count :: i64, key :: i64) -> i64 {
    counts = %{key => 5}
    maps = List.new_filled(count, counts)
    total = if List.empty?(maps) { 0 } else { Map.size(List.head(maps)) * 10 + Map.get(List.last(maps), key, 0) }
    others = %{key => 9}
    total * 10 + Map.size(counts) + Map.size(others) - 1
  }

  fn filled_with_a_struct(count :: i64, first :: i64) -> i64 {
    basket = %FilledListTest.Basket{items: [first, 2], count: 1}
    total = weighed(List.new_filled(count, basket), 0)
    others = [7, 7]
    total * 100 + List.get(basket.items, 0) * 10 + List.length(basket.items) + List.length(others) - 2
  }

  fn weighed(baskets :: unique [FilledListTest.Basket], sum :: i64) -> i64 {
    case Enumerable.next(baskets) {
      {:cont, basket, rest} -> weighed(rest, sum + List.length(basket.items) + basket.count)
      {:done, _, _} -> sum
    }
  }
}
