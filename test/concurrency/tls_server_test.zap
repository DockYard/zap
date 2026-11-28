pub struct Concurrency.TlsServerTest {
  use Zest.Case

  # The HERMETIC Zap TLS client <-> Zap TLS server loopback, through the
  # Socket.Server INSTANCE surface: a real TLS 1.3 handshake, application data
  # both ways, and a clean close, with no network. What this pins, end to end:
  #
  #   * `Socket.Server.start_link(&handler/0, options)` with a
  #     `Socket.Server.Transport.Tls(config)` transport owns the WHOLE TLS
  #     server: the instance binds the `Tls.listen` listener (the fixture
  #     ECDSA cert + key parsed once at bind); its acceptor only ACCEPTS
  #     (`Tls.transport_accept`) and moves each still-pending connection to
  #     its own connection process, which completes the TLS 1.3 SERVER
  #     handshake (`Tls.handshake`, under `handshake_timeout_ms`) before
  #     the handler runs;
  #   * that process then `send_move`s the established TLS `Socket` to
  #     itself and calls the baked handler entry, whose `receive Socket`
  #     adopts it — the SESSION TRAVELS WITH THE HANDLE — and the handler
  #     recv/sends over it, the record layer transparently
  #     decrypting/encrypting for its owner;
  #   * a client whose handshake is slow (past the accept poll) or never
  #     comes neither holds the acceptor nor outlives its deadline, and a
  #     drain that closes the listener mid-handshake leaves the shared
  #     configuration alive for that handshake, and one whose grace runs out
  #     first kills the handshaking connection process, which releases its
  #     reference with its socket;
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

  # ---- handshake-deadline clients (each in its OWN process, so a nap parks
  # only that client and its reports reach the coordinator in order) --------

  # Connects PLAIN, reports `-2` (connected), holds its ClientHello back for
  # the delay it is sent, then completes the TLS handshake over the same
  # connection (`Tls.upgrade_anchor`, the self-signed fixture as its own
  # anchor) and echoes: reports `1` on a byte-exact echo, `0` otherwise, `-1`
  # if the plain connect failed.
  pub fn delayed_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    delay_ms = receive i64 {
      d -> d
    }
    report = case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) -> (-1 :: i64)
      Result.Ok(plain) ->
        {
          _connected = Process.send(:tls_echo_coordinator, (-2 :: i64))
          _napped = Concurrency.TlsServerTest.nap_until(Process.monotonic_millis() + delay_ms)
          Concurrency.TlsServerTest.upgrade_and_echo(plain, "slow-client-echo")
        }
    }
    _reported = Process.send(:tls_echo_coordinator, report)
    nil
  }

  # Connects PLAIN, reports `-2` (connected), and never sends a byte: it
  # reads until the server drops it and reports how many milliseconds after
  # its connect that happened (a read that idles into its own 5 s timeout
  # reports ~5000 — the server never dropped it).
  pub fn silent_client_entry() -> Nil {
    port = receive i64 {
      p -> p
    }
    report = case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) -> (-1 :: i64)
      Result.Ok(silent) ->
        {
          connected_at = Process.monotonic_millis()
          _connected = Process.send(:tls_echo_coordinator, (-2 :: i64))
          _observed = Socket.recv(silent, 0, 5000)
          elapsed = Process.monotonic_millis() - connected_at
          _closed = Socket.close(silent)
          elapsed
        }
    }
    _reported = Process.send(:tls_echo_coordinator, report)
    nil
  }

  # Park this (unlinked, signal-free) client process until `deadline_ms`.
  fn nap_until(deadline_ms :: i64) -> Bool {
    remaining = deadline_ms - Process.monotonic_millis()
    case remaining <= 0 {
      true -> true
      false ->
        {
          _signalled = :zig.ProcessRuntime.await_signal_timeout(remaining)
          Concurrency.TlsServerTest.nap_until(deadline_ms)
        }
    }
  }

  # STARTTLS over an already-connected plain socket against the fixture
  # server, then one byte-exact echo: `1` on success, `0` otherwise.
  fn upgrade_and_echo(plain :: Socket, payload :: String) -> i64 {
    case Tls.upgrade_anchor(plain, Tls.ReferenceIdentity.dns("localhost"), Concurrency.TlsServerTest.cert_pem(), 5000) {
      Result.Error(_e) -> (0 :: i64)
      Result.Ok(secure) ->
        {
          _sent = Socket.send(secure, payload)
          verdict = case Socket.recv(secure, String.length(payload), 5000) {
            Socket.Recv.Chunk(bytes) ->
              case bytes == payload {
                true -> (1 :: i64)
                false -> (0 :: i64)
              }
            Socket.Recv.TimedOut(_p) -> (0 :: i64)
            Socket.Recv.Closed -> (0 :: i64)
            Socket.Recv.Failed(_e) -> (0 :: i64)
          }
          _closed = Socket.close(secure)
          verdict
        }
    }
  }

  # A synchronous TLS client in the CALLING process: connect, one echo,
  # close. True on a byte-exact echo.
  fn insecure_echo(port :: i64, payload :: String) -> Bool {
    case Tls.connect_host_insecure("localhost", port, 5000) {
      Result.Error(_e) -> false
      Result.Ok(client) ->
        {
          _sent = Socket.send(client, payload)
          echoed = case Socket.recv(client, String.length(payload), 5000) {
            Socket.Recv.Chunk(bytes) -> bytes == payload
            Socket.Recv.TimedOut(_p) -> false
            Socket.Recv.Closed -> false
            Socket.Recv.Failed(_e) -> false
          }
          _closed = Socket.close(client)
          echoed
        }
    }
  }

  # Drains the instance whose raw handle it is sent (`drain` blocks until the
  # instance is down), then reports `-3` to the coordinator.
  pub fn drainer_entry() -> Nil {
    server_raw = receive u64 {
      raw -> raw
    }
    _drained = Socket.Server.drain((Pid.of(server_raw) :: Pid(Call(Socket.Server.Command))))
    _reported = Process.send(:tls_echo_coordinator, (-3 :: i64))
    nil
  }

  # Poll the instance (bounded) until exactly `count` connections are admitted.
  fn await_admitted(server :: Pid(Call(Socket.Server.Command)), count :: i64, deadline_ms :: i64) -> Bool {
    case Socket.Server.probe(server).live == count {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false -> Concurrency.TlsServerTest.await_admitted(server, count, deadline_ms)
        }
    }
  }

  # The next report a client process sent the coordinator (`-100` if none
  # arrives within 20 s).
  fn await_report() -> i64 {
    receive i64 {
      report -> report
      after 20000 -> (-100 :: i64)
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

  describe("P0-17: Tls.upgrade_server shares the Tls.listen admission contract (shared builder)") {
    # The identical one-byte-over RSA-4096 chain that test/tls_test.zap proves
    # Tls.listen rejects must be rejected by Tls.upgrade_server with the
    # identical typed reason — both surfaces route through the single
    # tlsServerConfigCreate builder, so identical oversized material is
    # rejected identically. The consumed plaintext socket is closed on the
    # failure path, so the test stays leak-exact.
    test("upgrade_server with a chain one byte over the flight capacity fails with :tls_config_invalid, closes the consumed socket, leak-exact") {
      base = Socket.live_count()
      assert(Concurrency.TlsServerTest.p017_upgrade_over_rejected())
      assert(Socket.live_count() == base)
    }

    test("upgrade_server with a TRUNCATED non-leaf DER entry fails with :tls_config_invalid, leak-exact") {
      base = Socket.live_count()
      assert(Concurrency.TlsServerTest.p017_upgrade_truncated_rejected())
      assert(Socket.live_count() == base)
    }
  }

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

  describe("The TLS server handshake runs in each connection's own process under handshake_timeout_ms, never under the accept poll") {
    test("a client that holds its ClientHello back past the 50 ms accept poll still completes the handshake and echoes (default options); leak-exact") {
      assert(Process.register(:tls_echo_coordinator))
      base = Socket.live_count()
      server = Concurrency.TlsServerTest.start_tls_server()
      port = Socket.Server.port(server)
      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      client = Process.spawn(&Concurrency.TlsServerTest.delayed_client_entry/0)
      _port_sent = Process.send((Pid.of(client.raw) :: Pid(i64)), port)
      _delay_sent = Process.send((Pid.of(client.raw) :: Pid(i64)), (300 :: i64))
      assert(Concurrency.TlsServerTest.await_report() == -2)
      # The ClientHello arrived 300 ms after the accept — six accept polls
      # later — and the handshake still completed under its own deadline.
      assert(Concurrency.TlsServerTest.await_report() == 1)

      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))
      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      _unreg = Process.unregister(:tls_echo_coordinator)
    }

    test("a client that never speaks is dropped at handshake_timeout_ms and never holds the acceptor: a client connecting right behind it handshakes and echoes promptly; leak-exact") {
      assert(Process.register(:tls_echo_coordinator))
      base = Socket.live_count()
      config = %Tls.ServerConfig{cert_pem: Concurrency.TlsServerTest.cert_pem(), key_pem: Concurrency.TlsServerTest.key_pem(), alpn: ["http/1.1"]}
      # A long accept poll and a short handshake deadline, so the two
      # bounds are unmistakable apart.
      server = Socket.Server.start_link(&Concurrency.TlsServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), transport: Socket.Server.Transport.Tls(config), accept_poll_ms: 3000, handshake_timeout_ms: 500})
      port = Socket.Server.port(server)
      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      silent = Process.spawn(&Concurrency.TlsServerTest.silent_client_entry/0)
      _port_sent = Process.send((Pid.of(silent.raw) :: Pid(i64)), port)
      assert(Concurrency.TlsServerTest.await_report() == -2)

      # The silent connection was accepted first; a real client behind it is
      # served at once — the acceptor is not waiting on anyone's handshake.
      started_at = Process.monotonic_millis()
      assert(Concurrency.TlsServerTest.insecure_echo(port, "behind-the-silent-client"))
      assert(Process.monotonic_millis() - started_at < 1500)

      # The silent client is dropped at its 500 ms handshake deadline — not
      # at the 3000 ms accept poll, and not at the handler's 5000 ms recv.
      silent_elapsed = Concurrency.TlsServerTest.await_report()
      assert(silent_elapsed >= 400)
      assert(silent_elapsed < 2000)

      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))
      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      _unreg = Process.unregister(:tls_echo_coordinator)
    }

    test("draining while a connection's handshake is in flight keeps the shared configuration alive for it: the handshake completes after the listener closed and echoes; the configuration and every fd are freed after") {
      assert(Process.register(:tls_echo_coordinator))
      base = Socket.live_count()
      base_configs = Tls.server_config_live_count()
      server = Concurrency.TlsServerTest.start_tls_server()
      port = Socket.Server.port(server)
      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))
      assert(Tls.server_config_live_count() == base_configs + 1)

      client = Process.spawn(&Concurrency.TlsServerTest.delayed_client_entry/0)
      _port_sent = Process.send((Pid.of(client.raw) :: Pid(i64)), port)
      _delay_sent = Process.send((Pid.of(client.raw) :: Pid(i64)), (1500 :: i64))
      assert(Concurrency.TlsServerTest.await_report() == -2)
      # Accepted and admitted: its connection process is now waiting, in its
      # handshake, for a ClientHello that comes 1500 ms after the connect.
      assert(Concurrency.TlsServerTest.await_admitted(server, 1, Process.monotonic_millis() + 5000))

      drainer = Process.spawn(&Concurrency.TlsServerTest.drainer_entry/0)
      _server_sent = Process.send((Pid.of(drainer.raw) :: Pid(u64)), server.raw)
      # The acceptor closes the listener within one poll (the listener, the
      # accepted connection and the client's end -> the latter two remain) ...
      assert(Concurrency.TlsServerTest.await_live_count(base + 2, Process.monotonic_millis() + 5000))
      # ... dropping its reference; the pending connection still holds the
      # configuration (and its private key) for its in-flight handshake.
      assert(Tls.server_config_live_count() == base_configs + 1)

      # The client's handshake ran AFTER the listener closed and echoed (1);
      # the drain then completed (-3). The two reports may arrive either way
      # round.
      first = Concurrency.TlsServerTest.await_report()
      second = Concurrency.TlsServerTest.await_report()
      assert((first == 1 and second == -3) or (first == -3 and second == 1))

      # The last holder let go: the configuration is scrubbed and freed, and
      # every fd was reclaimed exactly once.
      assert(Tls.server_config_live_count() == base_configs)
      assert(Concurrency.TlsServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      _unreg = Process.unregister(:tls_echo_coordinator)
    }

    test("a drain whose grace is shorter than the handshake deadline kills a connection process mid-handshake: its configuration reference and its socket are released, and the client is dropped at once") {
      assert(Process.register(:tls_echo_coordinator))
      base = Socket.live_count()
      base_configs = Tls.server_config_live_count()
      config = %Tls.ServerConfig{cert_pem: Concurrency.TlsServerTest.cert_pem(), key_pem: Concurrency.TlsServerTest.key_pem(), alpn: ["http/1.1"]}
      # A 30 s handshake deadline and a 200 ms drain grace: only the drain's
      # force-close can end the silent client's handshake within this test.
      server = Socket.Server.start_link(&Concurrency.TlsServerTest.handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), transport: Socket.Server.Transport.Tls(config), handshake_timeout_ms: 30000, shutdown_timeout_ms: 200})
      port = Socket.Server.port(server)
      assert(Concurrency.TlsServerTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      silent = Process.spawn(&Concurrency.TlsServerTest.silent_client_entry/0)
      _port_sent = Process.send((Pid.of(silent.raw) :: Pid(i64)), port)
      assert(Concurrency.TlsServerTest.await_report() == -2)
      # Admitted: its connection process is parked in the offloaded handshake,
      # waiting for a ClientHello that never comes.
      assert(Concurrency.TlsServerTest.await_admitted(server, 1, Process.monotonic_millis() + 5000))
      assert(Tls.server_config_live_count() == base_configs + 1)

      # The drain closes the listener, waits out the 200 ms grace, and kills
      # the straggler mid-offload; it returns once the instance is down.
      drain_started_at = Process.monotonic_millis()
      _drained = Socket.Server.drain(server)
      assert(Process.monotonic_millis() - drain_started_at < 5000)

      # The kill aborted the handshake and the teardown closed the pending
      # socket: the client read EOF long before its own 5 s recv timeout.
      silent_elapsed = Concurrency.TlsServerTest.await_report()
      assert(silent_elapsed >= 0)
      assert(silent_elapsed < 4000)

      # The killed connection's configuration reference went with its socket:
      # the configuration is scrubbed and freed, and every fd was reclaimed.
      assert(Tls.server_config_live_count() == base_configs)
      assert(Concurrency.TlsServerTest.await_live_count(base, Process.monotonic_millis() + 5000))
      _unreg = Process.unregister(:tls_echo_coordinator)
    }
  }

  # ---- the self-signed P-256 ECDSA fixture (test/fixtures/tls/*.pem) --------

  # P0-17: drive Tls.upgrade_server over an accepted plaintext loopback
  # socket with `chain_pem`. The plaintext client is closed BEFORE the
  # upgrade, so a (pre-fix) config that wrongly ADMITS the material fails its
  # handshake read immediately instead of holding the deadline — the red is
  # fast. Returns true iff the reason is exactly :tls_config_invalid.
  fn p017_upgrade_rejected(chain_pem :: String) -> Bool {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        case Socket.connect(Socket.Address.loopback(Socket.Listener.local_port(listener)), 5000) {
          Result.Error(_e2) ->
            {
              _c = Socket.Listener.close(listener)
              false
            }
          Result.Ok(client) ->
            case Socket.accept(listener, 5000) {
              Result.Error(_e3) ->
                {
                  _c2 = Socket.close(client)
                  _c3 = Socket.Listener.close(listener)
                  false
                }
              Result.Ok(accepted) ->
                {
                  _client_gone = Socket.close(client)
                  config = %Tls.ServerConfig{cert_pem: chain_pem, key_pem: Concurrency.TlsServerTest.p017_key_pem(), alpn: ([] :: List(String))}
                  outcome = case Tls.upgrade_server(accepted, config, 5000) {
                    Result.Error(error) -> error.reason == :tls_config_invalid
                    Result.Ok(secure) ->
                      {
                        _s = Socket.close(secure)
                        false
                      }
                  }
                  _c4 = Socket.Listener.close(listener)
                  outcome
                }
            }
        }
    }
  }

  fn p017_upgrade_over_rejected() -> Bool {
    Concurrency.TlsServerTest.p017_upgrade_rejected(Concurrency.TlsServerTest.p017_chain_over_pem())
  }

  fn p017_upgrade_truncated_rejected() -> Bool {
    Concurrency.TlsServerTest.p017_upgrade_rejected(Concurrency.TlsServerTest.p017_chain_truncated_pem())
  }

  # The P0-17 RSA-4096 fixture + padded chains, identical to the helpers in
  # test/tls_test.zap (see the notes there): pad entries are single complete
  # top-level DER elements; with the 1351-byte leaf the exact chain
  # contribution is 64934 (worst flight == 65536) and the over chain 64935.
  fn p017_pad_big_block() -> String {
    "-----BEGIN CERTIFICATE-----\n" <> "MIMA+ClC" <> String.repeat("QkJC", 21176) <> "\n-----END CERTIFICATE-----\n"
  }

  fn p017_pad_tiny_over_block() -> String {
    "-----BEGIN CERTIFICATE-----\nMCFCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkI=\n-----END CERTIFICATE-----\n"
  }

  fn p017_chain_over_pem() -> String {
    Concurrency.TlsServerTest.p017_cert_pem() <> "\n" <> Concurrency.TlsServerTest.p017_pad_big_block() <> Concurrency.TlsServerTest.p017_pad_tiny_over_block()
  }

  fn p017_chain_truncated_pem() -> String {
    Concurrency.TlsServerTest.p017_cert_pem() <> "\n-----BEGIN CERTIFICATE-----\nMIMBAABCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJC\n-----END CERTIFICATE-----\n"
  }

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

  # The P0-17 RSA-4096 self-signed localhost leaf + PKCS#8 key
  # (test/fixtures/tls/p017_rsa4096_*.pem). The base64 decoder ignores
  # heredoc indentation whitespace.
  fn p017_cert_pem() -> String {
    """
    -----BEGIN CERTIFICATE-----
    MIIFQzCCAyugAwIBAgIURN7ozOoGkps4B2POVKkRYF8xbbkwDQYJKoZIhvcNAQEL
    BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MB4XDTI2MDgwMTEyMDUyOFoXDTM2MDcy
    OTEyMDUyOFowFDESMBAGA1UEAwwJbG9jYWxob3N0MIICIjANBgkqhkiG9w0BAQEF
    AAOCAg8AMIICCgKCAgEAw7XGI/LZC3VduSKD5dUgifLaAVaFNzNX7dSLo9z+E5Ip
    SDirjhm1k1UNUZ+Zgp7i13PC2+pwv7M3uwzKdVlOpz6yufIhc9NUSDuHKrZSBChd
    TXSpiGc1LCcGYlJ05kDzIFZBkp4T61j8NacpUXBxMHqTn/OkvveSxQkO+Ng2VGGT
    jSZS60LmnQT4VKB9DM4mUIEpMNG2Dc89f26Nw513hrOiph6ZDy0SqYVQerwFJcZn
    Yf6nzQ7pFncHO123q0jgo1poHGvqIAPYdO4/XOqU+z/aUC2LrRywtIhbAmyMaBrR
    XfJSEjhP17kO0x4t53cJSskgnBDE7jvKzrghCOAQSh54OfuT9BX8t9Nkaxq5YIKg
    krhg/+Ilum7OyC3e6+xQ7d+ACS9t+RlYjfds+Nr1GFLo2z3h6ViXBeEk6f4SSlMp
    D+z0b1aAn9UiDh50UC7O84u5pZ2M6Tkf+gG0pZjxpXnE0KZPwsp/3mb6j7802CgK
    5lDVvL3boEF7rx+7j2pqUfJrLdZo5hZ7apPDyyXU+DcXAmlp8dZ+bD3P9vDkitGh
    2vJIt+9F/RY+nStiMjmHNS3P1+zPlbo9ddSXfJvOjJviZ7vLSqc51P1Tby0Gnb2D
    RgEen4J9lcnDPdlKChsS5XTKGeFfoRU/NyE/7ZJkIzi9TygJfNS1iDMIGoVaODcC
    AwEAAaOBjDCBiTAdBgNVHQ4EFgQUJPM0iYv9AijTnQUKO++cQbinE08wHwYDVR0j
    BBgwFoAUJPM0iYv9AijTnQUKO++cQbinE08wDAYDVR0TAQH/BAIwADAOBgNVHQ8B
    Af8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwFAYDVR0RBA0wC4IJbG9jYWxo
    b3N0MA0GCSqGSIb3DQEBCwUAA4ICAQA72NjO0+pdTPk2YW477By+jCBXRFJz7cIg
    1CqA359PJ8wrvyLX93CyyT7CFzzS+02MXdC9d1RRvI216zthckmbdtDlambIWMBc
    LJM1CDGrvQ0hYW6WUrGAHMW2dcUgJKBF9KTaBGJbEiyii6N6AzFXYrP2WgHD35Fh
    4WixGsl3k1+Qz+DnWuXhfFFs03x2ALFTAbrUzVJksZrHXfS2kypra8Nn0F44sCqu
    cLxUYCBXaUZIZ++1goXXQKcU1HwoGs1KtNeJsgnvqc4IRLDcJzs1vH3jo0JN1Sdv
    A20ZHivPwJuEijy0U2JAQ+p7B6W1eZNYQg1t47a/tf98PoR3jPUVcXZEeVVA/rAA
    FtrTuIolZggRtkxi391782qDsiagGopiu28Ukn1I8KQAQl48TCjMtKDxzOybDttD
    THqdugy70euGeaJ2enKq1WsJLIMMLCVPM3zFPWxgNyZYwQjITHVBotSquiEycAW3
    qhCSi4FLy6jcI8eSkriAEUMSp3TTVplrkVqYvrjrmSdAzUjjUws5dtAeTDK1vyHB
    qvG7YkFcwGZCkWgcsi2fuMBT4PZw6JCs+3tnSa7PZoS+mj6Uioe5KOhBxaHyP+K4
    ZGjv1zBsas+tmJFG2QJDtFdqqp2bQ1Gum/sGwxrKaoe/iApABrPw17nYaqUSs4yT
    3moD5YqV+Q==
    -----END CERTIFICATE-----
    """
  }

  fn p017_key_pem() -> String {
    """
    -----BEGIN PRIVATE KEY-----
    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
    NCHL1aoWm59fFn/BD3IQcl5jy2fpUH9f
    -----END PRIVATE KEY-----
    """
  }

}
