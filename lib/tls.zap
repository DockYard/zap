

@doc = """
  `Tls` — the value-threaded TLS client AND server surface: a mandatory-
  verification TLS client handshake (Phase S4) and a TLS 1.3 server (Phase S5)
  layered over the `Socket` transport, so an outbound HTTPS connection or an
  inbound TLS accept is one call and every subsequent `Socket.recv` /
  `Socket.send` transparently decrypts / encrypts.

  ## The server surface (Phase S5)

  `Tls.listen(address, config, backlog)` binds a TLS listener carrying a
  `Tls.ServerConfig` (cert chain + private key + ALPN). Accepting a client and
  completing its TLS 1.3 server handshake are TWO steps, so whatever accepts
  never waits on a client's handshake (Erlang's `ssl:transport_accept` /
  `ssl:handshake`):

  - `Tls.transport_accept(listener, timeout_ms, handshake_timeout_ms)` accepts
    the next TCP connection and returns it at once as a PENDING `Socket`: it
    carries the listener's configuration and its own absolute handshake
    deadline, `handshake_timeout_ms` after the accept. It refuses
    `recv`/`send` (`:tls_handshake_pending`) until it is completed.
  - `Tls.handshake(socket)` completes it — typically in the connection's own
    process, after a `Process.send_move` — within that deadline, yielding a
    TLS `Socket` over which `Socket.recv`/`send`/`chunks`/`fold`
    transparently decrypt/encrypt via the SAME record layer the client uses.

  This is how `Socket.Server` serves TLS: its acceptor only accepts, and each
  connection's process runs the handshake, so the acceptor never waits on a
  client's handshake: a slow, distant, or silent client holds its own
  connection process, for at most `handshake_timeout_ms`. Each in-flight
  handshake does occupy one thread of the runtime's shared blocking pool (64
  by default, `ZAP_BLOCKING_MAX_THREADS`), which also runs every socket
  accept, `recv` and `send`, so more simultaneous slow or silent handshakes
  than the pool has threads delay the next accept, and all other socket I/O,
  until handshakes finish or reach their deadlines. `Tls.accept(listener, timeout_ms)` is the one-call
  form (both steps, back to back, in the caller) for a process that serves
  one connection at a time.

  The listener's configuration is SHARED, not copied: the listener and every
  pending connection it accepted each hold one reference, so closing the
  listener while a connection is still mid-handshake never pulls the key out
  from under it, and the private key is scrubbed when the last holder lets go
  (`Tls.server_config_live_count` observes how many configurations are
  alive). Both a pending and an established TLS `Socket` are ordinary
  single-owner `Socket`s: `Process.send_move` one to another process exactly
  like a plaintext one — the configuration reference or the session travels
  with the handle. `Tls.upgrade_server(socket, config, timeout_ms)` is the
  server-side STARTTLS. A bad cert/key fails `Tls.listen` at bind time with
  `:tls_config_invalid`; a client with no usable cert/signature scheme fails
  the handshake with `:tls_no_matching_cert`. The server is TLS 1.3-only (no
  1.2 fallback, no renegotiation).

  ## A TLS socket IS a `Socket`

  Every `Tls` entry point returns the SAME `%Socket{}` handle the plaintext
  layer returns — a TLS connection is a `Socket` DISTINGUISHED by its kind, not
  a new type. The whole `Socket` surface works over it UNCHANGED:
  `Socket.recv`/`recv_exact`/`recv_blob`, `Socket.send`/`send_all`/`send_some`,
  `Socket.chunks`/`fold`, `Socket.shutdown`, `Socket.close`, and the
  `local_address`/`peer_address` accessors. `recv` returns DECRYPTED application
  bytes and `send` ENCRYPTS before it hits the wire — the record layer lives in
  the runtime, so the Zap caller never touches ciphertext. There is no separate
  `Tls.recv`/`Tls.send`; use `Socket`.

  A `send` that FAILS on a TLS connection (its deadline, a kill, a reset) may
  have left the peer partway through a record, so it ends the connection's
  sending side for good: every later `send` fails with that same reason
  without writing a byte, and `Socket.close` then ends the connection without
  a `close_notify` (the peer sees a truncated close, never a corrupt stream).
  `recv` keeps working. Close the connection after a failed send. Even on a
  healthy connection the close's `close_notify` is best effort: it is dropped
  when the peer has left no room in the send buffer (see `Socket.close`).

  ## Mandatory verification (the default, no opt-out on the default path)

  `connect`/`connect_host`/`upgrade` verify the server certificate against BOTH
  the requested identity AND a trust store (the host OS trust store, or the
  explicit anchors of `connect_anchor`/`upgrade_anchor` — a custom-anchor mode
  that NEVER broadens, and is never broadened by, system trust). The identity
  is a TYPED `Tls.ReferenceIdentity` (a plain `String` host is lifted to
  `Dns`): a `Dns` identity is matched against dNSName SANs per RFC 6125 (CN
  fallback only when SAN is absent) and emitted as SNI byte-identically; an
  `IpV4`/`IpV6` identity emits NO SNI (RFC 6066) and matches ONLY the exact
  binary iPAddress SAN — never a CN, never a dNSName string, never a wildcard,
  never the other family.

  LEGACY STRING LIFT SEMANTICS (reviewed P0-16 adjudication): the `String`
  clauses lift EVERY string to `Dns` — including a string whose content is an
  IP literal (`"93.184.216.34"`, `"::1"`). A dotted-quad or colon-hex String
  therefore emits SNI and matches dNSName SANs, exactly like a hostname; it
  is NOT re-typed to `IpV4`/`IpV6` by content. This is deliberate: content-
  based re-typing would silently change the meaning of a caller's String,
  and the TYPED surface is the supported IP-identity path. When connecting
  to an IP literal, pass `Tls.ReferenceIdentity.ip4(...)` /
  `Tls.ReferenceIdentity.ip6(...)` explicitly — that emits NO SNI (RFC 6066)
  and matches ONLY the binary iPAddress SAN. The chain decision is RFC 5280 PATH BUILDING from
  the peer leaf to a trust anchor — never adjacent signature edges: every
  issuer carries Basic Constraints CA:TRUE + keyCertSign, pathLenConstraint is
  enforced per hop, the leaf must satisfy the serverAuth EKU when EKU is
  present, Name Constraints are honored, unrecognized CRITICAL extensions
  fail closed, and md5/sha1-class or unrecognized signature algorithms fail.
  On macOS the OS trust verdict (SecTrust under SecPolicyCreateSSL for the
  typed identity) is additionally authoritative for the SYSTEM store — a
  platform denial is final. A certificate that is expired, not-yet-valid,
  issued for the wrong identity, or signed by an untrusted issuer is REJECTED
  — the call returns `Result.Error(%Socket.Error{reason: :tls_cert_invalid})`
  and the connection is torn down. A non-certificate handshake failure (a
  fatal alert, a malformed message, a record-layer decrypt failure, or the
  transport failing mid-handshake) returns `:tls_handshake_failed`; a
  transport timeout during the handshake surfaces its own `:etimedout`.
  Verification is NEVER silently downgraded, and there is NO renegotiation.

  The ONE escape hatch is the loudly-named, DANGEROUS `connect_host_insecure/3`,
  which disables verification entirely — for testing against self-signed / local
  endpoints ONLY. It is a physically separate code path (its own runtime bridge
  and abi export) that shares nothing with the verified path, so it cannot
  weaken the default.

  ## Timeout / deadline semantics

  `timeout_ms` (`0` = no deadline) bounds each leg of a fresh connect as its own
  poll-quantum-bounded, kill-responsive deadline: first the TCP connect (or the
  DNS + Happy-Eyeballs race for `connect_host`), then — as a fresh deadline —
  the TLS handshake. The handshake itself runs under ONE absolute deadline
  across all of its round trips, so a slowloris handshake times out and stays
  killable (it can never pin a blocking-pool thread). Neither leg uses
  `SO_*TIMEO` (Decision E, §6.1).

  ## Ownership, consume, and dead-letter rules

  A `Tls` `Socket` is single-owner and move-only exactly like a plaintext
  `Socket` (Decision B). `upgrade/3` CONSUMES its plaintext `Socket` argument:
  on success the runtime bumps the handle's generation in place (the STARTTLS
  gen-bump), so the caller's old plaintext handle is STALE everywhere and only
  the returned TLS `Socket` is valid — using the pre-upgrade handle afterward is
  a compile error (move) or a stale-handle panic (a copy that escaped). On
  handshake FAILURE every entry point closes the underlying fd before returning
  the error, so a failed TLS connect never leaks a socket. Move a TLS `Socket`
  to another process with `Process.send_move` (`controlling_process`) just like
  a plaintext one — the session travels with it.

  ## Availability

  Every `Tls` declaration requires the `:network` target capability;
  `wasm32-wasi` rejects socket/TLS code at COMPILE time with the `:network`
  diagnostic. TLS-over-sockets is posix-first.

  ## Examples

      # A minimal HTTPS request over a verified connection:
      case Tls.connect_host("example.com", 443, 5000) {
        Result.Ok(socket) -> {
          _ = Socket.send(socket, "GET / HTTP/1.1\\r\\nHost: example.com\\r\\nConnection: close\\r\\n\\r\\n")
          reply = Socket.fold(socket, "", 5000, fn(acc, bytes) { {:cont, acc <> bytes} })
          _ = Socket.close(socket)
          reply
        }
        Result.Error(%Socket.Error{reason: :tls_cert_invalid}) -> :peer_not_trusted
        Result.Error(_error) -> :unreachable
      }
  """

@available_on(:network)

pub struct Tls {

  @doc = """
    Connects a stream socket to `address` (an already-resolved endpoint) and
    performs a MANDATORY-verification TLS handshake against the TYPED
    `identity` (`Tls.ReferenceIdentity` — a plain `String` host is lifted to
    `Tls.ReferenceIdentity.dns(host)` by this clause), waiting at most
    `timeout_ms` milliseconds per leg (`0` = no deadline). Returns
    `Result.Ok(socket)` — a TLS `Socket` over which `Socket.recv`/`send`
    transparently decrypt/encrypt — or `Result.Error(%Socket.Error{...})`:
    `:tls_cert_invalid` when the server certificate fails verification,
    `:tls_handshake_failed` for a non-certificate handshake failure, or a
    transport reason (`:econnrefused`, `:etimedout`, …) from the connect leg.

    The identity drives BOTH the SNI decision and the certificate match: a
    `Dns` identity emits its name as SNI and matches dNSName SANs (RFC 6125);
    an `IpV4`/`IpV6` identity emits NO SNI (RFC 6066) and matches ONLY the
    exact binary iPAddress SAN — the namespaces are disjoint. `address` is a
    single explicit endpoint (nothing is raced); connect by NAME with DNS +
    Happy Eyeballs is `Tls.connect_host/3`. On ANY failure the underlying fd
    is closed before returning — a failed TLS connect leaks no socket.

    ## Examples

        Tls.connect(Socket.Address.ip4(93, 184, 216, 34, 443), "example.com", 5000)
    """

  @available_on(:network)

  pub fn connect(address :: Socket.Address, host :: String, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    Tls.connect(address, Tls.ReferenceIdentity.dns(host), timeout_ms)
  }

  @available_on(:network)

  pub fn connect(address :: Socket.Address, identity :: Tls.ReferenceIdentity, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case Socket.connect(address, timeout_ms) {
      Result.Ok(socket) ->
        case :zig.SocketRuntime.tls_handshake(socket.zap_socket_handle, Tls.ReferenceIdentity.kind_code(identity), Tls.ReferenceIdentity.wire_payload(identity), "", timeout_ms) {
          0 -> Result(Socket, Socket.Error).Ok(socket)
          reason -> {
            _closed = Socket.close(socket)
            Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(reason)})
          }
        }
      Result.Error(error) -> Result(Socket, Socket.Error).Error(error)
    }
  }

  @doc = """
    Connects to `host:port` by NAME — DNS resolution + RFC 8305 Happy Eyeballs
    (the same racing `Socket.connect_host/3` performs) — then performs a
    MANDATORY-verification TLS handshake against the TYPED `identity` (a
    plain `String` is lifted to `Tls.ReferenceIdentity.dns/1` by this
    clause), waiting at most `timeout_ms` milliseconds per leg (`0` = no
    deadline). Returns `Result.Ok(socket)` (a TLS `Socket`) or
    `Result.Error(%Socket.Error{...})`: `:tls_cert_invalid` on a
    certificate-verification failure, `:tls_handshake_failed` on a non-cert
    handshake failure, `:nxdomain`/`:einval` from the resolve, or a POSIX
    reason (`:econnrefused`, `:etimedout`, …) from the race.

    This is the everyday HTTPS entry point. On ANY failure the underlying fd
    is closed before returning — no socket leak. A `Dns` identity resolves its
    name (DNS + Happy Eyeballs); an `IpV4`/`IpV6` identity connects to its
    literal address DIRECTLY — an IP literal never goes to a resolver and
    never emits SNI.

    ## Examples

        case Tls.connect_host("example.com", 443, 5000) {
          Result.Ok(socket)   -> socket
          Result.Error(_error) -> :unreachable
        }
    """

  @available_on(:network)

  pub fn connect_host(host :: String, port :: i64, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    Tls.connect_host(Tls.ReferenceIdentity.dns(host), port, timeout_ms)
  }

  @available_on(:network)

  pub fn connect_host(identity :: Tls.ReferenceIdentity, port :: i64, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case identity.kind {
      :dns ->
        case Socket.connect_host(identity.dns_name, port, timeout_ms) {
          Result.Ok(socket) ->
            case :zig.SocketRuntime.tls_handshake(socket.zap_socket_handle, Tls.ReferenceIdentity.kind_code(identity), Tls.ReferenceIdentity.wire_payload(identity), "", timeout_ms) {
              0 -> Result(Socket, Socket.Error).Ok(socket)
              reason -> {
                _closed = Socket.close(socket)
                Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(reason)})
              }
            }
          Result.Error(error) -> Result(Socket, Socket.Error).Error(error)
        }
      :ip4 ->
        Tls.connect(Socket.Address.ip4(List.at(identity.octets, 0), List.at(identity.octets, 1), List.at(identity.octets, 2), List.at(identity.octets, 3), port), identity, timeout_ms)
      :ip6 ->
        Tls.connect(Socket.Address.ip6(List.at(identity.octets, 0) * 256 + List.at(identity.octets, 1), List.at(identity.octets, 2) * 256 + List.at(identity.octets, 3), List.at(identity.octets, 4) * 256 + List.at(identity.octets, 5), List.at(identity.octets, 6) * 256 + List.at(identity.octets, 7), List.at(identity.octets, 8) * 256 + List.at(identity.octets, 9), List.at(identity.octets, 10) * 256 + List.at(identity.octets, 11), List.at(identity.octets, 12) * 256 + List.at(identity.octets, 13), List.at(identity.octets, 14) * 256 + List.at(identity.octets, 15), 0, port), identity, timeout_ms)
    }
  }

  @doc = """
    Connects a stream socket to `address` and performs a MANDATORY-verification
    TLS handshake exactly like `connect/3`, but trusts ONLY the anchors in
    `anchors_pem` (PEM-encoded CA certificates) instead of the OS system trust
    store. The custom-anchor mode NEVER broadens — and is never broadened by —
    system trust: a chain that does not terminate at one of the supplied
    anchors fails with `%Socket.Error{reason: :tls_cert_invalid}`. An empty or
    malformed `anchors_pem` fails with `:tls_config_invalid` before any
    handshake bytes are exchanged. This is the entry point for pinning a
    private CA (and for hermetic tests that must not depend on the host trust
    store).

    ## Examples

        Tls.connect_anchor(Socket.Address.ip4(10, 0, 0, 8, 443), Tls.ReferenceIdentity.dns("internal.example"), ca_pem, 5000)
    """

  @available_on(:network)

  pub fn connect_anchor(address :: Socket.Address, identity :: Tls.ReferenceIdentity, anchors_pem :: String, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case Socket.connect(address, timeout_ms) {
      Result.Ok(socket) ->
        case :zig.SocketRuntime.tls_handshake(socket.zap_socket_handle, Tls.ReferenceIdentity.kind_code(identity), Tls.ReferenceIdentity.wire_payload(identity), anchors_pem, timeout_ms) {
          0 -> Result(Socket, Socket.Error).Ok(socket)
          reason -> {
            _closed = Socket.close(socket)
            Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(reason)})
          }
        }
      Result.Error(error) -> Result(Socket, Socket.Error).Error(error)
    }
  }

  @doc = """
    ⚠ DANGEROUS — verification-DISABLED HTTPS, FOR TESTING ONLY. ⚠

    Identical to `connect_host/3` but with certificate verification COMPLETELY
    DISABLED: neither the hostname NOR the CA chain-of-trust is checked, so the
    server may present ANY certificate — including a self-signed or expired one —
    and the connection still succeeds. This makes the connection trivially
    defeatable by a man-in-the-middle: the encryption provides NO authentication.
    NEVER use this against a production endpoint or with real credentials. Use it
    ONLY to talk to a local development server or a self-signed test fixture.

    It routes through a physically SEPARATE runtime bridge and abi export
    (`tls_handshake_insecure` / `zap_socket_tls_handshake_insecure`) that shares
    no code with the verified `connect_host/3`, so enabling insecure mode can
    never weaken the default verified path. `host` is still passed (it is only a
    label here — no SNI is sent when verification is off). On ANY failure the fd
    is closed before returning. The handshake is still deadline- and
    kill-bounded, so even an insecure handshake stays DoS-safe.

    ## Examples

        # Talk to a local self-signed dev server (TESTING ONLY):
        Tls.connect_host_insecure("localhost", 8443, 5000)
    """

  @available_on(:network)

  pub fn connect_host_insecure(host :: String, port :: i64, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case Socket.connect_host(host, port, timeout_ms) {
      Result.Ok(socket) ->
        case :zig.SocketRuntime.tls_handshake_insecure(socket.zap_socket_handle, host, timeout_ms) {
          0 -> Result(Socket, Socket.Error).Ok(socket)
          reason -> {
            _closed = Socket.close(socket)
            Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(reason)})
          }
        }
      Result.Error(error) -> Result(Socket, Socket.Error).Error(error)
    }
  }

  @doc = """
    STARTTLS — upgrades an already-connected plaintext `Socket` to TLS in place
    (the opportunistic-encryption pattern SMTP/IMAP/FTP/PostgreSQL negotiate over
    a plaintext channel). Runs a MANDATORY-verification handshake over the SAME
    fd against the TYPED `identity` (a plain `String` host is lifted to
    `Tls.ReferenceIdentity.dns/1` by this clause — an `IpV4`/`IpV6` identity
    emits no SNI and matches only binary iPAddress SANs), waiting at most
    `timeout_ms` milliseconds (`0` = no deadline).

    CONSUMES its `socket` argument: on success the runtime bumps the handle's
    generation in place, so the passed-in plaintext handle is STALE everywhere
    and ONLY the returned TLS `Socket` is valid — using the old handle after a
    successful upgrade is a compile error (move) or a stale-handle panic. Returns
    `Result.Ok(tls_socket)` on success, or `Result.Error(%Socket.Error{...})` —
    `:tls_cert_invalid` / `:tls_handshake_failed` / a transport reason — on
    failure, in which case the underlying socket is CLOSED (the argument was
    consumed by the move, so it is torn down rather than leaked).

    Because the fd is preserved across the upgrade, a TLS `Socket` produced by
    `upgrade/3` can be handed to another process with `Process.send_move`
    (`controlling_process`) exactly like any other `Socket`.

    Only a PLAINTEXT `Socket` upgrades. One that is already TLS — an
    established session, or an accepted server connection still pending its
    handshake — fails with `:einval` (and, consumed, is closed) before any
    handshake byte is sent.

    ## Examples

        # After the plaintext protocol negotiates STARTTLS:
        case Tls.upgrade(socket, "mail.example.com", 5000) {
          Result.Ok(secure)   -> secure
          Result.Error(_error) -> :starttls_failed
        }
    """

  @available_on(:network)

  pub fn upgrade(socket :: Socket, host :: String, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    Tls.upgrade(socket, Tls.ReferenceIdentity.dns(host), timeout_ms)
  }

  @available_on(:network)

  pub fn upgrade(socket :: Socket, identity :: Tls.ReferenceIdentity, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case :zig.SocketRuntime.tls_upgrade(socket.zap_socket_handle, Tls.ReferenceIdentity.kind_code(identity), Tls.ReferenceIdentity.wire_payload(identity), "", timeout_ms) {
      0 -> {
        _closed = Socket.close(socket)
        Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(:zig.SocketRuntime.last_error())})
      }
      successor_bits -> Result(Socket, Socket.Error).Ok(%Socket{zap_socket_handle: successor_bits})
    }
  }

  @doc = """
    STARTTLS with custom anchors — `upgrade/3` trusting ONLY the anchors in
    `anchors_pem` (PEM-encoded CA certificates) instead of the OS system trust
    store. The custom-anchor mode NEVER broadens — and is never broadened by —
    system trust. An empty or malformed `anchors_pem` fails with
    `:tls_config_invalid`; a chain not terminating at a supplied anchor fails
    with `:tls_cert_invalid`. CONSUMES its `socket` argument exactly like
    `upgrade/3`.

    ## Examples

        case Tls.upgrade_anchor(socket, Tls.ReferenceIdentity.dns("internal.example"), ca_pem, 5000) {
          Result.Ok(secure)   -> secure
          Result.Error(_error) -> :starttls_failed
        }
    """

  @available_on(:network)

  pub fn upgrade_anchor(socket :: Socket, identity :: Tls.ReferenceIdentity, anchors_pem :: String, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case :zig.SocketRuntime.tls_upgrade(socket.zap_socket_handle, Tls.ReferenceIdentity.kind_code(identity), Tls.ReferenceIdentity.wire_payload(identity), anchors_pem, timeout_ms) {
      0 -> {
        _closed = Socket.close(socket)
        Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(:zig.SocketRuntime.last_error())})
      }
      successor_bits -> Result(Socket, Socket.Error).Ok(%Socket{zap_socket_handle: successor_bits})
    }
  }

  @doc = """
    Binds a TLS SERVER LISTENER on `address` (an IPv4 endpoint; port `0` → an
    ephemeral port, discoverable via `Socket.Listener.local_port`) presenting the
    certificate material in `config`. The certificate chain, private key, and
    ALPN list are parsed and validated ONCE here — a bad, unparseable, or
    key-mismatched certificate fails IMMEDIATELY with
    `Result.Error(%Socket.Error{reason: :tls_config_invalid})`, before the socket
    binds, so a mis-configured server never silently accepts connections it
    cannot serve. Returns `Result.Ok(listener)` — a `Socket.Listener` you accept
    from with `Tls.transport_accept/3` (or the one-call `Tls.accept/2`) — or
    `Result.Error(%Socket.Error{...})` with a transport reason (`:eaddrinuse`,
    `:eacces`, …) from the bind.

    The returned listener is an ordinary single-owner `Socket.Listener`. Close it
    with `Socket.Listener.close`: that drops the listener's reference to the
    configuration, and the private key is scrubbed and freed as soon as no
    connection it accepted still needs it for a pending handshake. A
    `Socket.Server` with a `Tls` transport drives it for you.

    ## Examples

        config = %Tls.ServerConfig{cert_pem: cert, key_pem: key, alpn: ["http/1.1"]}
        case Tls.listen(Socket.Address.loopback(0), config, 128) {
          Result.Ok(listener) -> Socket.Listener.local_port(listener)
          Result.Error(%Socket.Error{reason: :tls_config_invalid}) -> -1
          Result.Error(_error) -> 0
        }
    """

  @available_on(:network)

  pub fn listen(address :: Socket.Address, config :: Tls.ServerConfig, backlog :: i64) -> Result(Socket.Listener, Socket.Error) {
    alpn_wire = String.join(config.alpn, "\n")
    case :zig.SocketRuntime.tls_listen(address.a, address.b, address.c, address.d, address.port, backlog, config.cert_pem, config.key_pem, alpn_wire) {
      0 -> Result(Socket.Listener, Socket.Error).Error(Socket.Error.from_code(:zig.SocketRuntime.last_error()))
      handle_bits -> Result(Socket.Listener, Socket.Error).Ok(%Socket.Listener{zap_socket_handle: handle_bits})
    }
  }

  @doc = """
    Accepts the next inbound connection on a TLS `listener` WITHOUT running its
    handshake, waiting at most `timeout_ms` for one to arrive (`0` or a
    negative value = no deadline; the bounded accept a trapping acceptor loop
    needs to stay shutdown-responsive). Returns `Result.Ok(socket)` at once — a PENDING TLS
    `Socket` — or `Result.Error(%Socket.Error{...})`: `:etimedout` when no
    connection arrives in time, `:tls_config_invalid` for a listener that was
    not bound with `Tls.listen`, or a transport reason from the accept.

    The pending `Socket` carries a reference to the listener's configuration and
    its own ABSOLUTE handshake deadline, `handshake_timeout_ms` after this
    accept (`0` or a negative value = none). Complete it with `Tls.handshake/1` before any I/O:
    until then `Socket.recv`/`send` refuse it with `:tls_handshake_pending`. It is
    an ordinary single-owner `Socket`, so it can be `Process.send_move`d first —
    the deadline travels with it and a move never resets it. Because this call
    reads nothing from the client, a slow or silent client can never hold the
    process that accepts: that is the `Socket.Server` TLS acceptor's step.
    Closing a pending `Socket` (or its owner dying) releases its configuration
    reference; the listener's private key is scrubbed when the last holder lets
    go.

    ## Examples

        case Tls.transport_accept(listener, 50, 5000) {
          Result.Ok(pending) ->
            {
              handler = Process.spawn(&MyApp.Connection.serve/0)
              Process.send_move((Pid.of(handler.raw) :: Pid(Socket)), pending)
            }
          Result.Error(%Socket.Error{reason: :etimedout}) -> keep_serving()
          Result.Error(_error) -> :accept_failed
        }
    """

  @available_on(:network)

  pub fn transport_accept(listener :: Socket.Listener, timeout_ms :: i64, handshake_timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case :zig.SocketRuntime.tls_transport_accept(listener.zap_socket_handle, timeout_ms, handshake_timeout_ms) {
      0 -> Result(Socket, Socket.Error).Error(Socket.Error.from_code(:zig.SocketRuntime.last_error()))
      handle_bits -> Result(Socket, Socket.Error).Ok(%Socket{zap_socket_handle: handle_bits})
    }
  }

  @doc = """
    Completes the TLS 1.3 SERVER handshake of a PENDING `Socket` (one
    `Tls.transport_accept/3` returned), in whichever process owns it now,
    within the absolute deadline it was given at its accept. Returns
    `Result.Ok(socket)` — the same connection, now a TLS `Socket` over which
    `Socket.recv`/`send`/`chunks`/`fold` transparently decrypt/encrypt — or
    `Result.Error(%Socket.Error{...})`: `:etimedout` when the deadline passes
    first (including one that had already passed), `:tls_no_matching_cert` when
    the client offers no signature scheme the configured leaf key can produce,
    `:tls_handshake_failed` for any other handshake failure (a fatal alert, a
    malformed/truncated ClientHello, a record-layer failure, or the transport
    failing mid-handshake), or `:einval` for a `Socket` that is not a pending
    TLS server connection.

    CONSUMES `socket`: on failure it is CLOSED before returning (its
    configuration reference released), so a failed or timed-out handshake leaks
    neither the connection nor the key. The handshake runs under ONE absolute
    deadline across its round trips and stays killable, so a slowloris client
    can never pin a blocking-pool thread past the deadline.

    ## Examples

        pending = receive Socket {
          moved -> moved
        }
        case Tls.handshake(pending) {
          Result.Ok(secure)    -> serve(secure)
          Result.Error(_error) -> nil
        }
    """

  @available_on(:network)

  pub fn handshake(socket :: Socket) -> Result(Socket, Socket.Error) {
    case :zig.SocketRuntime.tls_server_handshake(socket.zap_socket_handle) {
      0 -> Result(Socket, Socket.Error).Ok(socket)
      reason -> {
        _closed = Socket.close(socket)
        Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(reason)})
      }
    }
  }

  @doc = """
    Accepts the next inbound connection on a TLS `listener` AND completes its
    TLS 1.3 SERVER handshake in the CALLING process: `Tls.transport_accept/3`
    followed by `Tls.handshake/1`, with `timeout_ms` bounding both the wait for
    a connection (`0` = no deadline) and, from the accept, the handshake.
    Returns `Result.Ok(socket)` — a TLS `Socket` over which `Socket.recv`/`send`/
    `chunks`/`fold` transparently decrypt/encrypt (the SAME record layer the
    client uses; there is no separate `Tls.recv`/`send`) — or either step's
    `Result.Error(%Socket.Error{...})` (`:etimedout`, `:tls_no_matching_cert`,
    `:tls_handshake_failed`, a transport reason). A failed handshake closes the
    accepted connection before returning.

    The caller waits out the client's handshake, so this suits a process that
    serves one connection at a time. A server loop accepting many clients uses
    the two steps apart, running each handshake in the connection's own
    process — `Socket.Server` does — so the accept loop never waits on a
    client's handshake (within the shared blocking pool's capacity — see the
    module doc). The accepted TLS `Socket` is single-owner and move-only:
    `Process.send_move` it to another process and the session travels with the
    handle.

    ## Examples

        case Tls.accept(listener, 5000) {
          Result.Ok(connection)                           -> serve(connection)
          Result.Error(%Socket.Error{reason: :etimedout}) -> :no_client
          Result.Error(_error)                            -> :accept_failed
        }
    """

  @available_on(:network)

  pub fn accept(listener :: Socket.Listener, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    case Tls.transport_accept(listener, timeout_ms, timeout_ms) {
      Result.Ok(pending) -> Tls.handshake(pending)
      Result.Error(error) -> Result(Socket, Socket.Error).Error(error)
    }
  }

  @doc = """
    How many TLS server configurations are alive in this program — one per open
    TLS listener and per `Tls.upgrade_server` in progress, kept alive past its
    listener's close by any connection it accepted that is still pending its
    handshake. Each holds a private key, so this is the private-key leak oracle:
    it returns to its earlier value once every listener is closed and every
    pending connection has completed its handshake or closed, the moment the
    last key is scrubbed.

    ## Examples

        before = Tls.server_config_live_count()
        # … serve, then close the listener and let pending handshakes finish …
        Tls.server_config_live_count() == before
    """

  @available_on(:network)

  pub fn server_config_live_count() -> i64 {
    :zig.SocketRuntime.tls_server_config_live_count()
  }

  @doc = """
    SERVER STARTTLS — upgrades an already-accepted plaintext `Socket` to a TLS
    SERVER session in place (the server side of the opportunistic-encryption
    pattern), presenting the certificate material in `config`. Runs a TLS 1.3
    server handshake over the SAME fd, waiting at most `timeout_ms` milliseconds
    (`0` = no deadline). This is the server counterpart to the client
    `Tls.upgrade/3` (which takes a `host`); it is named distinctly because it
    plays the SERVER role and takes a `Tls.ServerConfig`, not a verification host.

    CONSUMES its `socket` argument: on success the runtime bumps the handle's
    generation in place, so the passed-in plaintext handle is STALE everywhere
    and ONLY the returned TLS `Socket` is valid — using the old handle after a
    successful upgrade is a compile error (move) or a stale-handle panic. Returns
    `Result.Ok(tls_socket)` on success, or `Result.Error(%Socket.Error{...})` —
    `:tls_config_invalid` for a bad cert/key, `:tls_no_matching_cert` /
    `:tls_handshake_failed` for a handshake failure, or a transport reason — on
    failure, in which case the underlying socket is CLOSED (the argument was
    consumed by the move, so it is torn down rather than leaked).

    Only a PLAINTEXT `Socket` upgrades. One that is already TLS — an
    established session, or an accepted server connection still pending its
    handshake (complete that with `Tls.handshake/1`) — fails with `:einval` and
    is closed, before any configuration is parsed or any handshake byte sent.

    ## Examples

        # After the plaintext protocol negotiates STARTTLS server-side:
        case Tls.upgrade_server(socket, config, 5000) {
          Result.Ok(secure)   -> secure
          Result.Error(_error) -> :starttls_failed
        }
    """

  @available_on(:network)

  pub fn upgrade_server(socket :: Socket, config :: Tls.ServerConfig, timeout_ms :: i64) -> Result(Socket, Socket.Error) {
    alpn_wire = String.join(config.alpn, "\n")
    case :zig.SocketRuntime.tls_server_upgrade(socket.zap_socket_handle, config.cert_pem, config.key_pem, alpn_wire, timeout_ms) {
      0 -> {
        _closed = Socket.close(socket)
        Result(Socket, Socket.Error).Error(%Socket.Error{reason: Socket.Error.reason_from_code(:zig.SocketRuntime.last_error())})
      }
      successor_bits -> Result(Socket, Socket.Error).Ok(%Socket{zap_socket_handle: successor_bits})
    }
  }

}
