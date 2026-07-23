@doc = """
  `Process.DeadLetter` — the metadata message a DEAD-LETTER SINK receives
  for every dead-lettered user send (concurrency plan item 5.3): the raw
  pid bits the failed send was addressed to, and the precise reason —
  `:generation_mismatch` (the common stale/dead-pid case),
  `:slot_not_occupied`, `:slot_out_of_range`, `:model_mismatch`,
  `:remote_node`, or `:teardown_race` (the target died between the
  liveness check and the enqueue).

  A process becomes THE sink with `Process.dead_letter_sink()`; it then
  receives one `Process.DeadLetter` per dead-lettered send, interleaved
  with its ordinary messages:

      _installed = Process.dead_letter_sink()
      letter = receive Process.DeadLetter { l -> l }
      IO.puts("dead letter to \#{letter.target}: \#{letter.reason}")

  The MESSAGE ITSELF is not forwarded — only metadata (the payload was
  never enqueued; Erlang semantics keep sends to the void cheap). A send
  addressed TO the sink that dead-letters is dropped silently (never
  recursive), as is everything when the sink itself has died.
  """

pub struct Process.DeadLetter {
  target :: u64
  reason :: Atom
}
