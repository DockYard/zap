@doc = """
  Tagged-tuple TYPES: an atom literal in type position (`:continue` in
  `{:continue, i64}`) types the tag slot as `Atom` — it used to parse as a
  STRING literal type, so every `-> {:tag, ...}` return annotation
  mismatched its own body. Server-design P0, increment 1
  (docs/server-design.md §10).
  """

pub struct Zap.TaggedTupleTypeTest {
  use Zest.Case

  describe("single tagged-tuple return types") {
    test("a tagged 2-tuple constructs, return-checks, and dispatches on its tag") {
      stepped = Zap.TaggedTupleTypeTest.step(1)
      value = case stepped {
        {:continue, n} -> n
        {_other, n} -> n * 100
      }
      assert(value == 2)
    }

    test("a tagged 3-tuple with a mid payload round-trips") {
      closed = Zap.TaggedTupleTypeTest.finish(7)
      value = case closed {
        {:close, :done, n} -> n
        {_tag, _reason, n} -> n * 100
      }
      assert(value == 7)
    }
  }

  @doc = """
    Returns a tagged 2-tuple whose declared tag slot is the atom literal
    type `:continue`.
    """

  pub fn step(n :: i64) -> {:continue, i64} {
    {:continue, n + 1}
  }

  @doc = """
    Returns a tagged 3-tuple — atom tag, atom payload, integer payload.
    """

  pub fn finish(n :: i64) -> {:close, Atom, i64} {
    {:close, :done, n}
  }
}
