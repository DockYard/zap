@doc = """
  Syntax that goes through a macro is the syntax that comes out of it.

  A macro is handed its caller's program as data, and the program goes on
  from what it hands back. The body of a `test` is the argument of a macro
  as well, so most tests here need nothing more than the syntax they are
  about. The others send it through a template with `through`, or through a
  macro that runs with `evaluated`.
  """

@code Z7461
pub error MacroSyntaxTest.FirstFault {}

@code Z7462
pub error MacroSyntaxTest.SecondFault {
  number :: i64 = 0
}

pub struct MacroSyntaxTest.Imported {
  pub fn thousandfold(value :: i64) -> i64 { value * 1000 }
}

pub struct MacroSyntaxTest.Generated {
  @doc = """
    Declarations that lose their meaning when a part of them is dropped.
    """

  pub macro __using__(_options :: Expr) -> Expr {
    quote {
      pub fn greet(name :: String = "you") -> String { "hello " <> name }

      pub fn same(value :: anything) -> anything { value }

      pub fn size(value :: i64) -> String if value > 100 { "large" }

      pub fn size(_value :: i64) -> String { "small" }
    }
  }
}

pub struct MacroSyntaxTest.Marked {
  @doc = """
    A hook that adds a function to the struct that uses it.
    """

  pub macro __using__(_options :: Expr) -> Expr {
    struct_register_attribute(:before_compile)
    struct_put_attribute(:before_compile, "MacroSyntaxTest.Marked")
    quote { @marked = true }
  }

  pub macro __before_compile__(_env :: Expr) -> Decl {
    quote {
      pub fn marked?() -> Bool { true }
    }
  }
}

pub struct MacroSyntaxTest.Slot(held) {
  use MacroSyntaxTest.Marked

  value :: held
}

pub struct MacroSyntaxTest {
  use Zest.Case
  use MacroSyntaxTest.Generated

  # -- The macros the tests use ------------------------------------------

  pub macro through(expression :: Expr) -> Expr {
    quote { unquote(expression) }
  }

  pub macro evaluated(expression :: Expr) -> Expr {
    kept = expression
    quote { unquote(kept) }
  }

  pub macro over?(value :: Expr, limit :: Expr) -> Expr {
    quote {
      case unquote(value) {
        number if number > unquote(limit) -> true
        _ -> false
      }
    }
  }

  pub macro rescued(body :: Expr) -> Expr {
    quote {
      try { unquote(body) } rescue {
        _fault :: MacroSyntaxTest.FirstFault -> "first"
        fault :: MacroSyntaxTest.SecondFault -> "second " <> Integer.to_string(fault.number)
      }
    }
  }

  pub macro found_or(result :: Expr, limit :: Expr) -> Expr {
    quote {
      with {:ok, value} <- unquote(result) {
        value
      } else {
        {:error, code} if code > unquote(limit) -> code
        _ -> 0
      }
    }
  }

  pub macro named_or(name :: Expr, expected :: Expr) -> Expr {
    quote {
      unquote(name)
      |> MacroSyntaxTest.known()
      ~> {
        text if text == unquote(expected) -> "guarded"
        _ -> "fallback"
      }
    }
  }

  pub macro received(expected :: Expr) -> Expr {
    quote {
      receive i64 {
        number if number == unquote(expected) -> "expected"
        _ -> "another"
      }
    }
  }

  pub macro with_entry(map :: Expr, value :: Expr) -> Expr {
    quote {
      entries = unquote(map)
      %{entries | second: unquote(value)}
    }
  }

  pub macro joined(first :: Expr, rest :: Expr) -> Expr {
    quote { [unquote(first) | unquote(rest)] }
  }

  # Everything but the quotes in this one happens while the macro runs.
  pub macro size_class(size :: Integer) -> Expr {
    outer = "outer"
    class = case size {
      outer :: i64 if outer > 100 -> "large"
      small if small in [1, 2, 3] -> "small"
      _ -> outer
    }
    quote { unquote(class) }
  }

  pub macro compared_to_ten(value :: Integer) -> Expr {
    word = cond {
      value > 10 -> "more"
      value == 10 -> "equal"
      true -> "less"
    }
    quote { unquote(word) }
  }

  pub macro compile_time_containers() -> Expr {
    sizes = %{first: 1, second: 2}
    updated = %{sizes | second: 20, third: 3}
    longer = [0 | [1, 2]]
    quote { {unquote(updated), unquote(longer)} }
  }

  pub macro declared() -> Expr {
    quote {
      fn answer() -> i64 { 40 + 2 }
    }
  }

  pub macro declared_by_running() -> Expr {
    declaration = quote {
      fn answer() -> i64 { 40 + 2 }
    }
    quote { unquote(declaration) }
  }

  pub macro assigned(value :: Expr) -> Expr {
    quote { kept = unquote(value) }
  }

  pub macro assigned_by_running(value :: Expr) -> Expr {
    assignment = quote { kept = unquote(value) }
    quote { unquote(assignment) }
  }

  # -- Arms ---------------------------------------------------------------

  describe("the arms of a case") {
    test("a guard decides in the argument of a macro") {
      labels = for count <- [5, 15, 25] {
        case count {
          count if count > 20 -> "twenties"
          count if count > 10 and count < 20 -> "teens"
          _ -> "ones"
        }
      }
      assert(labels == ["ones", "teens", "twenties"])
      assert(ten?(10))
      reject(ten?(11))
    }

    test("a guard decides in a template") {
      assert(over?(30, 10))
      reject(over?(3, 10))
    }

    test("a guard may call a macro") {
      label = case 7 {
        number if through(number > 10) -> "over"
        _ -> "within"
      }
      assert(label == "within")
    }
  }

  fn ten?(value :: i64) -> Bool {
    through(case value {
      count if count == 10 -> true
      _ -> false
    })
  }

  describe("the guard of a function") {
    test("it may call a macro") {
      assert(grade(11) == "over")
      assert(grade(9) == "within")
    }
  }

  fn grade(value :: i64) -> String if through(value > 10) { "over" }

  fn grade(_value :: i64) -> String { "within" }

  describe("the arms of an error pipe") {
    test("a guard decides") {
      answers = for name <- ["known", "a", "b"] {
        name
        |> MacroSyntaxTest.known()
        ~> {
          text if text == "a" -> "guarded"
          _ -> "fallback"
        }
      }
      assert(answers == ["step", "guarded", "fallback"])
    }

    test("a guard decides in a template") {
      assert(named_or("known", "a") == "step")
      assert(named_or("a", "a") == "guarded")
      assert(named_or("b", "a") == "fallback")
    }
  }

  pub fn known("known" :: String) -> String { "step" }

  describe("the arms of a rescue") {
    test("the type decides in the argument of a macro") {
      caught = try { MacroSyntaxTest.fail(2, 5) } rescue {
        _fault :: MacroSyntaxTest.FirstFault -> "first"
        fault :: MacroSyntaxTest.SecondFault -> "second " <> Integer.to_string(fault.number)
      }
      assert(caught == "second 5")
    }

    test("the type decides in a template") {
      assert(rescued(MacroSyntaxTest.fail(1, 0)) == "first")
      assert(rescued(MacroSyntaxTest.fail(2, 7)) == "second 7")
      assert(rescued(MacroSyntaxTest.fail(0, 0)) == "nothing failed")
    }
  }

  pub fn fail(kind :: i64, number :: i64) -> String {
    case kind {
      1 -> raise %MacroSyntaxTest.FirstFault{message: "first"}
      2 -> raise %MacroSyntaxTest.SecondFault{message: "second", number: number}
      _ -> "nothing failed"
    }
  }

  describe("the arms of a receive") {
    test("a guard decides") {
      assert(sent(1) == "one")
      assert(sent(2) == "another")
      assert(nothing_sent() == "nothing came")
    }

    test("a guard decides in a template") {
      assert(sent_to_template(3) == "expected")
      assert(sent_to_template(4) == "another")
    }
  }

  fn sent(message :: i64) -> String {
    _sent = Process.send(Pid.erase(Process.self()), message)
    through(receive i64 {
      number if number == 1 -> "one"
      _ -> "another"
    })
  }

  fn sent_to_template(message :: i64) -> String {
    _sent = Process.send(Pid.erase(Process.self()), message)
    received(3)
  }

  fn nothing_sent() -> String {
    through(receive i64 {
      _ -> "something came"
      after 0 -> "nothing came"
    })
  }

  describe("the arms of a cond") {
    test("they are all there in the argument of a macro") {
      size = 7
      label = cond {
        size > 10 -> "large"
        size > 5 -> "medium"
        true -> "small"
      }
      assert(label == "medium")
      assert(sized(1) == "small")
      assert(sized(70) == "large")
    }
  }

  fn sized(size :: i64) -> String {
    through(cond {
      size > 10 -> "large"
      size > 5 -> "medium"
      true -> "small"
    })
  }

  describe("a with") {
    test("it goes through the argument of a macro") {
      answer = with {:ok, left} <- {:ok, 1},
                    right :: i64 <- left + 1 {
        left * 10 + right
      } else {
        _ -> 0
      }
      assert(answer == 12)
    }

    test("a guard decides in its else") {
      answers = for code <- [5, 500] {
        with {:ok, value} <- {:error, code} {
          value
        } else {
          {:error, large} if large > 100 -> large
          _ -> 0
        }
      }
      assert(answers == [0, 500])
    }

    test("a guard decides in its else in a template") {
      assert(found_or({:ok, 5}, 100) == 5)
      assert(found_or({:error, 5}, 100) == 0)
      assert(found_or({:error, 500}, 100) == 500)
    }
  }

  # -- Containers ---------------------------------------------------------

  describe("a map update") {
    test("it keeps the entries of the map in the argument of a macro") {
      scores = %{first: 1, second: 2}
      updated = %{scores | second: 5}
      assert(Map.size(updated) == 2)
      assert(Map.get(updated, :first, 0) == 1)
      assert(Map.get(updated, :second, 0) == 5)
    }

    test("it keeps them in a template") {
      updated = with_entry(%{first: 1, second: 2}, 7)
      assert(Map.get(updated, :first, 0) == 1)
      assert(Map.get(updated, :second, 0) == 7)
    }
  }

  describe("a list with a head and a tail") {
    test("it goes through the argument of a macro") {
      rest = [2, 3]
      assert([1 | rest] == [1, 2, 3])
      assert([0 | [1 | rest]] == [0, 1, 2, 3])
    }

    test("it goes through a template") {
      assert(joined(1, [2, 3]) == [1, 2, 3])
    }

    test("a function of the name `cons` is something else") {
      assert(cons(4, 2) == 42)
    }
  }

  fn cons(first :: i64, second :: i64) -> i64 { first * 10 + second }

  describe("a list of one element") {
    test("it stays a list in a macro that runs") {
      single = 7
      assert(evaluated([single]) == [7])
      assert(List.length(evaluated([[1, 2, 3]])) == 1)
    }
  }

  # -- Names that data gives a meaning of its own --------------------------

  describe("a call of a function with the name of a form") {
    test("it is a call") {
      assert(try_rescue(1, 2) == 3)
      assert(with(3, 4) == 12)
    }
  }

  fn try_rescue(first :: i64, second :: i64) -> i64 { first + second }

  fn with(first :: i64, second :: i64) -> i64 { first * second }

  # -- Declarations among statements --------------------------------------

  describe("a declaration among the statements of an argument") {
    test("a function is declared and not called") {
      assert(declared(21) == 42)
    }

    test("an import brings its names") {
      import MacroSyntaxTest.Imported, only: [thousandfold: 1]
      assert(thousandfold(2) == 2000)
    }

    test("a function belongs to its block") {
      assert(block_functions(5) == {6, 500, 105})
    }
  }

  fn declared(value :: i64) -> i64 {
    through() {
      fn scaled(factor :: i64) -> i64 { value * factor }
      fn never() -> i64 { if value > 0 { panic("nobody calls this") } else { value } }
      scaled(2)
    }
  }

  fn block_functions(value :: i64) -> {i64, i64, i64} {
    first = through() {
      fn changed(number :: i64) -> i64 { number + 1 }
      changed(value)
    }
    second = through() {
      fn changed(number :: i64) -> i64 { number * 100 }
      changed(value)
    }
    {first, second, changed(value)}
  }

  fn changed(number :: i64) -> i64 { number + 100 }

  describe("a declaration in a template") {
    test("a parameter keeps its default") {
      assert(greet() == "hello you")
      assert(greet("me") == "hello me")
    }

    test("a type variable stays one") {
      assert(same(5) == 5)
      assert(same("text") == "text")
    }

    test("the guard of a function decides") {
      assert(size(500) == "large")
      assert(size(5) == "small")
    }

    test("a hook leaves the type parameters of its struct alone") {
      number = %MacroSyntaxTest.Slot(i64){value: 5}
      text = %MacroSyntaxTest.Slot(String){value: "five"}
      assert(number.value == 5)
      assert(text.value == "five")
      assert(MacroSyntaxTest.Slot.marked?())
    }
  }

  describe("a template of one statement") {
    # It means the same when the macro runs and hands it over.
    test("a function is declared and called") {
      assert(declared() == 42)
      assert(declared_by_running() == 42)
    }

    test("an assignment is the macro's own") {
      kept = 1
      assigned(7)
      assigned_by_running(7)
      assert(kept == 1)
    }
  }

  # -- Types and closures --------------------------------------------------

  describe("the types in an argument") {
    test("the variable of a for keeps its type") {
      doubled = for value :: i64 <- [1, 2, 3] { value * 2 }
      assert(doubled == [2, 4, 6])
    }

    test("a variant in a pattern keeps its type arguments") {
      wrapped = Option(i64).Some(7)
      found = case wrapped {
        Option(i64).Some(value) -> value
        Option(i64).None -> 0
      }
      assert(found == 7)
    }

    test("a closure keeps its parameters, its guard and its body") {
      folded = Enum.reduce([1, 2, 3], 0, fn(sum :: i64, value :: i64) -> i64 if value > 0 {
        next = sum + value
        next
      })
      assert(folded == 6)
    }
  }

  # -- Macros that run -----------------------------------------------------

  describe("a macro that runs") {
    test("the guard of an arm decides") {
      assert(size_class(500) == "large")
      assert(size_class(2) == "small")
    }

    test("an arm that is not taken binds nothing") {
      assert(size_class(50) == "outer")
    }

    test("the arms of a cond decide") {
      assert(compared_to_ten(50) == "more")
      assert(compared_to_ten(10) == "equal")
      assert(compared_to_ten(5) == "less")
    }

    test("a map update and a list with a head and a tail are built") {
      {sizes, longer} = compile_time_containers()
      assert(Map.size(sizes) == 3)
      assert(Map.get(sizes, :first, 0) == 1)
      assert(Map.get(sizes, :second, 0) == 20)
      assert(Map.get(sizes, :third, 0) == 3)
      assert(longer == [0, 1, 2])
    }
  }
}
