## The parameters of a nested function have their own types, whatever the types of
## the parameters of the function around it. A library call in the nested function
## is compiled for them, so it keeps its hands off values that are still in use.

@doc = """
  Functions whose nested functions take other types than they do themselves.
  """

pub struct NestedFunctionTypesTest.Outer {
  @doc = """
    Lists that take the place of one that has been freed.
    """

  pub fn fillers(number :: i64) -> i64 {
    first = [number, 901, 902]
    second = [number, 903, 904]
    List.length(first) + List.length(second)
  }

  @doc = """
    A number outside, a list inside.
    """

  pub fn number_and_list(first :: i64) -> i64 {
    fn grow(more :: [i64], extra :: [i64]) -> [i64] {
      List.push(more, List.get(extra, 0) + List.get(extra, 1))
    }

    items = [first, 20]
    longer = grow(items, [first, 1])
    _fillers = NestedFunctionTypesTest.Outer.fillers(first)
    List.get(longer, 2) * 1000 + List.length(longer) * 100 + List.length(items) * 10 + List.get(items, 0)
  }

  @doc = """
    A string outside, a list inside, in the first of two places.
    """

  pub fn string_and_list(text :: String, first :: i64) -> i64 {
    fn grow(more :: [i64], extra :: [i64]) -> [i64] {
      List.append(more, extra)
    }

    items = [first, String.length(text)]
    longer = grow(items, [first, 1])
    _fillers = NestedFunctionTypesTest.Outer.fillers(first)
    List.length(longer) * 100 + List.length(items) * 10 + List.get(items, 1)
  }

  @doc = """
    A list of strings outside, a list of numbers inside.
    """

  pub fn strings_and_numbers(names :: [String]) -> i64 {
    fn grow(more :: [i64], extra :: [i64]) -> [i64] {
      List.push(more, List.get(extra, 0) + List.get(extra, 1))
    }

    items = [List.length(names), 20]
    longer = grow(items, [3, 4])
    _fillers = NestedFunctionTypesTest.Outer.fillers(1)
    List.get(longer, 2) * 100 + List.length(longer) * 10 + List.length(items)
  }

  @doc = """
    A number outside, a map inside.
    """

  pub fn number_and_map(first :: i64) -> i64 {
    fn grow(more :: %{Atom => i64}, extra :: %{Atom => i64}) -> %{Atom => i64} {
      Map.put(more, :sum, Map.get(extra, :left, 0) + Map.get(extra, :right, 0))
    }

    values = %{count: first}
    longer = grow(values, %{left: 3, right: 4})
    _fillers = NestedFunctionTypesTest.Outer.fillers(first)
    Map.get(longer, :sum, 0) * 100 + Map.size(longer) * 10 + Map.size(values)
  }

  @doc = """
    A number outside, a list in a closure that is handed on and that captured
    the number.
    """

  pub fn number_and_closure(first :: i64) -> i64 {
    items = [first, 20]
    longer = NestedFunctionTypesTest.Outer.joined(fn(more :: [i64], extra :: [i64]) -> [i64] { List.push(more, List.get(extra, 0) + List.get(extra, 1) + first) }, items)
    _fillers = NestedFunctionTypesTest.Outer.fillers(first)
    List.get(longer, 2) * 100 + List.length(longer) * 10 + List.length(items)
  }

  @doc = """
    Calls `join` with `items` and a second list.
    """

  pub fn joined(join :: fn([i64], [i64]) -> [i64], items :: [i64]) -> [i64] {
    join(items, [3, 4])
  }

  @doc = """
    A list outside, a number inside, and calls with the outer list after that.
    """

  pub fn list_and_number(items :: [i64], extra :: [i64]) -> i64 {
    fn doubled(number :: i64, _times :: i64) -> i64 {
      number * 2
    }

    twice = doubled(List.get(items, 0), 1)
    longer = List.push(items, List.get(extra, 0) + List.get(extra, 1))
    _fillers = NestedFunctionTypesTest.Outer.fillers(twice)
    twice * 1000 + List.get(longer, 2) * 100 + List.length(longer) * 10 + List.length(items)
  }

  @doc = """
    A nested function in a nested function, each with other types.
    """

  pub fn three_deep(first :: i64) -> i64 {
    fn middle(names :: [String]) -> [i64] {
      fn grow(more :: [i64], extra :: [i64]) -> [i64] {
        List.push(more, List.get(extra, 0) + List.get(extra, 1))
      }

      items = [List.length(names), 20]
      longer = grow(items, [3, 4])
      _longer_names = List.push(names, "last")
      List.append(longer, items)
    }

    names = ["a", "b"]
    numbers = middle(names)
    _fillers = NestedFunctionTypesTest.Outer.fillers(first)
    List.length(numbers) * 100 + List.get(numbers, 2) * 10 + List.length(names)
  }

  @doc = """
    A type variable outside, a number and a list of numbers inside. The nested
    function is the same one whatever `element` is.
    """

  pub fn values_and_number(values :: [element], first :: i64) -> i64 {
    fn grow(number :: i64, more :: [i64]) -> [i64] {
      List.append(List.push([], number), more)
    }

    extra = [3, 4]
    numbers = grow(first, extra)
    _fillers = NestedFunctionTypesTest.Outer.fillers(first)
    List.length(numbers) * 1000 + List.get(numbers, 0) * 100 + List.length(extra) * 10 + List.length(values)
  }

  @doc = """
    Closures that a closure calls. A parameter for a function has a type
    variable, but the closure is compiled once, with the function around it: the
    empty list is one of numbers, as it is outside.
    """

  pub fn closures_and_empty_list(number :: i64) -> i64 {
    thunks = [fn() -> i64 { 6 }, fn() -> i64 { 10 }]
    results = Enum.map(thunks, fn(thunk :: fn() -> i64) -> i64 { thunk() + Enum.count([]) })
    List.get(results, 0) * 100 + List.get(results, 1) + number
  }
}

pub struct NestedFunctionTypesTest {
  use Zest.Case

  describe("library calls in a nested function") {
    test("a list where the outer function has a number") {
      assert(NestedFunctionTypesTest.Outer.number_and_list(5) == 6325)
    }

    test("a list where the outer function has a string") {
      assert(NestedFunctionTypesTest.Outer.string_and_list("text", 5) == 424)
    }

    test("a list of numbers where the outer function has a list of strings") {
      assert(NestedFunctionTypesTest.Outer.strings_and_numbers(["a", "b"]) == 732)
    }

    test("a map where the outer function has a number") {
      assert(NestedFunctionTypesTest.Outer.number_and_map(5) == 721)
    }

    test("a list in a closure where the outer function has a number") {
      assert(NestedFunctionTypesTest.Outer.number_and_closure(5) == 1232)
    }

    test("the outer function keeps its own types after a nested one") {
      assert(NestedFunctionTypesTest.Outer.list_and_number([5, 20], [3, 4]) == 10732)
    }

    test("a number where the generic outer function has a list of anything") {
      assert(NestedFunctionTypesTest.Outer.values_and_number(["a", "b"], 5) == 3522)
      assert(NestedFunctionTypesTest.Outer.values_and_number([1, 2, 3], 5) == 3523)
    }

    test("a nested function in a nested function") {
      assert(NestedFunctionTypesTest.Outer.three_deep(5) == 572)
    }

    test("an empty list in a closure that takes a closure") {
      assert(NestedFunctionTypesTest.Outer.closures_and_empty_list(5) == 615)
    }
  }
}
