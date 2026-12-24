## A value never changes, whatever the manager of the process that holds it.
##
## `List` and `Map` functions change their argument in place when nobody else
## holds it. Only a refcount can prove that at run time, and a process has
## refcounts only when its own manager keeps them. In a binary with several
## managers the runtime is compiled for the manifest's manager, so it must ask
## the running process's manager. When it asked the manifest's, a
## `Memory.Arena` child of an ARC program saw its originals change.
##
## Every worker below runs the same functions. Each function derives a new value
## from an original, or from a second name of it, and returns a number that
## tells whether the original stayed as it was. `script_fixtures/
## run_two_manager_proof.sh` runs this suite with other manifest managers.

@doc = """
  A protocol whose values are boxed when they are passed on under its name.
  """

pub protocol Concurrency.Weighed {
  @doc = """
    The weight of `thing`.
    """

  fn weight(thing) -> i64
}

@doc = """
  A value to box.
  """

pub struct Concurrency.Stone {
  mass :: i64
}

@doc = """
  A stone weighs its mass.
  """

pub impl Concurrency.Weighed for Concurrency.Stone {
  @doc = """
    The stone's mass.
    """

  pub fn weight(stone :: Concurrency.Stone) -> i64 {
    stone.mass
  }
}

@doc = """
  A struct that holds one of its own kind, which gets a cell of its own.
  """

pub struct Concurrency.Link {
  value :: i64
  next :: Concurrency.Link | nil
}

@doc = """
  Functions that derive one value from another and report both.
  """

pub struct Concurrency.ValueSemanticsWorkload {
  pub fn prepended() -> i64 {
    original = [1, 2, 3]
    longer = [0 | original]
    List.length(original) * 100 + List.length(longer) * 10 + List.head(original)
  }

  pub fn appended() -> i64 {
    original = [1, 2, 3]
    longer = original <> [4]
    longest = original <> [5, 6]
    List.length(original) * 1000 + List.length(longer) * 100 + List.length(longest) * 10 + List.last(longer)
  }

  pub fn pushed() -> i64 {
    original = [1, 2, 3]
    longer = List.push(original, 4)
    List.length(original) * 100 + List.length(longer) * 10 + List.last(longer)
  }

  pub fn replaced_element() -> i64 {
    original = [1, 2, 3]
    replaced = List.set(original, 0, 9)
    List.head(original) * 10 + List.head(replaced)
  }

  ## The second name keeps pointing at the original while the first one grows.
  pub fn grown_through_a_second_name() -> i64 {
    original = [1, 2, 3]
    second_name = original
    grown = List.push(List.push(List.push(second_name, 4), 5), 6)
    changed = List.set(second_name, 1, 8)
    List.length(original) * 1000 + List.length(grown) * 100 + List.get(original, 1) * 10 + List.get(changed, 1)
  }

  pub fn put_and_deleted() -> i64 {
    original = %{1 => 10}
    larger = Map.put(original, 2, 20)
    overwritten = Map.put(original, 1, 30)
    smaller = Map.delete(larger, 1)
    Map.size(original) * 1000000 + Map.size(larger) * 100000 + Map.size(smaller) * 10000 + Map.get(original, 1, 0) * 100 + Map.get(overwritten, 1, 0)
  }

  pub fn merged() -> i64 {
    left = %{1 => 10}
    right = %{2 => 20}
    both = Map.merge(left, right)
    Map.size(left) * 100 + Map.size(right) * 10 + Map.size(both)
  }

  ## An iterator state is a value too: two steps from it give the same element.
  pub fn list_steps_from_one_state() -> i64 {
    case Enumerable.next([10, 20, 30]) {
      {:cont, first, state} -> Concurrency.ValueSemanticsWorkload.two_list_steps(first, state)
      {:done, _, _} -> -1 :: i64
    }
  }

  pub fn two_list_steps(first :: i64, state :: [i64]) -> i64 {
    first * 10000 + Concurrency.ValueSemanticsWorkload.list_step(state) * 100 + Concurrency.ValueSemanticsWorkload.list_step(state)
  }

  pub fn list_step(state :: [i64]) -> i64 {
    case Enumerable.next(state) {
      {:cont, element, _} -> element
      {:done, _, _} -> 0 :: i64
    }
  }

  pub fn map_steps_from_one_state() -> i64 {
    case Enumerable.next(%{1 => 10, 2 => 20, 3 => 30}) {
      {:cont, _, state} -> Concurrency.ValueSemanticsWorkload.two_map_steps(state)
      {:done, _, _} -> -1 :: i64
    }
  }

  pub fn two_map_steps(state :: %{i64 => i64}) -> i64 {
    Concurrency.ValueSemanticsWorkload.map_step(state) * 10 + Concurrency.ValueSemanticsWorkload.map_step(state)
  }

  pub fn map_step(state :: %{i64 => i64}) -> i64 {
    case Enumerable.next(state) {
      {:cont, {key, _}, _} -> key
      {:done, _, _} -> 0 :: i64
    }
  }

  ## A list inside another value is shared as well.
  pub fn nested() -> i64 {
    inner = [1, 2]
    outer = [inner, inner]
    longer = List.push(List.head(outer), 3)
    changed = List.set(List.last(outer), 0, 7)
    List.length(inner) * 1000 + List.length(List.last(outer)) * 100 + List.length(longer) * 10 + List.head(inner) * List.head(changed)
  }

  pub fn iterated() -> i64 {
    numbers = List.new_filled(100, 2)
    doubled = for number <- numbers { number * 2 }
    List.length(doubled) * 100 + List.last(doubled) * 10 + List.head(numbers)
  }

  ## A boxed value lies in a cell of the process's heap and goes back there.
  pub fn boxed_with_two_owners() -> i64 {
    Concurrency.ValueSemanticsWorkload.weighed_twice(%Concurrency.Stone{mass: 7}) * 100 + Concurrency.ValueSemanticsWorkload.weighed_twice(%Concurrency.Stone{mass: 4})
  }

  pub fn weighed_twice(thing :: Concurrency.Weighed) -> i64 {
    second_owner = thing
    Concurrency.Weighed.weight(second_owner) + Concurrency.Weighed.weight(thing)
  }

  ## Two links hold the same tail.
  pub fn linked() -> i64 {
    tail = %Concurrency.Link{value: 5, next: nil}
    left = %Concurrency.Link{value: 1, next: tail}
    right = %Concurrency.Link{value: 2, next: tail}
    Concurrency.ValueSemanticsWorkload.link_total(left) * 100 + Concurrency.ValueSemanticsWorkload.link_total(right) * 10 + Concurrency.ValueSemanticsWorkload.link_total(tail)
  }

  pub fn link_total(nil) -> i64 {
    0 :: i64
  }

  pub fn link_total(link :: Concurrency.Link) -> i64 {
    link.value + Concurrency.ValueSemanticsWorkload.link_total(link.next)
  }
}

pub struct Concurrency.PerProcessValueSemanticsTest {
  use Zest.Case

  describe("a value stays as it is, whatever the process's manager") {
    test("in a child of the program's own manager") {
      child = Process.spawn(&Concurrency.PerProcessValueSemanticsTest.worker/0)
      assert(originals_unchanged(child.raw) == "")
    }

    test("in a Memory.ARC child") {
      child = Process.spawn(&Concurrency.PerProcessValueSemanticsTest.worker/0, Memory.ARC)
      assert(originals_unchanged(child.raw) == "")
    }

    test("in a Memory.ORC child") {
      child = Process.spawn(&Concurrency.PerProcessValueSemanticsTest.worker/0, Memory.ORC)
      assert(originals_unchanged(child.raw) == "")
    }

    test("in a Memory.Arena child") {
      child = Process.spawn(&Concurrency.PerProcessValueSemanticsTest.worker/0, Memory.Arena)
      assert(originals_unchanged(child.raw) == "")
    }

    test("in a Memory.Tracking child") {
      child = Process.spawn(&Concurrency.PerProcessValueSemanticsTest.worker/0, Memory.Tracking)
      assert(originals_unchanged(child.raw) == "")
    }
  }

  ## The names of the functions whose numbers the child got wrong.
  fn originals_unchanged(child :: u64) -> String {
    _ready = Process.send((Pid.of(child) :: Pid(u64)), Process.self().raw)
    prepended = wrong_unless("prepended ", 341)
    appended = wrong_unless("appended ", 3454)
    pushed = wrong_unless("pushed ", 344)
    replaced = wrong_unless("replaced_element ", 19)
    grown = wrong_unless("grown_through_a_second_name ", 3628)
    put = wrong_unless("put_and_deleted ", 1211030)
    merged = wrong_unless("merged ", 112)
    list_steps = wrong_unless("list_steps_from_one_state ", 102020)
    map_steps = wrong_unless("map_steps_from_one_state ", 22)
    nested = wrong_unless("nested ", 2237)
    iterated = wrong_unless("iterated ", 10042)
    boxed = wrong_unless("boxed_with_two_owners ", 1408)
    linked = wrong_unless("linked ", 675)
    prepended <> appended <> pushed <> replaced <> grown <> put <> merged <> list_steps <> map_steps <> nested <> iterated <> boxed <> linked
  }

  fn wrong_unless(name :: String, expected :: i64) -> String {
    case Process.receive_raw(i64) == expected {
      true -> ""
      false -> name
    }
  }

  pub fn worker() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    _prepended = Process.send(parent, Concurrency.ValueSemanticsWorkload.prepended())
    _appended = Process.send(parent, Concurrency.ValueSemanticsWorkload.appended())
    _pushed = Process.send(parent, Concurrency.ValueSemanticsWorkload.pushed())
    _replaced = Process.send(parent, Concurrency.ValueSemanticsWorkload.replaced_element())
    _grown = Process.send(parent, Concurrency.ValueSemanticsWorkload.grown_through_a_second_name())
    _put = Process.send(parent, Concurrency.ValueSemanticsWorkload.put_and_deleted())
    _merged = Process.send(parent, Concurrency.ValueSemanticsWorkload.merged())
    _list_steps = Process.send(parent, Concurrency.ValueSemanticsWorkload.list_steps_from_one_state())
    _map_steps = Process.send(parent, Concurrency.ValueSemanticsWorkload.map_steps_from_one_state())
    _nested = Process.send(parent, Concurrency.ValueSemanticsWorkload.nested())
    _iterated = Process.send(parent, Concurrency.ValueSemanticsWorkload.iterated())
    _boxed = Process.send(parent, Concurrency.ValueSemanticsWorkload.boxed_with_two_owners())
    _linked = Process.send(parent, Concurrency.ValueSemanticsWorkload.linked())
    nil
  }
}
