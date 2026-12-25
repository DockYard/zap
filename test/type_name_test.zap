## The names of types. A specialization of a generic function, an instance of a
## parametric type and the vtable of a closure are named after the types they
## are made for. Two of them that share a name are one of them in the program:
## it does not compile, or a call runs the function that was made for another
## type.

@doc = """
  A value that is told apart from others by its type.
  """

pub struct TypeNameTest.Foo {
  value :: i64
}

@doc = """
  The second part of a name that is joined from two.
  """

pub struct TypeNameTest.Bar {
  value :: i64
}

@doc = """
  A struct with the name that `TypeNameTest.Foo` and `TypeNameTest.Bar` have
  when a `_` joins them.
  """

pub struct TypeNameTest.Foo_TypeNameTest.Bar {
  value :: i64
}

@doc = """
  A parametric struct.
  """

pub struct TypeNameTest.Cell(item) {
  item :: item
}

@doc = """
  A struct with the name that `TypeNameTest.Cell(i64)` has when a `_` joins its
  parts.
  """

pub struct TypeNameTest.Cell_i64 {
  count :: i64
}

@doc = """
  A value that can say what it holds, in a place where one of several types can
  be.
  """

pub protocol TypeNameTest.Reader(kind) {
  @doc = """
    The number that the value holds.
    """

  fn read(reader) -> i64
}

@doc = """
  A protocol with the name that `TypeNameTest.Reader(TypeNameTest.Bar)` has when
  a `_` joins its parts.
  """

pub protocol TypeNameTest.Reader_TypeNameTest.Bar {
  @doc = """
    What the value holds, as text.
    """

  fn describe(reader) -> String
}

@doc = """
  The instance of the parametric protocol for `TypeNameTest.Foo`.
  """

pub impl TypeNameTest.Reader(TypeNameTest.Bar) for TypeNameTest.Foo {
  @doc = """
    The number in the struct.
    """

  pub fn read(foo :: TypeNameTest.Foo) -> i64 {
    foo.value
  }
}

@doc = """
  The protocol without parameters for `TypeNameTest.Bar`.
  """

pub impl TypeNameTest.Reader_TypeNameTest.Bar for TypeNameTest.Bar {
  @doc = """
    The number in the struct, as text.
    """

  pub fn describe(bar :: TypeNameTest.Bar) -> String {
    Integer.to_string(bar.value)
  }
}

@doc = """
  The protocol for every cell.
  """

pub impl TypeNameTest.Reader(item) for TypeNameTest.Cell(item) {
  @doc = """
    How many things a cell holds.
    """

  pub fn read(_cell :: TypeNameTest.Cell(item)) -> i64 {
    1
  }
}

@doc = """
  A place for any reader.
  """

pub struct TypeNameTest.Shelf(item) {
  reader :: TypeNameTest.Reader(item)
}

@doc = """
  Closures over the same numbers, joined in different ways.
  """

pub struct TypeNameTest.Sums {
  of_pair :: fn({i64, i64}, i64) -> i64
  of_three :: fn({i64, i64, i64}) -> i64
}

@doc = """
  Closures over lists of different things.
  """

pub struct TypeNameTest.Counts {
  numbers :: fn([i64]) -> i64
  words :: fn([String]) -> i64
}

@doc = """
  Functions that are called for several types.
  """

pub struct TypeNameTest.Generic {
  @doc = """
    `value`, whatever it is.
    """

  pub fn pass(value :: item) -> item {
    value
  }

  @doc = """
    `value`, in a cell.
    """

  pub fn cell(value :: item) -> TypeNameTest.Cell(item) {
    %TypeNameTest.Cell(item){item: value}
  }

  @doc = """
    A cell, on a shelf.
    """

  pub fn shelve(cell :: TypeNameTest.Cell(item)) -> TypeNameTest.Shelf(item) {
    %TypeNameTest.Shelf(item){reader: cell}
  }

  @doc = """
    What the reader on a shelf reads.
    """

  pub fn read_shelf(shelf :: TypeNameTest.Shelf(item)) -> i64 {
    read_any(shelf.reader)
  }

  @doc = """
    What `reader` reads.
    """

  pub fn read_any(reader :: TypeNameTest.Reader(item)) -> i64 {
    TypeNameTest.Reader.read(reader)
  }

  @doc = """
    What kind of list `value` is. A call that names its struct selects its clause
    in each specialization.
    """

  pub fn kind_of_list(value :: item) -> String {
    TypeNameTest.Generic.list_kind(value)
  }

  @doc = """
    What a list of each type is.
    """

  pub fn list_kind(_value :: [i64]) -> String {
    "numbers"
  }

  pub fn list_kind(_value :: [String]) -> String {
    "words"
  }

  pub fn list_kind(_value :: [[i64]]) -> String {
    "rows of numbers"
  }

  pub fn list_kind(_value :: [[String]]) -> String {
    "rows of words"
  }

  pub fn list_kind(_value :: [{Atom, i64}]) -> String {
    "named numbers"
  }

  pub fn list_kind(_value :: [{Atom, String}]) -> String {
    "named words"
  }

  @doc = """
    What kind of map `value` is, found like that of a list.
    """

  pub fn kind_of_map(value :: item) -> String {
    TypeNameTest.Generic.map_kind(value)
  }

  @doc = """
    What a map of each type is.
    """

  pub fn map_kind(_value :: %{Atom => i64}) -> String {
    "numbers"
  }

  pub fn map_kind(_value :: %{Atom => String}) -> String {
    "words"
  }

  pub fn map_kind(_value :: %{String => i64}) -> String {
    "numbers by word"
  }

  @doc = """
    What kind of number `value` is, found like that of a list.
    """

  pub fn kind_of_number(value :: item) -> String {
    TypeNameTest.Generic.number_kind(value)
  }

  @doc = """
    What a number of each type is.
    """

  pub fn number_kind(_value :: usize) -> String {
    "usize"
  }

  pub fn number_kind(_value :: u64) -> String {
    "u64"
  }

  @doc = """
    What kind of outcome `value` is, found like that of a list.
    """

  pub fn kind_of_outcome(value :: item) -> String {
    TypeNameTest.Generic.outcome_kind(value)
  }

  @doc = """
    What a tuple with each tag is.
    """

  pub fn outcome_kind(_value :: {:ok, i64}) -> String {
    "ok"
  }

  pub fn outcome_kind(_value :: {:error, i64}) -> String {
    "error"
  }

  @doc = """
    `value`, if there is one.
    """

  pub fn some(value :: item) -> Option(item) {
    Option.Some(value)
  }

  @doc = """
    The last one of `rows`, if there is one.
    """

  pub fn last_row(rows :: [[item]]) -> Option([item]) {
    if List.length(rows) == 0 {
      Option.None
    } else {
      Option.Some(List.at(rows, List.length(rows) - 1))
    }
  }
}

pub struct TypeNameTest {
  use Zest.Case

  describe("one struct calls a generic function for lists that hold different lists") {
    test("List.push") {
      numbers = List.push([[1, 2]], [3])
      words = List.push([["a"], ["b"]], ["c"])
      assert(List.length(numbers) == 2)
      assert(List.at(List.at(numbers, 1), 0) == 3)
      assert(List.length(words) == 3)
      assert(List.at(List.at(words, 2), 0) == "c")
    }

    test("List.length") {
      assert(List.length([[1, 2], [3]]) == 2)
      assert(List.length([["a"], ["b"], ["c"]]) == 3)
    }

    test("List.at, on each of three levels") {
      outer = [[[1, 2], [3]]]
      middle = List.at(outer, 0)
      inner = List.at(middle, 0)
      assert(List.at(inner, 1) == 2)
    }
  }

  describe("closures of different types have vtables of their own") {
    test("over tuples that are nested differently") {
      offset = 1
      sums = %TypeNameTest.Sums{
        of_pair: fn(pair :: {i64, i64}, last :: i64) -> i64 { pair.0 * 100 + pair.1 * 10 + last + offset },
        of_three: fn(three :: {i64, i64, i64}) -> i64 { three.0 * 9 + three.1 * 3 + three.2 + offset }
      }
      assert(sums.of_pair({1, 2}, 3) == 124)
      assert(sums.of_three({1, 2, 3}) == 19)
      assert(sums.of_pair({4, 5}, 6) == 457)
    }

    test("over lists of different things") {
      offset = 1
      counts = %TypeNameTest.Counts{
        numbers: fn(numbers :: [i64]) -> i64 { List.length(numbers) + List.at(numbers, 0) + offset },
        words: fn(words :: [String]) -> i64 { List.length(words) * 10 + String.length(List.at(words, 0)) + offset }
      }
      assert(counts.numbers([5, 6]) == 8)
      assert(counts.words(["abc"]) == 14)
    }
  }

  describe("one struct calls a generic function for lists of different collections") {
    test("maps") {
      numbers = List.push([%{a: 1}], %{b: 2})
      words = List.push([%{a: "x"}], %{b: "y"})
      assert(Map.get(List.at(numbers, 1), :b, 0) == 2)
      assert(Map.get(List.at(words, 1), :b, "") == "y")
    }

    test("tuples that hold a list") {
      numbers = List.push([{1, [1]}], {2, [2]})
      words = List.push([{1, ["a"]}], {2, ["b"]})
      assert(List.length(numbers) == 2)
      assert(List.length(words) == 2)
      assert(first_word(List.at(words, 1)) == "b")
    }
  }

  describe("a generic function calls a function with a clause for each type") {
    test("of list") {
      assert(TypeNameTest.Generic.kind_of_list([1]) == "numbers")
      assert(TypeNameTest.Generic.kind_of_list(["a"]) == "words")
      assert(TypeNameTest.Generic.kind_of_list([[1]]) == "rows of numbers")
      assert(TypeNameTest.Generic.kind_of_list([["a"]]) == "rows of words")
      assert(TypeNameTest.Generic.kind_of_list([{:a, 1}]) == "named numbers")
      assert(TypeNameTest.Generic.kind_of_list([{:a, "b"}]) == "named words")
    }

    test("of map") {
      assert(TypeNameTest.Generic.kind_of_map(%{a: 1}) == "numbers")
      assert(TypeNameTest.Generic.kind_of_map(%{a: "b"}) == "words")
      assert(TypeNameTest.Generic.kind_of_map(%{"a" => 1}) == "numbers by word")
    }

    test("of machine word") {
      assert(TypeNameTest.Generic.kind_of_number(1 :: usize) == "usize")
      assert(TypeNameTest.Generic.kind_of_number(1 :: u64) == "u64")
    }

    test("of tuple with a tag") {
      assert(TypeNameTest.Generic.kind_of_outcome(succeeded()) == "ok")
      assert(TypeNameTest.Generic.kind_of_outcome(failed()) == "error")
    }
  }

  describe("a parametric type has an instance for each type of list and map") {
    test("a struct") {
      numbers = TypeNameTest.Generic.cell([1, 2])
      words = TypeNameTest.Generic.cell(["a"])
      ages = TypeNameTest.Generic.cell(%{ada: 36})
      cities = TypeNameTest.Generic.cell(%{ada: "London"})
      assert(List.length(numbers.item) == 2)
      assert(List.at(words.item, 0) == "a")
      assert(Map.get(ages.item, :ada, 0) == 36)
      assert(Map.get(cities.item, :ada, "") == "London")
    }

    test("a union") {
      assert(first_number(TypeNameTest.Generic.last_row([[1, 2], [3]])) == 3)
      assert(first_word_of(TypeNameTest.Generic.last_row([["a"], ["b"]])) == "b")
    }
  }

  describe("one name that contains a `_`, and two names that a `_` could join") {
    test("in the elements of a tuple") {
      one = TypeNameTest.Generic.pass({%TypeNameTest.Foo_TypeNameTest.Bar{value: 1}})
      two = TypeNameTest.Generic.pass({%TypeNameTest.Foo{value: 2}, %TypeNameTest.Bar{value: 3}})
      assert(sum_of_one(one) == 1)
      assert(sum_of_two(two) == 5)
    }

    test("a struct, and an instance of a parametric struct") {
      named = %TypeNameTest.Cell_i64{count: 5}
      instance = TypeNameTest.Generic.cell(7)
      assert(named.count == 5)
      assert(instance.item == 7)
    }

    test("a protocol, and an instance of a parametric protocol") {
      assert(read(%TypeNameTest.Foo{value: 4}) == 4)
      assert(describe_reader(%TypeNameTest.Bar{value: 6}) == "6")
    }
  }

  describe("tuples with different tags") {
    test("fit into one instance of a parametric type") {
      assert(second_of(TypeNameTest.Generic.some(succeeded())) == 1)
      assert(second_of(TypeNameTest.Generic.some(failed())) == 2)
    }
  }

  # The name of the type is 383 bytes long, and a file name can have 255. The
  # name of the vtable's instance has the type twice.
  describe("a type with a name that is too long for a file") {
    test("has its own functions, definition and vtable") {
      one = TypeNameTest.Generic.cell(7)
      two = TypeNameTest.Generic.cell(one)
      three = TypeNameTest.Generic.cell(two)
      four = TypeNameTest.Generic.cell(three)
      five = TypeNameTest.Generic.cell(four)
      six = TypeNameTest.Generic.cell(five)
      seven = TypeNameTest.Generic.cell(six)
      eight = TypeNameTest.Generic.cell(seven)
      nine = TypeNameTest.Generic.cell(eight)
      ten = TypeNameTest.Generic.cell(nine)
      eleven = TypeNameTest.Generic.cell(ten)
      twelve = TypeNameTest.Generic.cell(eleven)
      thirteen = TypeNameTest.Generic.cell(twelve)
      fourteen = TypeNameTest.Generic.cell(thirteen)
      fifteen = TypeNameTest.Generic.cell(fourteen)
      sixteen = TypeNameTest.Generic.cell(fifteen)
      seventeen = TypeNameTest.Generic.cell(sixteen)
      eighteen = TypeNameTest.Generic.cell(seventeen)
      nineteen = TypeNameTest.Generic.cell(eighteen)
      twenty = TypeNameTest.Generic.cell(nineteen)
      shelf = TypeNameTest.Generic.shelve(TypeNameTest.Generic.pass(twenty))
      assert(TypeNameTest.Generic.read_shelf(shelf) == 1)
    }
  }

  describe("a list of structs with a dotted name") {
    test("is passed to the runtime from the function that makes it") {
      foos = [%TypeNameTest.Foo{value: 1}, %TypeNameTest.Foo{value: 2}]
      assert(:zig.List.length(foos) == 2)
    }
  }

  fn first_word(pair :: {i64, [String]}) -> String {
    case pair {
      {_number, words} -> List.at(words, 0)
    }
  }

  fn first_number(row :: Option([i64])) -> i64 {
    case row {
      Option.Some(numbers) -> List.at(numbers, 0)
      Option.None -> -1
    }
  }

  fn first_word_of(row :: Option([String])) -> String {
    case row {
      Option.Some(words) -> List.at(words, 0)
      Option.None -> "none"
    }
  }

  fn sum_of_one(tuple :: {TypeNameTest.Foo_TypeNameTest.Bar}) -> i64 {
    case tuple {
      {joined} -> joined.value
    }
  }

  fn sum_of_two(tuple :: {TypeNameTest.Foo, TypeNameTest.Bar}) -> i64 {
    case tuple {
      {foo, bar} -> foo.value + bar.value
    }
  }

  fn read(reader :: TypeNameTest.Reader(TypeNameTest.Bar)) -> i64 {
    TypeNameTest.Reader.read(reader)
  }

  fn describe_reader(reader :: TypeNameTest.Reader_TypeNameTest.Bar) -> String {
    TypeNameTest.Reader_TypeNameTest.Bar.describe(reader)
  }

  fn succeeded() -> {:ok, i64} {
    {:ok, 1}
  }

  fn failed() -> {:error, i64} {
    {:error, 2}
  }

  fn second_of(option :: Option({Atom, i64})) -> i64 {
    case option {
      Option.Some({_tag, number}) -> number
      Option.None -> 0
    }
  }
}
