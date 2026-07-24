@doc = """
  `use Server` fixture: a counter serving `i64` requests through the
  generated loop. Positive requests add and reply the new total, `0`
  reads the total, `-1` replies a farewell and closes.
  """

pub struct Server.UseTest.Counter {
  use Server

  @doc = """
    Comes up immediately with the configured starting total.
    """

  pub fn init(config :: i64) -> Server.Boot(i64) {
    {:up, config}
  }

  @doc = """
    bump/read/close: a positive request adds and replies the new
    total, `0` replies the current total, `-1` replies a farewell and
    closes with reason `:normal`.
    """

  pub fn respond(request :: i64, _responder :: Server.Responder(i64), total :: i64) -> Server.Response(i64, i64) {
    case request {
      0 -> {:reply, total, total}
      -1 -> {:closing, -1, :normal, total}
      _ -> {:reply, total + request, total + request}
    }
  }
}
