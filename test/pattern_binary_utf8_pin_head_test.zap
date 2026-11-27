pub struct PatternBinaryUtf8PinHeadTest {
  use Zest.Case

  # CD-02: a `utf8` segment that is pinned or repeated in a function head
  # is compared, not discarded, so it must compile and decide the clause.
  # Every fixture is followed by more segments, so the code point's runtime
  # encoded width decides where the next segment starts.
  describe("a pinned utf8 segment decides a function clause (CD-02)") {
    test("an equal code point matches and the rest starts after its encoded width") {
      assert(pinned_rest((65 :: u64), "Axy") == "xy")
      assert(pinned_rest((233 :: u64), "\xC3\xA9xy") == "xy")
      assert(pinned_rest((8364 :: u64), "\xE2\x82\xACxy") == "xy")
      assert(pinned_rest((65536 :: u64), "\xF0\x90\x80\x80xy") == "xy")
    }

    test("a different code point falls through") {
      assert(pinned_rest((232 :: u64), "\xC3\xA9xy") == "no match")
      assert(pinned_rest((65 :: u64), "\xC3\xA9xy") == "no match")
    }

    test("an invalid encoding falls through") {
      assert(pinned_rest((233 :: u64), "\xC3xy") == "no match")
      assert(pinned_rest((233 :: u64), "") == "no match")
    }

    test("a fixed-width segment after the pinned code point reads at the runtime offset") {
      assert(pinned_then_byte((8364 :: u64), "\xE2\x82\xAC\x07") == 7)
      assert(pinned_then_byte((233 :: u64), "\xC3\xA9\x09") == 9)
      assert(pinned_then_byte((233 :: u64), "\xC3\xA9") == 0)
    }
  }

  describe("a repeated utf8 segment decides a function clause (CD-02)") {
    test("two equal code points match and the rest starts after both") {
      assert(repeated_rest("AAzz") == "zz")
      assert(repeated_rest("\xC3\xA9\xC3\xA9zz") == "zz")
      assert(repeated_rest("\xE2\x82\xAC\xE2\x82\xACzz") == "zz")
    }

    test("two different code points fall through") {
      assert(repeated_rest("\xC3\xA9\xC3\xA8zz") == "no match")
      assert(repeated_rest("\xC3\xA9\xE2\x82\xACzz") == "no match")
    }

    test("the code point bound by the first occurrence is visible in the body") {
      assert(repeated_codepoint("\xE2\x82\xAC\xE2\x82\xAC") == (8364 :: u64))
      assert(repeated_codepoint("\xE2\x82\xAC\xC3\xA9") == (0 :: u64))
    }
  }

  fn pinned_rest(expected :: u64, <<^expected::utf8, rest::String>> :: String) -> String {
    rest
  }

  fn pinned_rest(_expected :: u64, _data :: String) -> String {
    "no match"
  }

  fn pinned_then_byte(expected :: u64, <<^expected::utf8, tag::u8>> :: String) -> u8 {
    tag
  }

  fn pinned_then_byte(_expected :: u64, _data :: String) -> u8 {
    0
  }

  fn repeated_rest(<<codepoint::utf8, codepoint::utf8, rest::String>> :: String) -> String {
    rest
  }

  fn repeated_rest(_data :: String) -> String {
    "no match"
  }

  fn repeated_codepoint(<<codepoint::utf8, codepoint::utf8>> :: String) -> u64 {
    codepoint
  }

  fn repeated_codepoint(_data :: String) -> u64 {
    0
  }
}
