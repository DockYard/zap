@doc = """
  The acceptor's HANDLE onto its pool manager — what `Socket.Server.init`
  returns and every policy function takes. It is a handle, not the pool: the
  authoritative pool state (live handler pids, draining flag) lives in the
  `Socket.Server.Manager` server process (`Socket.Server.Pool`), and every
  policy function is a typed `Server.request` against it.

  - `manager` — the manager server's pid (type-erased; the policy functions
    re-ascribe the `Pid(Call(Socket.Server.Command))` handle at each request).
  - `options` — the fixed `Socket.ServerOptions`, carried locally so the
    acceptor's loop can read `accept_poll_ms` (and the drain its grace) without
    a request round-trip.

  Construct with `Socket.Server.init`. The handle is freely copyable — every
  copy observes the SAME pool — and becomes TERMINAL after
  `Socket.Server.drain` (the drain tail closes the manager; a policy call on a
  drained handle exits `:noproc`).
  """

@available_on(:network)

pub struct Socket.ServerState {
  manager :: Pid
  options :: Socket.ServerOptions
}

@doc = """
  `Socket.Server` — the acceptor/handler server pattern, built ON TOP of the
  generic `Server` abstraction (`lib/server.zap`). The pool bookkeeping that
  was once threaded through the acceptor's loop as plain data is now held by a
  dedicated POOL MANAGER — `Socket.Server.Manager`, a `use Server` server whose
  state is the `Socket.Server.Pool` — and every policy function here is the
  acceptor-side translation of an observation into a typed
  `Server.request(manager, Socket.Server.Command...)` returning the
  `Socket.Server.Report` snapshot.

  The split follows the blocking-accept constraint: only the ACCEPTOR process
  can block in `Socket.accept` (it owns the listener fd), and only the acceptor
  receives the pattern's signals (handlers are `spawn_link`ed to it, and the
  supervisor's shutdown order is addressed to it). So the acceptor keeps the
  ~20-line loop that `accept`s, `spawn_link`s a handler, and `send_move`s it
  the connection — while the manager serves the pool protocol: admissions and
  reaped-signal classifications arrive as requests, and stats (live count,
  draining flag, capacity verdict) are served back as snapshots.

  ## The acceptor/handler topology

  A supervised ACCEPTOR process OWNS the listener and TRAPS EXITS — it is the
  connection mini-supervisor. It loops:

      state = Socket.Server.reap_signals(state)          # reap dead handlers / see shutdown
      case Socket.Server.draining?(state) {
        true  ->                                          # drain (Job 4): close the listener so
          {                                               # new connects are refused, then let the
            _closed  = Socket.Listener.close(listener)     # in-flight handlers finish (grace) and
            _drained = Socket.Server.drain(state)          # force-kill any stragglers, then exit.
            Process.exit_with(:normal)
          }
        false ->
          case Socket.Server.at_capacity?(state) {         # capacity (Job 5): at the cap, STOP
            true  -> loop(Socket.Server.wait_for_slot(state))  # ACCEPTING — park until a slot frees.
            false ->
              case Socket.accept(listener, state.options.accept_poll_ms) {
                Result.Ok(conn) ->
                  {
                    handler = Process.spawn_link(&MyServer.handler_entry/0)
                    _moved  = Process.send_move((Pid.of(handler) :: Pid(Socket)), conn)
                    loop(Socket.Server.admitted(state, handler))
                  }
                Result.Error(_e) -> loop(state)           # :etimedout on a quiet poll — just re-loop
              }
          }
      }

  Write the loop as a SINGLE self-recursive function — every "keep serving" step
  a tail call to the loop ITSELF, exactly as above. The compiler loopifies a
  self-tail-call into a CONSTANT-STACK loop, so one acceptor serves an UNBOUNDED
  number of connections without growing its fiber stack. Do NOT split the turn
  into two mutually-recursive functions (a `loop` ⇄ `accept_next` pair): a tail
  call to a DIFFERENT function is not tail-call-optimized (the compiler rewrites
  only a self-tail-call), so it stays an ordinary `call + ret` that grows one
  fiber-stack frame per accept — a long-lived acceptor then OVERFLOWS its stack
  at high connection counts (a latent denial of service).

  Each accepted `Socket` is handed to a FRESH handler by `Process.send_move`
  (`controlling_process` — owner-executed handoff); the handler ADOPTS it with a
  top-level `receive Socket { s -> s }` and serves it. Handlers do NOT trap: a
  handler crash arrives at the acceptor as an EXIT signal, is reaped by
  `reap_signals` (a `Reaped` request retiring it from the manager's live set),
  and NEVER propagates — one bad connection cannot take down the server, and its
  socket fd is reclaimed by the handler's teardown sweep.

  ## The manager's lifetime

  `init` traps exits, then `start_link`s the manager, so the manager lives and
  dies with its acceptor:

  - a MANAGER crash (it is pure bookkeeping — this should never happen) arrives
    at the trapping acceptor as a reapable signal, and the acceptor's very next
    request exits `:noproc` — loud, and under a supervisor the whole
    listener+acceptor+manager unit restarts fresh;
  - an ACCEPTOR crash kills the linked, non-trapping manager with it (and the
    linked handlers — the honest S3 blast radius below);
  - the GRACEFUL path closes the manager explicitly: the tail of `drain` sends
    `Close`, the manager replies its final snapshot and returns `:normal` — a
    clean exit that never kills the linked, trapping acceptor. A drained
    `Socket.ServerState` is therefore TERMINAL: the acceptor's next act is to
    exit, matching every in-tree loop.

  ## Blast radius (honest S3 scope)

  Because handlers are `spawn_link`ed to the ACCEPTOR (not a separate connection
  supervisor), a HANDLER crash is isolated, but an ACCEPTOR crash kills its
  linked handlers and every connection fd is reclaimed with it. The Ranch-style
  separate connection-supervisor (handlers survive an acceptor restart) needs a
  dynamic-children supervisor variant and is future work; the acceptor here is a
  `:permanent` child of an ordinary `Supervisor`, so an acceptor crash is
  restarted by the tree (a fresh listener + acceptor + manager), not silently
  lost.

  ## Graceful drain and admission capping

  Two policies extend the loop:

  - **Drain (Job 4)** — when the acceptor observes a shutdown order it CLOSES
    the listener (new connects get `ECONNREFUSED`), then `Socket.Server.drain`
    gives the in-flight handlers up to `shutdown_timeout_ms`
    (`wait_for_handlers`) to finish and force-kills any stragglers
    (`force_close_stragglers`) so every connection fd is reclaimed, and finally
    closes the manager — the acceptor then exits.
  - **Capacity (Job 5)** — with a non-zero `max_connections`, the acceptor
    checks `Socket.Server.at_capacity?` before accepting; at the cap it parks in
    `wait_for_slot` (STOP ACCEPTING) until a handler EXIT frees a slot, so served
    concurrency never exceeds the cap and bursts are absorbed by the kernel
    backlog rather than accepted-then-reset.

  ## Running a reuse_port acceptor pool (Job 6)

  One acceptor is a single core of accept throughput. To scale accepts across
  cores WITHOUT a shared listener (which would need listener multi-ownership —
  deferred), run a POOL of N acceptors, each OWNING ITS OWN listener fd bound to
  the SAME port via `SO_REUSEPORT` (`Socket.listen(address, backlog,
  %Socket.Options{reuse_port: true})`). Single-owner Decision B still holds — each
  acceptor owns its own fd (and its own manager); nothing is shared, and no
  kernel change is needed.

  - **Port coordination** — the FIRST acceptor binds port `0` (an ephemeral port)
    with `reuse_port` and reports the OS-assigned port; the REST bind that SAME
    port with `reuse_port`. A parent/pool-supervisor binds the first, learns the
    port, and passes it to the rest.
  - **Each acceptor runs the SAME loop** — the identical bounded-accept +
    `spawn_link`/`send_move` handler dispatch above, on ITS OWN listener. All the
    Jobs 2-5 behavior (bounded accept, drain, capacity) is per-acceptor.
  - **Supervision** — the N acceptors are supervised workers; an acceptor crash
    reclaims its listener + linked handlers' fds (the drop-list) and the pool
    KEEPS SERVING on the surviving acceptors' listeners.
  - **Pool drain** — a pool-wide drain closes EVERY acceptor's listener: signal
    each acceptor and each runs its OWN Job-4 drain (close its listener, let its
    in-flight handlers finish, force-kill stragglers).
  - **max_connections** — a per-acceptor quota (`Socket.Server.per_acceptor_cap`,
    `max / N`); an exact GLOBAL cap is a future counter-process refinement.

  ### Platform balance caveat

  Linux hash-balances inbound connections across the reuse_port listeners, so the
  pool load-balances evenly. Darwin/macOS ACCEPTS the multi-bind but does NOT
  guarantee balanced distribution (it often favors the newest listener).
  CORRECTNESS — every connection served, drain, crash-safety — holds on BOTH; only
  BALANCE is Linux-grade. Code and tests must therefore assert TOTALS (every
  connection served across the pool), never per-acceptor distribution.
  """

@available_on(:network)

pub struct Socket.Server {
  @doc = """
    A `Socket.ServerOptions` from all three fields.
    """

  @available_on(:network)

  pub fn options(accept_poll_ms :: i64, max_connections :: i64, shutdown_timeout_ms :: i64) -> Socket.ServerOptions {
    %Socket.ServerOptions{accept_poll_ms: accept_poll_ms, max_connections: max_connections, shutdown_timeout_ms: shutdown_timeout_ms}
  }

  @doc = """
    Sensible defaults: a 50 ms accept poll (prompt shutdown, negligible idle
    wakeup), no connection cap (`0`), and a 5000 ms drain grace period.
    """

  @available_on(:network)

  pub fn default_options() -> Socket.ServerOptions {
    Socket.Server.options(50, 0, 5000)
  }

  @doc = """
    The per-acceptor `max_connections` quota for a `SO_REUSEPORT` acceptor POOL
    (Job 6) of `pool_size` acceptors sharing a global `total_max` admission
    budget — the "each acceptor caps at `max / N`" policy. Give each acceptor's
    `Socket.ServerOptions` this value (as its `max_connections`) so the pool's
    aggregate served concurrency stays near `total_max` WITHOUT any cross-acceptor
    coordination.

    - `total_max <= 0` (unbounded) → `0` — each acceptor is unbounded;
    - `pool_size <= 0` (degenerate) → `total_max` — treat it as a single acceptor;
    - otherwise `total_max / pool_size` (integer floor), but never below `1` when
      `total_max > 0`, so no acceptor is dead-capped to zero.

    This is an APPROXIMATE global cap: because each acceptor sheds INDEPENDENTLY,
    the pool's true ceiling is `per_acceptor_cap * pool_size`, which can exceed
    `total_max` by up to `pool_size - 1` (floor rounding) — an EXACT global cap
    needs a shared counter process and is a future refinement (out of Job 6
    scope). On Linux the kernel hash-balances connections across the pool so the
    per-acceptor caps bite evenly; on Darwin distribution is not guaranteed
    balanced (the multi-bind still works and every connection is served — only
    balance is Linux-grade), so the per-acceptor cap there is a coarse local
    limit rather than an even split.

    ## Examples

        Socket.Server.per_acceptor_cap(9, 3)    # => 3
        Socket.Server.per_acceptor_cap(10, 3)   # => 3   (floor)
        Socket.Server.per_acceptor_cap(2, 4)    # => 1   (never zero when max > 0)
        Socket.Server.per_acceptor_cap(0, 4)    # => 0   (unbounded)
    """

  @available_on(:network)

  pub fn per_acceptor_cap(total_max :: i64, pool_size :: i64) -> i64 {
    case total_max <= 0 {
      true -> 0
      false ->
        case pool_size <= 0 {
          true -> total_max
          false ->
            {
              quota = total_max / pool_size
              case quota <= 0 {
                true -> 1
                false -> quota
              }
            }
        }
    }
  }

  @doc = """
    Begin an acceptor loop: TRAP EXITS (so a `spawn_link`ed handler's death
    arrives as a reap-able signal instead of cascading), `start_link` the
    `Socket.Server.Manager` pool server with `options`, and return the
    `Socket.ServerState` handle onto it — an empty pool, not draining. Call it
    at the top of your acceptor entry, right after it binds/adopts the
    listener, then drive the loop with `Socket.accept`,
    `Socket.Server.admitted`, and `Socket.Server.reap_signals`.

    Trapping is set BEFORE the manager is linked, so even a manager crash
    (pure bookkeeping — it should never happen) arrives as a reapable signal
    rather than tearing the acceptor down mid-accept; the next policy request
    then exits `:noproc`, which a supervisor restarts as a fresh
    listener+acceptor+manager unit.
    """

  @available_on(:network)

  pub fn init(options :: Socket.ServerOptions) -> Socket.ServerState {
    _trapped = Process.trap_exit(true)
    manager = Socket.Server.Manager.start_link(options)
    %Socket.ServerState{manager: Pid.erase(manager), options: options}
  }

  @doc = """
    Record that a handler `pid` was `spawn_link`ed and handed a connection —
    call it right after `Process.send_move`ing the accepted `Socket` to the
    handler. An `Admit` request pushes `pid` onto the manager's live set; its
    EXIT is later reaped by `reap_signals`. Returns the handle unchanged
    (every copy of the handle observes the same pool).
    """

  @available_on(:network)

  pub fn admitted(state :: Socket.ServerState, pid :: Pid) -> Socket.ServerState {
    _report = Socket.Server.ask_manager(state, Socket.Server.Command.Admit(pid))
    state
  }

  @doc = """
    Non-blocking drain of every pending signal (via `await_signal_timeout(0)` —
    the zero-deadline probe that never parks), reporting each to the manager as
    a `Reaped` request, which classifies it:

    - an exit from a LIVE handler — that connection ended (a clean finish or a
      crash); the manager retires it from the live set. A crashed handler's
      socket fd is reclaimed by its own teardown sweep, so no cleanup is needed
      here.
    - an exit from anything ELSE (the supervisor or parent terminating the
      acceptor) — a shutdown order; the manager marks the pool draining. The
      loop reads it via `draining?` and leaves the accept loop.

    Recurses until the probe finds no pending signal, so a burst of handler
    deaths is fully reaped in one call. Call it once per loop turn (the bounded
    `accept` poll bounds how long a signal waits to be seen).
    """

  @available_on(:network)

  pub fn reap_signals(state :: Socket.ServerState) -> Socket.ServerState {
    case :zig.ProcessRuntime.await_signal_timeout(0) {
      false -> state
      true ->
        {
          _report = Socket.Server.ask_manager(state, Socket.Server.Command.Reaped(Process.last_signal_from()))
          Socket.Server.reap_signals(state)
        }
    }
  }

  @doc = """
    Whether the pool has observed a shutdown order (a `Reaped` request from a
    non-handler marked it draining). A `Probe` request; the loop tests this
    each turn and leaves the accept loop when true.
    """

  @available_on(:network)

  pub fn draining?(state :: Socket.ServerState) -> Bool {
    Socket.Server.ask_manager(state, Socket.Server.Command.Probe).draining
  }

  @doc = """
    The number of handlers currently serving a connection (the length of the
    manager's live set) — the live connection count, and the value the
    `max_connections` admission cap is compared against. A `Probe` request.
    """

  @available_on(:network)

  pub fn live_count(state :: Socket.ServerState) -> i64 {
    Socket.Server.ask_manager(state, Socket.Server.Command.Probe).live
  }

  @doc = """
    Whether the acceptor is at its `max_connections` admission cap — the Job 5
    load-shedding gate, served as part of the manager's snapshot. A
    `max_connections` of `0` (or any non-positive sentinel) means UNBOUNDED,
    so this is always `false` and the acceptor never sheds. Otherwise it is
    `true` once the live handler count (`live_count`) has reached the cap.

    An acceptor that finds itself `at_capacity?` must NOT `accept` — accepting
    would admit a `(cap + 1)`th connection. Instead it parks in
    `Socket.Server.wait_for_slot` until a handler EXIT frees a slot. This is the
    Ranch "stop accepting at the cap" model: the kernel `listen` backlog absorbs
    inbound bursts and the OS refuses only what overflows the backlog, so a
    connection is never accepted-then-immediately-reset (no accept/RST churn).
    """

  @available_on(:network)

  pub fn at_capacity?(state :: Socket.ServerState) -> Bool {
    Socket.Server.ask_manager(state, Socket.Server.Command.Probe).at_capacity
  }

  @doc = """
    Park (once, up to the `accept_poll_ms` poll quantum) waiting for a slot to
    free when the acceptor is `at_capacity?` — the Job 5 shed-by-not-accepting
    step. Call it INSTEAD of `Socket.accept` while at capacity; the loop then
    re-checks `draining?`/`at_capacity?` and only `accept`s once a slot is free.

    It blocks on the acceptor's signal queue (`await_signal_timeout` — zero
    user messages consumed), so it stays BOTH kill-responsive and
    drain-responsive while parked at the cap; any signal that arrives is
    reported to the manager as a `Reaped` request, which classifies it:

    - a handler EXIT — a connection ended, freeing a slot: the manager retires
      it (the next loop turn is now under the cap and `accept`s the backlogged
      connection);
    - anything else (the supervisor or parent terminating the acceptor) — a
      shutdown order even while parked at capacity: the manager marks the pool
      draining, so the loop leaves the accept path and drains;
    - no signal within the poll — return; the loop re-checks and parks again
      (bounded, so a kill/shutdown is still observed promptly).
    """

  @available_on(:network)

  pub fn wait_for_slot(state :: Socket.ServerState) -> Socket.ServerState {
    case :zig.ProcessRuntime.await_signal_timeout(state.options.accept_poll_ms) {
      false -> state
      true ->
        {
          _report = Socket.Server.ask_manager(state, Socket.Server.Command.Reaped(Process.last_signal_from()))
          state
        }
    }
  }

  @doc = """
    Perform the coordinated graceful DRAIN (Job 4), run BY the acceptor once it
    has observed a shutdown order and CLOSED its listener (so no new connections
    are accepted). The sequence:

    1. `wait_for_handlers` — give the live handlers up to `shutdown_timeout_ms`
       (an ABSOLUTE monotonic deadline) to finish on their own, reaping each
       handler EXIT into a retirement as it arrives;
    2. `force_close_stragglers` — for every handler STILL live at the deadline,
       the manager sends an untrappable `Process.kill` (so each victim's
       teardown sweep closes its connection fd), and the acceptor reaps every
       victim's EXIT until the pool is empty;
    3. `Close` — stop the manager: it replies its final snapshot and returns
       `:normal`, so its exit never tears down the trapping acceptor.

    Returns the (now TERMINAL) handle: the manager is closed, so the acceptor's
    next act must be to exit — which is exactly what every drain caller does.
    Because handlers were `spawn_link`ed to the acceptor, this drain (kill +
    reap) is the graceful path, and an acceptor that itself blows its
    supervisor's shutdown budget is the backstop — its `:killed` propagates
    down the links (manager included) and every handler's drop-list still
    closes its fd.
    """

  @available_on(:network)

  pub fn drain(state :: Socket.ServerState) -> Socket.ServerState {
    deadline = Process.monotonic_millis() + state.options.shutdown_timeout_ms
    waited = Socket.Server.wait_for_handlers(state, deadline)
    drained = Socket.Server.force_close_stragglers(waited)
    _final = Socket.Server.ask_manager(drained, Socket.Server.Command.Close)
    drained
  }

  @doc = """
    Wait until `deadline_ms` (an ABSOLUTE `Process.monotonic_millis` instant)
    for the live handlers to finish, reaping each EXIT signal into a `Reaped`
    request as it arrives. Returns as soon as the live set empties (every
    connection finished within the grace) or the deadline passes (whatever
    handlers remain are the stragglers `force_close_stragglers` will kill).
    The Job 4 grace step.

    A handler EXIT retires that pid from the manager's live set; any other
    signal that arrives mid-drain (a second shutdown order) marks the
    already-draining pool draining again — harmless and idempotent. The
    remaining time is recomputed each turn against the absolute deadline, so a
    burst of finishing handlers can never extend the grace.
    """

  @available_on(:network)

  pub fn wait_for_handlers(state :: Socket.ServerState, deadline_ms :: i64) -> Socket.ServerState {
    case Socket.Server.live_count(state) <= 0 {
      true -> state
      false ->
        {
          remaining = deadline_ms - Process.monotonic_millis()
          case remaining <= 0 {
            true -> state
            false ->
              case :zig.ProcessRuntime.await_signal_timeout(remaining) {
                false -> state
                true ->
                  {
                    _report = Socket.Server.ask_manager(state, Socket.Server.Command.Reaped(Process.last_signal_from()))
                    Socket.Server.wait_for_handlers(state, deadline_ms)
                  }
              }
          }
        }
    }
  }

  @doc = """
    Force-close every handler still live after the drain grace — the Job 4
    straggler step. A `ForceClose` request has the manager `Process.kill` ALL
    remaining handlers FIRST (untrappable), then the acceptor reaps exactly one
    EXIT per victim — each reap a `Reaped` request retiring the victim — until
    the pool is empty. Killing every victim before reaping any is what makes
    the reap sound even when a straggler happens to die on its own in the same
    instant: each killed (and linked) handler delivers exactly one EXIT, and a
    stray signal from a non-handler leaves the live count unchanged and is
    simply re-awaited, never mistaken for a victim. Each victim's teardown
    sweep closes its connection fd (crash-safe fd lifetime), so no connection
    leaks. Returns once the manager's live set is empty.
    """

  @available_on(:network)

  pub fn force_close_stragglers(state :: Socket.ServerState) -> Socket.ServerState {
    killed = Socket.Server.ask_manager(state, Socket.Server.Command.ForceClose)
    Socket.Server.reap_victims(state, killed.live)
  }

  @doc = """
    Reap one EXIT signal at a time (blocking `Process.await_signal` — every
    killed, linked handler is guaranteed to deliver its exit), reporting each
    to the manager as a `Reaped` request, until the manager's live count
    reaches zero. A stray signal from a non-handler never decrements the
    count, so it is consumed and the wait continues. Internal to
    `force_close_stragglers`.
    """

  fn reap_victims(state :: Socket.ServerState, still_live :: i64) -> Socket.ServerState {
    case still_live <= 0 {
      true -> state
      false ->
        {
          _arrived = Process.await_signal()
          report = Socket.Server.ask_manager(state, Socket.Server.Command.Reaped(Process.last_signal_from()))
          Socket.Server.reap_victims(state, report.live)
        }
    }
  }

  @doc = """
    The one seam every policy function goes through: a synchronous
    `Server.request` of `command_value` against the pool manager, replied with
    the post-command `Socket.Server.Report` snapshot. Re-ascribes the typed
    `Pid(Call(Socket.Server.Command))` handle from the erased `manager` field.
    Failure surface is `Server.request`'s: a dead manager exits the acceptor
    `:noproc` — loud, immediate, supervisor-restartable.
    """

  fn ask_manager(state :: Socket.ServerState, command_value :: Socket.Server.Command) -> Socket.Server.Report {
    manager = (Pid.of(state.manager.raw) :: Pid(Call(Socket.Server.Command)))
    (Server.request(manager, command_value) :: Socket.Server.Report)
  }
}
