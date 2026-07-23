@doc = """
  `Process.Ref` — a monitor/correlation reference: the unique token
  minted by `Process.monitor`/`spawn_monitor` that identifies ONE
  monitoring relationship (and correlates a `DOWN` signal or a
  `Process.call` reply with its request). A one-word value with no
  other structure; compare with `==` on `raw`, drop with
  `Process.demonitor`.
  """

pub struct Process.Ref {
  raw :: u64
}
