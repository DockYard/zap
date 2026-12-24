@code Z7625
pub error RaisingCallOwnershipTest.Refused {}

@doc = """
  A value that a function hands over to one that can raise belongs to that
  function from then on: nobody else may release it. Each test makes new values
  of the same size after the call and reads them. They would share the memory of
  one that was released twice.
  """

pub struct RaisingCallOwnershipTest {
  use Zest.Case

  describe("a call that can raise takes over") {
    test("a list that nobody uses again") {
      assert(list_round(1) == 6789)
      assert(list_round(2) == 8789)
      assert(list_round(3) == 10789)
    }

    test("a list that its caller uses again") {
      assert(shared_list_round(1) == 606789)
      assert(shared_list_round(2) == 908789)
      assert(shared_list_round(3) == 1210789)
    }

    test("a list that is written in the call") {
      assert(literal_round(1) == 6789)
      assert(literal_round(2) == 8789)
    }

    test("a parameter of its caller") {
      assert(handed_on([1, 2, 3], 1) == 6789)
      assert(handed_on([2, 3, 4], 2) == 8789)
    }

    test("a map") {
      assert(map_round(1) == 6789)
      assert(map_round(2) == 8789)
    }

    test("a list of strings") {
      assert(string_round("a") == "a1! a2! a3!, a7 a a, a8 a a, a9 a a")
      assert(string_round("b") == "b1! b2! b3!, b7 b b, b8 b b, b9 b b")
    }

    test("inside of a `try` that rescues nothing") {
      assert(rescued_round(1, 3) == 6789)
      assert(rescued_round(2, 4) == 8789)
    }

    test("before it raises") {
      assert(rescued_round(1, -3) == 789)
      assert(rescued_round(-1, 3) == 789)
      assert(rescued_round(1, 3) == 6789)
    }

    test("without a `for`") {
      assert(recursive_round(1) == 6789)
      assert(recursive_round(2) == 8789)
      assert(recursive_round(3) == 10789)
    }
  }

  fn checked(amount :: i64) -> i64 raises RaisingCallOwnershipTest.Refused {
    if amount < 0 { raise %RaisingCallOwnershipTest.Refused{message: "negative"} }
    amount * 2
  }

  fn doubled(amounts :: [i64]) -> [i64] raises RaisingCallOwnershipTest.Refused {
    for amount <- amounts { checked(amount) }
  }

  fn doubled_from(amounts :: [i64], index :: i64, made :: [i64]) -> [i64] raises RaisingCallOwnershipTest.Refused {
    if index == List.length(amounts) {
      made
    } else {
      doubled_from(amounts, index + 1, List.push(made, checked(List.at(amounts, index))))
    }
  }

  fn doubled_amounts(amounts :: %{i64 => i64}) -> [i64] raises RaisingCallOwnershipTest.Refused {
    for {_number, amount} <- amounts { checked(amount) }
  }

  fn exclaimed(words :: [String]) -> [String] raises RaisingCallOwnershipTest.Refused {
    for word <- words { exclaimed_word(word) }
  }

  fn exclaimed_word(word :: String) -> String raises RaisingCallOwnershipTest.Refused {
    if word == "" { raise %RaisingCallOwnershipTest.Refused{message: "empty"} }
    word <> "!"
  }

  @doc = """
    Reads `made` after three new lists of its size.
    """

  fn read(made :: [i64], number :: i64) -> i64 {
    second = [number, 7, 7]
    third = [number, 8, 8]
    fourth = [number, 9, 9]
    List.at(made, 2) * 1000 + List.at(second, 1) * 100 + List.at(third, 1) * 10 + List.at(fourth, 1)
  }

  fn list_round(number :: i64) -> i64 raises RaisingCallOwnershipTest.Refused {
    amounts = [number, number + 1, number + 2]
    first = doubled(amounts)
    read(first, number)
  }

  fn shared_list_round(number :: i64) -> i64 raises RaisingCallOwnershipTest.Refused {
    amounts = [number, number + 1, number + 2]
    first = doubled(amounts)
    total = List.at(amounts, 0) + List.at(amounts, 1) + List.at(amounts, 2)
    read(first, number) + total * 100000
  }

  fn literal_round(number :: i64) -> i64 raises RaisingCallOwnershipTest.Refused {
    first = doubled([number, number + 1, number + 2])
    read(first, number)
  }

  fn handed_on(amounts :: [i64], number :: i64) -> i64 raises RaisingCallOwnershipTest.Refused {
    first = doubled(amounts)
    read(first, number)
  }

  fn map_round(number :: i64) -> i64 raises RaisingCallOwnershipTest.Refused {
    amounts = %{1 => number + 2, 2 => number + 2, 3 => number + 2}
    first = doubled_amounts(amounts)
    second = %{1 => 7, 2 => number, 3 => number}
    third = %{1 => 8, 2 => number, 3 => number}
    fourth = %{1 => 9, 2 => number, 3 => number}
    List.at(first, 2) * 1000 + Map.get(second, 1, 0) * 100 + Map.get(third, 1, 0) * 10 + Map.get(fourth, 1, 0)
  }

  fn string_round(word :: String) -> String raises RaisingCallOwnershipTest.Refused {
    words = [word <> "1", word <> "2", word <> "3"]
    first = exclaimed(words)
    second = [word <> "7", word, word]
    third = [word <> "8", word, word]
    fourth = [word <> "9", word, word]
    String.join([String.join(first, " "), String.join(second, " "), String.join(third, " "), String.join(fourth, " ")], ", ")
  }

  fn rescued_round(number :: i64, last :: i64) -> i64 {
    amounts = [number, 2, last]
    first = try {
      List.last(doubled(amounts))
    } rescue {
      _refused :: RaisingCallOwnershipTest.Refused -> 0
    }
    read([first, first, first], number)
  }

  fn recursive_round(number :: i64) -> i64 raises RaisingCallOwnershipTest.Refused {
    amounts = [number, number + 1, number + 2]
    first = doubled_from(amounts, 0, [])
    read(first, number)
  }
}
