## Lists and maps are values: whoever holds one keeps seeing what it holds,
## whatever becomes of the list that it came from. A list that nothing else
## refers to is changed in place, and the compiler decides at many calls that
## this is so. These tests keep a list or map in every way there is, change the
## original, and look at both. They must run in a release mode as well, because
## in Debug the compiler leaves the decision to the reference count:
## script_fixtures/run_kept_values.sh does that.

@doc = """
  A struct that keeps a list and a map.
  """

pub struct KeptValuesTest.Holder {
  items :: [i64]
  counts :: %{i64 => i64}
}

@doc = """
  A union that keeps a list or a map.
  """

pub union KeptValuesTest.Either {
  Items :: [i64]
  Counts :: %{i64 => i64}
  Nothing
}

@doc = """
  Something that has a first number. A value of a protocol type is boxed.
  """

pub protocol KeptValuesTest.Numbered {
  @doc = """
    The first number of `value`.
    """

  fn first_number(value) -> i64
}

@doc = """
  The first number of the list in a holder.
  """

pub impl KeptValuesTest.Numbered for KeptValuesTest.Holder {
  @doc = """
    The first number of the holder's list.
    """

  pub fn first_number(holder :: KeptValuesTest.Holder) -> i64 {
    List.get(holder.items, 0)
  }
}

@doc = """
  Something that writes its number into a list.
  """

pub protocol KeptValuesTest.Writer {
  @doc = """
    `values` with the number of `writer` in it.
    """

  fn write(writer, values :: [i64]) -> [i64]
}

@doc = """
  A writer that is never boxed, so that every call of its `write` is a direct
  one. One of them passes a list that it uses again.
  """

pub struct KeptValuesTest.Pen {
  number :: i64
}

@doc = """
  Writes over the first number.
  """

pub impl KeptValuesTest.Writer for KeptValuesTest.Pen {
  @doc = """
    `values` with the number of `pen` in the first place.
    """

  pub fn write(pen :: KeptValuesTest.Pen, values :: [i64]) -> [i64] {
    List.set(values, 0, pen.number)
  }
}

@doc = """
  A writer that is never boxed either. Every call passes a list that nothing
  else refers to, so its `write` may change the list in place.
  """

pub struct KeptValuesTest.Brush {
  number :: i64
}

@doc = """
  Writes at the end.
  """

pub impl KeptValuesTest.Writer for KeptValuesTest.Brush {
  @doc = """
    `values` with the number of `brush` at the end.
    """

  pub fn write(brush :: KeptValuesTest.Brush, values :: [i64]) -> [i64] {
    List.push(values, brush.number)
  }
}

@doc = """
  Functions that keep their argument, hand it on, or only look at it.
  """

pub struct KeptValuesTest.Keep {
  @doc = """
    The list itself.
    """

  pub fn itself(items :: [i64]) -> [i64] {
    items
  }

  @doc = """
    The list itself, through another function.
    """

  pub fn handed_on(items :: [i64]) -> [i64] {
    KeptValuesTest.Keep.itself(items)
  }

  @doc = """
    The list itself, after `depth` calls of this function.
    """

  pub fn after_recursion(items :: [i64], depth :: i64) -> [i64] {
    if depth == 0 {
      items
    } else {
      KeptValuesTest.Keep.after_recursion(items, depth - 1)
    }
  }

  @doc = """
    The list in a tuple.
    """

  pub fn in_tuple(items :: [i64]) -> {[i64], i64} {
    {items, List.length(items)}
  }

  @doc = """
    The list in a list.
    """

  pub fn in_list(items :: [i64]) -> [[i64]] {
    [items]
  }

  @doc = """
    The list at the end of `rows`.
    """

  pub fn pushed(rows :: [[i64]], items :: [i64]) -> [[i64]] {
    List.push(rows, items)
  }

  @doc = """
    The list as a value of a map.
    """

  pub fn in_map(items :: [i64]) -> %{i64 => [i64]} {
    %{1 => items}
  }

  @doc = """
    The list in a struct.
    """

  pub fn in_struct(items :: [i64]) -> KeptValuesTest.Holder {
    %KeptValuesTest.Holder{items: items, counts: %{1 => 1}}
  }

  @doc = """
    The list in a union.
    """

  pub fn in_union(items :: [i64]) -> KeptValuesTest.Either {
    KeptValuesTest.Either.Items(items)
  }

  @doc = """
    The list in a struct in a box.
    """

  pub fn in_box(items :: [i64]) -> KeptValuesTest.Numbered {
    %KeptValuesTest.Holder{items: items, counts: %{1 => 1}}
  }

  @doc = """
    Changes the list while a function remembers it. Both first numbers.
    """

  pub fn in_closure(items :: [i64]) -> {i64, i64} {
    KeptValuesTest.Keep.change_then_read(items, fn(index :: i64) -> i64 { List.get(items, index) })
  }

  @doc = """
    Changes a list, and only then calls `reader`. The first numbers that
    `reader` and the changed list have.
    """

  pub fn change_then_read(items :: [i64], reader :: fn(i64) -> i64) -> {i64, i64} {
    changed = List.set(items, 0, 9)
    {reader(0), List.get(changed, 0)}
  }

  @doc = """
    The list, or a new one.
    """

  pub fn itself_or_new(items :: [i64], use_new :: Bool) -> [i64] {
    case use_new {
      true -> List.new_filled(3, 0)
      false -> items
    }
  }

  @doc = """
    `first` with another first number, or `second`.
    """

  pub fn changed_or_other(first :: [i64], second :: [i64], use_other :: Bool) -> [i64] {
    case use_other {
      true -> second
      false -> List.set(first, 0, 5)
    }
  }

  @doc = """
    The same in a tuple.
    """

  pub fn changed_or_other_in_tuple(first :: [i64], second :: [i64], use_other :: Bool) -> {[i64], i64} {
    if use_other {
      {second, 1}
    } else {
      {List.set(first, 0, 5), 2}
    }
  }

  @doc = """
    Changes one of two lists and looks at the other one.
    """

  pub fn change_one(kept :: [i64], changed :: [i64]) -> {i64, i64} {
    next = List.set(changed, 0, 9)
    {List.get(kept, 0), List.get(next, 0)}
  }

  @doc = """
    The first number of each list.
    """

  pub fn first_of_three(first :: [i64], second :: [i64], third :: [i64]) -> {i64, i64, i64} {
    {List.get(first, 0), List.get(second, 0), List.get(third, 0)}
  }

  @doc = """
    The value of key 1 in each map.
    """

  pub fn first_counts(first :: %{i64 => i64}, second :: %{i64 => i64}, third :: %{i64 => i64}) -> {i64, i64, i64} {
    {Map.get(first, 1, 0), Map.get(second, 1, 0), Map.get(third, 1, 0)}
  }

  @doc = """
    The map itself.
    """

  pub fn map_itself(counts :: %{i64 => i64}) -> %{i64 => i64} {
    counts
  }

  @doc = """
    The map in a tuple.
    """

  pub fn map_in_tuple(counts :: %{i64 => i64}) -> {%{i64 => i64}, i64} {
    {counts, Map.size(counts)}
  }

  @doc = """
    The map in a list.
    """

  pub fn map_in_list(counts :: %{i64 => i64}) -> [%{i64 => i64}] {
    [counts]
  }

  @doc = """
    The map in a struct.
    """

  pub fn map_in_struct(counts :: %{i64 => i64}) -> KeptValuesTest.Holder {
    %KeptValuesTest.Holder{items: [1], counts: counts}
  }

  @doc = """
    The map in a union.
    """

  pub fn map_in_union(counts :: %{i64 => i64}) -> KeptValuesTest.Either {
    KeptValuesTest.Either.Counts(counts)
  }

  @doc = """
    Changes the map while a function remembers it. Both counts of key 1.
    """

  pub fn map_in_closure(counts :: %{i64 => i64}) -> {i64, i64} {
    KeptValuesTest.Keep.map_change_then_read(counts, fn(key :: i64) -> i64 { Map.get(counts, key, 0) })
  }

  @doc = """
    Changes a map, and only then calls `reader`. The counts of key 1 that
    `reader` and the changed map have.
    """

  pub fn map_change_then_read(counts :: %{i64 => i64}, reader :: fn(i64) -> i64) -> {i64, i64} {
    changed = Map.put(counts, 1, 9)
    {reader(1), Map.get(changed, 1, 0)}
  }
}

@doc = """
  Functions with a local function that keeps what it captured: `base`, a
  parameter of the function around it. Each changes `base` afterwards and
  returns the first numbers of the kept and of the changed value.
  """

pub struct KeptValuesTest.Local {
  @doc = """
    The local function returns what it captured.
    """

  pub fn returned(base :: [i64], first :: i64) -> {i64, i64} {
    fn with_base(items :: [i64]) -> [i64] {
      if List.length(items) > 1 { base } else { [7] }
    }

    held = with_base([first, 5])
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function returns what it captured, a value that the function
    around it is the only owner of.
    """

  pub fn unique_returned(base :: unique [i64], first :: i64) -> {i64, i64} {
    fn with_base(items :: [i64]) -> [i64] {
      if List.length(items) > 1 { base } else { [7] }
    }

    held = with_base([first, 5])
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function changes what it captured, a value that the function
    around it is the only owner of.
    """

  pub fn unique_changed(base :: unique [i64], value :: i64) -> {i64, i64} {
    fn with_first(first :: i64) -> [i64] {
      List.set(base, 0, first)
    }

    changed = with_first(value)
    {List.get(base, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function hands what it captured to a function that takes it over,
    and is called twice.
    """

  pub fn unique_passed_on(base :: unique [i64], value :: i64) -> {i64, i64} {
    fn with_first(first :: i64) -> [i64] {
      KeptValuesTest.Local.set_first(base, first)
    }

    held = with_first(value)
    changed = with_first(9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    Takes a list over and replaces its first element.
    """

  pub fn set_first(items :: unique [i64], value :: i64) -> [i64] {
    List.set(items, 0, value)
  }

  @doc = """
    The local function captured two lists and returns the second one.
    """

  pub fn second_of_two(other :: [i64], base :: [i64], first :: i64) -> {i64, i64} {
    fn one_of(items :: [i64]) -> [i64] {
      if List.length(items) > 1 { base } else { other }
    }

    held = one_of([first, 5])
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function captured two lists and returns the first one.
    """

  pub fn first_of_two(base :: [i64], other :: [i64], first :: i64) -> {i64, i64} {
    fn one_of(items :: [i64]) -> [i64] {
      if List.length(items) > 1 { base } else { other }
    }

    held = one_of([first, 5])
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function captured a map and returns it.
    """

  pub fn map_returned(base :: %{i64 => i64}, first :: i64) -> {i64, i64} {
    fn with_base(other :: %{i64 => i64}) -> %{i64 => i64} {
      if Map.size(other) > 1 { base } else { %{1 => 7} }
    }

    held = with_base(%{1 => first, 2 => 5})
    changed = Map.put(base, 1, 9)
    {Map.get(held, 1, 0), Map.get(changed, 1, 0)}
  }

  @doc = """
    The local function captured a struct with a list and returns it.
    """

  pub fn struct_returned(base :: KeptValuesTest.Holder, first :: i64) -> {i64, i64} {
    fn with_base(items :: [i64]) -> KeptValuesTest.Holder {
      if List.length(items) > 1 { base } else { KeptValuesTest.Keep.in_struct(items) }
    }

    held = with_base([first, 5])
    changed = List.set(base.items, 0, 9)
    {List.get(held.items, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function returns what it captured in a tuple.
    """

  pub fn in_tuple(base :: [i64], first :: i64) -> {i64, i64} {
    fn pair(items :: [i64]) -> {[i64], i64} {
      {base, List.length(items)}
    }

    {held, _length} = pair([first, 5])
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function hands what it captured to a function that returns it.
    """

  pub fn handed_on(base :: [i64], first :: i64) -> {i64, i64} {
    fn with_base(items :: [i64]) -> [i64] {
      if List.length(items) > 1 { KeptValuesTest.Keep.itself(base) } else { [7] }
    }

    held = with_base([first, 5])
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function calls itself `times` times and then returns what it
    captured.
    """

  pub fn after_recursion(base :: [i64], first :: i64, times :: i64) -> {i64, i64} {
    fn walk(items :: [i64], left :: i64) -> [i64] {
      if left == 0 { base } else { walk(items, left - 1) }
    }

    held = walk([first, 5], times)
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }

  @doc = """
    Changes what the local function returned, and not what it captured.
    """

  pub fn result_changes(base :: [i64], first :: i64) -> {i64, i64} {
    fn with_base(items :: [i64]) -> [i64] {
      if List.length(items) > 1 { base } else { [7] }
    }

    changed = List.set(with_base([first, 5]), 0, 9)
    {List.get(base, 0), List.get(changed, 0)}
  }

  @doc = """
    The local function returns its argument, which comes after what it
    captured.
    """

  pub fn argument_returned(other :: [i64], base :: [i64]) -> {i64, i64} {
    fn kept(items :: [i64]) -> [i64] {
      if List.length(items) > List.length(other) { items } else { other }
    }

    held = kept(base)
    changed = List.set(base, 0, 9)
    {List.get(held, 0), List.get(changed, 0)}
  }
}

pub struct KeptValuesTest {
  use Zest.Case

  describe("a list that a function keeps") {
    test("returned") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.itself(values)
      assert_kept(held, List.set(values, 0, 9))
    }

    test("returned by a function that the function calls") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.handed_on(values)
      assert_kept(held, List.set(values, 0, 9))
    }

    test("returned after recursion") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.after_recursion(values, 3)
      assert_kept(held, List.set(values, 0, 9))
    }

    test("in a tuple") {
      values = [one(), 2, 3]
      {held, _length} = KeptValuesTest.Keep.in_tuple(values)
      assert_kept(held, List.set(values, 0, 9))
    }

    test("in a list") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.in_list(values)
      changed = List.set(values, 0, 9)
      assert_kept(List.get(held, 0), changed)
    }

    test("at the end of another list") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.pushed([numbers(4)], values)
      changed = List.set(values, 0, 9)
      assert_kept(List.get(held, 1), changed)
    }

    test("in a map") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.in_map(values)
      changed = List.set(values, 0, 9)
      assert_kept(Map.get(held, 1, []), changed)
    }

    test("in a struct") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.in_struct(values)
      changed = List.set(values, 0, 9)
      assert_kept(held.items, changed)
    }

    test("in a union") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.in_union(values)
      changed = List.set(values, 0, 9)
      assert(first_in_union(held) == 1)
      assert(List.get(changed, 0) == 9)
    }

    test("in a box") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.in_box(values)
      changed = List.set(values, 0, 9)
      assert(KeptValuesTest.Numbered.first_number(held) == 1)
      assert(List.get(changed, 0) == 9)
    }

    test("in a closure") {
      assert(KeptValuesTest.Keep.in_closure([one(), 2, 3]) == {1, 9})
    }

    test("in a closure of the caller") {
      values = [one(), 2, 3]
      result = KeptValuesTest.Keep.change_then_read(values, fn(index :: i64) -> i64 { List.get(values, index) })
      assert(result == {1, 9})
    }
  }

  describe("a value that a local function captured") {
    test("returned") {
      assert(KeptValuesTest.Local.returned([one(), 2, 3], one()) == {1, 9})
    }

    test("a unique one, returned") {
      assert(KeptValuesTest.Local.unique_returned([one(), 2, 3], one()) == {1, 9})
    }

    test("a unique one, changed") {
      assert(KeptValuesTest.Local.unique_changed([one(), 2, 3], 9) == {1, 9})
    }

    test("a unique one, handed on twice") {
      assert(KeptValuesTest.Local.unique_passed_on([one(), 2, 3], one()) == {1, 9})
    }

    test("the second of two") {
      assert(KeptValuesTest.Local.second_of_two([one() + 3, 5, 6], [one(), 2, 3], one()) == {1, 9})
    }

    test("the first of two") {
      assert(KeptValuesTest.Local.first_of_two([one(), 2, 3], [one() + 3, 5, 6], one()) == {1, 9})
    }

    test("a map") {
      assert(KeptValuesTest.Local.map_returned(%{1 => one(), 2 => 2}, one()) == {1, 9})
    }

    test("a struct with a list") {
      holder = KeptValuesTest.Keep.in_struct([one(), 2, 3])
      assert(KeptValuesTest.Local.struct_returned(holder, one()) == {1, 9})
    }

    test("in a tuple") {
      assert(KeptValuesTest.Local.in_tuple([one(), 2, 3], one()) == {1, 9})
    }

    test("handed on") {
      assert(KeptValuesTest.Local.handed_on([one(), 2, 3], one()) == {1, 9})
    }

    test("returned after recursion") {
      assert(KeptValuesTest.Local.after_recursion([one(), 2, 3], one(), 3) == {1, 9})
    }

    test("changed when it comes back") {
      assert(KeptValuesTest.Local.result_changes([one(), 2, 3], one()) == {1, 9})
    }

    test("and the argument that comes after it") {
      assert(KeptValuesTest.Local.argument_returned([one(), 2], [one(), 2, 3]) == {1, 9})
    }
  }

  describe("a list that the function itself keeps") {
    test("under another name") {
      values = [one(), 2, 3]
      held = values
      assert_kept(held, List.set(values, 0, 9))
    }

    test("in every kind of value") {
      values = [one(), 2, 3]
      tuple = {values, 1}
      list = [values]
      map = %{1 => values}
      holder = %KeptValuesTest.Holder{items: values, counts: %{1 => 1}}
      reader = fn(index :: i64) -> i64 { List.get(values, index) }
      changed = List.set(values, 0, 9)
      {in_tuple, _one} = tuple
      assert(List.get(in_tuple, 0) == 1)
      assert(List.get(List.get(list, 0), 0) == 1)
      assert(List.get(Map.get(map, 1, []), 0) == 1)
      assert(List.get(holder.items, 0) == 1)
      assert(reader(0) == 1)
      assert(List.get(changed, 0) == 9)
    }

    test("pushed onto a list") {
      values = [one(), 2, 3]
      rows = List.push([numbers(4)], values)
      changed = List.set(values, 0, 9)
      assert_kept(List.get(rows, 1), changed)
    }

    test("set into a list") {
      values = [one(), 2, 3]
      rows = List.set([numbers(4)], 0, values)
      changed = List.set(values, 0, 9)
      assert_kept(List.get(rows, 0), changed)
    }

    test("put into a map") {
      values = [one(), 2, 3]
      rows = Map.put(%{0 => numbers(4)}, 1, values)
      changed = List.set(values, 0, 9)
      assert_kept(Map.get(rows, 1, []), changed)
    }

    test("the default that a map returns") {
      values = [one(), 2, 3]
      held = Map.get(%{0 => numbers(4)}, 1, values)
      assert_kept(held, List.set(values, 0, 9))
    }

    test("being iterated over") {
      values = [one(), 2, 3]
      {_tag, _first, rest} = Enumerable.next(values)
      changed = List.set(values, 1, 9)
      assert(List.get(rest, 0) == 2)
      assert(changed == [1, 9, 3])
    }

    test("the value of one arm of a case") {
      values = [one(), 2, 3]
      held = case List.length(values) {
        3 -> values
        _ -> numbers(4)
      }
      assert_kept(held, List.set(values, 0, 9))
    }

    test("the value of one branch of an if") {
      values = [one(), 2, 3]
      held = if List.length(values) == 3 {
        KeptValuesTest.Keep.itself(values)
      } else {
        numbers(4)
      }
      assert_kept(held, List.set(values, 0, 9))
    }

    test("every version of it, in a loop") {
      versions = versions_of([one() - 1, 2, 3], 1, [])
      assert(List.length(versions) == 4)
      assert(List.get(List.get(versions, 0), 0) == 0)
      assert(List.get(List.get(versions, 1), 0) == 1)
      assert(List.get(List.get(versions, 2), 0) == 2)
      assert(List.get(List.get(versions, 3), 0) == 3)
    }

    test("in the message of a process") {
      values = [one(), 2, 3]
      self_pid = (Pid.of(Process.self().raw) :: Pid([i64]))
      _sent = Process.send(self_pid, values)
      changed = List.set(values, 0, 9)
      received = receive [i64] {
        items -> items
      after
        5_000 -> []
      }
      assert_kept(received, changed)
    }
  }

  describe("a list that a function may return") {
    test("the list or a new one") {
      values = [one(), 2, 3]
      same = KeptValuesTest.Keep.itself_or_new(values, false)
      changed = List.set(same, 0, 9)
      assert_kept(values, changed)
    }

    test("a changed list or another one") {
      first = numbers(7)
      second = [one(), 2, 3]
      other = KeptValuesTest.Keep.changed_or_other(first, second, true)
      changed = List.set(other, 0, 9)
      assert_kept(second, changed)
    }

    test("a changed list or another one, in a tuple") {
      first = numbers(7)
      second = [one(), 2, 3]
      {other, _which} = KeptValuesTest.Keep.changed_or_other_in_tuple(first, second, true)
      changed = List.set(other, 0, 9)
      assert_kept(second, changed)
    }

    test("the list, when nothing is appended") {
      values = [one(), 2, 3]
      joined = List.append(values, [])
      changed = List.set(joined, 0, 9)
      assert_kept(values, changed)
    }

    test("the default of a map") {
      values = [one(), 2, 3]
      same = Map.get(%{0 => numbers(4)}, 1, values)
      changed = List.set(same, 0, 9)
      assert_kept(values, changed)
    }
  }

  describe("a list that a call gets twice") {
    test("kept and changed") {
      values = [one(), 2, 3]
      assert(KeptValuesTest.Keep.change_one(values, values) == {1, 9})
    }

    test("kept, and changed on the way to the call") {
      values = [one(), 2, 3]
      assert(KeptValuesTest.Keep.change_one(values, List.set(values, 0, 4)) == {1, 9})
    }

    test("kept beside a list that is the same one in another case") {
      values = [one(), 2, 3]
      others = [one() + 3, 5, 6]
      either = if List.length(values) == 2 { values } else { others }
      assert(KeptValuesTest.Keep.first_of_three(values, either, List.set(values, 0, 9)) == {1, 4, 9})
    }

    test("appended to itself") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.itself(values)
      doubled = List.append(values, values)
      assert(doubled == [1, 2, 3, 1, 2, 3])
      assert(held == [1, 2, 3])
    }
  }

  describe("functions that change a list") {
    test("List.set") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.itself(values)
      changed = List.set(values, 1, 9)
      assert(changed == [1, 9, 3])
      assert(held == [1, 2, 3])
    }

    test("List.push") {
      values = List.push([one(), 2, 3], 4)
      held = KeptValuesTest.Keep.itself(values)
      changed = List.push(values, 9)
      assert(changed == [1, 2, 3, 4, 9])
      assert(held == [1, 2, 3, 4])
    }

    test("List.pop") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.itself(values)
      {changed, last} = List.pop(values)
      assert(changed == [1, 2])
      assert(last == 3)
      assert(held == [1, 2, 3])
    }

    test("List.append") {
      values = List.push([one(), 2, 3], 4)
      held = KeptValuesTest.Keep.itself(values)
      changed = List.append(values, [9, 9])
      assert(changed == [1, 2, 3, 4, 9, 9])
      assert(held == [1, 2, 3, 4])
    }

    test("List.prepend") {
      values = List.push([one(), 2, 3], 4)
      held = KeptValuesTest.Keep.itself(values)
      changed = List.prepend(values, 9)
      assert(changed == [9, 1, 2, 3, 4])
      assert(held == [1, 2, 3, 4])
    }

    test("the rest of a list") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.itself(values)
      assert(without_first(values) == [2, 3])
      assert(held == [1, 2, 3])
    }

    test("the rest of a list in a case") {
      values = [one(), 2, 3]
      held = KeptValuesTest.Keep.itself(values)
      assert(changed_rest(values) == [9, 3])
      assert(held == [1, 2, 3])
    }
  }

  describe("a method that changes its list") {
    test("with a list that is used again") {
      values = [one(), 2, 3]
      changed = KeptValuesTest.Writer.write(%KeptValuesTest.Pen{number: 9}, values)
      assert(changed == [9, 2, 3])
      assert(values == [1, 2, 3])
    }

    test("in a loop") {
      assert(written(%KeptValuesTest.Brush{number: 5}, [one(), 2], 3) == [1, 2, 5, 5, 5])
    }
  }

  describe("a map that something keeps") {
    test("returned") {
      values = %{1 => one(), 2 => 2}
      held = KeptValuesTest.Keep.map_itself(values)
      assert_map_kept(held, Map.put(values, 1, 9))
    }

    test("in a tuple") {
      values = %{1 => one(), 2 => 2}
      {held, _size} = KeptValuesTest.Keep.map_in_tuple(values)
      assert_map_kept(held, Map.put(values, 1, 9))
    }

    test("in a list") {
      values = %{1 => one(), 2 => 2}
      held = KeptValuesTest.Keep.map_in_list(values)
      changed = Map.put(values, 1, 9)
      assert_map_kept(List.get(held, 0), changed)
    }

    test("in a struct") {
      values = %{1 => one(), 2 => 2}
      held = KeptValuesTest.Keep.map_in_struct(values)
      changed = Map.put(values, 1, 9)
      assert_map_kept(held.counts, changed)
    }

    test("in a union") {
      values = %{1 => one(), 2 => 2}
      held = KeptValuesTest.Keep.map_in_union(values)
      changed = Map.put(values, 1, 9)
      assert(first_in_union(held) == 1)
      assert(Map.get(changed, 1, 0) == 9)
    }

    test("in a closure") {
      assert(KeptValuesTest.Keep.map_in_closure(%{1 => one(), 2 => 2}) == {1, 9})
    }

    test("in a closure of the caller") {
      values = %{1 => one(), 2 => 2}
      result = KeptValuesTest.Keep.map_change_then_read(values, fn(key :: i64) -> i64 { Map.get(values, key, 0) })
      assert(result == {1, 9})
    }

    test("the value of one arm of a case") {
      values = %{1 => one(), 2 => 2}
      held = case Map.size(values) {
        2 -> values
        _ -> counts(4)
      }
      assert_map_kept(held, Map.put(values, 1, 9))
    }

    test("beside a map that is the same one in another case") {
      values = %{1 => one(), 2 => 2}
      others = %{1 => one() + 3, 2 => 2}
      either = if Map.size(values) == 3 { values } else { others }
      assert(KeptValuesTest.Keep.first_counts(values, either, Map.put(values, 1, 9)) == {1, 4, 9})
    }

    test("being iterated over") {
      values = %{1 => one(), 2 => 2}
      {_tag, _first, rest} = Enumerable.next(values)
      changed = Map.put(Map.put(values, 1, 9), 2, 9)
      assert(Map.get(rest, 2, 0) == 2)
      assert(Map.get(changed, 1, 0) + Map.get(changed, 2, 0) == 18)
    }
  }

  describe("functions that change a map") {
    test("Map.put of a new key") {
      values = %{1 => one(), 2 => 2}
      held = KeptValuesTest.Keep.map_itself(values)
      changed = Map.put(values, 3, 9)
      assert(Map.size(changed) == 3)
      assert(Map.size(held) == 2)
    }

    test("Map.delete") {
      values = %{1 => one(), 2 => 2}
      held = KeptValuesTest.Keep.map_itself(values)
      changed = Map.delete(values, 1)
      assert(Map.size(changed) == 1)
      assert(Map.get(held, 1, 0) == 1)
    }

    test("Map.merge") {
      values = %{1 => one(), 2 => 2}
      others = counts(5)
      held = KeptValuesTest.Keep.map_itself(values)
      held_others = KeptValuesTest.Keep.map_itself(others)
      changed = Map.merge(values, others)
      assert(Map.get(changed, 1, 0) == 5)
      assert(Map.get(held, 1, 0) == 1)
      assert(Map.get(held_others, 1, 0) == 5)
    }

    test("a change after Map.merge with an empty map") {
      values = %{1 => one(), 2 => 2}
      assert_map_kept(values, Map.put(Map.merge(values, no_counts()), 1, 9))
    }

    test("a change after Map.merge into an empty map") {
      values = %{1 => one(), 2 => 2}
      assert_map_kept(values, Map.put(Map.merge(no_counts(), values), 1, 9))
    }
  }

  # The lists and maps of the tests are literals, which the compiler knows to be
  # new. This makes them depend on something at run time.
  fn one() -> i64 {
    String.length(System.arg_at(-1)) + 1
  }

  fn numbers(first :: i64) -> [i64] {
    [first, 2, 3]
  }

  fn counts(first :: i64) -> %{i64 => i64} {
    %{1 => first, 2 => 2}
  }

  fn no_counts() -> %{i64 => i64} {
    {_tag, _entry, nothing} = Enumerable.next(%{7 => 7})
    nothing
  }

  fn assert_kept(held :: [i64], changed :: [i64]) -> Nil {
    assert(held == [1, 2, 3])
    assert(changed == [9, 2, 3])
    nil
  }

  fn assert_map_kept(held :: %{i64 => i64}, changed :: %{i64 => i64}) -> Nil {
    assert(Map.get(held, 1, 0) == 1)
    assert(Map.get(changed, 1, 0) == 9)
    assert(Map.size(held) == 2)
    nil
  }

  fn first_in_union(either :: KeptValuesTest.Either) -> i64 {
    case either {
      KeptValuesTest.Either.Items(items) -> List.get(items, 0)
      KeptValuesTest.Either.Counts(entries) -> Map.get(entries, 1, 0)
      KeptValuesTest.Either.Nothing -> 0
    }
  }

  fn without_first([_first | rest] :: [i64]) -> [i64] {
    rest
  }

  fn without_first([] :: [i64]) -> [i64] {
    []
  }

  fn changed_rest(values :: [i64]) -> [i64] {
    case values {
      [_first | others] -> List.set(others, 0, 9)
      [] -> []
    }
  }

  fn written(brush :: KeptValuesTest.Brush, values :: [i64], times :: i64) -> [i64] {
    if times == 0 {
      values
    } else {
      written(brush, KeptValuesTest.Writer.write(brush, values), times - 1)
    }
  }

  fn versions_of(current :: [i64], next_first :: i64, versions :: [[i64]]) -> [[i64]] {
    if next_first == 5 {
      versions
    } else {
      versions_of(List.set(current, 0, next_first), next_first + 1, List.push(versions, current))
    }
  }
}
