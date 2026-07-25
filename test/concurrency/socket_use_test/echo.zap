@doc = """
  `use Socket.Server` fixture: an echo host in the target consumer
  shape — the struct writes ONLY its per-connection callback
  (`handle_connection/1`); the using-macro generates the adoption
  entry and the `start_link`/`start` starters. No `receive Socket`
  handoff preamble appears anywhere in this file: the generated
  `zap_socket_entry/0` owns it.
  """

pub struct Concurrency.SocketUseTest.Echo {
  use Socket.Server

  @doc = """
    Serves one connection: echo every received chunk back until the
    peer closes (EOF), goes idle, or errors — then close the
    connection. A single self-recursive function, so the compiler
    loopifies it to constant stack.
    """

  pub fn handle_connection(conn :: Socket) -> Nil {
    case Socket.recv(conn, 0, 5000) {
      Socket.Recv.Chunk(bytes) ->
        {
          _sent = Socket.send(conn, bytes)
          Concurrency.SocketUseTest.Echo.handle_connection(conn)
        }
      Socket.Recv.Closed ->
        {
          _closed = Socket.close(conn)
          nil
        }
      Socket.Recv.TimedOut(_partial) ->
        {
          _closed = Socket.close(conn)
          nil
        }
      Socket.Recv.Failed(_recv_error) ->
        {
          _closed = Socket.close(conn)
          nil
        }
    }
  }
}
