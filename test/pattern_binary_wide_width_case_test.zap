pub struct PatternBinaryWideWidthCaseTest {
  use Zest.Case

  describe("wide integer binary case arms") {
    test("explicit function returns preserve wide unsigned and signed values") {
      unsigned_data = "\x80" <> String.repeat("\x00", 16)
      signed_data = String.repeat("\xFF", 15) <> "\xEB\x35"

      unsigned_return_matches = case unsigned_data {
        <<unsigned_value::u129, _tail::u7>> -> return_u129(unsigned_value) == unsigned_value
        _ -> false
      }
      assert(unsigned_return_matches)
      signed_return_matches = case signed_data {
        <<signed_value::i129, _tail::u7>> -> return_i129(signed_value) == signed_value
        _ -> false
      }
      assert(signed_return_matches)
    }

    test("u65 preserves its exact value packed tail and frame boundary") {
      exact = String.repeat("\x00", 7) <> "\x15\x55"
      wrong_value = String.repeat("\x00", 7) <> "\x15\xD5"
      wrong_tail = String.repeat("\x00", 7) <> "\x15\x54"

      assert(classify_u65_frame(exact) == :exact)
      assert(classify_u65_frame(wrong_value) == :wrong_value)
      assert(classify_u65_frame(wrong_tail) == :wrong_value)
      assert(classify_u65_frame(String.repeat("\x00", 8)) == :fallback)
      assert(classify_u65_frame(exact <> "\x00") == :fallback)
    }

    test("u129 preserves its exact value packed tail and frame boundary") {
      exact = String.repeat("\x00", 15) <> "\x3D\xA5"
      wrong_value = String.repeat("\x00", 15) <> "\x3E\x25"
      wrong_tail = String.repeat("\x00", 15) <> "\x3D\xA4"

      assert(classify_u129_frame(exact) == :exact)
      assert(classify_u129_frame(wrong_value) == :wrong_value)
      assert(classify_u129_frame(wrong_tail) == :wrong_value)
      assert(classify_u129_frame(String.repeat("\x00", 16)) == :fallback)
      assert(classify_u129_frame(exact <> "\x00") == :fallback)
    }

    test("i129 preserves its exact value packed tail and frame boundary") {
      exact = String.repeat("\xFF", 15) <> "\xEB\x35"
      wrong_value = String.repeat("\xFF", 15) <> "\xEB\xB5"
      wrong_tail = String.repeat("\xFF", 15) <> "\xEB\x34"

      assert(classify_i129_frame(exact) == :exact)
      assert(classify_i129_frame(wrong_value) == :wrong_value)
      assert(classify_i129_frame(wrong_tail) == :wrong_value)
      assert(classify_i129_frame(String.repeat("\xFF", 16)) == :fallback)
      assert(classify_i129_frame(exact <> "\x00") == :fallback)
    }

    test("u65535 and i65535 preserve exact values and byte-granular frames") {
      unsigned_one = String.repeat("\x00", 8191) <> "\x02"
      unsigned_two = String.repeat("\x00", 8191) <> "\x04"
      unsigned_one_wrong_tail = String.repeat("\x00", 8191) <> "\x03"
      signed_negative_one = String.repeat("\xFF", 8191) <> "\xFE"
      signed_negative_two = String.repeat("\xFF", 8191) <> "\xFC"
      signed_negative_one_wrong_tail = String.repeat("\xFF", 8191) <> "\xFF"

      assert(classify_u65535_frame(unsigned_one) == :exact)
      assert(classify_u65535_frame(unsigned_two) == :wrong_value)
      assert(classify_u65535_frame(unsigned_one_wrong_tail) == :wrong_value)
      assert(classify_u65535_frame(String.repeat("\x00", 8191)) == :fallback)
      assert(classify_u65535_frame(unsigned_one <> "\x00") == :fallback)

      assert(classify_i65535_frame(signed_negative_one) == :exact)
      assert(classify_i65535_frame(signed_negative_two) == :wrong_value)
      assert(classify_i65535_frame(signed_negative_one_wrong_tail) == :wrong_value)
      assert(classify_i65535_frame(String.repeat("\xFF", 8191)) == :fallback)
      assert(classify_i65535_frame(signed_negative_one <> "\x00") == :fallback)
    }

    test("the cursor resumes immediately after a u65535 frame") {
      unsigned_one = String.repeat("\x00", 8191) <> "\x02"

      assert(observes_post_u65535_cursor(unsigned_one <> "\xA5"))
      assert(observes_post_u65535_cursor(unsigned_one <> "\xA4") == false)
      assert(observes_post_u65535_cursor(unsigned_one) == false)
      assert(observes_post_u65535_cursor(unsigned_one <> "\xA5\x00") == false)
    }

    test("repeated u65535 compares high interior and low value bits independently of tails") {
      sparse_tail_zero = "\x80" <> String.repeat("\x00", 4095) <> "\x80" <> String.repeat("\x00", 4094) <> "\x02"

      sparse_tail_one = "\x80" <> String.repeat("\x00", 4095) <> "\x80" <> String.repeat("\x00", 4094) <> "\x03"

      without_high_tail_one = String.repeat("\x00", 4096) <> "\x80" <> String.repeat("\x00", 4094) <> "\x03"

      without_interior_tail_one = "\x80" <> String.repeat("\x00", 8190) <> "\x03"

      without_low_tail_one = "\x80" <> String.repeat("\x00", 4095) <> "\x80" <> String.repeat("\x00", 4094) <> "\x01"

      assert(classify_repeated_u65535(sparse_tail_zero <> sparse_tail_one) == :equal)
      assert(classify_repeated_u65535(sparse_tail_zero <> without_high_tail_one) == :unequal)
      assert(classify_repeated_u65535(sparse_tail_zero <> without_interior_tail_one) == :unequal)
      assert(classify_repeated_u65535(sparse_tail_zero <> without_low_tail_one) == :unequal)
      assert(classify_repeated_u65535(sparse_tail_zero) == :fallback)
      assert(classify_repeated_u65535(sparse_tail_zero <> sparse_tail_one <> "\x00") == :fallback)
    }

    test("i65535 preserves signed minimum neighbor zero and maximum ordering") {
      minimum = "\x80" <> String.repeat("\x00", 8191)

      minimum_neighbor = "\x80" <> String.repeat("\x00", 8190) <> "\x02"

      zero = String.repeat("\x00", 8192)

      maximum = "\x7F" <> String.repeat("\xFF", 8190) <> "\xFE"

      assert(orders_i65535_boundaries(minimum, minimum_neighbor, zero, maximum))
    }
  }

  fn return_u129(value :: u129) -> u129 {
    value
  }

  fn return_i129(value :: i129) -> i129 {
    value
  }

  fn classify_u65_frame(data :: String) -> Atom {
    case data {
      <<42::u65, 85::u7>> -> :exact
      <<_value::u65, _tail::u7>> -> :wrong_value
      _ -> :fallback
    }
  }

  fn classify_u129_frame(data :: String) -> Atom {
    case data {
      <<123::u129, 37::u7>> -> :exact
      <<_value::u129, _tail::u7>> -> :wrong_value
      _ -> :fallback
    }
  }

  fn classify_i129_frame(data :: String) -> Atom {
    case data {
      <<-42::i129, 53::u7>> -> :exact
      <<_value::i129, _tail::u7>> -> :wrong_value
      _ -> :fallback
    }
  }

  fn classify_u65535_frame(data :: String) -> Atom {
    case data {
      <<1::u65535, 0::u1>> -> :exact
      <<_value::u65535, _tail::u1>> -> :wrong_value
      _ -> :fallback
    }
  }

  fn classify_i65535_frame(data :: String) -> Atom {
    case data {
      <<-1::i65535, 0::u1>> -> :exact
      <<_value::i65535, _tail::u1>> -> :wrong_value
      _ -> :fallback
    }
  }

  fn observes_post_u65535_cursor(data :: String) -> Bool {
    case data {
      <<1::u65535, 0::u1, 165::u8>> -> true
      _ -> false
    }
  }

  fn classify_repeated_u65535(data :: String) -> Atom {
    case data {
      <<__value::u65535, _first_tail::u1, __value::u65535, _second_tail::u1>> -> :equal
      <<_first::u65535, _first_tail::u1, _second::u65535, _second_tail::u1>> -> :unequal
      _ -> :fallback
    }
  }

  fn orders_i65535_boundaries(minimum_data :: String, minimum_neighbor_data :: String, zero_data :: String, maximum_data :: String) -> Bool {
    less_encoded_i65535(minimum_data, minimum_neighbor_data) and less_encoded_i65535(minimum_neighbor_data, zero_data) and less_encoded_i65535(zero_data, maximum_data) and not less_encoded_i65535(minimum_neighbor_data, minimum_data) and not less_encoded_i65535(zero_data, minimum_neighbor_data) and not less_encoded_i65535(maximum_data, zero_data)
  }

  fn less_encoded_i65535(left_data :: String, right_data :: String) -> Bool {
    case {left_data, right_data} {
      {<<left::i65535, 0::u1>>, <<right::i65535, 0::u1>>} -> less_i65535(left, right)
      _ -> false
    }
  }

  fn less_i65535(left :: i65535, right :: i65535) -> Bool {
    :zig.Kernel.lt(left, right)
  }
}
