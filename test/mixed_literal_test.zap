## A list or a map literal with the result of a generic function among its parts.
## The result has a type only once the function has been made for its arguments. A
## value beside it says nothing about that type, so the collection holds a `Term` for
## each. A generic struct has the type arguments that its fields tell.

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

@doc = """
  A struct whose fields say nothing about its type argument.
  """

pub struct MixedLiteralTest.Handle(message) {
  raw :: i64
}

@doc = """
  A struct with a list.
  """

pub struct MixedLiteralTest.Basket {
  items :: [i64]
}

@doc = """
  A union with a list in one of its variants.
  """

pub union MixedLiteralTest.Cargo {
  Full :: [i64],
  Empty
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

  describe("the result of a closure stands beside that of a generic function") {
    test("in a list") {
      assert(rows_of_a_closure(1) == 3)
    }

    test("in a map") {
      assert(summary_of_a_closure(1) == 3)
    }

    test("in a tuple in a list") {
      assert(pairs_of_a_closure(1) == 3)
    }
  }

  describe("a generic struct has the type that its place gives it") {
    test("in a function whose result alone has a type variable") {
      numbered = (handle_of(7) :: MixedLiteralTest.Handle(i64))
      named = (handle_of(8) :: MixedLiteralTest.Handle(String))
      assert(numbered.raw == 7)
      assert(named.raw == 8)
    }

    test("as an argument beside one that tells it") {
      assert(handle_with(%MixedLiteralTest.Handle{raw: 7}, 5) == 7)
      assert(handle_with(%MixedLiteralTest.Handle{raw: 8}, "x") == 8)
    }

    test("when only its place tells what a generic function returns") {
      assert(slot_of_a_size(3) == 1)
    }
  }

  # The other values of these maps are structs, unions and tuples. Such a map does
  # not hold them yet (#103), so nothing here reads them.
  describe("the default for a map of any values stays with its owner") {
    test("when it is a struct with a list") {
      assert(default_basket(1) == 22)
    }

    test("when it is a union with a list") {
      assert(default_cargo(1) == 22)
    }

    test("when it is a tuple with a list") {
      assert(default_pair(1) == 225)
    }

    test("when it is a list") {
      assert(default_list(1) == 22)
    }
  }

  describe("the results of generic functions stand side by side") {
    test("with different types") {
      assert(List.length([Enum.first(words()), head(numbers())]) == 2)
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

    test("in a map that is read with a default and goes on") {
      options = %{color: same(:red), size: :small}
      color = Map.get(options, :color, :none)
      assert(Map.size(options) == 2)
      assert(Atom.to_string(color) == "red")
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

  fn rows_of_a_closure(seed :: i64) -> i64 {
    give = fn(number :: i64) -> [i64] { [number, 2] }
    List.length([give(seed), same([3]), give(2)])
  }

  fn summary_of_a_closure(seed :: i64) -> i64 {
    give = fn(number :: i64) -> %{Atom => i64} { %{given: number} }
    Map.size(%{first: same(4), second: give(seed), third: give(2)})
  }

  fn pairs_of_a_closure(seed :: i64) -> i64 {
    give = fn(number :: i64) -> [i64] { [number, 2] }
    List.length([{:first, give(seed)}, {:second, same(:red)}, {:third, give(2)}])
  }

  fn handle_of(raw :: i64) -> MixedLiteralTest.Handle(message) {
    %MixedLiteralTest.Handle{raw: raw}
  }

  fn handle_with(handle :: MixedLiteralTest.Handle(message), _value :: message) -> i64 {
    handle.raw
  }

  fn empty_slot(size :: i64) -> MixedLiteralTest.Slot([member]) {
    %MixedLiteralTest.Slot{value: List.new_empty(size)}
  }

  fn slot_of_a_size(size :: i64) -> i64 {
    slot = (empty_slot(size) :: MixedLiteralTest.Slot([i64]))
    longer = List.push(slot.value, 4)
    List.length(slot.value) * 10 + List.length(longer)
  }

  fn default_basket(seed :: i64) -> i64 {
    basket = %MixedLiteralTest.Basket{items: [seed, 2]}
    baskets = %{first: same(basket), second: %MixedLiteralTest.Basket{items: [3]}}
    found = Map.get(baskets, :third, basket)
    List.length(found.items) * 10 + List.length(basket.items)
  }

  fn loaded(cargo :: MixedLiteralTest.Cargo) -> i64 {
    case cargo {
      MixedLiteralTest.Cargo.Full(items) -> List.length(items)
      MixedLiteralTest.Cargo.Empty -> 0
    }
  }

  fn default_cargo(seed :: i64) -> i64 {
    cargo = MixedLiteralTest.Cargo.Full([seed, 2])
    cargos = %{first: same(cargo), second: MixedLiteralTest.Cargo.Full([3])}
    found = Map.get(cargos, :third, cargo)
    loaded(found) * 10 + loaded(cargo)
  }

  fn default_pair(seed :: i64) -> i64 {
    pair = {[seed, 2], 5}
    pairs = %{first: same(pair), second: {[3], 6}}
    {found, count} = Map.get(pairs, :third, pair)
    {items, _count} = pair
    List.length(found) * 100 + List.length(items) * 10 + count
  }

  fn default_list(seed :: i64) -> i64 {
    items = [seed, 2]
    lists = %{first: same(items), second: [3]}
    found = Map.get(lists, :third, items)
    List.length(found) * 10 + List.length(items)
  }

  fn turned(pairs :: [{Atom, Term}]) -> [{Atom, Term}] {
    List.reverse(pairs)
  }

  fn cells_in(cells :: [Term]) -> i64 {
    row = %MixedLiteralTest.Row{cells: cells}
    List.length(row.cells)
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
