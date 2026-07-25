@doc = """
  The scripted-stream fixture's reply wire for a `:next` pull: the
  feeder answers in the runtime's own recv-status vocabulary — `status`
  `0` carries a data chunk in `bytes`, a NEGATIVE status is clean EOF —
  and the `Socket.Stream` impl routes the pair through
  `Socket.RecvDecoder.decode`, the ONE shared decode core every real
  receive form uses, so the fixture cannot drift from the `Socket.Recv`
  mapping.
  """

pub struct Concurrency.SocketStreamProtocolTest.Pulse {
  status :: i64
  bytes :: String
}
