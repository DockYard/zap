@doc = """
  Atomic reference counting memory manager.

  The manager declares `REFCOUNT_V1` and services two cell shapes
  through a single capability vtable:

  - **Inline-header cells** (`Map(K, V)`, `List(T)`, `MapIter`): the
    cell carries a 4-byte refcount at offset 0. Retains and releases
    use the vtable's `retain` / `release` slots, which perform an
    atomic increment / decrement on those first 4 bytes. On the
    zero-transition the manager invokes the runtime-supplied
    per-type `deep_walk` callback that walks children and frees the
    cell's variable-length backing buffer.

  - **Generic `Arc(T)` cells** (side-table layout): allocated from a
    byte-keyed multi-class slab pool inside the manager. Each slab
    is 64 KiB-aligned and carries a per-slot side-table refcount in
    its header so the slot bytes are 100% user payload (no per-cell
    ArcHeader overhead, no alignment padding). Allocations above
    4096 bytes fall back to `page_allocator` directly. The vtable
    exposes `allocate_refcounted` / `retain_sized` / `release_sized`
    / `refcount_sized` for this path; the runtime's `allocAny` /
    `retainAny` / `releaseAny` / `refCountAny` helpers dispatch
    through them.

  The slab-pool size classes cover the 1.5× progression from
  16 bytes to 4096 bytes (16, 24, 32, 48, 64, 96, 128, 192, 256,
  384, 512, 768, 1024, 1536, 2048, 3072, 4096). The class lookup
  is O(1) via a comptime-built table; alignment-induced class
  escalation traverses at most 2-3 classes.

  Declared capabilities: REFCOUNT_V1.

  ## Relocation domain

  ARC belongs to the first-party PageBlock relocation domain: a large
  (page-backed) `List`/`Map` buffer it detaches can be moved by
  `Process.send_move` — re-parented in O(1), never copied — to a
  process whose manager attests the same domain (`Memory.ARC` or
  `Memory.ORC`), and it adopts regions only from that domain. A move
  to any other receiver is an identical copy.
  """

pub struct Memory.ARC {
}

@doc = """
  `Memory.Manager` conformance marker for `Memory.ARC`.

  The protocol declares no methods; this empty impl marks
  `Memory.ARC` as a selectable memory manager. The compiler resolves
  the ARC primitive backend from this adapter's declaring source file.
  """

pub impl Memory.Manager for Memory.ARC {}
