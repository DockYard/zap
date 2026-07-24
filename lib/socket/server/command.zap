@doc = """
  The pool manager's request protocol — the ONE typed wire between an
  acceptor's policy functions (`Socket.Server`) and the
  `Socket.Server.Manager` pool server. Every operation is a
  `Server.request` carrying one of these commands, and every command is
  answered with the post-command `Socket.Server.Report` snapshot, so the
  manager's mailbox carries exactly one deterministic message shape —
  `Call(Socket.Server.Command)` — end to end (the untagged-wire
  discipline: one receive phase, one message type).

  - `Admit` — a handler pid was `spawn_link`ed and handed a connection;
    add it to the live set.
  - `Reaped` — the acceptor reaped an exit SIGNAL from this pid: a live
    handler RETIRES (its connection ended — clean finish or crash); any
    other origin is a shutdown order and marks the pool DRAINING.
  - `Probe` — read-only: reply the current snapshot (live count,
    draining flag, capacity verdict) without touching the pool.
  - `ForceClose` — send an untrappable `Process.kill` to every
    still-live handler (the Job 4 straggler step). The pool is NOT
    emptied here: each victim's EXIT lands at the acceptor (handlers are
    linked THERE), which reaps it back through `Reaped` until the pool
    empties — retirement stays single-sourced on the signal path.
  - `Close` — stop the manager: a `{:closing, …}` verdict delivers the
    final snapshot, then the manager returns `:normal` (a clean exit
    that never kills the linked, trapping acceptor).
  """

@available_on(:network)

pub union Socket.Server.Command {
  Admit :: Pid
  Reaped :: Pid
  Probe
  ForceClose
  Close
}
