@doc = """
  A protocol whose implementation builds its results with `for`
  comprehensions, so each comprehension is lowered inside a user-written
  impl method rather than a struct function.
  """

pub protocol ForComprehensionScaling {
  fn scaled(scaling) -> [i64]
  fn crossed(scaling) -> [i64]
}

@doc = """
  The values an impl of `ForComprehensionScaling` iterates over.
  """

pub struct ForComprehensionFactor {
  values :: [i64]
  rows :: [[i64]]
}

pub impl ForComprehensionScaling for ForComprehensionFactor {
  pub fn scaled(scaling :: ForComprehensionFactor) -> [i64] {
    for element <- scaling.values { element * 10 }
  }

  pub fn crossed(scaling :: ForComprehensionFactor) -> [i64] {
    for row <- scaling.rows {
      List.last(for column <- row { column * 2 })
    }
  }
}

@code Z7551
pub error ForComprehensionTest.Refused {}

pub struct ForComprehensionTest {
  use Zest.Case

  fn double_all([] :: [i64]) -> [i64] {
    []
  }

  fn double_all([h | t] :: [i64]) -> [i64] {
    [h * 2 | double_all(t)]
  }

  describe("cons pattern dispatch") {
    test("double_all doubles each element") {
      result = double_all([1, 2, 3])
      assert(List.length(result) == 3)
      assert(List.head(result) == 2)
    }

    test("handles empty list") {
      assert(List.length(double_all([])) == 0)
    }
  }

  describe("for comprehension") {
    test("maps with multiplication") {
      result = for x <- [1, 2, 3] { x * 2 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 2)
    }

    test("maps with addition") {
      result = for x <- [10, 20, 30] { x + 1 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 11)
    }

    test("handles single element") {
      result = for x <- [42] { x + 8 }
      assert(List.length(result) == 1)
      assert(List.head(result) == 50)
    }

    test("identity transformation") {
      result = for x <- [5, 10, 15] { x }
      assert(List.length(result) == 3)
      assert(List.head(result) == 5)
    }

    test("maps over strings through Enumerable") {
      result = for character <- "abc" {
        character <> "!"
      }

      assert(join_strings(result) == "a!b!c!")
    }

    test("filters before mapping") {
      result = for x <- [1, 2, 3, 4, 5, 6], x rem 2 == 0 { x }

      assert(sum(result) == 12)
    }
  }

  describe("for comprehension destructuring") {
    test("type annotation on bare bind") {
      result = for x :: i64 <- [1, 2, 3] { x + 100 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 101)
    }
  }

  describe("for comprehension in an impl method") {
    test("the impl method returns the comprehension's list") {
      result = ForComprehensionScaling.scaled(%ForComprehensionFactor{values: [1, 2], rows: [[5]]})
      assert(List.length(result) == 2)
      assert(List.at(result, 0) == 10)
      assert(List.at(result, 1) == 20)
    }

    test("a nested comprehension in an impl method lowers both levels") {
      result = ForComprehensionScaling.crossed(%ForComprehensionFactor{values: [7], rows: [[10, 20], [20, 40]]})
      assert(List.length(result) == 2)
      assert(List.at(result, 0) == 40)
      assert(List.at(result, 1) == 80)
    }
  }

  describe("variable iterables") {
    test("list bound to variable") {
      xs = [10, 20, 30]
      result = for x <- xs { x + 1 }
      assert(List.length(result) == 3)
      assert(List.head(result) == 11)
    }

    test("map bound to variable") {
      m = %{a: 1, b: 2, c: 3}
      result = for _kv <- m { 1 }
      assert(List.length(result) == 3)
    }
  }

  describe("the order of a for") {
    test("an element is filtered when the one before it is done") {
      kept = for number <- 1..3, odd?(number) { seen(number) }
      assert(kept == [1, 3])
      assert(String.join(notes(5), ", ") == "filter 1, body 1, filter 2, filter 3, body 3")
    }
  }

  describe("the variable of a for") {
    test("can have any name") {
      assert((for __built <- [1, 2, 3] { __built * 2 }) == [2, 4, 6])
      assert((for __state <- [1, 2, 3] { __state * 2 }) == [2, 4, 6])
      assert((for __next_state <- [1, 2, 3], __next_state > 1 { __next_state * 2 }) == [4, 6])
      assert((for __loop_raw :: i64 <- [1, 2, 3] { __loop_raw * 2 }) == [2, 4, 6])
    }
  }

  describe("the list that a for builds") {
    test("is a new one") {
      numbers = [1, 2, 3]
      copy = for number <- numbers { number }
      longer = List.push(copy, 4)
      assert(numbers == [1, 2, 3])
      assert(copy == [1, 2, 3])
      assert(longer == [1, 2, 3, 4])
    }

    test("holds strings, structs, tuples and lists") {
      names = for number <- [1, 2] { "n#{number}" }
      factors = for number <- [1, 2] { %ForComprehensionFactor{values: [number], rows: [[number]]} }
      pairs = for number <- [1, 2] { {number, number * 10} }
      rows = for number <- [1, 2] { [number, number * 10] }
      assert(names == ["n1", "n2"])
      assert(List.last(factors).values == [2])
      assert(List.last(pairs) == {2, 20})
      assert(List.last(rows) == [2, 20])
    }

    test("is gone when the body raises") {
      assert(checked([1, 2, 3]) == "[1!, 2!, 3!]")
      assert(checked([1, 2, -3]) == "refused -3")
    }
  }

  # `tripled` and `accepted` go over a list that they get, and give it back. Each
  # caller here needs its list only on one way behind that call. The new list has
  # its size, and would be in its place.
  describe("a list that another function went over") {
    test("is still there in an if") {
      assert(read_in_an_if(1) == 621)
      assert(read_in_an_if(0) == 15)
    }

    test("is still there in a case") {
      assert(read_in_a_case(1) == 621)
      assert(read_in_a_case(0) == 15)
      assert(read_in_a_case(4) == 21)
    }

    test("is still there in a rescue") {
      assert(read_in_a_rescue(-3) == "921")
      assert(read_in_a_rescue(3) == "10!, 2!, 3!")
    }
  }

  describe("a for over many elements") {
    # It kept a stack frame for each of them.
    test("of a list") {
      doubled = for number <- List.new_filled(1000000, 2) { number * 2 }
      assert(List.length(doubled) == 1000000)
      assert(List.head(doubled) == 4)
      assert(List.last(doubled) == 4)
    }

    test("of a range") {
      numbers = for number <- 1..1000000 { number }
      assert(List.length(numbers) == 1000000)
      assert(List.at(numbers, 499999) == 500000)
      assert(List.last(numbers) == 1000000)
    }

    test("of a string") {
      letters = for letter <- String.repeat("ab", 500000) { letter }
      assert(List.length(letters) == 1000000)
      assert(List.at(letters, 999998) == "a")
      assert(List.last(letters) == "b")
    }

    test("of a map") {
      roots = for {number, square} <- squares(100000, %{0 => 0}), number * number == square { number }
      assert(List.length(roots) == 100001)
    }

    test("with a filter") {
      even = for number <- 1..1000000, number rem 2 == 0 { number }
      assert(List.length(even) == 500000)
      assert(List.last(even) == 1000000)
      none = for number <- 1..1000000, number > 1000000 { number }
      assert(List.empty?(none))
    }

    test("inside of another one") {
      rows = for row <- 1..1000 { for column <- row..row + 999 { column } }
      assert(List.length(rows) == 1000)
      assert(List.last(List.last(rows)) == 1999)
    }

    test("that raises at the last one") {
      assert(checked(List.push(List.new_filled(100000, 5), -1)) == "refused -1")
    }

    test("in a child process") {
      child = Process.spawn(&ForComprehensionTest.count_in_child/0)
      _sent = Process.send(child, Process.self())
      assert(Process.receive_raw(i64) == 1000000)
    }
  }

  @doc = """
    The body of a child process: sends the length of a long `for` back.
    """

  pub fn count_in_child() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    numbers = for number <- 1..1000000 { number }
    _sent = Process.send(parent, List.length(numbers))
    nil
  }

  fn tripled(numbers :: [i64]) -> [i64] {
    for number <- numbers { number * 3 }
  }

  fn read_in_an_if(first :: i64) -> i64 {
    numbers = [first, 2, 3]
    more = tripled(numbers)
    other = [7, 7, 7]
    if first > 0 { sum(numbers) * 100 + sum(other) } else { sum(more) }
  }

  fn read_in_a_case(first :: i64) -> i64 {
    numbers = [first, 2, 3]
    more = tripled(numbers)
    other = [7, 7, 7]
    case first {
      0 -> sum(more)
      1 -> sum(numbers) * 100 + sum(other)
      _ -> sum(other)
    }
  }

  fn read_in_a_rescue(last :: i64) -> String {
    numbers = [10, 2, last]
    try {
      String.join(accepted(numbers), ", ")
    } rescue {
      _refused :: ForComprehensionTest.Refused -> {
        other = [7, 7, 7]
        Integer.to_string(sum(numbers) * 100 + sum(other))
      }
    }
  }

  fn checked(numbers :: [i64]) -> String {
    try {
      "[" <> String.join(accepted(numbers), ", ") <> "]"
    } rescue {
      refused :: ForComprehensionTest.Refused -> Error.message(refused)
    }
  }

  fn accepted(numbers :: [i64]) -> [String] raises ForComprehensionTest.Refused {
    for number <- numbers { accepted_one(number) }
  }

  fn accepted_one(number :: i64) -> String raises ForComprehensionTest.Refused {
    if number < 0 { raise %ForComprehensionTest.Refused{message: "refused #{number}"} }
    "#{number}!"
  }

  fn squares(0 :: i64, built :: %{i64 => i64}) -> %{i64 => i64} {
    built
  }

  fn squares(number :: i64, built :: %{i64 => i64}) -> %{i64 => i64} {
    squares(number - 1, Map.put(built, number, number * number))
  }

  fn note(step :: String, number :: i64) -> Nil {
    _sent = Process.send((Pid.of(Process.self().raw) :: Pid(String)), "#{step} #{number}")
    nil
  }

  fn notes(count :: i64) -> [String] {
    for _index <- 1..count { noted() }
  }

  fn noted() -> String {
    receive String {
      step -> step
    }
  }

  fn odd?(number :: i64) -> Bool {
    note("filter", number)
    number rem 2 == 1
  }

  fn seen(number :: i64) -> i64 {
    note("body", number)
    number
  }

  fn join_strings([] :: [String]) -> String {
    ""
  }

  fn join_strings([head | tail] :: [String]) -> String {
    head <> join_strings(tail)
  }

  fn sum([] :: [i64]) -> i64 {
    0
  }

  fn sum([head | tail] :: [i64]) -> i64 {
    head + sum(tail)
  }
}
