pub struct PatternBinaryWideWidthHeadTest {
  use Zest.Case

  describe("wide integer binary function clauses") {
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

  fn classify_u65_frame(<<42::u65, 85::u7>> :: String) -> Atom {
    :exact
  }

  fn classify_u65_frame(<<_value::u65, _tail::u7>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_u65_frame(_data :: String) -> Atom {
    :fallback
  }

  fn classify_u129_frame(<<123::u129, 37::u7>> :: String) -> Atom {
    :exact
  }

  fn classify_u129_frame(<<_value::u129, _tail::u7>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_u129_frame(_data :: String) -> Atom {
    :fallback
  }

  fn classify_i129_frame(<<-42::i129, 53::u7>> :: String) -> Atom {
    :exact
  }

  fn classify_i129_frame(<<_value::i129, _tail::u7>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_i129_frame(_data :: String) -> Atom {
    :fallback
  }

  fn classify_u65535_frame(<<1::u65535, 0::u1>> :: String) -> Atom {
    :exact
  }

  fn classify_u65535_frame(<<_value::u65535, _tail::u1>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_u65535_frame(_data :: String) -> Atom {
    :fallback
  }

  fn classify_i65535_frame(<<-1::i65535, 0::u1>> :: String) -> Atom {
    :exact
  }

  fn classify_i65535_frame(<<_value::i65535, _tail::u1>> :: String) -> Atom {
    :wrong_value
  }

  fn classify_i65535_frame(_data :: String) -> Atom {
    :fallback
  }

  fn observes_post_u65535_cursor(<<1::u65535, 0::u1, 165::u8>> :: String) -> Bool {
    true
  }

  fn observes_post_u65535_cursor(_data :: String) -> Bool {
    false
  }

  fn classify_repeated_u65535(<<__value::u65535, _first_tail::u1, __value::u65535, _second_tail::u1>> :: String) -> Atom {
    :equal
  }

  fn classify_repeated_u65535(<<_first::u65535, _first_tail::u1, _second::u65535, _second_tail::u1>> :: String) -> Atom {
    :unequal
  }

  fn classify_repeated_u65535(_data :: String) -> Atom {
    :fallback
  }

  fn orders_i65535_boundaries(<<minimum::i65535, 0::u1>> :: String, <<minimum_neighbor::i65535, 0::u1>> :: String, <<zero::i65535, 0::u1>> :: String, <<maximum::i65535, 0::u1>> :: String) -> Bool {
    less_i65535(minimum, minimum_neighbor) and less_i65535(minimum_neighbor, zero) and less_i65535(zero, maximum) and not less_i65535(minimum_neighbor, minimum) and not less_i65535(zero, minimum_neighbor) and not less_i65535(maximum, zero)
  }

  fn orders_i65535_boundaries(_minimum_data :: String, _minimum_neighbor_data :: String, _zero_data :: String, _maximum_data :: String) -> Bool {
    false
  }

  fn less_i65535(left :: i65535, right :: i65535) -> Bool {
    :zig.Kernel.lt(left, right)
  }
}
