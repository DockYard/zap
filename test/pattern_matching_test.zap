pub struct PatternMatchingTest {
  use Zest.Case

  describe("pattern matching") {
    test("matches ok atom to success") {
      assert(describe(:ok) == "success")
    }

    test("matches error atom to failure") {
      assert(describe(:error) == "failure")
    }

    test("matches wildcard atom to unknown") {
      assert(describe(:other) == "unknown")
    }
  }

  describe("list cons vs fixed-length pattern dispatch") {
    # Regression for audit finding hir-1--01 / TY-01: a fixed-length list
    # row (`[x]`) declared BEFORE a cons row (`[h|t]`) must not be dropped
    # from the decision tree. Pre-fix, `[x]` vanished and `[5]` wrongly
    # matched the `[h|t]` arm (returning :many).
    test("single-element list matches the fixed-length arm, not the cons arm") {
      assert(classify_length([5]) == :one)
    }

    test("multi-element list falls through the fixed-length arm to the cons arm") {
      assert(classify_length([5, 6]) == :many)
    }

    test("empty list matches the wildcard arm") {
      assert(classify_length([]) == :none)
    }

    # The reversed declaration order must still be correct: the cons arm
    # declared first matches every non-empty list (first-match wins), so a
    # single-element list takes the cons arm here.
    test("cons arm declared first wins for a single-element list") {
      assert(classify_cons_first([5]) == :many)
    }

    test("cons arm declared first still lets the empty list reach the wildcard") {
      assert(classify_cons_first([]) == :none)
    }
  }

  describe("mixed head-count cons clause dispatch") {
    # Regression for audit finding hir-1--01 / TY-01 (misalignment half):
    # a two-head cons clause (`[a, b | t]`) declared before a one-head cons
    # clause (`[x | t]`) must dispatch each input at its correct head count.
    # Pre-fix, head_count was taken from the FIRST cons row only, so the
    # one-head row was expanded against a two-head scrutinee decomposition
    # and a single-element list spuriously failed to match.
    test("single-element list matches the one-head clause, not the two-head clause") {
      assert(head_kind([1]) == :single)
    }

    test("two-element list matches the two-head clause") {
      assert(head_kind([1, 2]) == :pair)
    }

    test("three-element list matches the two-head clause (open tail)") {
      assert(head_kind([1, 2, 3]) == :pair)
    }

    test("empty list matches the empty clause") {
      assert(head_kind([]) == :empty)
    }

    # The first two heads are bound correctly by the two-head clause even
    # when a longer list flows in — proves head/tail alignment, not just
    # arm selection.
    test("two-head clause binds the first two elements correctly") {
      assert(sum_first_two([10, 20, 30, 40]) == 30)
    }

    test("two-head clause binds exactly two elements for a two-element list") {
      assert(sum_first_two([7, 8]) == 15)
    }
  }

  describe("fixed-length multi-element list patterns mixed with cons") {
    test("exact two-element list matches the fixed-length-two arm") {
      assert(shape([1, 2]) == :pair_exact)
    }

    test("three-element list falls through to the cons arm") {
      assert(shape([1, 2, 3]) == :longer)
    }

    test("single-element list matches the fixed-length-one arm") {
      assert(shape([1]) == :one_exact)
    }
  }

  describe("bare map pattern in a case arm (GAP-P3-02 / FU-34)") {
    # Regression for audit finding GAP-P3-02 / FU-34: a bare `%{a: v}` map
    # pattern in a `case`/`with`/`for` ARM (no type annotation, so it parses
    # to a `.struct_pattern` with an EMPTY struct_name) was dropped from the
    # decision matrix by compilePattern (`else return null`), so the arm
    # matched ANYTHING — silently shadowing every later arm including `_`.
    # The bare map arm MUST match only maps containing the named key, binding
    # the value sub-pattern; a non-matching map MUST fall through to `_`.
    test("bare map arm matches and binds when the key is present") {
      # `%{a: v}` is declared BEFORE `_`; with key :a present it must match
      # and bind v to its value (4), not shadow-match everything.
      assert(classify_map(%{a: 4}) == 4)
    }

    test("bare map arm falls through to the wildcard when the key is absent") {
      # `%{b: 9}` has no key :a, so the `%{a: v}` arm must NOT match — pre-fix
      # the bare arm matched everything and returned the (wrong) bound value.
      assert(classify_map(%{b: 9}) == -1)
    }

    test("bare map arm with a literal value matches only that value") {
      # `%{a: 1}` arm declared before `_`: a map with a == 1 matches, a map
      # with a == 2 (key present, value differs) must fall through to `_`.
      assert(match_literal_value(%{a: 1}) == "one")
      assert(match_literal_value(%{a: 2}) == "other")
      assert(match_literal_value(%{b: 1}) == "other")
    }

    # Duplicate-variable unification inside a map arm (fixed in d5bae6b must
    # still apply through the map-match lowering): `%{a: v, b: v}` matches
    # only when both values are equal.
    test("duplicate-var map arm matches only when both values are equal") {
      assert(equal_pair(%{a: 5, b: 5}) == "equal")
    }

    test("duplicate-var map arm falls through when the two values differ") {
      assert(equal_pair(%{a: 5, b: 6}) == "different")
    }
  }

  describe("fixed-length list clause dispatch binds the correct element (ir-3--06)") {
    # Regression for audit finding ir-3--06: in the multi-clause function-head
    # dispatch path, fixed-length list element -> scrutinee-ID mapping was
    # guessed by `findParamGetIdInDecision` instead of using the pattern
    # compiler's `element_scrutinee_ids`. With a WILDCARD first element and a
    # LITERAL on a later element, the literal was compared against the wrong
    # element (element 0), so the wrong clause was silently selected.
    test("literal on the second element selects the matching clause") {
      # `pick([_, 5])` must match when the SECOND element is 5, regardless of
      # the first. Pre-fix, `5` was compared against element 0 (=9), so this
      # fell through to the catch-all and returned :other.
      assert(pick([9, 5]) == :second_is_five)
    }

    test("a non-matching second element falls through to the catch-all") {
      assert(pick([9, 6]) == :other)
    }

    test("the literal-second clause does not fire when only the first element is 5") {
      assert(pick([5, 9]) == :other)
    }

    # Binding correctness: a wildcard first element and a BOUND second element
    # must bind the second element's value, not the first's.
    test("binds the second element value, not the first") {
      assert(second([7, 8]) == 8)
    }

    test("binds the third element value with two leading wildcards") {
      assert(third([1, 2, 3]) == 3)
    }

    # All three elements bound: each binding must map to its own element.
    test("three bound elements each map to their own value") {
      assert(spread([10, 20, 30]) == 102030)
    }
  }

  fn describe(:ok :: Atom) -> String {
    "success"
  }

  fn describe(:error :: Atom) -> String {
    "failure"
  }

  fn describe(_ :: Atom) -> String {
    "unknown"
  }

  # `[x]` (fixed length 1) BEFORE `[h | t]` (cons). The fixed-length arm
  # must win for a single-element list.
  fn classify_length(list :: [i64]) -> Atom {
    case list {
      [] -> :none
      [_x] -> :one
      [_h | _t] -> :many
    }
  }

  # `[h | t]` (cons) BEFORE the fixed-length-1 arm. First-match wins, so the
  # cons arm matches every non-empty list.
  fn classify_cons_first(list :: [i64]) -> Atom {
    case list {
      [] -> :none
      [_h | _t] -> :many
      [_x] -> :one
    }
  }

  # Two-head cons clause declared before a one-head cons clause, exercising
  # mixed head-count dispatch in multi-clause function heads.
  fn head_kind([] :: [i64]) -> Atom {
    :empty
  }

  fn head_kind([_a, _b | _t] :: [i64]) -> Atom {
    :pair
  }

  fn head_kind([_x | _t] :: [i64]) -> Atom {
    :single
  }

  # Binds the first two heads; the open tail absorbs any remaining elements.
  fn sum_first_two([a, b | _t] :: [i64]) -> i64 {
    a + b
  }

  fn sum_first_two(_other :: [i64]) -> i64 {
    0
  }

  # Fixed-length arms of distinct lengths mixed with an open cons arm.
  fn shape(list :: [i64]) -> Atom {
    case list {
      [_a] -> :one_exact
      [_a, _b] -> :pair_exact
      [_h | _t] -> :longer
    }
  }

  # ---- ir-3--06 fixed-length list clause dispatch fixtures ----

  # Multi-clause function heads with fixed-length list patterns. The first
  # clause has a WILDCARD first element and a LITERAL (5) second element — the
  # exact shape where the element->scrutinee-ID heuristic mis-mapped element 0
  # under element 1's ID and compared the literal against the wrong element.
  fn pick([_, 5] :: [i64]) -> Atom {
    :second_is_five
  }

  fn pick(_ :: [i64]) -> Atom {
    :other
  }

  # Wildcard first element, bound second element: must bind the SECOND value.
  fn second([_, x] :: [i64]) -> i64 {
    x
  }

  fn second(_ :: [i64]) -> i64 {
    -1
  }

  # Two leading wildcards, bound third element: must bind the THIRD value.
  fn third([_, _, x] :: [i64]) -> i64 {
    x
  }

  fn third(_ :: [i64]) -> i64 {
    -1
  }

  # All three elements bound: each must map to its own element value
  # (10*10000 + 20*100 + 30 = 102030 distinguishes any cross-binding).
  fn spread([a, b, c] :: [i64]) -> i64 {
    a * 10000 + b * 100 + c
  }

  fn spread(_ :: [i64]) -> i64 {
    -1
  }

  # GAP-P3-02 / FU-34 helpers: bare `%{key: pat}` map patterns in case arms.
  # `m :: %{Atom => i64}` makes the scrutinee a map (not a struct), so the
  # arm `%{a: v}` must lower to a structural map-key match.
  fn classify_map(m :: %{Atom => i64}) -> i64 {
    case m {
      %{a: v} -> v
      _ -> -1
    }
  }

  fn match_literal_value(m :: %{Atom => i64}) -> String {
    case m {
      %{a: 1} -> "one"
      _ -> "other"
    }
  }

  fn equal_pair(m :: %{Atom => i64}) -> String {
    case m {
      %{a: v, b: v} -> "equal"
      _ -> "different"
    }
  }

  # ============================================================
  # P0-07 — lexical pin identity and row-local pattern equality
  # (security remediation Wave 4, audit RM13-03 / V343)
  #
  # A lexical pin in pattern position is an authorization primitive: the
  # scrutinee must be compared against the exact hygienically resolved
  # binding the programmer wrote — never a same-text bind from a sibling
  # row, never the scrutinee itself, never silently dropped. Pre-fix red
  # map (observed 2026-08-12/13, aarch64-macos, all four optimize modes
  # where the shape compiles at all):
  #   * DEFECT-A: `case supplied { ^expected -> :allow; expected -> :deny }`
  #     resolves `^expected` to the LATER row's in-matrix bind (the case
  #     scrutinee itself) through the shared name-keyed BoundScrutinees
  #     map, so the guard is reflexive and every value is :allow.
  #   * DEFECT-B: the canonical outer pin (no in-matrix collision) dies
  #     at compile time with exit 1 and ZERO bytes on stdout and stderr
  #     (bare error.UnboundPinScrutinee stranded by the deferred-render
  #     pipeline). Every describe block below that uses an outer-scope
  #     pin is compile-red pre-fix for this reason.
  #   * DEFECT-C (binary-segment pins) lives in binary_pattern_test.zap.
  # The row-local unification and same-clause function-head pin blocks
  # are GREEN today and are the regression guards for the fix (INV-3):
  # both lower to the same HIR node kind as lexical pins, and splitting
  # the mechanisms must not break them.
  # ============================================================

  describe("lexical pin against an outer function parameter (P0-07 canonical)") {
    # The canonical authorization shape: compare attacker-controlled
    # input against a trusted outer value. Compile-red pre-fix (DEFECT-B).
    test("an equal supplied value is allowed") {
      assert(authorize(42, 42) == :allow)
    }

    test("an unequal supplied value is denied") {
      assert(authorize(42, 99) == :deny)
    }
  }

  describe("lexical pin against a let-bound local (P0-07)") {
    # The pinned binding need not be a parameter; a local bound in the
    # enclosing body is the same lexical identity. Compile-red pre-fix
    # (DEFECT-B).
    test("an equal supplied value is allowed") {
      assert(authorize_local(42) == :allow)
    }

    test("an unequal supplied value is denied") {
      assert(authorize_local(99) == :deny)
    }
  }

  describe("cross-row pin-name collision (P0-07 DEFECT-A)") {
    # A later row binding the SAME NAME as the pin must not capture the
    # pin's identity: the pin still names the outer parameter, so an
    # unequal value is denied. Pre-fix this is the reflexive-guard
    # authorization bypass (:allow for every input).
    test("an unequal supplied value is denied even when a later row binds the pin name") {
      assert(authorize_shadowed(42, 99) == :deny)
    }

    test("an equal supplied value is allowed") {
      assert(authorize_shadowed(42, 42) == :allow)
    }
  }

  describe("guard fallthrough re-evaluates the later row's own equality (P0-07 INV-4)") {
    # Row 1's pin passes but its guard fails; row 2 must evaluate its OWN
    # pin equality before selection. Compile-red pre-fix (DEFECT-B).
    test("a failed guard falls through and the next row's own pin decides") {
      assert(guarded_pin(5, 7, 7) == :second)
    }

    test("a failed guard with no later equality match denies") {
      assert(guarded_pin(5, 7, 5) == :deny)
    }

    test("a passing guard still selects the first row") {
      assert(guarded_pin(101, 7, 101) == :first)
    }

    # R2-F3. The three assertions above only ever reach the later rows by
    # FAILING row 1's equality. When the equality PASSES and only the
    # guard fails, the continuation must still carry every row the
    # equality did not consume, with the pinned column intact.
    test("a passing equality with a failed guard still tries the next pinned row") {
      assert(guarded_pin(5, 5, 5) == :second)
    }

    test("a passing equality with a failed guard still tries an intervening literal row") {
      assert(guarded_pin_literal(5, 5) == :second)
    }

    test("a failing equality still reaches the literal row") {
      assert(guarded_pin_literal(9, 5) == :second)
    }

    test("a passing equality with a failed guard and no later match reports the wildcard") {
      assert(guarded_pin_literal(7, 7) == :neither)
    }

    test("a passing equality with a passing guard still selects the pinned row") {
      assert(guarded_pin_literal(101, 101) == :first)
    }

    # R2-F3, constructor successor. A literal row needs no successor, so
    # the four cells above cannot tell a continuation that carries the row
    # apart from one that also builds what the row destructures. Answering
    # with the payload binding closes that gap.
    test("a passing equality with a failed guard still destructures an intervening constructor row") {
      assert(guarded_pin_constructor({9, 4}, 5, {9, 4}) == 4)
    }

    test("a failing equality still destructures the constructor row") {
      assert(guarded_pin_constructor({1, 1}, 5, {9, 6}) == 6)
    }

    test("a passing equality with a failed guard and no constructor match reports the wildcard") {
      assert(guarded_pin_constructor({7, 4}, 5, {7, 4}) == 0)
    }

    test("a passing equality with a passing guard still selects the pinned constructor row") {
      assert(guarded_pin_constructor({9, 4}, 101, {9, 4}) == 1)
    }

    test("a failing equality with no constructor match reports the wildcard") {
      assert(guarded_pin_constructor({1, 1}, 5, {8, 6}) == 0)
    }

    # The same fallthrough with a LIST pin, so the equality it re-evaluates
    # compares heap aggregates and its operands are borrowed rather than
    # copied.
    test("a passing aggregate equality with a failed guard falls through to the later row") {
      assert(guarded_pin_list([9, 4], 5, [9, 4]) == :second)
    }

    test("a failing aggregate equality still reaches the later row") {
      assert(guarded_pin_list([1], 5, [9, 6]) == :second)
    }

    test("a passing aggregate equality with a failed guard and no later match reports the wildcard") {
      assert(guarded_pin_list([7, 4], 5, [7, 4]) == :neither)
    }

    test("a passing aggregate equality with a passing guard selects the pinned row") {
      assert(guarded_pin_list([9, 4], 101, [9, 4]) == :first)
    }
  }

  describe("an equality-constrained row survives a decomposing rule (P0-07 INV-4)") {
    # A tuple, map, or cons row decomposes the scrutinee into sub-columns.
    # An equality-constrained row sharing that column constrains the whole
    # scrutinee, so the decomposed matrix has nowhere to carry it -- and
    # dropping it makes the pinned row unreachable. Each shape is asserted
    # in both directions: the pinned row must win when the equality holds
    # and the decomposing row does not match, and the decomposing row must
    # still win when it does.
    test("a tuple row does not consume the pinned row that follows it") {
      assert(tuple_then_pin({1, 2}, {1, 2}) == :pinned)
    }

    test("a tuple row still wins when it matches first") {
      assert(tuple_then_pin({1, 2}, {9, 2}) == :decomposed)
    }

    test("a tuple row and a pin that both miss report the wildcard") {
      assert(tuple_then_pin({1, 2}, {8, 2}) == :neither)
    }

    test("a map row does not consume the pinned row that follows it") {
      assert(map_then_pin(%{a: 1}, %{a: 1}) == :pinned)
    }

    test("a map row still wins when it matches first") {
      assert(map_then_pin(%{a: 1}, %{a: 9}) == :decomposed)
    }

    test("a map row and a pin that both miss report the wildcard") {
      assert(map_then_pin(%{a: 1}, %{a: 8}) == :neither)
    }

    test("a cons row does not consume the pinned row that follows it") {
      assert(cons_then_pin([1, 2], [1, 2]) == :pinned)
    }

    test("a cons row still wins when it matches first") {
      assert(cons_then_pin([1, 2], [9, 2]) == :decomposed)
    }

    test("a cons row and a pin that both miss report the wildcard") {
      assert(cons_then_pin([1, 2], [8, 2]) == :neither)
    }

    # The reverse order. The pinned row comes first here, so it is the
    # column's own first constructor -- a dispatch that lets any later
    # cons row claim the whole column inverts source order and tests the
    # cons row first.
    test("a pinned row that precedes a cons row is tested first") {
      assert(pin_then_cons([9, 4], [9, 4]) == :pinned)
    }

    test("a cons row that follows a failed pin still matches") {
      assert(pin_then_cons([1], [9, 6]) == :decomposed)
    }

    test("a failed pin and an unmatched cons row report the wildcard") {
      assert(pin_then_cons([1], [8, 6]) == :neither)
    }

    # The non-decomposing switch rules must keep working unchanged.
    test("a literal row does not consume the pinned row that follows it") {
      assert(literal_then_pin(7, 7) == :pinned)
    }

    test("a literal row still wins when it matches first") {
      assert(literal_then_pin(7, 9) == :decomposed)
    }

    test("an atom row does not consume the pinned row that follows it") {
      assert(atom_then_pin(:blue, :blue) == :pinned)
    }

    test("an atom row still wins when it matches first") {
      assert(atom_then_pin(:blue, :red) == :decomposed)
    }
  }

  describe("same-clause pin in a multi-clause function head (P0-07 regression guard)") {
    # A pin against an EARLIER parameter of the same clause is the one
    # pin shape that works today (see pin_dispatch in guard_test.zap).
    # The fix must preserve it.
    test("a single-element list whose head equals the first parameter matches") {
      assert(pair_gate(5, [5]) == :match)
    }

    test("a single-element list whose head differs does not match") {
      assert(pair_gate(5, [6]) == :miss)
    }

    test("a non-list-shape falls through to the catch-all") {
      assert(pair_gate(5, [5, 5]) == :miss)
    }
  }

  describe("pin inside a nested case matrix (P0-07)") {
    # The inner case is a fresh matrix nested inside an outer arm; the
    # pin still names the outer function parameter. Compile-red pre-fix
    # (DEFECT-B).
    test("the outer literal arm still dispatches") {
      assert(nested_pin(7, 0) == :zero)
    }

    test("an equal supplied value is allowed by the nested pin") {
      assert(nested_pin(7, 7) == :allow)
    }

    test("an unequal supplied value is denied by the nested pin") {
      assert(nested_pin(7, 9) == :deny)
    }
  }

  describe("pin resolution is invariant under row position (P0-07 INV-7)") {
    # The same pin matrix with the pin row in different RELATIVE
    # positions among literal rows must resolve identically (first-match
    # row order is untouched: only non-overlapping rows move).
    # Compile-red pre-fix (DEFECT-B).
    test("pin row first: equal allows, literal matches, unequal denies") {
      assert(order_pin_first(5, 5) == :allow)
      assert(order_pin_first(5, 0) == :zero)
      assert(order_pin_first(5, 9) == :deny)
    }

    test("pin row second: equal allows, literal matches, unequal denies") {
      assert(order_pin_second(5, 5) == :allow)
      assert(order_pin_second(5, 0) == :zero)
      assert(order_pin_second(5, 9) == :deny)
    }
  }

  describe("a row selected after an earlier row fails binds its own variables") {
    # The pattern compiler bound a stripped column's variable for the FIRST
    # row only, so a row selected after an earlier row failed a later column
    # lost its own bindings (and did not compile).
    test("a later row's first-column binding survives the earlier row's literal") {
      assert(later_row_first_column(7, 1) == 7)
      assert(later_row_first_column(7, 2) == 9)
    }

    test("a later row's binding survives a literal switch on its own column") {
      assert(later_row_second_column(3, 1) == 103)
      assert(later_row_second_column(3, 5) == 8)
    }

    test("a later function clause keeps its own bindings") {
      assert(later_clause({7, 1}) == 7)
      assert(later_clause({7, 2}) == 9)
    }
  }

  describe("pin as a map-pattern value (P0-07 INV-6)") {
    # A pin in map-value position compares the value at the key against
    # the resolved lexical binding. Compile-red pre-fix (DEFECT-B).
    test("a map whose value equals the pin is allowed") {
      assert(map_pin(7, %{a: 7}) == :allow)
    }

    test("a map whose value differs from the pin is denied") {
      assert(map_pin(7, %{a: 8}) == :deny)
    }

    test("a map missing the key is denied") {
      assert(map_pin(7, %{b: 7}) == :deny)
    }
  }

  describe("assignment equality (P0-07 #430)") {
    # A repeated name inside a destructuring assignment is a MATCH
    # obligation between the two positions, enforced at runtime — not a
    # silent rebinding. (A lexical pin in assignment-LHS position does
    # not parse today; the surface fails closed at the parser.)
    test("a repeated assignment element bound to equal values succeeds") {
      assert(assign_dup({4, 4}) == 4)
    }
  }

  describe("row-local unification (P0-07 INV-3 regression guard)") {
    # A repeated name within ONE row is an equality constraint between
    # two positions of that row — a mechanism DISTINCT from a lexical
    # pin, and green today. The fix must keep it green while splitting
    # the two mechanisms apart.
    test("a tuple with equal elements unifies") {
      assert(unify_tuple({4, 4}) == :equal)
    }

    test("a tuple with distinct elements does not unify") {
      assert(unify_tuple({4, 5}) == :distinct)
    }

    test("repeated function-head parameters unify on equal arguments") {
      assert(head_unify(4, 4) == :equal)
    }

    test("repeated function-head parameters reject distinct arguments") {
      assert(head_unify(4, 5) == :distinct)
    }
  }

  describe("a case guard reads its parameter, not the scrutinee (P0-07 CD-08)") {
    # A case expression numbers its scrutinees from zero, and a guard
    # expression numbers its parameters from zero. Resolving a guard's
    # parameter reference against the scrutinee numbering first makes a
    # guard silently read the value being matched instead of the value it
    # names. Every assertion below is the exact inverse of the answer the
    # guard produced before the two numberings were separated.
    test("the case scrutinee does not shadow the first parameter") {
      assert(bool_gate(true, false) == :yes)
    }

    test("the case scrutinee does not shadow the first parameter, inverted") {
      assert(bool_gate(false, true) == :no)
    }

    # Destructuring the scrutinee mints further scrutinee numbers, so the
    # collision is not confined to the first parameter.
    test("a destructured element does not shadow the second parameter") {
      assert(tuple_gate(0, true, {false, 7}) == :yes)
    }

    test("a destructured element does not shadow the second parameter, inverted") {
      assert(tuple_gate(0, false, {true, 7}) == :no)
    }
  }

  describe("a pin over an aggregate compares contents (P0-07 R2-F2)") {
    # The guard the pattern compiler emits carried no type, so it lowered
    # to a raw machine `==`. For a list-typed pin that compared the cell
    # POINTER: a caller supplying an equal-but-distinct list was ALLOWED
    # past a denylist and REJECTED by an allowlist. The comparison must be
    # the same one a written `==` performs.
    test("an equal-but-distinct list is denied by a denylist") {
      assert(list_denylist([1, 2], [1, 2]) == :deny)
    }

    test("a distinct list is allowed past a denylist") {
      assert(list_denylist([1, 2], [3, 4]) == :allow)
    }

    test("an equal-but-distinct list is allowed by an allowlist") {
      assert(list_allowlist([1, 2], [1, 2]) == :allow)
    }

    test("a distinct list is denied by an allowlist") {
      assert(list_allowlist([1, 2], [3, 4]) == :deny)
    }
  }

  describe("a pin over a String or tuple compiles and compares (P0-07 R2-F6)") {
    # A String-typed pin is the most common authorization shape in the
    # language, and it did not compile at all: the untyped guard reached
    # the backend as a machine `==` over a slice, and the refusal arrived
    # as an UNLOCATED error naming a generated file in a cache directory.
    # It failed closed, but it drove the developer to hand-roll the
    # comparison and lose the guarantee.
    test("an equal token is allowed") {
      assert(string_pin("secret", "secret") == :allow)
    }

    test("an unequal token is denied") {
      assert(string_pin("secret", "guess") == :deny)
    }

    test("an equal-but-distinct tuple is allowed") {
      assert(tuple_pin({1, 2}, {1, 2}) == :allow)
    }

    test("an unequal tuple is denied") {
      assert(tuple_pin({1, 2}, {3, 4}) == :deny)
    }
  }

  describe("a repeated bind over an aggregate compares contents (P0-07 R2-F2)") {
    # A repeated name and a lexical pin lower through the same guard, so
    # the identity comparison reached both. `{x, x}` over two equal lists
    # answered `:different`.
    test("two equal-but-distinct lists unify") {
      assert(list_unify([1, 2], [1, 2]) == :same)
    }

    test("two distinct lists do not unify") {
      assert(list_unify([1, 2], [3, 4]) == :different)
    }

    test("two equal strings unify") {
      assert(string_unify("a", "a") == :same)
    }

    test("two distinct strings do not unify") {
      assert(string_unify("a", "b") == :different)
    }

    # A heterogeneous map promotes its values to Term. Repeating the outer
    # map binding then reaches Term equality for the independently allocated
    # aggregate value rather than comparing the aggregate cell pointers.
    test("two equal maps with boxed list values unify") {
      left = %{payload: [1, 2], marker: 0}
      right = %{payload: [1, 2], marker: 0}

      result = case {left, right} {
        {same, same} -> :same
        _ -> :different
      }

      assert(result == :same)
    }

    test("distinct boxed list values do not unify") {
      left = %{payload: [1, 2], marker: 0}
      right = %{payload: [1, 3], marker: 0}

      result = case {left, right} {
        {same, same} -> :same
        _ -> :different
      }

      assert(result == :different)
    }

    test("two equal maps with boxed map values unify") {
      left = %{payload: %{ok: true}, marker: 0}
      right = %{payload: %{ok: true}, marker: 0}

      result = case {left, right} {
        {same, same} -> :same
        _ -> :different
      }

      assert(result == :same)
    }

    test("distinct boxed map values do not unify") {
      left = %{payload: %{ok: true}, marker: 0}
      right = %{payload: %{ok: false}, marker: 0}

      result = case {left, right} {
        {same, same} -> :same
        _ -> :different
      }

      assert(result == :different)
    }
  }

  describe("erased union equality follows member semantics (P0-07 R3-F1)") {
    # `[i64] | Atom` uses general-union storage. Equality must still be
    # derived from the semantic member TypeIds, never from the erased slot.
    # Both authorization polarities and every equality-producing surface are
    # covered because a storage comparison fails open in only one polarity.
    test("an equal-but-distinct union list is denied by a denylist") {
      assert(union_list_denylist([1, 2], [1, 2]) == :deny)
    }

    test("a distinct union list is allowed past a denylist") {
      assert(union_list_denylist([1, 2], [3, 4]) == :allow)
    }

    test("an equal-but-distinct union list is allowed by an allowlist") {
      assert(union_list_allowlist([1, 2], [1, 2]) == :allow)
    }

    test("a distinct union list is denied by an allowlist") {
      assert(union_list_allowlist([1, 2], [3, 4]) == :deny)
    }

    test("written equality denies an equal-but-distinct union list") {
      assert(union_list_equality_denylist([1, 2], [1, 2]) == :deny)
    }

    test("written equality allows a distinct union list") {
      assert(union_list_equality_denylist([1, 2], [3, 4]) == :allow)
    }

    test("two equal-but-distinct union lists unify") {
      assert(union_list_unify([1, 2], [1, 2]) == :same)
    }

    test("two distinct union lists do not unify") {
      assert(union_list_unify([1, 2], [3, 4]) == :different)
    }

    test("a different union member is allowed past a denylist") {
      assert(union_list_denylist([1, 2], :other) == :allow)
    }

    test("a different union member is denied by an allowlist") {
      assert(union_list_allowlist([1, 2], :other) == :deny)
    }

    test("written equality rejects a different union member") {
      assert(union_list_equality_denylist([1, 2], :other) == :allow)
    }

    test("different union members do not unify") {
      assert(union_list_unify([1, 2], :other) == :different)
    }

    test("the bare-list denylist remains a structural control") {
      assert(list_denylist([1, 2], [1, 2]) == :deny)
    }

    test("the bare-list denylist allows a distinct list") {
      assert(list_denylist([1, 2], [3, 4]) == :allow)
    }

    test("the bare-list repeated binding remains a structural control") {
      assert(list_unify([1, 2], [1, 2]) == :same)
    }
  }

  describe("an arm guard compares aggregates by content (CD-09)") {
    # A written arm guard — `case supplied { token if token == expected -> }`
    # — is the canonical authorization shape in this family of languages,
    # and it did not perform the comparison the same `==` performs outside
    # a guard. Guard lowering carried its own copy of binary lowering that
    # emitted a machine `==` unconditionally, so a list or map operand
    # compared the CELL POINTER. Two equal-but-distinct values answered
    # "not equal" with no diagnostic at all, inverting a guarded allowlist
    # into a total denial and a guarded denylist into a total bypass. A
    # tuple operand did not compile, and the refusal arrived unlocated.
    test("an equal-but-distinct list satisfies an equality guard") {
      assert(list_guard([1, 2], [1, 2]) == :same)
    }

    test("a distinct list does not satisfy an equality guard") {
      assert(list_guard([1, 2], [3, 4]) == :different)
    }

    test("an equal-but-distinct map satisfies an equality guard") {
      assert(map_guard(%{a: 1}, %{a: 1}) == :same)
    }

    test("an equal-but-distinct tuple satisfies an equality guard") {
      assert(tuple_guard({1, 2}, {1, 2}) == :same)
    }

    test("equal nested lists satisfy an equality guard") {
      assert(nested_guard([[1], [2]], [[1], [2]]) == :same)
    }

    test("equal strings satisfy an equality guard") {
      assert(string_guard("secret", "secret") == :same)
    }

    test("an inequality guard is the negation of an equality guard") {
      assert(list_neq_guard([1, 2], [1, 2]) == :same)
    }
  }

  describe("a refutable constructor payload matches (P0-07 R2-F7)") {
    # A union-variant arm whose body needs a conditional never took that
    # conditional: control fell through to the trailing arm no matter
    # what the payload held. Every constructor pattern already in the
    # suite binds its payload irrefutably, which emits no conditional at
    # all, so nothing caught this.
    #
    # These allowlist cells fail CLOSED, which is broken but safe. The
    # denylist block below is the same defect and it fails OPEN.
    test("an irrefutable bind payload still matches") {
      assert(payload_bind(7) == :allow)
    }

    test("a matching literal payload is allowed") {
      assert(payload_literal_allowlist(7) == :allow)
    }

    test("a non-matching literal payload is denied") {
      assert(payload_literal_allowlist(9) == :deny)
    }

    test("an equal pinned payload is allowed") {
      assert(payload_pin_allowlist(7, 7) == :allow)
    }

    test("an unequal pinned payload is denied") {
      assert(payload_pin_allowlist(7, 9) == :deny)
    }
  }

  describe("a denylist keyed on a constructor payload denies (P0-07 R2-F7)") {
    # The same two shapes in the opposite polarity. Here the
    # fall-through hands the banned principal the `_ -> :allow` arm, so
    # the gate admits exactly whom it was written to exclude. Both
    # "unbanned principal is allowed" cells pass vacuously, so a suite
    # written only in this polarity reads green while the gate is
    # bypassed.
    test("a pinned banned payload is denied") {
      assert(payload_pin_denylist(1, 1) == :deny)
    }

    test("an unbanned payload passes a pinned denylist") {
      assert(payload_pin_denylist(1, 2) == :allow)
    }

    test("a literal banned payload is denied") {
      assert(payload_literal_denylist(1) == :deny)
    }

    test("an unbanned payload passes a literal denylist") {
      assert(payload_literal_denylist(2) == :allow)
    }
  }

  describe("any conditional inside a union arm runs (P0-07 R2-F7)") {
    # The two blocks above were written when the defect looked like a
    # payload-refutability bug. It is not. A GUARD is not a payload
    # pattern, and a guard inside a union arm is dropped identically --
    # which is what proves the variable is the arm body's conditional
    # control flow, not the payload.
    #
    # The remaining cells fix the other candidate variables in turn:
    # payload type, the presence of a wildcard row, and nesting depth.
    test("a guard inside a union arm discriminates") {
      assert(guard_in_arm(7) == :seven)
    }

    test("a guard inside a union arm rejects") {
      assert(guard_in_arm(9) == :other)
    }

    test("an atom payload literal is not special") {
      assert(atom_payload(:yes) == :hit)
    }

    test("a string payload literal is not special") {
      assert(string_payload("yes") == :hit)
    }

    test("no wildcard row is needed to lose the arm") {
      assert(no_wildcard_row(7) == :seven)
    }

    test("a union nested inside a tuple loses it too") {
      assert(union_in_tuple(7) == :hit)
    }

    test("a stdlib Option is not special either") {
      assert(option_payload(7) == :seven)
    }

    test("an irrefutable bind emits no conditional and is the control") {
      assert(two_variants_bind(7) == 7)
    }
  }

  # ---- P0-07 fixtures ----

  # The canonical outer-scope pin: `expected` is a trusted outer
  # parameter; `supplied` is attacker-controlled.
  fn authorize(expected :: i64, supplied :: i64) -> Atom {
    case supplied {
      ^expected -> :allow
      _ -> :deny
    }
  }

  # The pinned binding is a local of the enclosing body, not a parameter.
  fn authorize_local(supplied :: i64) -> Atom {
    expected = 42
    case supplied {
      ^expected -> :allow
      _ -> :deny
    }
  }

  # DEFECT-A: the later row binds the SAME NAME the pin spells. The pin
  # must keep naming the outer parameter; the later row's bind is an
  # independent row-local name.
  fn authorize_shadowed(expected :: i64, supplied :: i64) -> Atom {
    case supplied {
      ^expected -> :allow
      expected -> :deny
    }
  }

  # INV-4: row 1's equality can pass while its guard fails; row 2 must
  # then discharge its OWN equality.
  fn guarded_pin(expected :: i64, other :: i64, supplied :: i64) -> Atom {
    case supplied {
      ^expected if expected > 100 -> :first
      ^other -> :second
      _ -> :deny
    }
  }

  # INV-4 (literal successor, R2-F3): row 1's pin equality PASSES and its
  # guard then fails. The LITERAL row sitting between the pinned row and
  # the wildcard must still be tried. A guard-failure continuation built
  # from only the pinned and wildcard rows drops it and reports :neither.
  fn guarded_pin_literal(expected :: i64, supplied :: i64) -> Atom {
    case supplied {
      ^expected if expected > 100 -> :first
      5 -> :second
      _ -> :neither
    }
  }

  # INV-4 (constructor successor, R2-F3): the same shape as
  # guarded_pin_literal, except the row between the pinned row and the
  # wildcard is a CONSTRUCTOR. Reaching it takes more than carrying the
  # row into the guard-failure continuation -- its payload successor has
  # to be built too. The answer is the payload binding itself, so a
  # continuation that keeps the row but drops its successor cannot
  # produce the expected value by accident.
  fn guarded_pin_constructor(expected :: {i64, i64}, limit :: i64, supplied :: {i64, i64}) -> i64 {
    case supplied {
      ^expected if limit > 100 -> 1
      {9, second} -> second
      _ -> 0
    }
  }

  # The pinned value is a LIST, so the synthesized equality compares two
  # heap aggregates instead of two scalars, and the row that follows it
  # decomposes the same scrutinee the equality constrains as a whole.
  fn guarded_pin_list(expected :: [i64], limit :: i64, supplied :: [i64]) -> Atom {
    case supplied {
      ^expected if limit > 100 -> :first
      [9 | _rest] -> :second
      _ -> :neither
    }
  }

  # An equality-constrained occurrence constrains the WHOLE scrutinee, so
  # it cannot be carried through a rule that decomposes that scrutinee
  # into sub-columns: the decomposed matrix has no column left to hold
  # it. Each pair below puts such a row on the far side of a decomposing
  # rule -- tuple, map, and list-cons -- in both orders, so a decision
  # tree that discharges the equality only when it happens to come first
  # cannot pass them.
  fn tuple_then_pin(expected :: {i64, i64}, supplied :: {i64, i64}) -> Atom {
    case supplied {
      {9, _second} -> :decomposed
      ^expected -> :pinned
      _ -> :neither
    }
  }

  fn map_then_pin(expected :: %{Atom => i64}, supplied :: %{Atom => i64}) -> Atom {
    case supplied {
      %{a: 9} -> :decomposed
      ^expected -> :pinned
      _ -> :neither
    }
  }

  fn cons_then_pin(expected :: [i64], supplied :: [i64]) -> Atom {
    case supplied {
      [9 | _rest] -> :decomposed
      ^expected -> :pinned
      _ -> :neither
    }
  }

  fn pin_then_cons(expected :: [i64], supplied :: [i64]) -> Atom {
    case supplied {
      ^expected -> :pinned
      [9 | _rest] -> :decomposed
      _ -> :neither
    }
  }

  # The two rules that do NOT decompose -- the literal and atom switches
  # -- already leave a non-matching row's column intact in their default
  # arm, so they must keep answering correctly once the decomposing rules
  # are fixed. These pin the exemption rather than the defect.
  fn literal_then_pin(expected :: i64, supplied :: i64) -> Atom {
    case supplied {
      9 -> :decomposed
      ^expected -> :pinned
      _ -> :neither
    }
  }

  fn atom_then_pin(expected :: Atom, supplied :: Atom) -> Atom {
    case supplied {
      :red -> :decomposed
      ^expected -> :pinned
      _ -> :neither
    }
  }

  # Same-clause function-head pin (the shape that already works today).
  fn pair_gate(expected :: i64, [^expected] :: [i64]) -> Atom {
    :match
  }

  fn pair_gate(_ :: i64, _ :: [i64]) -> Atom {
    :miss
  }

  # Nested matrix: the inner case re-scrutinizes the same value under a
  # fresh matrix; the pin names the outer parameter across the nesting.
  fn nested_pin(expected :: i64, supplied :: i64) -> Atom {
    case supplied {
      0 -> :zero
      _ ->
        case supplied {
          ^expected -> :allow
          _ -> :deny
        }
    }
  }

  # INV-7 pair: identical semantics with the pin row in either relative
  # position among non-overlapping rows.
  fn order_pin_first(expected :: i64, supplied :: i64) -> Atom {
    case supplied {
      ^expected -> :allow
      0 -> :zero
      _ -> :deny
    }
  }

  fn assign_dup(pair :: {i64, i64}) -> i64 {
    {x, x} = pair
    x
  }

  fn order_pin_second(expected :: i64, supplied :: i64) -> Atom {
    case supplied {
      0 -> :zero
      ^expected -> :allow
      _ -> :deny
    }
  }

  # INV-6 (map half): a pin in map-value position.
  fn map_pin(expected :: i64, m :: %{Atom => i64}) -> Atom {
    case m {
      %{a: ^expected} -> :allow
      _ -> :deny
    }
  }

  # INV-3 regression guards: row-local unification, both shapes that
  # currently lower through the same HIR node kind as lexical pins.
  fn unify_tuple(pair :: {i64, i64}) -> Atom {
    case pair {
      {x, x} -> :equal
      _ -> :distinct
    }
  }

  fn head_unify(x :: i64, x :: i64) -> Atom {
    :equal
  }

  fn head_unify(_ :: i64, _ :: i64) -> Atom {
    :distinct
  }

  # CD-08 fixtures. `flag` is the value the guard names; the case
  # scrutinee is deliberately the same type so a misresolution produces a
  # wrong answer instead of a type error.
  fn bool_gate(flag :: Bool, supplied :: Bool) -> Atom {
    case supplied {
      x if flag -> :yes
      _ -> :no
    }
  }

  # `pad` pushes `flag` to the second parameter, and destructuring the
  # scrutinee mints the scrutinee number that would collide with it.
  fn tuple_gate(pad :: i64, flag :: Bool, pair :: {Bool, i64}) -> Atom {
    case pair {
      {a, b} if flag -> :yes
      _ -> :no
    }
  }

  # R2-F2 / R2-F6 fixtures. Both polarities are covered because an
  # identity comparison inverts a denylist and an allowlist in opposite
  # directions, and only one of the two looks like a bypass.
  fn list_denylist(blocked :: [i64], supplied :: [i64]) -> Atom {
    case supplied {
      ^blocked -> :deny
      _ -> :allow
    }
  }

  fn list_allowlist(permitted :: [i64], supplied :: [i64]) -> Atom {
    case supplied {
      ^permitted -> :allow
      _ -> :deny
    }
  }

  # R3-F1 fixtures. The union annotation is the only semantic variable from
  # the bare-list controls above; it must not change content equality into
  # erased-slot identity.
  fn union_list_denylist(blocked :: [i64] | Atom, supplied :: [i64] | Atom) -> Atom {
    case supplied {
      ^blocked -> :deny
      _ -> :allow
    }
  }

  fn union_list_allowlist(permitted :: [i64] | Atom, supplied :: [i64] | Atom) -> Atom {
    case supplied {
      ^permitted -> :allow
      _ -> :deny
    }
  }

  fn union_list_equality_denylist(blocked :: [i64] | Atom, supplied :: [i64] | Atom) -> Atom {
    case supplied == blocked {
      true -> :deny
      _ -> :allow
    }
  }

  fn union_list_unify(left :: [i64] | Atom, right :: [i64] | Atom) -> Atom {
    case {left, right} {
      {same, same} -> :same
      _ -> :different
    }
  }

  fn string_pin(expected :: String, supplied :: String) -> Atom {
    case supplied {
      ^expected -> :allow
      _ -> :deny
    }
  }

  fn tuple_pin(expected :: {i64, i64}, supplied :: {i64, i64}) -> Atom {
    case supplied {
      ^expected -> :allow
      _ -> :deny
    }
  }

  fn list_unify(left :: [i64], right :: [i64]) -> Atom {
    case {left, right} {
      {x, x} -> :same
      _ -> :different
    }
  }

  fn string_unify(left :: String, right :: String) -> Atom {
    case {left, right} {
      {x, x} -> :same
      _ -> :different
    }
  }

  # CD-09 fixtures. The comparison is written by the user in an arm guard
  # rather than synthesized by a pin, so it exercises the guard lowering
  # path directly.
  fn list_guard(left :: [i64], right :: [i64]) -> Atom {
    case left {
      candidate if candidate == right -> :same
      _ -> :different
    }
  }

  fn map_guard(left :: Map(Atom, i64), right :: Map(Atom, i64)) -> Atom {
    case left {
      candidate if candidate == right -> :same
      _ -> :different
    }
  }

  fn tuple_guard(left :: {i64, i64}, right :: {i64, i64}) -> Atom {
    case left {
      candidate if candidate == right -> :same
      _ -> :different
    }
  }

  fn nested_guard(left :: [[i64]], right :: [[i64]]) -> Atom {
    case left {
      candidate if candidate == right -> :same
      _ -> :different
    }
  }

  fn string_guard(left :: String, right :: String) -> Atom {
    case left {
      candidate if candidate == right -> :same
      _ -> :different
    }
  }

  fn list_neq_guard(left :: [i64], right :: [i64]) -> Atom {
    case left {
      candidate if candidate != right -> :different
      _ -> :same
    }
  }

  # R2-F7 fixtures. The payload sub-pattern is the only variable across
  # these five: the bind form is the control, and the literal and pin
  # forms are the refutable cases. The finding originally blamed `with`,
  # but src/macro.zig buildWithSteps lowers a `with` step to exactly
  # this plain `case`, so `with` was never the variable.
  fn wrap_result(value :: i64) -> Result(i64, String) {
    Result(i64, String).Ok(value)
  }

  # The widened R2-F7 fixtures. A local two-variant union keeps these
  # independent of anything stdlib `Result` does.
  pub union Box {
    Held :: i64
    Spare :: i64
  }

  pub union Tagged {
    Named :: Atom
    Worded :: String
  }

  fn wrap_box(value :: i64) -> Box {
    Box.Held(value)
  }

  # A guard, not a payload pattern. Dropped identically.
  fn guard_in_arm(supplied :: i64) -> Atom {
    case wrap_box(supplied) {
      Box.Held(held) if held == 7 -> :seven
      _ -> :other
    }
  }

  fn wrap_named(value :: Atom) -> Tagged {
    Tagged.Named(value)
  }

  fn atom_payload(supplied :: Atom) -> Atom {
    case wrap_named(supplied) {
      Tagged.Named(:yes) -> :hit
      _ -> :miss
    }
  }

  fn wrap_worded(value :: String) -> Tagged {
    Tagged.Worded(value)
  }

  fn string_payload(supplied :: String) -> Atom {
    case wrap_worded(supplied) {
      Tagged.Worded("yes") -> :hit
      _ -> :miss
    }
  }

  # An explicit sibling variant instead of a wildcard row, to rule out
  # the wildcard as the thing swallowing the arm.
  fn no_wildcard_row(supplied :: i64) -> Atom {
    case wrap_box(supplied) {
      Box.Held(7) -> :seven
      Box.Held(_) -> :other
      Box.Spare(_) -> :spare
    }
  }

  # A tuple carries a refutable child correctly on its own, so the tuple
  # is not the variable -- the union inside it is.
  fn union_in_tuple(supplied :: i64) -> Atom {
    case {wrap_box(supplied), 0} {
      {Box.Held(7), _} -> :hit
      _ -> :miss
    }
  }

  fn option_payload(supplied :: i64) -> Atom {
    case Option(i64).Some(supplied) {
      Option.Some(7) -> :seven
      _ -> :other
    }
  }

  # The control: an irrefutable bind in every arm emits no conditional,
  # so there is nothing for the trailing arm to clobber.
  fn two_variants_bind(supplied :: i64) -> i64 {
    case wrap_box(supplied) {
      Box.Held(held) -> held
      Box.Spare(spare) -> spare
    }
  }

  fn payload_bind(supplied :: i64) -> Atom {
    case wrap_result(supplied) {
      Result.Ok(_payload) -> :allow
      _ -> :deny
    }
  }

  fn payload_literal_allowlist(supplied :: i64) -> Atom {
    case wrap_result(supplied) {
      Result.Ok(7) -> :allow
      _ -> :deny
    }
  }

  fn payload_pin_allowlist(expected :: i64, supplied :: i64) -> Atom {
    case wrap_result(supplied) {
      Result.Ok(^expected) -> :allow
      _ -> :deny
    }
  }

  fn payload_pin_denylist(banned :: i64, principal :: i64) -> Atom {
    case wrap_result(principal) {
      Result.Ok(^banned) -> :deny
      _ -> :allow
    }
  }

  fn payload_literal_denylist(principal :: i64) -> Atom {
    case wrap_result(principal) {
      Result.Ok(1) -> :deny
      _ -> :allow
    }
  }

  fn later_row_first_column(left :: i64, right :: i64) -> i64 {
    case {left, right} {
      {first, 1} -> first
      {second, other} -> second + other
    }
  }

  fn later_row_second_column(left :: i64, right :: i64) -> i64 {
    case {left, right} {
      {first, 1} -> first + 100
      {_, other} -> left + other
    }
  }

  fn later_clause({first, 1} :: {i64, i64}) -> i64 {
    first
  }

  fn later_clause({second, other} :: {i64, i64}) -> i64 {
    second + other
  }
}
