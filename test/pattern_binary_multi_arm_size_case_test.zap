pub struct PatternBinaryMultiArmSizeCaseTest {
  use Zest.Case

  # CD-01: a `size(name)` reference must read the length extracted by its
  # own arm's pattern. The lookup that answered "which local holds this
  # size binding" once scanned every arm of the case and returned the first
  # binding whose source name matched, so a later arm could be sliced with
  # an earlier arm's length. Each fixture below puts the later arm's length
  # at a different byte than the earlier arm's, so reading the wrong local
  # either rejects a valid input or accepts a wrongly framed one.
  describe("a binary size reference is scoped to its own case arm (CD-01)") {
    test("the first arm sizes its body with its own length") {
      assert(same_spelling("\x02AB") == "AB")
    }

    test("a later arm with the same size spelling sizes its body with its own length") {
      assert(same_spelling("\x09\x02AB") == "AB")
      assert(same_spelling("\x09\x03XYZ") == "XYZ")
    }

    test("a later arm with the same size spelling never adopts the earlier arm's length") {
      # The first arm reads 3 and rejects the four remaining bytes. Read with
      # the first arm's length, the second arm would accept "ABC".
      assert(same_spelling("\x03\x01ABC") == "no match")
    }

    test("a later arm's own length mismatch falls through to the fallback") {
      assert(same_spelling("\x09\x05AB") == "no match")
    }

    test("each arm finds its own differently spelled size binding") {
      assert(different_spelling("\x02AB") == "AB")
      assert(different_spelling("\x09\x02AB") == "AB")
      assert(different_spelling("\x03\x01ABC") == "no match")
      assert(different_spelling("\x09\x05AB") == "no match")
    }
  }

  fn same_spelling(data :: String) -> String {
    case data {
      <<length::u8, body::String-size(length)>> -> body
      <<_pad::u8, length::u8, body::String-size(length)>> -> body
      _ -> "no match"
    }
  }

  fn different_spelling(data :: String) -> String {
    case data {
      <<first_length::u8, body::String-size(first_length)>> -> body
      <<_pad::u8, second_length::u8, body::String-size(second_length)>> -> body
      _ -> "no match"
    }
  }
}
