@doc = """
  A process handle: `Pid(message_type)` identifies a process together
  with the type of message its mailbox carries, the analogue of
  Gleam's typed `Subject`. `Process.send` only accepts a `Pid(m)`
  paired with a message of type `m`, so sending a value the receiver
  cannot decode is a compile error at the send site.

  The BARE spelling `Pid` (no parameter) is the UNTYPED address — the
  parameter defaults to the phantom `Pid.Any` marker, meaning "no send
  contract": `Process.send(pid :: Pid, message)` accepts any sendable
  message through it (the registry/dynamic-use handle, and what
  `Process.spawn`/`self` return). Erase a typed handle with
  `Pid.erase`; re-type bits or a bare handle with an ascription —
  `(Pid.of(bits) :: Pid(M))`.

  ## The typed-handle model

  The handle wraps the kernel's raw pid encoding (`raw`, a packed
  `u64` of slot/generation/model/node bits) and adds a phantom
  `message_type` parameter — the parameter appears in no field, so
  every `Pid(...)` instantiation has the identical one-word runtime
  layout while remaining a distinct type to the checker.

  Because a handle is one scalar-shaped word, a `Pid` may itself
  travel inside a message (`Process.send(child, Process.self())`;
  the receiver takes it with `receive Pid { p -> … }` and re-types
  by ascription). Every re-typing is an assertion the compiler
  cannot check; mistyped arrivals are guarded by the receiver's
  typed dispatch and its dead-letter catch-all.

  ## Examples

      echo = (Pid.of(Process.spawn(&MyServer.echo_loop/0).raw) :: Pid(i64))
      Process.send(echo, 42)              # type-checked against i64
      Process.send(echo, "hi")            # compile error

  """

pub struct Pid(message_type = Pid.Any) {
  raw :: u64

  @doc = """
    Types raw pid bits (`u64` kernel encoding) as a `Pid(message_type)`
    handle for a caller-chosen message type. Annotate (or bind against)
    the target `Pid(M)` to pin the message type: `(Pid.of(bits) ::
    Pid(Signal))` yields a `Pid(Signal)`. This is the general re-typing
    constructor — the analogue of `Process.pid`'s per-token scalar
    clauses, but open to ANY sendable message type including a payload-
    free message union, which the scalar `Process.pid(<token>, bits)`
    macro set cannot name. Like every pid re-typing, the stamp is an
    unchecked assertion about what the target process expects (P2-J4
    message-union typing).

    ## Examples

        responder = (Pid.of(Process.spawn(&Server.loop/0).raw) :: Pid(Signal))
        Process.send(responder, Signal.Ping)   # type-checked against Signal

    """

  pub fn of(raw_bits :: u64) -> Pid(message_type) {
    %Pid{raw: raw_bits}
  }

  @doc = """
    Erases a typed handle to the bare untyped `Pid` — same underlying
    process, message-type parameter dropped to the `Pid.Any` marker.
    The reverse re-typing is an ascription, `(Pid.of(pid.raw) ::
    Pid(M))`, which (like every re-typing) is an unchecked assertion.
    """

  pub fn erase(pid :: Pid(message_type)) -> Pid {
    %Pid{raw: pid.raw}
  }

  @doc = """
    Whether `pid` is the never-issued NONE address (raw bits 0) — what
    `Process.whereis` returns for an unregistered name. Nonzero bits
    identify a (possibly dead) process; liveness is only ever probed by
    sending.
    """

  pub fn none?(pid :: Pid(message_type)) -> Bool {
    pid.raw == (0 :: u64)
  }
}
