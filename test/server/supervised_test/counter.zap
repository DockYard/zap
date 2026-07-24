@doc = """
  Supervised-server fixture: a `use Server` counter whose request
  protocol includes a poison pill. A positive request adds and
  replies the new total, `0` reads the total, and `-2` returns
  `{:abort, :boom, total}` — no response, the requesting caller
  exits, and the server closes abnormally so a supervisor observes
  `:boom` over the link and restarts it.
  """

pub struct Server.SupervisedTest.Counter {
  use Server

  @doc = """
    Comes up immediately with the configured starting total.
    """

  pub fn init(config :: i64) -> Server.Boot(i64) {
    {:up, config}
  }

  @doc = """
    bump/read/abort: a positive request adds and replies the new
    total, `0` replies the current total, `-2` aborts with reason
    `:boom` — the abnormal close a supervisor restarts.
    """

  pub fn respond(request :: i64, _responder :: Server.Responder(i64), total :: i64) -> Server.Response(i64, i64) {
    case request {
      0 -> {:reply, total, total}
      -2 -> {:abort, :boom, total}
      _ -> {:reply, total + request, total + request}
    }
  }
}
