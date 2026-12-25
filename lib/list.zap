@native_type = "list"

@doc = """
  A flat-buffer sequence of elements.

  `List(t)` is backed by the runtime's single-allocation contiguous
  buffer. Lists support O(1) indexed reads, copy-on-write mutation, and
  ARC-managed lifetime for elements that own runtime resources.
  """

pub struct List {
  @doc = """
    Allocate a list of `size` elements, each initialized to `init`.
    """

  pub fn new_filled(size :: i64, init :: t) -> List(t) {
    :zig.List.new_filled(size, init)
  }

  @doc = """
    Allocate an empty list with at least `initial_capacity` reserved slots.
    """

  pub fn new_empty(initial_capacity :: i64) -> List(t) {
    :zig.List.new_empty(initial_capacity)
  }

  @doc = """
    Returns `true` when the list has no elements.
    """

  pub fn empty?(list :: List(t)) -> Bool {
    :zig.List.isEmpty(list)
  }

  @doc = """
    Returns the number of elements in the list.
    """

  pub fn length(list :: List(t)) -> i64 {
    :zig.List.length(list)
  }

  @doc = """
    Returns the list's reserved capacity.
    """

  pub fn capacity(list :: List(t)) -> i64 {
    :zig.List.capacity(list)
  }

  @doc = """
    Returns the element at `index`.

    `index` is interpreted as a signed 64-bit integer. Any index outside
    `0..length-1` — negative, at or past the end, or at or beyond 2^32 —
    aborts with `** (index_error) List.get: index out of bounds`,
    identically in every optimize mode (Debug, ReleaseSafe, ReleaseFast,
    ReleaseSmall).

    The empty list is no exception: it has no index in `0..length-1`, so
    EVERY index on `[]` — `0` included — raises that same index_error.
    There is no separate empty-list failure.
    """

  pub fn get(list :: List(t), index :: i64) -> t {
    :zig.List.get(list, index)
  }

  @doc = """
    Returns the element at `index`.

    `index` is interpreted as a signed 64-bit integer. Any index outside
    `0..length-1` aborts with `** (index_error) List.get: index out of
    bounds`, identically in every optimize mode.
    """

  pub fn at(list :: List(t), index :: i64) -> t {
    List.get(list, index)
  }

  @doc = """
    Returns a list with `value` stored at `index`.

    `index` is interpreted as a signed 64-bit integer. Any index outside
    `0..length-1` aborts with `** (index_error) List.set: index out of
    bounds`, identically in every optimize mode, and the abort commits no
    side effects: no element is released, retained, cloned, allocated, or
    written, and the receiver is left unchanged.

    The empty list is no exception: it has no index in `0..length-1`, so
    EVERY index on `[]` — `0` included — raises that same index_error.
    There is no separate empty-list failure.
    """

  pub fn set(list :: List(t), index :: i64, value :: t) -> List(t) {
    :zig.List.set(list, index, value)
  }

  @doc = """
    Returns a list with `value` added to the end.
    """

  pub fn push(list :: List(t), value :: t) -> List(t) {
    :zig.List.push(list, value)
  }

  @doc = """
    Removes the last element and returns `{list, value}`.

    An empty list has no last element, so popping `[]` aborts with
    `** (index_error) List.pop: empty list`, identically in every
    optimize mode — the same canonical shape `get` and `set` raise for an
    out-of-range index, not a separate failure mode.
    """

  pub fn pop(list :: List(t)) -> {List(t), t} {
    value = List.last(list)
    rest = (:zig.List.pop(list) :: List(t))
    {rest, value}
  }

  @doc = """
    Concatenates two lists.
    """

  pub fn append(first :: List(t), second :: List(t)) -> List(t) {
    :zig.List.append(first, second)
  }

  @doc = """
    Concatenates two lists.
    """

  pub fn concat(first :: List(t), second :: List(t)) -> List(t) {
    List.append(first, second)
  }

  @doc = """
    Returns the first element, or the element type's default for an empty list.
    """

  pub fn head(list :: List(t)) -> t {
    :zig.List.getHead(list)
  }

  @doc = """
    Returns all elements after the first as a new list.

    Equivalent to a slice starting at index 1: an empty or singleton
    list yields the empty list.
    """

  pub fn tail(list :: List(t)) -> List(t) {
    :zig.List.getTail(list)
  }

  @doc = """
    Returns `value` followed by the contents of `list`.
    """

  pub fn prepend(list :: List(t), value :: t) -> List(t) {
    :zig.List.cons(value, list)
  }

  @doc = """
    Returns the last element, or the element type's default for an empty list.
    """

  pub fn last(list :: List(t)) -> t {
    :zig.List.last(list)
  }

  @doc = """
    Returns `true` when `value` is present in the list.
    """

  pub fn contains?(list :: List(t), value :: t) -> Bool {
    :zig.List.contains(list, value)
  }

  @doc = """
    Returns a new list with elements in reverse order.
    """

  pub fn reverse(list :: List(t)) -> List(t) {
    :zig.List.reverse(list)
  }

  @doc = """
    Returns the first `count` elements.

    `count` is interpreted as a signed 64-bit integer and saturates at
    the list boundaries: any `count <= 0` yields the empty list, and any
    `count >= length` — however large, including 2^32 and
    `9223372036854775807` — yields the whole list. No count ever wraps
    modulo 2^32, and the behavior is identical in every optimize mode.
    """

  pub fn take(list :: List(t), count :: i64) -> List(t) {
    :zig.List.take(list, count)
  }

  @doc = """
    Returns the list after dropping the first `count` elements.

    `count` is interpreted as a signed 64-bit integer and saturates at
    the list boundaries: any `count <= 0` yields the whole list, and any
    `count >= length` — however large, including 2^32 and
    `9223372036854775807` — yields the empty list. No count ever wraps
    modulo 2^32, and the behavior is identical in every optimize mode.
    """

  pub fn drop(list :: List(t), count :: i64) -> List(t) {
    :zig.List.drop(list, count)
  }

  @doc = """
    Returns a list with duplicate values removed.
    """

  pub fn uniq(list :: List(t)) -> List(t) {
    :zig.List.uniq(list)
  }

  @doc = """
    Transforms each element with `callback`.
    """

  pub fn map(list :: List(t), callback :: fn(t) -> mapped) -> List(mapped) {
    map_walk(list, callback, 0, List.length(list), List.new_empty(List.length(list)))
  }

  @doc = """
    Keeps elements for which `predicate` returns true.
    """

  pub fn filter(list :: List(t), predicate :: fn(t) -> Bool) -> List(t) {
    filter_walk(list, predicate, 0, List.length(list), List.new_empty(List.length(list)))
  }

  @doc = """
    Folds the list from left to right.
    """

  pub fn reduce(list :: List(t), initial :: accumulator, callback :: fn(accumulator, t) -> accumulator) -> accumulator {
    reduce_walk(list, callback, 0, List.length(list), initial)
  }

  @doc = """
    Returns the first element. Raises when the list is empty.
    """

  pub fn head!(list :: List(t)) -> t {
    if List.empty?(list) {
      raise("List.head! called on empty list")
    } else {
      List.head(list)
    }
  }

  @doc = """
    Returns the last element. Raises when the list is empty.
    """

  pub fn last!(list :: List(t)) -> t {
    if List.empty?(list) {
      raise("List.last! called on empty list")
    } else {
      List.last(list)
    }
  }

  @doc = """
    Returns the element at `index`. Raises when `index` is out of bounds.

    `index` is interpreted as a signed 64-bit integer and validated in
    that domain before any read: any index outside `0..length-1` —
    negative, at or past the end, or at or beyond 2^32 — raises
    `"List.at! index out of bounds"`, identically in every optimize
    mode.
    """

  pub fn at!(list :: List(t), index :: i64) -> t {
    if index >= 0 and index < List.length(list) {
      List.at(list, index)
    } else {
      raise("List.at! index out of bounds")
    }
  }

  fn map_walk(list :: List(t), callback :: fn(t) -> mapped, index :: i64, total :: i64, accumulator :: List(mapped)) -> List(mapped) {
    if index < total {
      map_walk(list, callback, index + 1, total, List.push(accumulator, callback(List.get(list, index))))
    } else {
      accumulator
    }
  }

  fn filter_walk(list :: List(t), predicate :: fn(t) -> Bool, index :: i64, total :: i64, accumulator :: List(t)) -> List(t) {
    if index < total {
      value = List.get(list, index)
      next_accumulator = if predicate(value) {
        List.push(accumulator, value)
      } else {
        accumulator
      }
      filter_walk(list, predicate, index + 1, total, next_accumulator)
    } else {
      accumulator
    }
  }

  fn reduce_walk(list :: List(t), callback :: fn(accumulator, t) -> accumulator, index :: i64, total :: i64, current :: accumulator) -> accumulator {
    if index < total {
      reduce_walk(list, callback, index + 1, total, callback(current, List.get(list, index)))
    } else {
      current
    }
  }
}
