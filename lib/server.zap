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

  `use Server` inside a struct generates the server machinery from the
  struct's callbacks (`init/1`, `respond/3`, optional `warm/2` and
  `shutdown/2`): the spawn entry annotated `@receives(Call(R))`, the
  config-handshake boot stage, the serve loop, the close path, and the
  `start_link`/`start`/`start_monitor` starters returning the TYPED
  handle `Pid(Call(R))`. v1 serves ONE request type `R` (every
  `respond/3` clause must agree) and does not yet serve `perform/2` or
  dispatch `signal/2` — those need the `<Mod>.Mail` envelope union
  (docs/server-design.md §10); servers that need them today wire their
  own entry + loop against these types and functions (see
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

  # ------------------------------------------------------------------
  # The `use Server` code-generation layer (plan phase P4).
  #
  # Everything below runs at COMPILE TIME: `__using__` registers the
  # `__before_compile__` hook, which reads the using struct's callback
  # signatures through clause reflection and splices in the generated
  # entry/boot/loop/close functions and the starters — the exact
  # mechanics the hand-wired shape in test/server/core_test.zap spells
  # out manually.
  # ------------------------------------------------------------------

  @doc = """
    Imports `Server` into the calling struct and registers the
    `use Server` code generation: once the struct's own declarations
    are in place, `__before_compile__` reads the declared callbacks
    and generates the server machinery (entry, boot, loop, close, and
    the `start_link`/`start`/`start_monitor` starters).
    """

  pub macro __using__(_opts :: Expr) -> Expr {
    struct_register_attribute(:before_compile)
    struct_put_attribute(:before_compile, "Server")

    quote {
      import Server
    }
  }

  @doc = """
    Generates the `use Server` machinery for a server struct.

    Reads the struct's callbacks — `init/1` and `respond/3` required,
    `warm/2` and `shutdown/2` optional — and splices in:

    - `zap_server_entry/0`: the spawn target, annotated
      `@receives(Call(R))` with `R` read from `respond/3`'s request
      parameter (the callback signature is the single source of
      truth).
    - `zap_server_boot/0`: receives the config handshake, then enacts
      the `Server.Boot` verdict from `init/1` — `{:up, state}` enters
      the loop, `{:warming, step, state}` runs `warm/2` to completion
      BEFORE any mail, `{:down, reason}` exits with `reason`.
    - `zap_server_warm/2` (only when `warm/2` is declared): enacts the
      `Server.Next` verdict from the staged warm-up before entering
      the loop.
    - `zap_server_loop/1`: the serve loop — receive `Call(R)`, build
      the `Server.Responder`, call `respond/3`, enact the
      `Server.Response` verdict, tail-recurse with the next state.
    - `zap_server_close/2`: the close path — runs `shutdown/2` when
      declared, then exits with the close reason.
    - `start_link/1`, `start/1`, `start_monitor/1`: spawn the entry
      (linked / unlinked / monitored), send `config` as the boot
      handshake, and return the typed `Pid(Call(R))` handle
      (`{Pid(Call(R)), Process.Ref}` for `start_monitor`).

    v1 scope (docs/server-design.md §10): a SINGLE request type across
    all `respond/3` clauses; `perform/2` and `signal/2` are rejected
    loudly rather than silently left unserved.
    """

  pub macro __before_compile__(env :: Expr) -> Decl {
    declared_functions = struct_functions(env)
    _init_present = require_callback(declared_functions, "init", 1, "`use Server` requires a `pub fn init(config) -> Server.Boot(state)` callback")
    _respond_present = require_callback(declared_functions, "respond", 3, "`use Server` requires a `pub fn respond(request, responder, state) -> Server.Response(reply, state)` callback — a server exists to serve requests")
    _perform_rejected = reject_callback(declared_functions, "perform", 2, "`use Server` does not serve `perform/2` yet — the notification plane needs the synthesized Mail envelope union (docs/server-design.md §10); hand-wire the serve loop for now")
    _signal_rejected = reject_callback(declared_functions, "signal", 2, "`use Server` does not dispatch `signal/2` yet — the generated loop does not trap exits (docs/server-design.md §10); hand-wire the serve loop for now")

    config_type = sole_clause_type(function_clause_param_types(make_call("&", [intern_atom("init"), 1]), 0), "init/1 config")
    request_type = sole_clause_type(function_clause_param_types(make_call("&", [intern_atom("respond"), 3]), 0), "respond/3 request")
    responder_type = sole_clause_type(function_clause_param_types(make_call("&", [intern_atom("respond"), 3]), 1), "respond/3 responder")
    state_type = sole_clause_type(function_clause_param_types(make_call("&", [intern_atom("respond"), 3]), 2), "respond/3 state")

    has_warm = callback_declared?(declared_functions, "warm", 2)
    has_shutdown = callback_declared?(declared_functions, "shutdown", 2)

    entry_decls = build_entry_decls(env, request_type)
    boot_decls = build_boot_decls(env, config_type, has_warm)
    warm_decls = if has_warm { [build_warm_decl(env, state_type)] } else { [] }
    loop_decls = build_loop_decls(env, request_type, responder_type, state_type)
    close_decls = [build_close_decl(env, state_type, has_shutdown)]
    starter_decls = [build_start_link_decl(env, config_type, request_type), build_start_decl(env, config_type, request_type), build_start_monitor_decl(env, config_type, request_type)]

    list_concat(entry_decls, list_concat(boot_decls, list_concat(warm_decls, list_concat(loop_decls, list_concat(close_decls, starter_decls)))))
  }

  macro receives_attribute(message_type :: Expr) -> Expr {
    # `@receives(M)` cannot be written inside the generated `quote`
    # blocks: in statement position the parser reads `@name(args)` as
    # an intrinsic EXPRESSION (the `@target(...)`-class form), not as
    # an attribute declaration. Building the attribute node directly —
    # `{:@, [], [:receives, nil, M]}`, the type-carrying encode the
    # struct-item codec restores — keeps the annotation a real
    # attribute that attaches to the NEXT generated function.
    make_call("@", [intern_atom("receives"), nil, message_type])
  }

  macro callback_declared?(declared_functions :: Expr, callback_name :: Expr, callback_arity :: Expr) -> Expr {
    matches = for declared <- declared_functions, map_get(declared, :name, "") == callback_name and map_get(declared, :arity, 0) == callback_arity { declared }

    list_length(matches) > 0
  }

  macro require_callback(declared_functions :: Expr, callback_name :: Expr, callback_arity :: Expr, missing_message :: Expr) -> Expr {
    if callback_declared?(declared_functions, callback_name, callback_arity) {
      nil
    } else {
      macro_error(missing_message)
    }
  }

  macro reject_callback(declared_functions :: Expr, callback_name :: Expr, callback_arity :: Expr, rejection_message :: Expr) -> Expr {
    if callback_declared?(declared_functions, callback_name, callback_arity) {
      macro_error(rejection_message)
    } else {
      nil
    }
  }

  macro sole_clause_type(clause_types :: Expr, described_position :: Expr) -> Expr {
    canonical_type = list_at(clause_types, 0)

    if canonical_type == nil {
      macro_error("`use Server` could not read the " <> described_position <> " type — the callback parameter needs a type annotation")
    } else {
      disagreeing = for clause_type <- clause_types, type_name(clause_type) != type_name(canonical_type) { clause_type }

      if list_length(disagreeing) > 0 {
        macro_error("`use Server` (v1) serves a single request protocol: every clause must agree on the " <> described_position <> " type (docs/server-design.md §10)")
      } else {
        canonical_type
      }
    }
  }

  macro build_entry_decls(env :: Expr, request_type :: Expr) -> Expr {
    boot_call = make_call(".", [env, intern_atom("zap_server_boot")])
    entry_doc = quote {
      @doc = """
        Generated by `use Server`: the spawn target. The `@receives`
        annotation declares the serve loop's request envelope, so the
        callback signature stays the handle type's single source of
        truth. Start this server through the generated
        `start_link`/`start`/`start_monitor` — they perform the config
        handshake the boot stage requires.
        """
    }
    entry_fn = quote {
      pub fn zap_server_entry() -> Nil {
        unquote(boot_call)()
      }
    }

    [entry_doc, receives_attribute(make_call("Call", [request_type])), entry_fn]
  }

  macro build_boot_decls(env :: Expr, config_type :: Expr, has_warm :: Expr) -> Expr {
    init_call = make_call(".", [env, intern_atom("init")])
    loop_call = make_call(".", [env, intern_atom("zap_server_loop")])
    warm_stage_call = make_call(".", [env, intern_atom("zap_server_warm")])

    boot_doc = if has_warm {
      quote {
        @doc = """
          Generated by `use Server`: the boot stage — receives the
          config handshake from the starter, then enacts the
          `Server.Boot` verdict from `init/1`. `{:warming, step,
          state}` runs `warm/2` to completion BEFORE any mail is
          served.
          """
      }
    } else {
      quote {
        @doc = """
          Generated by `use Server`: the boot stage — receives the
          config handshake from the starter, then enacts the
          `Server.Boot` verdict from `init/1`. This struct declares no
          `warm/2`, so a `{:warming, …}` verdict exits loudly with
          `:missing_warm_callback` instead of masking the missing
          callback.
          """
      }
    }
    boot_fn = if has_warm {
      quote {
        pub fn zap_server_boot() -> Nil {
          boot_config = receive { handshake -> handshake }
          case unquote(init_call)(boot_config) {
            {:up, ready_state} -> unquote(loop_call)(ready_state)
            {:warming, warm_step, warming_state} -> unquote(warm_stage_call)(warm_step, warming_state)
            {:down, refusal_reason} -> Process.exit_with(refusal_reason)
          }
        }
      }
    } else {
      quote {
        pub fn zap_server_boot() -> Nil {
          boot_config = receive { handshake -> handshake }
          case unquote(init_call)(boot_config) {
            {:up, ready_state} -> unquote(loop_call)(ready_state)
            {:warming, _warm_step, _warming_state} -> Process.exit_with(:missing_warm_callback)
            {:down, refusal_reason} -> Process.exit_with(refusal_reason)
          }
        }
      }
    }

    [boot_doc, receives_attribute(config_type), boot_fn]
  }

  macro build_warm_decl(env :: Expr, state_type :: Expr) -> Expr {
    warm_call = make_call(".", [env, intern_atom("warm")])
    loop_call = make_call(".", [env, intern_atom("zap_server_loop")])
    close_call = make_call(".", [env, intern_atom("zap_server_close")])

    quote {
      @doc = """
        Generated by `use Server`: the staged warm-up — enacts the
        `Server.Next` verdict from `warm/2` before the first request
        is admitted. `{:idle, state}` keeps serving (hibernation is
        not yet distinct from `{:continue, state}` —
        docs/server-design.md §10).
        """

      pub fn zap_server_warm(warm_step :: Atom, warming_state :: unquote(state_type)) -> Nil {
        case unquote(warm_call)(warm_step, warming_state) {
          {:continue, warmed_state} -> unquote(loop_call)(warmed_state)
          {:idle, warmed_state} -> unquote(loop_call)(warmed_state)
          {:close, warm_close_reason, warmed_state} -> unquote(close_call)(warm_close_reason, warmed_state)
        }
      }
    }
  }

  macro build_loop_decls(env :: Expr, request_type :: Expr, responder_type :: Expr, state_type :: Expr) -> Expr {
    respond_call = make_call(".", [env, intern_atom("respond")])
    loop_call = make_call(".", [env, intern_atom("zap_server_loop")])
    close_call = make_call(".", [env, intern_atom("zap_server_close")])
    loop_doc = quote {
      @doc = """
        Generated by `use Server`: the serve loop — receive a
        `Call(R)` request envelope (the token-less `receive` decodes
        through the `@receives` annotation), build its
        `Server.Responder`, ask `respond/3` for a verdict, enact it,
        and tail-recurse with the next state.
        """
    }
    loop_fn = quote {
      pub fn zap_server_loop(server_state :: unquote(state_type)) -> Nil {
        served_envelope = receive { request_envelope -> request_envelope }
        served_responder = (Server.responder_for(served_envelope) :: unquote(responder_type))
        case unquote(respond_call)(served_envelope.request, served_responder, server_state) {
          {:reply, reply_value, replied_state} ->
            {
              _replied = Server.respond(served_responder, reply_value)
              unquote(loop_call)(replied_state)
            }
          {:accepted, accepted_state} -> unquote(loop_call)(accepted_state)
          {:closing, closing_value, closing_reason, closing_state} ->
            {
              _replied = Server.respond(served_responder, closing_value)
              unquote(close_call)(closing_reason, closing_state)
            }
          {:abort, abort_reason, aborted_state} -> unquote(close_call)(abort_reason, aborted_state)
        }
      }
    }

    [loop_doc, receives_attribute(make_call("Call", [request_type])), loop_fn]
  }

  macro build_close_decl(env :: Expr, state_type :: Expr, has_shutdown :: Expr) -> Expr {
    shutdown_call = make_call(".", [env, intern_atom("shutdown")])

    if has_shutdown {
      quote {
        @doc = """
          Generated by `use Server`: the close path — runs the
          struct's `shutdown/2`, then terminates with the close
          reason: `:normal` returns (a clean exit that never kills a
          linked, non-trapping caller), any other reason exits
          abnormally and propagates over links. NOT guaranteed on
          brutal kills (see the struct docs); real cleanup belongs in
          a monitor.
          """

        pub fn zap_server_close(close_reason :: Atom, closing_state :: unquote(state_type)) -> Nil {
          unquote(shutdown_call)(close_reason, closing_state)
          case close_reason {
            :normal -> nil
            _ -> Process.exit_with(close_reason)
          }
        }
      }
    } else {
      quote {
        @doc = """
          Generated by `use Server`: the close path — this struct
          declares no `shutdown/2`, so closing terminates directly:
          `:normal` returns (a clean exit that never kills a linked,
          non-trapping caller), any other reason exits abnormally and
          propagates over links.
          """

        pub fn zap_server_close(close_reason :: Atom, _closing_state :: unquote(state_type)) -> Nil {
          case close_reason {
            :normal -> nil
            _ -> Process.exit_with(close_reason)
          }
        }
      }
    }
  }

  macro build_start_link_decl(env :: Expr, config_type :: Expr, request_type :: Expr) -> Expr {
    entry_capture = make_call("&", [intern_atom("zap_server_entry"), 0, elem(env, 2)])

    quote {
      @doc = """
        Generated by `use Server`: linked start — spawn the generated
        entry atomically linked to the caller, send `config` as the
        boot handshake, and return the typed `Pid(Call(R))` handle. A
        refusing `init` (`{:down, reason}`) exits the server with
        `reason`; a non-`:normal` refusal propagates over the link.
        """

      pub fn start_link(config :: unquote(config_type)) -> Pid(Call(unquote(request_type))) {
        spawned_server = Process.spawn_link(unquote(entry_capture))
        _config_sent = Process.send((Pid.of(spawned_server.raw) :: Pid(unquote(config_type))), config)
        (Pid.of(spawned_server.raw) :: Pid(Call(unquote(request_type))))
      }
    }
  }

  macro build_start_decl(env :: Expr, config_type :: Expr, request_type :: Expr) -> Expr {
    entry_capture = make_call("&", [intern_atom("zap_server_entry"), 0, elem(env, 2)])

    quote {
      @doc = """
        Generated by `use Server`: unlinked start — for a caller that
        observes the server from outside its failure domain. Same
        handshake and typed handle as `start_link`, no link.
        """

      pub fn start(config :: unquote(config_type)) -> Pid(Call(unquote(request_type))) {
        spawned_server = Process.spawn(unquote(entry_capture))
        _config_sent = Process.send((Pid.of(spawned_server.raw) :: Pid(unquote(config_type))), config)
        (Pid.of(spawned_server.raw) :: Pid(Call(unquote(request_type))))
      }
    }
  }

  macro build_start_monitor_decl(env :: Expr, config_type :: Expr, request_type :: Expr) -> Expr {
    entry_capture = make_call("&", [intern_atom("zap_server_entry"), 0, elem(env, 2)])

    quote {
      @doc = """
        Generated by `use Server`: monitored start — spawn the
        generated entry with an atomically-installed monitor, send
        `config` as the boot handshake, and return `{handle, ref}`.
        The monitor fires a `DOWN` carrying the server's exit reason —
        including an `init` refusal's `{:down, reason}`.
        """

      pub fn start_monitor(config :: unquote(config_type)) -> {Pid(Call(unquote(request_type))), Process.Ref} {
        {spawned_server, boot_monitor} = Process.spawn_monitor(unquote(entry_capture))
        _config_sent = Process.send((Pid.of(spawned_server.raw) :: Pid(unquote(config_type))), config)
        {(Pid.of(spawned_server.raw) :: Pid(Call(unquote(request_type)))), boot_monitor}
      }
    }
  }
}
