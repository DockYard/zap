@doc = """
  The in-memory scripted stream — the non-TCP `Socket.Stream`
  implementor. No socket, no fd, no acceptor: the stream value is a
  handle onto a FEEDER process holding the scripted inbound chunks and
  a transcript of everything the handler under test did. `recv` pulls
  the next scripted chunk (EOF once the script is exhausted), `send`
  records the outbound bytes, `close` records the close marker — so a
  test can run a real connection handler against pure memory and then
  ASSERT the handler's whole observable I/O behavior off the
  transcript.

  `byte_count` and `timeout_ms` are accepted and ignored: the script
  is a fixed transcript, so there is nothing to frame or to time out
  against — the fixture proves protocol DISPATCH, not transport
  semantics.
  """

pub struct Concurrency.SocketStreamProtocolTest.Scripted {
  feeder :: Pid

  @doc = """
    The feeder process entry: serves the fixed two-chunk echo script.
    Spawn it, wrap the pid in a `Scripted`, and hand the value to any
    `Socket.Stream`-typed handler.
    """

  pub fn feeder_entry() -> Nil {
    Concurrency.SocketStreamProtocolTest.Scripted.feeder_loop(["ping-1", "ping-2"], "")
  }

  @doc = """
    The feeder's serve loop: one `Feed` request per turn — reply the
    next scripted chunk (or EOF) to a `:next` pull, fold `:sent` bytes
    and the `:close` marker into the transcript, reply the transcript,
    or return on `:quit`. A single self-recursive function, loopified
    to constant stack.
    """

  pub fn feeder_loop(remaining :: [String], transcript :: String) -> Nil {
    directive = receive Concurrency.SocketStreamProtocolTest.Feed {
      received_directive -> received_directive
    }
    case directive.op {
      :next ->
        case remaining {
          [next_chunk | rest] ->
            {
              _replied = Process.send((Pid.of(directive.requester.raw) :: Pid(Concurrency.SocketStreamProtocolTest.Pulse)), %Concurrency.SocketStreamProtocolTest.Pulse{status: 0, bytes: next_chunk})
              Concurrency.SocketStreamProtocolTest.Scripted.feeder_loop(rest, transcript)
            }
          [] ->
            {
              _replied = Process.send((Pid.of(directive.requester.raw) :: Pid(Concurrency.SocketStreamProtocolTest.Pulse)), %Concurrency.SocketStreamProtocolTest.Pulse{status: -1, bytes: ""})
              Concurrency.SocketStreamProtocolTest.Scripted.feeder_loop(remaining, transcript)
            }
        }
      :sent -> Concurrency.SocketStreamProtocolTest.Scripted.feeder_loop(remaining, transcript <> directive.bytes)
      :close -> Concurrency.SocketStreamProtocolTest.Scripted.feeder_loop(remaining, transcript <> "<closed>")
      :transcript ->
        {
          _replied = Process.send((Pid.of(directive.requester.raw) :: Pid(String)), transcript)
          Concurrency.SocketStreamProtocolTest.Scripted.feeder_loop(remaining, transcript)
        }
      _ -> nil
    }
  }

  @doc = """
    Read the feeder's transcript — everything the handler `send`s plus
    the `<closed>` marker, in order. A synchronous request round-trip.
    """

  pub fn read_transcript(feeder :: Pid) -> String {
    _asked = Concurrency.SocketStreamProtocolTest.Scripted.tell(feeder, :transcript, "")
    receive String {
      transcript -> transcript
    }
  }

  @doc = """
    End the feeder process (its loop returns — a clean `:normal` exit).
    """

  pub fn quit(feeder :: Pid) -> Bool {
    Concurrency.SocketStreamProtocolTest.Scripted.tell(feeder, :quit, "")
  }

  @doc = """
    Send one `Feed` request to the feeder, `requester` = this process.
    """

  pub fn tell(feeder :: Pid, op :: Atom, bytes :: String) -> Bool {
    Process.send((Pid.of(feeder.raw) :: Pid(Concurrency.SocketStreamProtocolTest.Feed)), %Concurrency.SocketStreamProtocolTest.Feed{op: op, bytes: bytes, requester: Process.self()})
  }
}

@doc = """
  `Socket.Stream` over the scripted in-memory stream: `recv` pulls the
  next scripted chunk from the feeder and routes the reply through
  `Socket.RecvDecoder.decode` (the same status → `Socket.Recv` mapping
  the real socket receive path uses), `send` records the bytes into the
  feeder's transcript and reports full delivery, `close` records the
  close marker. The whole impl is process-backed pure memory — the
  non-TCP proof that a `Socket.Stream`-typed handler is
  transport-independent.
  """

pub impl Socket.Stream for Concurrency.SocketStreamProtocolTest.Scripted {
  @doc = """
    Pull the next scripted chunk: `Chunk(bytes)` while the script has
    entries, `Closed` once exhausted. `byte_count`/`timeout_ms` are
    ignored (fixture doc).
    """

  pub fn recv(stream :: Concurrency.SocketStreamProtocolTest.Scripted, _byte_count :: i64, _timeout_ms :: i64) -> Socket.Recv {
    _asked = Concurrency.SocketStreamProtocolTest.Scripted.tell(stream.feeder, :next, "")
    pulse = receive Concurrency.SocketStreamProtocolTest.Pulse {
      reply -> reply
    }
    Socket.RecvDecoder.decode(pulse.status, pulse.bytes)
  }

  @doc = """
    Record `bytes` into the feeder's transcript and report full
    delivery (`Ok(byte_count)`) — the scripted stream never
    short-writes.
    """

  pub fn send(stream :: Concurrency.SocketStreamProtocolTest.Scripted, bytes :: String, _timeout_ms :: i64) -> Result(i64, Socket.Error) {
    _recorded = Concurrency.SocketStreamProtocolTest.Scripted.tell(stream.feeder, :sent, bytes)
    Result(i64, Socket.Error).Ok(String.length(bytes))
  }

  @doc = """
    Record the `<closed>` marker into the feeder's transcript. The
    feeder itself stays alive for the test's transcript read.
    """

  pub fn close(stream :: Concurrency.SocketStreamProtocolTest.Scripted) -> Bool {
    Concurrency.SocketStreamProtocolTest.Scripted.tell(stream.feeder, :close, "")
  }
}
