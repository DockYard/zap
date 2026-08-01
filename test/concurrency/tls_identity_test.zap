pub struct Concurrency.TlsIdentityTest {
  use Zest.Case

  # P0-16 RED-FIRST: the typed DNS/IP reference identity over the wire.
  #
  # What this suite pins end to end (docs/security-remediation ledger P0-16):
  #
  #   * T13: a verified client (`Tls.connect_anchor/4`, custom anchors that
  #     NEVER broaden system trust) connecting to a fixture server presenting
  #     the AUDITED FORGED CHAIN — trusted root -> legitimate intermediate ->
  #     attacker CA:FALSE end-entity -> forged victim leaf (SAN dNSName
  #     victim.example) — fails with `%Socket.Error{reason: :tls_cert_invalid}`
  #     BEFORE any application data. Today every adjacent signature edge of
  #     that chain verifies and the walk accepts it (probe-captured in the
  #     fork red commit).
  #   * The legitimate control chain (intermediate-issued victim leaf)
  #     verifies and echoes.
  #   * Typed identity (D6/D7): an `IpV4` identity verifies against the
  #     fixture whose SAN is the 4-byte iPAddress 127.0.0.1 (accept), while
  #     the fixture whose SAN is the dNSName STRING "127.0.0.1" is REJECTED
  #     for an IP identity (the namespaces are disjoint).
  #   * SNI on the wire (T11): a plaintext capture server reads the
  #     ClientHello — a `Dns` identity emits server_name byte-identical to
  #     the verified name; an `IpV4` identity emits NO server_name
  #     extension (RFC 6066).
  #   * `Tls.upgrade_anchor/4` (STARTTLS with typed identity + custom
  #     anchors) rejects the forged chain with :tls_cert_invalid.
  #
  # Every test here is COMPILE RED until `Tls.ReferenceIdentity`,
  # `Tls.connect_anchor/4`, and `Tls.upgrade_anchor/4` exist. The fixtures
  # live in test/fixtures/tls/p016_*.pem (regenerable via the fork's
  # lib/std/crypto/Certificate/p016_gen_fixtures.sh).

  # ---- the per-connection echo handler (adopts a MOVED TLS Socket) ---------

  pub fn echo_handler_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    Concurrency.TlsIdentityTest.echo_serve(conn)
  }

  fn echo_serve(conn :: Socket) -> Nil {
    case Socket.recv(conn, 0, 5000) {
      Socket.Recv.Chunk(bytes) ->
        {
          _sent = Socket.send(conn, bytes)
          Concurrency.TlsIdentityTest.echo_serve(conn)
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

  # ---- the ClientHello capture handler (plaintext transport) ---------------
  #
  # Adopts the moved plaintext Socket, reads the client's first flight (the
  # TLS ClientHello, cleartext), and mails it to the coordinator so the test
  # can assert on the SNI bytes the client put on the wire.
  pub fn capture_handler_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    captured = case Socket.recv(conn, 0, 5000) {
      Socket.Recv.Chunk(bytes) -> bytes
      Socket.Recv.TimedOut(partial) -> partial
      Socket.Recv.Closed -> ""
      Socket.Recv.Failed(_error) -> ""
    }
    _r = Process.send(:p016_identity_coordinator, captured)
    _c = Socket.close(conn)
    nil
  }

  # ---- server starters ------------------------------------------------------

  fn start_chain_server(chain_pem :: String, key_pem :: String) -> Pid(Call(Socket.Server.Command)) {
    config = %Tls.ServerConfig{cert_pem: chain_pem, key_pem: key_pem, alpn: ["http/1.1"]}
    Socket.Server.start_link(&Concurrency.TlsIdentityTest.echo_handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0), transport: Socket.Server.Transport.Tls(config)})
  }

  fn start_capture_server() -> Pid(Call(Socket.Server.Command)) {
    Socket.Server.start_link(&Concurrency.TlsIdentityTest.capture_handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0)})
  }

  # A plaintext server whose handler upgrades the adopted socket to a TLS
  # SERVER session with the forged chain (server-side STARTTLS), then echoes.
  pub fn upgrade_forged_handler_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    config = %Tls.ServerConfig{cert_pem: Concurrency.TlsIdentityTest.forged_chain_pem(), key_pem: Concurrency.TlsIdentityTest.forged_key_pem(), alpn: ["http/1.1"]}
    case Tls.upgrade_server(conn, config, 5000) {
      Result.Ok(secure) -> Concurrency.TlsIdentityTest.echo_serve(secure)
      Result.Error(_e) -> nil
    }
  }

  # ---- coordinator helpers --------------------------------------------------

  fn await_live_count(target :: i64, deadline_ms :: i64) -> Bool {
    case Socket.live_count() == target {
      true -> true
      false ->
        case Process.monotonic_millis() >= deadline_ms {
          true -> false
          false ->
            {
              _napped = :zig.ProcessRuntime.await_signal_timeout(5)
              Concurrency.TlsIdentityTest.await_live_count(target, deadline_ms)
            }
        }
    }
  }

  fn connect_reason(port :: i64, identity :: Tls.ReferenceIdentity, anchors_pem :: String) -> Atom {
    case Tls.connect_anchor(Socket.Address.loopback(port), identity, anchors_pem, 5000) {
      Result.Ok(socket) ->
        {
          _c = Socket.close(socket)
          :unexpected_ok
        }
      Result.Error(error) -> error.reason
    }
  }

  # Connect + echo round-trip over a verified custom-anchor connection;
  # returns true iff the handshake succeeded AND the payload echoed byte-exact.
  fn connect_and_echo(port :: i64, identity :: Tls.ReferenceIdentity, anchors_pem :: String, payload :: String) -> Bool {
    case Tls.connect_anchor(Socket.Address.loopback(port), identity, anchors_pem, 5000) {
      Result.Error(_e) -> false
      Result.Ok(client) ->
        {
          _sent = Socket.send(client, payload)
          verdict = case Socket.recv(client, String.length(payload), 5000) {
            Socket.Recv.Chunk(bytes) -> bytes == payload
            Socket.Recv.TimedOut(_p) -> false
            Socket.Recv.Closed -> false
            Socket.Recv.Failed(_e) -> false
          }
          _closed = Socket.close(client)
          verdict
        }
    }
  }

  # ---- the exit-gate tests --------------------------------------------------

  describe("P0-16 T13: verified custom-anchor connects against fixture chains (the audited forgery fails CLOSED)") {
    test("the forged CA:FALSE-issuer chain is REJECTED with :tls_cert_invalid before any application data; leak-exact") {
      base = Socket.live_count()
      server = Concurrency.TlsIdentityTest.start_chain_server(Concurrency.TlsIdentityTest.forged_chain_pem(), Concurrency.TlsIdentityTest.forged_key_pem())
      port = Socket.Server.port(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      reason = Concurrency.TlsIdentityTest.connect_reason(port, Tls.ReferenceIdentity.dns("victim.example"), Concurrency.TlsIdentityTest.root_ca_pem())
      assert(reason == :tls_cert_invalid)

      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }

    test("the legitimate intermediate-issued chain VERIFIES and echoes through the same custom anchor; leak-exact") {
      base = Socket.live_count()
      server = Concurrency.TlsIdentityTest.start_chain_server(Concurrency.TlsIdentityTest.good_chain_pem(), Concurrency.TlsIdentityTest.good_key_pem())
      port = Socket.Server.port(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      assert(Concurrency.TlsIdentityTest.connect_and_echo(port, Tls.ReferenceIdentity.dns("victim.example"), Concurrency.TlsIdentityTest.root_ca_pem(), "p016-good-echo"))

      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }

    test("an IpV4 identity VERIFIES against the exact binary iPAddress SAN and echoes; leak-exact") {
      base = Socket.live_count()
      server = Concurrency.TlsIdentityTest.start_chain_server(Concurrency.TlsIdentityTest.ip_chain_pem(), Concurrency.TlsIdentityTest.ip_key_pem())
      port = Socket.Server.port(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      assert(Concurrency.TlsIdentityTest.connect_and_echo(port, Tls.ReferenceIdentity.ip4(127, 0, 0, 1), Concurrency.TlsIdentityTest.root_ca_pem(), "p016-ip-echo"))

      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }

    test("an IpV4 identity is REJECTED when the dotted-quad appears only as a dNSName SAN string (disjoint namespaces); leak-exact") {
      base = Socket.live_count()
      server = Concurrency.TlsIdentityTest.start_chain_server(Concurrency.TlsIdentityTest.dns_quad_chain_pem(), Concurrency.TlsIdentityTest.dns_quad_key_pem())
      port = Socket.Server.port(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      reason = Concurrency.TlsIdentityTest.connect_reason(port, Tls.ReferenceIdentity.ip4(127, 0, 0, 1), Concurrency.TlsIdentityTest.root_ca_pem())
      assert(reason == :tls_cert_invalid)

      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }

    test("Tls.upgrade_anchor/4 (STARTTLS with typed identity + custom anchors) REJECTS the forged chain with :tls_cert_invalid; leak-exact") {
      base = Socket.live_count()
      server = Socket.Server.start_link(&Concurrency.TlsIdentityTest.upgrade_forged_handler_entry/0, %Socket.ServerOptions{address: Socket.Address.loopback(0)})
      port = Socket.Server.port(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      outcome = case Socket.connect(Socket.Address.loopback(port), 5000) {
        Result.Error(_e) -> :connect_failed
        Result.Ok(plain) ->
          case Tls.upgrade_anchor(plain, Tls.ReferenceIdentity.dns("victim.example"), Concurrency.TlsIdentityTest.root_ca_pem(), 5000) {
            Result.Error(error) -> error.reason
            Result.Ok(secure) ->
              {
                _c = Socket.close(secure)
                :unexpected_ok
              }
          }
      }
      assert(outcome == :tls_cert_invalid)

      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
    }
  }

  describe("P0-16 T11: SNI on the wire — emitted ONLY for a Dns identity, never for an Ip identity (RFC 6066)") {
    test("a Dns identity emits server_name byte-identical to the verified name in the ClientHello") {
      assert(Process.register(:p016_identity_coordinator))
      base = Socket.live_count()
      server = Concurrency.TlsIdentityTest.start_capture_server()
      port = Socket.Server.port(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      # The handshake fails (the capture server is not TLS) — only the
      # ClientHello on the wire matters here.
      _r = Concurrency.TlsIdentityTest.connect_reason(port, Tls.ReferenceIdentity.dns("p016-sni-check.example"), Concurrency.TlsIdentityTest.root_ca_pem())
      captured = receive String {
        bytes -> bytes
        after 5000 -> ""
      }
      assert(String.contains?(captured, "p016-sni-check.example"))

      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:p016_identity_coordinator)
    }

    test("an IpV4 identity emits NO SNI server_name in the ClientHello — the dotted-quad string never hits the wire") {
      assert(Process.register(:p016_identity_coordinator))
      base = Socket.live_count()
      server = Concurrency.TlsIdentityTest.start_capture_server()
      port = Socket.Server.port(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base + 1, Process.monotonic_millis() + 5000))

      _r = Concurrency.TlsIdentityTest.connect_reason(port, Tls.ReferenceIdentity.ip4(127, 0, 0, 1), Concurrency.TlsIdentityTest.root_ca_pem())
      captured = receive String {
        bytes -> bytes
        after 5000 -> ""
      }
      # The ClientHello arrived (the capture handler recvd + mailed it) ...
      assert(String.length(captured) > 0)
      # ... and the IP literal is NOWHERE in it: no server_name extension was
      # emitted for the IP identity (today it is emitted verbatim — D7).
      assert(String.contains?(captured, "127.0.0.1") == false)

      _drained = Socket.Server.drain(server)
      assert(Concurrency.TlsIdentityTest.await_live_count(base, Process.monotonic_millis() + 5000))
      assert(Socket.live_count() == base)
      _unreg = Process.unregister(:p016_identity_coordinator)
    }
  }

  # ---- the P0-16 fixtures (test/fixtures/tls/p016_*.pem, embedded) ---------

  fn root_ca_pem() -> String {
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

  fn forged_chain_pem() -> String {
    """
    -----BEGIN CERTIFICATE-----
    MIIByjCCAXGgAwIBAgIUMcM6shDQULcyAY4ltXDsT8Fb+wMwCgYIKoZIzj0EAwIw
    GzEZMBcGA1UEAwwQYXR0YWNrZXIuZXhhbXBsZTAeFw0yNjA4MDEwNDI5NDNaFw0z
    NjA3MjkwNDI5NDNaMBkxFzAVBgNVBAMMDnZpY3RpbS5leGFtcGxlMFkwEwYHKoZI
    zj0CAQYIKoZIzj0DAQcDQgAEbzuwTZi4xgUt3ta+wZbkNuL7PgVR5hmZ24RDvbM+
    mfqBPGP9TiyZvg3aPh+Yy2QIloYMxMHoqc0l17qUN2vseaOBlDCBkTAMBgNVHRMB
    Af8EAjAAMA4GA1UdDwEB/wQEAwIHgDAWBgNVHSUBAf8EDDAKBggrBgEFBQcDATAZ
    BgNVHREEEjAQgg52aWN0aW0uZXhhbXBsZTAdBgNVHQ4EFgQUpRr9kZV91H0v/Rag
    4wlCHs30eg8wHwYDVR0jBBgwFoAUlasY+aC0PF40hHrfrWHMa98IV70wCgYIKoZI
    zj0EAwIDRwAwRAIgVEMvx0r24xAUz5CiI8/7dCw5UKm+a1212s0getP5BQACIG4G
    XLOuKpV3pGhqF1sZbhq/dGJ9UzBZLubHnKKinMct
    -----END CERTIFICATE-----
    -----BEGIN CERTIFICATE-----
    MIIB2jCCAX+gAwIBAgIUJzJ0OEAIzCZN3HD0Ns96utH6UaowCgYIKoZIzj0EAwIw
    JTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlhdGUgQ0EwHhcNMjYwODAx
    MDQyOTQzWhcNMzYwNzI5MDQyOTQzWjAbMRkwFwYDVQQDDBBhdHRhY2tlci5leGFt
    cGxlMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEs3nubhV7uFcpaPxL15fDg6ow
    Qv5yCkx/Q7uTbxrw0pYjkNJwGXCwER1buVWSIZadJHbrUcN5McUqPfWM70vTA6OB
    ljCBkzAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDAWBgNVHSUBAf8EDDAK
    BggrBgEFBQcDATAbBgNVHREEFDASghBhdHRhY2tlci5leGFtcGxlMB0GA1UdDgQW
    BBSVqxj5oLQ8XjSEet+tYcxr3whXvTAfBgNVHSMEGDAWgBR6VUfEWg7b17+r8QPL
    GDTfqFShmzAKBggqhkjOPQQDAgNJADBGAiEApwiMD2+xZTLNCU3/pBEELCVuGC1B
    NFJZPyBqwGEJg/ECIQD9tcOvIHs6FufFxLR5TNygfLlfk/icxF+/Xa7IHPqsCQ==
    -----END CERTIFICATE-----
    -----BEGIN CERTIFICATE-----
    MIIBqjCCAVCgAwIBAgIUP7gSbJfexmsEkAwhkvIh9Vzch74wCgYIKoZIzj0EAwIw
    HTEbMBkGA1UEAwwSUDAtMTYgVGVzdCBSb290IENBMB4XDTI2MDgwMTA0Mjk0M1oX
    DTM2MDcyOTA0Mjk0M1owJTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlh
    dGUgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASgr6588s0Il0FXR0haqGQ+
    PAaRtQvJN2RTgarz4tQN4co1lgPaPbbCIxAqPtJQM/rDRZgFzdNFZPltrGWoiFmL
    o2YwZDASBgNVHRMBAf8ECDAGAQH/AgEBMA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4E
    FgQUelVHxFoO29e/q/EDyxg036hUoZswHwYDVR0jBBgwFoAUgSSxJmfP8xLTY7M+
    RjcMvBeA1p0wCgYIKoZIzj0EAwIDSAAwRQIgVVzVyykeIQoDIOVNlkq7eN9oeZ/8
    +46X6YdKy6875jICIQDcyNSEQtRCHFUsFkZHvsM/o4r0uLth+vgAYVpF3HX3Vw==
    -----END CERTIFICATE-----
    """
  }

  fn forged_key_pem() -> String {
    """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgVOmDq3uRXYj6Wlm3
    0+wjllW5ouyBUHX8sK73tfFjG4ahRANCAARvO7BNmLjGBS3e1r7BluQ24vs+BVHm
    GZnbhEO9sz6Z+oE8Y/1OLJm+Ddo+H5jLZAiWhgzEweipzSXXupQ3a+x5
    -----END PRIVATE KEY-----
    """
  }

  fn good_chain_pem() -> String {
    """
    -----BEGIN CERTIFICATE-----
    MIIB1TCCAXugAwIBAgIUJzJ0OEAIzCZN3HD0Ns96utH6UaswCgYIKoZIzj0EAwIw
    JTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlhdGUgQ0EwHhcNMjYwODAx
    MDQyOTQzWhcNMzYwNzI5MDQyOTQzWjAZMRcwFQYDVQQDDA52aWN0aW0uZXhhbXBs
    ZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABJ7rl4ob34NGml/lk7ks2nK5jJ0R
    ZDfmF+lq/YGwbUqHtdBXC/Y3EqVKHHoFtS8JlmN62tH+uj9RAD059DnwrFSjgZQw
    gZEwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4AwFgYDVR0lAQH/BAwwCgYI
    KwYBBQUHAwEwGQYDVR0RBBIwEIIOdmljdGltLmV4YW1wbGUwHQYDVR0OBBYEFEcK
    y+xtxg1yVbzIgu7/9WBC1An9MB8GA1UdIwQYMBaAFHpVR8RaDtvXv6vxA8sYNN+o
    VKGbMAoGCCqGSM49BAMCA0gAMEUCIQCouHLp/Y/UilBOGonSQdI4xLCP/ITI0WbC
    iHvTjSv3RwIgM3cv/QKqzWDlQgdpiKm+Qc+Vx7IN1cm+ZJw6RAPBk4Q=
    -----END CERTIFICATE-----
    -----BEGIN CERTIFICATE-----
    MIIBqjCCAVCgAwIBAgIUP7gSbJfexmsEkAwhkvIh9Vzch74wCgYIKoZIzj0EAwIw
    HTEbMBkGA1UEAwwSUDAtMTYgVGVzdCBSb290IENBMB4XDTI2MDgwMTA0Mjk0M1oX
    DTM2MDcyOTA0Mjk0M1owJTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlh
    dGUgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASgr6588s0Il0FXR0haqGQ+
    PAaRtQvJN2RTgarz4tQN4co1lgPaPbbCIxAqPtJQM/rDRZgFzdNFZPltrGWoiFmL
    o2YwZDASBgNVHRMBAf8ECDAGAQH/AgEBMA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4E
    FgQUelVHxFoO29e/q/EDyxg036hUoZswHwYDVR0jBBgwFoAUgSSxJmfP8xLTY7M+
    RjcMvBeA1p0wCgYIKoZIzj0EAwIDSAAwRQIgVVzVyykeIQoDIOVNlkq7eN9oeZ/8
    +46X6YdKy6875jICIQDcyNSEQtRCHFUsFkZHvsM/o4r0uLth+vgAYVpF3HX3Vw==
    -----END CERTIFICATE-----
    """
  }

  fn good_key_pem() -> String {
    """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgv9kYGsx1SohEsoUx
    IFd/+gpUwWFwYv/PmzfHFURzJmihRANCAASe65eKG9+DRppf5ZO5LNpyuYydEWQ3
    5hfpav2BsG1Kh7XQVwv2NxKlShx6BbUvCZZjetrR/ro/UQA9OfQ58KxU
    -----END PRIVATE KEY-----
    """
  }

  fn ip_chain_pem() -> String {
    """
    -----BEGIN CERTIFICATE-----
    MIIBxzCCAW2gAwIBAgIUJzJ0OEAIzCZN3HD0Ns96utH6Ua8wCgYIKoZIzj0EAwIw
    JTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlhdGUgQ0EwHhcNMjYwODAx
    MDQyOTQzWhcNMzYwNzI5MDQyOTQzWjAVMRMwEQYDVQQDDAppcC5leGFtcGxlMFkw
    EwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEeKzt11efExYnetfUhGFrJ/DlZ3uYrNIp
    0X3Sun6He8tZSbD/0Qzf0H89/v6+zwH2bIlWcf5MfptuNI9kI7WXqKOBijCBhzAM
    BgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDAWBgNVHSUBAf8EDDAKBggrBgEF
    BQcDATAPBgNVHREECDAGhwR/AAABMB0GA1UdDgQWBBR9RcQn72X2zwS4gEbgFqL9
    h/P2jTAfBgNVHSMEGDAWgBR6VUfEWg7b17+r8QPLGDTfqFShmzAKBggqhkjOPQQD
    AgNIADBFAiARXsvbsJ+2RYy+gKDz1vQ/pIUlIabAelVxzkTqHKudBQIhANWbM6dg
    MKCZVWt4CgsVLdOmOP6xrIcntfIUvNri3GuK
    -----END CERTIFICATE-----
    -----BEGIN CERTIFICATE-----
    MIIBqjCCAVCgAwIBAgIUP7gSbJfexmsEkAwhkvIh9Vzch74wCgYIKoZIzj0EAwIw
    HTEbMBkGA1UEAwwSUDAtMTYgVGVzdCBSb290IENBMB4XDTI2MDgwMTA0Mjk0M1oX
    DTM2MDcyOTA0Mjk0M1owJTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlh
    dGUgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASgr6588s0Il0FXR0haqGQ+
    PAaRtQvJN2RTgarz4tQN4co1lgPaPbbCIxAqPtJQM/rDRZgFzdNFZPltrGWoiFmL
    o2YwZDASBgNVHRMBAf8ECDAGAQH/AgEBMA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4E
    FgQUelVHxFoO29e/q/EDyxg036hUoZswHwYDVR0jBBgwFoAUgSSxJmfP8xLTY7M+
    RjcMvBeA1p0wCgYIKoZIzj0EAwIDSAAwRQIgVVzVyykeIQoDIOVNlkq7eN9oeZ/8
    +46X6YdKy6875jICIQDcyNSEQtRCHFUsFkZHvsM/o4r0uLth+vgAYVpF3HX3Vw==
    -----END CERTIFICATE-----
    """
  }

  fn ip_key_pem() -> String {
    """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgWZSzsKb7Hz0GfQyc
    rJhiOQXC1mPX1+/z9WD8e3ixT3ChRANCAAR4rO3XV58TFid619SEYWsn8OVne5is
    0inRfdK6fod7y1lJsP/RDN/Qfz3+/r7PAfZsiVZx/kx+m240j2QjtZeo
    -----END PRIVATE KEY-----
    """
  }

  fn dns_quad_chain_pem() -> String {
    """
    -----BEGIN CERTIFICATE-----
    MIIB0jCCAXigAwIBAgIUJzJ0OEAIzCZN3HD0Ns96utH6UbEwCgYIKoZIzj0EAwIw
    JTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlhdGUgQ0EwHhcNMjYwODAx
    MDQyOTQzWhcNMzYwNzI5MDQyOTQzWjAbMRkwFwYDVQQDDBBkbnMtcXVhZC5leGFt
    cGxlMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE7v1LiSt/3cV2+bhOtxM8BkJJ
    Ox23PTb4/7n9f5swI0I7UFuWbuSOofeENhhbCfGtVG25bE6mwGjL6cKDyFwtGKOB
    jzCBjDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDAWBgNVHSUBAf8EDDAK
    BggrBgEFBQcDATAUBgNVHREEDTALggkxMjcuMC4wLjEwHQYDVR0OBBYEFAFsKeGK
    Cxc888IYSXvEL7wGnSvvMB8GA1UdIwQYMBaAFHpVR8RaDtvXv6vxA8sYNN+oVKGb
    MAoGCCqGSM49BAMCA0gAMEUCICGjiU3UdGt14iUSOeeBD8LK7x0BOGgZCaA6kVM2
    8YeZAiEAsEx9JwAuuE5+yIdSxc1a9LYf/oDzUElzsGBCXHxLi4g=
    -----END CERTIFICATE-----
    -----BEGIN CERTIFICATE-----
    MIIBqjCCAVCgAwIBAgIUP7gSbJfexmsEkAwhkvIh9Vzch74wCgYIKoZIzj0EAwIw
    HTEbMBkGA1UEAwwSUDAtMTYgVGVzdCBSb290IENBMB4XDTI2MDgwMTA0Mjk0M1oX
    DTM2MDcyOTA0Mjk0M1owJTEjMCEGA1UEAwwaUDAtMTYgVGVzdCBJbnRlcm1lZGlh
    dGUgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASgr6588s0Il0FXR0haqGQ+
    PAaRtQvJN2RTgarz4tQN4co1lgPaPbbCIxAqPtJQM/rDRZgFzdNFZPltrGWoiFmL
    o2YwZDASBgNVHRMBAf8ECDAGAQH/AgEBMA4GA1UdDwEB/wQEAwIBBjAdBgNVHQ4E
    FgQUelVHxFoO29e/q/EDyxg036hUoZswHwYDVR0jBBgwFoAUgSSxJmfP8xLTY7M+
    RjcMvBeA1p0wCgYIKoZIzj0EAwIDSAAwRQIgVVzVyykeIQoDIOVNlkq7eN9oeZ/8
    +46X6YdKy6875jICIQDcyNSEQtRCHFUsFkZHvsM/o4r0uLth+vgAYVpF3HX3Vw==
    -----END CERTIFICATE-----
    """
  }

  fn dns_quad_key_pem() -> String {
    """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgSTdstPGKlRIOiRTz
    NC7o7Vz8LMuaK3OtAA1xO9B027ChRANCAATu/UuJK3/dxXb5uE63EzwGQkk7Hbc9
    Nvj/uf1/mzAjQjtQW5Zu5I6h94Q2GFsJ8a1UbblsTqbAaMvpwoPIXC0Y
    -----END PRIVATE KEY-----
    """
  }

}
