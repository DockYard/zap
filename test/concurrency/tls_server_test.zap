pub struct Concurrency.TlsServerTest {
  use Zest.Case

  # The HERMETIC Zap TLS client <-> Zap TLS server loopback, through the
  # Socket.Server INSTANCE surface: a real TLS 1.3 handshake, application data
  # both ways, and a clean close, with no network. What this pins, end to end:
  #
  #   * `Socket.Server.start_link(&handler/0, options)` with a
  #     `Socket.Server.Transport.Tls(config)` transport owns the WHOLE TLS
  #     server: the instance binds the `Tls.listen` listener (the fixture
  #     ECDSA cert + key parsed once at bind) and every internal accept
  #     completes the TLS 1.3 SERVER handshake (`Tls.accept`) before handoff;
  #   * for each accepted TLS `Socket` the instance `spawn_link`s the baked
  #     handler entry and `send_move`s it the TLS `Socket` — the SESSION
  #     TRAVELS WITH THE HANDLE across the cross-process move — and the
  #     handler recv/sends over it, the record layer transparently
  #     decrypting/encrypting for the new owner;
  #   * N clients connect CONCURRENTLY with the proven S4
  #     `Tls.connect_host_insecure` (self-signed fixture), each round-tripping
  #     a DISTINCT payload through its own handler over TLS — all N correct;
  #   * a single connection round-trips MULTIPLE messages, proving the moved
  #     TLS session keeps decrypting/encrypting record after record;
  #   * teardown is graceful and leak-exact: `Socket.Server.drain(server)`
  #     closes the listener (which scrubs + frees the stored private key),
  #     blocks until the instance is down, and `Socket.live_count` returns to
  #     baseline — every fd (listener + all TLS connections) reclaimed EXACTLY
  #     once.
  #
  # The single-cert config-parse + bad-cert/bad-key `:tls_config_invalid`
  # bad-path is pinned hermetically gate-OFF in `test/tls_test.zap`; the config
  # parser + the `TlsSession` client/server union + the pinned Reason ABI live
  # in `src/runtime/concurrency/socket_io.zig`'s Zig test suite.

  # ---- the per-connection handler (adopts a MOVED TLS Socket) ---------------

  # ADOPTS the moved TLS `Socket` (`receive Socket`), then echoes over it. Every
  # `Socket.recv`/`Socket.send` here transparently decrypts/encrypts — the handler
  # never touches ciphertext, proving the TLS session survived the send_move and
  # recv/sends correctly under its NEW owner.
  pub fn handler_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    Concurrency.TlsServerTest.echo_serve(conn)
  }

  fn echo_serve(conn :: Socket) -> Nil {
    case Socket.recv(conn, 0, 5000) {
      Socket.Recv.Chunk(bytes) ->
        {
          _sent = Socket.send(conn, bytes)
          Concurrency.TlsServerTest.echo_serve(conn)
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

  # ---- the instance under test ----------------------------------------------

  # One TLS Socket.Server instance over the self-signed fixture: loopback
  # ephemeral port, TLS transport, defaults otherwise.
  fn start_tls_server() -> Pid(Call(Socket.Server.Command)) {
    config = %Tls.ServerConfig{cert_pem: Concurrency.TlsServerTest.cert_pem(), key_pem: Concurrency.TlsServerTest.key_pem(), alpn: ["http/1.1"]}
    Socket.Server.start_link(&Concurrency.TlsServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), transport: Socket.Server.Transport.Tls(config)})
  }

  # ---- clients (separate processes, connect CONCURRENTLY over TLS) ----------

  pub fn client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.TlsServerTest.client_run(port)
    nil
  }

  fn client_run(port :: i64) -> Atom {
    payload = "tls-echo-" <> Integer.to_string(Process.self().raw)
    case Tls.connect_host_insecure("localhost", port, 5000) {
      Result.Error(_e) ->
        {
          _r = Process.send(:tls_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) -> Concurrency.TlsServerTest.client_exchange(client, payload)
    }
  }

  fn client_exchange(client :: Socket, payload :: String) -> Atom {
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
    _closed = Socket.close(client)
    _reported = Process.send(:tls_echo_coordinator, verdict)
    :done
  }

  # A client that round-trips THREE distinct messages over ONE TLS connection —
  # proving the moved server session keeps decrypting/encrypting record after
  # record (not just a single handshake-then-one-message flow).
  pub fn multi_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    _result = Concurrency.TlsServerTest.multi_client_run(port)
    nil
  }

  fn multi_client_run(port :: i64) -> Atom {
    case Tls.connect_host_insecure("localhost", port, 5000) {
      Result.Error(_e) ->
        {
          _r = Process.send(:tls_echo_coordinator, (0 :: i64))
          :connect_failed
        }
      Result.Ok(client) ->
        {
          ok = Concurrency.TlsServerTest.echo_n(client, 3, 0)
          _closed = Socket.close(client)
          _reported = Process.send(:tls_echo_coordinator, ok)
          :done
        }
    }
  }

  # Send+verify `remaining` distinct messages in sequence; returns 1 iff every one
  # echoed back byte-exact.
  fn echo_n(client :: Socket, remaining :: i64, index :: i64) -> i64 {
    case remaining <= 0 {
      true -> (1 :: i64)
      false ->
        {
          payload = "msg-" <> Integer.to_string(index)
          _sent = Socket.send(client, payload)
          case Socket.recv(client, String.length(payload), 5000) {
            Socket.Recv.Chunk(bytes) ->
              case bytes == payload {
                true -> Concurrency.TlsServerTest.echo_n(client, remaining - 1, index + 1)
                false -> (0 :: i64)
              }
            Socket.Recv.TimedOut(_p) -> (0 :: i64)
            Socket.Recv.Closed -> (0 :: i64)
            Socket.Recv.Failed(_e) -> (0 :: i64)
          }
        }
    }
  }

  # ---- coordinator helpers -------------------------------------------------

  fn spawn_clients(remaining :: i64, port :: i64) -> Nil {
    case remaining <= 0 {
      true -> nil
      false ->
        {
          client = Process.spawn(&Concurrency.TlsServerTest.client_entry/0)
          _sent = Process.send((Pid.of(client.raw) :: Pid(i64)), port)
          Concurrency.TlsServerTest.spawn_clients(remaining - 1, port)
        }
    }
  }

  fn collect_verdicts(remaining :: i64, acc :: i64) -> i64 {
    case remaining <= 0 {
      true -> acc
      false ->
        {
          verdict = receive i64 {
            v -> v
            after 20000 -> (-1 :: i64)
          }
          case verdict < 0 {
            true -> acc
            false -> Concurrency.TlsServerTest.collect_verdicts(remaining - 1, acc + verdict)
          }
        }
    }
  }

  fn await_live_count(target :: i64, deadline_ms :: i64) -> Bool {
    case Socket.live_count() == target {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false ->
            {
              _napped = :zig.ProcessRuntime.await_signal_timeout(5)
              Concurrency.TlsServerTest.await_live_count(target, deadline_ms)
            }
        }
    }
  }

  # ---- the exit-gate tests -------------------------------------------------

  describe("Hermetic Zap TLS client <-> Zap TLS Socket.Server instance") {
    test("N clients each complete a TLS 1.3 handshake and round-trip a distinct payload through a send_move'd handler; leak-exact") {
      assert(Process.register(:tls_echo_coordinator))
      base = Socket.live_count()
      server = Concurrency.TlsServerTest.start_tls_server()
      port = Socket.Server.port(server)
      # The TLS listener is now the one live socket above baseline.
      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      client_count = 4
      _spawned = Concurrency.TlsServerTest.spawn_clients(client_count, port)
      total = Concurrency.TlsServerTest.collect_verdicts(client_count, 0)
      # Every one of the concurrent TLS connections handshook + echoed its payload.
      assert(total == client_count)

      # All TLS connection fds reclaimed; only the listener remains.
      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # Graceful teardown: drain closes the listener (scrubbing + freeing the
      # stored private key) and blocks until the instance is down.
      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:tls_echo_coordinator)
    }

    test("one TLS connection round-trips MULTIPLE messages through its send_move'd handler (the moved session keeps decrypting record after record); leak-exact") {
      assert(Process.register(:tls_echo_coordinator))
      base = Socket.live_count()
      server = Concurrency.TlsServerTest.start_tls_server()
      port = Socket.Server.port(server)
      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      client = Process.spawn(&Concurrency.TlsServerTest.multi_client_entry/0)
      _sent = Process.send((Pid.of(client.raw) :: Pid(i64)), port)
      total = Concurrency.TlsServerTest.collect_verdicts(1, 0)
      assert(total == 1)

      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))
      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:tls_echo_coordinator)
    }
  }

  # ---- the self-signed P-256 ECDSA fixture (test/fixtures/tls/*.pem) --------

  fn cert_pem() -> String {
    """
    -----BEGIN CERTIFICATE-----
    MIIBmjCCAT+gAwIBAgIUMMaoyKUPtk7DddXMceDO4Ct8JHkwCgYIKoZIzj0EAwIw
    FDESMBAGA1UEAwwJbG9jYWxob3N0MB4XDTI2MDcxODE5Mjc0MFoXDTM2MDcxNTE5
    Mjc0MFowFDESMBAGA1UEAwwJbG9jYWxob3N0MFkwEwYHKoZIzj0CAQYIKoZIzj0D
    AQcDQgAEB2lsyvra4RAWZq/DqY2o0mxFVhRTYqCNHQepl87hKcH+FvAKtYvMBaeT
    vEdS1EHOoOmcVGvIPFV3JIf4K4+gTqNvMG0wHQYDVR0OBBYEFLyBFnPNF3GlffBT
    AixjsBkC5VSvMB8GA1UdIwQYMBaAFLyBFnPNF3GlffBTAixjsBkC5VSvMA8GA1Ud
    EwEB/wQFMAMBAf8wGgYDVR0RBBMwEYIJbG9jYWxob3N0hwR/AAABMAoGCCqGSM49
    BAMCA0kAMEYCIQDQKSD7MMuxS+Vr1sRd0xlrZR8QSNSEne+zFc+MVdALoAIhAJQN
    kxKtmLXPi6qM6KTlgO9hDglv/Qhl4YFCte+fZJAM
    -----END CERTIFICATE-----
    """
  }

  fn key_pem() -> String {
    """
    -----BEGIN EC PRIVATE KEY-----
    MHcCAQEEILFOeSNPKzUGGtZB1xBhwiKdj5ofWZ8eqpouy+3I/h60oAoGCCqGSM49
    AwEHoUQDQgAEB2lsyvra4RAWZq/DqY2o0mxFVhRTYqCNHQepl87hKcH+FvAKtYvM
    BaeTvEdS1EHOoOmcVGvIPFV3JIf4K4+gTg==
    -----END EC PRIVATE KEY-----
    """
  }

}
