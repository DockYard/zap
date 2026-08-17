pub struct PatternBinaryNestedSizeCaseTest {
  use Zest.Case

  describe("nested binary bindings can size later enclosing segments") {
    test("a case arm uses the nested binding selected by the collector") {
      assert(extract_payload("\x02ABCD") == "CD")
    }
  }

  fn extract_payload(data :: String) -> String {
    case data {
      <<<<length::u8, _inner::String-size(length)>>::String-size(3), payload::String-size(length)>> -> payload
      _ -> "no match"
    }
  }
}
