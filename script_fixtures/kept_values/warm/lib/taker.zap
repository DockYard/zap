# Nothing in this file changes between the builds. What the compiler decided here
# about `values` holds as long as no caller uses its list again.
pub struct Taker {
  pub fn taken(values :: unique [i64]) -> [i64] {
    changed = List.set(values, 0, 9)
    List.set(changed, 1, 8)
  }

  pub fn looped(values :: [i64], position :: i64) -> [i64] {
    if position < 0 {
      values
    } else {
      Taker.looped(List.set(values, position, 7), position - 1)
    }
  }
}
