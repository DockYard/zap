pub struct CatchBasinTest {
  use Zest.Case

  describe("catch basins") {
    test("matching value passes through for one") {
      assert(try_parse("one") == "1")
    }

    test("matching value passes through for two") {
      assert(try_parse("two") == "2")
    }

    test("unmatched value goes to handler") {
      assert(try_parse("nope") == "unmatched: nope")
    }

    test("another unmatched value goes to handler") {
      assert(try_parse("xyz") == "unmatched: xyz")
    }

    test("handler pattern matches on unmatched value") {
      assert(try_with_patterns("one") == "1")
      assert(try_with_patterns("bad") == "got bad")
      assert(try_with_patterns("xyz") == "unknown: xyz")
    }

    test("short-circuits multi-step pipes") {
      assert(try_pipeline("good") == "formatted: valid")
      assert(try_pipeline("bad") == "rejected: bad")
    }

    test("function handler receives unmatched value") {
      assert(try_fn_handler("one") == "1")
      assert(try_fn_handler("bad") == "error: bad")
    }

    test("function handler with extra args receives unmatched value") {
      assert(try_fn_handler_extra("one") == "1")
      assert(try_fn_handler_extra("nope") == "fallback: nope")
    }

    test("a step whose name has an underscore reaches its function") {
      assert(try_parse_word("one") == "1")
      assert(try_parse_word("nope") == "no word: nope")
    }

    test("a struct-qualified step reaches its function") {
      assert(try_qualified("good") == "valid!")
      assert(try_qualified("bad") == "rejected: bad")
    }

    test("a step leaving a defaulted argument out takes its default") {
      assert(try_defaulted("good") == "valid?")
      assert(try_defaulted("bad") == "rejected: bad")
    }

    test("a later step calling a local function reaches it") {
      assert(try_local_step("good") == "valid, locally")
      assert(try_local_step("bad") == "rejected: bad")
    }

    test("a dispatched step calling a local function reaches it or the basin") {
      assert(try_local_dispatch("one") == "1")
      assert(try_local_dispatch("nope") == "no local: nope")
    }

    test("a dispatched step returning a tuple yields it or the basin's value") {
      assert(try_tagged("one") == {:ok, 1})
      assert(try_tagged("nope") == {:error, 0})
    }

    test("a step's own argument fills the parameter after the piped value") {
      assert(try_pick_amount(10, 3) == 3)
    }

    test("a dispatched step succeeding with an empty list yields the empty list") {
      assert(List.length(try_listed("none")) == 0)
      assert(List.length(try_listed("one")) == 1)
      assert(List.length(try_listed("nope")) == 3)
    }

    test("a guarded step leaving a defaulted argument out takes its default or reaches the basin") {
      assert(try_scaled_positive(3) == 6)
      assert(try_scaled_positive(-1) == 0)
    }

    test("a step into a function holding a closure with a binary head keeps the closure's own match failure") {
      assert(List.length(path_list(["GET /a", "GET /b"])) == 2)
      assert(List.length(try_path_list(["GET /a", "GET /b"])) == 2)
      assert(List.length(try_path_list([])) == 1)
    }

    test("a step into a nil clause and a binary clause reaches the basin when the frame does not match") {
      assert(route(present_line("GET /index")) == "/index")
      assert(try_route(present_line("GET /home")) == "/home")
      assert(try_route(nil) == "none")
      assert(try_route(present_line("POST /")) == "not found")
    }
  }

  # Multi-clause function — only matches specific strings
  fn parse("one" :: String) -> String {
    "1"
  }

  fn parse("two" :: String) -> String {
    "2"
  }

  # Basic catch basin — unmatched value bound to variable
  fn try_parse(input :: String) -> String {
    input
    |> parse()
    ~> {
      val -> "unmatched: " <> val
    }
  }

  # Handler with pattern matching on the unmatched value
  fn try_with_patterns(input :: String) -> String {
    input
    |> parse()
    ~> {
      "bad" -> "got bad"
      other -> "unknown: " <> other
    }
  }

  # Multi-step pipe — validate only matches specific values
  fn validate("good" :: String) -> String {
    "valid"
  }

  fn validate("ok" :: String) -> String {
    "valid"
  }

  fn format_result(value :: String) -> String {
    "formatted: " <> value
  }

  fn try_pipeline(input :: String) -> String {
    input
    |> validate()
    |> format_result()
    ~> {
      val -> "rejected: " <> val
    }
  }

  # Function handler — unmatched value injected as first arg
  fn handle_error(val :: String) -> String {
    "error: " <> val
  }

  fn try_fn_handler(input :: String) -> String {
    input
    |> parse()
    ~> handle_error()
  }

  # Function handler with extra args
  fn fallback(val :: String, prefix :: String) -> String {
    prefix <> val
  }

  fn try_fn_handler_extra(input :: String) -> String {
    input
    |> parse()
    ~> fallback("fallback: ")
  }

  # Step names are resolved like ordinary calls: mangled, struct-qualified,
  # and through trailing defaults
  fn parse_word("one" :: String) -> String {
    "1"
  }

  fn parse_word("two" :: String) -> String {
    "2"
  }

  fn try_parse_word(input :: String) -> String {
    input
    |> parse_word()
    ~> {
      val -> "no word: " <> val
    }
  }

  pub fn add_bang(value :: String) -> String {
    value <> "!"
  }

  fn try_qualified(input :: String) -> String {
    input
    |> validate()
    |> CatchBasinTest.add_bang()
    ~> {
      val -> "rejected: " <> val
    }
  }

  fn add_suffix(value :: String, suffix :: String = "?") -> String {
    value <> suffix
  }

  fn try_defaulted(input :: String) -> String {
    input
    |> validate()
    |> add_suffix()
    ~> {
      val -> "rejected: " <> val
    }
  }

  fn try_local_step(input :: String) -> String {
    fn mark_local(value :: String) -> String {
      value <> ", locally"
    }

    input
    |> validate()
    |> mark_local()
    ~> {
      val -> "rejected: " <> val
    }
  }

  fn try_local_dispatch(input :: String) -> String {
    fn local_word("one" :: String) -> String {
      "1"
    }

    fn local_word("two" :: String) -> String {
      "2"
    }

    input
    |> local_word()
    ~> {
      val -> "no local: " <> val
    }
  }

  fn tag_word("one" :: String) -> {Atom, i64} {
    {:ok, 1}
  }

  fn tag_word("two" :: String) -> {Atom, i64} {
    {:ok, 2}
  }

  fn try_tagged(input :: String) -> {Atom, i64} {
    input
    |> tag_word()
    ~> {
      _ -> {:error, 0}
    }
  }

  fn list_word("none" :: String) -> [i64] {
    []
  }

  fn list_word("one" :: String) -> [i64] {
    [1]
  }

  fn try_listed(input :: String) -> [i64] {
    input
    |> list_word()
    ~> {
      _ -> [9, 9, 9]
    }
  }

  fn pick_amount(_value :: i64, amount :: i32 = 1) -> i32 {
    amount
  }

  fn try_pick_amount(input :: i64, amount :: i32) -> i32 {
    input
    |> validate_number()
    |> pick_amount(amount)
    ~> {
      _ -> 0
    }
  }

  fn validate_number(value :: i64) -> i64 if value > 0 {
    value
  }

  fn validate_number(_value :: i64) -> i64 if false {
    0
  }

  fn scaled_positive(value :: i64, factor :: i64 = 2) -> i64 if value > 0 {
    value * factor
  }

  fn try_scaled_positive(value :: i64) -> i64 {
    value
    |> scaled_positive()
    ~> {
      _ -> 0
    }
  }

  fn route(nil) -> String {
    "none"
  }

  fn route(<<"GET ", path::String>> :: String) -> String {
    path
  }

  fn present_line(line :: String) -> String | nil {
    line
  }

  fn try_route(line :: String | nil) -> String {
    line
    |> route()
    ~> {
      _ -> "not found"
    }
  }

  fn path_list(lines :: [String]) -> [String] if List.length(lines) > 0 {
    Enum.map(lines, fn(<<"GET ", path::String>> :: String) -> String { path })
  }

  fn try_path_list(lines :: [String]) -> [String] {
    lines
    |> path_list()
    ~> {
      _ -> ["none"]
    }
  }
}
