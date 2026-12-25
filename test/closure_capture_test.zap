## A closure borrows the values it captures: they belong to its environment,
## which outlives every call. Whatever the body does with a captured value, and
## however often the closure is called, the value is as it was.

@doc = """
  Something with a label of its own.
  """

pub protocol ClosureCaptureTest.Labelled {
  @doc = """
    The label.
    """

  fn label(labelled) -> String
}

@doc = """
  A person whose name is their label.
  """

pub struct ClosureCaptureTest.Person {
  name :: String
}

@doc = """
  A person's label is their name.
  """

pub impl ClosureCaptureTest.Labelled for ClosureCaptureTest.Person {
  pub fn label(person :: ClosureCaptureTest.Person) -> String {
    person.name
  }
}

@doc = """
  A struct that holds a list and a string.
  """

pub struct ClosureCaptureTest.Basket {
  items :: [i64]
  owner :: String
}

@doc = """
  A struct that holds another one of its kind, so that it is a counted value
  itself.
  """

pub struct ClosureCaptureTest.Tree {
  value :: i64
  left :: ClosureCaptureTest.Tree | nil
}

@doc = """
  A union that can hold a list.
  """

pub union ClosureCaptureTest.Cargo {
  Nothing,
  Load :: [i64]
}

@doc = """
  Values that have a reference count, made from a number.
  """

pub struct ClosureCaptureTest.Values {
  @doc = """
    A list of three numbers.
    """

  pub fn list(first :: i64) -> [i64] {
    [first, first + 1, first + 2]
  }

  @doc = """
    A map of two numbers.
    """

  pub fn map(first :: i64) -> %{Atom -> i64} {
    %{one: first, two: first + 1}
  }

  @doc = """
    A string of eight characters, for a number of one digit.
    """

  pub fn text(first :: i64) -> String {
    "number " <> Integer.to_string(first)
  }

  @doc = """
    A struct with a list and a string.
    """

  pub fn basket(first :: i64) -> ClosureCaptureTest.Basket {
    %ClosureCaptureTest.Basket{items: list(first), owner: text(first)}
  }

  @doc = """
    A struct that holds another one of its kind.
    """

  pub fn tree(first :: i64) -> ClosureCaptureTest.Tree {
    %ClosureCaptureTest.Tree{value: first, left: %ClosureCaptureTest.Tree{value: first + 1, left: nil}}
  }

  @doc = """
    A protocol value.
    """

  pub fn labelled(first :: i64) -> ClosureCaptureTest.Labelled {
    %ClosureCaptureTest.Person{name: text(first)}
  }

  @doc = """
    A union value that holds a list.
    """

  pub fn cargo(first :: i64) -> ClosureCaptureTest.Cargo {
    ClosureCaptureTest.Cargo.Load(list(first))
  }
}

@doc = """
  Functions that call the function they are given.
  """

pub struct ClosureCaptureTest.Caller {
  @doc = """
    Does not call it.
    """

  pub fn never(_callback :: fn(i64) -> i64) -> i64 {
    0
  }

  @doc = """
    Calls it once, with 1.
    """

  pub fn once(callback :: fn(i64) -> i64) -> i64 {
    callback(1)
  }

  @doc = """
    Calls it with `times`, ..., 2, 1 and adds the results. The list it makes
    before each call takes the place of a captured list that a call freed.
    """

  pub fn many(callback :: fn(i64) -> i64, times :: i64) -> i64 {
    if times == 0 {
      0
    } else {
      filler = [7001, 7002, 7003]
      callback(times) + many(callback, times - 1) + List.length(filler) - 3
    }
  }

  @doc = """
    Calls two functions, one after the other, twice.
    """

  pub fn both(first :: fn(i64) -> i64, second :: fn(i64) -> i64) -> i64 {
    first(1) + second(2) + first(3) + second(4)
  }

  @doc = """
    Adds the lengths of the lists that it returns.
    """

  pub fn lengths(callback :: fn(i64) -> [i64], times :: i64) -> i64 {
    if times == 0 {
      0
    } else {
      List.length(callback(times)) + lengths(callback, times - 1)
    }
  }

  @doc = """
    Calls itself with a closure of its own instead of the one it was given.
    """

  pub fn replaced(callback :: fn(i64) -> i64, times :: i64) -> i64 {
    if times == 0 {
      callback(1)
    } else {
      items = [times, times + 1]
      replaced(fn(number :: i64) -> i64 { number + List.get(items, 0) }, times - 1)
    }
  }
}

@doc = """
  The program of issue #540.
  """

pub struct ClosureCaptureTest.Mapped {
  @doc = """
    Adds up a list.
    """

  pub fn total(numbers :: [i64], index :: i64, seen :: i64) -> i64 {
    case index < List.length(numbers) {
      true -> total(numbers, index + 1, seen + List.get(numbers, index))
      false -> seen
    }
  }

  @doc = """
    Maps a list with a closure that captures a list.
    """

  pub fn mapped_total(first :: i64) -> i64 {
    captured = [first, 200]
    sums = List.map([1, 2, 3], fn(number :: i64) -> i64 { number + List.get(captured, 1) })
    total(sums, 0, 0)
  }

  @doc = """
    Does it `remaining` times.
    """

  pub fn repeat(remaining :: i64, seen :: i64) -> i64 {
    case remaining > 0 {
      true -> repeat(remaining - 1, seen + mapped_total(remaining))
      false -> seen
    }
  }
}

pub struct ClosureCaptureTest {
  use Zest.Case

  describe("a closure that is called many times reads its captured") {
    test("list") {
      assert_no_leaks {
        assert(reads_list(1) == 25)
      }
    }

    test("map") {
      assert_no_leaks {
        assert(reads_map(1) == 25)
      }
    }

    test("string") {
      assert_no_leaks {
        assert(reads_text(1) == 55)
      }
    }

    test("struct with a list and a string") {
      assert_no_leaks {
        assert(reads_basket(1) == 70)
      }
    }

    test("struct that holds another one of its kind") {
      assert_no_leaks {
        assert(reads_tree(1) == 20)
      }
    }

    test("protocol value") {
      assert_no_leaks {
        assert(reads_labelled(1) == 55)
      }
    }

    test("union") {
      assert_no_leaks {
        assert(reads_cargo(1) == 30)
      }
    }

    test("parameter of the function around it") {
      assert_no_leaks {
        assert(reads_parameter(ClosureCaptureTest.Values.list(1)) == 25)
      }
    }

    test("list and map that a generic function made") {
      assert_no_leaks {
        assert(reads_pushed(1) == 35)
        assert(reads_stored(1) == 30)
      }
    }
  }

  describe("a captured list is there after the closure ran") {
    test("not at all") {
      assert_no_leaks {
        assert(called_never(1) == 3)
        assert(made_and_not_called(1) == 1)
      }
    }

    test("once") {
      assert_no_leaks {
        assert(called_once(1) == 5)
      }
    }

    test("by its name, three times") {
      assert_no_leaks {
        assert(called_by_name(1) == 14)
      }
    }

    test("in a list function, again and again") {
      assert_no_leaks {
        assert(ClosureCaptureTest.Mapped.repeat(1000, 0) == 606000)
      }
    }

    test("beside another closure that captured the same list") {
      assert_no_leaks {
        assert(two_closures(1) == 20)
      }
    }

    test("inside another closure") {
      assert_no_leaks {
        assert(closure_in_closure(1) == 105)
      }
    }

    test("with a list that was changed after the closure was made") {
      assert_no_leaks {
        assert(changed_after_capture(1) == 10)
        assert(rebound_after_capture(1) == 13)
      }
    }
  }

  describe("a closure can keep its captured list") {
    test("in one branch and not in the other") {
      assert_no_leaks {
        assert(used_in_one_branch(1) == 15)
        assert(chosen_in_one_branch(1) == 7)
      }
    }

    test("as its result") {
      assert_no_leaks {
        assert(returned(1) == 18)
      }
    }

    test("in a list and in a map") {
      assert_no_leaks {
        assert(put_in_list(1) == 30)
        assert(put_in_map(1) == 30)
      }
    }

    test("under another name") {
      assert_no_leaks {
        assert(renamed(1) == 35)
      }
    }
  }

  describe("a captured list does not change when the closure") {
    test("adds to it") {
      assert_no_leaks {
        assert(pushed(1) == 2003)
      }
    }

    test("hands it to a function that calls itself") {
      assert_no_leaks {
        assert(counted_down(1) == 15)
        assert(grown(1) == 3003)
      }
    }

    test("hands it to a function that takes it over") {
      assert_no_leaks {
        assert(taken_over(1) == 20)
      }
    }
  }

  describe("a function that calls itself with a new closure") {
    test("keeps what that closure captured") {
      assert_no_leaks {
        assert(ClosureCaptureTest.Caller.replaced(fn(number :: i64) -> i64 { number }, 3) == 2)
      }
    }
  }

  describe("a closure that leaves the branch it was made in keeps its captured") {
    test("list, out of a case") {
      assert_no_leaks {
        assert(leaves_case(1) == 13)
      }
    }

    test("list, out of an if") {
      assert_no_leaks {
        assert(leaves_if(1) == 13)
      }
    }

    test("list, out of two branches") {
      assert_no_leaks {
        assert(leaves_two_branches(1) == 13)
      }
    }

    test("map, string and protocol value") {
      assert_no_leaks {
        assert(leaves_with_map(1) == 9)
        assert(leaves_with_text(1) == 22)
        assert(leaves_with_labelled(1) == 22)
      }
    }

    test("list from outside, which is changed afterwards") {
      assert_no_leaks {
        assert(leaves_and_list_changes(1) == 17)
      }
    }

    test("list, when it is called on the spot or passed on") {
      assert_no_leaks {
        assert(leaves_and_is_called(1) == 3)
        assert(leaves_and_is_passed_on(1) == 25)
      }
    }
  }

  describe("a named function inside a function") {
    test("reads a list around it") {
      assert_no_leaks {
        assert(named_reads(ClosureCaptureTest.Values.list(1)) == 15)
      }
    }

    test("returns a list around it") {
      assert_no_leaks {
        assert(named_returns(ClosureCaptureTest.Values.list(1)) == 9)
      }
    }

    test("adds to a list around it") {
      assert_no_leaks {
        assert(named_pushes(ClosureCaptureTest.Values.list(1)) == 443)
      }
    }

    test("takes a list beside the one around it") {
      assert_no_leaks {
        assert(named_takes_list(ClosureCaptureTest.Values.list(1)) == 453)
        assert(named_grows_argument(ClosureCaptureTest.Values.list(1)) == 33)
      }
    }

    test("calls itself") {
      assert_no_leaks {
        assert(named_calls_itself(ClosureCaptureTest.Values.list(1)) == 53)
      }
    }

    test("is called by a closure") {
      assert_no_leaks {
        assert(named_in_closure(ClosureCaptureTest.Values.list(1)) == 25)
      }
    }

    test("is passed on as a value") {
      assert_no_leaks {
        assert(named_as_value(ClosureCaptureTest.Values.list(1)) == 25)
      }
    }
  }

  describe("a function inside a function owns what it is given and not what is around it") {
    test("when it gives back a list that it was given") {
      assert_no_leaks {
        assert(local_chain([1, 2, 3], 5) == 1723)
      }
    }

    test("when it asks for its list alone") {
      assert_no_leaks {
        assert(local_unique(1) == 311)
      }
    }

    test("when it calls itself with a new list") {
      assert_no_leaks {
        assert(local_loop(1) == 4111)
        assert(local_loop_between(ClosureCaptureTest.Values.list(1)) == 3413)
      }
    }

    test("when it calls itself and goes on afterwards") {
      assert_no_leaks {
        assert(local_sum(4) == 10)
        assert(local_joined(ClosureCaptureTest.Values.list(1), 3) == 9)
      }
    }

    test("with a number, a list and a map around it") {
      assert_no_leaks {
        assert(local_with_three(1) == 4103)
      }
    }
  }

  describe("a function inside a function borrows a unique parameter of the one around it") {
    test("when it reads it, and is called twice") {
      assert_no_leaks {
        assert(unique_read([1, 2, 3], 4) == 5)
        assert(unique_read_twice([1, 2, 3], 4) == 11)
      }
    }

    test("when the function around it reads or changes it afterwards") {
      assert_no_leaks {
        assert(unique_read_around([1, 2, 3], 4) == 7)
        assert(unique_read_then_changed([1, 2, 3], 4) == 59)
        assert(unique_changed_around([1, 2, 3]) == 19)
      }
    }

    test("when it gives it back, and is called twice") {
      assert_no_leaks {
        assert(unique_returned([1, 2, 3], 4) == 1)
        assert(unique_returned_twice([1, 2, 3]) == 9333)
      }
    }

    test("when it changes it") {
      assert_no_leaks {
        assert(unique_changed([1, 2, 3]) == 18)
        assert(unique_changed_twice([1, 2, 3]) == 1789)
      }
    }

    test("when it passes it on to a function that takes it over") {
      assert_no_leaks {
        assert(unique_passed_on([1, 2, 3]) == 454)
      }
    }

    test("when it calls itself") {
      assert_no_leaks {
        assert(unique_in_loop([1, 2, 3], 4) == 11)
      }
    }

    test("when it is a map") {
      assert_no_leaks {
        assert(unique_map(%{1 => 5, 2 => 6}) == 5922)
      }
    }
  }

  fn reads_list(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + List.get(captured, 1) }, 5)
  }

  fn reads_map(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.map(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + Map.get(captured, :two, 0) }, 5)
  }

  fn reads_text(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.text(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + String.length(captured) }, 5)
  }

  fn reads_basket(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.basket(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + List.length(captured.items) + String.length(captured.owner) }, 5)
  }

  fn reads_tree(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.tree(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + captured.value }, 5)
  }

  fn reads_labelled(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.labelled(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + String.length(ClosureCaptureTest.Labelled.label(captured)) }, 5)
  }

  fn reads_cargo(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.cargo(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 {
      case captured {
        ClosureCaptureTest.Cargo.Load(items) -> number + List.length(items)
        ClosureCaptureTest.Cargo.Nothing -> 0
      }
    }, 5)
  }

  fn reads_parameter(captured :: [i64]) -> i64 {
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + List.get(captured, 1) }, 5)
  }

  fn reads_pushed(first :: i64) -> i64 {
    captured = List.push(ClosureCaptureTest.Values.list(first), 9)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + List.length(captured) }, 5)
  }

  fn reads_stored(first :: i64) -> i64 {
    captured = Map.put(ClosureCaptureTest.Values.map(first), :three, 3)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { number + Map.size(captured) }, 5)
  }

  fn called_never(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    called = ClosureCaptureTest.Caller.never(fn(number :: i64) -> i64 { number + List.get(captured, 1) })
    called + List.length(captured)
  }

  fn made_and_not_called(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    _reader = fn(number :: i64) -> i64 { number + List.get(captured, 1) }
    List.get(captured, 0)
  }

  fn called_once(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    called = ClosureCaptureTest.Caller.once(fn(number :: i64) -> i64 { number + List.get(captured, 1) })
    filler = ClosureCaptureTest.Values.list(7000)
    called + List.get(captured, 1) + List.length(filler) - 3
  }

  fn called_by_name(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    reader = fn(number :: i64) -> i64 { number + List.get(captured, 1) }
    called = reader(1) + reader(2) + reader(3)
    filler = ClosureCaptureTest.Values.list(7000)
    called + List.get(captured, 1) + List.length(filler) - 3
  }

  fn two_closures(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.both(fn(number :: i64) -> i64 { number + List.get(captured, 1) }, fn(number :: i64) -> i64 { number + List.get(captured, 2) })
  }

  fn closure_in_closure(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 {
      ClosureCaptureTest.Caller.many(fn(inner :: i64) -> i64 { inner + number + List.get(captured, 1) }, 3)
    }, 5)
  }

  fn changed_after_capture(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    reader = fn(number :: i64) -> i64 { number + List.length(captured) }
    before = reader(1)
    changed = List.push(captured, 9)
    before + reader(1) + List.length(changed) - 2
  }

  fn rebound_after_capture(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    reader = fn(number :: i64) -> i64 { number + List.length(captured) }
    captured = List.push(captured, 9)
    reader(1) + reader(2) + List.length(captured)
  }

  fn used_in_one_branch(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 {
      if number == 2 {
        List.get(captured, 1)
      } else {
        number
      }
    }, 5)
  }

  fn chosen_in_one_branch(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 {
      chosen = if number == 2 { captured } else { [number] }
      List.length(chosen)
    }, 5)
  }

  fn returned(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.lengths(fn(_number :: i64) -> [i64] { captured }, 5) + List.length(captured)
  }

  fn put_in_list(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 {
      held = [captured, captured]
      number + List.length(List.get(held, 1))
    }, 5)
  }

  fn put_in_map(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 {
      held = %{items: captured}
      number + List.length(Map.get(held, :items, []))
    }, 5)
  }

  fn renamed(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 {
      other = captured
      number + List.length(other) + List.get(other, 0)
    }, 5)
  }

  fn pushed(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    lengths = ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { List.length(List.push(captured, number)) }, 5)
    lengths * 100 + List.length(captured)
  }

  fn counted_down(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { count_down(captured, number) }, 5)
  }

  fn count_down(items :: [i64], times :: i64) -> i64 {
    if times == 0 {
      List.length(items)
    } else {
      count_down(items, times - 1)
    }
  }

  fn grown(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    lengths = ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { grow(captured, number) }, 5)
    lengths * 100 + List.length(captured)
  }

  fn grow(items :: [i64], times :: i64) -> i64 {
    if times == 0 {
      List.length(items)
    } else {
      grow(List.push(items, times), times - 1)
    }
  }

  fn taken_over(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    ClosureCaptureTest.Caller.many(fn(_number :: i64) -> i64 { take_over(captured) }, 5)
  }

  fn take_over(items :: unique [i64]) -> i64 {
    List.length(List.push(items, 1))
  }

  fn leaves_case(first :: i64) -> i64 {
    reader = case {first, 5} {
      {1, second} -> {
        captured = [first, second, 9]
        fn(number :: i64) -> i64 { number + List.get(captured, 1) }
      }
      _ -> raise "no reader"
    }
    filler = ClosureCaptureTest.Values.list(7000)
    reader(1) + reader(2) + List.length(filler) - 3
  }

  fn leaves_if(first :: i64) -> i64 {
    reader = if first == 1 {
      captured = [first, 5, 9]
      fn(number :: i64) -> i64 { number + List.get(captured, 1) }
    } else {
      raise "no reader"
    }
    filler = ClosureCaptureTest.Values.list(7000)
    reader(1) + reader(2) + List.length(filler) - 3
  }

  fn leaves_two_branches(first :: i64) -> i64 {
    reader = if first == 1 {
      base = [5]
      case {first, base} {
        {1, [five]} -> {
          captured = [first, five, 9]
          fn(number :: i64) -> i64 { number + List.get(captured, 1) }
        }
        _ -> raise "no reader"
      }
    } else {
      raise "no reader"
    }
    filler = ClosureCaptureTest.Values.list(7000)
    reader(1) + reader(2) + List.length(filler) - 3
  }

  fn leaves_with_map(first :: i64) -> i64 {
    reader = if first == 1 {
      captured = ClosureCaptureTest.Values.map(first)
      fn(number :: i64) -> i64 { number + Map.get(captured, :two, 0) }
    } else {
      raise "no reader"
    }
    filler = ClosureCaptureTest.Values.map(7000)
    reader(1) + reader(2) + Map.size(filler)
  }

  fn leaves_with_text(first :: i64) -> i64 {
    reader = if first == 1 {
      captured = ClosureCaptureTest.Values.text(first)
      fn(number :: i64) -> i64 { number + String.length(captured) }
    } else {
      raise "no reader"
    }
    reader(1) + reader(5)
  }

  fn leaves_with_labelled(first :: i64) -> i64 {
    reader = if first == 1 {
      captured = ClosureCaptureTest.Values.labelled(first)
      fn(number :: i64) -> i64 { number + String.length(ClosureCaptureTest.Labelled.label(captured)) }
    } else {
      raise "no reader"
    }
    reader(1) + reader(5)
  }

  fn leaves_and_list_changes(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    reader = if first == 1 {
      fn(number :: i64) -> i64 { number + List.length(captured) }
    } else {
      raise "no reader"
    }
    longer = List.push(captured, 9)
    longest = List.push(longer, 9)
    reader(1) + reader(2) + List.length(longest) + 3
  }

  fn leaves_and_is_called(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    (if first == 1 { fn(number :: i64) -> i64 { number + List.get(captured, 1) } } else { raise "no reader" })(1)
  }

  fn leaves_and_is_passed_on(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    reader = if first == 1 {
      fn(number :: i64) -> i64 { number + List.get(captured, 1) }
    } else {
      raise "no reader"
    }
    ClosureCaptureTest.Caller.many(reader, 5)
  }

  fn named_reads(captured :: [i64]) -> i64 {
    fn read(number :: i64) -> i64 {
      number + List.get(captured, 1)
    }

    read(1) + read(2) + read(3) + List.length(captured)
  }

  fn named_returns(captured :: [i64]) -> i64 {
    fn give(_number :: i64) -> [i64] {
      captured
    }

    List.length(give(1)) + List.length(give(2)) + List.length(captured)
  }

  fn named_pushes(captured :: [i64]) -> i64 {
    fn push(number :: i64) -> [i64] {
      List.push(captured, number)
    }

    List.length(push(1)) * 100 + List.length(push(2)) * 10 + List.length(captured)
  }

  fn named_takes_list(captured :: [i64]) -> i64 {
    fn joined(more :: [i64]) -> i64 {
      List.length(List.append(captured, more))
    }

    joined([1]) * 100 + joined([1, 2]) * 10 + List.length(captured)
  }

  fn named_grows_argument(captured :: [i64]) -> i64 {
    fn grow_argument(collected :: [i64]) -> [i64] {
      List.push(collected, List.get(captured, 1))
    }

    List.length(grow_argument([1, 2])) * 10 + List.length(captured)
  }

  fn named_calls_itself(captured :: [i64]) -> i64 {
    fn collect(collected :: [i64], times :: i64) -> [i64] {
      if times == 0 {
        collected
      } else {
        collect(List.push(collected, List.get(captured, 1)), times - 1)
      }
    }

    List.length(collect([], 5)) * 10 + List.length(captured)
  }

  fn named_in_closure(captured :: [i64]) -> i64 {
    fn read(number :: i64) -> i64 {
      number + List.get(captured, 1)
    }

    ClosureCaptureTest.Caller.many(fn(number :: i64) -> i64 { read(number) }, 5)
  }

  fn named_as_value(captured :: [i64]) -> i64 {
    fn read(number :: i64) -> i64 {
      number + List.get(captured, 1)
    }

    ClosureCaptureTest.Caller.many(read, 5)
  }

  fn local_over(captured :: [i64], first :: i64) -> [i64] {
    fn grow(more :: [i64]) -> [i64] {
      List.push(more, List.get(captured, 0))
    }

    items = [first, 7]
    grow(items)
  }

  fn local_chained(items :: [i64], times :: i64) -> [i64] {
    if times == 0 { items } else { local_chained(local_over(items, times), times - 1) }
  }

  fn local_chain(items :: [i64], times :: i64) -> i64 {
    got = local_chained(items, times)
    filler = [900, 901, 902]
    List.get(got, 0) * 1000 + List.get(got, 1) * 100 + List.get(got, 2) * 10 + List.length(filler)
  }

  fn local_unique(first :: i64) -> i64 {
    fn grow(more :: unique [i64]) -> [i64] {
      List.push(more, first)
    }

    items = [first, 20]
    grown = grow(items)
    List.length(grown) * 100 + List.get(grown, 0) * 10 + List.get(grown, 2)
  }

  fn local_loop(first :: i64) -> i64 {
    fn collect(more :: [i64], times :: i64) -> [i64] {
      if times == 0 { more } else { collect(List.push(more, first), times - 1) }
    }

    start = [first]
    got = collect(start, 3)
    List.length(got) * 1000 + List.get(got, 3) * 100 + List.length(start) * 10 + List.get(start, 0)
  }

  fn local_loop_between(captured :: [i64]) -> i64 {
    fn walk(items :: [i64], times :: i64) -> i64 {
      if times == 0 {
        List.length(items)
      } else {
        if times == 1 { walk(captured, 0) } else { walk(List.push(items, times), times - 1) }
      }
    }

    items = [4]
    walk(items, 3) * 1000 + walk(captured, 0) * 100 + 100 + List.length(items) * 10 + List.length(captured)
  }

  fn local_sum(limit :: i64) -> i64 {
    fn sum(value :: i64) -> i64 {
      if value > limit { 0 } else { value + sum(value + 1) }
    }

    sum(1)
  }

  fn local_joined(captured :: [i64], times :: i64) -> i64 {
    fn joined(left :: i64) -> [i64] {
      if left == 1 { captured } else { List.append(joined(left - 1), captured) }
    }

    List.length(joined(times)) + List.length(captured) - 3
  }

  fn local_with_three(first :: i64) -> i64 {
    captured = ClosureCaptureTest.Values.list(first)
    local_between(captured, %{first => 5, first + 1 => 6}, first) + List.length(captured) - 3
  }

  fn local_between(captured :: [i64], counts :: %{i64 => i64}, first :: i64) -> i64 {
    fn take(items :: [i64], number :: i64) -> i64 {
      longer = List.append(items, captured)
      List.length(longer) * 100 + List.length(captured) + number + first + Map.get(counts, first, 0)
    }

    own = [first]
    take(own, 1) * 10 + List.length(own) + 2
  }

  fn unique_read(base :: unique [i64], seed :: i64) -> i64 {
    fn read(number :: i64) -> i64 { List.get(base, 0) + number }

    read(seed)
  }

  fn unique_read_twice(base :: unique [i64], seed :: i64) -> i64 {
    fn read(number :: i64) -> i64 { List.get(base, 0) + number }

    read(seed) + read(seed + 1)
  }

  fn unique_read_around(base :: unique [i64], seed :: i64) -> i64 {
    fn read(number :: i64) -> i64 { List.get(base, 0) + number }

    got = read(seed)
    got + List.get(base, 1)
  }

  fn unique_read_then_changed(base :: unique [i64], seed :: i64) -> i64 {
    fn read(number :: i64) -> i64 { List.get(base, 0) + number }

    got = read(seed)
    got * 10 + List.get(List.set(base, 0, 9), 0)
  }

  fn unique_returned(base :: unique [i64], seed :: i64) -> i64 {
    fn whole(_number :: i64) -> [i64] { base }

    List.get(whole(seed + 4), 0)
  }

  fn unique_returned_twice(base :: unique [i64]) -> i64 {
    fn whole(_number :: i64) -> [i64] { base }

    first = whole(1)
    second = whole(2)
    changed = List.set(first, 0, 9)
    List.get(changed, 0) * 1000 + List.length(second) * 100 + List.length(first) * 10 + List.length(base)
  }

  fn unique_changed(base :: unique [i64]) -> i64 {
    fn with_first(value :: i64) -> [i64] { List.set(base, 0, value) }

    changed = with_first(8)
    List.get(base, 0) * 10 + List.get(changed, 0)
  }

  fn unique_changed_twice(base :: unique [i64]) -> i64 {
    fn with_first(value :: i64) -> [i64] { List.set(base, 0, value) }

    one = with_first(7)
    two = with_first(8)
    three = List.set(base, 0, 9)
    1000 + List.get(one, 0) * 100 + List.get(two, 0) * 10 + List.get(three, 0)
  }

  fn unique_passed_on(base :: unique [i64]) -> i64 {
    fn longer(value :: i64) -> [i64] { with_one_more(base, value) }

    one = longer(4)
    two = longer(5)
    List.get(one, 3) * 100 + List.get(two, 3) * 10 + List.length(two)
  }

  fn with_one_more(values :: unique [i64], value :: i64) -> [i64] {
    List.push(values, value)
  }

  fn unique_changed_around(base :: unique [i64]) -> i64 {
    fn whole(_number :: i64) -> [i64] { base }

    kept = whole(1)
    changed = List.set(base, 0, 9)
    List.get(kept, 0) * 10 + List.get(changed, 0)
  }

  fn unique_in_loop(base :: unique [i64], times :: i64) -> i64 {
    fn sum(round :: i64) -> i64 {
      if round == 0 { 0 } else { List.get(base, 1) + sum(round - 1) }
    }

    sum(times) + List.length(base)
  }

  fn unique_map(base :: unique %{i64 => i64}) -> i64 {
    fn with_first(value :: i64) -> %{i64 => i64} { Map.put(base, 1, value) }
    fn with_third(value :: i64) -> %{i64 => i64} { Map.put(base, 3, value) }

    changed = with_first(9)
    longer = with_third(9)
    Map.get(base, 1, 0) * 1000 + Map.get(changed, 1, 0) * 100 + (Map.size(longer) - 1) * 10 + Map.size(base)
  }
}
