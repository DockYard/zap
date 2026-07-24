pub struct Concurrency.SocketServerTest {
  use Zest.Case

  # The Socket.Server INSTANCE — the ThousandIsland/Ranch consumer shape.
  # What this suite pins, end to end:
  #
  #   * `Socket.Server.start_link(&handler/0, options)` starts the WHOLE
  #     server: the instance process (the returned handle — Socket.Server's
  #     own `use Server` process), the acceptor process(es) owning the
  #     listener(s), and the per-connection handler spawning — no
  #     consumer-written accept loop anywhere;
  #   * the handle is the instance process's typed pid: `Server.request(server,
  #     Socket.Server.Command.Probe)` (and the `Socket.Server.probe` wrapper)
  #     snapshot live/draining/at_capacity/port from any process;
  #   * N clients connect CONCURRENTLY, each round-tripping a DISTINCT payload
  #     through its own spawned handler — all N correct;
  #   * a handler that CRASHES mid-connection (a poison payload) is ISOLATED:
  #     the instance's acceptor traps and reaps the EXIT, the OTHER concurrent
  #     connections keep echoing, the crashed connection's fd is reclaimed by
  #     the handler's teardown sweep, and the SAME instance on the SAME port
  #     serves a fresh connection afterwards;
  #   * ONE instance serves a HIGH sequential connection count (the acceptor
  #     loop is constant-stack — self-recursion TCO — so an unbounded
  #     connection lifetime cannot overflow a fiber stack);
  #   * `Socket.Server.drain(server)` is the graceful stop: listeners close
  #     immediately (new connects refused), an in-flight connection still
  #     FINISHES during the grace, a stalling handler is force-killed AT the
  #     grace deadline, and the call blocks until the whole instance is down;
  #   * `Socket.Server.stop(server)` is the immediate stop: the same
  #     choreography with a ZERO grace — in-flight handlers are force-closed
  #     without waiting anything out;
  #   * `max_connections` is a POOL-WIDE exact budget served by the one
  #     instance process: at the cap the instance STOPS ACCEPTING (a new
  #     connection is queued in the kernel backlog, not served), and a freed
  #     slot IS served;
  #   * `pool_size: N` runs a SO_REUSEPORT acceptor pool: N listeners on ONE
  #     port, every connection served (TOTALS asserted, never distribution —
  #     Darwin does not balance), and a pool drain closes EVERY listener while
  #     an in-flight connection still finishes;
  #   * everything is leak-exact: `Socket.live_count` returns to baseline —
  #     every fd (listeners + all connections) reclaimed EXACTLY ONCE.
  #
  # The instance protocol itself (commands, sender identity, the drained
  # close) is pinned socket-free in `socket_server_protocol_test.zap`; the kernel
  # bounded-accept fd discipline lives in
  # `src/runtime/concurrency/socket_io.zig` and `.../abi.zig`.

  # ---- the per-connection handler ------------------------------------------

  # A handler ADOPTS the moved connection (`receive Socket` — the instance
  # hands each accepted socket to the handler it spawned for it), then serves
  # it with a bounded-recv echo loop. Handlers do NOT trap — a crash here is
  # an EXIT delivered to the instance's (trapping) acceptor, never a cascade.
  pub fn handler_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    Concurrency.SocketServerTest.echo_serve(conn)
  }

  # Bounded-recv echo loop: echo each chunk until the peer closes (EOF), goes
  # idle, or errors — then close the connection. A `"POISON"` payload CRASHES
  # this handler abnormally (`Process.exit_with` — the concurrency suite's
  # process-crash primitive). The crash leaves the socket unclosed on purpose:
  # its fd is reclaimed by the handler's teardown sweep (crash-safe fd
  # lifetime), NOT an explicit close.
  fn echo_serve(conn :: Socket) -> Nil {
    case Socket.recv(conn, 0, 5000) {
      Socket.Recv.Chunk(bytes) ->
        case bytes == "POISON" {
          true -> Process.exit_with(:poisoned)
          false ->
            {
              _sent = Socket.send(conn, bytes)
              Concurrency.SocketServerTest.echo_serve(conn)
            }
        }
      Socket.Recv.Closed ->
        {
          _c = Socket.close(conn)
          nil
        }
      Socket.Recv.TimedOut(_partial) ->
        {
          _c = Socket.close(conn)
          nil
        }
      Socket.Recv.Failed(_error) ->
        {
          _c = Socket.close(conn)
          nil
        }
    }
  }

  # ---- clients (separate processes, connect CONCURRENTLY) ------------------

  # A normal client: connect, round-trip a payload made DISTINCT by its own pid,
  # confirm the echo, then a half-close handshake makes the teardown ORDER
  # deterministic — we signal EOF (shutdown write), wait for the handler's FIN
  # (its close), and only THEN close + report, so by the time the coordinator
  # sees our verdict BOTH connection fds are already closed. Reports `1` on a
  # correct echo, `0` otherwise.
  pub fn normal_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.SocketServerTest.normal_client_run(port)
    nil
  }

  fn normal_client_run(port :: i64) -> Atom {
    payload = "echo-" <> Integer.to_string(Process.self().raw)
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) ->
        {
          _r = Process.send(:socket_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) -> Concurrency.SocketServerTest.normal_client_exchange(client, payload)
    }
  }

  fn normal_client_exchange(client :: Socket, payload :: String) -> Atom {
    _sent = Socket.send(client, payload)
    verdict = case Socket.recv(client, String.length(payload), 5000) {
      Socket.Recv.Chunk(bytes) ->
        case bytes == payload {
          true -> (1 :: i64)
          false -> (0 :: i64)
        }
      Socket.Recv.TimedOut(_partial) -> (0 :: i64)
      Socket.Recv.Closed -> (0 :: i64)
      Socket.Recv.Failed(_error) -> (0 :: i64)
    }
    # Half-close handshake: FIN to the handler, then wait for its FIN back (it
    # closes on our EOF) before we close — so both fds are closed before we report.
    _shut = Socket.shutdown(client, :write)
    _drain = Socket.recv(client, 0, 5000)
    _closed = Socket.close(client)
    _reported = Process.send(:socket_echo_coordinator, verdict)
    :done
  }

  # The poison client: send `"POISON"`, which CRASHES its handler. It must
  # observe the connection DIE (Closed/Failed) — never an echo — proving the
  # crash happened. Reports `1` when the crash was detected (the isolation is
  # then proven by the OTHER clients still succeeding), `0` on an unexpected echo.
  pub fn poison_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.SocketServerTest.poison_client_run(port)
    nil
  }

  fn poison_client_run(port :: i64) -> Atom {
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) ->
        {
          _r = Process.send(:socket_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) ->
        {
          _sent = Socket.send(client, "POISON")
          verdict = case Socket.recv(client, 0, 3000) {
            Socket.Recv.Closed -> (1 :: i64)
            Socket.Recv.Failed(_error) -> (1 :: i64)
            Socket.Recv.Chunk(_bytes) -> (0 :: i64)
            Socket.Recv.TimedOut(_partial) -> (0 :: i64)
          }
          _closed = Socket.close(client)
          _reported = Process.send(:socket_echo_coordinator, verdict)
          :done
        }
    }
  }

  # ---- drain clients ---------------------------------------------------------

  # The FINISHER: an in-flight connection that must be allowed to COMPLETE during
  # a drain. It connects, echoes once (proving its handler is live), reports
  # ready, then PARKS for a `go` message the test sends AFTER it triggers the
  # drain — and only THEN does a SECOND echo + graceful half-close. That second
  # echo succeeding proves the draining instance keeps serving live connections
  # (it does NOT cut them off); the clean close lets its handler exit `:normal`
  # and be REAPED by the drain grace (never force-killed).
  pub fn finisher_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.SocketServerTest.finisher_client_run(port)
    nil
  }

  fn finisher_client_run(port :: i64) -> Atom {
    payload = "fin-" <> Integer.to_string(Process.self().raw)
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) ->
        {
          _r = Process.send(:socket_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) -> Concurrency.SocketServerTest.finisher_exchange(client, payload)
    }
  }

  fn finisher_exchange(client :: Socket, payload :: String) -> Atom {
    _sent1 = Socket.send(client, payload)
    ready = Concurrency.SocketServerTest.echo_verdict(client, payload)
    _ready_reported = Process.send(:socket_echo_coordinator, ready)
    # Wait for the test's `go` — sent AFTER the drain is triggered.
    _go = receive i64 {
      g -> g
    }
    # The during-drain second exchange: still served because the instance lets
    # live handlers finish.
    _sent2 = Socket.send(client, payload)
    final = Concurrency.SocketServerTest.echo_verdict(client, payload)
    # Graceful half-close so the handler sees EOF and exits cleanly (reaped, not
    # force-killed).
    _shut = Socket.shutdown(client, :write)
    _drain = Socket.recv(client, 0, 5000)
    _closed = Socket.close(client)
    _final_reported = Process.send(:socket_echo_coordinator, final)
    :done
  }

  # The STRAGGLER: a connection whose handler NEVER finishes on its own. It
  # connects, echoes once (proving its handler is live), reports ready, then
  # HOLDS — never sends again, never half-closes — so its handler parks in
  # `recv` and must be FORCE-KILLED (at the drain deadline, or immediately by
  # `stop`). The kill's reset/FIN wakes this parked `recv`; the client then
  # closes, so its fd is reclaimed too (leak-exact). Reports NO final verdict —
  # its teardown is observed through `Socket.live_count`.
  pub fn straggler_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.SocketServerTest.straggler_client_run(port)
    nil
  }

  fn straggler_client_run(port :: i64) -> Atom {
    payload = "str-" <> Integer.to_string(Process.self().raw)
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) ->
        {
          _r = Process.send(:socket_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) -> Concurrency.SocketServerTest.straggler_hold(client, payload)
    }
  }

  fn straggler_hold(client :: Socket, payload :: String) -> Atom {
    _sent = Socket.send(client, payload)
    ready = Concurrency.SocketServerTest.echo_verdict(client, payload)
    _ready_reported = Process.send(:socket_echo_coordinator, ready)
    # HOLD: park reading until the drain/stop force-kills the handler (which
    # resets or FINs the connection), then close.
    _drain = Socket.recv(client, 0, 10000)
    _closed = Socket.close(client)
    :done
  }

  # ---- capacity clients ------------------------------------------------------

  # A HELD client: connect, echo once (proving it was served), report ready, then
  # HOLD the connection open until the test sends a release message — occupying a
  # `max_connections` slot for as long as the test needs. On release it does a
  # graceful half-close (freeing its slot) and reports a final verdict.
  pub fn held_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.SocketServerTest.held_client_run(port)
    nil
  }

  fn held_client_run(port :: i64) -> Atom {
    payload = "held-" <> Integer.to_string(Process.self().raw)
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) ->
        {
          _r = Process.send(:socket_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) -> Concurrency.SocketServerTest.held_serve(client, payload)
    }
  }

  fn held_serve(client :: Socket, payload :: String) -> Atom {
    _sent = Socket.send(client, payload)
    ready = Concurrency.SocketServerTest.echo_verdict(client, payload)
    _ready_reported = Process.send(:socket_echo_coordinator, ready)
    # HOLD open (occupying a slot) until the test releases us.
    _release = receive i64 {
      r -> r
    }
    _shut = Socket.shutdown(client, :write)
    _drain = Socket.recv(client, 0, 5000)
    _closed = Socket.close(client)
    _final_reported = Process.send(:socket_echo_coordinator, (1 :: i64))
    :done
  }

  # The EXTRA client: the `(cap + 1)`th connection, offered while the instance is
  # at capacity. The kernel backlog completes its TCP handshake, but the instance
  # STOPS ACCEPTING at the cap, so no handler serves it — its first `recv` MUST
  # time out (queued, not served). It reports that (phase A), then RETRIES until a
  # slot frees and its buffered payload is finally echoed (phase B), reporting
  # `served`.
  pub fn extra_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.SocketServerTest.extra_client_run(port)
    nil
  }

  fn extra_client_run(port :: i64) -> Atom {
    payload = "extra-" <> Integer.to_string(Process.self().raw)
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) ->
        {
          _r1 = Process.send(:socket_echo_coordinator, (0 :: i64))
          _r2 = Process.send(:socket_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) -> Concurrency.SocketServerTest.extra_probe(client, payload)
    }
  }

  fn extra_probe(client :: Socket, payload :: String) -> Atom {
    _sent = Socket.send(client, payload)
    # Phase A: at capacity nobody serves us — the first recv MUST time out.
    unserved = case Socket.recv(client, 0, 700) {
      Socket.Recv.TimedOut(_p) -> (1 :: i64)
      Socket.Recv.Chunk(_b) -> (0 :: i64)
      Socket.Recv.Closed -> (0 :: i64)
      Socket.Recv.Failed(_e) -> (0 :: i64)
    }
    _unserved_reported = Process.send(:socket_echo_coordinator, unserved)
    # Phase B: once a slot frees, the instance accepts us and the handler echoes
    # our buffered payload — retry until served (or a generous deadline).
    served = Concurrency.SocketServerTest.extra_retry(client, payload, Process.monotonic_millis() + 5000)
    _served_reported = Process.send(:socket_echo_coordinator, served)
    _shut = Socket.shutdown(client, :write)
    _drain = Socket.recv(client, 0, 5000)
    _closed = Socket.close(client)
    :done
  }

  fn extra_retry(client :: Socket, payload :: String, deadline_ms :: i64) -> i64 {
    case Process.monotonic_millis() >= deadline_ms {
      true -> (0 :: i64)
      false ->
        case Socket.recv(client, 0, 300) {
          Socket.Recv.Chunk(bytes) ->
            case bytes == payload {
              true -> (1 :: i64)
              false -> (0 :: i64)
            }
          Socket.Recv.TimedOut(_p) -> Concurrency.SocketServerTest.extra_retry(client, payload, deadline_ms)
          Socket.Recv.Closed -> (0 :: i64)
          Socket.Recv.Failed(_e) -> (0 :: i64)
        }
    }
  }

  # Shared: read one echo and return `1` iff it matches `payload`, else `0`.
  fn echo_verdict(client :: Socket, payload :: String) -> i64 {
    case Socket.recv(client, String.length(payload), 5000) {
      Socket.Recv.Chunk(bytes) ->
        case bytes == payload {
          true -> (1 :: i64)
          false -> (0 :: i64)
        }
      Socket.Recv.TimedOut(_p) -> (0 :: i64)
      Socket.Recv.Closed -> (0 :: i64)
      Socket.Recv.Failed(_e) -> (0 :: i64)
    }
  }

  # ---- single-instance high-count stress -------------------------------------

  # Sequentially open `remaining` connections to the instance's `port`, one at a
  # time, summing the per-connection echo verdicts (all-served ⇒ sum == count).
  # Driving ONE instance through a high sequential count forces its internal
  # accept loop to iterate thousands of times — the constant-stack (self-
  # recursion TCO) guarantee that keeps a long-lived server from overflowing its
  # fiber stack.
  fn stress_serial(port :: i64, remaining :: i64, acc :: i64) -> i64 {
    case remaining <= 0 {
      true -> acc
      false ->
        {
          verdict = Concurrency.SocketServerTest.stress_one(port)
          Concurrency.SocketServerTest.stress_serial(port, remaining - 1, acc + verdict)
        }
    }
  }

  # One stress connection: connect, echo a 1-byte payload, then a graceful
  # half-close so the handler sees EOF, exits cleanly, and is reaped (the live
  # set stays bounded across the whole run). Returns `1` on a correct echo,
  # `0` otherwise.
  fn stress_one(port :: i64) -> i64 {
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) -> (0 :: i64)
      Result.Ok(client) ->
        {
          _sent = Socket.send(client, "s")
          verdict = case Socket.recv(client, 1, 5000) {
            Socket.Recv.Chunk(bytes) ->
              case bytes == "s" {
                true -> (1 :: i64)
                false -> (0 :: i64)
              }
            Socket.Recv.TimedOut(_p) -> (0 :: i64)
            Socket.Recv.Closed -> (0 :: i64)
            Socket.Recv.Failed(_e) -> (0 :: i64)
          }
          _shut = Socket.shutdown(client, :write)
          _drain = Socket.recv(client, 0, 5000)
          _closed = Socket.close(client)
          verdict
        }
    }
  }

  # ---- coordinator helpers -----------------------------------------------------

  # Spawn `count` normal clients and hand each the port. They connect
  # CONCURRENTLY (all spawned before any completes).
  fn spawn_normals(remaining :: i64, port :: i64) -> Nil {
    case remaining <= 0 {
      true -> nil
      false ->
        {
          client = Process.spawn(&Concurrency.SocketServerTest.normal_client_entry/0)
          _sent = Process.send((Pid.of(client.raw) :: Pid(i64)), port)
          Concurrency.SocketServerTest.spawn_normals(remaining - 1, port)
        }
    }
  }

  # Spawn the single poison client and hand it the port.
  fn spawn_poison(port :: i64) -> Nil {
    poison = Process.spawn(&Concurrency.SocketServerTest.poison_client_entry/0)
    _sent = Process.send((Pid.of(poison.raw) :: Pid(i64)), port)
    nil
  }

  # Spawn `count` HELD clients, hand each the port, and return their pids so the
  # test can RELEASE them one at a time to free `max_connections` slots.
  fn spawn_held(remaining :: i64, port :: i64, collected :: List(Pid)) -> List(Pid) {
    case remaining <= 0 {
      true -> collected
      false ->
        {
          held = Process.spawn(&Concurrency.SocketServerTest.held_client_entry/0)
          _sent = Process.send((Pid.of(held.raw) :: Pid(i64)), port)
          Concurrency.SocketServerTest.spawn_held(remaining - 1, port, List.push(collected, held))
        }
    }
  }

  # Release the held clients `pids[index, total)` (each frees its slot with a
  # graceful half-close).
  fn release_rest(pids :: List(Pid), index :: i64, total :: i64) -> Nil {
    case index < total {
      true ->
        {
          _r = Process.send((Pid.of(List.at(pids, index).raw) :: Pid(i64)), (1 :: i64))
          Concurrency.SocketServerTest.release_rest(pids, index + 1, total)
        }
      false -> nil
    }
  }

  # Collect `remaining` i64 verdicts from clients, summing them. All-correct ⇒
  # the sum equals the client count. BOUNDED: each verdict wait is capped
  # (`after 15000`), so a client that never reports — a coordination bug or a
  # real serving stall — makes the collection return a PARTIAL sum the caller's
  # `assert(total == count)` rejects FAST (a clear "only K of N served" failure),
  # instead of the whole test parking forever. Verdicts are always `0`/`1`, so
  # `-1` is an unambiguous timeout sentinel.
  fn collect_verdicts(remaining :: i64, acc :: i64) -> i64 {
    case remaining <= 0 {
      true -> acc
      false ->
        {
          verdict = receive i64 {
            v -> v
            after 15000 -> (-1 :: i64)
          }
          case verdict < 0 {
            true -> acc
            false -> Concurrency.SocketServerTest.collect_verdicts(remaining - 1, acc + verdict)
          }
        }
    }
  }

  # Wait (bounded) until the GLOBAL live socket count reaches `target` — the
  # leak-exact synchronizer. `live_count` only DECREASES as sockets close, so it
  # monotonically settles to `target`; a leak leaves it stuck above (this times
  # out and returns false → the caller's assert fails). Naps via the zero-signal
  # timed wait rather than busy-spinning.
  fn await_live_count(target :: i64, deadline_ms :: i64) -> Bool {
    case Socket.live_count() == target {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false ->
            {
              _napped = :zig.ProcessRuntime.await_signal_timeout(5)
              Concurrency.SocketServerTest.await_live_count(target, deadline_ms)
            }
        }
    }
  }

  # Poll the instance snapshot (bounded) until every handler has retired — the
  # pool-empty synchronizer for the Probe consumer surface. Each poll is a
  # parked request round-trip, never a busy spin.
  fn await_pool_empty(server :: Pid(Call(Socket.Server.Command)), deadline_ms :: i64) -> Bool {
    case Socket.Server.probe(server).live == 0 {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false -> Concurrency.SocketServerTest.await_pool_empty(server, deadline_ms)
        }
    }
  }

  # Poll the instance snapshot (bounded) until a drain order is in force —
  # the race-free "the drain has started" synchronizer for the drain tests
  # (the drain itself runs in a helper process, because it BLOCKS until the
  # instance is down).
  fn await_draining(server :: Pid(Call(Socket.Server.Command)), deadline_ms :: i64) -> Bool {
    case Socket.Server.probe(server).draining {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false -> Concurrency.SocketServerTest.await_draining(server, deadline_ms)
        }
    }
  }

  # The drain runner: `Socket.Server.drain` BLOCKS until the instance is fully
  # down, so the drain tests run it on a helper process (handed the handle's
  # raw bits) and observe its completion as a coordinator verdict.
  pub fn drainer_entry() -> Nil {
    server_bits = Process.receive_raw(u64)
    _report = Socket.Server.drain((Pid.of(server_bits) :: Pid(Call(Socket.Server.Command))))
    _reported = Process.send(:socket_echo_coordinator, (1 :: i64))
    nil
  }

  # ---- the exit-gate tests -------------------------------------------------

  describe("Socket.Server instance: concurrent echo") {
    test("start_link owns listener+acceptor+handlers; N concurrent clients each round-trip a distinct payload; probe snapshots; drain blocks until down; leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0)})
      port = Socket.Server.port(server)
      assert(port != 0)
      # The instance's listener is now the one live socket above baseline.
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      client_count = 8
      _spawned = Concurrency.SocketServerTest.spawn_normals(client_count, port)
      total = Concurrency.SocketServerTest.collect_verdicts(client_count, 0)
      # Every one of the 8 concurrent connections echoed its distinct payload.
      assert(total == client_count)

      # The handle IS the instance process: the raw Server.request consumer form
      # and the probe wrapper both snapshot the instance.
      report = (Server.request(server, Socket.Server.Command.Probe) :: Socket.Server.Report)
      assert(report.draining == false)
      assert(report.port == port)
      assert(Concurrency.SocketServerTest.await_pool_empty(server, Process.monotonic_millis() + 5000))

      # All connection fds reclaimed; only the listener remains.
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # Graceful teardown: drain BLOCKS until the whole instance is down.
      drained = Socket.Server.drain(server)
      assert(drained.draining == true)
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }

    test("a handler crash is ISOLATED: other connections keep echoing, the SAME instance serves a fresh connection on the SAME port; leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0)})
      port = Socket.Server.port(server)
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # 1 poison connection + 7 normal ones, all connecting CONCURRENTLY. The
      # test process is LINKED to the instance (start_link), so if the crash
      # escaped the acceptor's trap it would kill this test — all-8-succeed IS
      # the isolation proof.
      _poison = Concurrency.SocketServerTest.spawn_poison(port)
      normal_count = 7
      _spawned = Concurrency.SocketServerTest.spawn_normals(normal_count, port)
      # 8 verdicts: 7 correct echoes + 1 detected crash = 8.
      total = Concurrency.SocketServerTest.collect_verdicts(normal_count + 1, 0)
      assert(total == normal_count + 1)

      # After the crash, a FRESH connection to the ORIGINAL port must be served —
      # proving the instance survived (no restart: a restart would rebind a
      # different ephemeral port, refusing this connect).
      _fresh = Concurrency.SocketServerTest.spawn_normals(1, port)
      fresh_total = Concurrency.SocketServerTest.collect_verdicts(1, 0)
      assert(fresh_total == 1)

      # Every connection's sockets reclaimed EXACTLY ONCE (the crashed one via its
      # teardown sweep, the rest via explicit close); only the listener remains.
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      _drained = Socket.Server.drain(server)
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }
  }

  describe("Socket.Server instance: high connection count (constant-stack accept loop)") {
    test("one instance serves a HIGH sequential connection count (the internal accept loop is constant-stack); leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0)})
      port = Socket.Server.port(server)
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # Drive the ONE instance through a high sequential connection count. The
      # instance's internal accept loop is a single self-recursive function the
      # compiler loopifies to CONSTANT STACK — a non-TCO loop would grow one
      # fiber-stack frame per accept and overflow here (a latent DoS at scale).
      connection_count = 1500
      served = Concurrency.SocketServerTest.stress_serial(port, connection_count, 0)
      assert(served == connection_count)

      # Every connection fd reclaimed; only the listener remains.
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      _drained = Socket.Server.drain(server)
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }
  }

  describe("Socket.Server instance: graceful drain and immediate stop") {
    test("drain closes the listener (new connects refused), lets an in-flight connection finish, and force-kills a stalling handler at the grace deadline; leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      grace = 1200
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), shutdown_timeout_ms: 1200})
      port = Socket.Server.port(server)
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # One FINISHER (must complete DURING the drain) + one STRAGGLER (parks; must
      # be force-killed at the grace deadline). Both connect, echo once, report
      # ready, then hold.
      finisher = Process.spawn(&Concurrency.SocketServerTest.finisher_client_entry/0)
      _fp = Process.send((Pid.of(finisher.raw) :: Pid(i64)), port)
      straggler = Process.spawn(&Concurrency.SocketServerTest.straggler_client_entry/0)
      _sp = Process.send((Pid.of(straggler.raw) :: Pid(i64)), port)
      ready = Concurrency.SocketServerTest.collect_verdicts(2, 0)
      assert(ready == 2)
      # Steady state: listener + 2 handlers + 2 clients.
      assert(Concurrency.SocketServerTest.await_live_count(base + 5, Process.monotonic_millis() + 5000))

      # Trigger the drain on a helper process (drain BLOCKS until the instance
      # is down) and time it from the order.
      started = Process.monotonic_millis()
      drainer = Process.spawn(&Concurrency.SocketServerTest.drainer_entry/0)
      _db = Process.send((Pid.of(drainer.raw) :: Pid(u64)), server.raw)
      # Wait until the drain order is IN FORCE, then release the finisher: its
      # during-drain second echo must STILL succeed, proving the draining
      # instance keeps serving live connections.
      assert(Concurrency.SocketServerTest.await_draining(server, Process.monotonic_millis() + 5000))
      _go = Process.send((Pid.of(finisher.raw) :: Pid(i64)), (1 :: i64))
      # Two order-free verdicts: the finisher's during-drain echo + the
      # drainer's completion (which lands only once the instance is DOWN).
      drain_outcomes = Concurrency.SocketServerTest.collect_verdicts(2, 0)
      assert(drain_outcomes == 2)

      # The straggler's handler never finished → force-killed at the grace.
      elapsed = Process.monotonic_millis() - started
      assert(elapsed >= grace)
      assert(elapsed < grace + 3000)

      # Every fd (listener + both handlers + both clients) reclaimed EXACTLY ONCE.
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)

      # The listener was closed on drain: a fresh connect to the port is REFUSED.
      refused = case Socket.connect(Socket.Address.loopback(port), 500) {
        Result.Error(_e) -> (1 :: i64)
        Result.Ok(late) ->
          {
            _c = Socket.close(late)
            (0 :: i64)
          }
      }
      assert(refused == 1)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }

    test("stop force-closes an in-flight connection immediately (zero grace, nowhere near the configured drain grace); leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), shutdown_timeout_ms: 5000})
      port = Socket.Server.port(server)
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # An in-flight connection whose handler never finishes on its own.
      straggler = Process.spawn(&Concurrency.SocketServerTest.straggler_client_entry/0)
      _sp = Process.send((Pid.of(straggler.raw) :: Pid(i64)), port)
      ready = Concurrency.SocketServerTest.collect_verdicts(1, 0)
      assert(ready == 1)
      assert(Concurrency.SocketServerTest.await_live_count(base + 3, Process.monotonic_millis() + 5000))

      # stop = drain with ZERO grace: it must come down without waiting out
      # the 5000 ms configured grace.
      started = Process.monotonic_millis()
      stopped = Socket.Server.stop(server)
      elapsed = Process.monotonic_millis() - started
      assert(stopped.draining == true)
      assert(stopped.grace_ms == 0)
      assert(elapsed < 2500)

      # The killed handler's fd was reclaimed by its teardown sweep; the woken
      # straggler client closes its own end.
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }
  }

  describe("Socket.Server instance: pool-wide max_connections load-shedding") {
    test("at capacity the instance STOPS ACCEPTING (a new connection is queued-not-served), a freed slot IS served, and served concurrency never exceeds the cap; leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      cap = 2
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), max_connections: 2})
      port = Socket.Server.port(server)
      assert(Concurrency.SocketServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # Fill the cap: `cap` HELD connections, each echoes once then holds open.
      held = Concurrency.SocketServerTest.spawn_held(cap, port, (List.new_empty(cap) :: List(Pid)))
      ready = Concurrency.SocketServerTest.collect_verdicts(cap, 0)
      assert(ready == cap)
      # Steady state AT capacity: listener + cap handlers + cap held clients —
      # and the instance snapshot says so.
      assert(Concurrency.SocketServerTest.await_live_count(base + 1 + 2 * cap, Process.monotonic_millis() + 5000))
      at_cap = Socket.Server.probe(server)
      assert(at_cap.live == cap)
      assert(at_cap.at_capacity == true)

      # An EXTRA connection while at capacity: the kernel backlog completes its
      # handshake, but the instance STOPS ACCEPTING at the cap, so nobody serves
      # it — its first recv must TIME OUT (queued, not served).
      extra = Process.spawn(&Concurrency.SocketServerTest.extra_client_entry/0)
      _ep = Process.send((Pid.of(extra.raw) :: Pid(i64)), port)
      unserved = Concurrency.SocketServerTest.collect_verdicts(1, 0)
      assert(unserved == 1)
      # Served concurrency is EXACTLY the cap: listener + cap handlers + cap held
      # clients + 1 extra CLIENT socket (its server side was never accepted, so it
      # holds no handle and does not count). More than cap handlers here would
      # break this equality.
      assert(Socket.live_count() == base + 2 + 2 * cap)

      # Free ONE slot: release a held connection. The freed slot lets the
      # instance accept the queued extra and echo its buffered payload.
      _released = Process.send((Pid.of(List.at(held, 0).raw) :: Pid(i64)), (1 :: i64))
      # Two verdicts (order-free): the released held's clean teardown + the extra
      # finally served.
      slot_freed = Concurrency.SocketServerTest.collect_verdicts(2, 0)
      assert(slot_freed == 2)

      # Teardown: release the remaining held connections, collect their finals,
      # then drain the instance and confirm leak-exactness.
      _rest = Concurrency.SocketServerTest.release_rest(held, 1, List.length(held))
      rest_finals = Concurrency.SocketServerTest.collect_verdicts(cap - 1, 0)
      assert(rest_finals == cap - 1)

      _drained = Socket.Server.drain(server)
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }
  }

  describe("Socket.Server instance: SO_REUSEPORT acceptor pool") {
    test("two reuse_port listeners bind the SAME port (multi-bind probe)") {
      base = Socket.live_count()
      # Multi-bind probe: a FIRST reuse_port listener on an ephemeral port, then a
      # SECOND reuse_port listener on that SAME port — both bind simultaneously
      # because `SO_REUSEPORT` permits it. This confirms the multi-bind actually
      # works on THIS host: on Linux the kernel hash-balances connections across
      # such listeners; on Darwin the multi-bind succeeds but distribution favors
      # the newest listener. CORRECTNESS (every connection served, drain,
      # crash-safety) holds on BOTH — only BALANCE is Linux-grade — so the pool
      # tests below assert TOTALS, never per-acceptor distribution.
      probe = case Socket.listen(Socket.Address.loopback(0), 128, %Socket.Options{reuse_port: true}) {
        Result.Error(_e) -> (0 :: i64)
        Result.Ok(first) ->
          {
            shared_port = Socket.Listener.local_port(first)
            result = case Socket.listen(Socket.Address.loopback(shared_port), 128, %Socket.Options{reuse_port: true}) {
              Result.Error(_e2) -> (0 :: i64)
              Result.Ok(second) ->
                {
                  # Both listeners are bound to the SAME port at the same instant.
                  same = case Socket.Listener.local_port(second) == shared_port {
                    true -> (1 :: i64)
                    false -> (0 :: i64)
                  }
                  _c2 = Socket.Listener.close(second)
                  same
                }
            }
            _c1 = Socket.Listener.close(first)
            result
          }
      }
      assert(probe == 1)
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
    }

    test("pool_size N starts N reuse_port acceptors on ONE port inside one start_link; M clients are ALL served (totals); leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      pool_size = 3
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), pool_size: 3})
      port = Socket.Server.port(server)
      # Every one of the N reuse_port listeners binds the SAME port; wait until
      # all are up (N live listeners above baseline). This proves ONE start_link
      # stands the whole multi-bind pool up.
      assert(Concurrency.SocketServerTest.await_live_count(base + pool_size, Process.monotonic_millis() + 5000))

      # M clients all connect to the ONE shared port and each round-trips a DISTINCT
      # payload through whichever acceptor's handler got it.
      client_count = 9
      _spawned = Concurrency.SocketServerTest.spawn_normals(client_count, port)
      total = Concurrency.SocketServerTest.collect_verdicts(client_count, 0)
      # All M served. WHICH acceptor served each is platform-dependent (Linux
      # balances, Darwin may favor the newest), so we assert the TOTAL only.
      assert(total == client_count)

      # All connection fds reclaimed; only the N listeners remain.
      assert(Concurrency.SocketServerTest.await_live_count(base + pool_size, Process.monotonic_millis() + 5000))

      # One drain call winds down the WHOLE pool (every acceptor's listener).
      _drained = Socket.Server.drain(server)
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }

    test("a pool drain closes EVERY acceptor's listener (new connects refused) while an in-flight connection still finishes; leak-exact") {
      assert(Process.register(:socket_echo_coordinator))
      base = Socket.live_count()
      pool_size = 3
      server = Socket.Server.start_link(&Concurrency.SocketServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), pool_size: 3, shutdown_timeout_ms: 2000})
      port = Socket.Server.port(server)
      assert(Concurrency.SocketServerTest.await_live_count(base + pool_size, Process.monotonic_millis() + 5000))

      # One in-flight FINISHER lands on SOME acceptor: it echoes once, reports
      # ready, then parks for a `go` the test sends AFTER the drain begins.
      finisher = Process.spawn(&Concurrency.SocketServerTest.finisher_client_entry/0)
      _fp = Process.send((Pid.of(finisher.raw) :: Pid(i64)), port)
      ready = Concurrency.SocketServerTest.collect_verdicts(1, 0)
      assert(ready == 1)
      # Steady state: N listeners + 1 handler + 1 finisher client.
      assert(Concurrency.SocketServerTest.await_live_count(base + pool_size + 2, Process.monotonic_millis() + 5000))

      # Trigger the pool-wide drain on a helper process; every acceptor closes
      # its OWN listener while whichever one holds the finisher lets it finish.
      drainer = Process.spawn(&Concurrency.SocketServerTest.drainer_entry/0)
      _db = Process.send((Pid.of(drainer.raw) :: Pid(u64)), server.raw)
      assert(Concurrency.SocketServerTest.await_draining(server, Process.monotonic_millis() + 5000))
      _go = Process.send((Pid.of(finisher.raw) :: Pid(i64)), (1 :: i64))
      # Two order-free verdicts: the finisher's during-drain echo + the
      # drainer's completion (the whole pool down).
      drain_outcomes = Concurrency.SocketServerTest.collect_verdicts(2, 0)
      assert(drain_outcomes == 2)

      # Every fd (all N listeners + the handler + the client) reclaimed.
      assert(Concurrency.SocketServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)

      # EVERY acceptor's listener was closed on drain: a fresh connect to the shared
      # port is REFUSED (no listener remains anywhere in the pool).
      refused = case Socket.connect(Socket.Address.loopback(port), 500) {
        Result.Error(_e) -> (1 :: i64)
        Result.Ok(late) ->
          {
            _c = Socket.close(late)
            (0 :: i64)
          }
      }
      assert(refused == 1)
      _unreg = Process.unregister(:socket_echo_coordinator)
    }
  }
}
