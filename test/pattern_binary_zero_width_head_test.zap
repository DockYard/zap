pub struct PatternBinaryZeroWidthHeadTest {
  use Zest.Case

  describe("static zero-width integer binary function clauses") {
    test("u0 and i0 preserve the unaligned cursor after u1") {
      assert(classify_unaligned_zero_widths("\xD5") == :exact)
      assert(classify_unaligned_zero_widths("\xD4") == :wrong_tail)
      assert(classify_unaligned_zero_widths("") == :fallback)
      assert(classify_unaligned_zero_widths("\xD5\x00") == :fallback)
    }

    test("native big and little zero-width segments are identical") {
      assert(matches_all_zero_width_endianness("\xD5"))
      assert(matches_all_zero_width_endianness("\xD4") == false)
    }
  }

  fn classify_unaligned_zero_widths(<<1::u1, 0::u0, 0::i0, 85::u7>> :: String) -> Atom {
    :exact
  }

  fn classify_unaligned_zero_widths(<<_flag::u1, __unsigned_zero::u0, __unsigned_zero::u0, __signed_zero::i0, __signed_zero::i0, _tail::u7>> :: String) -> Atom {
    :wrong_tail
  }

  fn classify_unaligned_zero_widths(_data :: String) -> Atom {
    :fallback
  }

  fn matches_all_zero_width_endianness(<<1::u1, 0::u0-native, 0::i0-native, 0::u0-big, 0::i0-big, 0::u0-little, 0::i0-little, 85::u7>> :: String) -> Bool {
    true
  }

  fn matches_all_zero_width_endianness(_data :: String) -> Bool {
    false
  }
}
