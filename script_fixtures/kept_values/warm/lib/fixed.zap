pub struct Fixed {
  number :: i64
}

pub impl Change for Fixed {
  pub fn change(changer :: Fixed, values :: [i64]) -> [i64] {
    List.set(values, 0, changer.number)
  }
}
