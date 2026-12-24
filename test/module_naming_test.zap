## Module naming: every native module (a declaration's functions and type, a
## protocol's vtable, an impl's vtable instance, a specialization) is named by
## one injective encoding of the declaration's name, the packed symbol prefix
## (`ModuleNamingTest.Pair.Left`, `ModuleNamingTest.Pair__Left`). The type,
## vtable and specialization modules used to flatten every `.` to `_`, so two
## declarations whose names differ only by `.` versus `_` shared one module.

@doc = """
  A dotted data struct whose dot-flattened name is the name of
  `ModuleNamingTest.Pair_Left`.
  """

pub struct ModuleNamingTest.Pair.Left {
  name :: String
}

@doc = """
  An underscored data struct whose name is the dot-flattened name of
  `ModuleNamingTest.Pair.Left`, with fields of its own.
  """

pub struct ModuleNamingTest.Pair_Left {
  count :: i64
}

@doc = """
  A dotted parametric data struct whose boxed instantiations dispatch through
  impls declared for it.
  """

pub struct ModuleNamingTest.Box.Cell(value) {
  item :: value
}

@doc = """
  A dotted data struct whose impl methods write capturing closures.
  """

pub struct ModuleNamingTest.Shift.Amount {
  amount :: i64
}

@doc = """
  A value that can name itself.
  """

pub protocol ModuleNamingTest.Label {
  @doc = """
    The label the value shows.
    """

  fn display_label(labeled) -> String
}

@doc = """
  A dotted protocol whose dot-flattened name is the name of
  `ModuleNamingTest.Wire_Stream`.
  """

pub protocol ModuleNamingTest.Wire.Stream {
  @doc = """
    The text the stream holds.
    """

  fn read(stream) -> String
}

@doc = """
  An underscored protocol whose name is the dot-flattened name of
  `ModuleNamingTest.Wire.Stream`, with a method of its own.
  """

pub protocol ModuleNamingTest.Wire_Stream {
  @doc = """
    How many items the stream holds.
    """

  fn count(stream) -> i64
}

@doc = """
  A parametric protocol: a value that holds one item.
  """

pub protocol ModuleNamingTest.Holder(value) {
  @doc = """
    The held item.
    """

  fn held(holder) -> value
}

@doc = """
  A value that shifts numbers.
  """

pub protocol ModuleNamingTest.Shifter {
  @doc = """
    `number`, shifted.
    """

  fn shifted(shifter, number :: i64) -> i64

  @doc = """
    Every one of `numbers`, shifted.
    """

  fn all_shifted(shifter, numbers :: [i64]) -> [i64]
}

@doc = """
  `ModuleNamingTest.Shifter` for the dotted struct. Each closure captures the
  struct's amount: one is called where it is written, the other is passed to a
  function of another struct.
  """

pub impl ModuleNamingTest.Shifter for ModuleNamingTest.Shift.Amount {
  @doc = """
    `number` plus the struct's amount.
    """

  pub fn shifted(shift :: ModuleNamingTest.Shift.Amount, number :: i64) -> i64 {
    amount = shift.amount
    add = fn(value :: i64) -> i64 { value + amount }
    add(number)
  }

  @doc = """
    Every one of `numbers` plus the struct's amount.
    """

  pub fn all_shifted(shift :: ModuleNamingTest.Shift.Amount, numbers :: [i64]) -> [i64] {
    amount = shift.amount
    Enum.map(numbers, fn(value :: i64) -> i64 { value + amount })
  }
}

@doc = """
  `ModuleNamingTest.Label` for the dotted struct.
  """

pub impl ModuleNamingTest.Label for ModuleNamingTest.Pair.Left {
  @doc = """
    The dotted struct's label.
    """

  pub fn display_label(left :: ModuleNamingTest.Pair.Left) -> String {
    "dotted " <> left.name
  }
}

@doc = """
  `ModuleNamingTest.Label` for the underscored struct.
  """

pub impl ModuleNamingTest.Label for ModuleNamingTest.Pair_Left {
  @doc = """
    The underscored struct's label.
    """

  pub fn display_label(_left :: ModuleNamingTest.Pair_Left) -> String {
    "underscored"
  }
}

@doc = """
  The dotted protocol for the dotted struct.
  """

pub impl ModuleNamingTest.Wire.Stream for ModuleNamingTest.Pair.Left {
  @doc = """
    The dotted struct's name.
    """

  pub fn read(left :: ModuleNamingTest.Pair.Left) -> String {
    left.name
  }
}

@doc = """
  The underscored protocol for the underscored struct.
  """

pub impl ModuleNamingTest.Wire_Stream for ModuleNamingTest.Pair_Left {
  @doc = """
    The underscored struct's count.
    """

  pub fn count(left :: ModuleNamingTest.Pair_Left) -> i64 {
    left.count
  }
}

@doc = """
  The parametric protocol for every instantiation of the dotted parametric
  struct.
  """

pub impl ModuleNamingTest.Holder(value) for ModuleNamingTest.Box.Cell(value) {
  @doc = """
    The cell's item.
    """

  pub fn held(cell :: ModuleNamingTest.Box.Cell(value)) -> value {
    cell.item
  }
}

@doc = """
  A union without payloads whose name is how the name `ModuleNamingTest.Shade`
  ends.
  """

pub union Shade {
  Light,
  Dark
}

@doc = """
  A data struct whose name ends in `Shade`, the full name of a union.
  """

pub struct ModuleNamingTest.Shade {
  depth :: i64
}

@doc = """
  The next types have the names of the kinds of syntax that a macro can take.
  Only in the signature of a macro do these names mean that.
  """

pub struct Block {
  width :: i64 = 1
}

pub struct Pat {
  text :: String = "pat"
}

pub union Ident {
  Plain :: String,
  Quoted :: String
}

pub protocol Decl {
  fn weight(value) -> i64
}

pub impl Decl for Block {
  pub fn weight(block :: Block) -> i64 {
    block.width * 10
  }
}

pub struct ModuleNamingTest {
  use Zest.Case

  describe("a dotted struct and an underscored struct whose names flatten alike") {
    test("each keeps its own fields") {
      dotted = %ModuleNamingTest.Pair.Left{name: "west"}
      underscored = %ModuleNamingTest.Pair_Left{count: 3}
      assert(dotted.name == "west")
      assert(underscored.count == 3)
    }

    test("each boxes through its own vtable instance") {
      assert(label_of(%ModuleNamingTest.Pair.Left{name: "west"}) == "dotted west")
      assert(label_of(%ModuleNamingTest.Pair_Left{count: 3}) == "underscored")
    }
  }

  describe("a dotted protocol and an underscored protocol whose names flatten alike") {
    test("each dispatches through its own vtable") {
      assert(read_wire(%ModuleNamingTest.Pair.Left{name: "east"}) == "east")
      assert(count_wire(%ModuleNamingTest.Pair_Left{count: 9}) == 9)
    }
  }

  describe("a boxed parametric target declared as a dotted struct") {
    test("a parametric protocol's vtable instance reaches the specialized method in the defining struct's module") {
      assert(held_of(%ModuleNamingTest.Box.Cell(i64){item: 7}) == 7)
    }
  }

  describe("a capturing closure in a dotted struct") {
    test("is called where it is written") {
      assert(ModuleNamingTest.Shifter.shifted(%ModuleNamingTest.Shift.Amount{amount: 3}, 2) == 5)
    }

    test("is passed to a function of another struct") {
      shifted = ModuleNamingTest.Shifter.all_shifted(%ModuleNamingTest.Shift.Amount{amount: 3}, [2, 4])
      assert(List.head(shifted) == 5)
      assert(List.last(shifted) == 7)
    }
  }

  describe("a type that has the name of a kind of syntax") {
    test("picks the clause for its own values") {
      assert(syntax_word("hello") == "text")
      assert(syntax_word(%Block{}) == "block")
      assert(syntax_word(%Pat{}) == "pat")
      assert(syntax_word(Ident.Plain("x")) == "ident")
    }

    test("is what a function returns and what a list holds") {
      assert(block_of(3).width == 3)
      assert(ident_text(ident_of("name")) == "name")
      assert(List.last([block_of(4), block_of(5)]).width == 5)
    }

    test("can be a protocol") {
      assert(weight_of(block_of(6)) == 60)
    }

    test("is still a kind of syntax for a macro") {
      assert(syntax_kept(1 + 2) == 3)
    }
  }

  pub macro syntax_kept(expression :: Expr) -> Expr {
    quote {
      unquote(expression)
    }
  }

  fn syntax_word(_block :: Block) -> String {
    "block"
  }

  fn syntax_word(_ident :: Ident) -> String {
    "ident"
  }

  fn syntax_word(_pat :: Pat) -> String {
    "pat"
  }

  fn syntax_word(_text :: String) -> String {
    "text"
  }

  fn block_of(width :: i64) -> Block {
    %Block{width: width}
  }

  fn ident_of(text :: String) -> Ident {
    Ident.Quoted(text)
  }

  fn ident_text(ident :: Ident) -> String {
    case ident {
      Ident.Plain(text) -> text
      Ident.Quoted(text) -> text
    }
  }

  fn weight_of(value :: Decl) -> i64 {
    Decl.weight(value)
  }

  describe("a struct whose name ends in the full name of a union") {
    test("is what a function returns, by itself and in an Option") {
      assert(shade_of(3).depth == 3)
      assert(depth_of(shade_from(4)) == 4)
      assert(depth_of(shade_from(0)) == 0)
    }

    test("is what a list and a map hold") {
      assert(List.head([shade_of(5)]).depth == 5)
      assert(Map.get(%{wall: shade_of(6)}, :wall, shade_of(0)).depth == 6)
      shades = for depth <- [7, 8] { shade_of(depth) }
      assert(List.last(shades).depth == 8)
    }

    test("leaves the union to its own values") {
      shades = [Shade.Dark, Shade.Light]
      assert(List.head(shades) == Shade.Dark)
    }
  }

  fn shade_of(depth :: i64) -> ModuleNamingTest.Shade {
    %ModuleNamingTest.Shade{depth: depth}
  }

  fn shade_from(depth :: i64) -> Option(ModuleNamingTest.Shade) {
    if depth == 0 { Option.None } else { Option.Some(shade_of(depth)) }
  }

  fn depth_of(shade :: Option(ModuleNamingTest.Shade)) -> i64 {
    case shade {
      Option.Some(found) -> found.depth
      Option.None -> 0
    }
  }

  fn label_of(labeled :: ModuleNamingTest.Label) -> String {
    ModuleNamingTest.Label.display_label(labeled)
  }

  fn read_wire(stream :: ModuleNamingTest.Wire.Stream) -> String {
    ModuleNamingTest.Wire.Stream.read(stream)
  }

  fn count_wire(stream :: ModuleNamingTest.Wire_Stream) -> i64 {
    ModuleNamingTest.Wire_Stream.count(stream)
  }

  fn held_of(holder :: ModuleNamingTest.Holder(i64)) -> i64 {
    ModuleNamingTest.Holder.held(holder)
  }
}
