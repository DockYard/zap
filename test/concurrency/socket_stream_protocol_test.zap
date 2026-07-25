@doc = """
  `Socket.Stream` protocol acceptance — the connection-VALUE seam that
  makes handlers transport-generic.

  Pinned here, end to end:

  * STATIC dispatch: the thin `impl Socket.Stream for Socket`
    delegations drive a real loopback TCP pair through
    `Socket.Stream.recv`/`send`/`close` on CONCRETE `Socket` values.
  * The non-TCP proof: a handler written against `Socket.Stream`
    (fixture `socket_stream_protocol_test/echo.zap` — a
    `use Socket.Server` host) is exercised DIRECTLY with an in-memory
    scripted stream (fixture `scripted.zap` — a process-backed
    transcript fixture implementing `Socket.Stream` with no socket, no
    fd, no acceptor anywhere), proving the handler's logic is
    transport-independent: `recv`/`send`/`close` dispatch through the
    protocol box vtable into the fixture's impl.
  * The SAME handler still serves real TCP through the instance: the
    generated starters accept it (the `use Socket.Server` contract now
    reads `handle_connection(connection :: Socket.Stream)`), the
    generated `zap_socket_entry/0` adopts the moved concrete `Socket`
    and the call into the callback boxes it — handoff stays concretely
    typed (boxed existentials are not wire-sendable), boxing happens
    in-process at the call site.

  Scope honesty: the acceptor path itself stays concrete — `accept` is
  OS-level, so a fully fake transport cannot ride through the instance;
  new transports plug in at the `Socket.Server.Transport` union with an
  accept path that yields a `Socket.Stream`-implementing connection
  value. What the protocol makes generic is the HANDLER.
  """

pub struct Concurrency.SocketStreamProtocolTest {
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
              Concurrency.SocketStreamProtocolTest.await_live_count(target, deadline_ms)
            }
        }
    }
  }

  # ---- the acceptance tests -------------------------------------------------

  describe("Socket.Stream over concrete sockets (static dispatch)") {
    test("recv/send/close on concrete Socket values delegate to the socket surface") {
      base = Socket.live_count()
      case Socket.listen(Socket.Address.loopback(0), 8) {
        Result.Error(_listen_error) -> assert(false)
        Result.Ok(listener) ->
          {
            port = Socket.Listener.local_port(listener)
            case Socket.connect(Socket.Address.loopback(port), 5000) {
              Result.Error(_connect_error) -> assert(false)
              Result.Ok(client) ->
                case Socket.accept(listener, 5000) {
                  Result.Error(_accept_error) -> assert(false)
                  Result.Ok(served) ->
                    {
                      # send through the protocol, receive through the protocol.
                      sent = case Socket.Stream.send(client, "stream-hello", 5000) {
                        Result.Ok(byte_count) -> byte_count
                        Result.Error(_send_error) -> (0 :: i64)
                      }
                      assert(sent == String.length("stream-hello"))
                      received = case Socket.Stream.recv(served, String.length("stream-hello"), 5000) {
                        Socket.Recv.Chunk(bytes) -> bytes
                        Socket.Recv.TimedOut(_partial) -> ""
                        Socket.Recv.Closed -> ""
                        Socket.Recv.Failed(_recv_error) -> ""
                      }
                      assert(received == "stream-hello")
                      # close through the protocol reclaims both fds.
                      assert(Socket.Stream.close(client))
                      assert(Socket.Stream.close(served))
                      _listener_closed = Socket.Listener.close(listener)
                      assert(Concurrency.SocketStreamProtocolTest.await_live_count(base, Process.monotonic_millis() + 5000))
                    }
                }
            }
          }
      }
    }
  }

  describe("Socket.Stream over an in-memory stream (the non-TCP proof)") {
    test("a handler written against Socket.Stream serves a scripted stream with no socket anywhere") {
      feeder = Process.spawn(&Concurrency.SocketStreamProtocolTest.Scripted.feeder_entry/0)
      stream = %Concurrency.SocketStreamProtocolTest.Scripted{feeder: feeder}
      # The DIRECT exercise: the callback runs in THIS process, the
      # Scripted value boxes as `Socket.Stream` at the call site — the
      # same boxing seam the generated adoption entry uses for the
      # accepted `Socket`.
      _served = Concurrency.SocketStreamProtocolTest.Echo.handle_connection(stream)
      # The feeder's transcript observed every protocol call the handler
      # made: both scripted chunks echoed back through `send`, then the
      # `close` marker — recv, send, AND close all dispatched into the
      # fixture impl.
      transcript = Concurrency.SocketStreamProtocolTest.Scripted.read_transcript(feeder)
      assert(transcript == "ping-1ping-2<closed>")
      _quit = Concurrency.SocketStreamProtocolTest.Scripted.quit(feeder)
    }

    test("the SAME handler serves real TCP through the generated instance starters") {
      base = Socket.live_count()
      server = Concurrency.SocketStreamProtocolTest.Echo.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(0), max_connections: 16})
      port = Socket.Server.port(server)
      assert(port != 0)

      served = Concurrency.SocketStreamProtocolTest.echo_once(port, "stream-echo")
      assert(served == 1)

      drained = Socket.Server.drain(server)
      assert(drained.draining == true)
      assert(Concurrency.SocketStreamProtocolTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }
  }
}
