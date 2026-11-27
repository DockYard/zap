@doc = """
S5 (legacy): `Custom.LegacyRc` → `Custom.LegacyRc`. A manager attesting no
relocation domain is not relocation-admitted (a zero domain never matches),
so the `send_move` must copy.
"""

pub struct RelocationProof.LegacyToLegacy {
  @doc = """
    Run the case and print `S5 ready=<bool> total=<sum> moves=<delta>`.
    """

  pub fn run() -> u8 {
    moves_before = RuntimeInfo.region_move_send_count()
    receiver = Process.spawn(&RelocationProof.Support.list_summer/0, Custom.LegacyRc)
    ready = RelocationProof.Support.await_ready(receiver)
    producer = Process.spawn(&RelocationProof.Support.summed_list_producer/0, Custom.LegacyRc)
    RelocationProof.Support.report_round_trip("S5", ready, producer, receiver, moves_before)
  }
}
