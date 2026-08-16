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

  # The same defect with no pin anywhere in sight.
  #
  # `local_short_circuit` is a clone of the shipping Kernel `or` macro
  # (lib/kernel.zap), declared in the same file as its call site. `or` itself
  # works everywhere, so a failure here is neither about pins nor about the
  # nested block that expansion produces: it is about an assignment-pattern
  # binder whose identity is shared with the quote template it came from.
  pub macro local_short_circuit(left :: Expr, right :: Expr) -> Expr {
    quote {
      short_circuit_value = unquote(left)
      case short_circuit_value {
        false -> unquote(right)
        _ -> short_circuit_value
      }
    }
  }

  # Multi-statement quote, so expansion still produces a nested block, but the
  # binder is introduced by a case clause instead of an assignment. This
  # separates the binder form from the block form and must stay green.
  pub macro local_case_binder(supplied_expr :: Expr) -> Expr {
    quote {
      0
      case unquote(supplied_expr) {
        captured -> captured
      }
    }
  }

  describe("a same-file macro binding through an assignment pattern") {
    test("reads back the binding its own quote introduced") {
      assert(gate_assignment_binder(false, true) == true)
    }

    test("reads that binding again on the fall-through arm") {
      assert(gate_assignment_binder(false, false) == false)
    }
  }

  describe("a same-file macro binding through a case clause") {
    test("a case-introduced binder survives inside the expansion block") {
      assert(gate_case_binder(7) == 7)
    }
  }

  describe("the assignment-binder shape reached across a file boundary") {
    test("the shipping Kernel or macro reads back its own binding") {
      assert(gate_cross_file_binder() == true)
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

  fn gate_assignment_binder(left :: Bool, right :: Bool) -> Bool {
    local_short_circuit(left, right)
  }

  fn gate_case_binder(supplied :: i64) -> i64 {
    local_case_binder(supplied)
  }

  fn gate_cross_file_binder() -> Bool {
    false or true
  }
}
