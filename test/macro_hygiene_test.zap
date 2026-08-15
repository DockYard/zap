pub struct MacroHygieneTest {
  use Zest.Case

  # Hygiene for pins introduced by a macro.
  #
  # `shadowing_gate` binds its OWN `expected` inside the quote and pins it.
  # The pin must resolve to the binding the macro itself introduced, never to
  # a caller-site binding that merely shares the source spelling `expected`.
  # Resolving it by spelling would be identity reconstructed from source text.
  #
  # Two call sites below expand this one macro twice in a single compilation
  # unit, so a per-occurrence pattern identity has to distinguish the two
  # instantiations of the same quoted pattern.
  pub macro shadowing_gate(supplied_expr :: Expr) -> Expr {
    quote {
      expected = 1
      case unquote(supplied_expr) {
        ^expected -> :macro_allow
        _ -> :macro_deny
      }
    }
  }

  describe("a macro-introduced pin with no caller-site binding of the same name") {
    test("denies a value unequal to the macro's own binding") {
      assert(gate_without_caller_collision(99) == :macro_deny)
    }

    test("allows the macro's own value") {
      assert(gate_without_caller_collision(1) == :macro_allow)
    }
  }

  describe("a macro-introduced pin colliding with a caller-site binding") {
    test("the caller's `expected` is not captured by the macro's pin") {
      assert(gate_with_caller_collision(99) == :macro_deny)
    }

    test("the macro's pin still allows the macro's own value") {
      assert(gate_with_caller_collision(1) == :macro_allow)
    }
  }

  fn gate_without_caller_collision(supplied :: i64) -> Atom {
    shadowing_gate(supplied)
  }

  fn gate_with_caller_collision(supplied :: i64) -> Atom {
    expected = 99
    verdict = shadowing_gate(supplied)
    case expected {
      99 -> verdict
      _ -> :caller_binding_clobbered
    }
  }
}
