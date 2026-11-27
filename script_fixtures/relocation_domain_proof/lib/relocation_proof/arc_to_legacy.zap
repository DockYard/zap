@doc = """
S5 (ARC): ARC parent → `Custom.LegacyRc` child, a 1000-element list. The
receiver is not relocation-admitted, so the `send_move` must copy.
"""

pub struct RelocationProof.ArcToLegacy {
  @doc = """
    Run the case and print `S5 verified=<bool> moves=<delta>`.
    """

  pub fn run() -> u8 {
    child = Process.spawn(&RelocationProof.Support.list_verifier/0, Custom.LegacyRc)
    RelocationProof.Support.send_list_and_report("S5", child)
  }
}
