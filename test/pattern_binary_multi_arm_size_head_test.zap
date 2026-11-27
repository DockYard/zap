pub struct PatternBinaryMultiArmSizeHeadTest {
  use Zest.Case

  # CD-01: a `size(name)` reference must read the length extracted by its
  # own function clause's pattern, never a same-named or same-position
  # binding of a sibling clause. Each later clause puts its length at a
  # different byte than the earlier clause, so reading the wrong local
  # either rejects a valid input or accepts a wrongly framed one.
  describe("a binary size reference is scoped to its own function clause (CD-01)") {
    test("the first clause sizes its body with its own length") {
      assert(same_spelling("\x02AB") == "AB")
    }

    test("a later clause with the same size spelling sizes its body with its own length") {
      assert(same_spelling("\x09\x02AB") == "AB")
      assert(same_spelling("\x09\x03XYZ") == "XYZ")
    }

    test("a later clause with the same size spelling never adopts the earlier clause's length") {
      # The first clause reads 3 and rejects the four remaining bytes. Read
      # with the first clause's length, the second would accept "ABC".
      assert(same_spelling("\x03\x01ABC") == "no match")
    }

    test("a later clause's own length mismatch falls through to the fallback") {
      assert(same_spelling("\x09\x05AB") == "no match")
    }

    test("each clause finds its own differently spelled size binding") {
      assert(different_spelling("\x02AB") == "AB")
      assert(different_spelling("\x09\x02AB") == "AB")
      assert(different_spelling("\x03\x01ABC") == "no match")
      assert(different_spelling("\x09\x05AB") == "no match")
    }
  }

  fn same_spelling(<<length::u8, body::String-size(length)>> :: String) -> String {
    body
  }

  fn same_spelling(<<_pad::u8, length::u8, body::String-size(length)>> :: String) -> String {
    body
  }

  fn same_spelling(_data :: String) -> String {
    "no match"
  }

  fn different_spelling(<<first_length::u8, body::String-size(first_length)>> :: String) -> String {
    body
  }

  fn different_spelling(<<_pad::u8, second_length::u8, body::String-size(second_length)>> :: String) -> String {
    body
  }

  fn different_spelling(_data :: String) -> String {
    "no match"
  }
}
