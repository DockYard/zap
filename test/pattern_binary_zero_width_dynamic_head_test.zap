pub struct PatternBinaryZeroWidthDynamicHeadTest {
  use Zest.Case

  describe("zero-width integers after dynamic binary function-head segments") {
    test("a direct dynamic byte segment is followed by u0 i0 and the next tail") {
      assert(classify_dynamic_zero_widths("\x02ab\xA5") == :exact)
      assert(classify_dynamic_zero_widths("\x00\xA5") == :exact)
      assert(classify_dynamic_zero_widths("\x02ab\xA4") == :wrong_tail)
    }

    test("dynamic shortage and extra bytes reach fallback clauses") {
      assert(classify_dynamic_zero_widths("\x02ab") == :fallback)
      assert(classify_dynamic_zero_widths("\x03ab\xA5") == :fallback)
      assert(classify_dynamic_zero_widths("\x02ab\xA5\x00") == :fallback)
    }

    test("a declared length larger than the remaining input reaches a fallback clause") {
      # Every row above leaves the body slice exactly satisfiable, so the clause
      # only ever fails on the trailing `u8`. These rows fail on the slice
      # itself: the length byte demands more than the input holds, which is the
      # one read in this feature an attacker controls directly.
      assert(classify_dynamic_zero_widths("\x04ab\xA5") == :fallback)
      assert(classify_dynamic_zero_widths("\xFFab\xA5") == :fallback)
      assert(classify_dynamic_zero_widths("\xFF") == :fallback)
      # 1 + 255 overflows a u8 cursor back to 0, which would read as "fits".
      assert(classify_dynamic_zero_widths("\xFF\xA5") == :fallback)
    }
  }

  fn classify_dynamic_zero_widths(<<length::u8, _body::String-size(length), __unsigned_zero::u0, __unsigned_zero::u0, __signed_zero::i0, __signed_zero::i0, 165::u8>> :: String) -> Atom {
    :exact
  }

  fn classify_dynamic_zero_widths(<<length::u8, _body::String-size(length), __unsigned_zero::u0, __unsigned_zero::u0, __signed_zero::i0, __signed_zero::i0, _tail::u8>> :: String) -> Atom {
    :wrong_tail
  }

  fn classify_dynamic_zero_widths(_data :: String) -> Atom {
    :fallback
  }
}
