pub struct PatternBinaryUtf8ValidityHeadTest {
  use Zest.Case

  describe("UTF-8 binary pattern function clauses") {
    test("a function clause accepts canonical Unicode scalar encodings") {
      assert(matches_utf8_expectation("\x00", (0 :: u64), true))
      assert(matches_utf8_expectation("\x7F", (127 :: u64), true))
      assert(matches_utf8_expectation("\xC2\x80", (128 :: u64), true))
      assert(matches_utf8_expectation("\xDF\xBF", (2047 :: u64), true))
      assert(matches_utf8_expectation("\xE0\xA0\x80", (2048 :: u64), true))
      assert(matches_utf8_expectation("\xED\x9F\xBF", (55295 :: u64), true))
      assert(matches_utf8_expectation("\xEE\x80\x80", (57344 :: u64), true))
      assert(matches_utf8_expectation("\xF0\x90\x80\x80", (65536 :: u64), true))
      assert(matches_utf8_expectation("\xF4\x8F\xBF\xBF", (1114111 :: u64), true))
    }

    test("a function clause accepts the canonical encoding of U+FFFD") {
      assert(matches_utf8_expectation("\xEF\xBF\xBD", (65533 :: u64), true))
    }

    test("invalid UTF-8 starters fall through to the later function clause") {
      assert(matches_utf8_expectation("\x80", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xFE", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xFF", (1114112 :: u64), false))
    }

    test("invalid UTF-8 continuation bytes fall through to the later function clause") {
      assert(matches_utf8_expectation("\xC2A", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xE2\x28\xA1", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xF0\x90\x28\xBC", (1114112 :: u64), false))
    }

    test("overlong UTF-8 encodings fall through to the later function clause") {
      assert(matches_utf8_expectation("\xC0\xAF", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xE0\x80\xAF", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xF0\x80\x80\xAF", (1114112 :: u64), false))
    }

    test("UTF-8 surrogate encodings fall through to the later function clause") {
      assert(matches_utf8_expectation("\xED\xA0\x80", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xED\xBF\xBF", (1114112 :: u64), false))
    }

    test("UTF-8 values above U+10FFFF fall through to the later function clause") {
      assert(matches_utf8_expectation("\xF4\x90\x80\x80", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xF5\x80\x80\x80", (1114112 :: u64), false))
    }

    test("truncated UTF-8 sequences fall through to the later function clause") {
      assert(matches_utf8_expectation("\xC2", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xE2\x82", (1114112 :: u64), false))
      assert(matches_utf8_expectation("\xF0\x90\x80", (1114112 :: u64), false))
    }
  }

  fn matches_utf8_expectation(<<codepoint::utf8>> :: String, expected_codepoint :: u64, expects_utf8_row :: Bool) -> Bool {
    expects_utf8_row and (codepoint == expected_codepoint)
  }

  fn matches_utf8_expectation(_data :: String, _expected_codepoint :: u64, expects_utf8_row :: Bool) -> Bool {
    not expects_utf8_row
  }
}
