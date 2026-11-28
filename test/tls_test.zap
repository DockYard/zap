pub struct TlsTest {
  use Zest.Case

  # Phase S4 (TLS client) HERMETIC surface proof (gate-OFF, no network): the
  # `Tls.connect`/`connect_host`/`connect_host_insecure`/`upgrade` surface
  # COMPILES + COMPOSES over the plaintext `Socket` transport, the S4 error
  # arms decode, and every failure path closes the fd (leak-exact against
  # `Socket.live_count`). The over-the-wire POSITIVE proof (a real HTTPS 200)
  # and the wire NEGATIVE proof (a bad cert REJECTED) run via the opt-in
  # `test/tls_live_test.zap` (set `ZAP_TLS_LIVE=1`); the hermetic wrong-hostname
  # rejection is pinned in `socket_io.zig`'s Zig test suite.

  describe("Socket.Error decodes the S4 TLS reason codes") {
    test("14 -> :tls_cert_invalid and 15 -> :tls_handshake_failed round-trip through reason_from_code") {
      assert(Socket.Error.reason_from_code(14) == :tls_cert_invalid)
      assert(Socket.Error.reason_from_code(15) == :tls_handshake_failed)
    }

    test("the pre-existing arms and the open-set escape hatch are unchanged") {
      assert(Socket.Error.reason_from_code(1) == :econnrefused)
      assert(Socket.Error.reason_from_code(2) == :etimedout)
      assert(Socket.Error.reason_from_code(13) == :einval)
      assert(Socket.Error.reason_from_code(99) == :unknown)
      assert(Socket.Error.reason_from_code(1000) == :unknown)
    }

    test("from_code builds a typed %Socket.Error carrying the TLS reason") {
      error = Socket.Error.from_code(14)
      assert(error.reason == :tls_cert_invalid)
    }

    test("16 -> :tls_no_matching_cert and 17 -> :tls_config_invalid (the S5 server arms) round-trip") {
      assert(Socket.Error.reason_from_code(16) == :tls_no_matching_cert)
      assert(Socket.Error.reason_from_code(17) == :tls_config_invalid)
    }

    test("18 -> :tls_handshake_pending (I/O refused on a pending TLS server connection) round-trips") {
      assert(Socket.Error.reason_from_code(18) == :tls_handshake_pending)
    }
  }

  describe("Tls.transport_accept returns a PENDING socket: no I/O before Tls.handshake, and its configuration reference is released on every path") {
    test("recv and send on a pending socket are refused with :tls_handshake_pending and not one byte reaches the client; leak-exact") {
      base = Socket.live_count()
      base_configs = Tls.server_config_live_count()
      assert(TlsTest.pending_refuses_io())
      assert(Socket.live_count() == base)
      assert(Tls.server_config_live_count() == base_configs)
    }

    # The deadline's TIMING (dropped at the deadline, not at the accept poll)
    # is pinned gate-ON by `test/concurrency/tls_server_test.zap` and by the
    # absolute-deadline cell in `socket_io.zig`; this suite also runs gate-OFF,
    # which has no process clock.
    test("Tls.handshake fails a client that never speaks with :etimedout under the deadline the accept set, and closes the connection; leak-exact") {
      base = Socket.live_count()
      base_configs = Tls.server_config_live_count()
      {reason, client_saw_close} = TlsTest.silent_pending_handshake(300)
      assert(reason == :etimedout)
      assert(client_saw_close)
      assert(Socket.live_count() == base)
      assert(Tls.server_config_live_count() == base_configs)
    }

    test("Tls.upgrade_server and Tls.upgrade refuse a pending socket with :einval and close it, releasing its configuration reference; leak-exact") {
      base = Socket.live_count()
      base_configs = Tls.server_config_live_count()
      {server_upgrade_reason, client_upgrade_reason} = TlsTest.pending_upgrade_reasons()
      assert(server_upgrade_reason == :einval)
      assert(client_upgrade_reason == :einval)
      assert(Socket.live_count() == base)
      assert(Tls.server_config_live_count() == base_configs)
    }

    test("Tls.handshake refuses a socket that is not a pending TLS server connection with :einval and closes it; leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.handshake_on_plain_reason() == :einval)
      assert(Socket.live_count() == base)
    }

    test("closing the listener first leaves its configuration alive until the last pending connection it accepted is closed") {
      base = Socket.live_count()
      base_configs = Tls.server_config_live_count()
      assert(TlsTest.listener_closed_before_pending(base_configs))
      assert(Socket.live_count() == base)
      assert(Tls.server_config_live_count() == base_configs)
    }
  }

  describe("Tls.listen validates its Tls.ServerConfig at bind time (gate-OFF, no network)") {
    test("a valid ECDSA cert+key binds a TLS listener; closing it frees the config, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_valid_binds_and_closes())
      assert(Socket.live_count() == base)
    }

    test("a malformed certificate PEM fails Tls.listen with :tls_config_invalid, no listener, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_reason(%Tls.ServerConfig{cert_pem: "not a cert", key_pem: TlsTest.key_pem(), alpn: ([] :: List(String))}) == :tls_config_invalid)
      assert(Socket.live_count() == base)
    }

    test("a private key that does not match the leaf certificate fails with :tls_config_invalid, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_reason(%Tls.ServerConfig{cert_pem: TlsTest.cert_pem(), key_pem: TlsTest.other_key_pem(), alpn: ([] :: List(String))}) == :tls_config_invalid)
      assert(Socket.live_count() == base)
    }
  }

  describe("Tls.connect / connect_host compose over Socket and never leak (gate-OFF)") {
    test("connect_host to a refused port yields a typed Socket.Error (connect leg fails before TLS), leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.connect_host_refused_is_error())
      assert(Socket.live_count() == base)
    }

    test("connect (resolved endpoint) to a refused port yields a typed Socket.Error, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.connect_refused_is_error())
      assert(Socket.live_count() == base)
    }

    test("connect_host to a live NON-TLS peer fails the handshake and CLOSES the fd, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.connect_host_non_tls_handshake_fails())
      assert(Socket.live_count() == base)
    }

    test("connect_host_insecure (the loud opt-in) also composes and closes the fd on a failed handshake, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.connect_host_insecure_non_tls_handshake_fails())
      assert(Socket.live_count() == base)
    }
  }

  describe("Tls.upgrade consumes its plaintext Socket and never leaks (gate-OFF)") {
    test("upgrade over a live NON-TLS peer fails, closes the CONSUMED socket, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.upgrade_non_tls_fails())
      assert(Socket.live_count() == base)
    }
  }

  # ---- helpers ----

  # Bind an ephemeral loopback port, read it, then close the listener so nothing
  # listens there — a deterministic "connection refused" target.
  fn dead_port() -> i64 {
    case Socket.listen(Socket.Address.loopback(0), 1) {
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          _closed = Socket.Listener.close(listener)
          port
        }
      Result.Error(_e) -> 0
    }
  }

  # Tls.connect_host to a dead port: the TCP connect leg fails (:econnrefused)
  # before any TLS, so no socket is ever created — a typed Socket.Error, no crash.
  fn connect_host_refused_is_error() -> Bool {
    case Tls.connect_host("localhost", TlsTest.dead_port(), 1000) {
      Result.Error(_e) -> true
      Result.Ok(socket) ->
        {
          _c = Socket.close(socket)
          false
        }
    }
  }

  fn connect_refused_is_error() -> Bool {
    case Tls.connect(Socket.Address.loopback(TlsTest.dead_port()), "example.com", 1000) {
      Result.Error(_e) -> true
      Result.Ok(socket) ->
        {
          _c = Socket.close(socket)
          false
        }
    }
  }

  # A live loopback listener that never speaks TLS: the TCP connect SUCCEEDS,
  # then the verified handshake writes a ClientHello and waits for a ServerHello
  # that never comes, so it TIMES OUT on the short deadline. Tls.connect_host
  # must return a typed Error AND close the underlying fd (leak-exact).
  fn connect_host_non_tls_handshake_fails() -> Bool {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          outcome = case Tls.connect_host("localhost", port, 300) {
            Result.Error(_e2) -> true
            Result.Ok(socket) ->
              {
                _c = Socket.close(socket)
                false
              }
          }
          _closed = Socket.Listener.close(listener)
          outcome
        }
    }
  }

  fn connect_host_insecure_non_tls_handshake_fails() -> Bool {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          outcome = case Tls.connect_host_insecure("localhost", port, 300) {
            Result.Error(_e2) -> true
            Result.Ok(socket) ->
              {
                _c = Socket.close(socket)
                false
              }
          }
          _closed = Socket.Listener.close(listener)
          outcome
        }
    }
  }

  # STARTTLS over a live NON-TLS peer: connect a plaintext client, then upgrade
  # (consuming it). The handshake times out; Tls.upgrade closes the consumed
  # socket, so no fd leaks. `client` is never used after the upgrade (it was
  # moved) — the move-only consume contract.
  fn upgrade_non_tls_fails() -> Bool {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          outcome = TlsTest.upgrade_client(port)
          _closed = Socket.Listener.close(listener)
          outcome
        }
    }
  }

  fn upgrade_client(port :: i64) -> Bool {
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) -> false
      Result.Ok(client) ->
        case Tls.upgrade(client, "example.com", 300) {
          Result.Error(_e2) -> true
          Result.Ok(secure) ->
            {
              _c = Socket.close(secure)
              false
            }
        }
    }
  }

  # ---- S5 (TLS server) helpers + fixtures ----

  # A valid config binds a TLS listener (a real loopback socket + the parsed
  # config), which we then close — proving the config-attach + close-frees-config
  # lifecycle end to end WITHOUT a handshake (a handshake needs a concurrent
  # client, exercised by the gate-ON `test_concurrency/tls_server_test.zap`).
  fn listen_valid_binds_and_closes() -> Bool {
    config = %Tls.ServerConfig{cert_pem: TlsTest.cert_pem(), key_pem: TlsTest.key_pem(), alpn: ["http/1.1"]}
    case Tls.listen(Socket.Address.loopback(0), config, 16) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        {
          _closed = Socket.Listener.close(listener)
          true
        }
    }
  }

  # ---- pending TLS server connection helpers (Tls.transport_accept) ----
  #
  # Each binds a fixture TLS listener, connects a PLAIN client to it, accepts
  # that connection PENDING, exercises one path, and closes everything it
  # opened. A client that connected is already in the listener's backlog, so
  # the accept needs no concurrent peer (this runs gate-OFF too).

  fn fixture_server_config() -> Tls.ServerConfig {
    %Tls.ServerConfig{cert_pem: TlsTest.cert_pem(), key_pem: TlsTest.key_pem(), alpn: ["http/1.1"]}
  }

  # recv and send on the pending socket are both refused with
  # :tls_handshake_pending, and the client then reads nothing (the refused send
  # wrote no byte).
  fn pending_refuses_io() -> Bool {
    case Tls.listen(Socket.Address.loopback(0), TlsTest.fixture_server_config(), 16) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        case Socket.connect(Socket.Address.loopback(Socket.Listener.local_port(listener)), 5000) {
          Result.Error(_e) ->
            {
              _l = Socket.Listener.close(listener)
              false
            }
          Result.Ok(client) ->
            case Tls.transport_accept(listener, 5000, 5000) {
              Result.Error(_e) ->
                {
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  false
                }
              Result.Ok(pending) ->
                {
                  recv_refused = case Socket.recv(pending, 0, 200) {
                    Socket.Recv.Failed(error) -> error.reason == :tls_handshake_pending
                    Socket.Recv.Chunk(_bytes) -> false
                    Socket.Recv.TimedOut(_partial) -> false
                    Socket.Recv.Closed -> false
                  }
                  send_refused = case Socket.send(pending, "plaintext before the handshake", 200) {
                    Result.Error(error) -> error.reason == :tls_handshake_pending and error.bytes_sent == 0
                    Result.Ok(_sent) -> false
                  }
                  client_saw_nothing = case Socket.recv(client, 0, 200) {
                    Socket.Recv.TimedOut(partial) -> partial == ""
                    Socket.Recv.Chunk(_bytes) -> false
                    Socket.Recv.Closed -> false
                    Socket.Recv.Failed(_e) -> false
                  }
                  _p = Socket.close(pending)
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  recv_refused and send_refused and client_saw_nothing
                }
            }
        }
    }
  }

  # Accept a connection whose client never speaks with a `handshake_timeout_ms`
  # deadline, run Tls.handshake on it, and report the failure reason and
  # whether the client then saw the connection closed.
  fn silent_pending_handshake(handshake_timeout_ms :: i64) -> {Atom, Bool} {
    case Tls.listen(Socket.Address.loopback(0), TlsTest.fixture_server_config(), 16) {
      Result.Error(_e) -> {:listen_failed, false}
      Result.Ok(listener) ->
        case Socket.connect(Socket.Address.loopback(Socket.Listener.local_port(listener)), 5000) {
          Result.Error(_e) ->
            {
              _l = Socket.Listener.close(listener)
              {:connect_failed, false}
            }
          Result.Ok(client) ->
            case Tls.transport_accept(listener, 5000, handshake_timeout_ms) {
              Result.Error(_e) ->
                {
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  {:accept_failed, false}
                }
              Result.Ok(pending) ->
                {
                  reason = case Tls.handshake(pending) {
                    Result.Error(error) -> error.reason
                    Result.Ok(secure) ->
                      {
                        _s = Socket.close(secure)
                        :unexpected_ok
                      }
                  }
                  client_saw_close = case Socket.recv(client, 0, 2000) {
                    Socket.Recv.Closed -> true
                    Socket.Recv.Failed(_e) -> true
                    Socket.Recv.Chunk(_bytes) -> false
                    Socket.Recv.TimedOut(_partial) -> false
                  }
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  {reason, client_saw_close}
                }
            }
        }
    }
  }

  # Two pending connections: the server STARTTLS and the client STARTTLS each
  # refuse one (and close it). Returns both reasons.
  fn pending_upgrade_reasons() -> {Atom, Atom} {
    case Tls.listen(Socket.Address.loopback(0), TlsTest.fixture_server_config(), 16) {
      Result.Error(_e) -> {:listen_failed, :listen_failed}
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          server_upgrade_reason = TlsTest.pending_reason_after(listener, port, :server_upgrade)
          client_upgrade_reason = TlsTest.pending_reason_after(listener, port, :client_upgrade)
          _l = Socket.Listener.close(listener)
          {server_upgrade_reason, client_upgrade_reason}
        }
    }
  }

  # Connect a plain client to `port`, accept it pending from `listener`, and
  # try to STARTTLS the pending socket (`:server_upgrade` or
  # `:client_upgrade`); return the failure reason. The consumed pending socket
  # is closed by the upgrade's failure path.
  fn pending_reason_after(listener :: Socket.Listener, port :: i64, upgrade :: Atom) -> Atom {
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) -> :connect_failed
      Result.Ok(client) ->
        case Tls.transport_accept(listener, 5000, 5000) {
          Result.Error(_e) ->
            {
              _c = Socket.close(client)
              :accept_failed
            }
          Result.Ok(pending) ->
            {
              upgraded = case upgrade == :server_upgrade {
                true -> Tls.upgrade_server(pending, TlsTest.fixture_server_config(), 300)
                false -> Tls.upgrade(pending, "localhost", 300)
              }
              reason = case upgraded {
                Result.Error(error) -> error.reason
                Result.Ok(secure) ->
                  {
                    _s = Socket.close(secure)
                    :unexpected_ok
                  }
              }
              _c = Socket.close(client)
              reason
            }
        }
    }
  }

  # Tls.handshake on an ordinary (plaintext) accepted socket: refused with
  # :einval, and the consumed socket closed.
  fn handshake_on_plain_reason() -> Atom {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_e) -> :listen_failed
      Result.Ok(listener) ->
        case Socket.connect(Socket.Address.loopback(Socket.Listener.local_port(listener)), 5000) {
          Result.Error(_e) ->
            {
              _l = Socket.Listener.close(listener)
              :connect_failed
            }
          Result.Ok(client) ->
            case Socket.accept(listener, 5000) {
              Result.Error(_e) ->
                {
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  :accept_failed
                }
              Result.Ok(accepted) ->
                {
                  reason = case Tls.handshake(accepted) {
                    Result.Error(error) -> error.reason
                    Result.Ok(secure) ->
                      {
                        _s = Socket.close(secure)
                        :unexpected_ok
                      }
                  }
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  reason
                }
            }
        }
    }
  }

  # Close the listener while a connection it accepted is still pending: the
  # configuration stays alive (the pending connection's reference) until that
  # connection closes too.
  fn listener_closed_before_pending(base_configs :: i64) -> Bool {
    case Tls.listen(Socket.Address.loopback(0), TlsTest.fixture_server_config(), 16) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        case Socket.connect(Socket.Address.loopback(Socket.Listener.local_port(listener)), 5000) {
          Result.Error(_e) ->
            {
              _l = Socket.Listener.close(listener)
              false
            }
          Result.Ok(client) ->
            case Tls.transport_accept(listener, 5000, 5000) {
              Result.Error(_e) ->
                {
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  false
                }
              Result.Ok(pending) ->
                {
                  held_by_both = Tls.server_config_live_count() == base_configs + 1
                  _l = Socket.Listener.close(listener)
                  held_by_pending = Tls.server_config_live_count() == base_configs + 1
                  _p = Socket.close(pending)
                  released = Tls.server_config_live_count() == base_configs
                  _c = Socket.close(client)
                  held_by_both and held_by_pending and released
                }
            }
        }
    }
  }

  # The reason atom Tls.listen fails with for a given (bad) config — or
  # :unexpected_ok if it wrongly bound a listener.
  fn listen_reason(config :: Tls.ServerConfig) -> Atom {
    case Tls.listen(Socket.Address.loopback(0), config, 16) {
      Result.Ok(listener) ->
        {
          _closed = Socket.Listener.close(listener)
          :unexpected_ok
        }
      Result.Error(error) -> error.reason
    }
  }

  # The self-signed P-256 ECDSA leaf for localhost (SAN DNS:localhost,
  # IP:127.0.0.1) + its SEC1 key, and a SECOND unrelated EC key that does NOT
  # match the cert. The base64 decoder ignores heredoc indentation whitespace, so
  # these embed the fixtures directly (`test/fixtures/tls/*.pem`).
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

  fn other_key_pem() -> String {
    """
    -----BEGIN EC PRIVATE KEY-----
    MHcCAQEEIP5hU4QR/m6RPjPegL1e87Te38LT+GSOvoPcwhhLD/DuoAoGCCqGSM49
    AwEHoUQDQgAEvgTzXp1tN6aYf29oz9lGCjsojHy5pBnWctWDyAPOvOTpuXDMTaZw
    rOgtpYZ3KbQJH9OlhFYdB/7C2V8vl2OCBQ==
    -----END EC PRIVATE KEY-----
    """
  }

  # ---- P0-16 typed reference identity + custom-anchor surface (RED-FIRST) ----
  #
  # The P0-16 audit defects pinned here (docs/security-remediation ledger
  # P0-16): today `Tls.connect`/`connect_host`/`upgrade` take ONE bare
  # `host :: String` used as BOTH the SNI server name and the certificate
  # verification target (D8) — no DNS-vs-IP type distinction exists from Zap
  # source to the fork verifier, so an IP literal goes on the wire as SNI
  # (D7) and is matched textually against dNSName SANs (D6). The remediation
  # makes the verification target a TYPE: `Tls.ReferenceIdentity` with
  # `Dns`/`IpV4`/`IpV6` variants — an `Ip` identity NEVER emits SNI and
  # matches ONLY exact binary iPAddress SANs. Verified connects against
  # hermetic fixture chains need a custom-anchor mode that never broadens
  # (or is broadened by) the system trust store: `Tls.connect_anchor/4` and
  # `Tls.upgrade_anchor/4` carry the trusted-anchor PEM explicitly.
  #
  # These surface tests are COMPILE RED until `Tls.ReferenceIdentity` and
  # the anchor variants exist; the over-the-wire SNI and forged-chain
  # end-to-end proofs live in `test/concurrency/tls_identity_test.zap`.

  describe("P0-16: Tls.ReferenceIdentity — the verification target is a typed DNS/IP identity, not a bare string") {
    test("Tls.connect/3 accepts a Dns identity (compose over a refused port, leak-exact)") {
      base = Socket.live_count()
      assert(TlsTest.connect_typed_dns_refused_is_error())
      assert(Socket.live_count() == base)
    }

    test("Tls.connect/3 accepts an IpV4 identity (compose over a refused port, leak-exact)") {
      base = Socket.live_count()
      assert(TlsTest.connect_typed_ip4_refused_is_error())
      assert(Socket.live_count() == base)
    }

    test("Tls.connect_host/3 accepts an IpV6 identity (compose over a refused port, leak-exact)") {
      base = Socket.live_count()
      assert(TlsTest.connect_host_typed_ip6_refused_is_error())
      assert(Socket.live_count() == base)
    }

    test("Tls.upgrade/3 accepts a Dns identity (compose over a non-TLS peer, closes the consumed socket, leak-exact)") {
      base = Socket.live_count()
      assert(TlsTest.upgrade_typed_dns_non_tls_fails())
      assert(Socket.live_count() == base)
    }
  }

  describe("P0-16: the custom-anchor mode is explicit and never broadens system trust") {
    test("Tls.connect_anchor/4 takes a trusted-anchor PEM (compose over a refused port, leak-exact)") {
      base = Socket.live_count()
      assert(TlsTest.connect_anchor_refused_is_error())
      assert(Socket.live_count() == base)
    }
  }

  fn connect_typed_dns_refused_is_error() -> Bool {
    identity = Tls.ReferenceIdentity.dns("example.com")
    case Tls.connect(Socket.Address.loopback(TlsTest.dead_port()), identity, 1000) {
      Result.Error(_e) -> true
      Result.Ok(socket) ->
        {
          _c = Socket.close(socket)
          false
        }
    }
  }

  fn connect_typed_ip4_refused_is_error() -> Bool {
    identity = Tls.ReferenceIdentity.ip4(127, 0, 0, 1)
    case Tls.connect(Socket.Address.loopback(TlsTest.dead_port()), identity, 1000) {
      Result.Error(_e) -> true
      Result.Ok(socket) ->
        {
          _c = Socket.close(socket)
          false
        }
    }
  }

  fn connect_host_typed_ip6_refused_is_error() -> Bool {
    identity = Tls.ReferenceIdentity.ip6([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
    case Tls.connect_host(identity, TlsTest.dead_port(), 1000) {
      Result.Error(_e) -> true
      Result.Ok(socket) ->
        {
          _c = Socket.close(socket)
          false
        }
    }
  }

  # STARTTLS with a typed identity over a live NON-TLS peer: the handshake
  # times out; Tls.upgrade closes the CONSUMED socket, so no fd leaks.
  fn upgrade_typed_dns_non_tls_fails() -> Bool {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_e) -> false
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          outcome = TlsTest.upgrade_typed_client(port)
          _closed = Socket.Listener.close(listener)
          outcome
        }
    }
  }

  fn upgrade_typed_client(port :: i64) -> Bool {
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) -> false
      Result.Ok(client) ->
        case Tls.upgrade(client, Tls.ReferenceIdentity.dns("example.com"), 300) {
          Result.Error(_e2) -> true
          Result.Ok(secure) ->
            {
              _c = Socket.close(secure)
              false
            }
        }
    }
  }

  fn connect_anchor_refused_is_error() -> Bool {
    identity = Tls.ReferenceIdentity.dns("victim.example")
    case Tls.connect_anchor(Socket.Address.loopback(TlsTest.dead_port()), identity, TlsTest.p016_root_ca_pem(), 1000) {
      Result.Error(_e) -> true
      Result.Ok(socket) ->
        {
          _c = Socket.close(socket)
          false
        }
    }
  }

  # The P0-16 fixture trust anchor (test/fixtures/tls/p016_root_ca.pem) —
  # the root of the hermetic fixture chains the concurrency suite serves.
  fn p016_root_ca_pem() -> String {
    """
    -----BEGIN CERTIFICATE-----
    MIIBnzCCAUWgAwIBAgIUEflm6QXzx5CiFMW7wscXQmeZT+swCgYIKoZIzj0EAwIw
    HTEbMBkGA1UEAwwSUDAtMTYgVGVzdCBSb290IENBMB4XDTI2MDgwMTA0Mjk0M1oX
    DTQ2MDcyNzA0Mjk0M1owHTEbMBkGA1UEAwwSUDAtMTYgVGVzdCBSb290IENBMFkw
    EwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEk+39vM6T/rgfjg8SDo3+iGHv4P+WWT4d
    5DQECwYRzBdN/Cb6oogHDdecUnua6AEdzcxML5uyv/LFHzt7s5zCnqNjMGEwHQYD
    VR0OBBYEFIEksSZnz/MS02OzPkY3DLwXgNadMB8GA1UdIwQYMBaAFIEksSZnz/MS
    02OzPkY3DLwXgNadMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoG
    CCqGSM49BAMCA0gAMEUCIQDqlgUBqC/2p7QY6WCmXLLlDY2JWDXJQNYsgCXbx4tE
    QQIgc9ofQwkmXZbRfnCNrKdVtIun1x2EeL/mhZkVO11i6Qw=
    -----END CERTIFICATE-----
    """
  }

  # ---- P0-17: TLS server-flight capacity — admission before bind (RED-FIRST) ----
  #
  # The fork TLS server stages its whole flight in a fixed 64KiB buffer with
  # only a flat cert-bytes+512 precheck, so an over-capacity RSA-4096 chain
  # binds today and the overflow fires per-connection at the unauthenticated
  # handshake boundary (panic in safe modes, silent OOB write in optimized
  # modes). The remediation ADMITS or REJECTS the configuration before bind:
  # the worst flight derived from the ACTUAL configuration (per-certificate
  # DER bytes, per-entry framing, widest configured ALPN, the key's largest
  # signature — 512 for RSA-4096 — and the largest negotiable cipher hash —
  # 64 for SHA-512/AEGIS_256) must fit 65536 bytes, and every PEM block must
  # decode to exactly ONE complete top-level DER element consumed to its end.
  #
  # The padded chains below are synthesized from the P0-17 RSA-4096 fixture
  # (test/fixtures/tls/p017_rsa4096_*.pem; regenerate with the fork's
  # lib/std/crypto/tls/p017_gen_fixtures.sh — the pad constants it prints
  # track the leaf's real DER length). Each pad entry is a single complete
  # top-level DER SEQUENCE TLV of filler — what the ingress DER-completeness
  # contract admits for a non-leaf entry. With the 1351-byte leaf:
  #   chain contribution = (1351+5) + (63534+5) + (34+5) = 64934  -> worst
  #   flight EXACTLY 65536 (exact fit MUST bind); the 35-byte tiny variant
  #   makes it 64935 -> one byte over (MUST be rejected before bind).

  describe("P0-17: Tls.listen admits/rejects TLS server configurations at bind (flight capacity)") {
    test("an exact-fit RSA-4096 chain (worst flight == 65536) binds and closes, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.p017_listen_binds(%Tls.ServerConfig{cert_pem: TlsTest.p017_chain_exact_pem(), key_pem: TlsTest.p017_key_pem(), alpn: ([] :: List(String))}))
      assert(Socket.live_count() == base)
    }

    test("a chain one byte over the flight capacity fails Tls.listen with :tls_config_invalid, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_reason(%Tls.ServerConfig{cert_pem: TlsTest.p017_chain_over_pem(), key_pem: TlsTest.p017_key_pem(), alpn: ([] :: List(String))}) == :tls_config_invalid)
      assert(Socket.live_count() == base)
    }

    test("a chain whose non-leaf entry is a TRUNCATED DER element fails with :tls_config_invalid, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_reason(%Tls.ServerConfig{cert_pem: TlsTest.p017_chain_truncated_pem(), key_pem: TlsTest.p017_key_pem(), alpn: ([] :: List(String))}) == :tls_config_invalid)
      assert(Socket.live_count() == base)
    }

    test("a chain whose non-leaf entry has TRAILING BYTES after its DER element fails with :tls_config_invalid, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_reason(%Tls.ServerConfig{cert_pem: TlsTest.p017_chain_trailing_pem(), key_pem: TlsTest.p017_key_pem(), alpn: ([] :: List(String))}) == :tls_config_invalid)
      assert(Socket.live_count() == base)
    }

    test("the exact-fit chain with a 255-byte ALPN configured is over capacity -> :tls_config_invalid, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_reason(%Tls.ServerConfig{cert_pem: TlsTest.p017_chain_exact_pem(), key_pem: TlsTest.p017_key_pem(), alpn: [String.repeat("p", 255)]}) == :tls_config_invalid)
      assert(Socket.live_count() == base)
    }

    test("an ALPN protocol wider than 255 bytes fails with :tls_config_invalid, leak-exact") {
      base = Socket.live_count()
      assert(TlsTest.listen_reason(%Tls.ServerConfig{cert_pem: TlsTest.p017_cert_pem(), key_pem: TlsTest.p017_key_pem(), alpn: [String.repeat("p", 256)]}) == :tls_config_invalid)
      assert(Socket.live_count() == base)
    }
  }

  # Binds a TLS listener with `config` and closes it: true iff the
  # configuration was admitted (the exact-fit guard).
  fn p017_listen_binds(config :: Tls.ServerConfig) -> Bool {
    case Tls.listen(Socket.Address.loopback(0), config, 16) {
      Result.Ok(listener) ->
        {
          _closed = Socket.Listener.close(listener)
          true
        }
      Result.Error(_e) -> false
    }
  }

  # The big padding entry: base64 of a 63534-byte DER SEQUENCE TLV (5-byte
  # long-form header + 0x42 filler). The 8-char prefix covers the first 6 DER
  # bytes; the rest is the "QkJC" quad repeated (generator-pinned constants).
  fn p017_pad_big_block() -> String {
    "-----BEGIN CERTIFICATE-----\n" <> "MIMA+ClC" <> String.repeat("QkJC", 21176) <> "\n-----END CERTIFICATE-----\n"
  }

  # The 34-byte tiny padding entry (exact fit) and its 35-byte sibling (one
  # byte over) — full base64, generator-pinned.
  fn p017_pad_tiny_block() -> String {
    "-----BEGIN CERTIFICATE-----\nMCBCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQg==\n-----END CERTIFICATE-----\n"
  }

  fn p017_pad_tiny_over_block() -> String {
    "-----BEGIN CERTIFICATE-----\nMCFCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkI=\n-----END CERTIFICATE-----\n"
  }

  fn p017_chain_exact_pem() -> String {
    TlsTest.p017_cert_pem() <> "\n" <> TlsTest.p017_pad_big_block() <> TlsTest.p017_pad_tiny_block()
  }

  fn p017_chain_over_pem() -> String {
    TlsTest.p017_cert_pem() <> "\n" <> TlsTest.p017_pad_big_block() <> TlsTest.p017_pad_tiny_over_block()
  }

  # A non-leaf entry that DECLARES a 65536-byte content but whose block ends
  # after 100 bytes: an incomplete top-level DER element.
  fn p017_chain_truncated_pem() -> String {
    TlsTest.p017_cert_pem() <> "\n-----BEGIN CERTIFICATE-----\nMIMBAABCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJC\n-----END CERTIFICATE-----\n"
  }

  # A non-leaf entry that is a COMPLETE 34-byte DER element followed by 2
  # garbage bytes inside the same PEM block.
  fn p017_chain_trailing_pem() -> String {
    TlsTest.p017_cert_pem() <> "\n-----BEGIN CERTIFICATE-----\nMCBCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkJCQkFC\n-----END CERTIFICATE-----\n"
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
