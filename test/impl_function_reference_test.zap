@doc = """
  A protocol whose implementation names one of its own functions with a bare
  function reference (`&double/1`), so the reference is resolved inside a
  user-written impl method rather than a struct function.
  """

pub protocol ImplFunctionReferenceDoubling {
  fn doubled(doubling) -> [i64]
  fn reference_arity(doubling) -> u8
  fn reference_names_double?(doubling) -> Bool
}

@doc = """
  The values an impl of `ImplFunctionReferenceDoubling` doubles.
  """

pub struct ImplFunctionReferencePair {
  values :: [i64]
}

pub impl ImplFunctionReferenceDoubling for ImplFunctionReferencePair {
  pub fn doubled(pair :: ImplFunctionReferencePair) -> [i64] {
    Enum.map(pair.values, &double/1)
  }

  pub fn reference_arity(_pair :: ImplFunctionReferencePair) -> u8 {
    reference = &double/1
    reference.arity
  }

  pub fn reference_names_double?(_pair :: ImplFunctionReferencePair) -> Bool {
    reference = &double/1
    reference.name == :double
  }

  fn double(value :: i64) -> i64 {
    value * 2
  }
}

pub struct ImplFunctionReferenceTest {
  use Zest.Case

  describe("a bare function reference inside an impl method") {
    test("an argument-position reference calls the impl's own function") {
      doubled = ImplFunctionReferenceDoubling.doubled(%ImplFunctionReferencePair{values: [1, 2, 3]})
      assert(List.length(doubled) == 3)
      assert(List.at(doubled, 0) == 2)
      assert(List.at(doubled, 2) == 6)
    }

    test("a value-position reference names the impl's function and arity") {
      pair = %ImplFunctionReferencePair{values: [4]}
      assert(ImplFunctionReferenceDoubling.reference_arity(pair) == 1)
      assert(ImplFunctionReferenceDoubling.reference_names_double?(pair))
    }
  }
}
