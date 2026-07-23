@doc = """
  Default type parameters (the Wave-0 language feature behind the bare
  `Pid` handle). A parametric struct whose every
  parameter declares a default is usable BARE — annotations, literals,
  and (the risky part) overload selection between the generic clause and
  the defaults-instantiation clause.
  """

pub struct Probe.Tag {}

pub struct Probe.Box(content_type = Probe.Tag) {
  raw :: u64
}

pub struct Zap.DefaultTypeParamTest {
  use Zest.Case

  describe("default type parameters (Wave 0)") {
    test("a bare literal adopts the defaults instantiation") {
      box = %Probe.Box{raw: 41}
      assert(box.raw == 41)
    }

    test("a bare annotation is a concrete type usable as param and return") {
      box = make_box(7)
      assert(unwrap(box) == 7)
    }

    test("the parameterized form still works alongside the bare form") {
      typed = (%Probe.Box{raw: 9} :: Probe.Box(i64))
      assert(typed.raw == 9)
    }

    test("overload selection: generic clause for typed, defaults clause for bare") {
      typed = (%Probe.Box{raw: 1} :: Probe.Box(i64))
      bare = make_box(2)
      assert(Zap.DefaultTypeParamTest.classify(typed, 5) == :typed)
      assert(Zap.DefaultTypeParamTest.classify(bare, "anything") == :bare)
    }
  }

  fn make_box(bits :: u64) -> Probe.Box {
    %Probe.Box{raw: bits}
  }

  fn unwrap(box :: Probe.Box) -> u64 {
    box.raw
  }

  # Two clauses, same arity: the generic one links the box's parameter to
  # the second argument's type; the defaults-instantiation one takes any
  # second argument. Selection must pick by FIRST-ARG instantiation.
  fn classify(box :: Probe.Box(content_type), content :: content_type) -> Atom {
    :typed
  }

  fn classify(box :: Probe.Box, content :: other_type) -> Atom {
    :bare
  }
}
