@doc = """
  Mixed-arity tagged-tuple UNION types — the Server verdict shape
  (docs/server-design.md): `{:continue, s} | {:close, Atom, s}` as inline
  return types and as parametric `type` aliases must construct (tail
  tuples wrap into the synthesized union), return through case joins, and
  case-dispatch with payload binds. Lowered onto the nominal
  payload-union machinery via ZapTaggedUnion synthesized defs.
  """

pub struct Zap.TaggedTupleUnionTest {
  use Zest.Case

  type TickVerdict(state) = {:continue, state} | {:close, Atom, state}

  describe("inline mixed-arity union") {
    test("both arms construct and dispatch") {
      first_value = case Zap.TaggedTupleUnionTest.step(1) {
        {:continue, n} -> n
        {:close, _reason, n} -> n * 100
      }
      assert(first_value == 2)

      second_value = case Zap.TaggedTupleUnionTest.step(10) {
        {:continue, n} -> n
        {:close, _reason, n} -> n * 100
      }
      assert(second_value == 1000)
    }

    test("the close arm's mid Atom payload binds") {
      reason = case Zap.TaggedTupleUnionTest.step(99) {
        {:continue, _n} -> :wrong
        {:close, r, _n} -> r
      }
      assert(reason == :done)
    }
  }

  describe("parametric verdict alias") {
    test("alias-typed returns construct and dispatch") {
      value = case Zap.TaggedTupleUnionTest.tick(5) {
        {:continue, n} -> n
        {:close, _reason, n} -> n * 100
      }
      assert(value == 6)

      closed = case Zap.TaggedTupleUnionTest.tick(50) {
        {:continue, n} -> n
        {:close, _reason, n} -> n * 100
      }
      assert(closed == 5000)
    }
  }

  @doc = """
    Two arms of DIFFERENT arities behind one inline union return type.
    """

  pub fn step(n :: i64) -> {:continue, i64} | {:close, Atom, i64} {
    case n < 10 {
      true -> {:continue, n + 1}
      false -> {:close, :done, n}
    }
  }

  @doc = """
    Returns through the parametric alias instantiated at i64.
    """

  pub fn tick(n :: i64) -> TickVerdict(i64) {
    case n < 10 {
      true -> {:continue, n + 1}
      false -> {:close, :done, n}
    }
  }
}
