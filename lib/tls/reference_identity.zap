

@doc = """
  `Tls.ReferenceIdentity` — the TYPED certificate verification target for the
  TLS client (P0-16). The pre-P0-16 surface took ONE bare `host :: String`
  used as BOTH the SNI server name and the certificate verification target,
  so an IP literal went on the wire as SNI (RFC 6066 forbids it) and was
  matched textually against dNSName SANs. The typed identity makes the two
  namespaces DISJOINT by construction:

  * `dns(name)` — verified against the peer certificate's dNSName SANs per
    RFC 6125 (exact, case-insensitive, single-label leftmost wildcard), with
    the legacy common-name fallback ONLY when the SAN extension is absent.
    The name is emitted as the SNI `server_name`, byte-identical to the
    verified name.
  * `ip4(a, b, c, d)` / `ip6(octets)` — verified ONLY against an exact,
    same-length binary iPAddress SAN (4 bytes / 16 bytes): never the CN,
    never a dNSName string, never a wildcard, never the other address
    family. An IP identity emits NO `server_name` extension (RFC 6066 —
    literal addresses are not permitted in HostName).

  A plain `String` host passed to `Tls.connect/3`, `Tls.connect_host/3`, or
  `Tls.upgrade/3` is lifted to `dns(host)` through the multi-clause dispatch
  on those functions — the checked-hostname contract from the resolver layer
  applies to it unchanged.

  The remaining verification POLICY the runtime enforces for every verified
  connect (documented here because this type is the identity half of it):
  RFC 5280 path building from the peer leaf to a trust anchor (never
  adjacent signature edges), Basic Constraints CA:TRUE on every issuer,
  keyCertSign Key Usage, pathLenConstraint at every hop, the serverAuth
  Extended Key Usage required of the leaf, Name Constraints honored,
  unrecognized CRITICAL extensions failing closed, and a signature-algorithm
  allowlist of sha256WithRSAEncryption / sha384WithRSAEncryption /
  sha512WithRSAEncryption / ecdsa_with_SHA256 / ecdsa_with_SHA384 /
  ecdsa_with_SHA512 / curveEd25519 — md5-class, sha1-class, and unrecognized
  algorithms fail. Every certificate-verification failure surfaces as
  `%Socket.Error{reason: :tls_cert_invalid}`.

  ## Examples

      Tls.ReferenceIdentity.dns("example.com")
      Tls.ReferenceIdentity.ip4(93, 184, 216, 34)
      Tls.ReferenceIdentity.ip6([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
  """

@available_on(:network)

pub struct Tls.ReferenceIdentity {
  kind :: Atom
  dns_name :: String
  octets :: [i64]

  @doc = """
    The DNS reference identity: verified against dNSName SANs per RFC 6125
    (CN fallback only when SAN is absent) and emitted as the SNI
    `server_name` byte-identically.

    ## Examples

        Tls.ReferenceIdentity.dns("example.com")
    """

  @available_on(:network)

  pub fn dns(name :: String) -> Tls.ReferenceIdentity {
    %Tls.ReferenceIdentity{kind: :dns, dns_name: name, octets: [] :: [i64]}
  }

  @doc = """
    The IPv4 reference identity: verified ONLY against the exact 4-byte
    binary iPAddress SAN `a.b.c.d` (no CN, no dNSName, no wildcard) and
    emits NO SNI. Each octet must be in `0..255` — an out-of-range octet
    raises `ArgumentError` at construction, never a truncated identity.

    ## Examples

        Tls.ReferenceIdentity.ip4(127, 0, 0, 1)
    """

  @available_on(:network)

  pub fn ip4(a :: i64, b :: i64, c :: i64, d :: i64) -> Tls.ReferenceIdentity {
    _checked = Tls.ReferenceIdentity.check_octet(a)
    _checked2 = Tls.ReferenceIdentity.check_octet(b)
    _checked3 = Tls.ReferenceIdentity.check_octet(c)
    _checked4 = Tls.ReferenceIdentity.check_octet(d)
    %Tls.ReferenceIdentity{kind: :ip4, dns_name: "", octets: [a, b, c, d]}
  }

  @doc = """
    The IPv6 reference identity: verified ONLY against the exact 16-byte
    binary iPAddress SAN (no CN, no dNSName, no wildcard, no cross-family
    match) and emits NO SNI. `octets` must carry EXACTLY 16 entries, each in
    `0..255` — anything else raises `ArgumentError` at construction.

    ## Examples

        Tls.ReferenceIdentity.ip6([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
    """

  @available_on(:network)

  pub fn ip6(octets :: [i64]) -> Tls.ReferenceIdentity {
    case List.length(octets) == 16 {
      true ->
        {
          _checked = Tls.ReferenceIdentity.check_octets(octets, 0)
          %Tls.ReferenceIdentity{kind: :ip6, dns_name: "", octets: octets}
        }
      false -> raise %ArgumentError{message: "Tls.ReferenceIdentity.ip6 expects exactly 16 octets"}
    }
  }

  @doc = """
    The ABI kind tag for this identity (`0` = dns, `1` = ip4, `2` = ip6) —
    the runtime decodes it with the same table (`tlsIdentityFromWire`).

    ## Examples

        Tls.ReferenceIdentity.kind_code(Tls.ReferenceIdentity.dns("example.com"))  # => 0
    """

  @available_on(:network)

  pub fn kind_code(identity :: Tls.ReferenceIdentity) -> i64 {
    case identity.kind {
      :dns -> 0
      :ip4 -> 1
      :ip6 -> 2
    }
  }

  @doc = """
    The ABI payload for this identity: the DNS name itself for a `dns`
    identity, or the packed address bytes (4 / 16) for an IP identity —
    binary-safe (arbitrary octets, including NUL, survive the String
    channel intact).

    ## Examples

        Tls.ReferenceIdentity.wire_payload(Tls.ReferenceIdentity.ip4(127, 0, 0, 1))
    """

  @available_on(:network)

  pub fn wire_payload(identity :: Tls.ReferenceIdentity) -> String {
    case identity.kind {
      :dns -> identity.dns_name
      :ip4 -> Tls.ReferenceIdentity.pack_octets(identity.octets, 0, "")
      :ip6 -> Tls.ReferenceIdentity.pack_octets(identity.octets, 0, "")
    }
  }

  @doc = """
    Validates one octet is in `0..255`, returning it; raises `ArgumentError`
    otherwise so a malformed identity can never silently truncate.
    """

  @available_on(:network)

  pub fn check_octet(octet :: i64) -> i64 {
    case octet >= 0 and octet <= 255 {
      true -> octet
      false -> raise %ArgumentError{message: "Tls.ReferenceIdentity octet out of range 0..255"}
    }
  }

  @doc = """
    Validates every octet of a list from `index` onward (the `ip6/1`
    constructor's loop), returning `:ok` when the whole tail is in range.
    """

  @available_on(:network)

  pub fn check_octets(octets :: [i64], index :: i64) -> Atom {
    case index >= List.length(octets) {
      true -> :ok
      false ->
        {
          _checked = Tls.ReferenceIdentity.check_octet(List.at(octets, index))
          Tls.ReferenceIdentity.check_octets(octets, index + 1)
        }
    }
  }

  @doc = """
    Packs a list of octets (already range-checked by the constructor) into a
    binary-safe String, one byte per entry — the IP wire payload.
    """

  @available_on(:network)

  pub fn pack_octets(octets :: [i64], index :: i64, acc :: String) -> String {
    case index >= List.length(octets) {
      true -> acc
      false -> Tls.ReferenceIdentity.pack_octets(octets, index + 1, acc <> String.from_byte(List.at(octets, index)))
    }
  }
}
