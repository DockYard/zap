pub struct SocketEndpointKindTest {
  use Zest.Case

  # P1-05-F leaf totality: `Socket.Address.of_handle(handle_bits, which :: i64)`
  # passes its `which` straight to the endpoint leaves
  # `:zig.SocketRuntime.endpoint` / `endpoint_v6_word` / `endpoint_port` /
  # `endpoint_scope` / `endpoint_unix_path`, so their declared `kind` domain is
  # every `i64`. The leaf contract is "`0` reads the LOCAL endpoint, every other
  # value reads the PEER", and it must hold for the WHOLE `i64` domain in both
  # gates: a `kind` outside the i32 range must never trap, and must never be
  # truncated onto `0` (2^32 truncates to 0 at 32 bits and would read the
  # local endpoint while the other gate reads the peer).
  #
  # Each case opens a socket whose local and peer endpoints DIFFER, so a read of
  # the wrong side is observable: a connected UDP socket over 127.0.0.1 (the
  # packed v4 path, `endpoint`), a connected UDP socket over ::1 (the v6 path,
  # `endpoint_v6_word` + `endpoint_scope` + `endpoint_port`), and a Unix-domain
  # stream client (the path readback, `endpoint_unix_path`: the client's own
  # side is unnamed, its peer is the listener's path). The helper answers
  # `:peer`, `:local`, `:other`, or a setup failure atom that can never pass
  # for `:peer`.

  # ---- kind values ----------------------------------------------------------

  fn two_to_the_32() -> i64 {
    4294967296
  }

  fn two_to_the_31() -> i64 {
    2147483648
  }

  fn below_i32_minimum() -> i64 {
    -2147483649
  }

  fn i64_minimum() -> i64 {
    -9223372036854775807 - 1
  }

  fn i64_maximum() -> i64 {
    9223372036854775807
  }

  # ---- classification -------------------------------------------------------

  fn side_of(handle_bits :: u64, which :: i64) -> Atom {
    local = Socket.Address.format(Socket.Address.of_handle(handle_bits, 0))
    peer = Socket.Address.format(Socket.Address.of_handle(handle_bits, 1))
    read = Socket.Address.format(Socket.Address.of_handle(handle_bits, which))
    case local == peer {
      true -> :indistinct_sides
      false ->
        case read == peer {
          true -> :peer
          false ->
            case read == local {
              true -> :local
              false -> :other
            }
        }
    }
  }

  # ---- a connected UDP socket over 127.0.0.1 or ::1 -------------------------

  fn ip4_side(which :: i64) -> Atom {
    case Socket.Datagram.bind(Socket.Address.loopback(0)) {
      Result.Error(_bind_error) -> :bind_failed
      Result.Ok(receiver) ->
        SocketEndpointKindTest.connected_side(receiver, Socket.Address.ip4(127, 0, 0, 1, Socket.Datagram.local_port(receiver)), which)
    }
  }

  fn ip6_side(which :: i64) -> Atom {
    case Socket.Datagram.bind(Socket.Address.ip6_loopback(0)) {
      Result.Error(_bind_error) -> :bind_failed
      Result.Ok(receiver) ->
        SocketEndpointKindTest.connected_side(receiver, Socket.Address.ip6_loopback(Socket.Datagram.local_port(receiver)), which)
    }
  }

  fn connected_side(receiver :: Socket.Datagram, receiver_address :: Socket.Address, which :: i64) -> Atom {
    side = case Socket.Datagram.connect(receiver_address) {
      Result.Error(_connect_error) -> :connect_failed
      Result.Ok(connected) ->
        {
          connected_side = SocketEndpointKindTest.side_of(connected.zap_socket_handle, which)
          _connected_closed = Socket.Datagram.close(connected)
          connected_side
        }
    }
    _receiver_closed = Socket.Datagram.close(receiver)
    side
  }

  # ---- a Unix-domain stream client ------------------------------------------

  fn unique_unix_path() -> String {
    case Socket.Datagram.bind(Socket.Address.loopback(0)) {
      Result.Ok(probe) ->
        {
          port = Socket.Datagram.local_port(probe)
          _probe_closed = Socket.Datagram.close(probe)
          "/tmp/zap-endpoint-kind-" <> Integer.to_string(port) <> ".sock"
        }
      Result.Error(_bind_error) -> "/tmp/zap-endpoint-kind-x.sock"
    }
  }

  fn unix_side(which :: i64) -> Atom {
    path = SocketEndpointKindTest.unique_unix_path()
    _stale_removed = File.rm(path)
    side = case Socket.listen(Socket.Address.unix(path), 8) {
      Result.Error(_listen_error) -> :listen_failed
      Result.Ok(listener) ->
        {
          listener_side = case Socket.connect(Socket.Address.unix(path), 5000) {
            Result.Error(_connect_error) -> :connect_failed
            Result.Ok(client) ->
              {
                client_side = SocketEndpointKindTest.side_of(client.zap_socket_handle, which)
                _client_closed = Socket.close(client)
                client_side
              }
          }
          _listener_closed = Socket.Listener.close(listener)
          listener_side
        }
    }
    _removed = File.rm(path)
    side
  }

  # ---------------------------------------------------------------------------

  describe("the packed v4 endpoint reads the peer for every non-zero kind") {
    test("kinds 0 and 1 read the local and peer endpoints") {
      assert(SocketEndpointKindTest.ip4_side(0) == :local)
      assert(SocketEndpointKindTest.ip4_side(1) == :peer)
    }

    test("2^32, which truncates to 0 at 32 bits, reads the peer") {
      assert(SocketEndpointKindTest.ip4_side(SocketEndpointKindTest.two_to_the_32()) == :peer)
    }

    test("2^31, one past the i32 maximum, reads the peer") {
      assert(SocketEndpointKindTest.ip4_side(SocketEndpointKindTest.two_to_the_31()) == :peer)
    }

    test("one below the i32 minimum reads the peer") {
      assert(SocketEndpointKindTest.ip4_side(SocketEndpointKindTest.below_i32_minimum()) == :peer)
    }

    test("the i64 extremes read the peer") {
      assert(SocketEndpointKindTest.ip4_side(SocketEndpointKindTest.i64_minimum()) == :peer)
      assert(SocketEndpointKindTest.ip4_side(SocketEndpointKindTest.i64_maximum()) == :peer)
    }
  }

  describe("the v6 endpoint words, scope and port read the peer for every non-zero kind") {
    test("kinds 0 and 1 read the local and peer endpoints") {
      assert(SocketEndpointKindTest.ip6_side(0) == :local)
      assert(SocketEndpointKindTest.ip6_side(1) == :peer)
    }

    test("2^32, which truncates to 0 at 32 bits, reads the peer") {
      assert(SocketEndpointKindTest.ip6_side(SocketEndpointKindTest.two_to_the_32()) == :peer)
    }

    test("2^31, one past the i32 maximum, reads the peer") {
      assert(SocketEndpointKindTest.ip6_side(SocketEndpointKindTest.two_to_the_31()) == :peer)
    }

    test("one below the i32 minimum reads the peer") {
      assert(SocketEndpointKindTest.ip6_side(SocketEndpointKindTest.below_i32_minimum()) == :peer)
    }

    test("the i64 extremes read the peer") {
      assert(SocketEndpointKindTest.ip6_side(SocketEndpointKindTest.i64_minimum()) == :peer)
      assert(SocketEndpointKindTest.ip6_side(SocketEndpointKindTest.i64_maximum()) == :peer)
    }
  }

  describe("the Unix endpoint path reads the peer for every non-zero kind") {
    test("kinds 0 and 1 read the local and peer endpoints") {
      assert(SocketEndpointKindTest.unix_side(0) == :local)
      assert(SocketEndpointKindTest.unix_side(1) == :peer)
    }

    test("2^32, which truncates to 0 at 32 bits, reads the peer") {
      assert(SocketEndpointKindTest.unix_side(SocketEndpointKindTest.two_to_the_32()) == :peer)
    }

    test("2^31, one past the i32 maximum, reads the peer") {
      assert(SocketEndpointKindTest.unix_side(SocketEndpointKindTest.two_to_the_31()) == :peer)
    }

    test("one below the i32 minimum reads the peer") {
      assert(SocketEndpointKindTest.unix_side(SocketEndpointKindTest.below_i32_minimum()) == :peer)
    }

    test("the i64 extremes read the peer") {
      assert(SocketEndpointKindTest.unix_side(SocketEndpointKindTest.i64_minimum()) == :peer)
      assert(SocketEndpointKindTest.unix_side(SocketEndpointKindTest.i64_maximum()) == :peer)
    }
  }
}
