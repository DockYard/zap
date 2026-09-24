pub struct PatternBinaryExactFrameTest {
  use Zest.Case

  describe("the exact frame follows the layout the reads use") {
    test("a bare string literal occupies its bytes") {
      assert(bare_literal_case("GETx"))
      assert(bare_literal_case("GETy") == false)
      assert(bare_literal_case("GET") == false)
      assert(bare_literal_case("GETxy") == false)
      assert(bare_literal_head("GETx"))
      assert(bare_literal_head("GET") == false)
      assert(bare_literal_head("GETxy") == false)
    }

    test("a float after a flag starts on the next byte") {
      # flag = 1 (the rest of byte 0 is skipped), x = 1.0f32, tail = 10, padding 0
      assert(flag_float_tail_case("\x80\x3F\x80\x00\x00\x14") == :matched)
      assert(flag_float_tail_case("\x80\x3F\x80\x00\x00") == :fallback)
      assert(flag_float_tail_case("\x80\x3F\x80\x00\x00\x14\x00") == :fallback)
      assert(flag_float_tail_head("\x80\x3F\x80\x00\x00\x14") == :matched)
      assert(flag_float_tail_head("\x80\x3F\x80\x00\x00") == :fallback)
    }

    test("padding after a literal between nibbles must be zero, with no value constraints") {
      assert(nibbles_around_literal_case("\xA0x\xB0") == :matched)
      assert(nibbles_around_literal_case("\xA0x\xBF") == :fallback)
      assert(nibbles_around_literal_case("\xA0x") == :fallback)
      assert(nibbles_around_literal_head("\xA0x\xB0") == :matched)
      assert(nibbles_around_literal_head("\xA0x\xBF") == :fallback)
    }
  }

  describe("runtime-sized frames longer than a size field's range") {
    test("a function head reads past a 255-byte body and ends exactly") {
      frame = "\xFF" <> String.repeat("a", 255)
      assert(tag_after_body(frame <> "\x07") == 7)
      assert(tag_after_body(frame <> "\x07\x00") == 0)
      assert(tag_after_body(frame) == 0)
    }
  }

  fn bare_literal_case(data :: String) -> Bool {
    case data {
      <<"GET", byte>> -> byte == 120
      _ -> false
    }
  }

  fn bare_literal_head(<<"GET", byte>> :: String) -> Bool {
    byte == 120
  }

  fn bare_literal_head(_data :: String) -> Bool {
    false
  }

  fn flag_float_tail_case(data :: String) -> Atom {
    case data {
      <<1::u1, _x::f32, 10::u7>> -> :matched
      _ -> :fallback
    }
  }

  fn flag_float_tail_head(<<1::u1, _x::f32, 10::u7>> :: String) -> Atom {
    :matched
  }

  fn flag_float_tail_head(_data :: String) -> Atom {
    :fallback
  }

  fn nibbles_around_literal_case(data :: String) -> Atom {
    case data {
      <<_high::u4, "x"::String, _low::u4>> -> :matched
      _ -> :fallback
    }
  }

  fn nibbles_around_literal_head(<<_high::u4, "x"::String, _low::u4>> :: String) -> Atom {
    :matched
  }

  fn nibbles_around_literal_head(_data :: String) -> Atom {
    :fallback
  }

  fn tag_after_body(<<length::u8, _body::String-size(length), tag::u8>> :: String) -> u8 {
    tag
  }

  fn tag_after_body(_data :: String) -> u8 {
    0
  }
}
