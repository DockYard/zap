# run_kept_values.sh edits this file between the builds:
# 1. The callers use their list again: the first `List.get(changed, 0)` of a call
#    of `show` becomes `List.get(given, 0)`.
# 2. A value is boxed for the first time: `Change.change(%Fixed{number: 5}, Warm.list())`
#    becomes `Warm.through(%Fixed{number: 5}, given)`.
pub struct Warm {
  pub fn list() -> [i64] {
    [1, 2, 3]
  }

  pub fn show(name :: String, given :: i64, changed :: i64) -> String {
    IO.puts("#{name} #{given} #{changed}")
  }

  pub fn taken() -> String {
    given = Warm.list()
    changed = Taker.taken(given)
    Warm.show("taken", List.get(changed, 0), List.get(changed, 0))
  }

  pub fn looped() -> String {
    given = Warm.list()
    changed = Taker.looped(given, 2)
    Warm.show("looped", List.get(changed, 0), List.get(changed, 0))
  }

  pub fn method() -> String {
    given = Warm.list()
    changed = Change.change(%Counter{number: 6}, given)
    Warm.show("method", List.get(changed, 0), List.get(changed, 0))
  }

  pub fn through(changer :: Change, values :: [i64]) -> [i64] {
    Change.change(changer, values)
  }

  pub fn boxed() -> String {
    given = Warm.list()
    changed = Change.change(%Fixed{number: 5}, Warm.list())
    Warm.show("boxed", List.get(given, 0), List.get(changed, 0))
  }

  pub fn main(_args :: [String]) -> u8 {
    Warm.taken()
    Warm.looped()
    Warm.method()
    Warm.boxed()
    0
  }
}
