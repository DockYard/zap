@doc = """
  The transport-generic echo handler: a `use Socket.Server` host whose
  `handle_connection/1` is written against the `Socket.Stream`
  PROTOCOL — every I/O call dispatches through the protocol, so the
  same callback serves a real accepted TCP `Socket` through the
  generated instance starters AND an in-memory
  `Concurrency.SocketStreamProtocolTest.Scripted` stream called
  directly from a test.
  """

pub struct Concurrency.SocketStreamProtocolTest.Echo {
  use Socket.Server

  @doc = """
    Serves one connection: echo every received chunk back until the
    stream ends (EOF), goes idle, or errors — then close it. A single
    self-recursive function, so the compiler loopifies it to constant
    stack.
    """

  pub fn handle_connection(conn :: Socket.Stream) -> Nil {
    case Socket.Stream.recv(conn, 0, 5000) {
      Socket.Recv.Chunk(bytes) ->
        {
          _sent = Socket.Stream.send(conn, bytes, 0)
          Concurrency.SocketStreamProtocolTest.Echo.handle_connection(conn)
        }
      Socket.Recv.Closed ->
        {
          _closed = Socket.Stream.close(conn)
          nil
        }
      Socket.Recv.TimedOut(_partial) ->
        {
          _closed = Socket.Stream.close(conn)
          nil
        }
      Socket.Recv.Failed(_recv_error) ->
        {
          _closed = Socket.Stream.close(conn)
          nil
        }
    }
  }
}
