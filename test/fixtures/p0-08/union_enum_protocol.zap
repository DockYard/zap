struct TestProg {
  pub union Shade {
    Red,
    Green,
    Blue
  }

  fn choose(flag :: Bool) -> {:ok, i64} | {:err, String} {
    case flag {
      true -> {:ok, 41}
      false -> {:err, "nope"}
    }
  }

  fn shade_index(Shade.Red :: Shade) -> i64 { 0 }
  fn shade_index(Shade.Green :: Shade) -> i64 { 1 }
  fn shade_index(Shade.Blue :: Shade) -> i64 { 2 }

  fn main() -> u8 {
    doubled = Enum.map([1, 2, 3], fn(x :: i64) -> i64 { x * 2 })
    total = Enum.reduce(%{a: 1, b: 2}, 0, fn(acc :: i64, entry :: {Atom, i64}) -> i64 {
      case entry {
        {_key, value} -> acc + value
      }
    })
    _result = TestProg.choose(List.at(doubled, 0) == 2 and total == 3)
    case TestProg.shade_index(Shade.Green) {
      1 -> 0
      _ -> 1
    }
  }
}
