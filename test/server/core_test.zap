@doc = """
  P1 acceptance: the Server types + client surface over a HAND-WIRED
  serve loop (the pre-`use Server` shape). Exercises sync request,
  the :async request/response pair, the deferred 202 flow
  (`{:accepted, …}` + `Server.respond`), `{:closing, …}`, and notify.
  """

pub struct Server.CoreTest {
  use Zest.Case

  describe("sync requests") {
    test("requests advance state and reply") {
      counter = Process.spawn(&Server.CoreTest.serve_entry/0)
      first = (Server.request(counter, 5) :: i64)
      assert(first == 5)
      second = (Server.request(counter, 3) :: i64)
      assert(second == 8)
      _stopped = (Server.request(counter, -1) :: i64)
    }
  }

  describe("async requests") {
    test("request(:async) returns a pending collected by response") {
      counter = Process.spawn(&Server.CoreTest.serve_entry/0)
      pending = (Server.request(counter, 7, :async) :: Server.Pending(i64))
      value = (Server.response(pending, 5000) :: i64)
      assert(value == 7)
      _stopped = (Server.request(counter, -1) :: i64)
    }
  }

  describe("deferred replies (202 Accepted)") {
    test("a held responder completes later via Server.respond") {
      counter = Process.spawn(&Server.CoreTest.serve_entry/0)
      # Request 0 is DEFERRED: the server holds the responder and only
      # completes it when the NEXT request arrives.
      pending = (Server.request(counter, 0, :async) :: Server.Pending(i64))
      bump = (Server.request(counter, 4) :: i64)
      assert(bump == 4)
      deferred = (Server.response(pending, 5000) :: i64)
      assert(deferred == 1000 + 4)
      _stopped = (Server.request(counter, -1) :: i64)
    }
  }

  describe("closing") {
    test("a closing verdict replies then stops the server") {
      counter = Process.spawn(&Server.CoreTest.serve_entry/0)
      {_pid, _ref} = Process.spawn_monitor(&Server.CoreTest.noop_entry/0)
      farewell = (Server.request(counter, -1) :: i64)
      assert(farewell == -1)
    }
  }

  describe("notifications") {
    test("notify is consumed with no reply") {
      consumer = Process.spawn(&Server.CoreTest.consume_entry/0)
      _channel = Process.send(Pid.erase(consumer), Process.self())
      _first = Server.notify(Pid.erase(consumer), 30)
      _second = Server.notify(Pid.erase(consumer), 12)
      total = receive i64 { n -> n }
      assert(total == 42)
    }
  }

  # -- the hand-wired server ---------------------------------------------

  @doc = """
    Entry: a counter serving `Call(i64)` requests through the verdict
    protocol. `@receives(Call(i64))` makes the spawn typed, so
    `Server.request(counter, n)` needs no ascription at the handle.
    """

  @receives(Call(i64))
  pub fn serve_entry() -> Nil {
    Server.CoreTest.loop(0, [])
  }

  @doc = """
    The hand-wired serve loop: builds the responder, asks `answer/3`
    for a verdict, and enacts it — the exact mechanics `use Server`
    will generate in P4.
    """

  pub fn loop(total :: i64, held :: List(Server.Responder(i64))) -> Nil {
    envelope = receive Call(i64) { c -> c }
    responder = (Server.responder_for(envelope) :: Server.Responder(i64))
    case Server.CoreTest.answer(envelope.request, responder, total, held) {
      {:reply, value, next_total, next_held} ->
        {
          _replied = Server.respond(responder, value)
          Server.CoreTest.loop(next_total, next_held)
        }
      {:accepted, next_total, next_held} -> Server.CoreTest.loop(next_total, next_held)
      {:closing, value, _reason, _next_total} ->
        {
          _replied = Server.respond(responder, value)
          nil
        }
    }
  }

  @doc = """
    The respond-style callback, hand-rolled: request 0 defers
    (`:accepted`, responder held); a positive request adds to the
    total, completes every held responder with `1000 + request`, and
    replies the new total; -1 closes with a farewell reply.
    """

  pub fn answer(request :: i64, responder :: Server.Responder(i64), total :: i64, held :: List(Server.Responder(i64))) -> {:reply, i64, i64, List(Server.Responder(i64))} | {:accepted, i64, List(Server.Responder(i64))} | {:closing, i64, Atom, i64} {
    case request {
      0 -> {:accepted, total, [responder | held]}
      -1 -> {:closing, -1, :normal, total}
      _ ->
        {
          _completed = Server.CoreTest.respond_all(held, 1000 + request)
          {:reply, total + request, total + request, []}
        }
    }
  }

  @doc = """
    Completes every held responder with `value`.
    """

  pub fn respond_all(held :: List(Server.Responder(i64)), value :: i64) -> Bool {
    case held {
      [] -> true
      [responder | rest] ->
        {
          _replied = Server.respond(responder, value)
          Server.CoreTest.respond_all(rest, value)
        }
    }
  }

  @doc = """
    Notification consumer: reads its reply channel, sums two notified
    integers, reports the total.
    """

  pub fn consume_entry() -> Nil {
    parent_bits = Process.receive_raw(u64)
    first = receive i64 { n -> n }
    second = receive i64 { n -> n }
    _reported = Process.send((Pid.of(parent_bits) :: Pid(i64)), first + second)
    nil
  }

  @doc = """
    Monitor fodder for the closing test.
    """

  pub fn noop_entry() -> Nil {
    nil
  }
}
