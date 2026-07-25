# A BEAM-style static HTTP/1.1 file server: one Zap process per inbound
# connection, serving files from a directory you name on the command line.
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
# The served directory and the port are process-GLOBAL (OS argv), so every
# handler process re-derives them itself — nothing needs to thread through
# the closure-less spawn.
#
# Run with:
#   zap run http_server -- ./examples/http_server/public          # port 8080
#   zap run http_server -- ./examples/http_server/public 9000     # any port
#
# Then, from another terminal:
#   curl http://127.0.0.1:8080/              # serves <dir>/index.html
#   curl http://127.0.0.1:8080/style.css     # serves <dir>/style.css
#   curl http://127.0.0.1:8080/missing       # 404
#   curl http://127.0.0.1:8080/crash         # kills THAT handler only
#   curl http://127.0.0.1:8080/              # ...and the server is still up

@doc = """
  A parsed HTTP request line: the method and the request target (path).
  Header fields beyond the request line are received (the handler reads
  the full head) but not interpreted — this is a file-serving example,
  not a general HTTP library.
  """

pub struct HttpRequest {
  method :: String
  path :: String
}

@doc = """
  A resolved static-file response: the HTTP status, the `Content-Type`
  for the file's extension, and the body bytes. `found?` is false for the
  404/403 cases, whose body is a short plain-text message.
  """

pub struct FileResponse {
  status :: String
  content_type :: String
  body :: String
}

@doc = """
  The per-connection-process static file server: a `use Socket.Server`
  host — the instance owns the listener and acceptor, one spawned handler
  process per connection, socket ownership transferred by move; the struct
  writes only `handle_connection/1` and the file-serving behind it.
  """

pub struct HttpServer {
  use Socket.Server

  @doc = """
    Starts the socket-server instance (directory = first CLI argument or
    `.`; port = second CLI argument or 8080) through the generated
    `start_link(options)` starter and parks watching it. The instance is
    linked to this root process, so a failed bind — or any instance crash
    — takes the program down LOUDLY with the failure's reason; while it
    serves, this process sleeps on the monitor.
    """

  pub fn main(_args :: [String]) -> u8 {
    directory = HttpServer.served_directory()
    port = HttpServer.requested_port()
    server = HttpServer.start_link(%Socket.ServerOptions{address: Socket.Address.loopback(port), accept_poll_ms: 100, max_connections: 256})
    bound_port = Socket.Server.port(server)
    IO.puts("Serving " <> directory <> " on http://127.0.0.1:" <> Integer.to_string(bound_port))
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
    through the protocol, this same logic would serve a TLS transport or
    an in-memory test stream unchanged. An unhandled failure here is an
    EXIT the instance reaps, never a server crash.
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

  # The router. GET only. `/crash` is a RESERVED demonstration route that
  # kills THIS handler process mid-request to show per-connection isolation:
  # the client sees a dropped connection, the instance reaps the EXIT, and
  # the server keeps serving. Every other GET path is served from disk.
  fn route(conn :: Socket.Stream, request :: HttpRequest) -> Nil {
    case request.method == "GET" {
      false ->
        case String.length(request.method) == 0 {
          true -> HttpServer.respond(conn, "400 Bad Request", "text/plain; charset=utf-8", "malformed request line\n")
          false -> HttpServer.respond(conn, "405 Method Not Allowed", "text/plain; charset=utf-8", "this example serves GET only\n")
        }
      true ->
        case request.path == "/crash" {
          true -> Process.exit_with(:demo_crash)
          false -> HttpServer.serve_file(conn, request.path)
        }
    }
  }

  # ---- static file serving -------------------------------------------------

  # Resolve the request path to a file under the served directory and send
  # it. `/` (and any path ending in `/`) serves `index.html` from that
  # directory. A path containing `..` is REJECTED with 403 before any
  # filesystem access — the directory-traversal guard that keeps a request
  # for `/../../etc/passwd` inside the served tree.
  fn serve_file(conn :: Socket.Stream, request_path :: String) -> Nil {
    response = HttpServer.resolve_file(HttpServer.served_directory(), request_path)
    HttpServer.respond(conn, response.status, response.content_type, response.body)
  }

  @doc = """
    Resolves a request path against `directory` to a `FileResponse`:
    403 if the path tries to escape (`..`), 200 with the file's bytes and
    MIME type when a regular file exists at the mapped location, otherwise
    404. `/` and trailing-slash paths map to `index.html`. Pure of I/O
    except the existence/read of the resolved file, so it is unit-testable
    against a fixture directory.
    """

  pub fn resolve_file(directory :: String, request_path :: String) -> FileResponse {
    case String.contains?(request_path, "..") {
      true -> %FileResponse{status: "403 Forbidden", content_type: "text/plain; charset=utf-8", body: "path traversal is not allowed\n"}
      false ->
        {
          relative = HttpServer.relative_target(request_path)
          full_path = Path.join(directory, relative)
          case File.exists?(full_path) and File.regular?(full_path) {
            true -> %FileResponse{status: "200 OK", content_type: HttpServer.content_type(full_path), body: File.read(full_path)}
            false -> %FileResponse{status: "404 Not Found", content_type: "text/plain; charset=utf-8", body: "not found: " <> request_path <> "\n"}
          }
        }
    }
  }

  # The request path as a directory-relative target: strip the leading
  # slash; an empty result (the root `/`) or a directory-style path (one
  # ending in `/`) resolves to `index.html` under it.
  fn relative_target(request_path :: String) -> String {
    stripped = case String.starts_with?(request_path, "/") {
      true -> String.slice(request_path, 1, String.length(request_path))
      false -> request_path
    }
    case String.length(stripped) == 0 or String.ends_with?(stripped, "/") {
      true -> stripped <> "index.html"
      false -> stripped
    }
  }

  @doc = """
    Maps a file path's extension to a `Content-Type`. Covers the common
    web types; anything else is served as `application/octet-stream` (Zap
    strings are byte buffers, so binary files round-trip through
    `File.read`/`Socket.Stream.send` with an exact byte `Content-Length`).
    """

  pub fn content_type(path :: String) -> String {
    case String.downcase(Path.extname(path)) {
      ".html" -> "text/html; charset=utf-8"
      ".htm" -> "text/html; charset=utf-8"
      ".css" -> "text/css; charset=utf-8"
      ".js" -> "text/javascript; charset=utf-8"
      ".json" -> "application/json; charset=utf-8"
      ".txt" -> "text/plain; charset=utf-8"
      ".svg" -> "image/svg+xml"
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".gif" -> "image/gif"
      ".ico" -> "image/x-icon"
      ".wasm" -> "application/wasm"
      _ -> "application/octet-stream"
    }
  }

  # One complete HTTP/1.1 response: status line, `Content-Type`, an exact
  # byte `Content-Length`, `Connection: close`, then the body — and close.
  # The all-or-error deadline send and the close both go through the
  # Socket.Stream protocol.
  fn respond(conn :: Socket.Stream, status :: String, content_type :: String, body :: String) -> Nil {
    status_line = "HTTP/1.1 " <> status <> "\r\n"
    headers = "Content-Type: " <> content_type <> "\r\nContent-Length: " <> Integer.to_string(String.length(body)) <> "\r\nConnection: close\r\n\r\n"
    _sent = Socket.Stream.send(conn, status_line <> headers <> body, 10000)
    _closed = Socket.Stream.close(conn)
    nil
  }

  # ---- CLI arguments (process-global; every handler re-derives them) -------

  # The served directory: first CLI argument, default `.` (the current
  # working directory).
  fn served_directory() -> String {
    case System.arg_count() >= 1 {
      true -> System.arg_at(0)
      false -> "."
    }
  }

  # The listen port: second CLI argument, default 8080 (multi-clause
  # dispatch on the `i64 | nil` parse result).
  fn requested_port() -> i64 {
    case System.arg_count() >= 2 {
      true -> HttpServer.port_or_default(String.to_integer(System.arg_at(1)))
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
