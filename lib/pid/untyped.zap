@doc = """
  `Pid.Untyped` — a first-class UNTYPED process address (concurrency plan
  item 2.1's second half): the registry/dynamic-use handle for code that
  routes messages without a per-channel message type — a router fanning
  arbitrary sendable values out to workers, a debug console addressing any
  process, a heterogeneous registry.

  `Process.send(untyped, message)` accepts ANY sendable message type through
  it — exactly the send-by-name contract (`Process.send(name :: Atom, …)`),
  made a first-class VALUE: the stamp-free counterpart of a typed `Pid(m)`.
  Like every untyped send, the caller is responsible for sending something
  the target expects; a mistyped arrival is caught by the receiver's typed
  `receive` dispatch and dead-lettered by its synthesized catch-all, never
  decoded as the wrong type.

  Build one from raw kernel bits (`Pid.Untyped.of`) or by ERASING a typed
  handle (`Pid.Untyped.erase`). The runtime layout is the same single word
  a typed `Pid(m)` carries.

  ## Examples

      router = Pid.Untyped.of(Process.spawn(&MyServer.loop/0))
      _a = Process.send(router, 42)
      _b = Process.send(router, "text")
  """

pub struct Pid.Untyped {
  raw :: u64

  @doc = """
    Wraps raw pid bits (`u64` kernel encoding) as an untyped address —
    the dynamic-use constructor: no message type is asserted, so nothing
    is trusted that the compiler cannot check.
    """

  pub fn of(raw_bits :: u64) -> Pid.Untyped {
    %Pid.Untyped{raw: raw_bits}
  }

  @doc = """
    Erases a typed handle to an untyped address — same underlying
    process, message-type parameter dropped. The reverse re-typing is
    `(Pid.of(untyped.raw) :: Pid(M))`, which (like every re-typing) is
    an unchecked assertion.
    """

  pub fn erase(pid :: Pid(message_type)) -> Pid.Untyped {
    %Pid.Untyped{raw: pid.raw}
  }
}
