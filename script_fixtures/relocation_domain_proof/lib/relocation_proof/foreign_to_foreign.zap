@doc = """
S3: `Custom.ForeignRc` → `Custom.ForeignRc`. One relocation domain, so the
1200-element list MOVES.
"""

pub struct RelocationProof.ForeignToForeign {
  @doc = """
    Run the case and print `S3 ready=<bool> total=<sum> moves=<delta>`.
    """

  pub fn run() -> u8 {
    moves_before = RuntimeInfo.region_move_send_count()
    receiver = Process.spawn(&RelocationProof.Support.list_summer/0, Custom.ForeignRc)
    ready = RelocationProof.Support.await_ready(receiver)
    producer = Process.spawn(&RelocationProof.Support.summed_list_producer/0, Custom.ForeignRc)
    RelocationProof.Support.report_round_trip("S3", ready, producer, receiver, moves_before)
  }
}
