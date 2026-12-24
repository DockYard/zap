@doc = """
  A test manager that checks what the runtime's root provider answers.

  Its backend is `src/custom/provider_probe/manager.zig`.
  """

pub struct Custom.ProviderProbe {
}

pub impl Memory.Manager for Custom.ProviderProbe {}
