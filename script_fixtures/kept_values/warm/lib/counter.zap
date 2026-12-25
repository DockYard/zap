pub struct Counter {
  number :: i64
}

pub impl Change for Counter {
  pub fn change(changer :: Counter, values :: [i64]) -> [i64] {
    List.set(values, 0, changer.number)
  }
}
