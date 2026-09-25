@doc = """
  A map pattern matches only a map holding every key it names, in a
  function head and in a `case` arm alike. Clauses and arms naming
  different keys each match when their own keys are present, in order,
  and a map missing a key moves on to the next clause or arm.
  """

pub struct MapPatternMatchTest {
  use Zest.Case

  describe("a map pattern in a function head") {
    test("runs the clause whose keys the map holds") {
      assert(outcome(%{error: "timeout"}) == "failed: timeout")
      assert(outcome(%{result: "done"}) == "ok: done")
    }

    test("moves on when the map lacks a key the clause names") {
      assert(outcome(%{}) == "neither")
      assert(name_of(%{name: "ada"}) == "ada")
      assert(name_of(%{title: "dr"}) == "none")
    }

    test("tries clauses in order when the map holds several clauses' keys") {
      assert(outcome(%{error: "timeout", result: "done"}) == "failed: timeout")
    }
  }

  describe("a map pattern in a case arm") {
    test("runs the arm whose keys the map holds") {
      assert(arm_outcome(%{error: "timeout"}) == "failed: timeout")
      assert(arm_outcome(%{result: "done"}) == "ok: done")
      assert(arm_outcome(%{}) == "neither")
    }

    test("switches on one key's values across arms") {
      assert(kind_of(%{kind: :click}) == "click")
      assert(kind_of(%{kind: :key}) == "key")
      assert(kind_of(%{kind: :scroll}) == "other")
      assert(kind_of(%{}) == "other")
    }

    test("compares a repeated binding across keys after its first occurrence") {
      assert(same_ab(%{b: 1}) == "b is one")
      assert(same_ab(%{a: 5, b: 5}) == "a equals b")
      assert(same_ab(%{a: 5, b: 6}) == "other")
    }
  }

  fn outcome(%{error: reason} :: %{Atom => String}) -> String {
    "failed: " <> reason
  }

  fn outcome(%{result: value} :: %{Atom => String}) -> String {
    "ok: " <> value
  }

  fn outcome(_report :: %{Atom => String}) -> String {
    "neither"
  }

  fn name_of(%{name: name} :: %{Atom => String}) -> String {
    name
  }

  fn name_of(_person :: %{Atom => String}) -> String {
    "none"
  }

  fn kind_of(event :: %{Atom => Atom}) -> String {
    case event {
      %{kind: :click} -> "click"
      %{kind: :key} -> "key"
      _ -> "other"
    }
  }

  fn same_ab(pair :: %{Atom => i64}) -> String {
    case pair {
      %{b: 1} -> "b is one"
      %{a: first, b: first} -> "a equals b"
      _ -> "other"
    }
  }

  fn arm_outcome(report :: %{Atom => String}) -> String {
    case report {
      %{error: reason} -> "failed: " <> reason
      %{result: value} -> "ok: " <> value
      _ -> "neither"
    }
  }
}
