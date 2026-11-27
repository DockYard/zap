pub struct PatternBinaryCaseFallthroughTest {
  use Zest.Case

  describe("a binary case arm whose value check fails falls through to later arms") {
    test("a literal mismatch after the frame check passes reaches the fallback") {
      assert(tag("\x01\x05") == "one")
      assert(tag("\x02\x05") == "other")
      assert(tag("\x01") == "other")
      assert(tag("\x01\x05\x06") == "other")
    }

    test("chained literal arms each stay reachable") {
      assert(opcode("\x01\x09") == "load")
      assert(opcode("\x02\x09") == "store")
      assert(opcode("\x07\x09") == "unknown")
      assert(opcode("\x07") == "malformed")
    }

    test("a repeated binding mismatch reaches the fallback") {
      assert(pair("\x04\x04") == "same")
      assert(pair("\x04\x05") == "different")
    }

    test("a runtime-sized segment that does not fit reaches the fallback") {
      assert(payload("\x02ab") == "ab")
      assert(payload("\x05ab") == "short")
    }

    test("a case nested in an arm falls through to its own fallback") {
      assert(classify("\x01\x02") == "one-two")
      assert(classify("\x01\x03") == "one-other")
      assert(classify("\x05") == "other")
    }

    test("tail-recursive arms fall through a failed literal check") {
      assert(count_ones("\x01\x02\x01\x01\x03", 0) == 3)
      assert(count_ones("\x02\x02", 0) == 0)
      assert(count_ones("", 0) == 0)
    }

    test("a union payload literal that fails reaches a later row that binds the payload") {
      assert(describe_reading(LevelReading.Level(0)) == "empty")
      assert(describe_reading(LevelReading.Level(7)) == "7")
      assert(describe_reading(LevelReading.Missing) == "missing")
    }

    test("a tail-recursive case keeps later rows' bindings through a failed guard") {
      assert(sum_down(10, 0) == 55)
      assert(sum_down(100000, 0) == 1099945)
    }

    test("a closed pattern rejects trailing bytes at every nesting level") {
      assert(nested_payload("\x02ABCD") == "CD")
      assert(nested_payload("\x02ABCDE") == "no match")
      assert(nested_payload("\x01ABC") == "no match")
    }

    test("a function clause whose value check fails reaches the next clause") {
      assert(packet_kind("\x01\x09") == "ping")
      assert(packet_kind("\x02\x09") == "data")
      assert(packet_kind("\x01") == "short")
    }
  }

  pub union LevelReading {
    Level :: i64
    Missing
  }

  fn tag(data :: String) -> String {
    case data {
      <<1::u8, _rest::u8>> -> "one"
      _ -> "other"
    }
  }

  fn opcode(data :: String) -> String {
    case data {
      <<1::u8, _operand::u8>> -> "load"
      <<2::u8, _operand::u8>> -> "store"
      <<_other::u8, _operand::u8>> -> "unknown"
      _ -> "malformed"
    }
  }

  fn pair(data :: String) -> String {
    case data {
      <<first::u8, first::u8>> -> "same"
      _ -> "different"
    }
  }

  fn payload(data :: String) -> String {
    case data {
      <<length::u8, body::String-size(length)>> -> body
      _ -> "short"
    }
  }

  fn classify(data :: String) -> String {
    case data {
      <<1::u8, rest::String>> -> case rest {
        <<2::u8>> -> "one-two"
        _ -> "one-other"
      }
      _ -> "other"
    }
  }

  fn count_ones(data :: String, total :: i64) -> i64 {
    case data {
      <<1::u8, rest::String>> -> count_ones(rest, total + 1)
      <<_other::u8, rest::String>> -> count_ones(rest, total)
      _ -> total
    }
  }

  fn describe_reading(reading :: LevelReading) -> String {
    case reading {
      LevelReading.Level(0) -> "empty"
      LevelReading.Level(level) -> Integer.to_string(level)
      _ -> "missing"
    }
  }

  fn sum_down(remaining :: i64, total :: i64) -> i64 {
    case {remaining, total} {
      {0, _} -> total
      {_, reached} if reached > 1000000 -> reached
      {left, sum} -> sum_down(left - 1, sum + left)
    }
  }

  fn nested_payload(data :: String) -> String {
    case data {
      <<<<length::u8, _inner::String-size(length)>>::String-size(3), payload::String-size(length)>> -> payload
      _ -> "no match"
    }
  }

  fn packet_kind(<<1::u8, _body::u8>> :: String) -> String {
    "ping"
  }

  fn packet_kind(<<_kind::u8, _body::u8>> :: String) -> String {
    "data"
  }

  fn packet_kind(_data :: String) -> String {
    "short"
  }
}
