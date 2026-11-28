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
    Run the case: monitor the `raw_receiver` child and hand it the reply
    channel, then `send_move` an 8-byte Blob to it through a `Pid(Blob)`-shaped
    re-typed pid. The child's raw receive faults, which ends only the child
    (a classified fault, P0-01 / CD-05): `S7 receiver finished=` never prints;
    this process sees the child's `DOWN` with reason `:runtime_error`, and the
    child's teardown has reclaimed the held Blob flight, so no blob is left
    live.
    """

  pub fn run() -> u8 {
    receiver = Process.spawn(&RelocationProof.RawReceiveFlight.raw_receiver/0)
    _ref = Process.monitor(receiver)
    _channel = Process.send(receiver, Process.self())
    blob = Blob.new("8 bytes!")
    _sent = Process.send_move((Pid.of(receiver.raw) :: Pid(Blob)), blob)
    reason = Process.await_signal()
    IO.puts("S7 receiver ended reason=" <> Atom.to_string(reason))
    IO.puts("S7 blobs live after=" <> Integer.to_string(Blob.live_count()))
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
