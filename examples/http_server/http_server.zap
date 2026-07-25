# A BEAM-style HTTP/1.1 server: one Zap process per inbound connection.
#
# The shape (`use Socket.Server` — the idiomatic consumer seat):
#
#   * the struct carries `use Socket.Server` and writes ONE callback —
#     `handle_connection(conn :: Socket.Stream)`, typed against the
#     Socket.Stream PROTOCOL so the handler is transport-generic (the same
#     body serves plaintext TCP, TLS, or an in-memory test stream); the
#     using-macro generates the adoption entry and the `start_link(options)`
#     starter, so neither an accept loop nor a `receive Socket` handoff
#     preamble appears anywhere in this file;
#   * ONE call — `HttpServer.start_link(options)` — starts the whole
#     server: the instance OWNS its listener, its acceptor process, and
#     the spawning of a fresh HANDLER process per accepted connection;
#   * each accepted connection is MOVED to its handler process, which the
#     generated entry adopts before calling `handle_connection`;
#   * a handler crash is trapped and reaped INSIDE the instance — one bad
#     connection can NEVER take down the server or its sibling connections.
#     `GET /crash` demonstrates this live: the handler dies mid-request, the
#     server keeps serving.
#
# Run with:
#   zap run http_server                 # listens on http://127.0.0.1:8080
#   zap run http_server -- 9000         # any port
#
# Then, from another terminal:
#   curl http://127.0.0.1:8080/          # hello page, shows the handler's pid
#   curl http://127.0.0.1:8080/crash     # kills THAT handler only
#   curl http://127.0.0.1:8080/          # ...and the server is still up

@doc = """
  A parsed HTTP request line: the method, the request target (path), and
  everything needed to route. Header fields beyond the request line are
  received (the handler reads the full head) but not interpreted — this is
  a routing example, not a general HTTP library.
  """

pub struct HttpRequest {
  method :: String
  path :: String
}

@doc = """
  The per-connection-process HTTP server: a `use Socket.Server` host —
  the instance owns the listener and acceptor, one spawned handler
  process per connection, socket ownership transferred by move; the
  struct writes only `handle_connection/1` and the routing behind it.
  """

pub struct HttpServer {
  use Socket.Server

  @doc = """
    Starts the socket-server instance (port from the first CLI argument,
    default 8080) through the generated `start_link(options)` starter and
    parks watching it. The instance is linked to this root process, so a
    failed bind — or any instance crash — takes the program down LOUDLY
    with the failure's reason; while it serves, this process sleeps on
    the monitor.
    """

  pub fn main(_args :: [String]) -> u8 {
    port = HttpServer.requested_port()
    # The instance owns everything: listener bind, the trapping acceptor,
    # per-connection handler spawning, capacity shedding (256 concurrent
    # connections), and graceful drain choreography.
    server = HttpServer.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(port), accept_poll_ms: 100, max_connections: 256})
    bound_port = Socket.Server.port(server)
    IO.puts("Listening on http://127.0.0.1:" <> Integer.to_string(bound_port))
    IO.puts("Every connection is served by its own Zap process — try GET /crash.")
    # A server never exits on its own, so the buffered banner must be flushed
    # to become visible now rather than at process teardown.
    _flushed = IO.flush()
    # Park until the instance dies (it should not): the root process holds
    # only this monitor, so the signal wait sleeps for the server's lifetime.
    _watch = Process.monitor(server)
    _down = Process.await_signal()
    0
  }

  @doc = """
    The per-connection callback — the `use Socket.Server` contract,
    written against the `Socket.Stream` PROTOCOL. The generated adoption
    entry runs it in a FRESH process per accepted connection, handing it
    the already-adopted `Socket` boxed as a `Socket.Stream`: read one
    request, route it, respond, close (`Connection: close` keeps the
    example free of keep-alive bookkeeping). Because every I/O call goes
    through the protocol, this same routing logic would serve a TLS
    transport or an in-memory test stream unchanged. An unhandled
    failure here is an EXIT the instance reaps, never a server crash.
    """

  pub fn handle_connection(conn :: Socket.Stream) -> Nil {
    head = HttpServer.read_request_head(conn, "")
    case String.length(head) == 0 {
      true ->
        {
          _closed = Socket.Stream.close(conn)
          nil
        }
      false -> HttpServer.route(conn, HttpServer.parse_request_line(head))
    }
  }

  # ---- request handling (inside the handler process) -----------------------

  # Accumulate received chunks until the blank line that ends the head
  # (`CRLF CRLF`) is seen. Single self-recursive function (constant stack via
  # the self-recursion TCO). Returns "" on a peer that closes, times out, or
  # errors before completing a head. Reads through the Socket.Stream
  # protocol, so the framing logic never names the transport.
  fn read_request_head(conn :: Socket.Stream, accumulated :: String) -> String {
    case String.contains?(accumulated, "\r\n\r\n") {
      true -> accumulated
      false ->
        case Socket.Stream.recv(conn, 0, 10000) {
          Socket.Recv.Chunk(bytes) -> HttpServer.read_request_head(conn, accumulated <> bytes)
          Socket.Recv.Closed -> ""
          Socket.Recv.TimedOut(_partial) -> ""
          Socket.Recv.Failed(_recv_error) -> ""
        }
    }
  }

  # `"GET /path HTTP/1.1" -> %HttpRequest{method: "GET", path: "/path"}`;
  # malformed request lines parse as an empty method, which routes to 400.
  fn parse_request_line(head :: String) -> HttpRequest {
    line_end = String.index_of(head, "\r\n")
    request_line = case line_end >= 0 {
      true -> String.slice(head, 0, line_end)
      false -> head
    }
    tokens = String.split(request_line, " ")
    case List.length(tokens) >= 2 {
      true -> %HttpRequest{method: List.at(tokens, 0), path: List.at(tokens, 1)}
      false -> %HttpRequest{method: "", path: ""}
    }
  }

  # The router. `/crash` deliberately kills THIS handler process mid-request
  # to demonstrate per-connection isolation: the client sees a dropped
  # connection, the instance reaps the EXIT, and the server keeps serving.
  fn route(conn :: Socket.Stream, request :: HttpRequest) -> Nil {
    case request.method == "GET" {
      false ->
        case String.length(request.method) == 0 {
          true -> HttpServer.respond(conn, "400 Bad Request", "malformed request line\n")
          false -> HttpServer.respond(conn, "405 Method Not Allowed", "this example serves GET only\n")
        }
      true ->
        case request.path {
          "/" -> HttpServer.respond(conn, "200 OK", HttpServer.hello_page())
          "/crash" -> Process.exit_with(:demo_crash)
          _ -> HttpServer.respond(conn, "404 Not Found", "no route for " <> request.path <> "\n")
        }
    }
  }

  # The hello page names the HANDLER process serving this exact connection —
  # hit `/` twice and the pid changes: two connections, two processes.
  fn hello_page() -> String {
    pid_text = Integer.to_string(Process.self().raw)
    page_open = "<!doctype html><html><head><title>Zap HTTP</title></head><body>"
    page_open <> HttpServer.page_body(pid_text) <> "</body></html>\n"
  }

  fn page_body(pid_text :: String) -> String {
    "<h1>Hello from Zap</h1><p>This connection is served by its own Zap process: <code>pid " <> pid_text <> "</code></p><p><a href=\"/crash\">/crash</a> kills this handler (and only this handler).</p>"
  }

  # One complete HTTP/1.1 response: status line, minimal headers with an
  # exact Content-Length, `Connection: close`, then the body — and close.
  # The all-or-error deadline send and the close both go through the
  # Socket.Stream protocol.
  fn respond(conn :: Socket.Stream, status :: String, body :: String) -> Nil {
    status_line = "HTTP/1.1 " <> status <> "\r\n"
    headers = "Content-Type: text/html; charset=utf-8\r\nContent-Length: " <> Integer.to_string(String.length(body)) <> "\r\nConnection: close\r\n\r\n"
    _sent = Socket.Stream.send(conn, status_line <> headers <> body, 10000)
    _closed = Socket.Stream.close(conn)
    nil
  }

  # The listen port: first CLI argument, default 8080 (multi-clause dispatch
  # on the `i64 | nil` parse result).
  fn requested_port() -> i64 {
    case System.arg_count() >= 1 {
      true -> HttpServer.port_or_default(String.to_integer(System.arg_at(0)))
      false -> 8080
    }
  }

  fn port_or_default(nil) -> i64 {
    8080
  }

  fn port_or_default(parsed_port :: i64) -> i64 {
    parsed_port
  }
}
