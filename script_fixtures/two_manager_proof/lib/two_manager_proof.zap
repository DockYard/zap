@doc = """
  A program whose child processes use another memory manager than its manifest.

  Each child runs the same workload. It loops over a list and over a map, and
  every step of such a loop takes an iterator cell from the process's heap.
  """

pub struct TwoManagerProof {
  pub fn witness_child(_args :: [String]) -> u8 {
    child = Process.spawn(&TwoManagerProof.worker/0, Custom.BulkArena)
    IO.puts("Custom.BulkArena child: #{TwoManagerProof.total_of(child.raw)}")
    0
  }

  pub fn first_party_children(_args :: [String]) -> u8 {
    arc_child = Process.spawn(&TwoManagerProof.worker/0, Memory.ARC)
    IO.puts("Memory.ARC child: #{TwoManagerProof.total_of(arc_child.raw)}")
    orc_child = Process.spawn(&TwoManagerProof.worker/0, Memory.ORC)
    IO.puts("Memory.ORC child: #{TwoManagerProof.total_of(orc_child.raw)}")
    tracking_child = Process.spawn(&TwoManagerProof.worker/0, Memory.Tracking)
    IO.puts("Memory.Tracking child: #{TwoManagerProof.total_of(tracking_child.raw)}")
    0
  }

  pub fn splitting_child(_args :: [String]) -> u8 {
    child = Process.spawn(&TwoManagerProof.splitter/0, Custom.BulkArena)
    IO.puts("Custom.BulkArena child: #{TwoManagerProof.total_of(child.raw)}")
    0
  }

  pub fn total_of(child :: u64) -> i64 {
    _ready = Process.send((Pid.of(child) :: Pid(u64)), Process.self().raw)
    Process.receive_raw(i64)
  }

  pub fn worker() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    numbers = List.new_filled(100, 2)
    doubled = for number <- numbers { number * 2 }
    squares = %{1 => 1, 2 => 4, 3 => 9, 4 => 16}
    areas = for {_side, area} <- squares { area }
    _sent = Process.send(parent, List.length(doubled) + List.length(areas))
    nil
  }

  ## The runtime builds the thousand parts in one list, which only it holds.
  pub fn splitter() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    parts = String.split(String.repeat("part,", 999) <> "part", ",")
    _sent = Process.send(parent, List.length(parts))
    nil
  }
}
