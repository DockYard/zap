## P0-09 S2 per-spawn fixture: an ARC-manifest program that spawns one child
## under `Memory.GC` at the spawn site in `main`.
##
## A traced heap is admitted only where every root class has a provider.
## Process fibers have no execution-stack provider until P0-09 CP4, and
## WebAssembly and Windows have no root provider at all, so this spawn site is
## a located compile error under concurrency on (native) and on `wasm32-wasi`
## and `x86_64-windows-gnu`. `script_fixtures/run_gc_root_proof.sh` asserts the
## located diagnostic.
pub struct GcRootProof.PerSpawn {
  pub fn chain_sum(nil) -> i64 {
    0 :: i64
  }

  pub fn chain_sum(node :: GcRootProof.Node) -> i64 {
    node.value + GcRootProof.PerSpawn.chain_sum(node.next)
  }

  pub fn summing_child() -> Nil {
    parent = (Pid.of(Process.receive_raw(u64)) :: Pid(u64))
    a = %GcRootProof.Node{value: 4, next: nil}
    b = %GcRootProof.Node{value: 3, next: a}
    total = GcRootProof.PerSpawn.chain_sum(%GcRootProof.Node{value: 3, next: b})
    _sent = Process.send((Pid.of(parent.raw) :: Pid(i64)), total)
    nil
  }
}

pub struct GcRootProof.Node {
  value :: i64
  next :: GcRootProof.Node | nil
}

fn main(_args :: [String]) -> u8 {
  child = Process.spawn(&GcRootProof.PerSpawn.summing_child/0, Memory.GC)
  _channel = Process.send(child, Process.self())
  total = receive i64 {
    sum -> sum
  }
  IO.puts(Integer.to_string(total))
  0
}
