pub struct BinaryGuardPoint {
  value :: i64
}

pub struct BinaryPatternTest {
  use Zest.Case

  describe("binary pattern matching") {
    test("extract first byte from AB") {
      assert(first_byte("AB") == 65)
    }

    test("extract first byte from hello") {
      assert(first_byte("hello") == 104)
    }

    test("default case for empty string") {
      assert(first_byte("") == 0)
    }

    test("skip first byte") {
      assert(skip_first("Hello") == "ello")
    }

    test("skip first byte of short string") {
      assert(skip_first("AB") == "B")
    }

    test("match GET prefix") {
      assert(after_prefix("GET /index") == "/index")
    }

    test("no match for POST") {
      assert(after_prefix("POST /data") == "no match")
    }

    test("parse tag name from simple element") {
      assert(parse_tag_name("<foo>Hello</foo>") == "foo")
    }

    test("parse tag name with attributes") {
      assert(parse_tag_name("<foo bar=\"test\">Hello!</foo>") == "foo")
    }

    test("parse text content") {
      assert(parse_content("<foo>Hello!</foo>") == "Hello!")
    }

    test("parse attribute value") {
      assert(parse_attr_value("<foo bar=\"test\">Hello!</foo>") == "test")
    }
  }

  describe("binary pattern offset advancement") {
    # ir-1--01 / ir-2--02: every segment after the first variable-size
    # segment must read from the correctly-advanced offset. Pre-fix the
    # offset stops advancing once a dynamic segment is seen, so `a` and
    # `b` below alias the same byte (both read the byte right after body).
    test("fixed bytes after a variable-size segment read distinct offsets") {
      # len=2, body="XY", then a=0x41('A'), b=0x42('B')
      assert(after_var("\x02XYAB") == 0x4142)
    }

    test("two fixed bytes after variable segment are not aliased") {
      # len=1, body="Z", a=0x31('1'), b=0x39('9') => distinct
      assert(after_var("\x01Z19") == 0x3139)
    }

    # A second variable-size segment must add its own length too.
    test("second variable-size segment advances past the first") {
      # m=1, first="P", n=2, second="QR", tail="!" (rest)
      assert(two_vars("\x01P\x02QR!") == "!")
    }
  }

  describe("binary pattern zero-length slice") {
    # ir-1--03: an explicit zero-length slice must bind "" (empty), NOT
    # the entire rest of the buffer. Pre-fix length 0 is the "rest"
    # sentinel so body captures everything after the length byte.
    test("size(0) binds an empty slice, not the rest") {
      assert(zero_body("\x00ABC") == "")
    }

    test("zero-length body via length variable binds empty") {
      # len=0 => body is "", rest captures "ABC"
      assert(zero_len_rest("\x00ABC") == "ABC")
    }
  }

  describe("binary pattern match failure") {
    # ir-1--02: a function-head binary clause whose length/prefix check
    # FAILS must fall through to the next clause, never bind zeroed/garbage
    # values. Pre-fix the single-clause path discards the checks and binds
    # zeros, so a too-short / wrong-prefix input still "matches".
    test("too-short input falls through to the catch-all clause") {
      # head needs >= 3 bytes; "A" is too short => fallback clause
      assert(need_three("A") == -1)
    }

    test("sufficient input matches the binary clause") {
      assert(need_three("ABC") == 0x41)
    }

    test("wrong prefix falls through, correct prefix matches") {
      assert(http_method("PUT /x") == "other")
      assert(http_method("GET /x") == "get")
    }
  }

  describe("binary pattern bit then byte-aligned reads") {
    # ir-1--01: float/string reads after a sub-byte segment must flush the
    # pending bit offset to the next byte boundary before reading. Pre-fix
    # only the integer arm flushes, so a String after a u4/u4 byte reads
    # from the wrong (un-flushed) offset.
    test("string after two nibbles reads from the flushed byte boundary") {
      # byte0 = 0x12 => hi nibble 1, lo nibble 2; rest = "ok"
      assert(nibbles_then_rest("\x12ok") == "ok")
    }

    test("sized string after a bit flag reads the correct bytes") {
      # byte0 flags (1 bit used) flushes to byte 1; then 2-byte slice "hi"
      assert(flag_then_str("\x80hi") == "hi")
    }
  }

  # ============================================================
  # P0-07 — lexical pins inside binary segments (DEFECT-C / INV-6)
  #
  # A pin in a binary segment must compare the extracted segment value
  # against the exact resolved outer binding. Pre-fix the HIR collector
  # records only `.bind` segment patterns, the IR creates no extraction
  # local for `.pin`, and no binary lowering path emits a comparison.
  # The pin becomes a width-advancing skip that matches ANY first byte.
  # ============================================================

  describe("binary-segment pins preserve lexical identity (P0-07)") {
    test("a first byte equal to the pin matches") {
      assert(pinned_first_byte(65, "AB") == :allow)
    }

    test("a first byte different from the pin falls through") {
      # Pre-fix red: expected=66, input first byte='A' (65), but the
      # dropped pin selects :allow.
      assert(pinned_first_byte(66, "AB") == :deny)
    }

    test("an empty binary fails the structural shape") {
      assert(pinned_first_byte(65, "") == :deny)
    }
  }

  # ============================================================
  # P0-07 - a pin whose position depends on an earlier segment
  #
  # Pin comparisons run at CONDITION time, before the guarded body,
  # so that a failed equality falls through to the next arm. Only
  # segments feeding a repeated bind are extracted at condition time,
  # so a `size(name)` reference resolves to the name's canonical
  # binding local while condition-time code has assigned nothing to
  # it: the offset arithmetic reads an undefined local and ZIR
  # emission fails with no source location.
  # ============================================================

  describe("a binary pin can follow a variable-size segment (P0-07)") {
    test("an equal byte at the computed position matches") {
      assert(pinned_after_variable_size(65, "\x02XYA") == :allow)
    }

    test("a different byte at the computed position falls through") {
      assert(pinned_after_variable_size(66, "\x02XYA") == :deny)
    }

    test("the size value shifts the pin to its true position") {
      # A one-byte body puts the pinned byte at index 2, not index 3.
      assert(pinned_after_variable_size(65, "\x01XA") == :allow)
      assert(pinned_after_variable_size(88, "\x01XA") == :deny)
    }
  }

  # ============================================================
  # P0-07 - a pin in a function-head binary parameter
  #
  # A parameter pattern may pin an EARLIER parameter of the same
  # clause. The pin's comparison value is resolved once, when the
  # pattern is compiled, from the canonical binding's storage, so the
  # clause must publish each parameter's identity as that parameter is
  # compiled rather than after the whole head is. Parameter N reaches
  # parameters 0..N-1 only: never itself, never one to its right.
  # ============================================================

  describe("a function-head binary segment can pin an earlier parameter (P0-07)") {
    test("a first byte equal to the pinned parameter matches the clause") {
      assert(head_pin_classify(65, "AB") == :allow)
    }

    test("a first byte different from the pinned parameter falls through") {
      assert(head_pin_classify(66, "AB") == :deny)
    }

    test("an empty binary fails the structural shape") {
      assert(head_pin_classify(65, "") == :deny)
    }

    test("the pin tracks the argument, not the first clause's shape") {
      assert(head_pin_classify(104, "hello") == :allow)
      assert(head_pin_classify(65, "hello") == :deny)
    }
  }

  # ============================================================
  # P0-07 - a slice-typed binary segment compared by CONTENT
  #
  # A pinned or repeated segment whose type is `String` holds bytes,
  # not a number. Deciding it needs a length-then-bytes comparison of
  # the two slices; a numeric compare of whatever the two slices are
  # represented by would decide identity, not equality.
  # ============================================================

  describe("a slice-typed binary segment is compared by content (P0-07)") {
    test("a prefix equal to the pinned string matches the arm") {
      assert(prefix_pin("AB", "ABCD") == :allow)
    }

    test("a prefix different from the pinned string falls through") {
      assert(prefix_pin("AB", "XYCD") == :deny)
    }

    test("equal content built separately still matches") {
      # Neither slice is the other: `expected` is assembled at runtime
      # and `data` is a literal, so a representation compare decides
      # :deny here while a content compare decides :allow.
      assert(prefix_pin("A" <> "B", "ABCD") == :allow)
    }

    test("a pinned string longer than the segment never matches") {
      # The segment is exactly two bytes wide, so a three-byte pinned
      # value cannot equal it. A comparison that only checked the
      # leading bytes would wrongly allow this.
      assert(prefix_pin("ABC", "ABCD") == :deny)
    }

    test("a pinned string shorter than the segment never matches") {
      assert(prefix_pin("A", "ABCD") == :deny)
    }

    test("a binary too short for the segment fails the structural shape") {
      assert(prefix_pin("AB", "A") == :deny)
    }

    test("a repeated slice segment must match its earlier occurrence") {
      assert(repeated_prefix("ABABzz") == :allow)
      assert(repeated_prefix("ABCDzz") == :deny)
    }
  }

  # ============================================================
  # P0-07 — guarded binary rows preserve source-order successors (R3-F2)
  #
  # A binary row that passes its structural check but fails its guard must
  # resume at the next source row. The binary matrix compiler previously
  # built the matched row's guard-failure continuation from wildcards only,
  # dropping later binary and literal rows. The non-binary cases below are
  # controls for the shared source-order residual-row contract.
  # ============================================================

  describe("guarded binary rows preserve source-order successors (P0-07 R3-F2)") {
    test("a failed binary case guard reaches the next binary row") {
      assert(guarded_binary_case(0, "AB") == 2)
      assert(guarded_binary_case(200, "AB") == 1)
    }

    test("a failed binary case guard reaches the next string literal row") {
      assert(guarded_binary_literal_case(0, "AB") == 2)
      assert(guarded_binary_literal_case(200, "AB") == 1)
    }

    test("a wildcard remains the terminal binary successor") {
      assert(guarded_binary_wildcard_case(0, "AB") == 3)
      assert(guarded_binary_wildcard_case(200, "AB") == 1)
    }

    test("a scalar pin guard reaches its pinned successor") {
      assert(guarded_scalar_pin_case(65, 65, 0, 65) == 2)
      assert(guarded_scalar_pin_case(65, 65, 200, 65) == 1)
    }

    test("a tuple guard reaches the next tuple row") {
      assert(guarded_tuple_case(0, {65, 66}) == 2)
      assert(guarded_tuple_case(200, {65, 66}) == 1)
    }

    test("a fixed-list guard reaches the next fixed-list row") {
      assert(guarded_list_case(0, [65, 66]) == 2)
      assert(guarded_list_case(200, [65, 66]) == 1)
    }

    test("a cons guard reaches the next cons row") {
      assert(guarded_cons_case(0, [65, 66]) == 2)
      assert(guarded_cons_case(200, [65, 66]) == 1)
    }

    test("a map guard reaches the next map row") {
      assert(guarded_map_case(0, %{tag: 65}) == 2)
      assert(guarded_map_case(200, %{tag: 65}) == 1)
    }

    test("a struct guard reaches the next struct row") {
      assert(guarded_struct_case(0, %BinaryGuardPoint{value: 65}) == 2)
      assert(guarded_struct_case(200, %BinaryGuardPoint{value: 65}) == 1)
    }

    test("a failed binary function-head guard reaches the next binary clause") {
      assert(guarded_binary_head(0, "AB") == 2)
      assert(guarded_binary_head(200, "AB") == 1)
      assert(guarded_binary_head(0, "XB") == 3)
    }

    test("a failed pinned-binary head guard reaches the next binary clause") {
      assert(guarded_pinned_binary_head(65, 0, "AB") == 2)
      assert(guarded_pinned_binary_head(65, 200, "AB") == 1)
      assert(guarded_pinned_binary_head(66, 200, "AB") == 2)
      assert(guarded_pinned_binary_head(66, 200, "XB") == 3)
    }

    test("a binary function-head guard can read a bound segment") {
      assert(guarded_bound_binary_head("AB") == 1)
      assert(guarded_bound_binary_head("XB") == 2)
    }
  }

  # --- Guard-continuation helpers (P0-07 R3-F2) ---

  fn guarded_binary_case(limit :: i64, data :: String) -> i64 {
    case data {
      <<65::u8, _rest::String>> if limit > 100 -> 1
      <<65::u8, _other::String>> -> 2
      _ -> 3
    }
  }

  fn guarded_binary_literal_case(limit :: i64, data :: String) -> i64 {
    case data {
      <<65::u8, _rest::String>> if limit > 100 -> 1
      "AB" -> 2
      _ -> 3
    }
  }

  fn guarded_binary_wildcard_case(limit :: i64, data :: String) -> i64 {
    case data {
      <<65::u8, _rest::String>> if limit > 100 -> 1
      _ -> 3
    }
  }

  fn guarded_scalar_pin_case(expected :: i64, successor :: i64, limit :: i64, supplied :: i64) -> i64 {
    case supplied {
      ^expected if limit > 100 -> 1
      ^successor -> 2
      _ -> 3
    }
  }

  fn guarded_tuple_case(limit :: i64, pair :: {i64, i64}) -> i64 {
    case pair {
      {65, _right} if limit > 100 -> 1
      {65, _other} -> 2
      _ -> 3
    }
  }

  fn guarded_list_case(limit :: i64, values :: [i64]) -> i64 {
    case values {
      [65, _right] if limit > 100 -> 1
      [65, _other] -> 2
      _ -> 3
    }
  }

  fn guarded_cons_case(limit :: i64, values :: [i64]) -> i64 {
    case values {
      [65 | _rest] if limit > 100 -> 1
      [65 | _other] -> 2
      _ -> 3
    }
  }

  fn guarded_map_case(limit :: i64, values :: %{Atom => i64}) -> i64 {
    case values {
      %{tag: 65} if limit > 100 -> 1
      %{tag: 65} -> 2
      _ -> 3
    }
  }

  fn guarded_struct_case(limit :: i64, point :: BinaryGuardPoint) -> i64 {
    case point {
      %BinaryGuardPoint{value: 65} if limit > 100 -> 1
      %BinaryGuardPoint{value: 65} -> 2
      _ -> 3
    }
  }

  fn guarded_binary_head(limit :: i64, <<65::u8, _rest::String>> :: String) -> i64 if limit > 100 {
    1
  }

  fn guarded_binary_head(_limit :: i64, <<65::u8, _other::String>> :: String) -> i64 {
    2
  }

  fn guarded_binary_head(_limit :: i64, _data :: String) -> i64 {
    3
  }

  fn guarded_pinned_binary_head(expected :: i64, limit :: i64, <<^expected::u8, _rest::String>> :: String) -> i64 if limit > 100 {
    1
  }

  fn guarded_pinned_binary_head(_expected :: i64, _limit :: i64, <<65::u8, _other::String>> :: String) -> i64 {
    2
  }

  fn guarded_pinned_binary_head(_expected :: i64, _limit :: i64, _data :: String) -> i64 {
    3
  }

  fn guarded_bound_binary_head(<<first::u8, _rest::String>> :: String) -> i64 if first == 65 {
    1
  }

  fn guarded_bound_binary_head(<<_first::u8, _rest::String>> :: String) -> i64 {
    2
  }

  # --- Binary pattern helpers ---

  # P0-07 shape C: the pinned segment is slice-typed, so deciding it is
  # a content comparison of two byte ranges.
  fn prefix_pin(expected :: String, data :: String) -> Atom {
    case data {
      <<^expected::String-size(2), _rest::String>> -> :allow
      _ -> :deny
    }
  }

  # The same content comparison, reached through a repeated name rather
  # than a pin: the second `pair` must equal the first.
  fn repeated_prefix(data :: String) -> Atom {
    case data {
      <<pair::String-size(2), pair::String-size(2), _rest::String>> -> :allow
      _ -> :deny
    }
  }

  # P0-07 shape B: the pin names `expected`, an earlier parameter of the
  # same clause. Its comparison value is that parameter's argument.
  fn head_pin_classify(expected :: i64, <<^expected::u8, _rest::String>> :: String) -> Atom {
    :allow
  }

  fn head_pin_classify(_expected :: i64, _data :: String) -> Atom {
    :deny
  }

  # P0-07 shape A: the pin sits AFTER a variable-size segment, so its
  # byte offset is a runtime value derived from `len`. Both the pin
  # comparison and the offset arithmetic must see the same `len`.
  fn pinned_after_variable_size(expected :: i64, data :: String) -> Atom {
    case data {
      <<len::u8, _body::String-size(len), ^expected::u8, _rest::String>> -> :allow
      _ -> :deny
    }
  }

  # P0-07 DEFECT-C: `expected` is a lexical outer parameter. The pin in
  # segment 0 must compare the extracted byte against that value before
  # the arm can select :allow.
  fn pinned_first_byte(expected :: i64, data :: String) -> Atom {
    case data {
      <<^expected, _rest::String>> -> :allow
      _ -> :deny
    }
  }

  fn first_byte(data :: String) -> i64 {
    case data {
      <<a, _rest::String>> -> a
      _ -> 0
    }
  }

  fn skip_first(data :: String) -> String {
    case data {
      <<_, rest::String>> -> rest
      _ -> ""
    }
  }

  fn after_prefix(data :: String) -> String {
    case data {
      <<"GET "::String, path::String>> -> path
      _ -> "no match"
    }
  }

  # --- Markup parser ---
  # Uses binary patterns for prefix matching + String functions for scanning

  fn char_at(input :: String, pos :: i64) -> String {
    String.byte_at(input, pos)
  }

  fn parse_tag_name(input :: String) -> String {
    case input {
      <<"<"::String, rest::String>> -> scan_name(rest, 0)
      _ -> ""
    }
  }

  fn scan_name(input :: String, pos :: i64) -> String {
    ch = char_at(input, pos)
    if ch == "" {
      String.slice(input, 0, pos)
    } else {
      if ch == " " {
        String.slice(input, 0, pos)
      } else {
        if ch == ">" {
          String.slice(input, 0, pos)
        } else {
          scan_name(input, pos + 1)
        }
      }
    }
  }

  fn parse_content(input :: String) -> String {
    case input {
      <<"<"::String, rest::String>> -> find_close(rest, 0)
      _ -> ""
    }
  }

  fn find_close(input :: String, pos :: i64) -> String {
    ch = char_at(input, pos)
    if ch == "" {
      ""
    } else {
      if ch == ">" {
        grab_text(input, pos + 1, pos + 1)
      } else {
        find_close(input, pos + 1)
      }
    }
  }

  fn grab_text(input :: String, start :: i64, pos :: i64) -> String {
    ch = char_at(input, pos)
    if ch == "" {
      String.slice(input, start, pos)
    } else {
      if ch == "<" {
        String.slice(input, start, pos)
      } else {
        grab_text(input, start, pos + 1)
      }
    }
  }

  fn parse_attr_value(input :: String) -> String {
    case input {
      <<"<"::String, rest::String>> -> find_eq(rest, 0)
      _ -> ""
    }
  }

  fn find_eq(input :: String, pos :: i64) -> String {
    ch = char_at(input, pos)
    if ch == "" {
      ""
    } else {
      if ch == "=" {
        grab_quoted(input, pos + 2, pos + 2)
      } else {
        if ch == ">" {
          ""
        } else {
          find_eq(input, pos + 1)
        }
      }
    }
  }

  fn grab_quoted(input :: String, start :: i64, pos :: i64) -> String {
    ch = char_at(input, pos)
    if ch == "" {
      ""
    } else {
      if ch == "\"" {
        String.slice(input, start, pos)
      } else {
        grab_quoted(input, start, pos + 1)
      }
    }
  }

  # --- Offset-advancement helpers (ir-1--01 / ir-2--02) ---

  # <<len, body::String-size(len), a, b>>: a and b must read distinct
  # bytes immediately after the variable-size body, returning a*256 + b.
  # Pre-fix the offset stops advancing after `body`, so `a` and `b` alias
  # the same byte (both read the byte right after `body`).
  fn after_var(data :: String) -> i64 {
    case data {
      <<len::u8, _body::String-size(len), a::u8, b::u8>> -> a * 256 + b
      _ -> -1
    }
  }

  # Two variable-size segments in sequence, followed by a rest segment.
  # The rest must start AFTER both variable segments.
  fn two_vars(data :: String) -> String {
    case data {
      <<m::u8, _first::String-size(m), n::u8, _second::String-size(n), tail::String>> -> tail
      _ -> "no match"
    }
  }

  # --- Zero-length slice helpers (ir-1--03) ---

  # Explicit size(0): body must be "", with the remaining bytes left to the
  # tail. Pre-fix length 0 is the "rest" sentinel so body captures everything.
  fn zero_body(data :: String) -> String {
    case data {
      <<_pad::u8, body::String-size(0), _tail::String>> -> body
      _ -> "no match"
    }
  }

  # Variable length 0: body is empty, rest captures everything after.
  fn zero_len_rest(data :: String) -> String {
    case data {
      <<len::u8, _body::String-size(len), rest::String>> -> rest
      _ -> "no match"
    }
  }

  # --- Match-failure helpers (ir-1--02) ---

  # A binary case arm requiring >= 3 bytes. A shorter input must fall
  # through to the `_` arm, not bind a zeroed first byte.
  fn need_three(data :: String) -> i64 {
    case data {
      <<a::u8, _b::u8, _c::u8>> -> a
      _ -> -1
    }
  }

  # Prefix case arm. A non-"GET " input must fall through to `_`.
  fn http_method(data :: String) -> String {
    case data {
      <<"GET "::String, _path::String>> -> "get"
      _ -> "other"
    }
  }

  # --- Bit-flush helpers (ir-1--01) ---

  # Two nibbles consume one byte; the following String must read from
  # byte 1 (the flushed boundary), not from a stale sub-byte offset.
  fn nibbles_then_rest(data :: String) -> String {
    case data {
      <<_hi::u4, _lo::u4, rest::String>> -> rest
      _ -> "no match"
    }
  }

  # A single bit flag occupies byte 0; the sized String must read from
  # byte 1 after the bit offset is flushed.
  fn flag_then_str(data :: String) -> String {
    case data {
      <<_flag::u1, _pad::u7, s::String-size(2)>> -> s
      _ -> "no match"
    }
  }
}
