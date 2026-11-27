@doc = """
S2: `Custom.ForeignRc` child → ARC parent, a 1000-element list. Different
relocation domains, so the `send_move` must copy.
"""

pub struct RelocationProof.ForeignToArc {
  @doc = """
    Run the case and print `S2 verified=<bool> moves=<delta>`.
    """

  pub fn run() -> u8 {
    moves_before = RuntimeInfo.region_move_send_count()
    producer = Process.spawn(&RelocationProof.Support.list_producer/0, Custom.ForeignRc)
    _channel = Process.send(producer, Process.self())
    received = receive [i64] {
      list -> list
    }
    verified = List.length(received) == 1000 and RelocationProof.Support.verify_filled(received, 1000, 42)
    RelocationProof.Support.report_verified("S2", verified, RuntimeInfo.region_move_send_count() - moves_before)
  }
}
