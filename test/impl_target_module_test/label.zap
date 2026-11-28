@doc = """
  The protocol `ImplTargetModuleTest` boxes a namespaced target as:
  a value that can name itself.
  """

pub protocol ImplTargetModuleTest.Label {
  @doc = """
    The label the value shows.
    """

  fn display_label(labeled) -> String
}
