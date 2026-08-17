pub struct PatternBinaryNestedSizeHeadTest {
  use Zest.Case

  describe("nested binary bindings can size later function-head segments") {
    test("a function clause uses the nested binding selected by the collector") {
      assert(extract_payload("\x02ABCD") == "CD")
    }

    test("a nested size mismatch falls through to the later function clause") {
      assert(extract_payload("\x03ABCDE") == "no match")
      assert(extract_payload("\x03ABCD") == "no match")
      assert(extract_payload("\x02ABC") == "no match")
    }
  }

  fn extract_payload(<<<<length::u8, _inner::String-size(length)>>::String-size(3), payload::String-size(length)>> :: String) -> String {
    payload
  }

  fn extract_payload(_data :: String) -> String {
    "no match"
  }
}
