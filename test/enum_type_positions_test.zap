@doc = """
  A union without payloads in every place that names its type. Each value of
  such a union is the atom of its variant's name, so the type that a place
  names for it must be the atom's, inside a struct, a tuple, an optional or a
  payload as much as on its own.
  """

pub struct EnumTypePositionsTest {
  use Zest.Case

  describe("a union without payloads inside another value") {
    test("a struct field") {
      car = %EnumCar{color: EnumColor.Green, doors: 4}
      assert(car.color == EnumColor.Green)
      assert(EnumTypePositionsTest.name_of(car.color) == "green")
      assert(car.doors == 4)
    }

    test("a struct field that may be nil") {
      assert(EnumTypePositionsTest.trim_name(%EnumTrim{color: EnumColor.Red}) == "red")
      assert(EnumTypePositionsTest.trim_name(%EnumTrim{color: nil}) == "none")
    }

    test("a tuple element") {
      {color, number} = EnumTypePositionsTest.numbered(EnumColor.Green)
      assert(color == EnumColor.Green)
      assert(number == 2)
    }

    test("an element of a tuple in a list") {
      {color, number} = List.last([{EnumColor.Red, 1}, {EnumColor.Green, 2}])
      assert(color == EnumColor.Green)
      assert(number == 2)
    }

    test("a result that may be nil") {
      assert(EnumTypePositionsTest.found_name(EnumTypePositionsTest.find(1)) == "red")
      assert(EnumTypePositionsTest.found_name(EnumTypePositionsTest.find(2)) == "green")
      assert(EnumTypePositionsTest.found_name(EnumTypePositionsTest.find(9)) == "none")
    }

    test("a result that may be nil, compared with a variant") {
      green = EnumTypePositionsTest.find(2)
      assert(green == EnumColor.Green)
      assert(EnumColor.Green == green)
      assert((green == EnumColor.Red) == false)
      assert(green != EnumColor.Red)
      assert(EnumColor.Red != green)
      assert((green != EnumColor.Green) == false)
    }

    test("a result that may be nil, compared with a name and with nil") {
      assert(EnumTypePositionsTest.same_as(EnumTypePositionsTest.find(1), EnumColor.Red))
      assert(EnumTypePositionsTest.same_as(EnumTypePositionsTest.find(1), EnumColor.Green) == false)
      assert(EnumTypePositionsTest.same_as(EnumTypePositionsTest.find(9), EnumColor.Red) == false)
      assert(EnumTypePositionsTest.find(9) == nil)
      assert(EnumTypePositionsTest.find(1) != nil)
    }

    test("a result that may be nil, compared with another one") {
      assert(EnumTypePositionsTest.find(1) == EnumTypePositionsTest.find(1))
      assert(EnumTypePositionsTest.find(1) != EnumTypePositionsTest.find(2))
      assert(EnumTypePositionsTest.find(1) != EnumTypePositionsTest.find(9))
      assert(EnumTypePositionsTest.find(9) == EnumTypePositionsTest.find(8))
    }

    test("a payload of a union") {
      assert(EnumTypePositionsTest.paint_name(EnumPaint.Solid(EnumColor.Red)) == "red")
      assert(EnumTypePositionsTest.paint_name(EnumPaint.Clear) == "clear")
    }

    test("the type argument of a union") {
      assert(EnumTypePositionsTest.option_name(Option(EnumColor).Some(EnumColor.Green)) == "green")
      assert(EnumTypePositionsTest.option_name(Option(EnumColor).None) == "none")
    }

    test("the argument and the result of a closure in a struct field") {
      swapped = EnumColor.Red
      mixer = %EnumMixer{mix: fn(color :: EnumColor) -> EnumColor {
        case color == EnumColor.Green {
          true -> swapped
          false -> EnumColor.Green
        }
      }}
      assert(mixer.mix(EnumColor.Green) == EnumColor.Red)
      assert(mixer.mix(EnumColor.Red) == EnumColor.Green)
    }
  }

  describe("a struct whose name ends like the union's") {
    test("is not the union") {
      assert(EnumTypePositionsTest.shade(3).depth == 3)
    }
  }

  fn name_of(color :: EnumColor) -> String {
    case color == EnumColor.Red {
      true -> "red"
      false -> "green"
    }
  }

  fn trim_name(trim :: EnumTrim) -> String {
    EnumTypePositionsTest.found_name(trim.color)
  }

  fn numbered(color :: EnumColor) -> {EnumColor, i64} {
    {color, 2}
  }

  fn find(number :: i64) -> EnumColor | nil {
    case number {
      1 -> EnumColor.Red
      2 -> EnumColor.Green
      _ -> nil
    }
  }

  fn same_as(found :: EnumColor | nil, color :: EnumColor) -> Bool {
    found == color
  }

  fn found_name(found :: EnumColor | nil) -> String {
    case found {
      nil -> "none"
      color -> EnumTypePositionsTest.name_of(color)
    }
  }

  fn paint_name(paint :: EnumPaint) -> String {
    case paint {
      EnumPaint.Solid(color) -> EnumTypePositionsTest.name_of(color)
      EnumPaint.Clear -> "clear"
    }
  }

  fn option_name(option :: Option(EnumColor)) -> String {
    case option {
      Option.Some(color) -> EnumTypePositionsTest.name_of(color)
      Option.None -> "none"
    }
  }

  fn shade(depth :: i64) -> EnumShade.EnumColor {
    %EnumShade.EnumColor{depth: depth}
  }
}

pub union EnumColor {
  Red,
  Green
}

pub union EnumPaint {
  Solid :: EnumColor,
  Clear
}

pub struct EnumShade.EnumColor {
  depth :: i64
}

pub struct EnumCar {
  color :: EnumColor
  doors :: i64
}

pub struct EnumTrim {
  color :: EnumColor | nil
}

pub struct EnumMixer {
  mix :: fn(EnumColor) -> EnumColor
}
