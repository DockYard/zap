@doc = """
  A namespaced (dotted) struct whose `ImplTargetModuleTest.Label` impl
  is declared beside it in this fixture file.
  """

pub struct ImplTargetModuleTest.Badge {
  name :: String
}

@doc = """
  `ImplTargetModuleTest.Label` for the dotted `ImplTargetModuleTest.Badge`:
  its method is published in the module the badge's functions are emitted
  into, which a boxed badge's vtable must reach.
  """

pub impl ImplTargetModuleTest.Label for ImplTargetModuleTest.Badge {
  @doc = """
    The badge's name.
    """

  pub fn display_label(badge :: ImplTargetModuleTest.Badge) -> String {
    badge.name
  }
}
