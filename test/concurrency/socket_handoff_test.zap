pub struct Concurrency.SocketHandoffTest {
  use Zest.Case

  # Phase S3 Job 1 acceptance proof (gate-ON): CROSS-PROCESS SOCKET HANDLE
  # TRANSFER at the Zap surface — the load-bearing prerequisite for the server
  # phase. What this pins, end to end:
  #
  #   * a green process sets up a connected loopback pair and `send_move`s the
  #     ACCEPTED server socket to a child process. The move CONSUMES the handle
  #     (a use after it is a compile error — the exactly-one-owner tooth, pinned
  #     as a compile-fail fixture in `src/zir_integration_tests.zig`);
  #   * the child ADOPTS the socket through the newly-legal `receive Socket`
  #     scrutinee (Phase S3 admits the move-only handle as a top-level receive
  #     type), then USES it — reads a chunk and echoes it straight back on the
  #     SAME fd — proving ownership re-parented across the process boundary;
  #   * the child closes the adopted socket and exits; the parent drives the
  #     echo through its own end of the connection and confirms the bytes made
  #     the full round trip THROUGH the handed-off socket;
  #   * `Socket.live_count` returns to its baseline — the fd was closed EXACTLY
  #     ONCE across the two processes (no leak, no double-close), the socket
  #     tier's leak-exactness oracle.
  #
  # The kernel-level crash matrix for the same handoff (dead-letter undo,
  # receiver-teardown drain, sender-death survival) lives in
  # `src/runtime/concurrency/abi.zig`; the domain handoff state machine's unit
  # proofs live in `src/runtime/concurrency/socket_table.zig`.

  describe("Socket cross-process handoff (send_move, Phase S3)") {
    test("send_move hands a connected socket to a child; the child echoes on it and closes; leak-exact") {
      base = Socket.live_count()
      assert(Concurrency.SocketHandoffTest.handoff_echo(&Concurrency.SocketHandoffTest.echo_child_entry/0) == :ok)
      assert(Socket.live_count() == base)
    }
  }

  # The self-handoff `Socket.Server`'s TLS connection entry relies on: a
  # process that holds a socket `send_move`s it to ITSELF and then hands
  # control to code whose first act is an ordinary `receive Socket` — the
  # contract a two-argument `Socket.Server.start_link` handler is written
  # against. The move runs the same begin/complete handoff as a move to
  # another process; the socket's close obligation sits with the envelope in
  # the process's OWN mailbox until the receive adopts it.
  describe("Socket self-handoff (send_move to the calling process)") {
    test("a socket moved to the calling process is adopted by an ordinary receive and still echoes; leak-exact") {
      base = Socket.live_count()
      assert(Concurrency.SocketHandoffTest.handoff_echo(&Concurrency.SocketHandoffTest.self_moving_child_entry/0) == :ok)
      assert(Socket.live_count() == base)
    }

    test("a socket moved to the calling process but never received is closed by that process's teardown; leak-exact") {
      base = Socket.live_count()
      assert(Concurrency.SocketHandoffTest.self_move_then_exit() == :peer_saw_close)
      assert(Socket.live_count() == base)
    }
  }

  fn handoff_echo(child_entry :: fn() -> Nil) -> Atom {
    case Socket.listen(Socket.Address.loopback(0), 8) {
      Result.Error(_e) -> :listen_failed
      Result.Ok(listener) -> Concurrency.SocketHandoffTest.after_listen(listener, child_entry)
    }
  }

  fn after_listen(listener :: Socket.Listener, child_entry :: fn() -> Nil) -> Atom {
    port = Socket.Listener.local_port(listener)
    case Socket.connect(Socket.Address.loopback(port), 5000) {
      Result.Error(_e) ->
        {
          _l = Socket.Listener.close(listener)
          :connect_failed
        }
      Result.Ok(client) -> Concurrency.SocketHandoffTest.after_connect(listener, client, child_entry)
    }
  }

  fn after_connect(listener :: Socket.Listener, client :: Socket, child_entry :: fn() -> Nil) -> Atom {
    case Socket.accept(listener) {
      Result.Error(_e) ->
        {
          _c = Socket.close(client)
          _l = Socket.Listener.close(listener)
          :accept_failed
        }
      Result.Ok(server) -> Concurrency.SocketHandoffTest.hand_off(listener, client, server, child_entry)
    }
  }

  fn hand_off(listener :: Socket.Listener, client :: Socket, server :: Socket, child_entry :: fn() -> Nil) -> Atom {
    child = Process.spawn(child_entry)
    _monitor_ref = Process.monitor(child)
    # Hand the ACCEPTED server socket to the child. `server` is CONSUMED here —
    # a use after this move is a compile error (the S3 exactly-one-owner tooth).
    _moved = Process.send_move((Pid.of(child.raw) :: Pid(Socket)), server)

    # Drive the echo through OUR end (`client`): the child now owns `server`,
    # reads these bytes off it, and writes them straight back.
    _sent = Socket.send(client, "handoff-echo")
    echoed = case Socket.recv(client, 12, 5000) {
      Socket.Recv.Chunk(bytes) -> bytes
      Socket.Recv.TimedOut(_partial) -> "!timeout"
      Socket.Recv.Closed -> "!eof"
      Socket.Recv.Failed(_e) -> "!failed"
    }

    # Wait for the child to be FULLY dead (its socket-sweep has run) before the
    # caller checks the leak baseline.
    _down = Process.await_signal()

    _cc = Socket.close(client)
    _lc = Socket.Listener.close(listener)
    case echoed == "handoff-echo" {
      true -> :ok
      false -> :mismatch
    }
  }

  # The child: ADOPT the handed-off socket through the newly-legal `receive
  # Socket` scrutinee, echo one chunk back on it, then close it.
  pub fn echo_child_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    Concurrency.SocketHandoffTest.echo_once_and_close(conn)
  }

  # The self-moving child: adopt the handed-off socket, `send_move` it to
  # ITSELF, then run the echo through a function whose first act is an
  # ordinary `receive Socket` — the shape of `Socket.Server`'s TLS
  # connection entry handing an established socket to a two-argument
  # handler.
  pub fn self_moving_child_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    _moved = Process.send_move((Pid.of(Process.self().raw) :: Pid(Socket)), conn)
    Concurrency.SocketHandoffTest.adopting_echo()
  }

  # Adopt the socket from this process's own mailbox, then echo on it.
  fn adopting_echo() -> Nil {
    adopted = receive Socket {
      s -> s
    }
    Concurrency.SocketHandoffTest.echo_once_and_close(adopted)
  }

  # The self-moving dropper: adopt the handed-off socket, move it to ITSELF,
  # and return without receiving it. The moved envelope in its own mailbox
  # owns the socket, so its teardown's mailbox drain must close it.
  pub fn self_moving_dropper_entry() -> Nil {
    conn = receive Socket {
      s -> s
    }
    _moved = Process.send_move((Pid.of(Process.self().raw) :: Pid(Socket)), conn)
    nil
  }

  # Hand the accepted end of a loopback pair to the dropper, wait until it
  # is fully down, then read our end: the dropper's teardown closed the
  # moved socket, so the read sees the peer close (EOF or a reset) rather
  # than idling into the timeout.
  fn self_move_then_exit() -> Atom {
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
            case Socket.accept(listener) {
              Result.Error(_e) ->
                {
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  :accept_failed
                }
              Result.Ok(server) ->
                {
                  dropper = Process.spawn(&Concurrency.SocketHandoffTest.self_moving_dropper_entry/0)
                  _monitor_ref = Process.monitor(dropper)
                  _moved = Process.send_move((Pid.of(dropper.raw) :: Pid(Socket)), server)
                  _down = Process.await_signal()
                  observed = case Socket.recv(client, 0, 5000) {
                    Socket.Recv.Closed -> :peer_saw_close
                    Socket.Recv.Failed(_e) -> :peer_saw_close
                    Socket.Recv.Chunk(_bytes) -> :unexpected_bytes
                    Socket.Recv.TimedOut(_partial) -> :socket_leaked_open
                  }
                  _c = Socket.close(client)
                  _l = Socket.Listener.close(listener)
                  observed
                }
            }
        }
    }
  }

  # Read one 12-byte chunk off `conn`, echo it back, and close `conn`.
  fn echo_once_and_close(conn :: Socket) -> Nil {
    _echoed = case Socket.recv(conn, 12, 5000) {
      Socket.Recv.Chunk(bytes) ->
        {
          _s = Socket.send(conn, bytes)
          :echoed
        }
      Socket.Recv.TimedOut(_partial) -> :no_echo
      Socket.Recv.Closed -> :no_echo
      Socket.Recv.Failed(_e) -> :no_echo
    }
    _closed = Socket.close(conn)
    nil
  }
}
