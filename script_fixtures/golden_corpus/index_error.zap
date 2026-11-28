# Golden corpus — an out-of-bounds list index (domain=runtime,
# sub_kind=index_error).
#
# `List.get` on an index past the end traps with the canonical
# `** (index_error) List.get: index out of bounds` shape and a symbolized
# backtrace. `List.get` raises the typed stdlib `IndexError` (the stdlib owns
# that type name, hence this struct's) via `Kernel.raise_with_kind`, a
# `rescue`-able recoverable raise: unrescued it is domain=runtime, not a panic.
pub struct OutOfBoundsRead {
  pub fn read_past_end() -> i64 {
    items = [10, 20, 30]
    List.get(items, 99)
  }
}

fn main(_args :: [String]) -> u8 {
  OutOfBoundsRead.read_past_end()
  0
}
