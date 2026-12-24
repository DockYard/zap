@doc = """
  A program whose child processes use another memory manager than its manifest.

  Each child runs the same workload. It loops over a list and over a map, and
  every step of such a loop takes an iterator cell from the process's heap.
  """

pub struct TwoManagerProof {
  pub fn witness_child(_args :: [String]) -> u8 {
    child = Process.spawn(&TwoManagerProof.worker/0, Custom.BulkArena)
    IO.puts("Custom.BulkArena child: #{TwoManagerProof.total_of(child.raw)}")
    listing_child = Process.spawn(&TwoManagerProof.lister/0, Custom.BulkArena)
    _ready = Process.send((Pid.of(listing_child.raw) :: Pid(u64)), Process.self().raw)
    _pairs = Process.send((Pid.of(listing_child.raw) :: Pid(%{i64 => i64})), TwoManagerProof.pairs(%{0 => 0}, 1, 1000))
    total = Process.receive_raw(i64)
    IO.puts("Custom.BulkArena child with lists of the runtime: #{total}")
    0
  }

  pub fn pairs(kept :: %{i64 => i64}, position :: i64, count :: i64) -> %{i64 => i64} {
    if position >= count {
      kept
    } else {
      TwoManagerProof.pairs(Map.put(kept, position, position), position + 1, count)
    }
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

  ## The runtime builds each of these lists alone. The map arrives as a message,
  ## because a loop of `Map.put` copies it at every step here.
  pub fn lister() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(i64))
    parts = String.split(String.repeat("part,", 999) <> "part", ",")
    pairs = receive %{i64 => i64} { received -> received }
    keys = Map.keys(pairs)
    values = Map.values(pairs)
    different = List.uniq(keys)
    _sent = Process.send(parent, List.length(parts) + List.length(keys) + List.length(values) + List.length(different))
    nil
  }
}
