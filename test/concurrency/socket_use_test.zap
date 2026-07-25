@doc = """
  `use Socket.Server` acceptance: a host struct writes ONLY
  `pub fn handle_connection(connection :: Socket.Stream) -> Nil`
  (fixture `socket_use_test/echo.zap`); the using-macro generates the
  per-connection adoption entry (`zap_socket_entry/0` — the
  `receive Socket { … }` preamble consumers of the two-argument
  primitive write by hand) and the thin `start_link(options)` /
  `start(options)` starters over
  `Socket.Server.start_link(&Host.zap_socket_entry/0, options)`.

  Pinned here, end to end: the generated linked starter round-trips
  echoes through the host's callback, `Socket.Server.port`, the raw
  `Server.request` Probe consumer form AND the `probe` wrapper
  against the returned handle (`port`/`probe`/`drain`/`stop` stay on
  `Socket.Server` — the host gains no duplicates), the unlinked
  `start` twin, blocking `drain`/`stop`, and leak-exact fd
  reclamation.

  The macro_error contract path (a host missing
  `handle_connection/1`, or annotating its connection parameter as
  something other than the `Socket.Stream` protocol) is a
  COMPILE-TIME failure and cannot live in a positive suite; it was
  verified manually — the rendered errors are recorded in
  docs/server-design.md §10.
  """

pub struct Concurrency.SocketUseTest {
  use Zest.Case

  # ---- synchronous echo client (runs in the test process) ------------------

  # Connect, round-trip `payload`, then a graceful half-close handshake —
  # FIN to the handler, wait for its FIN back, close — so both connection
  # fds are already closed when this returns. `1` on a correct echo.
  fn echo_once(port :: i64, payload :: String) -> i64 {
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_connect_error) -> (0 :: i64)
      Result.Ok(client) ->
        {
          _sent = Socket.send(client, payload)
          verdict = case Socket.recv(client, String.length(payload), 5000) {
            Socket.Recv.Chunk(bytes) ->
              case bytes == payload {
                true -> (1 :: i64)
                false -> (0 :: i64)
              }
            Socket.Recv.TimedOut(_partial) -> (0 :: i64)
            Socket.Recv.Closed -> (0 :: i64)
            Socket.Recv.Failed(_recv_error) -> (0 :: i64)
          }
          _shut = Socket.shutdown(client, :write)
          _drained = Socket.recv(client, 0, 5000)
          _closed = Socket.close(client)
          verdict
        }
    }
  }

  # Wait (bounded) until the GLOBAL live socket count reaches `target` —
  # the leak-exact synchronizer (`live_count` only decreases as sockets
  # close). Naps via the zero-signal timed wait rather than busy-spinning.
  fn await_live_count(target :: i64, deadline_ms :: i64) -> Bool {
    case Socket.live_count() == target {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false ->
            {
              _napped = :zig.ProcessRuntime.await_signal_timeout(5)
              Concurrency.SocketUseTest.await_live_count(target, deadline_ms)
            }
        }
    }
  }

  # Poll the instance snapshot (bounded) until every handler has retired —
  # each poll a parked request round-trip, never a busy spin.
  fn await_pool_empty(server :: Pid(Call(Socket.Server.Command)), deadline_ms :: i64) -> Bool {
    case Socket.Server.probe(server).live == 0 {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false -> Concurrency.SocketUseTest.await_pool_empty(server, deadline_ms)
        }
    }
  }

  # ---- the acceptance tests -------------------------------------------------

  describe("use Socket.Server: generated starters") {
    test("start_link(options) serves through the host's handle_connection; port, Server.request Probe, probe wrapper, drain; leak-exact") {
      base = Socket.live_count()
      server = Concurrency.SocketUseTest.Echo.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(0), max_connections: 16})
      port = Socket.Server.port(server)
      assert(port != 0)
      # The instance's listener is the one live socket above baseline.
      assert(Concurrency.SocketUseTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # Two sequential connections, each served by a FRESH handler process
      # spawned through the generated adoption entry — the host wrote no
      # `receive Socket` preamble anywhere.
      first = Concurrency.SocketUseTest.echo_once(port, "use-echo-first")
      assert(first == 1)
      second = Concurrency.SocketUseTest.echo_once(port, "use-echo-second")
      assert(second == 1)

      # The handle is an ORDINARY Socket.Server handle: the raw
      # `Server.request` consumer form and the `probe` wrapper both
      # snapshot the instance — drain/stop/probe/port stay on
      # Socket.Server, the host gains no duplicates.
      report = (Server.request(server, Socket.Server.Command.Probe) :: Socket.Server.Report)
      assert(report.port == port)
      assert(report.draining == false)
      assert(Concurrency.SocketUseTest.await_pool_empty(server, Process.monotonic_millis() + 5000))
      wrapped = Socket.Server.probe(server)
      assert(wrapped.live == 0)
      assert(wrapped.at_capacity == false)

      # Graceful teardown: drain BLOCKS until the whole instance is down;
      # every fd (listener + connections) was reclaimed exactly once.
      drained = Socket.Server.drain(server)
      assert(drained.draining == true)
      assert(Concurrency.SocketUseTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }

    test("start(options) starts UNLINKED and serves identically; stop force-closes with zero grace; leak-exact") {
      base = Socket.live_count()
      server = Concurrency.SocketUseTest.Echo.start(%Socket.ServerOptions{address: Socket.Address.loopback(0)})
      port = Socket.Server.port(server)
      assert(port != 0)

      served = Concurrency.SocketUseTest.echo_once(port, "use-echo-unlinked")
      assert(served == 1)
      assert(Concurrency.SocketUseTest.await_pool_empty(server, Process.monotonic_millis() + 5000))

      stopped = Socket.Server.stop(server)
      assert(stopped.draining == true)
      assert(stopped.grace_ms == 0)
      assert(Concurrency.SocketUseTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }
  }
}
