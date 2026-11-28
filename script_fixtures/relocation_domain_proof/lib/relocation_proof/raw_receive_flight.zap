@doc = """
S7: a moved payload at a RAW typed receive. The child's second receive is
`Process.receive_raw(u64)`; the parent re-types the child's pid with `Pid.of`
and `send_move`s an 8-byte `Blob` to it, so a Blob flight whose byte length
equals the size of a `u64` arrives at a raw scalar receive. The size check
alone would pass, hand back the Blob's bytes as a `u64`, and let the envelope
free release the reference behind the receiver's back. The raw receive must
instead refuse every payload that did not travel as a copy, with the same
located kind fault the `receive` construct raises, before anything is taken.
"""

pub struct RelocationProof.RawReceiveFlight {
  @doc = """
    Run the case: hand the `raw_receiver` child the reply channel, then
    `send_move` an 8-byte Blob to it through a `Pid(Blob)`-shaped re-typed pid.
    The child's raw receive faults, so `S7 receiver finished=` never prints.
    """

  pub fn run() -> u8 {
    receiver = Process.spawn(&RelocationProof.RawReceiveFlight.raw_receiver/0)
    _channel = Process.send(receiver, Process.self())
    blob = Blob.new("8 bytes!")
    _sent = Process.send_move((Pid.of(receiver.raw) :: Pid(Blob)), blob)
    finished = receive Bool {
      ok -> ok
    }
    IO.puts("S7 receiver finished=" <> RelocationProof.Support.bool_text(finished))
    0
  }

  @doc = """
    Child: take the parent's reply channel, then receive a raw `u64` (the
    marked receive site), print what it got and report back.
    """

  pub fn raw_receiver() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    # relocation-proof: S7 receive site (the line below)
    received = Process.receive_raw(u64)
    IO.puts("S7 received=" <> Integer.to_string(received))
    _sent = Process.send((Pid.of(parent.raw) :: Pid(Bool)), true)
    nil
  }
}
