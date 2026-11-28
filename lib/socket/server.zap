@doc = """
  `Socket.Server` — a socket-server INSTANCE in the ThousandIsland/Ranch
  mold, built on the generic `Server` abstraction (`lib/server.zap`).
  `Socket.Server` IS the server: it carries `use Server`, its
  `init`/`respond` callbacks hold the authoritative pool state
  (`Socket.Server.Pool`) and serve the typed `Socket.Server.Command`
  protocol, and the handle `start_link` returns is the instance's own
  typed `Pid(Call(Socket.Server.Command))`. One call starts the whole
  thing; the instance OWNS its listener(s), its acceptor process(es),
  and the spawning of per-connection handlers.

  ## The idiomatic consumer shape: `use Socket.Server`

  A socket server is a struct that carries `use Socket.Server` and
  writes ONE callback — the per-connection entry, written against the
  `Socket.Stream` PROTOCOL (`lib/socket/stream.zap`), so the handler
  is transport-generic and unit-testable with any in-memory
  `Socket.Stream` implementor:

      pub struct MyApp.Server {
        use Socket.Server

        pub fn handle_connection(connection :: Socket.Stream) -> Nil {
          serve(connection)
        }
      }

      server = MyApp.Server.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(8080)})
      bound = Socket.Server.port(server)       # the OS-assigned port for a `0` bind
      report = Socket.Server.probe(server)     # live/draining/at_capacity/port snapshot
      _report = Socket.Server.drain(server)    # graceful: stop accepting, let handlers finish
      _report = Socket.Server.stop(server)     # immediate: force-close in-flight handlers

  The using-macro checks the callback contract at compile time
  (`handle_connection/1` taking a `Socket.Stream` — a missing or
  mistyped callback is a loud `use`-site error) and generates the
  adoption entry plus thin `start_link(options)`/`start(options)`
  starters into the host; the entry adopts the moved concrete
  `Socket` and BOXES it as a `Socket.Stream` at the callback call
  (the handoff wire stays concretely typed — a boxed existential is
  in-process machinery, never a message); everything else stays
  HERE — `port`, `probe`,
  `drain`, and `stop` take the returned handle, and any process
  holding it may drive the `Socket.Server.Command` protocol directly:
  `probe` IS `(Server.request(server, Socket.Server.Command.Probe) ::
  Socket.Server.Report)`.

  ## The connection handler (the two-argument primitive)

  The generated starters are thin over the two-argument primitive,
  which stays public and is an ORDINARY FUNCTION (Elixir needs no
  macro for `start_link`, and neither does Zap):
  `start_link(handler, options)` takes the per-connection entry as a
  FUNCTION CAPTURE (`&Struct.function/0` — the
  `Task.async`/`Process.spawn` shape): a zero-parameter function the
  instance `spawn_link`s once per accepted connection. The handler is
  an ordinary runtime VALUE — a function is a CODE address, identical
  in every process of this one binary, so it travels to each acceptor
  as a message right after the acceptor's
  `Socket.Server.Handshake` (CAPTURING closures still cannot cross a
  process: their environment lives on the sender's heap). The accepted
  `Socket` then reaches the fresh handler process by MOVE
  (`Process.send_move` — owner-executed handoff), and the handler
  ADOPTS it as its first act:

      pub fn handler_entry() -> Nil {
        conn = receive Socket {
          moved_connection -> moved_connection
        }
        serve(conn)
      }

  `use Socket.Server` generates exactly this adoption preamble
  (`zap_socket_entry/0`) around the host's `handle_connection/1`, so
  a `use`-form host never writes it.

  The contract is the same for both transports: the `Socket` a
  handler adopts is ready to use. For a `Tls` transport the acceptor
  only ACCEPTS (`Tls.transport_accept`) and moves the still-pending
  connection to a fresh `Socket.Server`-owned connection process, which
  completes the TLS handshake there — within `handshake_timeout_ms` of
  the accept — then moves the established `Socket` to itself and calls
  the handler, whose `receive Socket` adopts it. The acceptor therefore
  never waits on a client's handshake: a slow, distant, or silent client
  holds its own connection process; one whose handshake fails or times
  out is closed before any handler code runs. Each in-flight handshake
  does occupy one thread of the runtime's shared blocking pool (64 by
  default, `ZAP_BLOCKING_MAX_THREADS`), which also runs every socket
  accept, `recv` and `send` — so more simultaneous slow or silent
  handshakes than the pool has threads delay the acceptor's next accept,
  and all other socket I/O, until handshakes finish or reach
  `handshake_timeout_ms`.

  Handlers do NOT trap: a handler crash arrives at its acceptor as an
  EXIT signal and is reaped into a retirement — one bad connection can
  never take down the instance, and the crashed connection's fd is
  reclaimed by the handler's teardown sweep.

  ## Instance topology

  `start_link` starts the INSTANCE PROCESS — `Socket.Server`'s own
  generated server entry (`use Server` reads `init`/`respond` and
  generates the machinery), the returned handle — linked to the
  CALLER, then spawns `pool_size` ACCEPTORS, each of which traps
  exits, links itself to the instance process, binds ITS OWN listener,
  and runs the accept loop: reap dead handlers, honor a drain order,
  hold at the shared capacity gate, otherwise accept (bounded by
  `accept_poll_ms`), `spawn_link` the connection's process (the baked
  handler entry, or for `Tls` the TLS connection entry that runs the
  handshake first), move it the connection, and record the admission.
  The acceptors stay free to BLOCK where only they can — in
  `Socket.accept`/`Tls.transport_accept` (each owns its listener fd;
  neither ever waits on a client's bytes) and in their signal waits
  (connection processes are `spawn_link`ed to their acceptor) — and
  translate every observation
  into a typed request against the instance process, which owns no
  sockets: every fd stays with the acceptors (listeners) and the
  handlers (connections), so the instance process is pure bookkeeping
  and killing it can never leak a connection.

  The instance process is the LINK HUB, so failure and shutdown
  cascade correctly from the one handle:

  - handler crash → trapped by its acceptor, reaped, isolated;
  - acceptor crash → kills the linked instance process → propagates to
    the owner (and every other acceptor sees the instance process die
    and exits `:noproc` on its next request) — the instance is one
    failure domain, restarted whole by a supervisor above it;
  - instance-process crash → every trapping acceptor's next request
    exits `:noproc`, tearing the acceptors (and their linked handlers)
    down loudly;
  - owner crash → kills the linked instance process → the instance
    collapses with its owner (`start_link` semantics); use `start` to
    observe an instance from outside its failure domain;
  - graceful `drain`/`stop` → no kill travels the links: acceptors
    finish, the LAST one's `Drained` request draws the `{:closing, …}`
    verdict, and the instance process RETURNS — a `:normal` exit the
    blocking `drain`/`stop` observe via monitor.

  `Server.stop(server)` (a `:normal` exit signal) is a no-op on the
  non-trapping instance process — stop the instance with
  `Socket.Server.stop` or `Socket.Server.drain`, which also BLOCK
  until it is fully down.

  ## Draining and capacity

  `drain` gives in-flight handlers `shutdown_timeout_ms` to finish;
  `stop` is the same choreography with a ZERO grace. Either way each
  acceptor closes its listener immediately (new connects are refused),
  waits out the grace for ITS OWN handlers, has the instance process
  force-kill its stragglers (`ForceClose` kills only the requester's
  handlers, so one acceptor's deadline never cuts a sibling's
  in-flight connection short), and reaps every victim before retiring
  — every connection fd is reclaimed exactly once. `max_connections`
  is a POOL-WIDE cap served by the one instance process: at the cap
  every acceptor parks (kill- and drain-responsive) until a handler
  exit frees a slot, so a burst is absorbed by the kernel backlog
  rather than accepted-then-reset.

  ## Acceptor pools (`pool_size > 1`)

  A pool binds every acceptor's own listener to the SAME port via
  `SO_REUSEPORT`: the first acceptor binds the configured address
  (port `0` = ephemeral) and reports the OS-assigned port to the
  instance process (`Socket.Server.port` reads it back); its siblings
  bind that same port. Linux hash-balances connections across the
  pool; Darwin accepts the multi-bind but does not guarantee balance —
  assert TOTALS, never per-acceptor distribution. TLS transports
  support a single acceptor only (no `reuse_port` on the TLS bind
  path); `pool_size > 1` with a `Tls` transport fails loudly with
  `:tls_pool_unsupported`.
  """

@available_on(:network)

pub struct Socket.Server {
  use Server

  # ------------------------------------------------------------------
  # The server callbacks — what `use Server` reads to generate the
  # instance process (entry/boot/loop/close + the `start_link/1`,
  # `start/1`, `start_monitor/1` starters `launch_linked`/
  # `launch_unlinked` spawn through).
  # ------------------------------------------------------------------

  @doc = """
    Comes up immediately with an empty pool: no live handlers, not
    draining, the configured grace armed, no bound port yet, and the
    full acceptor pool outstanding (`Socket.Server.acceptor_count` —
    the same normalization the spawn path applies).
    """

  @available_on(:network)

  pub fn init(options :: Socket.ServerOptions) -> Server.Boot(Socket.Server.Pool) {
    {:up, %Socket.Server.Pool{handlers: (List.new_empty(8) :: List(Socket.Server.Handler)), draining: false, grace_ms: options.shutdown_timeout_ms, port: 0, acceptors_live: Socket.Server.acceptor_count(options), options: options}}
  }

  @doc = """
    Serves one `Socket.Server.Command` and replies the post-command
    `Socket.Server.Report` snapshot (the sender identified through
    `responder.reply_to` — the reified caller address, so per-acceptor
    choreography needs no pid lists on the wire):

    - `Bound(port)` — record the first acceptor's OS-assigned port;
    - `Admit(pid)` — track the handler under the sending acceptor;
    - `Reaped(pid)` — a live handler retires (dropped from the live
      set); any other origin is a shutdown order and sets `draining`;
    - `Probe` — reply the snapshot unchanged;
    - `Drain` — mark draining with the grace already in force (the
      configured `shutdown_timeout_ms`);
    - `Stop` — mark draining with a ZERO grace (immediate force-close);
    - `ForceClose` — `Process.kill` the SENDER's still-live handlers;
      the live set is NOT emptied here — each victim's EXIT is reaped
      by its acceptor and arrives back as `Reaped(victim)`, keeping
      retirement single-sourced on the signal path;
    - `Drained` — the sending acceptor finished draining; the LAST
      `Drained` draws `{:closing, …}`: reply the final snapshot, then
      stop with reason `:normal`.
    """

  @available_on(:network)

  pub fn respond(command :: Socket.Server.Command, responder :: Server.Responder(Socket.Server.Report), pool :: Socket.Server.Pool) -> Server.Response(Socket.Server.Report, Socket.Server.Pool) {
    case command {
      Socket.Server.Command.Bound(bound_port) ->
        {
          bound_pool = %Socket.Server.Pool{handlers: pool.handlers, draining: pool.draining, grace_ms: pool.grace_ms, port: bound_port, acceptors_live: pool.acceptors_live, options: pool.options}
          {:reply, Socket.Server.report_of(bound_pool, responder.reply_to), bound_pool}
        }
      Socket.Server.Command.Admit(handler_pid) ->
        {
          admitted_pool = %Socket.Server.Pool{handlers: List.push(pool.handlers, %Socket.Server.Handler{owner: responder.reply_to, pid: handler_pid}), draining: pool.draining, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          {:reply, Socket.Server.report_of(admitted_pool, responder.reply_to), admitted_pool}
        }
      Socket.Server.Command.Reaped(source_pid) ->
        {
          reaped_pool = case Socket.Server.contains_handler(pool.handlers, source_pid, 0, List.length(pool.handlers)) {
            true -> %Socket.Server.Pool{handlers: Socket.Server.without_handler(pool.handlers, source_pid, 0, List.length(pool.handlers), (List.new_empty(List.length(pool.handlers)) :: List(Socket.Server.Handler))), draining: pool.draining, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
            false -> %Socket.Server.Pool{handlers: pool.handlers, draining: true, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          }
          {:reply, Socket.Server.report_of(reaped_pool, responder.reply_to), reaped_pool}
        }
      Socket.Server.Command.Probe -> {:reply, Socket.Server.report_of(pool, responder.reply_to), pool}
      Socket.Server.Command.Drain ->
        {
          draining_pool = %Socket.Server.Pool{handlers: pool.handlers, draining: true, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          {:reply, Socket.Server.report_of(draining_pool, responder.reply_to), draining_pool}
        }
      Socket.Server.Command.Stop ->
        {
          stopping_pool = %Socket.Server.Pool{handlers: pool.handlers, draining: true, grace_ms: 0, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          {:reply, Socket.Server.report_of(stopping_pool, responder.reply_to), stopping_pool}
        }
      Socket.Server.Command.ForceClose ->
        {
          _killed = Socket.Server.kill_owned(pool.handlers, responder.reply_to, 0, List.length(pool.handlers))
          {:reply, Socket.Server.report_of(pool, responder.reply_to), pool}
        }
      Socket.Server.Command.Drained ->
        {
          remaining_acceptors = pool.acceptors_live - 1
          retired_pool = %Socket.Server.Pool{handlers: pool.handlers, draining: pool.draining, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: remaining_acceptors, options: pool.options}
          case remaining_acceptors <= 0 {
            true -> {:closing, Socket.Server.report_of(retired_pool, responder.reply_to), :normal, retired_pool}
            false -> {:reply, Socket.Server.report_of(retired_pool, responder.reply_to), retired_pool}
          }
        }
    }
  }

  # ------------------------------------------------------------------
  # The instance starters and consumer surface.
  # ------------------------------------------------------------------

  @doc = """
    Starts a socket-server instance LINKED to the caller and returns
    its handle — the instance's own typed
    `Pid(Call(Socket.Server.Command))`. This two-argument form is the
    PRIMITIVE the generated `use Socket.Server` starters call — the
    using-macro is the idiomatic consumer shape (struct doc); reach
    for this form when the per-connection entry lives outside the
    starting struct. `connection_handler` is a
    zero-parameter function capture (`&Struct.function/0`) spawned once
    per accepted connection; it adopts its socket with a top-level
    `receive Socket { s -> s }` (struct doc). `options` carry the bind
    address, transport, pool size, capacity cap, and timing knobs
    (`Socket.ServerOptions`).

    This is an ORDINARY FUNCTION — Elixir needs no macro for
    `start_link`, and neither does Zap. The handler is a runtime
    `fn() -> Nil` VALUE that travels to each acceptor as a message
    (a function is a CODE address, identical in every process of this
    binary — `Socket.Server.Handshake`), so nothing about the start
    has to happen at compile time. This arity-2 form and the generated
    arity-1 `start_link(config)` (the `use Server` starter) are one
    name family dispatched by arity.

    The start is ack-less: the listener binds inside the first acceptor
    after this returns — `Socket.Server.port(server)` blocks until the
    bind is reported (and exits `:noproc` if binding failed, because a
    bind failure kills the acceptor, the linked instance process, and —
    being linked — the caller: a refused instance is LOUD, exactly like
    a refusing `init`).
    """

  @available_on(:network)

  pub fn start_link(connection_handler :: fn() -> Nil, options :: Socket.ServerOptions) -> Pid(Call(Socket.Server.Command)) {
    Socket.Server.launch(options, Socket.Server.start_link(options), connection_handler)
  }

  @doc = """
    `start_link` without the link: the instance process is started
    UNLINKED from the caller, for an owner that observes the instance
    from outside its failure domain (pair with `Process.monitor` on
    the returned handle). Everything else — topology, handle,
    `probe`/`drain`/`stop` — is identical. A plain function, exactly as
    `start_link` is; the generated arity-1 `start(config)` starter is
    the same name dispatched by arity.
    """

  @available_on(:network)

  pub fn start(connection_handler :: fn() -> Nil, options :: Socket.ServerOptions) -> Pid(Call(Socket.Server.Command)) {
    Socket.Server.launch(options, Socket.Server.start(options), connection_handler)
  }

  @doc = """
    The instance snapshot — live handler count, draining flag, capacity
    verdict, grace in force, and the bound port — as a synchronous
    `Probe` request. A thin, documented wrapper:
    `(Server.request(server, Socket.Server.Command.Probe) ::
    Socket.Server.Report)` is the same call. Failure surface is
    `Server.request`'s: a dead instance exits the caller `:noproc`.
    """

  @available_on(:network)

  pub fn probe(server :: Pid(Call(Socket.Server.Command))) -> Socket.Server.Report {
    Socket.Server.ask(server, Socket.Server.Command.Probe)
  }

  @doc = """
    The instance's bound listener port — the OS-assigned port when the
    options bound port `0`. The first acceptor reports it (`Bound`)
    right after binding, so this polls `Probe` until the report lands
    (bounded at 5000 ms, then exits `:timeout`); each poll is a
    parked request round-trip, never a busy spin. A failed bind kills
    the instance, so this exits `:noproc` instead of hanging.
    """

  @available_on(:network)

  pub fn port(server :: Pid(Call(Socket.Server.Command))) -> i64 {
    Socket.Server.await_port(server, Process.monotonic_millis() + 5000)
  }

  @doc = """
    Graceful shutdown: order the instance to DRAIN, then block until it
    is fully down. Every acceptor closes its listener within one accept
    poll (new connects refused), in-flight handlers get the configured
    `shutdown_timeout_ms` to finish, stragglers are force-killed at the
    deadline, and the instance process closes after the last acceptor
    retires — this returns once that `:normal` exit is observed (via
    an internal monitor; the caller's signal queue is never touched).
    Returns the snapshot taken when the drain order was accepted. A
    drained handle is DEAD: further requests exit `:noproc`
    (`Socket.Server.stop` after a completed `drain` is the one
    exception — see there).
    """

  @available_on(:network)

  pub fn drain(server :: Pid(Call(Socket.Server.Command))) -> Socket.Server.Report {
    Socket.Server.wind_down(server, Socket.Server.Command.Drain)
  }

  @doc = """
    Immediate shutdown: `drain` with a ZERO grace — every acceptor
    closes its listener within one accept poll and force-closes its
    in-flight handlers at once (each victim's teardown sweep reclaims
    its connection fd), then the instance exits and this returns. Same
    blocking behavior and return as `drain`. Stopping an
    already-stopped instance exits `:noproc` — reserve the handle's
    LAST use for one `drain` or one `stop`.
    """

  @available_on(:network)

  pub fn stop(server :: Pid(Call(Socket.Server.Command))) -> Socket.Server.Report {
    Socket.Server.wind_down(server, Socket.Server.Command.Stop)
  }

  # ------------------------------------------------------------------
  # The `use Socket.Server` code-generation layer.
  #
  # Everything below runs at COMPILE TIME: `__using__` registers the
  # `Socket.Server` before-compile hook, which enforces the
  # `handle_connection/1` contract through clause reflection
  # (`macro_error` at the `use` site — the CALLBACK-SET contract is
  # reflection-checked exactly as `use Server` enforces
  # `init`/`respond` in lib/server.zap, the machinery this mirrors;
  # the CONNECTION PARAMETER's contract is the `Socket.Stream`
  # protocol over the connection value) and splices the generated
  # adoption entry and the thin starters into the host.
  # ------------------------------------------------------------------

  @doc = """
    Imports `Socket.Server` into the calling struct and registers the
    `use Socket.Server` code generation: once the host's own
    declarations are in place, `__before_compile__` checks the
    `handle_connection/1` contract and generates the per-connection
    adoption entry (`zap_socket_entry/0`) and the
    `start_link(options)`/`start(options)` starters.
    """

  pub macro __using__(_opts :: Expr) -> Expr {
    struct_register_attribute(:before_compile)
    struct_put_attribute(:before_compile, "Socket.Server")

    quote {
      import Socket.Server
    }
  }

  @doc = """
    Generates the `use Socket.Server` machinery for a host struct.

    The contract — enforced through clause reflection with a
    compile-time error at the `use` site: the host declares
    `pub fn handle_connection(connection :: Socket.Stream) -> Nil`,
    the per-connection callback the instance runs in a FRESH process
    for every accepted connection, written against the
    `Socket.Stream` protocol. Spliced into the host:

    - `zap_socket_entry/0` — the per-connection entry (for `Tcp` the
      spawn target itself; for `Tls` run by the instance's connection
      process once the handshake is done): adopts the moved `Socket`
      (the `receive Socket { … }` preamble consumers of the
      two-argument primitive write by hand), then calls the host's
      `handle_connection/1` — the concrete `Socket` boxes as a
      `Socket.Stream` at that call.
    - `start_link(options)`, `start(options)` — thin over the
      two-argument primitive:
      `Socket.Server.start_link(&Host.zap_socket_entry/0, options)`
      (and `start`'s unlinked twin). Everything else stays on
      `Socket.Server` — `port`, `probe`, `drain`, and `stop` take the
      returned handle; the host gains no duplicates.
    """

  pub macro __before_compile__(env :: Expr) -> Decl {
    declared_functions = struct_functions(env)
    _handler_present = require_connection_callback(declared_functions)
    _handler_typed = require_socket_connection_param(function_clause_param_types(make_call("&", [intern_atom("handle_connection"), 1]), 0))

    list_concat(build_adoption_entry_decls(env), [build_use_start_link_decl(env), build_use_start_decl(env)])
  }

  macro require_connection_callback(declared_functions :: Expr) -> Expr {
    matches = for declared <- declared_functions, map_get(declared, :name, "") == "handle_connection" and map_get(declared, :arity, 0) == 1 { declared }

    if list_length(matches) > 0 {
      nil
    } else {
      macro_error("`use Socket.Server` requires a `pub fn handle_connection(connection :: Socket.Stream) -> Nil` callback — the per-connection entry the instance runs in a fresh process for every accepted connection")
    }
  }

  macro require_socket_connection_param(clause_types :: Expr) -> Expr {
    unannotated = for clause_type <- clause_types, clause_type == nil { clause_type }

    if list_length(unannotated) > 0 {
      macro_error("`use Socket.Server` requires `handle_connection/1` to annotate its connection parameter as the `Socket.Stream` protocol (`pub fn handle_connection(connection :: Socket.Stream) -> Nil`) — the generated adoption entry boxes the accepted connection as a `Socket.Stream` before calling the callback")
    } else {
      mistyped = for clause_type <- clause_types, type_name(clause_type) != "Socket.Stream" { clause_type }

      if list_length(mistyped) > 0 {
        macro_error("`use Socket.Server` requires `handle_connection/1` to take the connection as the `Socket.Stream` protocol (`pub fn handle_connection(connection :: Socket.Stream) -> Nil`) — found `" <> type_name(list_at(mistyped, 0)) <> "`; the instance moves each accepted `Socket` to the fresh handler process and the generated `zap_socket_entry/0` adopts it and boxes it as a `Socket.Stream` at the callback call (write your handler against the protocol; it stays testable with any in-memory `Socket.Stream` implementor)")
      } else {
        nil
      }
    }
  }

  macro build_adoption_entry_decls(env :: Expr) -> Expr {
    handle_connection_call = make_call(".", [env, intern_atom("handle_connection")])
    entry_doc = quote {
      @doc = """
        Generated by `use Socket.Server`: the per-connection entry.
        Adopts the connection moved to this process — by the acceptor
        for a `Tcp` transport, or for `Tls` by the instance's
        connection process once the handshake is done — with the
        `receive Socket { … }` preamble consumers of the two-argument
        primitive write by hand, then hands it to the host's
        `handle_connection/1`, boxing the concrete `Socket` as the
        `Socket.Stream` protocol at the call.
        """
    }
    entry_fn = quote {
      pub fn zap_socket_entry() -> Nil {
        adopted_connection = receive Socket {
          moved_connection -> moved_connection
        }
        unquote(handle_connection_call)(adopted_connection)
      }
    }

    [entry_doc, entry_fn]
  }

  macro build_use_start_link_decl(env :: Expr) -> Expr {
    entry_capture = make_call("&", [intern_atom("zap_socket_entry"), 0, elem(env, 2)])

    quote {
      @doc = """
        Generated by `use Socket.Server`: starts the socket-server
        instance LINKED to the caller, spawning this struct's
        `handle_connection/1` (through the generated
        `zap_socket_entry/0`) once per accepted connection. Thin over
        the two-argument `Socket.Server.start_link(handler, options)`;
        returns the same typed `Pid(Call(Socket.Server.Command))`
        handle — read the bound port with `Socket.Server.port`, and
        drive it with `Socket.Server.probe`/`drain`/`stop`.
        """

      pub fn start_link(options :: Socket.ServerOptions) -> Pid(Call(Socket.Server.Command)) {
        Socket.Server.start_link(unquote(entry_capture), options)
      }
    }
  }

  macro build_use_start_decl(env :: Expr) -> Expr {
    entry_capture = make_call("&", [intern_atom("zap_socket_entry"), 0, elem(env, 2)])

    quote {
      @doc = """
        Generated by `use Socket.Server`: `start_link(options)`
        without the link — the instance is started UNLINKED from the
        caller, for an owner observing it from outside its failure
        domain. Thin over the two-argument
        `Socket.Server.start(handler, options)`; same handle and
        consumer surface.
        """

      pub fn start(options :: Socket.ServerOptions) -> Pid(Call(Socket.Server.Command)) {
        Socket.Server.start(unquote(entry_capture), options)
      }
    }
  }

  # ------------------------------------------------------------------
  # Instance internals: the shared stand-up and the acceptor's own
  # machinery. `acceptor_main` is a STATIC, named, zero-parameter spawn
  # entry — the same one for every instance — because the per-instance
  # connection handler reaches it as a MESSAGE rather than being baked
  # into a generated entry closure at compile time. That is precisely
  # what makes the starters plain functions.
  # ------------------------------------------------------------------

  @doc = """
    The shared instance stand-up: validate the transport/pool
    combination, spawn the acceptor pool (each acceptor handshaked with
    the instance process's address, the options, and its index, then
    handed the connection handler), and return the instance handle.
    """

  fn launch(options :: Socket.ServerOptions, instance :: Pid(Call(Socket.Server.Command)), connection_handler :: fn() -> Nil) -> Pid(Call(Socket.Server.Command)) {
    _validated = Socket.Server.validate_transport(options)
    _spawned = Socket.Server.spawn_acceptors(options, instance, connection_handler, 0, Socket.Server.acceptor_count(options))
    instance
  }

  @doc = """
    The acceptor process body — the ONE static spawn entry every
    `Socket.Server` acceptor runs. Traps exits FIRST (so handler deaths
    and the instance process's own death arrive as reapable signals),
    receives its `Socket.Server.Handshake` (instance address, options,
    acceptor index) and then the per-connection HANDLER (its own
    receive phase — a function is only a bare, sendable code address in
    top-level message position; see the handshake struct's doc), links
    itself to the instance process (the link hub — struct doc),
    resolves and binds its listener, reports the bound port when it is
    the first acceptor, and enters the accept loop. A bind failure
    exits with the bind error's reason — killing the linked instance
    process and, through it, a linked owner: a refused instance is
    loud.
    """

  @available_on(:network)

  fn acceptor_main() -> Nil {
    _trapped = Process.trap_exit(true)
    handshake = receive Socket.Server.Handshake {
      acceptor_handshake -> acceptor_handshake
    }
    connection_handler = receive fn() -> Nil {
      handed_handler -> handed_handler
    }
    instance = (Pid.of(handshake.instance) :: Pid(Call(Socket.Server.Command)))
    _linked = Process.link(instance)
    bind_address = Socket.Server.resolve_bind_address(instance, handshake.options, handshake.index, Process.monotonic_millis() + 5000)
    case Socket.Server.bind_listener(handshake.options, bind_address) {
      Result.Error(bind_error) -> Process.exit_with(bind_error.reason)
      Result.Ok(listener) ->
        {
          _reported = Socket.Server.report_bound(instance, listener, handshake.index)
          Socket.Server.acceptor_loop(connection_handler, instance, handshake.options, listener)
        }
    }
  }

  @doc = """
    One accept-loop turn: reap dead handlers / observe a drain order,
    then either drain (close the listener, let the in-flight handlers
    finish under the grace in force, force-close stragglers, retire)
    or accept the next connection (subject to the pool-wide capacity
    gate) and hand it — by MOVE — to a freshly `spawn_link`ed process
    (`hand_off`).

    Deliberately a SINGLE self-recursive function: every "keep serving"
    step is a tail call to `acceptor_loop` ITSELF, which the compiler
    loopifies into a CONSTANT-STACK loop; splitting the turn across
    mutually-recursive helpers would defeat the self-recursion TCO and
    grow one fiber-stack frame per accepted connection — a latent DoS
    on a long-lived server. The drain arm RETURNS (never
    `Process.exit_with(:normal)`, which is abnormal-by-design and would
    kill the linked instance process mid-close).
    """

  fn acceptor_loop(connection_handler :: fn() -> Nil, instance :: Pid(Call(Socket.Server.Command)), options :: Socket.ServerOptions, listener :: Socket.Listener) -> Nil {
    _reaped = Socket.Server.reap_signals(instance)
    turn = Socket.Server.ask(instance, Socket.Server.Command.Probe)
    case turn.draining {
      true ->
        {
          _closed = Socket.Listener.close(listener)
          _retired = Socket.Server.drain_acceptor(instance, turn.grace_ms)
          nil
        }
      false ->
        case turn.at_capacity {
          true ->
            {
              _waited = Socket.Server.wait_for_slot(instance, options.accept_poll_ms)
              Socket.Server.acceptor_loop(connection_handler, instance, options, listener)
            }
          false ->
            case Socket.Server.accept_next(options, listener) {
              Result.Ok(conn) ->
                {
                  handler = Socket.Server.hand_off(options, connection_handler, conn)
                  _admitted = Socket.Server.ask(instance, Socket.Server.Command.Admit(handler))
                  Socket.Server.acceptor_loop(connection_handler, instance, options, listener)
                }
              Result.Error(_accept_error) -> Socket.Server.acceptor_loop(connection_handler, instance, options, listener)
            }
        }
    }
  }

  @doc = """
    Accept one connection over the instance's transport, bounded by the
    accept poll: `Socket.accept` for `Tcp`; `Tls.transport_accept` for
    `Tls`, which accepts the TCP connection WITHOUT its handshake and
    returns it pending, carrying its own deadline `handshake_timeout_ms`
    from now — the handshake runs later, in the connection's own process
    (`tls_connection_main`), so the acceptor never waits on a client's
    handshake and no handshake is bounded by its poll (each in-flight
    handshake does hold a thread of the shared blocking pool, which this
    accept also needs — see the module doc). An `:etimedout` on a quiet poll is
    the loop's heartbeat; any other accept failure is an error the loop
    simply re-loops past (a failed accept leaks no fd).
    """

  fn accept_next(options :: Socket.ServerOptions, listener :: Socket.Listener) -> Result(Socket, Socket.Error) {
    case options.transport {
      Socket.Server.Transport.Tcp -> Socket.accept(listener, options.accept_poll_ms)
      Socket.Server.Transport.Tls(_config) -> Tls.transport_accept(listener, options.accept_poll_ms, options.handshake_timeout_ms)
    }
  }

  @doc = """
    Start the process that serves one accepted connection, MOVE the
    connection to it, and return its pid (`spawn_link`ed to this acceptor,
    so its exit is reaped like any handler's). A `Tcp` connection goes
    straight to a fresh handler process, whose first act is its
    `receive Socket`. A `Tls` connection is still PENDING its handshake, so
    it goes to a fresh `Socket.Server.tls_connection_main/0` instead, which
    is handed the handler first (two ordered sends into its otherwise-empty
    mailbox, as an acceptor's own stand-up is): that process completes the
    handshake and only then runs the handler, so the handler's contract is
    the same for both transports.
    """

  fn hand_off(options :: Socket.ServerOptions, connection_handler :: fn() -> Nil, conn :: Socket) -> Pid {
    case options.transport {
      Socket.Server.Transport.Tcp ->
        {
          handler = Process.spawn_link(connection_handler)
          _moved = Process.send_move((Pid.of(handler.raw) :: Pid(Socket)), conn)
          handler
        }
      Socket.Server.Transport.Tls(_config) ->
        {
          connection = Process.spawn_link(&Socket.Server.tls_connection_main/0)
          _handler_sent = Process.send((Pid.of(connection.raw) :: Pid(fn() -> Nil)), connection_handler)
          _moved = Process.send_move((Pid.of(connection.raw) :: Pid(Socket)), conn)
          connection
        }
    }
  }

  @doc = """
    The process body of ONE `Tls` connection — the static spawn entry the
    acceptor starts for every accepted TLS connection (`hand_off`).
    Receives the per-connection handler (its own receive phase: a function
    is a bare, sendable code address only in top-level message position),
    then serves the connection with it (`serve_tls_connection`).
    """

  @available_on(:network)

  fn tls_connection_main() -> Nil {
    connection_handler = receive fn() -> Nil {
      handed_handler -> handed_handler
    }
    Socket.Server.serve_tls_connection(connection_handler)
  }

  @doc = """
    Receive the PENDING TLS connection and complete its server handshake
    HERE, in the connection's own process, within the deadline the
    connection was given at its accept
    (`Socket.ServerOptions.handshake_timeout_ms`): a slow, distant, or
    silent client holds only this process, and only until that deadline.
    On success move the established `Socket` to THIS process and run
    `connection_handler`, whose first act — its `receive Socket` — adopts
    it, exactly as a `Tcp` handler adopts a connection the acceptor moved.
    The handler is called through this function-typed parameter, the
    position a received function value is invoked from (the `Task.serve`
    shape). A failed or timed-out handshake has already closed the
    connection (`Tls.handshake` consumes it), so this returns without ever
    running the handler and the acceptor reaps the process's `:normal` exit
    like any finished handler's.
    """

  @available_on(:network)

  fn serve_tls_connection(connection_handler :: fn() -> Nil) -> Nil {
    pending = receive Socket {
      moved_connection -> moved_connection
    }
    case Tls.handshake(pending) {
      Result.Ok(established) ->
        {
          _moved = Process.send_move((Pid.of(Process.self().raw) :: Pid(Socket)), established)
          connection_handler()
        }
      Result.Error(_handshake_error) -> nil
    }
  }

  @doc = """
    Non-blocking drain of every pending signal (via the zero-deadline
    probe that never parks), reporting each to the instance process as
    a `Reaped` request: a live handler's exit retires it; anything else
    is a shutdown order and marks the pool draining. Recurses until no
    signal is pending, so a burst of handler deaths is fully reaped in
    one loop turn.
    """

  fn reap_signals(instance :: Pid(Call(Socket.Server.Command))) -> Bool {
    case :zig.ProcessRuntime.await_signal_timeout(0) {
      false -> true
      true ->
        {
          _report = Socket.Server.ask(instance, Socket.Server.Command.Reaped(Process.last_signal_from()))
          Socket.Server.reap_signals(instance)
        }
    }
  }

  @doc = """
    Park (once, up to the accept-poll quantum) while the pool is at its
    `max_connections` cap — the shed-by-not-accepting step. Blocks on
    the acceptor's signal queue only, so it stays kill- and
    drain-responsive while parked; any signal that arrives is reported
    as a `Reaped` request (a handler exit frees a slot; anything else
    marks the pool draining). The bounded park also covers the pool
    case where a SIBLING acceptor's handler frees the slot — this
    acceptor re-probes within one quantum.
    """

  fn wait_for_slot(instance :: Pid(Call(Socket.Server.Command)), accept_poll_ms :: i64) -> Bool {
    case :zig.ProcessRuntime.await_signal_timeout(accept_poll_ms) {
      false -> true
      true ->
        {
          _report = Socket.Server.ask(instance, Socket.Server.Command.Reaped(Process.last_signal_from()))
          true
        }
    }
  }

  @doc = """
    The acceptor's own drain: give ITS live handlers up to `grace_ms`
    to finish (reaping each exit as it arrives), have the instance
    process force-kill its stragglers at the deadline (`ForceClose` —
    victims are killed BEFORE any is reaped, so the reap count is
    sound), reap every victim, and retire with a `Drained` request —
    whose reply, for the LAST acceptor of the pool, is the instance's
    closing snapshot.
    """

  fn drain_acceptor(instance :: Pid(Call(Socket.Server.Command)), grace_ms :: i64) -> Socket.Server.Report {
    waited = Socket.Server.wait_for_handlers(instance, Process.monotonic_millis() + grace_ms)
    _emptied = case waited.sender_live <= 0 {
      true -> true
      false ->
        {
          killed = Socket.Server.ask(instance, Socket.Server.Command.ForceClose)
          Socket.Server.reap_victims(instance, killed.sender_live)
        }
    }
    Socket.Server.ask(instance, Socket.Server.Command.Drained)
  }

  @doc = """
    Wait until `deadline_ms` (an ABSOLUTE monotonic instant) for the
    calling acceptor's OWN live handlers (`sender_live`) to finish,
    reaping each exit signal into a `Reaped` request as it arrives.
    Returns as soon as the acceptor's share of the pool empties or the
    deadline passes; the remaining time is recomputed each turn, so a
    burst of finishing handlers can never extend the grace.
    """

  fn wait_for_handlers(instance :: Pid(Call(Socket.Server.Command)), deadline_ms :: i64) -> Socket.Server.Report {
    snapshot = Socket.Server.ask(instance, Socket.Server.Command.Probe)
    case snapshot.sender_live <= 0 {
      true -> snapshot
      false ->
        {
          remaining = deadline_ms - Process.monotonic_millis()
          case remaining <= 0 {
            true -> snapshot
            false ->
              case :zig.ProcessRuntime.await_signal_timeout(remaining) {
                false -> snapshot
                true ->
                  {
                    _report = Socket.Server.ask(instance, Socket.Server.Command.Reaped(Process.last_signal_from()))
                    Socket.Server.wait_for_handlers(instance, deadline_ms)
                  }
              }
          }
        }
    }
  }

  @doc = """
    Reap one EXIT signal at a time (blocking — every killed, linked
    handler is guaranteed to deliver its exit), reporting each to the
    instance process as a `Reaped` request, until the calling
    acceptor's own live count reaches zero. A stray signal from a
    non-handler never decrements the count, so it is consumed and the
    wait continues. Internal to `drain_acceptor`.
    """

  fn reap_victims(instance :: Pid(Call(Socket.Server.Command)), still_live :: i64) -> Bool {
    case still_live <= 0 {
      true -> true
      false ->
        {
          _arrived = Process.await_signal()
          report = Socket.Server.ask(instance, Socket.Server.Command.Reaped(Process.last_signal_from()))
          Socket.Server.reap_victims(instance, report.sender_live)
        }
    }
  }

  @doc = """
    The one seam every request goes through: a synchronous
    `Server.request` of `command_value` against the instance process,
    replied with the post-command `Socket.Server.Report` snapshot.
    Failure surface is `Server.request`'s: a dead instance exits the
    requester `:noproc` — loud, immediate, supervisor-restartable.
    """

  fn ask(server :: Pid(Call(Socket.Server.Command)), command_value :: Socket.Server.Command) -> Socket.Server.Report {
    (Server.request(server, command_value) :: Socket.Server.Report)
  }

  @doc = """
    Refuse the transport/pool combinations the bind path cannot honor:
    a `Tls` transport with `pool_size > 1` has no `reuse_port` bind, so
    it exits `:tls_pool_unsupported` LOUDLY at start rather than
    serving a silently smaller pool.
    """

  fn validate_transport(options :: Socket.ServerOptions) -> Bool {
    case options.transport {
      Socket.Server.Transport.Tcp -> true
      Socket.Server.Transport.Tls(_config) ->
        case Socket.Server.acceptor_count(options) > 1 {
          true -> Process.exit_with(:tls_pool_unsupported)
          false -> true
        }
    }
  }

  @doc = """
    The normalized acceptor-pool size: `pool_size`, with non-positive
    values treated as a single acceptor. The one normalization both
    ends share: `init` arms `acceptors_live` with it and the spawn
    path stands up exactly as many acceptors.
    """

  fn acceptor_count(options :: Socket.ServerOptions) -> i64 {
    case options.pool_size <= 0 {
      true -> 1
      false -> options.pool_size
    }
  }

  @doc = """
    Spawn the acceptors `index..total` — every one of them the SAME
    static entry (`Socket.Server.acceptor_main/0`) — and handshake each
    with its `Socket.Server.Handshake` (instance address, options,
    index) followed by the per-connection HANDLER: two ordered sends
    into the fresh, otherwise-empty mailbox (the config phase strictly
    precedes anyone else knowing the pid, so the untagged wire is
    unambiguous). The handler rides its own phase because a `fn`-typed
    struct FIELD would be the boxed `Callable` existential — see
    `Socket.Server.Handshake`'s doc.
    """

  fn spawn_acceptors(options :: Socket.ServerOptions, instance :: Pid(Call(Socket.Server.Command)), connection_handler :: fn() -> Nil, index :: i64, total :: i64) -> Bool {
    case index < total {
      false -> true
      true ->
        {
          acceptor = Process.spawn(&Socket.Server.acceptor_main/0)
          _handshake_sent = Process.send((Pid.of(acceptor.raw) :: Pid(Socket.Server.Handshake)), %Socket.Server.Handshake{instance: instance.raw, options: options, index: index})
          _handler_sent = Process.send((Pid.of(acceptor.raw) :: Pid(fn() -> Nil)), connection_handler)
          Socket.Server.spawn_acceptors(options, instance, connection_handler, index + 1, total)
        }
    }
  }

  @doc = """
    The address this acceptor binds. The FIRST acceptor binds the
    configured address as-is (port `0` = ephemeral). A SIBLING with a
    fixed configured port binds the same address directly; with an
    ephemeral configured port it polls the instance process until the
    first acceptor's `Bound` report lands (each poll a parked request
    round-trip), then binds the same host at the reported port —
    exiting `:bind_timeout` if no report arrives within the deadline.
    """

  fn resolve_bind_address(instance :: Pid(Call(Socket.Server.Command)), options :: Socket.ServerOptions, acceptor_index :: i64, deadline_ms :: i64) -> Socket.Address {
    case acceptor_index == 0 {
      true -> options.address
      false ->
        case options.address.port != 0 {
          true -> options.address
          false ->
            {
              reported_port = Socket.Server.ask(instance, Socket.Server.Command.Probe).port
              case reported_port != 0 {
                true -> Socket.Address.with_port(options.address, reported_port)
                false ->
                  case Process.monotonic_millis() >= deadline_ms {
                    true -> Process.exit_with(:bind_timeout)
                    false -> Socket.Server.resolve_bind_address(instance, options, acceptor_index, deadline_ms)
                  }
              }
            }
        }
    }
  }

  @doc = """
    Bind this acceptor's listener over the configured transport. A pool
    (`pool_size > 1`) binds with `reuse_port` so every acceptor's OWN
    listener shares the one port; a single acceptor binds plainly. The
    TLS bind parses the certificate material once into a configuration
    the listener and every connection still pending its handshake share
    by reference; its private key is scrubbed and freed when the last of
    them closes or completes.
    """

  fn bind_listener(options :: Socket.ServerOptions, bind_address :: Socket.Address) -> Result(Socket.Listener, Socket.Error) {
    case options.transport {
      Socket.Server.Transport.Tcp ->
        case Socket.Server.acceptor_count(options) > 1 {
          true -> Socket.listen(bind_address, options.backlog, %Socket.Options{reuse_port: true})
          false -> Socket.listen(bind_address, options.backlog)
        }
      Socket.Server.Transport.Tls(config) -> Tls.listen(bind_address, config, options.backlog)
    }
  }

  @doc = """
    Report the FIRST acceptor's OS-assigned listener port to the
    instance process (`Bound`), where `Socket.Server.port` reads it
    back; siblings report nothing (they bound the already-known port).
    """

  fn report_bound(instance :: Pid(Call(Socket.Server.Command)), listener :: Socket.Listener, acceptor_index :: i64) -> Bool {
    case acceptor_index == 0 {
      true ->
        {
          _report = Socket.Server.ask(instance, Socket.Server.Command.Bound(Socket.Listener.local_port(listener)))
          true
        }
      false -> true
    }
  }

  @doc = """
    Poll the instance snapshot until the `Bound` report lands (each
    poll a parked `Probe` round-trip), returning the bound port —
    or exit `:timeout` at the deadline. Internal to
    `Socket.Server.port`.
    """

  fn await_port(server :: Pid(Call(Socket.Server.Command)), deadline_ms :: i64) -> i64 {
    reported_port = Socket.Server.ask(server, Socket.Server.Command.Probe).port
    case reported_port != 0 {
      true -> reported_port
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> Process.exit_with(:timeout)
          false -> Socket.Server.await_port(server, deadline_ms)
        }
    }
  }

  @doc = """
    The shared body of `drain` and `stop`: install an internal
    death-watch on the instance process (monitor + correlated receive
    — the caller's signal queue is never touched), issue the shutdown
    order, then block until the instance process's exit is observed —
    bounded by the grace the order put in force plus a teardown
    allowance, exiting `:timeout` if the instance somehow fails to
    come down. Returns the snapshot taken when the order was accepted.
    """

  fn wind_down(server :: Pid(Call(Socket.Server.Command)), order :: Socket.Server.Command) -> Socket.Server.Report {
    _mark_prepared = :zig.ProcessRuntime.receive_mark_prepare()
    down_ref = Process.monitor(server)
    _mark_bound = :zig.ProcessRuntime.receive_mark_bind(down_ref.raw)
    accepted = Socket.Server.ask(server, order)
    outcome = :zig.ProcessRuntime.await_correlated(down_ref.raw, accepted.grace_ms + 10000)
    case outcome {
      1 ->
        {
          _demonitored = Process.demonitor(down_ref)
          accepted
        }
      _ ->
        {
          _flushed = :zig.ProcessRuntime.demonitor_flush(down_ref.raw)
          Process.exit_with(:timeout)
        }
    }
  }

  # ------------------------------------------------------------------
  # Pool bookkeeping — the pure state arithmetic behind `respond/3`.
  # ------------------------------------------------------------------

  @doc = """
    The observable snapshot of a pool, computed FOR a requester: the
    pool-wide live count, the requester's own share (`sender_live` —
    what an acceptor's drain waits on), the draining flag and grace in
    force, the capacity verdict against the pool-wide `max_connections`,
    and the bound port.
    """

  fn report_of(pool :: Socket.Server.Pool, sender :: Pid) -> Socket.Server.Report {
    live = List.length(pool.handlers)
    %Socket.Server.Report{live: live, sender_live: Socket.Server.owned_count(pool.handlers, sender, 0, live, 0), draining: pool.draining, at_capacity: Socket.Server.capacity_reached(live, pool.options.max_connections), grace_ms: pool.grace_ms, port: pool.port}
  }

  @doc = """
    The capacity gate arithmetic: a non-positive `max_connections`
    means UNBOUNDED (never at capacity); otherwise the cap is reached
    once the pool-wide live count meets it.
    """

  fn capacity_reached(live :: i64, max_connections :: i64) -> Bool {
    case max_connections <= 0 {
      true -> false
      false -> live >= max_connections
    }
  }

  @doc = """
    Whether `target` appears (by raw pid bits) among the tracked
    handlers in `handlers[index, total)`. Internal to `respond`'s
    `Reaped` classification.
    """

  fn contains_handler(handlers :: List(Socket.Server.Handler), target :: Pid, index :: i64, total :: i64) -> Bool {
    case index < total {
      true ->
        case List.at(handlers, index).pid.raw == target.raw {
          true -> true
          false -> Socket.Server.contains_handler(handlers, target, index + 1, total)
        }
      false -> false
    }
  }

  @doc = """
    Copy `handlers[index, total)` into `collected`, skipping every
    entry whose handler is `target` — the live set with one handler
    retired. Internal to `respond`'s `Reaped` arm.
    """

  fn without_handler(handlers :: List(Socket.Server.Handler), target :: Pid, index :: i64, total :: i64, collected :: List(Socket.Server.Handler)) -> List(Socket.Server.Handler) {
    case index < total {
      true ->
        {
          candidate = List.at(handlers, index)
          next_collected = case candidate.pid.raw == target.raw {
            true -> collected
            false -> List.push(collected, candidate)
          }
          Socket.Server.without_handler(handlers, target, index + 1, total, next_collected)
        }
      false -> collected
    }
  }

  @doc = """
    How many tracked handlers in `handlers[index, total)` are owned by
    `owner` — the requester's `sender_live` share of the pool.
    """

  fn owned_count(handlers :: List(Socket.Server.Handler), owner :: Pid, index :: i64, total :: i64, counted :: i64) -> i64 {
    case index < total {
      true ->
        {
          next_counted = case List.at(handlers, index).owner.raw == owner.raw {
            true -> counted + 1
            false -> counted
          }
          Socket.Server.owned_count(handlers, owner, index + 1, total, next_counted)
        }
      false -> counted
    }
  }

  @doc = """
    Send an untrappable `Process.kill` to every handler in
    `handlers[index, total)` owned by `owner`. Killing every victim
    BEFORE any is reaped is what makes the acceptor's reap loop sound:
    each killed (and linked) handler delivers exactly one EXIT to its
    acceptor. Internal to `respond`'s `ForceClose` arm.
    """

  fn kill_owned(handlers :: List(Socket.Server.Handler), owner :: Pid, index :: i64, total :: i64) -> Bool {
    case index < total {
      true ->
        {
          tracked = List.at(handlers, index)
          _killed = case tracked.owner.raw == owner.raw {
            true -> Process.kill(tracked.pid)
            false -> false
          }
          Socket.Server.kill_owned(handlers, owner, index + 1, total)
        }
      false -> true
    }
  }
}
