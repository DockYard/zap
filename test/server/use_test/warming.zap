@doc = """
  `use Server` fixture for staged startup: `init` returns
  `{:warming, :preheat, config}` and `warm` adds 100 before the first
  request is admitted — a read observing the warmed value proves the
  warm stage completed before any mail.
  """

pub struct Server.UseTest.Warming {
  use Server

  @doc = """
    Defers readiness to the `:preheat` warm step.
    """

  pub fn init(config :: i64) -> Server.Boot(i64) {
    {:warming, :preheat, config}
  }

  @doc = """
    The staged warm-up: adds 100 to the configured state before the
    mailbox is served.
    """

  pub fn warm(_step :: Atom, state :: i64) -> Server.Next(i64) {
    {:continue, state + 100}
  }

  @doc = """
    read/close: `-1` closes with a farewell; anything else reads the
    warmed state.
    """

  pub fn respond(request :: i64, _responder :: Server.Responder(i64), state :: i64) -> Server.Response(i64, i64) {
    case request {
      -1 -> {:closing, -1, :normal, state}
      _ -> {:reply, state, state}
    }
  }
}
