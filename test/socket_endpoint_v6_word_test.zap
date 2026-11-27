pub struct SocketEndpointV6WordTest {
  use Zest.Case

  # P1-05-F leaf totality: the IPv6 endpoint word accessors
  # `:zig.SocketRuntime.endpoint_v6_word(handle, kind, word_index)` and
  # `:zig.SocketRuntime.recv_peer_v6_word(word_index)` take a Zap `i64` word
  # index, so their declared domain is every `i64`. A 16-byte IPv6 address has
  # exactly four 32-bit words (indices 0..3); every other index names no word,
  # and the accessor must refuse it with the same `-1` "no IPv6 word" sentinel
  # the `Socket.Address` decoders already treat as "not IPv6" — never trap,
  # never read past the address, never alias a valid word by truncation.
  #
  # Each case reads a LIVE ::1 endpoint, the only state in which the accessor
  # actually indexes the address bytes: the local endpoint of a bound ::1 UDP
  # socket for `endpoint_v6_word`, and the sender of a ::1 datagram for
  # `recv_peer_v6_word`. The out-of-domain indices are -1, 4 (one past the last
  # word), the i32 extremes, 2^32 + 3 (which a 32-bit narrowing truncates onto
  # word 3), and the i64 extremes. A setup failure returns -2 (bind) or -3
  # (recv), so it can never pass for a refusal.

  # ---- index values -------------------------------------------------------

  fn i32_minimum() -> i64 {
    -2147483648
  }

  fn i32_maximum() -> i64 {
    2147483647
  }

  fn truncates_to_word_three() -> i64 {
    4294967299
  }

  fn i64_minimum() -> i64 {
    -9223372036854775807 - 1
  }

  fn i64_maximum() -> i64 {
    9223372036854775807
  }

  # ---- endpoint_v6_word over a bound ::1 socket's local endpoint ----------

  fn local_word(word_index :: i64) -> i64 {
    case Socket.Datagram.bind(Socket.Address.ip6_loopback(0)) {
      Result.Error(_bind_error) -> -2
      Result.Ok(socket) ->
        {
          word = :zig.SocketRuntime.endpoint_v6_word(socket.zap_socket_handle, 0, word_index)
          _closed = Socket.Datagram.close(socket)
          word
        }
    }
  }

  # ---- recv_peer_v6_word over a ::1 datagram sender -----------------------

  fn recv_peer_word(word_index :: i64) -> i64 {
    case Socket.Datagram.bind(Socket.Address.ip6_loopback(0)) {
      Result.Error(_bind_error) -> -2
      Result.Ok(receiver) -> SocketEndpointV6WordTest.recv_peer_word_after_receiver(receiver, word_index)
    }
  }

  fn recv_peer_word_after_receiver(receiver :: Socket.Datagram, word_index :: i64) -> i64 {
    receiver_port = Socket.Datagram.local_port(receiver)
    case Socket.Datagram.bind(Socket.Address.ip6_loopback(0)) {
      Result.Error(_bind_error) ->
        {
          _closed = Socket.Datagram.close(receiver)
          -2
        }
      Result.Ok(sender) -> SocketEndpointV6WordTest.recv_peer_word_exchange(receiver, sender, receiver_port, word_index)
    }
  }

  fn recv_peer_word_exchange(receiver :: Socket.Datagram, sender :: Socket.Datagram, receiver_port :: i64, word_index :: i64) -> i64 {
    _sent = Socket.Datagram.send_to(sender, Socket.Address.ip6_loopback(receiver_port), "v6-word")
    word = case Socket.Datagram.recv_from(receiver, 65536, 5000) {
      Socket.DatagramRecv.Datagram(_datagram) -> :zig.SocketRuntime.recv_peer_v6_word(word_index)
      Socket.DatagramRecv.Truncated(_datagram) -> -3
      Socket.DatagramRecv.TimedOut -> -3
      Socket.DatagramRecv.Failed(_recv_error) -> -3
    }
    _sender_closed = Socket.Datagram.close(sender)
    _receiver_closed = Socket.Datagram.close(receiver)
    word
  }

  # ------------------------------------------------------------------------

  describe("endpoint_v6_word reads only the four IPv6 words") {
    test("indices 0..3 read the local ::1 endpoint as the words 0, 0, 0, 1") {
      assert(SocketEndpointV6WordTest.local_word(0) == 0)
      assert(SocketEndpointV6WordTest.local_word(1) == 0)
      assert(SocketEndpointV6WordTest.local_word(2) == 0)
      assert(SocketEndpointV6WordTest.local_word(3) == 1)
    }

    test("index -1 is refused with -1") {
      assert(SocketEndpointV6WordTest.local_word(-1) == -1)
    }

    test("index 4, one past the last word, is refused with -1") {
      assert(SocketEndpointV6WordTest.local_word(4) == -1)
    }

    test("the i32 minimum is refused with -1") {
      assert(SocketEndpointV6WordTest.local_word(SocketEndpointV6WordTest.i32_minimum()) == -1)
    }

    test("the i32 maximum is refused with -1") {
      assert(SocketEndpointV6WordTest.local_word(SocketEndpointV6WordTest.i32_maximum()) == -1)
    }

    test("2^32 + 3, which truncates to word 3 at 32 bits, is refused with -1") {
      assert(SocketEndpointV6WordTest.local_word(SocketEndpointV6WordTest.truncates_to_word_three()) == -1)
    }

    test("the i64 minimum is refused with -1") {
      assert(SocketEndpointV6WordTest.local_word(SocketEndpointV6WordTest.i64_minimum()) == -1)
    }

    test("the i64 maximum is refused with -1") {
      assert(SocketEndpointV6WordTest.local_word(SocketEndpointV6WordTest.i64_maximum()) == -1)
    }
  }

  describe("recv_peer_v6_word reads only the four IPv6 words") {
    test("indices 0..3 read the ::1 sender as the words 0, 0, 0, 1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(0) == 0)
      assert(SocketEndpointV6WordTest.recv_peer_word(1) == 0)
      assert(SocketEndpointV6WordTest.recv_peer_word(2) == 0)
      assert(SocketEndpointV6WordTest.recv_peer_word(3) == 1)
    }

    test("index -1 is refused with -1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(-1) == -1)
    }

    test("index 4, one past the last word, is refused with -1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(4) == -1)
    }

    test("the i32 minimum is refused with -1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(SocketEndpointV6WordTest.i32_minimum()) == -1)
    }

    test("the i32 maximum is refused with -1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(SocketEndpointV6WordTest.i32_maximum()) == -1)
    }

    test("2^32 + 3, which truncates to word 3 at 32 bits, is refused with -1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(SocketEndpointV6WordTest.truncates_to_word_three()) == -1)
    }

    test("the i64 minimum is refused with -1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(SocketEndpointV6WordTest.i64_minimum()) == -1)
    }

    test("the i64 maximum is refused with -1") {
      assert(SocketEndpointV6WordTest.recv_peer_word(SocketEndpointV6WordTest.i64_maximum()) == -1)
    }
  }
}
