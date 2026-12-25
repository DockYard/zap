## A method with a `unique` receiver uses its protocol value up: it gives back
## the next state, or nothing. Whoever else has the value keeps it as it was.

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
  A struct with a ticker beside something else.
  """

pub struct BoxOwnersTest.Pocket {
  ticker :: BoxOwnersTest.Ticker(i64)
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

  fn walked(ticker :: unique BoxOwnersTest.Ticker(i64), times :: i64) -> i64 {
    if times == 0 {
      BoxOwnersTest.Ticker.finish(ticker)
    } else {
      walked(BoxOwnersTest.Ticker.advance(ticker), times - 1)
    }
  }
}
