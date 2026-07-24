@doc = """
  The `Socket.Server` instance protocol — the ONE typed wire into the
  instance process (`Socket.Server` is a `use Server` struct; the
  instance handle `Socket.Server.start_link` returns is its typed
  pid). Every operation is a `Server.request` carrying one of these
  commands, and every command is answered with the post-command
  `Socket.Server.Report` snapshot, so the instance process's mailbox
  carries exactly one deterministic message shape —
  `Call(Socket.Server.Command)` — end to end (the untagged-wire
  discipline: one receive phase, one message type).

  Acceptor-side commands (sent by the instance's own acceptor
  processes; the instance process identifies the sender through the
  request's responder):

  - `Bound` — the first acceptor reports its listener's OS-assigned
    port; consumers read it back from `Socket.Server.Report.port`
    (`Socket.Server.port` polls exactly this).
  - `Admit` — a handler pid was `spawn_link`ed and handed a connection;
    track it in the live set under the sending acceptor.
  - `Reaped` — the acceptor reaped an exit SIGNAL from this pid: a live
    handler RETIRES (its connection ended — clean finish or crash); any
    other origin is a shutdown order and marks the pool DRAINING.
  - `ForceClose` — send an untrappable `Process.kill` to every
    still-live handler OWNED BY THE SENDER (the drain straggler step).
    The pool is NOT emptied here: each victim's EXIT lands at its
    acceptor, which reaps it back through `Reaped` — retirement stays
    single-sourced on the signal path.
  - `Drained` — the sending acceptor finished its drain (listener
    closed, handlers finished or force-closed). The LAST acceptor's
    `Drained` closes the instance process: a `{:closing, …}` verdict
    delivers the final snapshot, then the instance process returns
    `:normal` (a clean exit that never kills a linked caller — the
    exit `Socket.Server.drain`/`stop` block on).

  Consumer-side commands (sent through the instance handle):

  - `Probe` — read-only: reply the current snapshot (live count,
    draining flag, capacity verdict, bound port) without touching the
    pool.
  - `Drain` — order a GRACEFUL shutdown: mark the pool draining with
    the configured `shutdown_timeout_ms` grace. Every acceptor observes
    the flag within one accept poll, closes its listener, and lets its
    in-flight handlers finish before force-closing stragglers.
  - `Stop` — order an IMMEDIATE shutdown: mark the pool draining with a
    ZERO grace, so every in-flight handler is force-closed as soon as
    its acceptor observes the order.
  """

@available_on(:network)

pub union Socket.Server.Command {
  Bound :: i64
  Admit :: Pid
  Reaped :: Pid
  Probe
  Drain
  Stop
  ForceClose
  Drained
}
