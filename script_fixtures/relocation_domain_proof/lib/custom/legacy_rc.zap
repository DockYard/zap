@doc = """
`Custom.LegacyRc` — a third-party refcounted memory manager adapter that
predates relocation domains, for the P1-PROG-03a relocation-domain proof.

The zero-method `impl Memory.Manager for Custom.LegacyRc {}` is the
conformance marker; the package-convention resolver binds its backend at
`src/custom/legacy_rc/manager.zig`. That backend is `Custom.ForeignRc`
without the `RLOC` attestation: it implements the REFCOUNT_V1 v1.2 relocate
slots but declares no relocation domain, so it is not relocation-admitted.

Membership: none. Every `send_move` into or out of a `Custom.LegacyRc`
process must copy, even between two `Custom.LegacyRc` processes.
"""

pub struct Custom.LegacyRc {
}

pub impl Memory.Manager for Custom.LegacyRc {}
