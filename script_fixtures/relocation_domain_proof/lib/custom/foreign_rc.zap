@doc = """
`Custom.ForeignRc` — a third-party refcounted memory manager adapter for the
P1-PROG-03a relocation-domain proof.

The zero-method `impl Memory.Manager for Custom.ForeignRc {}` is the
conformance marker; the package-convention resolver binds its backend at
`src/custom/foreign_rc/manager.zig`. That backend declares REFCOUNT_V1 v1.2
(`declared_caps = 0x1`, byte-identical to `Memory.ARC`), writes its OWN block
format, and attests its own relocation domain through the descriptor-only
`RLOC` capability. It is a provenance sentinel: it panics with
`relocation-sentinel: foreign region` if a block of another format, or a
context it did not mint, ever reaches its region adoption or orphan reclaim.

Membership: the `Custom.ForeignRc` relocation domain only. A `send_move`
between two `Custom.ForeignRc` processes may relocate; one to or from any
other manager must copy.
"""

pub struct Custom.ForeignRc {
}

pub impl Memory.Manager for Custom.ForeignRc {}
