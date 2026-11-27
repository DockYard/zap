@doc = """
S6: a payload of the wrong KIND at a `receive`. The child receives `[i64]`;
the parent re-types the child's pid with `Pid.of` and `send_move`s a `Blob`
to it, so a Blob flight (a shared-tier reference, never a manager region)
arrives at a list receive. The receive must refuse it as a located fault at
the receive line, before anything is adopted — never hand the Blob payload to
the ARC manager as if it were a list block (the old ARC magic panic).

The receive-side relocation-DOMAIN refusal cannot be reached from a program:
once the enqueue check exists, a region from another relocation domain never
reaches a receive at all (it is copied). That refusal is defense in depth,
covered by the kernel cell K6 and the runtime located-fault renderer test.
"""

pub struct RelocationProof.WrongKindReceive {
  @doc = """
    Run the case: hand the `list_receiver` child the reply channel, then
    `send_move` a Blob to it through a `Pid([i64])`-shaped re-typed pid. The
    child's receive faults, so `S6 receiver finished=` never prints.
    """

  pub fn run() -> u8 {
    receiver = Process.spawn(&RelocationProof.WrongKindReceive.list_receiver/0)
    _channel = Process.send(receiver, Process.self())
    blob = Blob.new("a blob is not a list of integers")
    _sent = Process.send_move((Pid.of(receiver.raw) :: Pid(Blob)), blob)
    finished = receive Bool {
      ok -> ok
    }
    IO.puts("S6 receiver finished=" <> RelocationProof.Support.bool_text(finished))
    0
  }

  @doc = """
    Child: take the parent's reply channel, then receive a `[i64]` (the
    marked receive site), print what it got and report back.
    """

  pub fn list_receiver() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    # relocation-proof: S6 receive site (the line below)
    received = receive [i64] {
      list -> list
    }
    IO.puts("S6 received=" <> Integer.to_string(List.length(received)))
    _sent = Process.send((Pid.of(parent.raw) :: Pid(Bool)), true)
    nil
  }
}
