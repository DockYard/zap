pub struct PatternBinaryPackedWidthHeadTest {
  use Zest.Case

  describe("packed arbitrary-width integer binary function clauses") {
    test("u1 u8 and u7 consume one contiguous bit stream") {
      assert(classify_u1_u8_u7("\xD2\xB5") == :exact)
      assert(classify_u1_u8_u7("\x52\xB5") == :wrong_value)
      assert(classify_u1_u8_u7("\xD3\xB5") == :wrong_value)
      assert(classify_u1_u8_u7("\xD2\xB4") == :wrong_value)
      assert(classify_u1_u8_u7("\xD2") == :fallback)
      assert(classify_u1_u8_u7("\xD2\xB5\x00") == :fallback)
    }

    test("u3 u10 and u5 preserve packed cursor geometry and ignore final-byte padding") {
      assert(classify_u3_u10_u5("\xAA\xAC\xC0") == :exact)
      assert(classify_u3_u10_u5("\xAA\xAC\xFF") == :exact)
      assert(classify_u3_u10_u5("\x2A\xAC\xC0") == :wrong_value)
      assert(classify_u3_u10_u5("\xBA\xAC\xC0") == :wrong_value)
      assert(classify_u3_u10_u5("\xAA\xAC\x80") == :wrong_value)
      assert(classify_u3_u10_u5("\xAA\xAC") == :fallback)
      assert(classify_u3_u10_u5("\xAA\xAC\xC0\x00") == :fallback)
    }

    test("twelve-bit endianness is relative to an unaligned segment") {
      assert(classify_unaligned_u12_big("\xD5\xE0") == :exact)
      assert(classify_unaligned_u12_big("\xD5\xC0") == :wrong_value)
      assert(classify_unaligned_u12_little("\xD5\xE0") == :exact)
      assert(classify_unaligned_u12_little("\xD5\xC0") == :wrong_value)
      assert(classify_unaligned_i12_big("\xD5\xE0") == :exact)
      assert(classify_unaligned_i12_big("\xD5\xC0") == :wrong_value)
      assert(classify_unaligned_i12_little("\xD5\xE0") == :exact)
      assert(classify_unaligned_i12_little("\xD5\xC0") == :wrong_value)
    }

    test("repeated u13 fields compare independently decoded occurrences") {
      assert(classify_repeated_u13("\x55\xE2\xAF\x00") == :exact)
      assert(classify_repeated_u13("\x55\xE2\xAF\x40") == :unequal)
      assert(classify_repeated_u13("\x55\xE6\xAF\x00") == :unequal)
      assert(classify_repeated_u13("\xD5\xE6\xAF\x00") == :equal)
      assert(classify_repeated_u13("\x55\xE2\xAF") == :fallback)
      assert(classify_repeated_u13("\x55\xE2\xAF\x00\x00") == :fallback)
    }

    test("unaligned twelve-bit frames reject shortage and extra bytes") {
      assert(classify_unaligned_u12_little("\xD5") == :fallback)
      assert(classify_unaligned_u12_little("\xD5\xE0\x00") == :fallback)
    }

    test("native endianness decodes a byte-symmetric value end to end") {
      # `-native` is normalized from the *selected target* at HIR, and here that
      # target is the host running the suite. A byte-symmetric value decodes to
      # the same integer under either endianness, so these rows assert the
      # `-native` path survives HIR -> IR -> CTFE -> ZIR -> runtime on a
      # nonzero-width field without depending on which host runs them. Target
      # authority itself is proven by the HIR four-target matrix; what was
      # missing was any end-to-end exercise of `native` on a field where
      # endianness is meaningful at all.
      assert(classify_native_u16("\xAB\xAB\x55") == :exact)
      assert(classify_native_u16("\xAB\xAC\x55") == :wrong_value)
      assert(classify_native_u16("\xAC\xAB\x55") == :wrong_value)
      assert(classify_native_u16("\xAB\xAB\x54") == :wrong_value)
      assert(classify_native_u16("\xAB\xAB") == :fallback)
      assert(classify_native_u16("\xAB\xAB\x55\x00") == :fallback)
    }
  }

  fn classify_u1_u8_u7(<<1::u1, 165::u8, 53::u7>> :: String) -> Atom {
    :exact
  }

  fn classify_u1_u8_u7(<<_flag::u1, _packed_byte::u8, _tail::u7>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_u1_u8_u7(_data :: String) -> Atom {
    :fallback
  }

  fn classify_u3_u10_u5(<<5::u3, 341::u10, 19::u5>> :: String) -> Atom {
    :exact
  }

  fn classify_u3_u10_u5(<<_first::u3, _middle::u10, _tail::u5>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_u3_u10_u5(_data :: String) -> Atom {
    :fallback
  }

  fn classify_unaligned_u12_big(<<1::u1, 2748::u12-big, 0::u3>> :: String) -> Atom {
    :exact
  }

  fn classify_unaligned_u12_big(<<_flag::u1, _value::u12-big, _tail::u3>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_unaligned_u12_big(_data :: String) -> Atom {
    :fallback
  }

  fn classify_unaligned_u12_little(<<1::u1, 3243::u12-little, 0::u3>> :: String) -> Atom {
    :exact
  }

  fn classify_unaligned_u12_little(<<_flag::u1, _value::u12-little, _tail::u3>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_unaligned_u12_little(_data :: String) -> Atom {
    :fallback
  }

  fn classify_unaligned_i12_big(<<1::u1, -1348::i12-big, 0::u3>> :: String) -> Atom {
    :exact
  }

  fn classify_unaligned_i12_big(<<_flag::u1, _value::i12-big, _tail::u3>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_unaligned_i12_big(_data :: String) -> Atom {
    :fallback
  }

  fn classify_unaligned_i12_little(<<1::u1, -853::i12-little, 0::u3>> :: String) -> Atom {
    :exact
  }

  fn classify_unaligned_i12_little(<<_flag::u1, _value::i12-little, _tail::u3>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_unaligned_i12_little(_data :: String) -> Atom {
    :fallback
  }

  fn classify_repeated_u13(<<2748::u13, 2748::u13, 0::u6>> :: String) -> Atom {
    :exact
  }

  fn classify_repeated_u13(<<__value::u13, __value::u13, _tail::u6>> :: String) -> Atom {
    :equal
  }

  fn classify_repeated_u13(<<_first::u13, _second::u13, _tail::u6>> :: String) -> Atom {
    :unequal
  }

  fn classify_repeated_u13(_data :: String) -> Atom {
    :fallback
  }

  fn classify_native_u16(<<43947::u16-native, 85::u8>> :: String) -> Atom {
    :exact
  }

  fn classify_native_u16(<<_value::u16-native, _tail::u8>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_native_u16(_data :: String) -> Atom {
    :fallback
  }
}
