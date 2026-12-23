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

  # Splices a caller-supplied block through an expansion without introducing
  # any binding of its own, so whatever the block binds is purely the
  # caller's. Expanding it twice puts two same-named caller bindings in the
  # graph, each in its own lexical scope.
  pub macro sibling_binder(_label :: Expr, body :: Expr) -> Expr {
    quote {
      unquote(body)
    }
  }

  # A closure's parameter has the name of the binding beside it. They are two
  # variables, as they would be in code that is written out by hand.
  pub macro shadowing_closure() -> Expr {
    quote {
      value = 100
      step = fn(value :: i64) -> i64 { value + 1 }
      step(1) + value
    }
  }

  # Construct syntax through the public macro value representation. The
  # first two authority bindings have incomparable scope sets. A later
  # binding includes both sets, so it resolves the reference unambiguously.
  # Rebinding that same set must still preserve sequential shadowing.
  pub macro dominating_scope_reference() -> Expr {
    # Extract raw metadata scalars from syntax wrappers.
    identifier_template = quote { authority }
    authority_name = elem(identifier_template, 0)
    identifier_metadata = elem(identifier_template, 1)
    scope_metadata_key = elem(quote { scopes }, 0)
    identifier_context = elem(identifier_template, 2)
    first_mark = elem(100001, 0)
    second_mark = elem(100002, 0)
    third_mark = elem(100003, 0)
    larger_scope_binding = tuple(authority_name, list_concat(identifier_metadata, [tuple(scope_metadata_key, [first_mark, second_mark])]), identifier_context)
    other_scope_binding = tuple(authority_name, list_concat(identifier_metadata, [tuple(scope_metadata_key, [third_mark])]), identifier_context)
    union_scope_binding = tuple(authority_name, list_concat(identifier_metadata, [tuple(scope_metadata_key, [first_mark, second_mark, third_mark])]), identifier_context)
    larger_assignment = make_call("=", [larger_scope_binding, 11])
    other_assignment = make_call("=", [other_scope_binding, 22])
    union_assignment = make_call("=", [union_scope_binding, 33])
    shadowing_assignment = make_call("=", [union_scope_binding, 44])
    make_call("__block__", [larger_assignment, other_assignment, union_assignment, shadowing_assignment, union_scope_binding])
  }

  describe("scope-set inclusion after incomparable bindings") {
    test("a later superset resolves the reference and preserves equal-set shadowing") {
      assert(dominating_scope_reference() == 44)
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

  # Two sibling expansions of one macro, each binding the SAME name from
  # caller-supplied source. The bindings live in unrelated lexical scopes, so
  # neither expansion may see the other's binding. Hygiene refines resolution
  # among bindings that are lexically in scope; it never reaches across a
  # scope chain to a binding that is not.
  describe("sibling expansions that each bind the same caller-supplied name") {
    test("the first expansion reads back its own binding") {
      assert(sibling_user_binder_first() == 42)
    }

    test("the second expansion reads back its own binding") {
      assert(sibling_user_binder_second() == 7)
    }
  }

  # The same property stated through Zest itself: a `test` body is a macro
  # argument, so two sibling bodies binding one name are two sibling
  # expansions binding one name.
  describe("sibling test bodies that each bind the same name") {
    test("the first body reads back its own binding") {
      shared_binding_name = 42
      assert(shared_binding_name == 42)
    }

    test("the second body reads back its own binding") {
      shared_binding_name = 7
      assert(shared_binding_name == 7)
    }
  }

  # Rebinding one name repeatedly inside a single macro-quoted body.
  #
  # Each `accumulated = ...` registers another binding of one name in one
  # scope, all stamped by the same expansion, so they carry IDENTICAL scope
  # sets. Scope sets cannot discriminate them and must not try: bindings
  # that make the same hygiene claim are the same hygiene identity, and
  # which one a reference names is ordinary lexical shadowing — the most
  # recent binding visible at that source position.
  #
  # Failing to tie-break makes the second read onward resolve to nothing:
  #
  #   error: I cannot find a variable named `accumulated`
  #
  # The first read stays green either way, because only one binding of the
  # name exists when it is resolved. So a single rebinding cannot pin this;
  # the chain has to be at least three long.
  describe("a name rebound repeatedly inside one macro-quoted body") {
    test("every read sees the binding that immediately precedes it") {
      accumulated = 1
      accumulated = accumulated + 10
      accumulated = accumulated + 100
      assert(accumulated == 111)
    }

    test("a rebinding chain still reads back correctly beside a sibling chain") {
      accumulated = 2
      accumulated = accumulated + 20
      accumulated = accumulated + 200
      assert(accumulated == 222)
    }
  }

  # The same chain in a plain `fn` body, whose patterns never round-trip
  # through the macro pattern codec. It is green today and is kept as the
  # control: a failure here would mean the defect is not codec-specific.
  describe("the same rebinding chain outside any macro body") {
    test("a plain function rebinds a name repeatedly") {
      assert(rebinding_chain_in_plain_function() == 111)
    }
  }

  fn rebinding_chain_in_plain_function() -> i64 {
    accumulated = 1
    accumulated = accumulated + 10
    accumulated = accumulated + 100
    accumulated
  }

  fn sibling_user_binder_first() -> i64 {
    sibling_binder("first") {
      accumulated_total = 42
      accumulated_total
    }
  }

  fn sibling_user_binder_second() -> i64 {
    sibling_binder("second") {
      accumulated_total = 7
      accumulated_total
    }
  }

  describe("closures that pass through a macro") {
    test("a closure in a macro's argument keeps its tuple and list parameters") {
      assert(destructuring_closures() == 10)
    }

    test("the parameter of a closure in a template is not the binding beside it") {
      assert(shadowing_closure() == 102)
    }
  }

  fn destructuring_closures() -> i64 {
    sibling_binder("closures") {
      add = fn({left, right} :: {i64, i64}) -> i64 { left + right }
      head = fn([first | _] :: [i64]) -> i64 { first }
      add({1, 2}) + head([7, 8])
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
