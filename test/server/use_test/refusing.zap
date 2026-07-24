@doc = """
  `use Server` fixture for init refusal: every boot is refused with
  `{:down, :config_rejected}`, so the generated boot stage exits with
  that reason before any request is served.
  """

pub struct Server.UseTest.Refusing {
  use Server

  @doc = """
    Refuses every configuration.
    """

  pub fn init(_config :: i64) -> Server.Boot(i64) {
    {:down, :config_rejected}
  }

  @doc = """
    Never reached — the boot stage refuses first.
    """

  pub fn respond(request :: i64, _responder :: Server.Responder(i64), state :: i64) -> Server.Response(i64, i64) {
    {:reply, request, state}
  }
}
