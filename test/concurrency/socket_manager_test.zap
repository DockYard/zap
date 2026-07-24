pub struct Concurrency.SocketManagerTest {
  use Zest.Case

  # The Socket.Server pool-manager protocol — the Server-based rearchitecture.
  # `Socket.Server.init` starts a `Socket.Server.Manager` (a `use Server`
  # struct) holding the authoritative pool state, and every policy function
  # (`admitted`, `reap_signals`, `draining?`, `at_capacity?`, `live_count`,
  # `wait_for_slot`, `drain`) is a typed `Server.request` carrying a
  # `Socket.Server.Command` and collecting a `Socket.Server.Report` snapshot.
  #
  # This suite pins the manager protocol itself — NO sockets involved: the
  # pool tracks handler PIDS, not fds, so plain parked processes stand in for
  # connection handlers. The acceptor role is played by the test process
  # (it traps exits via `Socket.Server.init`, exactly as a real acceptor
  # does), so every signal-classification path — handler retirement vs a
  # non-handler shutdown order — is driven end to end through the manager.

  describe("Socket.Server pool manager (Server-based)") {
    test("admissions, retirements, capacity, and the drain order evolve the pool through the manager protocol") {
      grace = 600
      state = Socket.Server.init(Socket.Server.options(50, 2, grace))

      # Fresh pool: empty, serving, under cap.
      assert(Socket.Server.live_count(state) == 0)
      assert(Socket.Server.draining?(state) == false)
      assert(Socket.Server.at_capacity?(state) == false)

      # Admit two parked handlers — the pool reaches its cap of 2.
      first_handler = Process.spawn_link(&Concurrency.SocketManagerTest.parked_handler_entry/0)
      second_handler = Process.spawn_link(&Concurrency.SocketManagerTest.parked_handler_entry/0)
      admitted_once = Socket.Server.admitted(state, first_handler)
      assert(Socket.Server.live_count(admitted_once) == 1)
      assert(Socket.Server.at_capacity?(admitted_once) == false)
      admitted_twice = Socket.Server.admitted(admitted_once, second_handler)
      assert(Socket.Server.live_count(admitted_twice) == 2)
      assert(Socket.Server.at_capacity?(admitted_twice) == true)

      # Release the first handler: its EXIT arrives as a trapped signal and is
      # reaped into a RETIREMENT (`wait_for_slot` consumes it) — the slot
      # frees, and a handler exit never marks the pool draining.
      _released = Process.send((Pid.of(first_handler.raw) :: Pid(i64)), (1 :: i64))
      assert(Concurrency.SocketManagerTest.await_live(admitted_twice, 1, Process.monotonic_millis() + 5000))
      assert(Socket.Server.at_capacity?(admitted_twice) == false)
      assert(Socket.Server.draining?(admitted_twice) == false)

      # A shutdown order — an exit signal from a NON-handler — marks the pool
      # draining once `reap_signals` classifies it.
      orderer = Process.spawn(&Concurrency.SocketManagerTest.shutdown_orderer_entry/0)
      _target = Process.send((Pid.of(orderer.raw) :: Pid(u64)), Process.self().raw)
      assert(Concurrency.SocketManagerTest.await_draining(admitted_twice, Process.monotonic_millis() + 5000))

      # Drain: the surviving handler never finishes, so the full grace elapses
      # and the straggler is force-killed; the drain tail closes the manager,
      # so the returned state is TERMINAL.
      started = Process.monotonic_millis()
      _drained = Socket.Server.drain(admitted_twice)
      elapsed = Process.monotonic_millis() - started
      assert(elapsed >= grace)
      assert(elapsed < grace + 3000)

      _untrapped = Process.trap_exit(false)
    }

    test("drain on an empty pool returns without waiting out the grace") {
      state = Socket.Server.init(Socket.Server.options(50, 0, 2000))
      assert(Socket.Server.live_count(state) == 0)
      assert(Socket.Server.at_capacity?(state) == false)
      started = Process.monotonic_millis()
      _drained = Socket.Server.drain(state)
      elapsed = Process.monotonic_millis() - started
      assert(elapsed < 1500)
      _untrapped = Process.trap_exit(false)
    }
  }

  # A parked handler: occupies its pool slot until released with any i64
  # (clean retirement) or force-killed by the drain straggler step.
  pub fn parked_handler_entry() -> Nil {
    _released = receive i64 {
      release -> release
    }
    nil
  }

  # The "supervisor terminating the acceptor" stand-in: delivers a :shutdown
  # exit signal to the pid whose raw bits it is handed. Spawned UNLINKED so
  # its own exit never reaches the test process's signal queue.
  pub fn shutdown_orderer_entry() -> Nil {
    target_bits = Process.receive_raw(u64)
    _ordered = Process.exit_signal((Pid.of(target_bits) :: Pid(i64)), :shutdown)
    nil
  }

  # Park in `wait_for_slot` turns until the live count settles to `target`
  # (retirement signals arrive asynchronously; `wait_for_slot` consumes and
  # reports exactly the signals a capacity-parked acceptor would).
  fn await_live(state :: Socket.ServerState, target :: i64, deadline_ms :: i64) -> Bool {
    case Socket.Server.live_count(state) == target {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false ->
            {
              _waited = Socket.Server.wait_for_slot(state)
              Concurrency.SocketManagerTest.await_live(state, target, deadline_ms)
            }
        }
    }
  }

  # Probe `reap_signals` until the shutdown order has been classified into
  # the draining flag (bounded; naps on the mailbox, never the signal queue,
  # so no retirement signal is swallowed outside the policy functions).
  fn await_draining(state :: Socket.ServerState, deadline_ms :: i64) -> Bool {
    _reaped = Socket.Server.reap_signals(state)
    case Socket.Server.draining?(state) {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false ->
            {
              _napped = receive i64 {
                never_sent -> never_sent
              after
                5 -> (0 :: i64)
              }
              Concurrency.SocketManagerTest.await_draining(state, deadline_ms)
            }
        }
    }
  }
}
