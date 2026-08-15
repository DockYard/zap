pub struct StructuralEqualityTest {
  use Zest.Case

  # `==` on a reference-shaped aggregate compared the CELL POINTER, not
  # the contents: two independently built lists holding the same elements
  # answered `false`. Every authorization shape written as
  # `if supplied == expected` therefore failed OPEN for list- and
  # map-valued secrets, and the failure was silent — no diagnostic, no
  # compile error, just the wrong answer.
  #
  # Zap follows Elixir here: `==` is structural at every depth. Identity
  # is not observable through `==` for any value.

  describe("== on a list compares contents, not cell identity") {
    test("two independently built equal lists are equal") {
      assert(list_eq([1, 2, 3], [1, 2, 3]) == :same)
    }

    test("lists differing in an element are not equal") {
      assert(list_eq([1, 2, 3], [1, 9, 3]) == :different)
    }

    test("lists differing in length are not equal") {
      assert(list_eq([1, 2], [1, 2, 3]) == :different)
    }

    test("two empty lists are equal") {
      assert(list_eq([], []) == :same)
    }

    test("an empty list does not equal a populated one") {
      assert(list_eq([], [1]) == :different)
    }
  }

  describe("== on a list recurses into element contents") {
    test("equal lists of strings are equal") {
      assert(string_list_eq(["a", "b"], ["a", "b"]) == :same)
    }

    test("lists of strings differing in content are not equal") {
      assert(string_list_eq(["a", "b"], ["a", "c"]) == :different)
    }

    test("equal nested lists are equal") {
      assert(nested_list_eq([[1], [2]], [[1], [2]]) == :same)
    }

    test("nested lists differing at depth are not equal") {
      assert(nested_list_eq([[1], [2]], [[1], [3]]) == :different)
    }
  }

  describe("== on a tuple recurses into a list-valued element") {
    # Tuple `==` already routed through the structural runtime helper, but
    # that helper stopped at a list element and compared its pointer, so a
    # tuple was only as structural as its least structural field.
    test("equal tuples holding equal lists are equal") {
      assert(tuple_list_eq({1, [2, 3]}, {1, [2, 3]}) == :same)
    }

    test("tuples whose list elements differ are not equal") {
      assert(tuple_list_eq({1, [2, 3]}, {1, [2, 4]}) == :different)
    }
  }

  describe("== on a map compares contents, not cell identity") {
    test("two independently built equal maps are equal") {
      assert(map_eq(%{a: 1, b: 2}, %{a: 1, b: 2}) == :same)
    }

    test("maps differing in a value are not equal") {
      assert(map_eq(%{a: 1, b: 2}, %{a: 1, b: 9}) == :different)
    }

    test("maps differing in a key are not equal") {
      assert(map_eq(%{a: 1}, %{b: 1}) == :different)
    }

    test("two empty maps are equal") {
      assert(map_eq(%{}, %{}) == :same)
    }

    test("entry order is not part of a map's value") {
      assert(map_eq(%{a: 1, b: 2}, %{b: 2, a: 1}) == :same)
    }

    # `Map(K, V)` and `%{K => V}` are two spellings of one type; both
    # must route equality the same way.
    test("the map sigil spelling compares contents too") {
      assert(sigil_map_eq(%{a: 1, b: 2}, %{a: 1, b: 2}) == :same)
    }
  }

  describe("== on a map recurses into value contents") {
    test("equal maps holding equal lists are equal") {
      assert(nested_map_eq(%{a: [1, 2]}, %{a: [1, 2]}) == :same)
    }

    test("maps whose list values differ are not equal") {
      assert(nested_map_eq(%{a: [1, 2]}, %{a: [1, 3]}) == :different)
    }
  }

  describe("!= on an aggregate is the negation of ==") {
    test("equal lists are not unequal") {
      assert(list_neq([1, 2], [1, 2]) == :same)
    }

    test("unequal lists are unequal") {
      assert(list_neq([1, 2], [3, 4]) == :different)
    }

    test("equal maps are not unequal") {
      assert(map_neq(%{a: 1}, %{a: 1}) == :same)
    }
  }

  # ---- fixtures ----

  fn list_eq(left :: [i64], right :: [i64]) -> Atom {
    if left == right { :same } else { :different }
  }

  fn list_neq(left :: [i64], right :: [i64]) -> Atom {
    if left != right { :different } else { :same }
  }

  fn string_list_eq(left :: [String], right :: [String]) -> Atom {
    if left == right { :same } else { :different }
  }

  fn nested_list_eq(left :: [[i64]], right :: [[i64]]) -> Atom {
    if left == right { :same } else { :different }
  }

  fn tuple_list_eq(left :: {i64, [i64]}, right :: {i64, [i64]}) -> Atom {
    if left == right { :same } else { :different }
  }

  fn map_eq(left :: Map(Atom, i64), right :: Map(Atom, i64)) -> Atom {
    if left == right { :same } else { :different }
  }

  fn map_neq(left :: Map(Atom, i64), right :: Map(Atom, i64)) -> Atom {
    if left != right { :different } else { :same }
  }

  fn sigil_map_eq(left :: %{Atom => i64}, right :: %{Atom => i64}) -> Atom {
    if left == right { :same } else { :different }
  }

  fn nested_map_eq(left :: Map(Atom, [i64]), right :: Map(Atom, [i64])) -> Atom {
    if left == right { :same } else { :different }
  }
}
