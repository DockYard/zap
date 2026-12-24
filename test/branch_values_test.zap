## The last use of a value may stand in one arm of a branch. Whichever way the
## program takes, the value is as it was for every other name it has, before the
## branch, in it and behind it.

@doc = """
  A struct that holds a list and a string.
  """

pub struct BranchValuesTest.Basket {
  items :: [i64]
  owner :: String
}

@doc = """
  A union that can hold a list.
  """

pub union BranchValuesTest.Cargo {
  Nothing,
  Load :: [i64]
}

pub struct BranchValuesTest {
  use Zest.Case

  describe("a list that another one was made from, last used in an arm of") {
    test("an if") {
      assert(pushed_then_if(1) == 33)
      assert(pushed_then_if(9) == 31)
    }

    test("an if inside an if") {
      assert(pushed_then_nested_if(1) == 33)
      assert(pushed_then_nested_if(2) == 31)
      assert(pushed_then_nested_if(9) == 32)
    }

    test("a cond") {
      assert(pushed_then_cond(1) == 33)
      assert(pushed_then_cond(2) == 35)
      assert(pushed_then_cond(9) == 31)
    }

    test("a case") {
      assert(pushed_then_case(1) == 33)
      assert(pushed_then_case(2) == 34)
      assert(pushed_then_case(9) == 31)
    }

    test("a case over a union") {
      assert(pushed_then_union(BranchValuesTest.Cargo.Load([7, 8])) == 34)
      assert(pushed_then_union(BranchValuesTest.Cargo.Nothing) == 33)
    }

    test("a rescue") {
      assert(pushed_then_rescue(1) == 32)
      assert(pushed_then_rescue(9) == 33)
    }

    test("both arms of an if") {
      assert(pushed_then_both(1) == 33)
      assert(pushed_then_both(9) == 34)
    }
  }

  describe("a value that an arm uses and the code behind the branch as well") {
    test("list, if") {
      assert(if_then_used(1) == 32)
      assert(if_then_used(9) == 12)
    }

    test("list, case with a guard") {
      assert(guard_then_used(1) == 32)
      assert(guard_then_used(9) == 12)
    }

    test("list, a guard that makes a list of its own") {
      assert(guard_builds_list(1) == 32)
      assert(guard_builds_list(9) == 12)
    }

    test("list, case over a tuple") {
      assert(tuple_case_then_used(1) == 32)
      assert(tuple_case_then_used(9) == 12)
    }

    test("list, case over the list itself") {
      assert(list_case_then_used([1, 2]) == 32)
      assert(list_case_then_used([]) == 10)
    }

    test("list, two branches one after the other") {
      assert(if_then_if(1) == 332)
      assert(if_then_if(9) == 112)
    }

    test("map") {
      assert(map_if_then_used(1) == 21)
      assert(map_if_then_used(9) == 11)
    }

    test("string") {
      assert(text_if_then_used(1) == 98)
      assert(text_if_then_used(9) == 48)
    }

    test("struct with a list and a string") {
      assert(basket_if_then_used(1) == 3228)
      assert(basket_if_then_used(9) == 2228)
    }
  }

  describe("a value that an arm makes") {
    test("is the result under another name") {
      assert(result_was_used_before(1) == 2)
      assert(result_was_used_before(9) == 3)
    }

    test("is in the result and used for it as well") {
      assert(result_holds_both(1) == 23)
      assert(result_holds_both(9) == 11)
    }

    test("stays in the arm") {
      assert(made_in_arm(1) == 4)
      assert(made_in_arm(9) == 0)
    }

    test("stays in the arm that raises") {
      assert(made_in_arm_that_raises(1) == 3)
      assert(made_in_arm_that_raises(9) == 5)
    }
  }

  describe("what a try gives is given back once") {
    test("a list, whether the body raises or not") {
      assert(rescued_list(1) == 2183)
      assert(rescued_list(-1) == 1183)
    }

    test("a map") {
      assert(rescued_map(1) == 1183)
      assert(rescued_map(-1) == 2183)
    }

    test("a list of strings") {
      assert(rescued_texts(1) == "t1 t2")
      assert(rescued_texts(-1) == "none")
    }

    test("a struct with a list") {
      assert(rescued_basket(1) == 2183)
      assert(rescued_basket(-1) == 1183)
    }

    test("a variable of the body") {
      assert(rescued_variable(1) == 3183)
      assert(rescued_variable(-1) == 1183)
    }

    test("that is the result of the function") {
      assert(List.length(rescued_result(1)) == 2)
      assert(List.length(rescued_result(-1)) == 1)
    }

    test("many times") {
      assert(rescued_rounds(50, 0) == 50 * 1000 + 25 * 1000 + 50 * 183)
    }
  }

  describe("a branch inside") {
    test("a function that calls itself") {
      assert(collected(10) == 330)
      assert(pushed_or_appended(9) == 11)
    }

    test("a closure") {
      assert(in_closure([1, 9]) == 64)
    }
  }

  fn pushed_then_if(seed :: i64) -> i64 {
    first = [seed, 2]
    one = List.push(first, 2)
    other = if seed < 5 { List.push(first, 3) } else { [8] }
    List.length(one) * 10 + List.length(other)
  }

  fn pushed_then_nested_if(seed :: i64) -> i64 {
    first = [seed, 2]
    one = List.push(first, 2)
    other = if seed < 5 {
      if seed == 1 { List.push(first, 3) } else { [8] }
    } else {
      [8, 9]
    }
    List.length(one) * 10 + List.length(other)
  }

  fn pushed_then_cond(seed :: i64) -> i64 {
    first = [seed, 2]
    one = List.push(first, 2)
    other = cond {
      seed == 1 -> List.push(first, 3)
      seed == 2 -> List.append(first, [3, 4, 5])
      true -> [8]
    }
    List.length(one) * 10 + List.length(other)
  }

  fn pushed_then_case(seed :: i64) -> i64 {
    first = [seed, 2]
    one = List.push(first, 2)
    other = case seed {
      1 -> List.push(first, 3)
      2 -> List.append(first, [3, 4])
      _ -> [8]
    }
    List.length(one) * 10 + List.length(other)
  }

  fn pushed_then_union(cargo :: BranchValuesTest.Cargo) -> i64 {
    first = [1, 2]
    one = List.push(first, 2)
    other = case cargo {
      BranchValuesTest.Cargo.Nothing -> List.push(first, 3)
      BranchValuesTest.Cargo.Load(items) -> List.append(first, items)
    }
    List.length(one) * 10 + List.length(other)
  }

  fn pushed_then_rescue(seed :: i64) -> i64 {
    first = [seed, 2]
    one = List.push(first, 2)
    other = try {
      List.push([positive(5 - seed)], 1)
    } rescue {
      _ -> List.push(first, 3)
    }
    List.length(one) * 10 + List.length(other)
  }

  fn positive(number :: i64) -> i64 {
    if number > 0 { number } else { raise "not positive" }
  }

  fn pushed_then_both(seed :: i64) -> i64 {
    first = [seed, 2]
    one = List.push(first, 2)
    other = if seed < 5 { List.push(first, 3) } else { List.append(first, [4, 5]) }
    List.length(one) * 10 + List.length(other)
  }

  fn if_then_used(seed :: i64) -> i64 {
    first = [seed, 2]
    one = if seed < 5 { List.push(first, 2) } else { [9] }
    List.length(one) * 10 + List.length(first)
  }

  fn guard_then_used(seed :: i64) -> i64 {
    first = [seed, 2]
    one = case seed {
      number if number < 5 -> List.push(first, number)
      _ -> [9]
    }
    List.length(one) * 10 + List.length(first)
  }

  fn guard_builds_list(seed :: i64) -> i64 {
    first = [seed, 2]
    one = case seed {
      number if List.get(List.push(first, number), 2) < 5 -> List.push(first, number)
      _ -> [9]
    }
    List.length(one) * 10 + List.length(first)
  }

  fn tuple_case_then_used(seed :: i64) -> i64 {
    first = [seed, 2]
    one = case {seed, 5} {
      {1, other} -> List.push(first, other)
      {_, _} -> [9]
    }
    List.length(one) * 10 + List.length(first)
  }

  fn list_case_then_used(first :: [i64]) -> i64 {
    one = case first {
      [] -> [9]
      [head | _] -> List.push(first, head)
    }
    List.length(one) * 10 + List.length(first)
  }

  fn if_then_if(seed :: i64) -> i64 {
    first = [seed, 2]
    second = [5]
    one = if seed < 5 { List.push(first, 2) } else { second }
    other = if seed < 5 { List.push(first, 3) } else { second }
    List.length(one) * 100 + List.length(other) * 10 + List.length(first)
  }

  fn map_if_then_used(seed :: i64) -> i64 {
    first = %{1 => seed}
    one = if seed < 5 { Map.put(first, 2, 2) } else { %{8 => 8} }
    Map.size(one) * 10 + Map.size(first)
  }

  fn text_if_then_used(seed :: i64) -> i64 {
    first = "number " <> Integer.to_string(seed)
    one = if seed < 5 { first <> "!" } else { "none" }
    String.length(one) * 10 + String.length(first)
  }

  fn basket_if_then_used(seed :: i64) -> i64 {
    first = %BranchValuesTest.Basket{items: [seed, 2], owner: "number " <> Integer.to_string(seed)}
    one = if seed < 5 {
      %BranchValuesTest.Basket{items: List.push(first.items, 2), owner: first.owner}
    } else {
      first
    }
    List.length(one.items) * 1000 + List.length(first.items) * 100 + String.length(one.owner) + String.length(first.owner) * 2 + 4
  }

  fn result_was_used_before(seed :: i64) -> i64 {
    kept = if seed < 5 {
      made = [seed, 2]
      longer = List.push(made, 7)
      again = made
      List.push(longer, 5)
      again
    } else {
      [9, 9, 9]
    }
    List.length(kept)
  }

  fn result_holds_both(seed :: i64) -> i64 {
    pair = if seed < 5 {
      made = [seed, 2]
      {made, List.push(made, 7)}
    } else {
      {[9], [9]}
    }
    case pair {
      {left, right} -> List.length(left) * 10 + List.length(right)
    }
  }

  fn made_in_arm(seed :: i64) -> i64 {
    if seed < 5 {
      items = [seed, 2, 3]
      List.length(items) + List.get(items, 0)
    } else {
      0
    }
  }

  fn made_in_arm_that_raises(seed :: i64) -> i64 {
    try {
      items = [seed, 2, 3]
      List.length(items) * positive(List.length(items) - seed - 1)
    } rescue {
      _ -> 5
    }
  }

  fn collected(times :: i64) -> i64 {
    walk([1, 2], times, 0)
  }

  fn walk(first :: [i64], times :: i64, seen :: i64) -> i64 {
    if times == 0 {
      seen
    } else {
      one = List.push(first, 2)
      other = case times {
        1 -> List.push(first, 3)
        _ -> List.push(first, 5)
      }
      walk(first, times - 1, seen + List.length(one) * 10 + List.length(other))
    }
  }

  fn pushed_or_appended(times :: i64) -> i64 {
    List.length(grown([1], times))
  }

  fn grown(items :: [i64], times :: i64) -> [i64] {
    if times == 0 {
      items
    } else {
      extra = [times, times]
      grown(if times == 3 { List.append(items, extra) } else { List.push(items, times) }, times - 1)
    }
  }

  fn in_closure(seeds :: [i64]) -> i64 {
    lengths = List.map(seeds, fn(seed :: i64) -> i64 {
      first = [seed, 2]
      one = List.push(first, 2)
      other = if seed < 5 { List.push(first, 3) } else { [8] }
      List.length(one) * 10 + List.length(other)
    })
    List.get(lengths, 0) + List.get(lengths, 1)
  }

  # New lists of the same size show whether one was freed that is still there.
  fn others() -> i64 {
    first = [9, 9]
    second = [8, 8]
    third = [7, 7]
    List.at(first, 0) * 10 + List.at(second, 0) * 10 + List.at(third, 0) + List.length(second) * 3
  }

  fn checked(number :: i64) -> i64 {
    if number < 0 { raise "negative" } else { number * 2 }
  }

  fn doubled(numbers :: [i64]) -> [i64] {
    [checked(List.at(numbers, 0)), checked(List.at(numbers, 1))]
  }

  fn rescued_list(seed :: i64) -> i64 {
    numbers = [seed, 2]
    made = try {
      doubled(numbers)
    } rescue {
      _ -> [0]
    }
    List.length(made) * 1000 + others()
  }

  fn scored(numbers :: [i64]) -> %{i64 => i64} {
    key = List.at(numbers, 0)
    value = checked(key)
    %{key => value}
  }

  fn rescued_map(seed :: i64) -> i64 {
    numbers = [seed, 2]
    made = try {
      scored(numbers)
    } rescue {
      _ -> %{1 => 1, 2 => 2}
    }
    Map.size(made) * 1000 + others()
  }

  fn told(numbers :: [i64]) -> [String] {
    ["t#{checked(List.at(numbers, 0)) / 2}", "t#{checked(List.at(numbers, 1)) / 2}"]
  }

  fn rescued_texts(seed :: i64) -> String {
    numbers = [seed, 2]
    made = try {
      told(numbers)
    } rescue {
      _ -> ["none"]
    }
    String.join(made, " ")
  }

  fn packed(numbers :: [i64]) -> BranchValuesTest.Basket {
    %BranchValuesTest.Basket{items: doubled(numbers), owner: "packed"}
  }

  fn rescued_basket(seed :: i64) -> i64 {
    numbers = [seed, 2]
    made = try {
      packed(numbers)
    } rescue {
      _ -> %BranchValuesTest.Basket{items: [0], owner: "none"}
    }
    List.length(made.items) * 1000 + others()
  }

  fn rescued_variable(seed :: i64) -> i64 {
    numbers = [seed, 2]
    made = try {
      first = doubled(numbers)
      List.push(first, List.length(numbers))
    } rescue {
      _ -> [0]
    }
    List.length(made) * 1000 + others()
  }

  fn rescued_result(seed :: i64) -> [i64] {
    numbers = [seed, 2]
    try {
      doubled(numbers)
    } rescue {
      _ -> [0]
    }
  }

  fn rescued_rounds(times :: i64, seen :: i64) -> i64 {
    case times {
      0 -> seen
      _ -> rescued_rounds(times - 1, seen + rescued_list(1 - Integer.remainder(times, 2) * 2))
    }
  }
}
