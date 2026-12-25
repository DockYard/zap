## A list or a map literal with the result of a generic function among its parts.
## The result has a type only once the function has been made for its arguments. The
## parts beside it say nothing about it: in a literal of mixed types each part has a
## type of its own, and the collection holds a `Term` for each.

@doc = """
  A struct with a list of any values.
  """

pub struct MixedLiteralTest.Row {
  cells :: [Term]
}

@doc = """
  A struct for a value of any type.
  """

pub struct MixedLiteralTest.Slot(held) {
  value :: held
}

@doc = """
  A struct for two values of one type.
  """

pub struct MixedLiteralTest.Twin(member) {
  first :: member
  second :: member
}

@doc = """
  A struct for two values of any types.
  """

pub struct MixedLiteralTest.Couple(left, right) {
  first :: left
  second :: right
}

pub struct MixedLiteralTest {
  use Zest.Case

  describe("the result of a generic function stands beside a value of another type") {
    test("in a map") {
      summary = %{first: Enum.first(words()), count: 3}
      assert(Map.size(summary) == 2)
      assert(Map.get(summary, :first, "") == "one")
      assert(Map.get(summary, :count, 0) == 3)
    }

    test("behind the other value in a map") {
      summary = %{count: 3, first: head(words())}
      assert(Map.get(summary, :first, "") == "one")
      assert(Map.get(summary, :count, 0) == 3)
    }

    test("as a key of a map") {
      summary = %{same("one") => 1, 2 => 3}
      assert(Map.size(summary) == 2)
    }

    test("in a list") {
      assert(List.length([Enum.first(words()), 3]) == 2)
      assert(List.length([3, List.get(words(), 0), true]) == 3)
    }

    test("under a name") {
      first = Enum.first(words())
      summary = %{first: first, count: 3}
      assert(Map.get(summary, :first, "") == "one")
    }

    test("in a tuple in a list") {
      cells = [{:name, Enum.first(words())}, {:count, 3}]
      assert(List.length(cells) == 2)
      assert(cell_count(cells) == 2)
      assert(cell_count([{:name, head(words())}, {:count, 3}]) == 2)
    }

    test("in a list in a list") {
      rows = [[Enum.first(words())], [3]]
      assert(List.length(rows) == 2)
      assert(List.length(List.head(rows)) == 1)
    }

    test("in a tuple and in a struct") {
      {first, count} = {Enum.first(words()), 3}
      assert(first == "one")
      assert(count == 3)
      couple = %MixedLiteralTest.Couple(String, i64){first: head(words()), second: 3}
      assert(couple.first == "one")
      assert(couple.second == 3)
    }

    test("in the result of a function") {
      assert(Map.size(summed_up(words())) == 2)
      assert(List.length(cells_of(words())) == 2)
    }
  }

  describe("a list from a generic function stands beside a value of another type") {
    test("in a map") {
      summary = %{name: "numbers", all: Enum.reverse(numbers())}
      assert(List.length(Map.get(summary, :all, [0])) == 3)
      assert(Map.get(summary, :name, "") == "numbers")
    }

    test("in a list") {
      assert(List.length([Enum.reverse(numbers()), 3]) == 2)
    }
  }

  describe("the result of a generic function is in a generic struct") {
    test("alone") {
      slot = %MixedLiteralTest.Slot{value: Enum.reverse(numbers())}
      assert(List.length(slot.value) == 3)
      case %MixedLiteralTest.Slot{value: Enum.reverse(numbers())} {
        %MixedLiteralTest.Slot{value: rows} -> assert(List.length(rows) == 3)
      }
    }

    test("beside a value of its type") {
      twin = %MixedLiteralTest.Twin{first: Enum.reverse(numbers()), second: [7]}
      assert(List.length(twin.first) == 3)
      assert(List.length(twin.second) == 1)
      words = %MixedLiteralTest.Twin{first: Enum.first(words()), second: "xy"}
      assert(String.length(words.first) == 3)
    }

    test("in another one") {
      outer = %MixedLiteralTest.Slot{value: %MixedLiteralTest.Slot{value: Enum.reverse(numbers())}}
      inner = outer.value
      assert(List.length(inner.value) == 3)
    }

    test("in each arm of a branch") {
      assert(List.length(slot_by_seed(0).value) == 1)
      assert(List.length(slot_by_seed(2).value) == 3)
    }
  }

  describe("the results of generic functions stand side by side") {
    test("with different types") {
      assert(List.length([Enum.first(words()), head(numbers())]) == 2)
      assert(List.length([same("one"), same(1)]) == 2)
    }

    test("with one type") {
      rows = [same([1, 2]), same([3])]
      assert(List.length(List.head(rows)) == 2)
    }
  }

  describe("the result of a generic function stands beside a value of its type") {
    test("in a list that is declared as a list of any values") {
      assert(List.length(named_cells(words())) == 2)
      cells = [Enum.first(words()), "b"]
      row = %MixedLiteralTest.Row{cells: cells}
      assert(List.length(row.cells) == 2)
    }

    test("in a list of pairs that is declared with any values") {
      assert(List.length(named_pairs(words())) == 2)
      assert(List.length(named_pairs_or_none(words())) == 2)
      assert(List.length(renamed_pairs(words())) == 2)
      pairs = [{:name, Enum.first(words())}, {:other, "x"}]
      assert(List.length(turned(pairs)) == 2)
    }

    test("in a list of lists that is declared as a list of any values") {
      assert(List.length(named_rows([["a"], ["b", "c"]])) == 2)
      rows = [Enum.first([["a"], ["b"]]), ["x"]]
      row = %MixedLiteralTest.Row{cells: rows}
      assert(List.length(row.cells) == 2)
    }

    test("and is a list that can be taken apart") {
      rows = [same([1, 2]), [3]]
      case rows {
        [one, other] -> assert(List.length(one) * 10 + List.length(other) == 21)
        _ -> assert(false)
      }
      assert(row_lengths([same([1, 2]), [3]]) == 21)
      assert(row_lengths(List.reverse(rows)) == 12)
    }

    test("in an arm beside a list of its type") {
      assert(row_lengths(rows_by_seed(0)) == 11)
      assert(row_lengths(rows_by_seed(2)) == 21)
    }

    test("in a map that is read with a default and goes on") {
      options = %{color: same(:red), size: :small}
      color = Map.get(options, :color, :none)
      assert(option_count(options) == 2)
      assert(Atom.to_string(color) == "red")
      lists = %{first: same([1, 2]), second: [3]}
      assert(row_length(Map.get(lists, :first, [0])) == 2)
      assert(List.length(Map.get(lists, :second, [0])) == 1)
    }

    test("in a list of lists that goes through something to a list of any values") {
      rows = [same([1, 2]), [3]]
      assert(cells_in(List.reverse(rows)) == 2)
      assert(cells_in(List.append(rows, rows)) == 4)
      later = fn(number :: i64) -> i64 { cells_in(rows) + number }
      assert(later(1) == 3)
      picked = if List.length(rows) > 1 { rows } else { [] }
      assert(cells_in(picked) == 2)
      pair = {rows, 1}
      assert(cells_in(pair.0) == 2)
    }
  }

  fn words() -> [String] {
    ["one", "three", "two"]
  }

  fn numbers() -> [i64] {
    [4, 2, 3]
  }

  fn same(value :: anything) -> anything {
    value
  }

  fn head(list :: [member]) -> member {
    List.get(list, 0)
  }

  fn cell_count(cells :: [{Atom, Term}]) -> i64 {
    List.length(cells)
  }

  fn summed_up(words :: [String]) -> %{Atom => Term} {
    %{first: Enum.first(words), count: List.length(words)}
  }

  fn cells_of(words :: [String]) -> [Term] {
    [Enum.first(words), List.length(words)]
  }

  fn named_pairs(words :: [String]) -> [{Atom, Term}] {
    pairs = [{:name, Enum.first(words)}, {:other, "x"}]
    pairs
  }

  fn named_pairs_or_none(words :: [String]) -> [{Atom, Term}] {
    pairs = [{:name, Enum.first(words)}, {:other, "x"}]
    if List.length(words) > 1 { pairs } else { [] }
  }

  fn renamed_pairs(words :: [String]) -> [{Atom, Term}] {
    pairs = [{:name, Enum.first(words)}, {:other, "x"}]
    again = pairs
    again
  }

  fn slot_by_seed(seed :: i64) -> MixedLiteralTest.Slot([i64]) {
    if seed > 0 {
      %MixedLiteralTest.Slot{value: Enum.reverse(numbers())}
    } else {
      %MixedLiteralTest.Slot{value: [seed]}
    }
  }

  fn turned(pairs :: [{Atom, Term}]) -> [{Atom, Term}] {
    List.reverse(pairs)
  }

  fn option_count(options :: %{Atom => Term}) -> i64 {
    Map.size(options)
  }

  fn plain_rows() -> [[i64]] {
    [[1], [2]]
  }

  fn rows_by_seed(seed :: i64) -> [[i64]] {
    rows = if seed > 1 { [same([1, seed]), [3]] } else { plain_rows() }
    rows
  }

  fn row_length(row :: [i64]) -> i64 {
    List.length(row)
  }

  fn cells_in(cells :: [Term]) -> i64 {
    row = %MixedLiteralTest.Row{cells: cells}
    List.length(row.cells)
  }

  fn row_lengths(rows :: [[i64]]) -> i64 {
    case rows {
      [one, other] -> List.length(one) * 10 + List.length(other)
      _ -> 0
    }
  }

  fn named_rows(groups :: [[String]]) -> [Term] {
    rows = [Enum.first(groups), ["x"]]
    rows
  }

  fn named_cells(words :: [String]) -> [Term] {
    cells = [Enum.first(words), "b"]
    cells
  }
}
