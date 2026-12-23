## Tuple types in the places whose type the backend emits as a body of its own:
## the slot of a protocol's vtable, a struct field, a captured variable of a
## closure and a return type. Such a body must hold the tuple type and everything
## the tuple type names, in the order in which they name each other, or the
## program does not build: "malformed ZIR: an operand references instruction %N
## (extended tuple_decl), which is not in scope".

@doc = """
  A struct with a tuple field.
  """

pub struct TupleTypePositionsTest.Segment {
  ends :: {i64, i64}
}

@doc = """
  A struct with a field that holds a tuple or nothing.
  """

pub struct TupleTypePositionsTest.Gap {
  ends :: {i64, String} | nil
}

@doc = """
  A struct with a closure field. The closure's one argument reaches it as a
  one-element tuple.
  """

pub struct TupleTypePositionsTest.Transform {
  apply :: fn(i64) -> i64
}

@doc = """
  A struct with a closure field that takes and returns a tuple.
  """

pub struct TupleTypePositionsTest.PairTransform {
  apply :: fn({i64, i64}) -> {i64, i64}
}

pub struct TupleTypePositionsTest {
  use Zest.Case

  describe("a protocol vtable slot") {
    test("returns a tuple from a protocol function") {
      assert(Enum.sum([1, 2, 3, 4]) == 10)
    }

    test("takes the arguments of a boxed closure as a tuple") {
      offset = 5
      transform = %TupleTypePositionsTest.Transform{apply: fn(value :: i64) -> i64 { value + offset }}
      assert(transform.apply(10) == 15)
    }

    test("takes and returns the tuples of a boxed closure") {
      offset = 5
      transform = %TupleTypePositionsTest.PairTransform{apply: fn(pair :: {i64, i64}) -> {i64, i64} {
        {left, right} = pair
        {right + offset, left}
      }}
      assert(transform.apply({1, 2}) == {7, 1})
    }
  }

  describe("a struct field") {
    test("holds a tuple") {
      segment = %TupleTypePositionsTest.Segment{ends: {3, 4}}
      assert(segment.ends == {3, 4})
    }

    test("holds a tuple or nothing") {
      assert(describe_gap(%TupleTypePositionsTest.Gap{ends: {3, "wide"}}) == "3 wide")
      assert(describe_gap(%TupleTypePositionsTest.Gap{ends: nil}) == "none")
    }
  }

  describe("a closure") {
    test("captures a tuple and is called where it is written") {
      pair = {3, 4}
      add = fn(value :: i64) -> i64 {
        {left, right} = pair
        value + left + right
      }
      assert(add(5) == 12)
    }

    test("captures a tuple and is passed on") {
      pair = {3, 4}
      sums = Enum.map([1, 2], fn(value :: i64) -> i64 {
        {left, right} = pair
        value + left * right
      })
      assert(sums == [13, 14])
    }
  }

  describe("a return type") {
    test("is a tuple or nothing") {
      assert(describe_found(find(1)) == "ten 10")
      assert(describe_found(find(2)) == "none")
    }

    test("is a tuple with a list and another tuple in it") {
      {numbers, {name, count}} = tally([4, 5, 6])
      assert(numbers == [4, 5, 6])
      assert(name == "three")
      assert(count == 3)
    }
  }

  fn describe_gap(gap :: TupleTypePositionsTest.Gap) -> String {
    case gap.ends {
      nil -> "none"
      {width, name} -> Integer.to_string(width) <> " " <> name
    }
  }

  fn find(1 :: i64) -> {String, i64} | nil {
    {"ten", 10}
  }

  fn find(_ :: i64) -> {String, i64} | nil {
    nil
  }

  fn describe_found(found :: {String, i64} | nil) -> String {
    case found {
      nil -> "none"
      {name, number} -> name <> " " <> Integer.to_string(number)
    }
  }

  fn tally(numbers :: [i64]) -> {[i64], {String, i64}} {
    {numbers, {"three", List.length(numbers)}}
  }
}
