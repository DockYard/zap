@doc = """
  Digit-word fixture for CrossStructCatchBasinTest: a family whose
  clauses can fail to match, called from another struct's `~>` step.
  """

pub struct CrossStructCatchBasinTest.Words {
  @doc = """
    The value of a digit word; no clause matches any other word.
    """

  pub fn value_of("one" :: String) -> i64 {
    1
  }

  pub fn value_of("two" :: String) -> i64 {
    2
  }
}
