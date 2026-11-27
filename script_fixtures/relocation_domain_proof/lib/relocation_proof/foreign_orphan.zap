@doc = """
S4: `Custom.ForeignRc` → `Custom.ForeignRc` with the receiver killed while the
moved list is still queued. The orphan must be reclaimed by the DETACHING
manager (`Custom.ForeignRc`), never by the ARC manifest.
"""

pub struct RelocationProof.ForeignOrphan {
  @doc = """
    Run the case and print `S4 delivered=<bool> holder_down=<reason>`.
    """

  pub fn run() -> u8 {
    holder = Process.spawn(&RelocationProof.Support.orphan_holder/0, Custom.ForeignRc)
    holder_monitor = Process.monitor(holder)
    producer = Process.spawn(&RelocationProof.Support.orphan_producer/0, Custom.ForeignRc)
    _target = Process.send(producer, holder.raw)
    _channel = Process.send(producer, Process.self().raw)
    delivered = receive Bool {
      ok -> ok
    }
    _killed = Process.kill(holder)
    down_reason = Process.await_signal()
    _demonitored = Process.demonitor(holder_monitor)
    IO.puts("S4 delivered=" <> RelocationProof.Support.bool_text(delivered) <> " holder_down=" <> Atom.to_string(down_reason))
    0
  }
}
