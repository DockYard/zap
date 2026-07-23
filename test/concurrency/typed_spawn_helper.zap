@doc = """
  Cross-struct spawn target for the typed-spawn suite: its
  `@receives(i64)` entry must be visible to `Process.spawn`'s
  reflection through a QUALIFIED capture from another struct.
  """

pub struct Concurrency.TypedSpawnHelper {
  @doc = """
    Typed child: declares `@receives(i64)`, handshakes its reply
    channel as raw bits, then token-less-receives one i64 and replies
    with its double.
    """

  @receives(i64)
  pub fn doubler_entry() -> Nil {
    parent_bits = Process.receive_raw(u64)
    value = receive { received -> received }
    _sent = Process.send((Pid.of(parent_bits) :: Pid(i64)), value * 2)
    nil
  }
}
