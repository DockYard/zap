pub struct NestedComprehensionTest {
  use Zest.Case

  describe("comprehensions of one struct") {
    test("build lists of numbers and of strings, each inside of another list") {
      numbers = for _row <- 1..2 { for column <- 1..3 { column * 10 } }
      words = for _row <- 1..2 { for column <- ["a", "b"] { column <> "!" } }
      assert(numbers == [[10, 20, 30], [10, 20, 30]])
      assert(words == [["a!", "b!"], ["a!", "b!"]])
    }

    test("build maps with values of different types") {
      ages = for age <- [30, 40] { %{age: age} }
      names = for name <- ["Ada", "Bob"] { %{name: name} }
      assert(Map.get(List.last(ages), :age, 0) == 40)
      assert(Map.get(List.last(names), :name, "") == "Bob")
    }

    test("build tuples that hold lists of different types") {
      scores = for score <- [1, 2] { {score, [score, score * 2]} }
      names = for name <- ["Ada", "Bob"] { {name, [name, name <> "!"]} }
      assert(List.last(scores) == {2, [2, 4]})
      # A tuple that holds a string literal is not equal yet to one that holds the
      # same string from elsewhere (#598).
      {name, forms} = List.last(names)
      assert(name == "Bob")
      assert(forms == ["Bob", "Bob!"])
    }

    test("stand three levels deep") {
      cells = for _plane <- 1..2 { for _row <- 1..2 { for column <- 1..3 { column } } }
      assert(cells == [[[1, 2, 3], [1, 2, 3]], [[1, 2, 3], [1, 2, 3]]])
    }
  }
}
