pub struct SocketLeafDomainTest {
  use Zest.Case

  # P1-05-F leaf totality, the socket option / shutdown / stale-handle sweep.
  #
  # `Socket.get_option(socket, option_code :: i64)` and the option leaves
  # `:zig.SocketRuntime.set_option` / `get_option` take a Zap `i64` option code,
  # and `:zig.SocketRuntime.shutdown` takes a Zap `i64` direction, so their
  # declared domain is every `i64`. The documented codes are `0..7` (the stable
  # `Socket.Options` tags) and the documented directions are `0` read, `1`
  # write, `2` both. Every other value must be refused with the same defined
  # result in both gates, judged on its ORIGINAL `i64` value: never trap, and
  # never be truncated onto a real code (2^32 truncates to 0 at 32 bits, which
  # is `nodelay` / read; 2^32 + 1 truncates to 1, which is `keepalive` / write).
  # The refusals are the ones the leaves already document: `get_option` answers
  # `-1`, `set_option` and `shutdown` answer the `invalid_argument` reason
  # (`:einval`).
  #
  # The endpoint leaves behind `Socket.Address.of_handle` answer a handle this
  # program does not own (closed, or stale after its slot was reused) with
  # their "unavailable" result (`-1`, or an empty path), so `of_handle` reports
  # `:unavailable`. Both gates must agree on that; neither may panic.
  #
  # A setup failure answers a value (`-100`, `-101`, or a failure atom) that can
  # never pass for a refusal.

  # ---- out-of-domain values -------------------------------------------------

  fn two_to_the_32() -> i64 {
    4294967296
  }

  fn two_to_the_32_plus_one() -> i64 {
    4294967297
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

  # ---- get_option over a connected loopback client ---------------------------

  fn option_read(option_code :: i64) -> i64 {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_listen_error) -> -100
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          value = case Socket.connect(Socket.Address.loopback(port), 5000) {
            Result.Error(_connect_error) -> -101
            Result.Ok(client) ->
              {
                read = Socket.get_option(client, option_code)
                _client_closed = Socket.close(client)
                read
              }
          }
          _listener_closed = Socket.Listener.close(listener)
          value
        }
    }
  }

  # ---- set_option over a connected loopback client ---------------------------

  # `:refused` when the leaf answered `:einval` AND `nodelay` (code 0, which
  # 2^32 truncates onto) is still off; `:applied_to_nodelay` when the code was
  # truncated onto `nodelay`; otherwise the reason the leaf answered.
  fn option_write(option_code :: i64) -> Atom {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_listen_error) -> :listen_failed
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          outcome = case Socket.connect(Socket.Address.loopback(port), 5000) {
            Result.Error(_connect_error) -> :connect_failed
            Result.Ok(client) ->
              {
                status = :zig.SocketRuntime.set_option(client.zap_socket_handle, option_code, 1)
                nodelay = Socket.get_option(client, 0)
                _client_closed = Socket.close(client)
                SocketLeafDomainTest.classify_option_write(status, nodelay)
              }
          }
          _listener_closed = Socket.Listener.close(listener)
          outcome
        }
    }
  }

  fn classify_option_write(status :: i64, nodelay :: i64) -> Atom {
    case nodelay == 1 {
      true -> :applied_to_nodelay
      false ->
        case status > 0 {
          true -> SocketLeafDomainTest.refusal_of(Socket.Error.reason_from_code(status))
          false -> :accepted
        }
    }
  }

  fn refusal_of(reason :: Atom) -> Atom {
    case reason == :einval {
      true -> :refused
      false -> reason
    }
  }

  # ---- shutdown over a connected loopback client ------------------------------

  # `:refused` when the leaf answered `:einval`; `:shut_down` when it applied
  # some direction (a truncated or folded value).
  fn shutdown_outcome(how :: i64) -> Atom {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_listen_error) -> :listen_failed
      Result.Ok(listener) ->
        {
          port = Socket.Listener.local_port(listener)
          outcome = case Socket.connect(Socket.Address.loopback(port), 5000) {
            Result.Error(_connect_error) -> :connect_failed
            Result.Ok(client) ->
              {
                status = :zig.SocketRuntime.shutdown(client.zap_socket_handle, how)
                _client_closed = Socket.close(client)
                case status == 0 {
                  true -> :shut_down
                  false -> SocketLeafDomainTest.refusal_of(Socket.Error.reason_from_code(status))
                }
              }
          }
          _listener_closed = Socket.Listener.close(listener)
          outcome
        }
    }
  }

  # ---- the endpoint leaves over a closed socket's handle ----------------------

  # Binds a UDP socket, closes it, binds a second one (which may reuse the
  # first one's slot under a new generation), and reads the FIRST socket's
  # stale handle through `of_handle`. The live second socket must still read
  # its own endpoint, so a stale-handle refusal cannot be confused with a
  # broken accessor.
  fn stale_family(which :: i64) -> Atom {
    case Socket.Datagram.bind(Socket.Address.loopback(0)) {
      Result.Error(_bind_error) -> :bind_failed
      Result.Ok(first) ->
        {
          stale_bits = first.zap_socket_handle
          _first_closed = Socket.Datagram.close(first)
          case Socket.Datagram.bind(Socket.Address.loopback(0)) {
            Result.Error(_rebind_error) -> :rebind_failed
            Result.Ok(second) ->
              {
                stale = Socket.Address.of_handle(stale_bits, which).family
                live = Socket.Address.of_handle(second.zap_socket_handle, 0).family
                _second_closed = Socket.Datagram.close(second)
                case live == :ip4 {
                  true -> stale
                  false -> :live_socket_unreadable
                }
              }
          }
        }
    }
  }

  # Reads one endpoint leaf over the handle of a socket that has just been
  # closed: `:unavailable` when the leaf answered its "unavailable" result
  # (`-1`, or an empty path), `:read` when it read something.
  fn closed_handle_leaf(leaf :: Atom) -> Atom {
    case Socket.Datagram.bind(Socket.Address.loopback(0)) {
      Result.Error(_bind_error) -> :bind_failed
      Result.Ok(socket) ->
        {
          handle_bits = socket.zap_socket_handle
          _closed = Socket.Datagram.close(socket)
          SocketLeafDomainTest.read_leaf(leaf, handle_bits)
        }
    }
  }

  fn read_leaf(leaf :: Atom, handle_bits :: u64) -> Atom {
    unavailable = case leaf {
      :endpoint -> :zig.SocketRuntime.endpoint(handle_bits, 0) == -1
      :endpoint_v6_word -> :zig.SocketRuntime.endpoint_v6_word(handle_bits, 0, 0) == -1
      :endpoint_port -> :zig.SocketRuntime.endpoint_port(handle_bits, 0) == -1
      :endpoint_scope -> :zig.SocketRuntime.endpoint_scope(handle_bits, 0) == -1
      _ -> String.length(:zig.SocketRuntime.endpoint_unix_path(handle_bits, 0)) == 0
    }
    case unavailable {
      true -> :unavailable
      false -> :read
    }
  }

  # ---------------------------------------------------------------------------

  describe("get_option refuses every option code outside 0..7 with -1") {
    test("a documented code reads the option") {
      assert(SocketLeafDomainTest.option_read(0) == 0)
    }

    test("-1 and 8, just outside the documented codes, are refused") {
      assert(SocketLeafDomainTest.option_read(-1) == -1)
      assert(SocketLeafDomainTest.option_read(8) == -1)
    }

    test("2^32, which truncates to nodelay at 32 bits, is refused") {
      assert(SocketLeafDomainTest.option_read(SocketLeafDomainTest.two_to_the_32()) == -1)
    }

    test("2^31, one past the i32 maximum, is refused") {
      assert(SocketLeafDomainTest.option_read(SocketLeafDomainTest.two_to_the_31()) == -1)
    }

    test("one below the i32 minimum is refused") {
      assert(SocketLeafDomainTest.option_read(SocketLeafDomainTest.below_i32_minimum()) == -1)
    }

    test("the i64 extremes are refused") {
      assert(SocketLeafDomainTest.option_read(SocketLeafDomainTest.i64_minimum()) == -1)
      assert(SocketLeafDomainTest.option_read(SocketLeafDomainTest.i64_maximum()) == -1)
    }
  }

  describe("set_option refuses every option code outside 0..7 with :einval") {
    test("a documented code applies the option") {
      assert(SocketLeafDomainTest.option_write(0) == :applied_to_nodelay)
    }

    test("-1 and 8, just outside the documented codes, are refused") {
      assert(SocketLeafDomainTest.option_write(-1) == :refused)
      assert(SocketLeafDomainTest.option_write(8) == :refused)
    }

    test("2^32, which truncates to nodelay at 32 bits, is refused and leaves nodelay off") {
      assert(SocketLeafDomainTest.option_write(SocketLeafDomainTest.two_to_the_32()) == :refused)
    }

    test("2^31, one past the i32 maximum, is refused") {
      assert(SocketLeafDomainTest.option_write(SocketLeafDomainTest.two_to_the_31()) == :refused)
    }

    test("one below the i32 minimum is refused") {
      assert(SocketLeafDomainTest.option_write(SocketLeafDomainTest.below_i32_minimum()) == :refused)
    }

    test("the i64 extremes are refused") {
      assert(SocketLeafDomainTest.option_write(SocketLeafDomainTest.i64_minimum()) == :refused)
      assert(SocketLeafDomainTest.option_write(SocketLeafDomainTest.i64_maximum()) == :refused)
    }
  }

  describe("shutdown refuses every direction outside 0..2 with :einval") {
    test("the documented directions shut down") {
      assert(SocketLeafDomainTest.shutdown_outcome(0) == :shut_down)
      assert(SocketLeafDomainTest.shutdown_outcome(1) == :shut_down)
      assert(SocketLeafDomainTest.shutdown_outcome(2) == :shut_down)
    }

    test("-1 and 3, just outside the documented directions, are refused") {
      assert(SocketLeafDomainTest.shutdown_outcome(-1) == :refused)
      assert(SocketLeafDomainTest.shutdown_outcome(3) == :refused)
    }

    test("2^32 + 1, which truncates to write at 32 bits, is refused") {
      assert(SocketLeafDomainTest.shutdown_outcome(SocketLeafDomainTest.two_to_the_32_plus_one()) == :refused)
    }

    test("2^31, one past the i32 maximum, is refused") {
      assert(SocketLeafDomainTest.shutdown_outcome(SocketLeafDomainTest.two_to_the_31()) == :refused)
    }

    test("one below the i32 minimum is refused") {
      assert(SocketLeafDomainTest.shutdown_outcome(SocketLeafDomainTest.below_i32_minimum()) == :refused)
    }

    test("the i64 extremes are refused") {
      assert(SocketLeafDomainTest.shutdown_outcome(SocketLeafDomainTest.i64_minimum()) == :refused)
      assert(SocketLeafDomainTest.shutdown_outcome(SocketLeafDomainTest.i64_maximum()) == :refused)
    }
  }

  describe("the endpoint leaves report a closed or stale handle as unavailable") {
    test("of_handle reads a stale handle's local endpoint as :unavailable") {
      assert(SocketLeafDomainTest.stale_family(0) == :unavailable)
    }

    test("of_handle reads a stale handle's peer endpoint as :unavailable") {
      assert(SocketLeafDomainTest.stale_family(1) == :unavailable)
    }

    test("endpoint answers -1 for a closed handle") {
      assert(SocketLeafDomainTest.closed_handle_leaf(:endpoint) == :unavailable)
    }

    test("endpoint_v6_word answers -1 for a closed handle") {
      assert(SocketLeafDomainTest.closed_handle_leaf(:endpoint_v6_word) == :unavailable)
    }

    test("endpoint_port answers -1 for a closed handle") {
      assert(SocketLeafDomainTest.closed_handle_leaf(:endpoint_port) == :unavailable)
    }

    test("endpoint_scope answers -1 for a closed handle") {
      assert(SocketLeafDomainTest.closed_handle_leaf(:endpoint_scope) == :unavailable)
    }

    test("endpoint_unix_path answers an empty path for a closed handle") {
      assert(SocketLeafDomainTest.closed_handle_leaf(:endpoint_unix_path) == :unavailable)
    }
  }
}
