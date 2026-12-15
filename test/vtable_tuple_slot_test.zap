## CD-03: a protocol vtable slot whose function type names a tuple. The
## `Enumerable(i64)` vtable's slots carry `{Atom, i64}` step tuples, and a
## capturing `fn(i64) -> i64` closure is boxed as `Callable({i64}, i64)`,
## whose `call` slot takes the `{i64}` argument tuple. Each vtable module must
## emit those tuple types before the fn-pointer slot types that name them, or
## the program fails to build with "malformed ZIR ... (extended tuple_decl),
## which is not in scope".

@doc = """
  A struct whose field holds a `fn(i64) -> i64` closure, used by
  `VtableTupleSlotTest` to box a capturing closure with an argument.
  """

pub struct VtableTupleSlotTransform {
  op :: fn(i64) -> i64
}

pub struct VtableTupleSlotTest {
  use Zest.Case

  describe("a vtable slot whose function type names a tuple") {
    test("Enum.sum over a list builds and sums") {
      assert(Enum.sum([1, 2, 3, 4]) == 10)
    }

    test("a capturing closure in a fn(i64) -> i64 field is called with its argument") {
      offset = 5
      transform = %VtableTupleSlotTransform{op: fn(value :: i64) -> i64 { value + offset }}
      assert(transform.op(10) == 15)
    }
  }
}
