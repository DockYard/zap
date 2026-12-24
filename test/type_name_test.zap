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
  Two fields that hold closures over different parameters.
  """

pub struct TypeNameTest.Callbacks {
  of_one :: fn(TypeNameTest.Foo_TypeNameTest.Bar) -> i64
  of_two :: fn(TypeNameTest.Foo, TypeNameTest.Bar) -> i64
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
    `value`, in a cell in a cell in a cell in a cell.
    """

  pub fn four_cells(value :: item) -> TypeNameTest.Cell(TypeNameTest.Cell(TypeNameTest.Cell(TypeNameTest.Cell(item)))) {
    cell(cell(cell(cell(value))))
  }

  @doc = """
    What four cells hold.
    """

  pub fn from_four_cells(cells :: TypeNameTest.Cell(TypeNameTest.Cell(TypeNameTest.Cell(TypeNameTest.Cell(item))))) -> item {
    cells.item.item.item.item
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
    TypeNameTest.Reader.read(shelf.reader)
  }

  @doc = """
    What `value` is, as a call with its type tells it.
    """

  pub fn kind_of(value :: item) -> String {
    kind(value)
  }

  @doc = """
    What a value of each type is.
    """

  pub fn kind(_value :: usize) -> String {
    "usize"
  }

  pub fn kind(_value :: u64) -> String {
    "u64"
  }

  pub fn kind(_value :: {:ok, i64}) -> String {
    "ok"
  }

  pub fn kind(_value :: {:error, i64}) -> String {
    "error"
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

    test("List.new_filled") {
      numbers = List.new_filled(2, [1])
      words = List.new_filled(3, ["a"])
      assert(List.length(numbers) == 2)
      assert(List.length(words) == 3)
      assert(List.at(List.at(words, 0), 0) == "a")
    }

    test("List.at, on each of three levels") {
      outer = [[[1, 2], [3]]]
      middle = List.at(outer, 0)
      inner = List.at(middle, 0)
      assert(List.at(inner, 1) == 2)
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

  describe("one name that contains a `_`, and two names that a `_` could join") {
    test("in the elements of a tuple") {
      one = TypeNameTest.Generic.pass({%TypeNameTest.Foo_TypeNameTest.Bar{value: 1}})
      two = TypeNameTest.Generic.pass({%TypeNameTest.Foo{value: 2}, %TypeNameTest.Bar{value: 3}})
      assert(sum_of_one(one) == 1)
      assert(sum_of_two(two) == 5)
    }

    test("in the parameters of closures") {
      offset = 10
      callbacks = %TypeNameTest.Callbacks{
        of_one: fn(joined :: TypeNameTest.Foo_TypeNameTest.Bar) -> i64 { joined.value + offset },
        of_two: fn(foo :: TypeNameTest.Foo, bar :: TypeNameTest.Bar) -> i64 { foo.value * bar.value + offset }
      }

      assert(callbacks.of_one(%TypeNameTest.Foo_TypeNameTest.Bar{value: 1}) == 11)
      assert(callbacks.of_two(%TypeNameTest.Foo{value: 2}, %TypeNameTest.Bar{value: 3}) == 16)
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

  describe("types with one representation") {
    test("usize and u64 keep their own specializations") {
      assert(TypeNameTest.Generic.kind_of(1 :: usize) == "usize")
      assert(TypeNameTest.Generic.kind_of(1 :: u64) == "u64")
    }

    test("tuples with different tags keep their own specializations") {
      assert(TypeNameTest.Generic.kind_of(succeeded()) == "ok")
      assert(TypeNameTest.Generic.kind_of(failed()) == "error")
    }

    test("tuples with different tags fit into one instance of a parametric struct") {
      assert(second_of(TypeNameTest.Generic.cell(succeeded())) == 1)
      assert(second_of(TypeNameTest.Generic.cell(failed())) == 2)
    }
  }

  # The name of the type is 383 bytes long. A file name can have 255.
  describe("a type with a name that is too long for a file") {
    test("a function is specialized for it") {
      four = TypeNameTest.Generic.four_cells(7)
      eight = TypeNameTest.Generic.four_cells(four)
      twelve = TypeNameTest.Generic.four_cells(eight)
      sixteen = TypeNameTest.Generic.four_cells(twelve)
      twenty = TypeNameTest.Generic.pass(TypeNameTest.Generic.four_cells(sixteen))
      innermost_sixteen = TypeNameTest.Generic.from_four_cells(twenty)
      innermost_twelve = TypeNameTest.Generic.from_four_cells(innermost_sixteen)
      innermost_eight = TypeNameTest.Generic.from_four_cells(innermost_twelve)
      innermost_four = TypeNameTest.Generic.from_four_cells(innermost_eight)
      assert(TypeNameTest.Generic.from_four_cells(innermost_four) == 7)
    }

    test("a protocol's vtable is made for it") {
      four = TypeNameTest.Generic.four_cells(7)
      eight = TypeNameTest.Generic.four_cells(four)
      twelve = TypeNameTest.Generic.four_cells(eight)
      sixteen = TypeNameTest.Generic.four_cells(twelve)
      shelf = TypeNameTest.Generic.shelve(TypeNameTest.Generic.four_cells(sixteen))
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

  fn second_of(cell :: TypeNameTest.Cell({Atom, i64})) -> i64 {
    case cell.item {
      {_tag, number} -> number
    }
  }
}
