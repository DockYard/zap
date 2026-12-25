## An empty list, an empty map and a number have no type of their own yet. They
## take the one that is wanted where they go: as a result, an argument, a field or
## a part of another value, alone or on one way through a branch. A way that
## raises gives no value, so it says nothing about the others.

pub struct LiteralPlaceTest.Holder(held) {
  value :: held
}

pub struct LiteralPlaceTest.Same {
  pub fn pass(value :: item) -> item { value }

  pub fn first_of(pair :: {item, other}) -> item { pair.0 }

  pub fn second(_one :: item, other :: item) -> item { other }

  pub fn pick(first? :: Bool, one :: item, other :: item) -> item {
    if first? { one } else { other }
  }
}

pub struct LiteralPlaceTest {
  use Zest.Case

  describe("an empty map") {
    test("is the map that a function returns") {
      assert(Map.size(no_words()) == 0)
      assert(Map.get(Map.put(no_words(), "a", "one"), "a", "none") == "one")
      assert(size_or_none(no_words_or_nil(0)) == 0 - 1)
      assert(size_or_none(no_words_or_nil(1)) == 0)
    }

    test("is the map of a parameter and of a field") {
      assert(words_of(%{}) == 0)
      row = %LiteralPlaceTest.Row{words: %{}, lines: []}
      assert(Map.size(row.words) == 0)
      assert(Map.get(Map.put(row.words, "a", "one"), "a", "none") == "one")
      assert(List.length(row.lines) == 0)
      shelf = %LiteralPlaceTest.Shelf{}
      assert(Map.size(shelf.words) == 0)
    }

    test("is a part of a tuple, a list and a map") {
      {lines, words} = both_empty()
      assert(List.head(List.push(lines, "one")) == "one")
      assert(Map.get(Map.put(words, "a", "one"), "a", "none") == "one")
      assert(Map.size(List.head(one_empty_map())) == 0)
      assert(Map.size(Map.get(map_of_empty_maps(), :a, %{"x" => "y"})) == 0)
    }
  }

  describe("an empty literal beside a value that says more") {
    test("on the ways through a branch") {
      assert(Map.size(empty_or_words(0)) == 0)
      assert(Map.size(empty_or_words(3)) == 1)
      {no_lines, more_words} = one_part_each(0)
      assert(List.length(no_lines) == 0)
      assert(Map.size(more_words) == 1)
      {more_lines, no_words} = one_part_each(1)
      assert(List.head(more_lines) == "one")
      assert(Map.size(no_words) == 0)
    }

    test("on the ways through a branch with a name") {
      found = case one() {
        0 -> {[], %{"a" => "b"}}
        _ -> {["one"], %{}}
      }
      assert(parts_of(found) == 1)
      assert(List.head(found.0) == "one")
    }

    test("in a list and in a map") {
      assert(sizes_of([%{}, %{"a" => "b"}, %{}]) == 1)
      assert(sizes_of([some_words(3), %{}]) == 1)
      shelves = %{first: %{}, second: %{"a" => "b"}}
      assert(Map.size(Map.get(shelves, :second, no_words())) == 1)
      assert(Map.size(Map.get(shelves, :first, %{"x" => "y"})) == 0)
    }
  }

  describe("in a generic function") {
    test("an empty map is the map of the instance") {
      assert(Map.get(Map.put(nothing_by("text"), :a, "one"), :a, "none") == "one")
      assert(Map.get(Map.put(nothing_by(1), :a, 7), :a, 0) == 7)
      assert(Map.size(nothing_or_raise("text", 3)) == 0)
    }
  }

  describe("a name for an empty list or map") {
    test("has the type of the parameter that it goes to") {
      words = %{}
      assert(words_of(words) == 0)
      assert(Map.get(Map.put(words, "a", "one"), "a", "none") == "one")
      lines = []
      assert(lines_of(lines) == 0)
      assert(List.head(List.push(lines, "one")) == "one")
    }

    test("has the type of the result and of the field") {
      assert(Map.size(no_words_by_name()) == 0)
      assert(List.length(no_lines_by_name()) == 0)
      words = %{}
      row = %LiteralPlaceTest.Row{words: words, lines: ["one"]}
      assert(Map.size(row.words) == 0)
    }

    test("has the type of the tuple that it is a part of") {
      pair = {[], %{}}
      assert(parts_of(pair) == 0)
      lines = []
      assert(parts_of({lines, %{"a" => "b"}}) == 1)
    }

    test("has the type of a branch around it") {
      assert(Map.size(words_by_name_in_an_arm(1)) == 0)
      assert(Map.size(words_by_name_in_an_arm(3)) == 1)
    }
  }

  describe("empty lists and maps that nothing tells a type") {
    test("in a tuple with a name") {
      open = {[], %{}}
      assert(List.length(open.0) == 0)
      assert(lines_of(open.0) == 0)
      assert(Map.size(open.1) == 0)
      assert(words_of(open.1) == 0)
      assert(anything(open) == 1)
    }

    test("in a tuple from a pattern") {
      {open, number} = {{[], %{}}, 1}
      assert(number == 1)
      assert(List.length(open.0) == 0)
      assert(lines_of(open.0) == 0)
      assert(words_of(open.1) == 0)
      {lines, more} = {[], 3}
      assert(lines_of(lines) + more == 3)
    }

    test("behind a way that raises") {
      open = if one() == 0 { raise "none" } else { {[], %{}} }
      assert(lines_of(open.0) == 0)
      assert(List.length(open.0) == 0)
    }
  }

  describe("a generic function that gets empty lists and maps that nothing tells a type") {
    test("in a list") {
      last = List.last([[]])
      assert(List.length(last) == 0)
      assert(Map.size(List.last([%{}])) == 0)
      assert(anything(List.last([[]])) == 1)
    }

    test("in a tuple in a list") {
      pair = List.last([{[], 3}])
      assert(pair.1 == 3)
      assert(List.length(pair.0) == 0)
    }

    test("under a name") {
      open = [[]]
      last = List.last(open)
      assert(List.length(last) == 0)
      assert(List.length(open) == 1)
    }

    test("and whose result is a part of another value") {
      shelves = %{a: ["one"], b: List.last([[]])}
      assert(Map.size(shelves) == 2)
      assert(Map.size(Map.put(shelves, :c, [])) == 3)
      pair = {List.last([[]]), 1}
      assert(pair.1 == 1)
      lists = [["one"], List.last([[]])]
      assert(List.length(lists) == 2)
    }

    test("and which gets the result of another one") {
      assert(List.length(List.last(List.reverse([[], []]))) == 0)
      assert(List.contains?([[]], []))
    }

    test("under a name, beside an argument that tells the type") {
      open = []
      texts = LiteralPlaceTest.Same.second(open, ["a"])
      assert(List.last(texts) == "a")
      {lines, _} = {[], 1}
      assert(List.last(LiteralPlaceTest.Same.second(lines, ["b"])) == "b")
      words = %{}
      assert(Map.get(LiteralPlaceTest.Same.second(words, %{"a" => "b"}), "a", "") == "b")
    }

    test("that adds to an empty list or map with a name") {
      numbers = []
      assert(List.length(List.push(numbers, 7)) == 1)
      counts = %{}
      assert(Map.size(Map.put(counts, :a, 7)) == 1)
    }

    test("from the same program") {
      assert(List.length(LiteralPlaceTest.Same.pass([])) == 0)
      assert(Map.size(LiteralPlaceTest.Same.pass(%{})) == 0)
      pair = LiteralPlaceTest.Same.pass({[], 7})
      assert(pair.1 == 7)
      assert(List.length(pair.0) == 0)
      assert(List.length(LiteralPlaceTest.Same.first_of({[], 7})) == 0)
    }

    test("takes the type that another argument tells") {
      lists = List.push([[]], ["one"])
      assert(List.length(lists) == 2)
      assert(sizes_of([Map.get(%{a: %{"a" => "b"}}, :b, %{})]) == 0)
      pair = LiteralPlaceTest.Same.pick(one() == 1, {[], 1}, {["one"], 2})
      assert(lines_of(pair.0) == 0)
      other = LiteralPlaceTest.Same.pick(one() == 0, {[], 1}, {["one"], 2})
      assert(lines_of(other.0) == 1)
    }
  }

  describe("a generic struct with an empty list or map that nothing tells a type") {
    test("whose field is read") {
      holder = %LiteralPlaceTest.Holder{value: %{}}
      assert(words_of(holder.value) == 0)
      assert(Map.size(holder.value) == 0)
      pair = %LiteralPlaceTest.Holder{value: {[], "x"}}
      assert(pair.value.1 == "x")
      assert(List.length(pair.value.0) == 0)
    }

    test("that is updated") {
      holder = %LiteralPlaceTest.Holder{value: %{"a" => "b"}}
      emptied = %LiteralPlaceTest.Holder{holder | value: %{}}
      assert(words_of(emptied.value) == 0)
      assert(words_of(holder.value) == 1)
    }

    test("that a pattern takes apart") {
      size = case %LiteralPlaceTest.Holder{value: %{}} {
        %LiteralPlaceTest.Holder{value: words} -> words_of(words)
      }
      assert(size == 0)
    }
  }

  describe("beside a way that raises") {
    test("an empty map is the map that is wanted") {
      assert(Map.size(some_words(1)) == 0)
      assert(Map.size(some_words(3)) == 1)
      assert(Map.size(empty_or_raise(3)) == 0)
      assert(Map.size(empty_or_stop(3)) == 0)
      assert(Map.size(empty_or_raise_by_name(3)) == 0)
      size = words_of(case one() {
        0 -> raise "none"
        _ -> %{}
      })
      assert(size == 0)
      row = %LiteralPlaceTest.Row{words: if one() == 0 { raise "none" } else { %{} }, lines: []}
      assert(Map.size(row.words) == 0)
      found = case one() {
        0 -> raise "none"
        _ -> %{}
      }
      assert(words_of(found) == 0)
    }

    test("empty parts are what is wanted") {
      {lines, words} = both_empty_or_raise(3)
      assert(List.length(lines) == 0)
      assert(Map.size(words) == 0)
    }

    test("a number has the kind that is wanted") {
      assert(small_behind_a_raise(3) == 9)
      assert(small_behind_a_stop(3) == 7)
      assert(small_after_a_try(3) == 9)
      assert(small_after_a_try_in_an_arm(3) == 9)
      assert(small_or_none(small_or_nil(1)) == "none")
      assert(small_or_none(small_or_nil(3)) == "7")
      assert(small_or_none(7) == "7")
      text = small_as_text(case one() {
        0 -> raise "none"
        _ -> 7
      })
      assert(text == "7")
    }

    test("a number with a name is a number like any other") {
      found = case one() {
        0 -> raise "none"
        _ -> 7
      }
      assert(found == 7)
      assert(found + 1 == 8)
      other = if one() == 1 { 7 } else { 8 }
      assert(other == 7)
      half = if one() == 1 { 2.5 } else { 0.5 }
      assert(half > 1.0)
    }

    test("the way that raises still raises") {
      assert(size_or_nothing(0) == 0 - 1)
      assert(size_or_nothing(1) == 0)
      assert(size_or_nothing(3) == 1)
    }
  }

  describe("small numbers") {
    test("in a list and a map, with empty ones beside them") {
      assert(List.length(small_list(1)) == 0)
      assert(List.head(small_list(2)) == 200)
      assert(List.head(small_list(3)) == 1)
      assert(List.length(small_list(4)) == 3)
      assert(Map.size(small_map(1)) == 0)
      assert(Map.get(small_map(2), :a, (0 :: u8)) == 200)
    }
  }

  describe("beside a value that has the type") {
    test("a number takes it on its own way") {
      assert(small_or_given(0, 200) == 5)
      assert(small_or_given(1, 200) == 200)
      assert(given_or_small(0) == 5)
      assert(given_or_small(3) == 3)
    }
  }

  pub struct Row {
    words :: %{String => String}
    lines :: [String]
  }

  pub struct Shelf {
    words :: %{String => String} = %{}
  }

  fn one() -> i64 { 1 }

  fn stop() -> Never { raise "stop" }

  fn words_of(words :: %{String => String}) -> i64 { Map.size(words) }

  fn lines_of(lines :: [String]) -> i64 { List.length(lines) }

  fn anything(_value :: Term) -> i64 { 1 }

  fn parts_of(parts :: {[String], %{String => String}}) -> i64 { List.length(parts.0) + Map.size(parts.1) }

  fn small_as_text(number :: u8) -> String { Integer.to_string(number) }

  fn small_or_none(number :: u8 | nil) -> String {
    case number {
      nil -> "none"
      there -> Integer.to_string(there)
    }
  }

  fn size_or_none(words :: %{String => String} | nil) -> i64 {
    case words {
      nil -> 0 - 1
      there -> Map.size(there)
    }
  }

  fn sizes_of(shelves :: [%{String => String}]) -> i64 {
    case shelves {
      [] -> 0
      [words | others] -> Map.size(words) + sizes_of(others)
    }
  }

  fn empty_or_words(count :: i64) -> %{String => String} {
    case count {
      0 -> %{}
      _ -> some_words(count)
    }
  }

  fn one_part_each(count :: i64) -> {[String], %{String => String}} {
    case count {
      0 -> {[], %{"a" => "b"}}
      _ -> {["one"], %{}}
    }
  }

  fn no_words() -> %{String => String} { %{} }

  fn no_words_or_nil(count :: i64) -> %{String => String} | nil {
    case count {
      0 -> nil
      _ -> %{}
    }
  }

  fn both_empty() -> {[String], %{String => String}} { {[], %{}} }

  fn one_empty_map() -> [%{String => String}] { [%{}] }

  fn map_of_empty_maps() -> %{Atom => %{String => String}} { %{a: %{}} }

  fn nothing_by(_value :: item) -> %{Atom => item} { %{} }

  fn nothing_or_raise(_value :: item, count :: i64) -> %{Atom => item} {
    case count {
      0 -> raise "none"
      _ -> %{}
    }
  }

  fn no_words_by_name() -> %{String => String} {
    words = %{}
    words
  }

  fn no_lines_by_name() -> [String] {
    lines = []
    lines
  }

  fn words_by_name_in_an_arm(count :: i64) -> %{String => String} {
    case count {
      1 -> {
        words = %{}
        words
      }
      _ -> %{"a" => "b"}
    }
  }

  fn some_words(count :: i64) -> %{String => String} {
    case count {
      0 -> raise "none"
      1 -> %{}
      _ -> %{"a" => "b"}
    }
  }

  fn empty_or_raise(count :: i64) -> %{String => String} {
    if count == 0 { raise "none" } else { %{} }
  }

  fn empty_or_stop(count :: i64) -> %{String => String} {
    case count {
      0 -> stop()
      _ -> %{}
    }
  }

  fn empty_or_raise_by_name(count :: i64) -> %{String => String} {
    found = case count {
      0 -> raise "none"
      _ -> %{}
    }
    found
  }

  fn both_empty_or_raise(count :: i64) -> {[String], %{String => String}} {
    case count {
      0 -> raise "none"
      _ -> {[], %{}}
    }
  }

  fn small_behind_a_raise(count :: i64) -> u8 {
    case count {
      0 -> raise "none"
      _ -> 9
    }
  }

  fn small_behind_a_stop(count :: i64) -> u8 {
    case count {
      0 -> stop()
      _ -> 7
    }
  }

  fn small_after_a_try(_count :: i64) -> u8 {
    try { raise "none" } rescue {
      _ -> 9
    }
  }

  fn small_after_a_try_in_an_arm(count :: i64) -> u8 {
    case count {
      0 -> raise "none"
      _ -> try { raise "one" } rescue { _ -> 9 }
    }
  }

  fn small_or_nil(count :: i64) -> u8 | nil {
    case count {
      0 -> raise "none"
      1 -> nil
      _ -> 7
    }
  }

  fn size_or_nothing(count :: i64) -> i64 {
    try { Map.size(some_words(count)) } rescue {
      _ -> 0 - 1
    }
  }

  fn small_list(count :: i64) -> [u8] {
    case count {
      0 -> raise "none"
      1 -> []
      2 -> [200 | []]
      3 -> [1, 2]
      _ -> [7 | small_list(3)]
    }
  }

  fn small_map(count :: i64) -> %{Atom => u8} {
    case count {
      0 -> raise "none"
      1 -> %{}
      _ -> %{a: 200}
    }
  }

  fn small_or_given(count :: i64, given :: u8) -> u8 {
    case count {
      0 -> 5
      _ -> given
    }
  }

  fn small(count :: i64) -> u8 {
    if count == 0 { raise "none" } else { 3 }
  }

  fn given_or_small(count :: i64) -> u8 {
    try { small(count) } rescue {
      _ -> 5
    }
  }
}
