@doc = """
S6: a `Custom.ForeignRc` region reaching an ARC `receive`. Once the enqueue
check exists, safe Zap can no longer deliver one; the receive side must still
turn it into a located fault that names both relocation domains, the receive
type, and this receive site.
"""

pub struct RelocationProof.CrossDomainReceive {
  @doc = """
    Run the case and print `S6 received=<length>`.
    """

  pub fn run() -> u8 {
    producer = Process.spawn(&RelocationProof.Support.list_producer/0, Custom.ForeignRc)
    _channel = Process.send(producer, Process.self())
    # relocation-proof: S6 receive site (the line below)
    received = receive [i64] {
      list -> list
    }
    IO.puts("S6 received=" <> Integer.to_string(List.length(received)))
    0
  }
}
