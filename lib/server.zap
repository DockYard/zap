@doc = """
  The stateful-server abstraction — Zap's generic server (the
  gen_server equivalent, redesigned; docs/server-design.md). A server
  is one process holding state and serving a typed protocol over two
  planes:

  - the SYNC plane speaks HTTP: `Server.request(server, req)` blocks
    for the reply (`:async` mode returns a `Server.Pending` collected
    later with `Server.response`); the server's `respond/3` callback
    answers with `{:reply, value, state}` — or `{:accepted, state}`
    (202-style) holding its `Server.Responder` to complete later via
    `Server.respond(responder, value)`.
  - the ASYNC plane speaks messaging: `Server.notify(server, message)`
    is a request without an id (no correlation, no response, ever —
    JSON-RPC's Notification); the server's `perform/2` callback
    consumes it.

  Callback verdicts are tagged tuples behind closed aliases — tag
  first, state last, payloads between, and NO optional trailing slots
  (time is an explicit reminder, never a positional timeout):
  `Server.Boot` from `init/1`, `Server.Next` from
  `warm`/`perform`/`signal`, `Server.Response` from `respond`.

  Failure semantics of `request` are Process.call's, unchanged: the
  caller exits on `:noproc`, on the server dying mid-request (with its
  reason), and on `:timeout`; correlation is O(1) past any mailbox
  backlog, and late replies are impossible.

  The `use Server` layer (envelope synthesis, generated `start_link`,
  the serve loop) arrives with plan phase P4; until then servers wire
  their own entry + loop against these types and functions (see
  `test/server/` for the canonical hand-wired shape).
  """

pub struct Server {
  @doc = """
    The verdict `init/1` returns: come `{:up, state}`, come up
    `{:warming, step, state}` (run `warm(step, state)` before any mail
    is admitted — race-free staged startup), or refuse to start
    `{:down, reason}`.
    """

  type Boot(state) = {:up, state} | {:warming, Atom, state} | {:down, Atom}

  @doc = """
    The verdict every no-reply callback returns (`warm`, `perform`,
    `signal`): keep serving `{:continue, state}`, keep serving
    hibernated `{:idle, state}`, or stop `{:close, reason, state}` —
    `shutdown/2` runs, then the process exits with `reason`.
    """

  type Next(state) = {:continue, state} | {:idle, state} | {:close, Atom, state}

  @doc = """
    The verdict `respond/3` returns: answer now `{:reply, value,
    state}`; answer later `{:accepted, state}` (hold the responder,
    complete it with `Server.respond`); answer then stop `{:closing,
    value, reason, state}`; or `{:abort, reason, state}` — no response,
    the caller exits, the server closes.
    """

  type Response(reply, state) = {:reply, reply, state} | {:accepted, state} | {:closing, reply, Atom, state} | {:abort, Atom, state}

  @doc = """
    The request operation — one verb, mode by indicator. Two-argument
    form: synchronous with the default 5000 ms deadline; the reply is
    ascribed at the call site (`(Server.request(s, r) :: R)`). Third
    argument: an integer is an explicit deadline in milliseconds (still
    synchronous); the `:async` indicator instead sends now and returns
    a `Server.Pending` immediately — collect later with
    `Server.response(pending)`; many pendings may be outstanding, each
    correlated independently, collectable only by the issuing process.
    Synchronous failure surface (Process.call's, unchanged): the caller
    exits on a dead server (`:noproc`), on mid-request server death
    (the server's reason), or on `:timeout` — never hangs, never leaks
    a late reply. Every synchronous form also addresses the server by
    REGISTERED NAME (`Server.request(:my_server, req)`) — an
    unregistered name exits `:noproc` immediately, monitor-backed, not
    by timeout.
    """

  pub fn request(server :: Pid(Call(request_type)), request_value :: request_type) -> reply_type {
    Process.call(server, request_value)
  }

  pub fn request(server_name :: Atom, request_value :: request_type) -> reply_type {
    Process.call(server_name, request_value)
  }

  pub fn request(server :: Pid(Call(request_type)), request_value :: request_type, timeout_milliseconds :: i64) -> reply_type {
    Process.call(server, request_value, timeout_milliseconds)
  }

  pub fn request(server_name :: Atom, request_value :: request_type, timeout_milliseconds :: i64) -> reply_type {
    Process.call(server_name, request_value, timeout_milliseconds)
  }

  pub fn request(server :: Pid(Call(request_type)), request_value :: request_type, :async) -> Server.Pending(reply_type) {
    _mark_prepared = :zig.ProcessRuntime.receive_mark_prepare()
    ref = Process.monitor(server)
    _mark_bound = :zig.ProcessRuntime.receive_mark_bind(ref.raw)
    envelope = %Call(request_type){request: request_value, reply_ref: ref, reply_to: Process.self()}
    _request_sent = Process.send(server, envelope)
    %Server.Pending(reply_type){server: Pid.erase(server), ref: ref, owner: Process.self()}
  }

  @doc = """
    Collects an asynchronous request's reply — blocking up to the
    default 5000 ms deadline, or the explicit deadline of the
    two-argument form. Same failure surface as the synchronous
    `request`: exits on server death (with its reason) or `:timeout`.
    """

  pub fn response(pending :: Server.Pending(reply_type)) -> reply_type {
    Server.response(pending, 5000)
  }

  pub fn response(pending :: Server.Pending(reply_type), timeout_milliseconds :: i64) -> reply_type {
    # Mirrors the tail of Process.call/3 exactly — same outcome
    # vocabulary, same demonitor+flush hygiene, same Elixir-aligned
    # exits (server death propagates its reason; deadline exits
    # :timeout).
    outcome = :zig.ProcessRuntime.await_correlated(pending.ref.raw, timeout_milliseconds)
    case outcome {
      0 ->
        {
          value = (:zig.ProcessRuntime.take_correlated_message() :: reply_type)
          _flushed = :zig.ProcessRuntime.demonitor_flush(pending.ref.raw)
          value
        }
      1 ->
        {
          _demonitored = Process.demonitor(pending.ref)
          Process.exit_with(Process.last_signal_reason())
        }
      _ ->
        {
          _flushed = :zig.ProcessRuntime.demonitor_flush(pending.ref.raw)
          Process.exit_with(:timeout)
        }
    }
  }

  @doc = """
    Notification — a request without an id (JSON-RPC's Notification):
    no correlation, no response, ever. Honest fire-and-forget: no
    delivery or processing guarantee and no backpressure — prefer
    `request` unless one-way semantics are the point. The server's
    `perform/2` callback consumes it.
    """

  pub fn notify(server :: Pid, message :: message_type) -> Bool {
    Process.send(server, message)
  }

  pub fn notify(server_name :: Atom, message :: message_type) -> Bool {
    Process.send(server_name, message)
  }

  @doc = """
    Completes a held responder — the deferred half of a 202-style
    `{:accepted, state}`. Callable from ANY process that was handed
    the responder; the original caller's `request` unblocks with
    `value`.
    """

  pub fn respond(responder :: Server.Responder(reply_type), value :: reply_type) -> Bool {
    :zig.ProcessRuntime.send_correlated(responder.reply_to.raw, responder.reply_ref.raw, value)
  }

  @doc = """
    Builds the `Server.Responder` for a received request envelope —
    the serve loop calls this before invoking `respond/3` so the
    callback holds a first-class, transferable reply capability
    instead of the raw envelope.
    """

  pub fn responder_for(call_envelope :: Call(request_type)) -> Server.Responder(reply_type) {
    %Server.Responder(reply_type){reply_to: call_envelope.reply_to, reply_ref: call_envelope.reply_ref}
  }

  @doc = """
    Orderly cooperative stop — reason `:normal` in the one-argument
    form; the two-argument form delivers an exit signal carrying
    `reason` to the server (a trapping serve loop sees it as a
    `Server.Signal.Exit` and returns `{:close, reason, state}`;
    a non-trapping server exits directly). `:normal`, `:shutdown`,
    and `{:shutdown, term}`-class reasons follow the supervisor
    restart vocabulary.
    """

  pub fn stop(server :: Pid(message_type)) -> Bool {
    Server.stop(server, :normal)
  }

  pub fn stop(server :: Pid(message_type), reason :: Atom) -> Bool {
    Process.exit_signal(server, reason)
  }

  @doc = """
    Arms a named timer: after `delay_milliseconds` the CALLING process
    receives `name` (an `Atom`) as an ordinary message. Returns the
    `Server.Reminder` handle; cancel with `Server.forget`. Reminders
    are one-shot — re-arm from the handler for periodic behavior. The
    timer is a dedicated sleeper process parked on the scheduler's
    timer wheel (no polling).
    """

  pub fn remind_in(delay_milliseconds :: i64, name :: Atom) -> Server.Reminder {
    sleeper = Process.spawn(&Server.reminder_entry/0)
    _owner_sent = Process.send(sleeper, Process.self().raw)
    _delay_sent = Process.send((Pid.of(sleeper.raw) :: Pid(i64)), delay_milliseconds)
    _name_sent = Process.send((Pid.of(sleeper.raw) :: Pid(Atom)), name)
    %Server.Reminder{pid: sleeper}
  }

  @doc = """
    Cancels a reminder — best-effort: a fire already in flight may
    still deliver (Erlang `cancel_timer` semantics, no flush). Safe on
    an already-fired reminder (the dead sleeper is a no-op kill).
    """

  pub fn forget(reminder :: Server.Reminder) -> Bool {
    Process.kill(reminder.pid)
  }

  @doc = """
    The reminder sleeper: handshakes its owner, delay, and name, parks
    on the timer wheel for the delay, then delivers the name and exits.
    """

  pub fn reminder_entry() -> Nil {
    owner_bits = Process.receive_raw(u64)
    delay_milliseconds = receive i64 { d -> d }
    name = receive Atom { n -> n }
    _elapsed = receive i64 {
      _never_sent -> 0
    after
      delay_milliseconds -> 0
    }
    _delivered = Process.send((Pid.of(owner_bits) :: Pid(Atom)), name)
    nil
  }
}
