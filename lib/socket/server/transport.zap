@doc = """
  The transport a `Socket.Server` instance accepts connections over —
  carried by `Socket.ServerOptions` so ONE instance surface serves both
  plaintext and TLS listeners (the ThousandIsland transport-module idea,
  expressed as data because the bind/accept pair is chosen per instance,
  not per call).

  - `Tcp` — plaintext: the acceptors bind with `Socket.listen` and
    accept with `Socket.accept`.
  - `Tls` — TLS 1.3: the payload `Tls.ServerConfig` (certificate, key,
    ALPN) is parsed once at bind (`Tls.listen`). The acceptor only
    accepts each TCP connection (`Tls.transport_accept`); the
    connection's own process completes the server handshake
    (`Tls.handshake`, within `Socket.ServerOptions.handshake_timeout_ms`
    of the accept) before the handler runs — the handler sees a `Socket`
    whose `recv`/`send` transparently decrypt/encrypt, and no client's
    handshake ever holds the acceptor.

  A TLS transport currently supports a SINGLE acceptor only
  (`pool_size <= 1`): the TLS bind path carries no `reuse_port` option,
  so a multi-listener TLS pool cannot multi-bind — `Socket.Server`
  refuses the combination loudly with `:tls_pool_unsupported` rather
  than serving a silently smaller pool.
  """

@available_on(:network)

pub union Socket.Server.Transport {
  Tcp
  Tls :: Tls.ServerConfig
}
