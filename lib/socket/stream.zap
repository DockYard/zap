@doc = """
  `Socket.Stream` — the protocol over stream-connection VALUES: the
  minimal I/O contract a per-connection HANDLER needs, so a handler
  written against it is transport-generic.

  The three methods mirror the fullest forms of the `Socket` surface
  exactly — `recv/3` returning the EOF-safe `Socket.Recv` union,
  the all-or-error `send/3` returning `Result(i64, Socket.Error)`,
  and `close/1` — so the `Socket` impl is a thin delegation and a
  handler body ports between the concrete and protocol surfaces by
  renaming the call target alone. The contract is deliberately the
  INTERSECTION the handler path uses, in deadline-carrying form (a
  server handler must bound its I/O); the wider `Socket` surface
  (`recv_exact`, `recv_blob`, `send_some`, `shutdown`, `chunks`/`fold`,
  address accessors) stays concrete — reach for the two-argument
  `Socket.Server.start_link(handler, options)` primitive when a
  handler needs it.

  One impl covers BOTH in-tree transports: a TLS connection IS a
  `Socket` (`Tls.accept`/`connect` return the same `%Socket{}` handle,
  distinguished by kind — struct doc in `lib/tls.zap`), so
  `impl Socket.Stream for Socket` serves plaintext TCP, Unix-domain
  stream, and TLS connections alike. Datagram sockets are EXCLUDED by
  design: `Socket.Datagram` is message-oriented (recv_from/send_to,
  no byte stream, no EOF), not a stream.

  ## Writing a transport-generic handler

  `use Socket.Server` hosts write their per-connection callback
  against this protocol; the instance moves each accepted concrete
  `Socket` to the fresh handler process and the generated adoption
  entry boxes it at the callback call:

      pub struct MyApp.Server {
        use Socket.Server

        pub fn handle_connection(conn :: Socket.Stream) -> Nil {
          case Socket.Stream.recv(conn, 0, 5000) {
            Socket.Recv.Chunk(bytes) -> {
              _sent = Socket.Stream.send(conn, bytes, 0)
              MyApp.Server.handle_connection(conn)
            }
            Socket.Recv.Closed -> { _c = Socket.Stream.close(conn); nil }
            Socket.Recv.TimedOut(_p) -> { _c = Socket.Stream.close(conn); nil }
            Socket.Recv.Failed(_e) -> { _c = Socket.Stream.close(conn); nil }
          }
        }
      }

  Because the parameter is the protocol, the SAME callback is testable
  against an in-memory `Socket.Stream` implementor — no socket, no
  port, no acceptor — and a future framed layer (WebSocket over an
  HTTP upgrade, STARTTLS-style wrappers) is a new implementor, not a
  new server.
  """

@available_on(:network)

pub protocol Socket.Stream {
  @doc = """
    Receives from the stream — EXACTLY `byte_count` bytes, or the next
    available bytes when `byte_count` is `0` — waiting at most
    `timeout_ms` milliseconds (`0` = no deadline). Returns the EOF-safe
    `Socket.Recv` union: `Chunk(bytes)` (≥ 1 byte, binary-safe),
    `TimedOut(partial)` carrying any bytes already consumed (the
    no-desync guarantee — the stream stays usable), `Closed` on clean
    EOF, or `Failed(error)`. Mirrors `Socket.recv/3`.
    """

  fn recv(stream, byte_count :: i64, timeout_ms :: i64) -> Socket.Recv

  @doc = """
    Sends ALL of `bytes` or fails, waiting at most `timeout_ms`
    milliseconds (`0` = no deadline). Returns `Result.Ok(byte_count)`
    on full delivery or `Result.Error(%Socket.Error{..., bytes_sent:
    n})` reporting how much committed before the failure — no silent
    partial-send loss. Mirrors `Socket.send/3`.
    """

  fn send(stream, bytes :: String, timeout_ms :: i64) -> Result(i64, Socket.Error)

  @doc = """
    Closes the stream, releasing whatever the connection value holds
    (an fd and its domain slot for a socket-backed stream). Returns
    `true` on success. Mirrors `Socket.close/1`.
    """

  fn close(stream) -> Bool
}

@doc = """
  `Socket.Stream` over the concrete `Socket`: thin delegations to the
  socket surface's shared handle cores. This one impl serves every
  connection the runtime hands out as a `%Socket{}` handle — plaintext
  TCP, Unix-domain stream, and TLS (a TLS connection IS a `Socket`;
  the record layer decrypts/encrypts underneath the same calls).

  Each body routes through the handle-taking core (or the runtime
  primitive) rather than the same-named `Socket` function, because a
  same-name-and-arity call from an impl method resolves back to the
  impl method itself and would loop forever — the
  `Atom.to_string`/`impl Stringable for Atom` rule. The cores are the
  SAME single sources of truth the `Socket` functions delegate to
  (`recv_from_handle`, `send_to_handle`), so the two surfaces cannot
  drift.
  """

@available_on(:network)

pub impl Socket.Stream for Socket {
  @doc = """
    `Socket.recv/3`'s exact/next-available receive with an idle
    deadline, through the ONE shared decode core
    (`Socket.recv_from_handle` → `Socket.RecvDecoder.decode`). Called
    by core, not by name: `Socket.recv/3` would resolve back to this
    impl method and loop forever.
    """

  pub fn recv(socket :: Socket, byte_count :: i64, timeout_ms :: i64) -> Socket.Recv {
    Socket.recv_from_handle(socket.zap_socket_handle, byte_count, timeout_ms)
  }

  @doc = """
    `Socket.send/3`'s all-or-error send with a deadline, through the
    ONE shared send core (`Socket.send_to_handle`). Called by core,
    not by name: `Socket.send/3` would resolve back to this impl
    method and loop forever.
    """

  pub fn send(socket :: Socket, bytes :: String, timeout_ms :: i64) -> Result(i64, Socket.Error) {
    Socket.send_to_handle(socket.zap_socket_handle, bytes, timeout_ms)
  }

  @doc = """
    `Socket.close/1`'s teardown — recycle the handle's domain slot and
    close the fd. Calls the runtime primitive directly because
    `Socket.close/1` resolves back to this impl method — the
    `Atom.to_string` rule.
    """

  pub fn close(socket :: Socket) -> Bool {
    :zig.SocketRuntime.close(socket.zap_socket_handle)
  }
}
