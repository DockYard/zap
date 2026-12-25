@doc = """
  A function head matches only the arguments its guard and patterns admit,
  whether the function has one clause or several: a guard, a literal at any
  depth and a list shape are checked, not assumed. A matching argument runs
  the clause and binds its variables; a non-matching one moves on to the next
  clause, and past the last clause fails the match (asserted on the lowered
  IR by the `only clause` IR tests, since a failed match ends the process). A
  self-call in tail position inside a checked clause stays a tail call.
  """

pub struct FunctionHeadMatchTest {
  use Zest.Case

  describe("a function's only clause") {
    test("runs its body for an argument its guard admits") {
      assert(positive(3) == "positive")
    }

    test("runs its body for arguments matching its literal patterns") {
      assert(zero(0) == "zero")
      assert(yes(:yes) == "yes")
      assert(greet("hi") == "hello")
      assert(tagged({:ok, 5}) == 5)
      assert(pair({0, 9}) == 9)
    }

    test("binds the elements of a list pattern") {
      assert(first([4, 5, 6]) == 4)
      assert(second([4, 5, 6]) == 5)
    }

    test("binds the value of a map key its pattern names") {
      assert(named(%{name: "ada"}) == "ada")
    }

    test("keeps a self-call in tail position a tail call") {
      assert(count_down_to_zero(1000000, 0) == 500000500000)
    }
  }

  describe("a guarded clause before its function's last clause") {
    test("keeps a self-call in tail position a tail call") {
      assert(count_up(0, 1000000) == 1000000)
    }
  }

  # A clause numbers its names from the first one on. The first name of one
  # clause and the first name of the next are different variables all the same.
  describe("the clauses of a function that bind different things in one place") {
    test("a list and then a number") {
      assert(List.length(list_then_number(0)) == 5)
      assert(List.length(list_then_number(1)) == 2)
    }

    test("a number and then a list") {
      assert(number_then_list(0) == 2)
      assert(number_then_list(1) == 3)
    }

    test("a map and then a number") {
      assert(map_then_number(:map, 1) == 21)
      assert(map_then_number(:other, 4) == 4)
    }

    test("a struct with a list and then a number") {
      assert(struct_then_number(0) == 3)
      assert(struct_then_number(4) == 4)
    }

    test("in their heads") {
      assert(heads_with_list_and_number([7, 8], 0) == 8)
      assert(heads_with_list_and_number([7, 8], 5) == 3)
    }
  }

  # The pattern names the generic struct only. Which struct it is, and so what is
  # in its fields, stands in the type of the parameter.
  describe("a head that takes a generic struct apart binds") {
    test("a list") {
      crate = %FunctionHeadMatchTest.Crate([i64]){value: doubled([1, 2]), size: 3}
      assert(List.length(opened(crate)) == 2)
      assert(List.length(longer(crate)) == 3)
      assert(List.get(crate.value, 1) == 4)
    }

    test("a map") {
      crate = %FunctionHeadMatchTest.Crate(%{Atom => i64}){value: %{one: 1, two: 2}, size: 3}
      counts = opened(crate)
      assert(Map.get(counts, :two, 0) == 2)
      assert(Map.size(crate.value) == 2)
    }

    test("a list, a string and a number in one program") {
      assert(List.length(opened(%FunctionHeadMatchTest.Crate([i64]){value: doubled([1, 2, 3]), size: 1})) == 3)
      assert(opened(%FunctionHeadMatchTest.Crate(String){value: "a" <> "b", size: 1}) == "ab")
      assert(opened(%FunctionHeadMatchTest.Crate(i64){value: 7, size: 1}) == 7)
    }

    test("a list beside a number, in one of two clauses") {
      crate = %FunctionHeadMatchTest.Crate([i64]){value: doubled([1, 2]), size: 3}
      assert(size_or_length(0, crate) == 3)
      assert(size_or_length(1, crate) == 2)
      assert(List.length(crate.value) == 2)
    }
  }

  describe("a struct pattern in a checked function head -- leak freedom") {
    # `assert_no_leaks` observes the releases under `Memory.Tracking`; it is a
    # documented no-op under the refcounted `Memory.ARC` corpus manager.
    test("releases the field it binds") {
      assert_no_leaks {
        node = %FunctionHeadMatchTest.Node{kind: :branch, children: doubled([1, 2, 3])}
        assert(List.length(children_of(node)) == 3)
      }
    }
  }

  fn positive(value :: i64) -> String if value > 0 {
    "positive"
  }

  fn zero(0) -> String {
    "zero"
  }

  fn yes(:yes) -> String {
    "yes"
  }

  fn greet("hi") -> String {
    "hello"
  }

  fn tagged({:ok, value} :: {Atom, i64}) -> i64 {
    value
  }

  fn pair({0, second} :: {i64, i64}) -> i64 {
    second
  }

  fn first([head | _rest] :: [i64]) -> i64 {
    head
  }

  fn second([_head, element | _rest] :: [i64]) -> i64 {
    element
  }

  fn named(%{name: name} :: %{Atom => String}) -> String {
    name
  }

  fn count_down_to_zero(remaining :: i64, total :: i64) -> i64 if remaining >= 0 {
    if remaining == 0 {
      total
    } else {
      count_down_to_zero(remaining - 1, total + remaining)
    }
  }

  fn count_up(count :: i64, limit :: i64) -> i64 if count < limit {
    count_up(count + 1, limit)
  }

  fn count_up(count :: i64, _limit :: i64) -> i64 {
    count
  }

  fn doubled(values :: [i64]) -> [i64] {
    Enum.map(values, fn(value :: i64) -> i64 { value * 2 })
  }

  fn children_of(%FunctionHeadMatchTest.Node{kind: :branch, children: children} :: FunctionHeadMatchTest.Node) -> [i64] {
    children
  }

  fn opened(%FunctionHeadMatchTest.Crate{value: value} :: FunctionHeadMatchTest.Crate(anything)) -> anything {
    value
  }

  fn longer(%FunctionHeadMatchTest.Crate{value: value, size: size} :: FunctionHeadMatchTest.Crate([i64])) -> [i64] {
    List.push(value, size)
  }

  fn size_or_length(0 :: i64, %FunctionHeadMatchTest.Crate{size: size} :: FunctionHeadMatchTest.Crate([i64])) -> i64 {
    size
  }

  fn size_or_length(_number :: i64, %FunctionHeadMatchTest.Crate{value: value} :: FunctionHeadMatchTest.Crate([i64])) -> i64 {
    List.length(value)
  }

  fn list_then_number(0 :: i64) -> [i64] {
    items = [1, 2, 3]
    other = items
    longer = List.push(other, 4)
    List.push(longer, List.length(items))
  }

  fn list_then_number(count :: i64) -> [i64] {
    next = count + 1
    again = next
    [next, again]
  }

  fn number_then_list(0 :: i64) -> i64 {
    next = 1
    again = next
    next + again
  }

  fn number_then_list(count :: i64) -> i64 {
    items = [count, 2]
    longer = List.push(items, 3)
    List.length(longer)
  }

  fn map_then_number(:map, count :: i64) -> i64 {
    items = %{1 => count}
    more = Map.put(items, 2, 3)
    Map.size(more) * 10 + Map.size(items)
  }

  fn map_then_number(_ :: Atom, count :: i64) -> i64 {
    next = count
    again = next
    again
  }

  fn struct_then_number(0 :: i64) -> i64 {
    node = %FunctionHeadMatchTest.Node{kind: :branch, children: [1, 2, 3]}
    other = node
    List.length(other.children)
  }

  fn struct_then_number(count :: i64) -> i64 {
    next = count
    next
  }

  fn heads_with_list_and_number([_head | rest] :: [i64], 0 :: i64) -> i64 {
    others = rest
    List.head(others)
  }

  fn heads_with_list_and_number(values :: [i64], count :: i64) -> i64 {
    longer = List.push(values, count)
    List.length(longer)
  }
}

pub struct FunctionHeadMatchTest.Node {
  kind :: Atom
  children :: [i64]
}

pub struct FunctionHeadMatchTest.Crate(item) {
  value :: item
  size :: i64
}
