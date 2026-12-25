## A function that calls itself in its last step hands new values to its next
## round. It owns them, and what its caller gave it stays the caller's.

@doc = """
  A struct with a list.
  """

pub struct LoopSlotsTest.Basket {
  items :: [i64]
  owner :: String
}

@doc = """
  A list of numbers, one struct for each.
  """

pub struct LoopSlotsTest.Link {
  value :: i64
  next :: LoopSlotsTest.Link | nil
}

@doc = """
  A union that can hold a list.
  """

pub union LoopSlotsTest.Cargo {
  Nothing,
  Load :: [i64]
}

@doc = """
  Something that can be counted.
  """

pub protocol LoopSlotsTest.Counted {
  @doc = """
    How much it is.
    """

  fn amount(counted) -> i64
}

@doc = """
  A basket is worth its items.
  """

pub impl LoopSlotsTest.Counted for LoopSlotsTest.Basket {
  pub fn amount(basket :: LoopSlotsTest.Basket) -> i64 {
    List.length(basket.items)
  }
}

pub struct LoopSlotsTest {
  use Zest.Case

  describe("a loop leaves alone what it starts with, if that is") {
    test("a list") {
      assert(list_again(1) == 42101)
    }

    test("a map") {
      assert(map_again(1) == 13)
    }

    test("a struct") {
      assert(basket_again(1) == 4100)
    }

    test("a tuple") {
      assert(pair_again(1) == 411)
    }

    test("a value that may be nil") {
      assert(maybe_again(1) == 41)
      assert(maybe_from_nil(1) == 3)
    }

    test("a union") {
      assert(cargo_again(1) == 41)
    }

    test("a protocol value") {
      assert(counted_again(1) == 41)
    }

    test("a list of lists") {
      assert(rows_again(1) == 4211)
    }
  }

  describe("a loop can hand on") {
    test("its slots in another order") {
      assert(traded(1) == 3312)
      assert(traded(5) == 3312)
    }

    test("one slot in two places") {
      assert(doubled(1) == 2212)
    }

    test("a slot in one arm and a new list in another") {
      assert(one_arm(1) == 212)
    }

    test("a slot under another name") {
      assert(renamed(1) == 11)
    }

    test("a part of a slot") {
      assert(linked(3) == 63)
      assert(last_link(3) == 13)
    }

    test("a slot that it never reads") {
      assert(unread(1) == 51)
    }
  }

  describe("a loop that is called as a value") {
    test("leaves alone what it starts with") {
      assert(mapped(1) == 442)
    }

    test("is still a loop when it is called by its name") {
      assert(List.length(filled(basket(1)).items) == 4)
    }
  }

  fn basket(first :: i64) -> LoopSlotsTest.Basket {
    %LoopSlotsTest.Basket{items: [first], owner: "nobody " <> Integer.to_string(first)}
  }

  # New lists of the same size show whether one was freed that is still there.
  fn others() -> i64 {
    first = [9]
    second = [8]
    List.get(first, 0) - List.get(second, 0) - List.length(first)
  }

  fn grow(items :: [i64], times :: i64) -> [i64] {
    if times == 0 { items } else { grow(List.push(items, times), times - 1) }
  }

  fn list_again(seed :: i64) -> i64 {
    first = [seed]
    longer = grow(first, 3)
    more = grow(first, 1)
    List.length(longer) * 10000 + List.length(more) * 1000 + List.length(first) * 100 + others() * 10 + List.get(first, 0)
  }

  fn store(counts :: %{i64 => i64}, times :: i64) -> %{i64 => i64} {
    if times == 0 { counts } else { store(Map.put(counts, times, 1), times - 1) }
  }

  fn map_again(seed :: i64) -> i64 {
    first = %{seed + 8 => seed}
    second = store(first, 2)
    Map.size(first) * 10 + Map.size(second)
  }

  fn filled(basket :: LoopSlotsTest.Basket) -> LoopSlotsTest.Basket {
    if List.length(basket.items) >= 4 {
      basket
    } else {
      filled(%LoopSlotsTest.Basket{items: List.push(basket.items, 1), owner: basket.owner})
    }
  }

  fn basket_again(seed :: i64) -> i64 {
    first = basket(seed)
    full = filled(first)
    List.length(full.items) * 1000 + List.length(first.items) * 100 + String.length(first.owner) - String.length(full.owner)
  }

  fn count_pair(pair :: {[i64], i64}, times :: i64) -> {[i64], i64} {
    case times {
      0 -> pair
      _ -> {
        {items, count} = pair
        count_pair({List.push(items, times), count}, times - 1)
      }
    }
  }

  fn pair_again(seed :: i64) -> i64 {
    first = {[seed], 1}
    {items, count} = count_pair(first, 3)
    List.length(items) * 100 + List.length(first.0) * 10 + count
  }

  fn fill_maybe(items :: [i64] | nil, times :: i64) -> [i64] | nil {
    case times {
      0 -> items
      _ -> {
        longer = case items {
          nil -> [times]
          there -> List.push(there, times)
        }
        fill_maybe(longer, times - 1)
      }
    }
  }

  fn size(items :: [i64] | nil) -> i64 {
    case items {
      nil -> 0
      there -> List.length(there)
    }
  }

  fn maybe(seed :: i64) -> [i64] | nil {
    if seed == 0 { nil } else { [seed] }
  }

  fn maybe_again(seed :: i64) -> i64 {
    first = maybe(seed)
    size(fill_maybe(first, 3)) * 10 + size(first)
  }

  fn maybe_from_nil(seed :: i64) -> i64 {
    first = maybe(seed - 1)
    size(fill_maybe(first, 3)) + size(first)
  }

  fn load(cargo :: LoopSlotsTest.Cargo, times :: i64) -> LoopSlotsTest.Cargo {
    case times {
      0 -> cargo
      _ -> {
        items = case cargo {
          LoopSlotsTest.Cargo.Load(there) -> there
          LoopSlotsTest.Cargo.Nothing -> [0]
        }
        load(LoopSlotsTest.Cargo.Load(List.push(items, times)), times - 1)
      }
    }
  }

  fn weight(cargo :: LoopSlotsTest.Cargo) -> i64 {
    case cargo {
      LoopSlotsTest.Cargo.Load(items) -> List.length(items)
      LoopSlotsTest.Cargo.Nothing -> 0
    }
  }

  fn cargo_again(seed :: i64) -> i64 {
    first = LoopSlotsTest.Cargo.Load([seed])
    weight(load(first, 3)) * 10 + weight(first)
  }

  fn counted(count :: i64) -> LoopSlotsTest.Counted {
    %LoopSlotsTest.Basket{items: List.new_filled(count, 7), owner: "box"}
  }

  fn raise_count(value :: LoopSlotsTest.Counted, times :: i64) -> i64 {
    if times == 0 {
      LoopSlotsTest.Counted.amount(value)
    } else {
      raise_count(counted(LoopSlotsTest.Counted.amount(value) + 1), times - 1)
    }
  }

  fn counted_again(seed :: i64) -> i64 {
    first = counted(seed)
    raise_count(first, 3) * 10 + LoopSlotsTest.Counted.amount(first)
  }

  fn add_rows(rows :: [[i64]], times :: i64) -> [[i64]] {
    if times == 0 { rows } else { add_rows(List.push(rows, [times, times]), times - 1) }
  }

  fn rows_again(seed :: i64) -> i64 {
    first = [[seed]]
    more = add_rows(first, 3)
    List.length(more) * 1000 + List.length(List.get(more, 3)) * 100 + List.length(first) * 10 + List.length(List.get(first, 0))
  }

  fn turn(left :: [i64], right :: [i64], times :: i64) -> i64 {
    if times == 0 {
      List.length(left) * 10 + List.length(right)
    } else {
      turn(right, List.push(left, times), times - 1)
    }
  }

  fn traded(seed :: i64) -> i64 {
    first = [seed]
    second = [seed, 2]
    turn(first, second, 3) * 100 + List.length(first) * 10 + List.length(second)
  }

  fn both(left :: [i64], right :: [i64], times :: i64) -> i64 {
    if times == 0 { List.length(left) * 10 + List.length(right) } else { both(right, right, times - 1) }
  }

  fn doubled(seed :: i64) -> i64 {
    first = [seed]
    second = [seed, 2]
    both(first, second, 2) * 100 + List.length(first) * 10 + List.length(second)
  }

  fn walk(items :: [i64], other :: [i64], times :: i64) -> i64 {
    case times {
      0 -> List.length(items)
      1 -> walk(other, other, 0)
      2 -> walk(items, other, 1)
      _ -> walk(List.push(items, times), other, times - 1)
    }
  }

  fn one_arm(seed :: i64) -> i64 {
    first = [seed]
    second = [seed, 2]
    walk(first, second, 4) * 100 + List.length(first) * 10 + List.length(second)
  }

  fn hold(items :: [i64], times :: i64) -> i64 {
    kept = items
    if times == 0 { List.length(items) } else { hold(kept, times - 1) }
  }

  fn renamed(seed :: i64) -> i64 {
    items = [seed]
    hold(items, 3) * 10 + List.length(items)
  }

  fn chain(count :: i64) -> LoopSlotsTest.Link | nil {
    if count == 0 { nil } else { %LoopSlotsTest.Link{value: count, next: chain(count - 1)} }
  }

  fn sum(link :: LoopSlotsTest.Link | nil, seen :: i64) -> i64 {
    case link {
      nil -> seen
      there -> sum(there.next, seen + there.value)
    }
  }

  fn count_links(link :: LoopSlotsTest.Link | nil, seen :: i64) -> i64 {
    case link {
      nil -> seen
      there -> count_links(there.next, seen + 1)
    }
  }

  fn linked(count :: i64) -> i64 {
    first = chain(count)
    sum(first, 0) * 10 + count_links(first, 0)
  }

  fn last(link :: LoopSlotsTest.Link) -> i64 {
    case link.next {
      nil -> link.value
      there -> last(there)
    }
  }

  fn last_link(count :: i64) -> i64 {
    first = %LoopSlotsTest.Link{value: count, next: chain(count - 1)}
    last(first) * 10 + first.value
  }

  fn ignore(_items :: [i64], times :: i64) -> i64 {
    if times == 0 { 5 } else { ignore([times], times - 1) }
  }

  fn unread(seed :: i64) -> i64 {
    items = [seed]
    ignore(items, 3) * 10 + List.length(items)
  }

  fn mapped(seed :: i64) -> i64 {
    baskets = [basket(seed), basket(seed + 1)]
    full = List.map(baskets, &filled/1)
    sizes = List.length(List.get(full, 0).items) * 100 + List.length(List.get(full, 1).items) * 10
    sizes + List.length(List.get(baskets, 0).items) + List.length(List.get(baskets, 1).items) + others()
  }
}
