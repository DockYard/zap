pub struct Concurrency.SocketServerProtocolTest {
  use Zest.Case

  # The Socket.Server instance protocol — the ONE wire behind the handle
  # `Socket.Server.start_link` returns. `Socket.Server` IS the server (a
  # `use Server` struct: its `init`/`respond` callbacks serve
  # `Socket.Server.Command`), so this suite drives the instance process
  # DIRECTLY through the generated arity-1 `start_link(options)` starter —
  # no acceptors, NO sockets: the pool tracks handler PIDS, not fds, so
  # plain parked processes stand in for connection handlers, and the TEST
  # PROCESS plays the acceptor (every command that carries sender identity —
  # Admit, ForceClose, Drained — is issued by us, so the instance process
  # attributes the handlers to us through the request's responder).
  #
  # What this pins: the generated fn `start_link/1` coexists with the
  # public macro `start_link/2` as one arity-dispatched name family;
  # admissions and retirements evolve the live set; the capacity verdict is
  # a pool-wide exact budget; a Reaped from a non-handler is a shutdown
  # order; Drain keeps the configured grace while Stop zeroes it;
  # ForceClose kills the SENDER's handlers without emptying the pool
  # (retirement stays single-sourced on the signal path); and the last
  # acceptor's Drained draws the {:closing, …} verdict — the instance
  # process replies the final snapshot and exits `:normal`, harming no
  # linked process.

  describe("Socket.Server instance protocol (the handle's one wire)") {
    test("admissions, retirements, capacity, sender identity, and the drained close evolve the pool through commands") {
      _trapped = Process.trap_exit(true)
      instance = Socket.Server.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(0), max_connections: 2, shutdown_timeout_ms: 600})

      # Fresh pool: empty, serving, under cap, no port, configured grace armed.
      fresh = (Server.request(instance, Socket.Server.Command.Probe) :: Socket.Server.Report)
      assert(fresh.live == 0)
      assert(fresh.sender_live == 0)
      assert(fresh.draining == false)
      assert(fresh.at_capacity == false)
      assert(fresh.port == 0)
      assert(fresh.grace_ms == 600)

      # Bound: the first acceptor's OS-assigned port surfaces in the snapshot.
      bound = (Server.request(instance, Socket.Server.Command.Bound(4242)) :: Socket.Server.Report)
      assert(bound.port == 4242)

      # Admit two parked handlers as OUR OWN — live and sender_live track
      # together (one acceptor), and the cap of 2 is reached exactly.
      first_handler = Process.spawn_link(&Concurrency.SocketServerProtocolTest.parked_handler_entry/0)
      second_handler = Process.spawn_link(&Concurrency.SocketServerProtocolTest.parked_handler_entry/0)
      admitted_once = (Server.request(instance, Socket.Server.Command.Admit(first_handler)) :: Socket.Server.Report)
      assert(admitted_once.live == 1)
      assert(admitted_once.sender_live == 1)
      assert(admitted_once.at_capacity == false)
      admitted_twice = (Server.request(instance, Socket.Server.Command.Admit(second_handler)) :: Socket.Server.Report)
      assert(admitted_twice.live == 2)
      assert(admitted_twice.sender_live == 2)
      assert(admitted_twice.at_capacity == true)

      # Release the first handler: its EXIT arrives as a trapped signal, and
      # reaping it RETIRES the handler — freeing the slot, never draining.
      _released = Process.send((Pid.of(first_handler.raw) :: Pid(i64)), (1 :: i64))
      _handler_exit = Process.await_signal()
      retired = (Server.request(instance, Socket.Server.Command.Reaped(Process.last_signal_from())) :: Socket.Server.Report)
      assert(retired.live == 1)
      assert(retired.sender_live == 1)
      assert(retired.at_capacity == false)
      assert(retired.draining == false)

      # A Reaped from a NON-handler (any untracked pid) is a shutdown order:
      # the pool marks draining, keeping the configured grace in force.
      stranger = Process.spawn(&Concurrency.SocketServerProtocolTest.parked_handler_entry/0)
      ordered = (Server.request(instance, Socket.Server.Command.Reaped(stranger)) :: Socket.Server.Report)
      assert(ordered.draining == true)
      assert(ordered.grace_ms == 600)
      _stranger_released = Process.send((Pid.of(stranger.raw) :: Pid(i64)), (1 :: i64))

      # Stop zeroes the grace — the immediate force-close posture.
      stopped = (Server.request(instance, Socket.Server.Command.Stop) :: Socket.Server.Report)
      assert(stopped.draining == true)
      assert(stopped.grace_ms == 0)

      # ForceClose kills OUR still-live handler (untrappable) but does NOT
      # empty the pool: the victim's EXIT comes back through Reaped, keeping
      # retirement single-sourced on the signal path.
      force = (Server.request(instance, Socket.Server.Command.ForceClose) :: Socket.Server.Report)
      assert(force.live == 1)
      _victim_exit = Process.await_signal()
      emptied = (Server.request(instance, Socket.Server.Command.Reaped(Process.last_signal_from())) :: Socket.Server.Report)
      assert(emptied.live == 0)
      assert(emptied.sender_live == 0)

      # The last acceptor's Drained (pool_size defaulted to 1) closes the
      # instance process: the closing reply is the final snapshot, and it
      # exits `:normal` — observed as both the monitor DOWN and the trapped
      # link EXIT, neither harming this linked, trapping test process.
      _watch = Process.monitor(instance)
      final = (Server.request(instance, Socket.Server.Command.Drained) :: Socket.Server.Report)
      assert(final.live == 0)
      first_signal = Process.await_signal()
      second_signal = Process.await_signal()
      assert(first_signal == :normal)
      assert(second_signal == :normal)

      _untrapped = Process.trap_exit(false)
    }

    test("a Drain order keeps the configured grace, and an empty instance closes without waiting it out") {
      _trapped = Process.trap_exit(true)
      instance = Socket.Server.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(0), shutdown_timeout_ms: 2000})

      started = Process.monotonic_millis()
      ordered = (Server.request(instance, Socket.Server.Command.Drain) :: Socket.Server.Report)
      assert(ordered.draining == true)
      assert(ordered.grace_ms == 2000)

      # The grace is ACCEPTOR policy (how long in-flight handlers may run) —
      # the instance process itself closes as soon as its acceptors have
      # retired.
      final = (Server.request(instance, Socket.Server.Command.Drained) :: Socket.Server.Report)
      assert(final.live == 0)
      elapsed = Process.monotonic_millis() - started
      assert(elapsed < 1500)

      close_signal = Process.await_signal()
      assert(close_signal == :normal)
      _untrapped = Process.trap_exit(false)
    }
  }

  # A parked handler: occupies its pool slot until released with any i64
  # (clean retirement) or force-killed by the ForceClose straggler step.
  pub fn parked_handler_entry() -> Nil {
    _released = receive i64 {
      release -> release
    }
    nil
  }
}
