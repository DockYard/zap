@doc = """
S1: ARC parent → `Custom.ForeignRc` child, a 1000-element list. Different
relocation domains, so the `send_move` must copy.
"""

pub struct RelocationProof.ArcToForeign {
  @doc = """
    Run the case and print `S1 verified=<bool> moves=<delta>`.
    """

  pub fn run() -> u8 {
    child = Process.spawn(&RelocationProof.Support.list_verifier/0, Custom.ForeignRc)
    RelocationProof.Support.send_list_and_report("S1", child)
  }
}
