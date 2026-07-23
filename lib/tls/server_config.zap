@doc = """
  `Tls.ServerConfig` — a TLS server's certificate material (Phase S5): the PEM
  certificate chain, the PEM leaf private key, and the ALPN protocol preference
  list a `Tls.listen` listener (or a `Tls.upgrade_server` STARTTLS upgrade)
  presents to every connecting client.

  - `cert_pem` — the server certificate chain as PEM, LEAF FIRST (one or more
    `-----BEGIN CERTIFICATE-----` blocks). Only the leaf is used for
    authentication in this phase; the whole chain is sent in the Certificate
    message.
  - `key_pem` — the leaf's private key as PEM: SEC1 (`EC PRIVATE KEY`), PKCS#8
    (`PRIVATE KEY`), or PKCS#1 (`RSA PRIVATE KEY`). ECDSA (P-256/P-384),
    Ed25519, and RSA (RSASSA-PSS) leaf keys are supported. The key is parsed and
    validated against the leaf certificate ONCE at `Tls.listen` time — a
    mismatched or unparseable key fails with `:tls_config_invalid` at bind time,
    never mysteriously mid-handshake. The private key lives ONLY in the runtime's
    per-listener store; it is NEVER copied into a per-connection session (a
    session holds only the ephemeral/derived traffic secrets), and it is scrubbed
    from memory when the listener closes.
  - `alpn` — the server's ALPN protocol IDs (e.g. `["h2", "http/1.1"]`) in
    PREFERENCE order; the server selects the first entry the client also offers
    and echoes it. An empty list negotiates no ALPN. Read the negotiated protocol
    off the accepted `Socket` once per-connection ALPN read-back lands.

  ## Single-certificate scope (S5d)

  This phase serves the ONE configured certificate to every client regardless of
  the client's SNI (server_name) — SNI-based multi-certificate selection needs a
  fork cert-selection hook and is a planned follow-up. A single default cert
  covers the common single-domain server.

  ## Examples

      %Tls.ServerConfig{cert_pem: cert, key_pem: key, alpn: ["http/1.1"]}
  """

@available_on(:network)

pub struct Tls.ServerConfig {
  cert_pem :: String
  key_pem :: String
  alpn :: List(String)
}
