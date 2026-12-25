## A method with a `unique` receiver uses its protocol value up: it gives back
## the next state, or nothing. Whoever else has the value keeps it as it was.
## That holds wherever the value comes from: a call, a name, a branch, a struct
## or a pattern.

@doc = """
  Something that goes on step by step.
  """

pub protocol BoxOwnersTest.Ticker(value) {
  @doc = """
    The state behind this one.
    """

  fn advance(ticker :: unique BoxOwnersTest.Ticker(value)) -> BoxOwnersTest.Ticker(value)

  @doc = """
    What was counted so far, for the last time.
    """

  fn finish(ticker :: unique BoxOwnersTest.Ticker(value)) -> value

  @doc = """
    What the state shows.
    """

  fn reading(ticker :: BoxOwnersTest.Ticker(value)) -> value
}

@doc = """
  Counts down and remembers what it has seen.
  """

pub struct BoxOwnersTest.Countdown {
  remaining :: i64
  seen :: [i64]
}

@doc = """
  Ten times what remains, and how many numbers it has seen.
  """

pub impl BoxOwnersTest.Ticker(i64) for BoxOwnersTest.Countdown {
  pub fn advance(countdown :: unique BoxOwnersTest.Countdown) -> BoxOwnersTest.Countdown {
    %BoxOwnersTest.Countdown{remaining: countdown.remaining - 1, seen: List.push(countdown.seen, countdown.remaining)}
  }

  pub fn finish(countdown :: unique BoxOwnersTest.Countdown) -> i64 {
    countdown.remaining * 10 + List.length(countdown.seen)
  }

  pub fn reading(countdown :: BoxOwnersTest.Countdown) -> i64 {
    countdown.remaining * 10 + List.length(countdown.seen)
  }
}

@doc = """
  A ticker around another one.
  """

pub struct BoxOwnersTest.Around {
  inner :: BoxOwnersTest.Ticker(i64)
}

@doc = """
  Hands everything on.
  """

pub impl BoxOwnersTest.Ticker(i64) for BoxOwnersTest.Around {
  pub fn advance(around :: unique BoxOwnersTest.Around) -> BoxOwnersTest.Around {
    %BoxOwnersTest.Around{inner: BoxOwnersTest.Ticker.advance(around.inner)}
  }

  pub fn finish(around :: unique BoxOwnersTest.Around) -> i64 {
    BoxOwnersTest.Ticker.finish(around.inner)
  }

  pub fn reading(around :: BoxOwnersTest.Around) -> i64 {
    BoxOwnersTest.Ticker.reading(around.inner)
  }
}

@doc = """
  Something with coins in it. This protocol has no type parameter.
  """

pub protocol BoxOwnersTest.Purse {
  @doc = """
    All coins and one more, for the last time.
    """

  fn emptied(purse :: unique BoxOwnersTest.Purse) -> [i64]

  @doc = """
    How many coins there are.
    """

  fn size(purse :: BoxOwnersTest.Purse) -> i64
}

@doc = """
  A purse that is a list of coins.
  """

pub struct BoxOwnersTest.Wallet {
  coins :: [i64]
}

@doc = """
  Gives the list away that the wallet has.
  """

pub impl BoxOwnersTest.Purse for BoxOwnersTest.Wallet {
  pub fn emptied(wallet :: unique BoxOwnersTest.Wallet) -> [i64] {
    List.push(wallet.coins, 9)
  }

  pub fn size(wallet :: BoxOwnersTest.Wallet) -> i64 {
    List.length(wallet.coins)
  }
}

@doc = """
  A struct with a ticker beside something else.
  """

pub struct BoxOwnersTest.Pocket {
  ticker :: BoxOwnersTest.Ticker(i64)
  count :: i64
}

@doc = """
  A struct with a list of tickers.
  """

pub struct BoxOwnersTest.Row {
  tickers :: [BoxOwnersTest.Ticker(i64)]
}

@doc = """
  A struct with a closure that gives a list.
  """

pub struct BoxOwnersTest.Collector {
  collect :: fn(i64) -> [i64]
  count :: i64
}

@doc = """
  A struct with a closure beside something else.
  """

pub struct BoxOwnersTest.Button {
  action :: fn(i64) -> i64
  count :: i64
}

pub struct BoxOwnersTest {
  use Zest.Case

  describe("a protocol value that is used up stays what it was") {
    test("under another name") {
      assert(two_names(ticker(3)) == 2222)
      assert(two_names(wrapped(3)) == 2222)
    }

    test("for whoever gave it to a function that returned it") {
      assert(returned(ticker(3)) == 2231)
      assert(returned(wrapped(3)) == 2231)
    }

    test("when a function looked at it before") {
      assert(looked_at_before(ticker(3)) == 3122)
      assert(looked_at_before(wrapped(3)) == 3122)
    }

    test("in a list") {
      assert(from_a_list(ticker(3)) == 2222)
      assert(from_a_list(wrapped(3)) == 2222)
    }

    test("in a struct and in a copy of the struct") {
      assert(from_a_struct(ticker(3)) == 222231)
      assert(from_a_struct(wrapped(3)) == 222231)
    }

    test("in a tuple") {
      assert(from_a_tuple(ticker(3)) == 2222)
      assert(from_a_tuple(wrapped(3)) == 2222)
    }

    test("when it is finished instead of advanced") {
      assert(finished(ticker(3)) == 3131)
      assert(finished(wrapped(3)) == 3131)
    }

    test("when its protocol has no type parameter") {
      assert(emptied_beside(purse(1)) == 332)
    }
  }

  describe("a protocol value that a struct has stays there") {
    test("when a function returns it") {
      assert(returned_from_a_struct(ticker(3)) == 31317181)
      assert(returned_from_a_struct(wrapped(3)) == 31317181)
    }

    test("when an arm hands it on") {
      assert(chosen_from_a_struct(ticker(3)) == 31513171)
      assert(chosen_from_a_struct(wrapped(3)) == 31513171)
    }

    test("when the head of a function takes the struct apart") {
      assert(from_a_head(ticker(3)) == 31213171)
      assert(from_a_head(wrapped(3)) == 31213171)
    }

    test("when an arm takes the struct apart") {
      assert(from_an_arm(ticker(3)) == 31213171)
      assert(from_an_arm(wrapped(3)) == 31213171)
    }

    test("when another struct gets it, too") {
      assert(pressed([7, 8]) == 345)
    }
  }

  describe("a protocol value that a list has stays there") {
    test("when an arm takes the list apart") {
      assert(from_a_list_in_an_arm(ticker(3)) == 52221252)
      assert(from_a_list_in_an_arm(wrapped(3)) == 52221252)
    }

    test("when the head of a function takes the list apart") {
      assert(from_a_list_in_a_head(ticker(3)) == 52221252)
      assert(from_a_list_in_a_head(wrapped(3)) == 52221252)
    }

    test("when the list is in a struct") {
      assert(from_a_list_in_a_struct(ticker(3)) == 222231)
      assert(from_a_list_in_a_struct(wrapped(3)) == 222231)
    }
  }

  describe("a protocol value that a closure has stays there") {
    test("when the closure gives it back") {
      assert(given_back(ticker(3)) == 31513171)
      assert(given_back(wrapped(3)) == 31513171)
    }
  }

  describe("a struct with a closure") {
    test("comes out of a branch") {
      assert(collected_out_of_a_branch(1) == 3572)
      assert(collected_out_of_a_branch(2) == 2571)
      assert(collected_again(1) == 15722572)
      assert(collected_out_of_a_branch(3) == 3571)
    }
  }

  describe("a protocol value out of a branch") {
    test("is there as long as its name is") {
      assert(from_a_branch(ticker(3), 1) == 31713171)
      assert(from_a_branch(ticker(3), 2) == 21713171)
      assert(from_a_branch(wrapped(3), 1) == 31713171)
    }

    test("can be used up") {
      assert(stepped(if List.empty?([1]) { ticker(9) } else { ticker(3) }) == 22)
    }

    test("is the next state of one that a generic function gives") {
      assert(advanced_in_an_arm(ticker(3), 1) == 2231)
      assert(advanced_in_an_arm(ticker(3), 2) == 3131)
      assert(advanced_head(ticker(3)) == 2231)
    }
  }

  describe("a protocol value that nobody else has") {
    test("goes on from state to state") {
      assert(walked(ticker(9), 5) == 46)
      assert(walked(wrapped(9), 5) == 46)
    }
  }

  fn ticker(remaining :: i64) -> BoxOwnersTest.Ticker(i64) {
    %BoxOwnersTest.Countdown{remaining: remaining, seen: [remaining]}
  }

  fn wrapped(remaining :: i64) -> BoxOwnersTest.Ticker(i64) {
    %BoxOwnersTest.Around{inner: ticker(remaining)}
  }

  fn stepped(ticker :: unique BoxOwnersTest.Ticker(i64)) -> i64 {
    BoxOwnersTest.Ticker.reading(BoxOwnersTest.Ticker.advance(ticker))
  }

  fn same(ticker :: BoxOwnersTest.Ticker(i64)) -> BoxOwnersTest.Ticker(i64) {
    ticker
  }

  fn looked_at(ticker :: BoxOwnersTest.Ticker(i64)) -> i64 {
    BoxOwnersTest.Ticker.reading(ticker)
  }

  # New lists of the same size show whether one was freed that is still there.
  fn others() -> i64 {
    first = [9]
    second = [8]
    List.get(first, 0) - List.get(second, 0) - List.length(first)
  }

  fn two_names(first :: unique BoxOwnersTest.Ticker(i64)) -> i64 {
    second = first
    left = stepped(first)
    left * 100 + stepped(second) + others()
  }

  fn returned(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    second = same(first)
    left = stepped(second)
    left * 100 + BoxOwnersTest.Ticker.reading(first) + others()
  }

  fn looked_at_before(first :: unique BoxOwnersTest.Ticker(i64)) -> i64 {
    before = looked_at(first)
    before * 100 + stepped(first) + others()
  }

  fn from_a_list(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    tickers = [first, first]
    left = stepped(List.head(tickers))
    left * 100 + stepped(List.head(tickers)) + others()
  }

  fn advanced_in_an_arm(first :: BoxOwnersTest.Ticker(i64), way :: i64) -> i64 {
    chosen = case way {
      1 -> BoxOwnersTest.Ticker.advance(List.head([first]))
      _ -> first
    }
    BoxOwnersTest.Ticker.reading(chosen) * 100 + BoxOwnersTest.Ticker.reading(first) + others()
  }

  fn advanced_head(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    left = BoxOwnersTest.Ticker.reading(BoxOwnersTest.Ticker.advance(List.head([first])))
    left * 100 + BoxOwnersTest.Ticker.reading(first) + others()
  }

  fn from_a_struct(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    pocket = %BoxOwnersTest.Pocket{ticker: first, count: 1}
    copy = pocket
    left = stepped(pocket.ticker)
    right = stepped(copy.ticker)
    left * 10000 + right * 100 + BoxOwnersTest.Ticker.reading(first) + others()
  }

  fn from_a_tuple(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    pair = {first, 1}
    left = case pair { {again, _} -> stepped(again) }
    right = case pair { {again, _} -> stepped(again) }
    left * 100 + right + others()
  }

  fn finished(first :: unique BoxOwnersTest.Ticker(i64)) -> i64 {
    second = first
    left = BoxOwnersTest.Ticker.finish(first)
    left * 100 + BoxOwnersTest.Ticker.finish(second) + others()
  }

  fn purse(coin :: i64) -> BoxOwnersTest.Purse {
    %BoxOwnersTest.Wallet{coins: [coin, 5]}
  }

  fn emptied_beside(first :: unique BoxOwnersTest.Purse) -> i64 {
    second = first
    third = first
    left = List.length(BoxOwnersTest.Purse.emptied(first))
    right = List.length(BoxOwnersTest.Purse.emptied(second))
    left * 100 + right * 10 + BoxOwnersTest.Purse.size(third) + others()
  }

  fn inner(pocket :: BoxOwnersTest.Pocket) -> BoxOwnersTest.Ticker(i64) {
    pocket.ticker
  }

  fn inner_reading(pocket :: BoxOwnersTest.Pocket) -> i64 {
    BoxOwnersTest.Ticker.reading(inner(pocket))
  }

  # Here and below, a value that was given back too early makes room for the
  # tickers that follow.
  fn returned_from_a_struct(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    pocket = %BoxOwnersTest.Pocket{ticker: first, count: 1}
    left = inner_reading(pocket)
    one = ticker(7)
    two = ticker(8)
    right = BoxOwnersTest.Ticker.reading(pocket.ticker)
    left * 1000000 + right * 10000 + BoxOwnersTest.Ticker.reading(one) * 100 + BoxOwnersTest.Ticker.reading(two)
  }

  fn chosen(pocket :: BoxOwnersTest.Pocket, remaining :: i64) -> BoxOwnersTest.Ticker(i64) {
    case remaining {
      1 -> pocket.ticker
      _ -> ticker(remaining)
    }
  }

  fn chosen_reading(pocket :: BoxOwnersTest.Pocket, remaining :: i64) -> i64 {
    BoxOwnersTest.Ticker.reading(chosen(pocket, remaining))
  }

  fn chosen_from_a_struct(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    pocket = %BoxOwnersTest.Pocket{ticker: first, count: 1}
    left = chosen_reading(pocket, 1)
    right = chosen_reading(pocket, 5)
    one = ticker(7)
    left * 1000000 + right * 10000 + BoxOwnersTest.Ticker.reading(pocket.ticker) * 100 + BoxOwnersTest.Ticker.reading(one)
  }

  fn by_count(%BoxOwnersTest.Pocket{ticker: there, count: 1} :: BoxOwnersTest.Pocket) -> BoxOwnersTest.Ticker(i64) {
    there
  }

  fn by_count(%BoxOwnersTest.Pocket{ticker: _, count: count} :: BoxOwnersTest.Pocket) -> BoxOwnersTest.Ticker(i64) {
    ticker(count)
  }

  fn by_count_reading(pocket :: BoxOwnersTest.Pocket) -> i64 {
    BoxOwnersTest.Ticker.reading(by_count(pocket))
  }

  fn from_a_head(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    pocket = %BoxOwnersTest.Pocket{ticker: first, count: 1}
    left = by_count_reading(pocket)
    right = by_count_reading(%BoxOwnersTest.Pocket{ticker: first, count: 2})
    one = ticker(7)
    left * 1000000 + right * 10000 + BoxOwnersTest.Ticker.reading(pocket.ticker) * 100 + BoxOwnersTest.Ticker.reading(one)
  }

  fn in_an_arm(pocket :: BoxOwnersTest.Pocket) -> BoxOwnersTest.Ticker(i64) {
    case pocket {
      %BoxOwnersTest.Pocket{ticker: there, count: 1} -> there
      %BoxOwnersTest.Pocket{ticker: _, count: count} -> ticker(count)
    }
  }

  fn in_an_arm_reading(pocket :: BoxOwnersTest.Pocket) -> i64 {
    BoxOwnersTest.Ticker.reading(in_an_arm(pocket))
  }

  fn from_an_arm(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    pocket = %BoxOwnersTest.Pocket{ticker: first, count: 1}
    left = in_an_arm_reading(pocket)
    right = in_an_arm_reading(%BoxOwnersTest.Pocket{ticker: first, count: 2})
    one = ticker(7)
    left * 1000000 + right * 10000 + BoxOwnersTest.Ticker.reading(pocket.ticker) * 100 + BoxOwnersTest.Ticker.reading(one)
  }

  fn sum_in_an_arm(tickers :: [BoxOwnersTest.Ticker(i64)]) -> i64 {
    case tickers {
      [] -> 0
      [first | rest] -> BoxOwnersTest.Ticker.reading(first) + sum_in_an_arm(rest)
    }
  }

  fn both_in_an_arm(tickers :: [BoxOwnersTest.Ticker(i64)]) -> i64 {
    case tickers {
      [one, two] -> stepped(same(one)) * 100 + stepped(same(two))
      _ -> 0
    }
  }

  # The sum of 31 and 21, the states behind them, and the same sum again.
  fn from_a_list_in_an_arm(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    tickers = [first, ticker(2)]
    left = sum_in_an_arm(tickers)
    middle = both_in_an_arm(tickers)
    left * 1000000 + middle * 100 + sum_in_an_arm(tickers) + others()
  }

  fn sum_in_a_head([] :: [BoxOwnersTest.Ticker(i64)]) -> i64 {
    0
  }

  fn sum_in_a_head([first | rest] :: [BoxOwnersTest.Ticker(i64)]) -> i64 {
    BoxOwnersTest.Ticker.reading(first) + sum_in_a_head(rest)
  }

  fn both_in_a_head([one, two] :: [BoxOwnersTest.Ticker(i64)]) -> i64 {
    stepped(same(one)) * 100 + stepped(same(two))
  }

  fn both_in_a_head(_ :: [BoxOwnersTest.Ticker(i64)]) -> i64 {
    0
  }

  fn from_a_list_in_a_head(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    tickers = [first, ticker(2)]
    left = sum_in_a_head(tickers)
    middle = both_in_a_head(tickers)
    left * 1000000 + middle * 100 + sum_in_a_head(tickers) + others()
  }

  fn first_of_a_row(%BoxOwnersTest.Row{tickers: tickers} :: BoxOwnersTest.Row) -> i64 {
    case tickers {
      [first | _] -> stepped(same(first))
      _ -> 0
    }
  }

  fn from_a_list_in_a_struct(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    row = %BoxOwnersTest.Row{tickers: [first, ticker(5)]}
    left = first_of_a_row(row)
    right = first_of_a_row(row)
    left * 10000 + right * 100 + BoxOwnersTest.Ticker.reading(first) + others()
  }

  fn given_back(first :: BoxOwnersTest.Ticker(i64)) -> i64 {
    give = fn(remaining :: i64) -> BoxOwnersTest.Ticker(i64) {
      if remaining == 1 { first } else { ticker(remaining) }
    }
    left = BoxOwnersTest.Ticker.reading(give(1))
    right = BoxOwnersTest.Ticker.reading(give(5))
    one = ticker(7)
    left * 1000000 + right * 10000 + BoxOwnersTest.Ticker.reading(first) * 100 + BoxOwnersTest.Ticker.reading(one)
  }

  fn collector(seed :: i64) -> fn(i64) -> [i64] {
    items = [seed, 5]
    fn(number :: i64) -> [i64] { List.push(items, number) }
  }

  # The list that the closure gives for 7, as a number.
  fn collected(collect :: fn(i64) -> [i64]) -> i64 {
    case collect(7) {
      [first, second, third] -> first * 100 + second * 10 + third
      _ -> 0
    }
  }

  fn collected_out_of_a_branch(seed :: i64) -> i64 {
    first = collector(seed)
    chosen = if seed > 1 {
      %BoxOwnersTest.Collector{collect: first, count: 1}
    } else {
      %BoxOwnersTest.Collector{collect: collector(3), count: 2}
    }
    collected(chosen.collect) * 10 + chosen.count
  }

  fn collected_again(seed :: i64) -> i64 {
    first = %BoxOwnersTest.Collector{collect: collector(seed), count: 1}
    again = %BoxOwnersTest.Collector{collect: first.collect, count: first.count + 1}
    other = %BoxOwnersTest.Collector{collect: collector(2), count: 2}
    (collected(again.collect) * 10 + again.count) * 10000 + collected(other.collect) * 10 + other.count
  }

  fn adder(items :: [i64]) -> fn(i64) -> i64 {
    fn(number :: i64) -> i64 { number + List.length(items) }
  }

  fn press_a_copy(button :: BoxOwnersTest.Button, number :: i64) -> i64 {
    copy = %BoxOwnersTest.Button{action: button.action, count: 2}
    copy.action(number)
  }

  fn pressed(items :: [i64]) -> i64 {
    button = %BoxOwnersTest.Button{action: adder(items), count: 1}
    left = press_a_copy(button, 1)
    other = adder([1])
    middle = press_a_copy(button, 2)
    left * 100 + middle * 10 + other(4)
  }

  fn from_a_branch(first :: BoxOwnersTest.Ticker(i64), remaining :: i64) -> i64 {
    second = case remaining {
      1 -> first
      _ -> ticker(remaining)
    }
    one = ticker(7)
    left = BoxOwnersTest.Ticker.reading(second)
    left * 1000000 + BoxOwnersTest.Ticker.reading(one) * 10000 + BoxOwnersTest.Ticker.reading(first) * 100 + BoxOwnersTest.Ticker.reading(one)
  }

  fn walked(ticker :: unique BoxOwnersTest.Ticker(i64), times :: i64) -> i64 {
    if times == 0 {
      BoxOwnersTest.Ticker.finish(ticker)
    } else {
      walked(BoxOwnersTest.Ticker.advance(ticker), times - 1)
    }
  }
}
