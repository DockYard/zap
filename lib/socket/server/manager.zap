@doc = """
  The pool MANAGER — the `Server`-based heart of a `Socket.Server`
  instance, and the process behind the handle `Socket.Server.start_link`
  returns. One manager per instance holds the authoritative pool state
  (`Socket.Server.Pool`) and serves the typed `Socket.Server.Command`
  protocol via `use Server` (v1 codegen — a single request type, every
  reply the `Socket.Server.Report` snapshot), while the instance's
  ACCEPTOR processes stay free to BLOCK where only they can: in
  `Socket.accept`/`Tls.accept` (each owns its listener fd) and in their
  signal waits (handlers are `spawn_link`ed to their acceptor, so
  handler EXITs are delivered there). The acceptors translate every
  observation — an accepted connection, a reaped signal, a drain
  deadline — into a request against this server; consumers drive the
  SAME protocol through `Server.request`/`Socket.Server.probe`/`drain`/
  `stop`.

  Requests are told apart by ORIGIN through the request's responder
  (`Server.Responder.reply_to` — the reified caller address): `Admit`
  tracks the handler under the sending acceptor, `ForceClose` kills only
  the sender's stragglers, and `Drained` retires the sending acceptor —
  so per-acceptor drain choreography needs no pid lists on the wire.

  Lifetime: `Socket.Server.start_link` starts the manager linked to the
  CALLER (the instance owner), and every acceptor links ITSELF to the
  manager — the manager is the link hub, so an acceptor crash kills the
  manager and propagates to the owner (loud, supervisor-restartable),
  and a manager crash reaches every trapping acceptor, whose very next
  request exits `:noproc` and tears the acceptor (and its linked
  handlers) down with it. The GRACEFUL path never travels a kill: the
  last acceptor's `Drained` request draws the `{:closing, …}` verdict,
  the manager replies the final snapshot and RETURNS — a `:normal` exit
  that never harms the linked owner, and exactly the `DOWN`
  `Socket.Server.drain`/`stop` block on. The manager owns no sockets:
  every fd stays with the acceptors (listeners) and the handlers
  (connections), so the manager is pure bookkeeping — killing it can
  never leak a connection.
  """

@available_on(:network)

pub struct Socket.Server.Manager {
  use Server

  @doc = """
    Comes up immediately with an empty pool: no live handlers, not
    draining, the configured grace armed, no bound port yet, and the
    full acceptor pool outstanding (`pool_size`, non-positive treated
    as one — the same normalization `Socket.Server` applies when it
    spawns the acceptors; duplicated here because the manager cannot
    reference `Socket.Server` without a file-level dependency cycle).
    """

  @available_on(:network)

  pub fn init(options :: Socket.ServerOptions) -> Server.Boot(Socket.Server.Pool) {
    {:up, %Socket.Server.Pool{handlers: (List.new_empty(8) :: List(Socket.Server.Handler)), draining: false, grace_ms: options.shutdown_timeout_ms, port: 0, acceptors_live: Socket.Server.Manager.normalized_pool_size(options.pool_size), options: options}}
  }

  @doc = """
    Serves one `Socket.Server.Command` and replies the post-command
    `Socket.Server.Report` snapshot (the sender identified through
    `responder.reply_to`):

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
          {:reply, Socket.Server.Manager.report_of(bound_pool, responder.reply_to), bound_pool}
        }
      Socket.Server.Command.Admit(handler_pid) ->
        {
          admitted_pool = %Socket.Server.Pool{handlers: List.push(pool.handlers, %Socket.Server.Handler{owner: responder.reply_to, pid: handler_pid}), draining: pool.draining, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          {:reply, Socket.Server.Manager.report_of(admitted_pool, responder.reply_to), admitted_pool}
        }
      Socket.Server.Command.Reaped(source_pid) ->
        {
          reaped_pool = case Socket.Server.Manager.contains_handler(pool.handlers, source_pid, 0, List.length(pool.handlers)) {
            true -> %Socket.Server.Pool{handlers: Socket.Server.Manager.without_handler(pool.handlers, source_pid, 0, List.length(pool.handlers), (List.new_empty(List.length(pool.handlers)) :: List(Socket.Server.Handler))), draining: pool.draining, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
            false -> %Socket.Server.Pool{handlers: pool.handlers, draining: true, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          }
          {:reply, Socket.Server.Manager.report_of(reaped_pool, responder.reply_to), reaped_pool}
        }
      Socket.Server.Command.Probe -> {:reply, Socket.Server.Manager.report_of(pool, responder.reply_to), pool}
      Socket.Server.Command.Drain ->
        {
          draining_pool = %Socket.Server.Pool{handlers: pool.handlers, draining: true, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          {:reply, Socket.Server.Manager.report_of(draining_pool, responder.reply_to), draining_pool}
        }
      Socket.Server.Command.Stop ->
        {
          stopping_pool = %Socket.Server.Pool{handlers: pool.handlers, draining: true, grace_ms: 0, port: pool.port, acceptors_live: pool.acceptors_live, options: pool.options}
          {:reply, Socket.Server.Manager.report_of(stopping_pool, responder.reply_to), stopping_pool}
        }
      Socket.Server.Command.ForceClose ->
        {
          _killed = Socket.Server.Manager.kill_owned(pool.handlers, responder.reply_to, 0, List.length(pool.handlers))
          {:reply, Socket.Server.Manager.report_of(pool, responder.reply_to), pool}
        }
      Socket.Server.Command.Drained ->
        {
          remaining_acceptors = pool.acceptors_live - 1
          retired_pool = %Socket.Server.Pool{handlers: pool.handlers, draining: pool.draining, grace_ms: pool.grace_ms, port: pool.port, acceptors_live: remaining_acceptors, options: pool.options}
          case remaining_acceptors <= 0 {
            true -> {:closing, Socket.Server.Manager.report_of(retired_pool, responder.reply_to), :normal, retired_pool}
            false -> {:reply, Socket.Server.Manager.report_of(retired_pool, responder.reply_to), retired_pool}
          }
        }
    }
  }

  @doc = """
    The observable snapshot of a pool, computed FOR a requester: the
    pool-wide live count, the requester's own share (`sender_live` —
    what an acceptor's drain waits on), the draining flag and grace in
    force, the capacity verdict against the pool-wide `max_connections`,
    and the bound port.
    """

  fn report_of(pool :: Socket.Server.Pool, sender :: Pid) -> Socket.Server.Report {
    live = List.length(pool.handlers)
    %Socket.Server.Report{live: live, sender_live: Socket.Server.Manager.owned_count(pool.handlers, sender, 0, live, 0), draining: pool.draining, at_capacity: Socket.Server.Manager.capacity_reached(live, pool.options.max_connections), grace_ms: pool.grace_ms, port: pool.port}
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
    The `pool_size` normalization (non-positive means one acceptor) —
    the same rule `Socket.Server` applies at spawn time, duplicated
    here because `Socket.Server.Manager` cannot call into
    `Socket.Server` without creating the file-level dependency cycle
    the one-struct-per-file layout exists to prevent.
    """

  fn normalized_pool_size(pool_size :: i64) -> i64 {
    case pool_size <= 0 {
      true -> 1
      false -> pool_size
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
          false -> Socket.Server.Manager.contains_handler(handlers, target, index + 1, total)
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
          Socket.Server.Manager.without_handler(handlers, target, index + 1, total, next_collected)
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
          Socket.Server.Manager.owned_count(handlers, owner, index + 1, total, next_counted)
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
          Socket.Server.Manager.kill_owned(handlers, owner, index + 1, total)
        }
      false -> true
    }
  }
}
