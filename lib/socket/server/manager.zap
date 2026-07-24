@doc = """
  The pool MANAGER — the `Server`-based half of the acceptor/handler
  topology. `Socket.Server` is built ON TOP of the generic `Server`
  abstraction through this struct: one manager process per acceptor
  holds the authoritative pool state (`Socket.Server.Pool`) and serves
  the typed `Socket.Server.Command` protocol via `use Server` (v1
  codegen — a single request type, every reply the
  `Socket.Server.Report` snapshot), while the ACCEPTOR process stays
  free to BLOCK where only it can: in `Socket.accept` (it owns the
  listener fd) and in its signal waits (handlers are `spawn_link`ed to
  IT, so their EXITs — and the supervisor's shutdown order — are
  delivered to its signal queue). The acceptor-side policy functions in
  `Socket.Server` are exactly the translations from those observations
  into requests against this server.

  Start it through the generated `start_link(options)` — that is what
  `Socket.Server.init` does, right after trapping exits, so a manager
  crash arrives at the acceptor as a reapable signal and the very next
  request exits `:noproc` (loud, supervisor-restartable — never a hang).
  Stop it with the `Close` command (the tail of `Socket.Server.drain`);
  the `{:closing, …}` verdict replies the final snapshot and then
  RETURNS, so the manager's `:normal` exit never tears down the linked
  acceptor. The manager owns no sockets and no links of its own beyond
  the start_link to its acceptor: every fd stays with the acceptor
  (listener) and the handlers (connections), so the manager is pure
  bookkeeping — killing it can never leak a connection.
  """

@available_on(:network)

pub struct Socket.Server.Manager {
  use Server

  @doc = """
    Comes up immediately with an empty pool: no live handlers, not
    draining, carrying the acceptor's fixed `Socket.ServerOptions` (the
    `max_connections` cap is read from them on every snapshot).
    """

  @available_on(:network)

  pub fn init(options :: Socket.ServerOptions) -> Server.Boot(Socket.Server.Pool) {
    {:up, %Socket.Server.Pool{live_pids: (List.new_empty(8) :: List(Pid)), draining: false, options: options}}
  }

  @doc = """
    Serves one `Socket.Server.Command` and replies the post-command
    `Socket.Server.Report` snapshot:

    - `Admit(pid)` — push the handler onto the live set;
    - `Reaped(pid)` — a live handler retires (dropped from the live
      set); any other origin is a shutdown order and sets `draining`;
    - `Probe` — reply the snapshot unchanged;
    - `ForceClose` — `Process.kill` every still-live handler and reply;
      the live set is NOT emptied here — each victim's EXIT is reaped
      by the acceptor and arrives back as `Reaped(victim)`, keeping
      retirement single-sourced on the signal path;
    - `Close` — `{:closing, …}`: reply the final snapshot, then stop
      with reason `:normal`.
    """

  @available_on(:network)

  pub fn respond(command :: Socket.Server.Command, _responder :: Server.Responder(Socket.Server.Report), pool :: Socket.Server.Pool) -> Server.Response(Socket.Server.Report, Socket.Server.Pool) {
    case command {
      Socket.Server.Command.Admit(handler_pid) ->
        {
          admitted_pool = %Socket.Server.Pool{live_pids: List.push(pool.live_pids, handler_pid), draining: pool.draining, options: pool.options}
          {:reply, Socket.Server.Manager.report_of(admitted_pool), admitted_pool}
        }
      Socket.Server.Command.Reaped(source_pid) ->
        {
          reaped_pool = case Socket.Server.Manager.contains_pid(pool.live_pids, source_pid, 0, List.length(pool.live_pids)) {
            true -> %Socket.Server.Pool{live_pids: Socket.Server.Manager.without_pid(pool.live_pids, source_pid, 0, List.length(pool.live_pids), (List.new_empty(List.length(pool.live_pids)) :: List(Pid))), draining: pool.draining, options: pool.options}
            false -> %Socket.Server.Pool{live_pids: pool.live_pids, draining: true, options: pool.options}
          }
          {:reply, Socket.Server.Manager.report_of(reaped_pool), reaped_pool}
        }
      Socket.Server.Command.Probe -> {:reply, Socket.Server.Manager.report_of(pool), pool}
      Socket.Server.Command.ForceClose ->
        {
          _killed = Socket.Server.Manager.kill_all(pool.live_pids, 0, List.length(pool.live_pids))
          {:reply, Socket.Server.Manager.report_of(pool), pool}
        }
      Socket.Server.Command.Close -> {:closing, Socket.Server.Manager.report_of(pool), :normal, pool}
    }
  }

  @doc = """
    The observable snapshot of a pool: live count, draining flag, and
    the capacity verdict against the pool's `max_connections`.
    """

  fn report_of(pool :: Socket.Server.Pool) -> Socket.Server.Report {
    live = List.length(pool.live_pids)
    %Socket.Server.Report{live: live, draining: pool.draining, at_capacity: Socket.Server.Manager.capacity_reached(live, pool.options.max_connections)}
  }

  @doc = """
    The Job 5 capacity gate arithmetic: a non-positive
    `max_connections` means UNBOUNDED (never at capacity); otherwise
    the cap is reached once the live count meets it.
    """

  fn capacity_reached(live :: i64, max_connections :: i64) -> Bool {
    case max_connections <= 0 {
      true -> false
      false -> live >= max_connections
    }
  }

  @doc = """
    Whether `target` appears (by raw pid bits) in `pids[index, total)`.
    Internal to `respond`'s `Reaped` classification.
    """

  fn contains_pid(pids :: List(Pid), target :: Pid, index :: i64, total :: i64) -> Bool {
    case index < total {
      true ->
        case List.at(pids, index).raw == target.raw {
          true -> true
          false -> Socket.Server.Manager.contains_pid(pids, target, index + 1, total)
        }
      false -> false
    }
  }

  @doc = """
    Copy `pids[index, total)` into `collected`, skipping every
    occurrence of `target` — the live set with one handler retired.
    Internal to `respond`'s `Reaped` arm.
    """

  fn without_pid(pids :: List(Pid), target :: Pid, index :: i64, total :: i64, collected :: List(Pid)) -> List(Pid) {
    case index < total {
      true ->
        {
          candidate = List.at(pids, index)
          next_collected = case candidate.raw == target.raw {
            true -> collected
            false -> List.push(collected, candidate)
          }
          Socket.Server.Manager.without_pid(pids, target, index + 1, total, next_collected)
        }
      false -> collected
    }
  }

  @doc = """
    Send an untrappable `Process.kill` to every pid in
    `pids[index, total)`. Killing every victim BEFORE any is reaped is
    what makes the acceptor's reap loop sound: each killed (and linked)
    handler delivers exactly one EXIT to the acceptor. Internal to
    `respond`'s `ForceClose` arm.
    """

  fn kill_all(pids :: List(Pid), index :: i64, total :: i64) -> Bool {
    case index < total {
      true ->
        {
          _killed = Process.kill(List.at(pids, index))
          Socket.Server.Manager.kill_all(pids, index + 1, total)
        }
      false -> true
    }
  }
}
