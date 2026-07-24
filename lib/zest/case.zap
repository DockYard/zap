@doc = """
  Test case DSL for the Zest test framework.

  Provides `test`, `case`, `assert`, `reject`, `setup`, and `teardown`
  for writing structured test cases with test tracking.

  `test("subject") { ... }` is a grouping macro. Each nested
  `case("behavior") { ... }` is an executable leaf. Setup and teardown
  blocks inside a `test` group run once per case.

  `describe("subject") { test("behavior") { ... } }` remains supported
  as a compatibility alias during the DSL migration. It lowers to the
  same internal case records as `test/case`.

  ## Examples

      pub struct Test.MyTest {
        use Zest.Case

        test("my feature") {
          setup() {
            42
          }

          case("uses context", ctx) {
            assert(ctx == 42)
          }

          case("no context needed") {
            assert(true)
          }

          teardown() {
            IO.puts("cleanup")
          }
        }
      }
  """

pub struct Zest.Case {
  @doc = """
    Imports `Zest.Case` into the calling struct.
    """

  pub macro __using__(_opts :: Expr) -> Expr {
    struct_register_attribute(:before_compile)
    struct_put_attribute(:before_compile, "Zest.Case")
    struct_register_attribute(:zest_tests)

    quote {
      import Zest.Case
    }
  }

  @doc = """
    Generates the `run/0` function for a test struct.

    The hook reads accumulated case records registered by `test/case`
    and compatibility `describe/test`, then emits a single public
    runner function that executes each case with Zest tracking around
    the generated function call.
    """

  pub macro __before_compile__(env :: Expr) -> Decl {
    tests = struct_get_attribute(:zest_tests)
    test_list = if tests == nil {
      []
    } else {
      if list_length(tests) == 0 {
        [tests]
      } else {
        tests
      }
    }
    test_count = list_length(test_list)
    run_calls = for test_record <- test_list { build_run_call(env, test_record) }
    selected_run_calls = for test_record <- test_list { build_selected_run_call(env, test_record) }

    quote {
      @doc = """
        Runs all registered Zest cases in this struct.
        """

      pub fn run() -> String {
        unquote_splicing(run_calls)
        "ok"
      }

      @doc = """
        Returns the number of Zest cases generated for this struct.
        """

      pub fn zest_case_count() -> i64 {
        unquote(test_count)
      }

      @doc = """
        Scans this struct's generated Zest cases and runs the selected case.
        """

      pub fn zest_run_selected_case(selected_index :: i64) -> String {
        :zig.Zest.begin_selected_case(selected_index)
        unquote_splicing(selected_run_calls)
        :zig.Zest.end_selected_case()
        "ok"
      }
    }
  }

  macro build_run_call(env :: Expr, test_record :: Expr) -> Expr {
    generated_function_name = elem(test_record, 0)
    test_label = elem(test_record, 1)
    case_label = elem(test_record, 2)
    test_display_name = display_name(alias_name(env), test_label, case_label)

    quote {
      :zig.Zest.begin_named_test(unquote(test_display_name))
      # Per-case isolation: every case of a run executes sequentially in
      # the ONE root process, so a finished case's leftovers would leak
      # into this one — mail it left queued (a monitor DOWN nobody
      # awaited) would be consumed by THIS case's receive/await_signal,
      # and a process it left alive could deliver a straggler signal
      # mid-case. The seeded shuffle demands order-independent cases:
      # reap leftover processes, then start with a clean mailbox. No-op
      # on non-concurrent targets.
      _stale_mail_discarded = :zig.Zest.isolate_case()
      try {
        unquote(make_call(".", [env, generated_function_name]))()
      } rescue {
        caught :: Error -> Zest.Case.zest_record_raised(caught)
      }
      :zig.Zest.end_test()
      :zig.Zest.print_result()
    }
  }

  macro display_name(struct_name :: Expr, test_label :: Expr, case_label :: Expr) -> Expr {
    if case_label == "" {
      struct_name <> " - " <> test_label
    } else {
      struct_name <> " - " <> test_label <> " - " <> case_label
    }
  }

  macro alias_name(struct_alias :: Expr) -> Expr {
    alias_name_parts(elem(struct_alias, 2), 0)
  }

  macro alias_name_parts(parts :: Expr, index :: Expr) -> Expr {
    if index >= list_length(parts) {
      ""
    } else {
      name = atom_name(list_at(parts, index))
      rest = alias_name_parts(parts, index + 1)

      if rest == "" {
        name
      } else {
        name <> "." <> rest
      }
    }
  }

  macro build_selected_run_call(env :: Expr, test_record :: Expr) -> Expr {
    run_call = build_run_call(env, test_record)

    quote {
      if :zig.Zest.should_run_selected_case() {
        unquote(run_call)
      }
    }
  }

  macro expect_leak_marker?(stmt :: Expr) -> Expr {
    if elem(stmt, 0) == intern_atom("@") {
      marker_args = elem(stmt, 2)
      if list_length(marker_args) >= 1 {
        list_at(marker_args, 0) == :expect_leak
      } else {
        false
      }
    } else {
      false
    }
  }

  macro wrap_expect_leak(user_body :: Expr, case_label :: Expr) -> Expr {
    quote {
      zest_expect_leak_tracking_active = :zig.Memory.leak_tracking_active()
      zest_expect_leak_before_count = :zig.Memory.live_allocation_count()
      zest_expect_leak_before_bytes = :zig.Memory.live_allocation_bytes()
      unquote(user_body)
      zest_expect_leak_after_count = :zig.Memory.live_allocation_count()
      zest_expect_leak_after_bytes = :zig.Memory.live_allocation_bytes()
      Zest.Assertion.expect_leak_result(zest_expect_leak_tracking_active, zest_expect_leak_before_count, zest_expect_leak_after_count, zest_expect_leak_before_bytes, zest_expect_leak_after_bytes, unquote(case_label), "")
      "ok"
    }
  }

  macro build_case_decl(test_name :: Expr, test_slug :: Expr, setup_expr :: Expr, teardown_expr :: Expr, case_expr :: Expr, expect_leak_marker :: Expr) -> Expr {
    case_args = elem(case_expr, 2)
    case_name = list_at(case_args, 0)
    case_body = list_at(case_args, -1)
    generated_function_name = intern_atom("test_" <> test_slug <> "_" <> slugify(case_name))
    test_label = test_name <> ""
    case_label = case_name <> ""
    struct_put_attribute(:zest_tests, tuple(generated_function_name, test_label, case_label))

    context_setup = if list_length(case_args) == 3 and setup_expr != nil {
      [make_call("=", [list_at(case_args, 1), setup_expr])]
    } else {
      []
    }
    case_body_statements = if elem(case_body, 0) == :__block__ { elem(case_body, 2) } else { [case_body] }
    teardown_statements = if teardown_expr != nil { [teardown_expr] } else { [] }
    user_body = make_call("__block__", list_concat(list_concat(context_setup, case_body_statements), teardown_statements))
    generated_body = if expect_leak_marker == :expect_leak {
      wrap_expect_leak(user_body, case_label)
    } else {
      make_call("__block__", [user_body, "ok"])
    }

    quote {
      @doc = """
        Generated Zest case function.
        """

      pub fn unquote(generated_function_name)() -> String {
        unquote(generated_body)
      }
    }
  }

  @doc = """
    The `@expect_leak` flag atom for a test group: `:expect_leak` when the
    group's body contains at least one bare `@expect_leak` marker, else
    `:normal`. `@expect_leak` is a TEST-GROUP-level marker (it applies to every
    case in the group it appears in) — this granularity matches the spec's
    "marks a test as expected-to-leak" and keeps detection to a single
    comprehension over the body statements (no recursive macro, which perturbs
    the compile topo-order inside a `before_compile` struct).
    """

  macro group_expect_leak_flag(stmts :: Expr) -> Expr {
    markers = for stmt <- stmts, expect_leak_marker?(stmt) { stmt }

    if list_length(markers) > 0 {
      :expect_leak
    } else {
      :normal
    }
  }

  @doc = """
    Defines a test group.

    Nested `case/2` or `case/3` calls become executable test cases.
    Setup and teardown blocks in the group run once per case.

    If no nested case is present, `test/2` falls back to the legacy
    leaf-test behavior for migration compatibility.

    ## Examples

        test("math") {
          setup() { 40 }

          case("addition", ctx) {
            assert(ctx + 2 == 42)
          }
        }
    """

  pub macro test(name :: Expr, body :: Expr) -> Expr {
    stmts = if elem(body, 0) == :__block__ { elem(body, 2) } else { [body] }
    case_stmts = for stmt <- stmts, elem(stmt, 0) == :case { stmt }

    if list_length(case_stmts) == 0 {
      generated_function_name = intern_atom("test_" <> slugify(name))
      test_label = name <> ""
      struct_put_attribute(:zest_tests, tuple(generated_function_name, test_label, ""))

      quote {
        @doc = """
          Generated Zest compatibility test function.
          """

        pub fn unquote(generated_function_name)() -> String {
          unquote(body)
          "ok"
        }
      }
    } else {
      setup_matches = for stmt <- stmts, elem(stmt, 0) == :setup { list_at(elem(stmt, 2), -1) }
      teardown_matches = for stmt <- stmts, elem(stmt, 0) == :teardown { list_at(elem(stmt, 2), -1) }
      setup_expr = list_at(setup_matches, 0)
      teardown_expr = list_at(teardown_matches, 0)
      test_slug = slugify(name)

      group_flag = group_expect_leak_flag(stmts)
      per_case = for case_expr <- case_stmts { build_case_decl(name, test_slug, setup_expr, teardown_expr, case_expr, group_flag) }

      passthrough = for stmt <- stmts, elem(stmt, 0) != :case and elem(stmt, 0) != :setup and elem(stmt, 0) != :teardown and not expect_leak_marker?(stmt) { stmt }
      all_stmts = list_concat(per_case, passthrough)

      quote { unquote_splicing(all_stmts) }
    }
  }

  @doc = """
    Declares an executable case inside a `test` group.

    `case("label") { ... }` runs without setup context. Use
    `case("label", ctx) { ... }` to bind the value returned by the
    group's setup block to a context variable.
    """

  pub macro case(_name :: Expr, body :: Expr) -> Expr {
    quote { unquote(body) }
  }

  @doc = """
    Declares an executable case with setup context inside a `test` group.

    This macro exists so `case("label", ctx) { ... }` is a first-class
    Zest form even before the enclosing `test` group consumes it.
    """

  pub macro case(_name :: Expr, _context :: Expr, body :: Expr) -> Expr {
    quote { unquote(body) }
  }

  @doc = """
    Compatibility alias for the pre-migration Zest DSL.

    `describe("subject") { test("behavior") { ... } }` is still
    accepted and lowers to the same case records as the primary
    `test("subject") { case("behavior") { ... } }` DSL.
    """

  pub macro describe(name :: Expr, body :: Expr) -> Expr {
    stmts = if elem(body, 0) == :__block__ { elem(body, 2) } else { [body] }
    setup_matches = for stmt <- stmts, elem(stmt, 0) == :setup { list_at(elem(stmt, 2), -1) }
    teardown_matches = for stmt <- stmts, elem(stmt, 0) == :teardown { list_at(elem(stmt, 2), -1) }
    setup_expr = list_at(setup_matches, 0)
    teardown_expr = list_at(teardown_matches, 0)
    test_slug = slugify(name)

    test_stmts = for stmt <- stmts, elem(stmt, 0) == :test { stmt }
    group_flag = group_expect_leak_flag(stmts)
    per_case = for test_expr <- test_stmts { build_case_decl(name, test_slug, setup_expr, teardown_expr, test_expr, group_flag) }

    passthrough = for stmt <- stmts, elem(stmt, 0) != :test and elem(stmt, 0) != :setup and elem(stmt, 0) != :teardown and not expect_leak_marker?(stmt) { stmt }
    all_stmts = list_concat(per_case, passthrough)

    quote { unquote_splicing(all_stmts) }
  }

  @doc = """
    Wraps `begin_test` for explicit use.
    """

  pub fn begin_test() -> Atom {
    :zig.Zest.begin_test()
    :ok
  }

  @doc = """
    Wraps `end_test` for explicit use.
    """

  pub fn end_test() -> Atom {
    :zig.Zest.end_test()
    :ok
  }

  @doc = """
    Wraps `print_result` for explicit use.
    """

  pub fn print_result() -> Atom {
    :zig.Zest.print_result()
    :ok
  }

  @doc = """
    Records the currently-running Zest case as FAILED because its body raised
    an uncaught error, rendering the error as `** (kind) message` for the
    failure detail. The generated per-case landing pad (`build_run_call`) wraps
    each test body in `try { … } rescue { caught :: Error -> ... }` and calls
    this from the rescue arm, so a raising test fails that ONE case and the
    runner proceeds to the next — instead of the raise propagating out of
    `zest_run_selected_case` and aborting the entire suite. Returns a `String`
    so the rescue arm unifies with the test body's `String` return.
    """

  pub fn zest_record_raised(caught :: Error) -> String {
    :zig.Zest.fail_assertion_with_message("test raised ** (" <> Atom.to_string(Error.kind(caught)) <> ") " <> Error.message(caught))
    "raised"
  }

  @doc = """
    Asserts that an expression evaluates to `true`.

    The expression is received as AST so Zest can report source code,
    source locations, evaluated values, and comparison operands
    without evaluating operands more than once.
    """

  pub macro assert(expression :: Expr) -> Expr {
    operator_name = atom_name(elem(expression, 0))
    args = elem(expression, 2)

    if comparison_operator?(operator_name) and list_length(args) == 2 {
      left_expression = list_at(args, 0)
      right_expression = list_at(args, 1)
      code = source_text(expression)
      left_code = source_text(left_expression)
      right_code = source_text(right_expression)
      location = source_location(expression)

      if operator_name == "==" {
        quote {
          zest_assertion_left_value = unquote(left_expression)
          zest_assertion_right_value = unquote(right_expression)
          Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value == zest_assertion_right_value, "", unquote(location))
        }
      } else {
        if operator_name == "!=" {
          quote {
            zest_assertion_left_value = unquote(left_expression)
            zest_assertion_right_value = unquote(right_expression)
            Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value != zest_assertion_right_value, "", unquote(location))
          }
        } else {
          if operator_name == "<" {
            quote {
              zest_assertion_left_value = unquote(left_expression)
              zest_assertion_right_value = unquote(right_expression)
              Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value < zest_assertion_right_value, "", unquote(location))
            }
          } else {
            if operator_name == ">" {
              quote {
                zest_assertion_left_value = unquote(left_expression)
                zest_assertion_right_value = unquote(right_expression)
                Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value > zest_assertion_right_value, "", unquote(location))
              }
            } else {
              if operator_name == "<=" {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value <= zest_assertion_right_value, "", unquote(location))
                }
              } else {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value >= zest_assertion_right_value, "", unquote(location))
                }
              }
            }
          }
        }
      }
    } else {
      code = source_text(expression)
      location = source_location(expression)

      quote {
        zest_assertion_value = unquote(expression)
        Zest.Assertion.truthy_result("assert", unquote(code), Kernel.to_string(zest_assertion_value), zest_assertion_value, "", unquote(location))
      }
    }
  }

  @doc = """
    Asserts that an expression evaluates to `true` with a custom message.

    Custom messages supplement the structural assertion diagnostics.
    """

  pub macro assert(expression :: Expr, message :: Expr) -> Expr {
    operator_name = atom_name(elem(expression, 0))
    args = elem(expression, 2)

    if comparison_operator?(operator_name) and list_length(args) == 2 {
      left_expression = list_at(args, 0)
      right_expression = list_at(args, 1)
      code = source_text(expression)
      left_code = source_text(left_expression)
      right_code = source_text(right_expression)
      location = source_location(expression)

      if operator_name == "==" {
        quote {
          zest_assertion_left_value = unquote(left_expression)
          zest_assertion_right_value = unquote(right_expression)
          Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value == zest_assertion_right_value, unquote(message), unquote(location))
        }
      } else {
        if operator_name == "!=" {
          quote {
            zest_assertion_left_value = unquote(left_expression)
            zest_assertion_right_value = unquote(right_expression)
            Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value != zest_assertion_right_value, unquote(message), unquote(location))
          }
        } else {
          if operator_name == "<" {
            quote {
              zest_assertion_left_value = unquote(left_expression)
              zest_assertion_right_value = unquote(right_expression)
              Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value < zest_assertion_right_value, unquote(message), unquote(location))
            }
          } else {
            if operator_name == ">" {
              quote {
                zest_assertion_left_value = unquote(left_expression)
                zest_assertion_right_value = unquote(right_expression)
                Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value > zest_assertion_right_value, unquote(message), unquote(location))
              }
            } else {
              if operator_name == "<=" {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value <= zest_assertion_right_value, unquote(message), unquote(location))
                }
              } else {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("assert", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value >= zest_assertion_right_value, unquote(message), unquote(location))
                }
              }
            }
          }
        }
      }
    } else {
      code = source_text(expression)
      location = source_location(expression)

      quote {
        zest_assertion_value = unquote(expression)
        Zest.Assertion.truthy_result("assert", unquote(code), Kernel.to_string(zest_assertion_value), zest_assertion_value, unquote(message), unquote(location))
      }
    }
  }

  @doc = """
    Asserts that an expression evaluates to `false`.

    The expression is received as AST so Zest can report source code,
    source locations, evaluated values, and comparison operands
    without evaluating operands more than once.
    """

  pub macro reject(expression :: Expr) -> Expr {
    operator_name = atom_name(elem(expression, 0))
    args = elem(expression, 2)

    if comparison_operator?(operator_name) and list_length(args) == 2 {
      left_expression = list_at(args, 0)
      right_expression = list_at(args, 1)
      code = source_text(expression)
      left_code = source_text(left_expression)
      right_code = source_text(right_expression)
      location = source_location(expression)

      if operator_name == "==" {
        quote {
          zest_assertion_left_value = unquote(left_expression)
          zest_assertion_right_value = unquote(right_expression)
          Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value == zest_assertion_right_value, "", unquote(location))
        }
      } else {
        if operator_name == "!=" {
          quote {
            zest_assertion_left_value = unquote(left_expression)
            zest_assertion_right_value = unquote(right_expression)
            Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value != zest_assertion_right_value, "", unquote(location))
          }
        } else {
          if operator_name == "<" {
            quote {
              zest_assertion_left_value = unquote(left_expression)
              zest_assertion_right_value = unquote(right_expression)
              Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value < zest_assertion_right_value, "", unquote(location))
            }
          } else {
            if operator_name == ">" {
              quote {
                zest_assertion_left_value = unquote(left_expression)
                zest_assertion_right_value = unquote(right_expression)
                Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value > zest_assertion_right_value, "", unquote(location))
              }
            } else {
              if operator_name == "<=" {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value <= zest_assertion_right_value, "", unquote(location))
                }
              } else {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value >= zest_assertion_right_value, "", unquote(location))
                }
              }
            }
          }
        }
      }
    } else {
      code = source_text(expression)
      location = source_location(expression)

      quote {
        zest_assertion_value = unquote(expression)
        Zest.Assertion.truthy_result("reject", unquote(code), Kernel.to_string(zest_assertion_value), zest_assertion_value, "", unquote(location))
      }
    }
  }

  @doc = """
    Asserts that an expression evaluates to `false` with a custom message.

    Custom messages supplement the structural rejection diagnostics.
    """

  pub macro reject(expression :: Expr, message :: Expr) -> Expr {
    operator_name = atom_name(elem(expression, 0))
    args = elem(expression, 2)

    if comparison_operator?(operator_name) and list_length(args) == 2 {
      left_expression = list_at(args, 0)
      right_expression = list_at(args, 1)
      code = source_text(expression)
      left_code = source_text(left_expression)
      right_code = source_text(right_expression)
      location = source_location(expression)

      if operator_name == "==" {
        quote {
          zest_assertion_left_value = unquote(left_expression)
          zest_assertion_right_value = unquote(right_expression)
          Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value == zest_assertion_right_value, unquote(message), unquote(location))
        }
      } else {
        if operator_name == "!=" {
          quote {
            zest_assertion_left_value = unquote(left_expression)
            zest_assertion_right_value = unquote(right_expression)
            Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value != zest_assertion_right_value, unquote(message), unquote(location))
          }
        } else {
          if operator_name == "<" {
            quote {
              zest_assertion_left_value = unquote(left_expression)
              zest_assertion_right_value = unquote(right_expression)
              Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value < zest_assertion_right_value, unquote(message), unquote(location))
            }
          } else {
            if operator_name == ">" {
              quote {
                zest_assertion_left_value = unquote(left_expression)
                zest_assertion_right_value = unquote(right_expression)
                Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value > zest_assertion_right_value, unquote(message), unquote(location))
              }
            } else {
              if operator_name == "<=" {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value <= zest_assertion_right_value, unquote(message), unquote(location))
                }
              } else {
                quote {
                  zest_assertion_left_value = unquote(left_expression)
                  zest_assertion_right_value = unquote(right_expression)
                  Zest.Assertion.comparison_result("reject", unquote(operator_name), unquote(code), unquote(left_code), Kernel.to_string(zest_assertion_left_value), unquote(right_code), Kernel.to_string(zest_assertion_right_value), zest_assertion_left_value >= zest_assertion_right_value, unquote(message), unquote(location))
                }
              }
            }
          }
        }
      }
    } else {
      code = source_text(expression)
      location = source_location(expression)

      quote {
        zest_assertion_value = unquote(expression)
        Zest.Assertion.truthy_result("reject", unquote(code), Kernel.to_string(zest_assertion_value), zest_assertion_value, unquote(message), unquote(location))
      }
    }
  }

  @doc = """
    Asserts that a block leaks no memory.

    `assert_no_leaks { <block> }` runs `<block>` and asserts the net number of
    live (un-freed) heap allocations attributable to it is zero. It samples the
    active memory manager's live-allocation count immediately before and after
    the block; a positive delta means the block allocated and abandoned memory,
    which fails the assertion with the leaked allocation count + bytes as the
    failure detail (alongside the deinit-time attributed report).

    Requires the test target to select `Memory.Tracking` (the manager that
    exposes the live-allocation checkpoint). Under any other manager the live
    set is not observable, so the assertion is a documented no-op that passes.

    ## Examples

        case("builder frees its scratch buffer") {
          assert_no_leaks {
            result = Builder.run(input)
            assert(result == expected)
          }
        }
    """

  pub macro assert_no_leaks(block :: Expr) -> Expr {
    code = source_text(block)
    location = source_location(block)

    quote {
      zest_leak_tracking_active = :zig.Memory.leak_tracking_active()
      zest_leak_before_count = :zig.Memory.live_allocation_count()
      zest_leak_before_bytes = :zig.Memory.live_allocation_bytes()
      unquote(block)
      zest_leak_after_count = :zig.Memory.live_allocation_count()
      zest_leak_after_bytes = :zig.Memory.live_allocation_bytes()
      Zest.Assertion.no_leaks_result(zest_leak_tracking_active, zest_leak_before_count, zest_leak_after_count, zest_leak_before_bytes, zest_leak_after_bytes, unquote(code), unquote(location))
    }
  }

  @doc = """
    Asserts that a block triggers no memory FAULTS.

    `assert_no_memory_faults { <block> }` runs `<block>` and asserts that the
    active memory manager reported no memory fault — a double-free / invalid
    free, a use-after-free / out-of-bounds write, or a deallocation
    size/alignment mismatch — while it ran. It samples the manager's fault
    count immediately before and after the block; a positive delta fails the
    assertion.

    This is the fault-side companion to `assert_no_leaks`. A double-free or
    use-after-free nets ZERO on the live-allocation count (the first free is
    clean and the second frees nothing), so it is invisible to
    `assert_no_leaks`; `assert_no_memory_faults` is the assertion that catches
    it. Both are typically used together.

    Requires the test target to select `Memory.Tracking` (the manager that
    validates every free and reports faults). Under any other manager no fault
    is ever reported, so the assertion is a documented no-op that passes.

    ## Examples

        case("shared boxed value is not double-freed") {
          assert_no_memory_faults {
            handlers = build_handler_map()
            grown = Map.put(handlers, :id, default_handler())
            assert(Map.size(grown) == 3)
          }
        }
    """

  pub macro assert_no_memory_faults(block :: Expr) -> Expr {
    code = source_text(block)
    location = source_location(block)

    quote {
      zest_fault_tracking_active = :zig.Memory.fault_tracking_active()
      zest_fault_before_count = :zig.Memory.memory_fault_count()
      unquote(block)
      zest_fault_after_count = :zig.Memory.memory_fault_count()
      Zest.Assertion.no_memory_faults_result(zest_fault_tracking_active, zest_fault_before_count, zest_fault_after_count, unquote(code), unquote(location))
    }
  }

  macro comparison_operator?(operator_name :: Expr) -> Expr {
    if operator_name == "==" {
      true
    } else {
      if operator_name == "!=" {
        true
      } else {
        if operator_name == "<" {
          true
        } else {
          if operator_name == ">" {
            true
          } else {
            if operator_name == "<=" {
              true
            } else {
              operator_name == ">="
            }
          }
        }
      }
    }
  }

  @doc = """
    Declares setup code that runs before each case in a `test` group.

    The return value can be bound by cases that declare a context
    variable with `case("label", ctx) { ... }`.
    """

  pub macro setup(body :: Expr) -> Expr {
    quote { unquote(body) }
  }

  @doc = """
    Declares teardown code that runs after each case in a `test` group.

    Assertions are non-fatal, so teardown still runs after assertion
    failures in the case body.
    """

  pub macro teardown(body :: Expr) -> Expr {
    quote { unquote(body) }
  }
}
