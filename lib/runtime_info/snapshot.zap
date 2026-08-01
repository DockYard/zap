@doc = """
  An owned, immutable `RuntimeInfo` snapshot: one consistent
  point-in-time generation of a process listing or a trace window,
  captured by `RuntimeInfo.capture_processes/0` or
  `RuntimeInfo.trace_capture/0`.

  A snapshot is one IMMUTABLE generation: its count and every record in
  it belong to exactly one capture, so concurrent captures by other
  processes can never tear, mix, or invalidate what you read. Every
  indexed getter (`RuntimeInfo.process_*`, `RuntimeInfo.trace_*`) takes
  the snapshot and an index and reads exactly that generation.

  ## Ownership

  The snapshot is OWNED by the capturing process (a generation-validated
  handle, never a raw pointer). Release it explicitly with
  `RuntimeInfo.close/1`; snapshots still open when the process exits —
  normally, killed, or hibernated away — are released automatically by
  teardown, so short-lived processes never need to close by hand while
  long-lived observers should close promptly to keep retained memory
  bounded. Using a snapshot after closing it fails typed: every getter
  returns its documented invalid sentinel (`-1`, `0`, or `:invalid`),
  never a fault and never another capture's records.
  """

pub struct RuntimeInfo.Snapshot {
  handle :: u64
}
