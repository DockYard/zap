@doc = """
  The scripted-stream fixture's request wire: ONE struct message type
  into the feeder process, discriminated by `op` — `:next` (pull the
  next scripted chunk; `requester` receives the
  `Concurrency.SocketStreamProtocolTest.Pulse` reply), `:sent` (record
  `bytes` into the transcript), `:close` (record the close marker),
  `:transcript` (`requester` receives the accumulated transcript
  `String`), `:quit` (the feeder returns). Fields unused by an op carry
  their neutral values — a single struct type keeps the feeder's
  mailbox one deterministic message shape (the untagged-wire
  discipline).
  """

pub struct Concurrency.SocketStreamProtocolTest.Feed {
  op :: Atom
  bytes :: String
  requester :: Pid
}
