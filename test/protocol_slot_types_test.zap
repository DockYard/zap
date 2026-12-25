@doc = """
  A call on a boxed value goes through a slot of the protocol's vtable. The
  slot's type, the function the slot points to and the call must name the same
  types for the method's parameters and result, however the method is reached:
  a protocol with or without type parameters, a target with or without type
  parameters, a receiver the method consumes, a boxed closure.
  """

pub struct ProtocolSlotTypesTest {
  use Zest.Case

  describe("a method that returns Nil, called on a boxed value") {
    test("a protocol without type parameters") {
      ProtocolSlotTypesTest.close(%SlotDoor{number: 7})
      assert(ProtocolSlotTypesTest.reported() == 7)
    }

    test("a protocol with a type parameter") {
      ProtocolSlotTypesTest.push(%SlotScale{factor: 3}, 4)
      assert(ProtocolSlotTypesTest.reported() == 12)
    }

    test("a target with a type parameter") {
      ProtocolSlotTypesTest.push(ProtocolSlotTypesTest.drawer(9), 4)
      assert(ProtocolSlotTypesTest.reported() == 9)
    }

    test("a method that consumes its receiver") {
      SlotSink.finish(ProtocolSlotTypesTest.scale(3))
      assert(ProtocolSlotTypesTest.reported() == 103)
    }

    test("the type parameter is Nil") {
      ProtocolSlotTypesTest.read(%SlotSilence{seconds: 5})
      assert(ProtocolSlotTypesTest.reported() == 5)
    }

    test("a closure") {
      offset = 5
      button = %SlotButton{on_press: fn(times :: i64) -> Nil { SlotReport.send(times + offset) }}
      button.on_press(3)
      assert(ProtocolSlotTypesTest.reported() == 8)
    }
  }

  # The type of the field stands before `i64 | nil` in the table of types, which
  # functions with a clause for nil look up.
  describe("a field for a boxed value or nil") {
    test("is empty by default, filled and emptied again") {
      assert(ProtocolSlotTypesTest.shelved(%SlotShelf{count: 3}) == 3)
      shelf = ProtocolSlotTypesTest.shelve(%SlotCable{pins: 2}, 4)
      assert(ProtocolSlotTypesTest.shelved(shelf) == 11)
      assert(ProtocolSlotTypesTest.shelved(ProtocolSlotTypesTest.emptied(shelf)) == 4)
      assert(ProtocolSlotTypesTest.shelved(shelf) == 11)
    }

    test("leaves a function with a clause for nil alone") {
      assert(ProtocolSlotTypesTest.or_zero(nil) == 0)
      assert(ProtocolSlotTypesTest.or_zero(6) == 6)
    }
  }

  describe("a value that functions pass in a form of its own, through a boxed value") {
    test("a union without payloads") {
      assert(ProtocolSlotTypesTest.flip(%SlotLamp{turns: 1}, SlotState.On) == SlotState.Off)
      assert(ProtocolSlotTypesTest.flip(%SlotLamp{turns: 2}, SlotState.On) == SlotState.On)
    }

    test("a union without payloads, for a type parameter") {
      assert(ProtocolSlotTypesTest.relay_state(%SlotRelay{hops: 1}, SlotState.On) == SlotState.On)
    }

    test("a recursive struct") {
      assert_no_leaks {
        chain = ProtocolSlotTypesTest.extend(%SlotForge{weight: 5}, SlotLink.make(3))
        assert(SlotLink.weight(chain) == 8)
        assert(SlotLink.weight(chain) == 8)
      }
    }

    test("a recursive struct, for a type parameter") {
      assert_no_leaks {
        assert(SlotLink.weight(ProtocolSlotTypesTest.relay_link(%SlotWire{length: 1}, SlotLink.make(4))) == 4)
      }
    }

    test("the empty tuple") {
      ProtocolSlotTypesTest.relay_empty(%SlotPulse{beats: 6}, {})
      assert(ProtocolSlotTypesTest.reported() == 6)
    }
  }

  describe("a method over a type that has to be resolved, called on a boxed value") {
    test("a value or nil") {
      assert(ProtocolSlotTypesTest.found_number(%SlotClerk{number: 5}, ProtocolSlotTypesTest.key(4)) == 9)
      assert(ProtocolSlotTypesTest.found_number(%SlotClerk{number: 5}, nil) == -1)
    }

    test("a list and a tuple with a parametric union in them") {
      marks = [Result(i64, String).Ok(7), Result(i64, String).Error("late")]
      assert(ProtocolSlotTypesTest.graded(%SlotClerk{number: 5}, marks) == 207)
    }

    test("a map to a parametric union") {
      assert(ProtocolSlotTypesTest.mark(ProtocolSlotTypesTest.filed(%SlotClerk{number: 5}, ProtocolSlotTypesTest.marks(7))) == 7)
    }

    test("a list by the name of its type") {
      assert(ProtocolSlotTypesTest.counted(%SlotClerk{number: 5}, [1, 2]) == 3)
    }

    test("an integer width of its own") {
      assert(ProtocolSlotTypesTest.masked(%SlotClerk{number: 5}, (7 :: u13)) == (7 :: u13))
    }

    test("an alias") {
      {left, right} = ProtocolSlotTypesTest.spanned(%SlotClerk{number: 5}, {3, 4})
      assert(left == 4)
      assert(right == 3)
    }

    test("a function as the result") {
      scale = ProtocolSlotTypesTest.scaled(%SlotClerk{number: 5})
      assert(scale(6) == 12)
    }
  }

  describe("a type argument that has to be resolved, of a boxed value's protocol") {
    test("a value or nil") {
      assert(ProtocolSlotTypesTest.relay_optional(%SlotRadio{channel: 1}, ProtocolSlotTypesTest.key(4)) == 4)
      assert(ProtocolSlotTypesTest.relay_optional(%SlotRadio{channel: 1}, nil) == -1)
    }

    test("a list of a parametric union") {
      marks = [Result(i64, String).Ok(7), Result(i64, String).Error("late")]
      assert(List.length(ProtocolSlotTypesTest.relay_marks(%SlotPost{stamps: 1}, marks)) == 2)
    }

    test("an integer width of its own") {
      assert(ProtocolSlotTypesTest.relay_bits(%SlotCable{pins: 1}, (7 :: u13)) == (7 :: u13))
    }

    test("an alias") {
      {left, right} = ProtocolSlotTypesTest.relay_span(%SlotBridge{lanes: 1}, {3, 4})
      assert(left == 3)
      assert(right == 4)
    }
  }

  fn close(closer :: SlotCloser) -> Nil {
    SlotCloser.close(closer)
  }

  fn push(sink :: SlotSink(i64), value :: i64) -> Nil {
    SlotSink.push(sink, value)
  }

  fn read(source :: SlotSource(Nil)) -> Nil {
    SlotSource.read(source)
  }

  fn scale(factor :: i64) -> SlotSink(i64) {
    %SlotScale{factor: factor}
  }

  fn drawer(size :: i64) -> SlotSink(i64) {
    %SlotDrawer(i64){last: 0, size: size}
  }

  fn flip(switch :: SlotSwitch, state :: SlotState) -> SlotState {
    SlotSwitch.flip(switch, state)
  }

  fn extend(smith :: SlotSmith, link :: SlotLink) -> SlotLink {
    SlotSmith.extend(smith, link)
  }

  fn relay_state(channel :: SlotChannel(SlotState), state :: SlotState) -> SlotState {
    SlotChannel.relay(channel, state)
  }

  fn relay_link(channel :: SlotChannel(SlotLink), link :: SlotLink) -> SlotLink {
    SlotChannel.relay(channel, link)
  }

  fn relay_empty(channel :: SlotChannel({}), empty :: {}) -> {} {
    SlotChannel.relay(channel, empty)
  }

  fn key(number :: i64) -> i64 | nil {
    number
  }

  fn found_number(desk :: SlotDesk, key :: i64 | nil) -> i64 {
    case SlotDesk.find(desk, key) {
      nil -> -1
      door -> door.number
    }
  }

  fn graded(desk :: SlotDesk, marks :: [Result(i64, String)]) -> i64 {
    {status, kept} = SlotDesk.grade(desk, marks)
    assert(status == :graded)
    List.length(kept) * 100 + ProtocolSlotTypesTest.mark(List.head(kept))
  }

  fn filed(desk :: SlotDesk, marks :: %{Atom -> Result(i64, String)}) -> Result(i64, String) {
    Map.get(SlotDesk.file(desk, marks), :first, Result(i64, String).Error("missing"))
  }

  fn marks(points :: i64) -> %{Atom -> Result(i64, String)} {
    %{first: Result(i64, String).Ok(points)}
  }

  fn mark(result :: Result(i64, String)) -> i64 {
    case result {
      Result.Ok(points) -> points
      Result.Error(_) -> -1
    }
  }

  fn counted(desk :: SlotDesk, numbers :: [i64]) -> i64 {
    List.length(SlotDesk.count(desk, numbers))
  }

  fn masked(desk :: SlotDesk, bits :: u13) -> u13 {
    SlotDesk.mask(desk, bits)
  }

  fn spanned(desk :: SlotDesk, ends :: {i64, i64}) -> {i64, i64} {
    SlotDesk.turn(desk, ends)
  }

  fn scaled(desk :: SlotDesk) -> fn(i64) -> i64 {
    SlotDesk.scale(desk)
  }

  fn relay_optional(channel :: SlotChannel(i64 | nil), value :: i64 | nil) -> i64 {
    case SlotChannel.relay(channel, value) {
      nil -> -1
      number -> number
    }
  }

  fn relay_marks(channel :: SlotChannel([Result(i64, String)]), marks :: [Result(i64, String)]) -> [Result(i64, String)] {
    SlotChannel.relay(channel, marks)
  }

  fn relay_bits(channel :: SlotChannel(u13), bits :: u13) -> u13 {
    SlotChannel.relay(channel, bits)
  }

  fn shelve(channel :: SlotChannel(u13), count :: i64) -> SlotShelf {
    %SlotShelf{channel: channel, count: count}
  }

  fn emptied(shelf :: SlotShelf) -> SlotShelf {
    %SlotShelf{shelf | channel: nil}
  }

  fn shelved(shelf :: SlotShelf) -> i64 {
    case shelf.channel {
      nil -> shelf.count
      channel -> if ProtocolSlotTypesTest.relay_bits(channel, (7 :: u13)) == (7 :: u13) { shelf.count + 7 } else { -1 }
    }
  }

  fn or_zero(nil) -> i64 {
    0
  }

  fn or_zero(number :: i64) -> i64 {
    number
  }

  fn relay_span(channel :: SlotChannel(SlotSpan), ends :: SlotSpan) -> SlotSpan {
    SlotChannel.relay(channel, ends)
  }

  fn reported() -> i64 {
    receive i64 {
      value -> value
      after 1000 -> -1
    }
  }
}

@doc = """
  How a method that returns nothing shows the test that it ran: it sends a
  number to the process the test runs in.
  """

pub struct SlotReport {
  @doc = """
    Sends `value` to the calling process.
    """

  pub fn send(value :: i64) -> Nil {
    _sent = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), value)
    nil
  }
}

pub protocol SlotCloser {
  fn close(closer) -> Nil
}

pub protocol SlotSink(member) {
  fn push(sink, value :: member) -> Nil
  fn finish(sink :: unique SlotSink(member)) -> Nil
}

pub protocol SlotSource(member) {
  fn read(source) -> member
}

pub protocol SlotSwitch {
  fn flip(switch, state :: SlotState) -> SlotState
}

pub protocol SlotSmith {
  fn extend(smith, link :: SlotLink) -> SlotLink
}

pub protocol SlotChannel(member) {
  fn relay(channel, value :: member) -> member
}

type SlotSpan = {i64, i64}

pub struct SlotShelf {
  channel :: SlotChannel(u13) | nil = nil
  count :: i64
}

pub protocol SlotDesk {
  fn find(desk, key :: i64 | nil) -> SlotDoor | nil
  fn grade(desk, marks :: [Result(i64, String)]) -> {Atom, [Result(i64, String)]}
  fn file(desk, marks :: %{Atom -> Result(i64, String)}) -> Map(Atom, Result(i64, String))
  fn count(desk, numbers :: List(i64)) -> List(i64)
  fn mask(desk, bits :: u13) -> u13
  fn turn(desk, ends :: SlotSpan) -> SlotSpan
  fn scale(desk) -> fn(i64) -> i64
}

pub union SlotState {
  On,
  Off
}

@doc = """
  A link of a chain: a struct that contains another one of itself, which
  functions pass by pointer.
  """

pub struct SlotLink {
  weight :: i64
  next :: SlotLink | nil

  @doc = """
    A chain of `count` links that weigh 1 each.
    """

  pub fn make(1 :: i64) -> SlotLink {
    %SlotLink{weight: 1, next: nil}
  }

  pub fn make(count :: i64) -> SlotLink {
    %SlotLink{weight: 1, next: SlotLink.make(count - 1)}
  }

  @doc = """
    What the links of a chain weigh together.
    """

  pub fn weight(nil) -> i64 {
    0
  }

  pub fn weight(link :: SlotLink) -> i64 {
    link.weight + SlotLink.weight(link.next)
  }
}

pub struct SlotLamp {
  turns :: i64
}

pub struct SlotForge {
  weight :: i64
}

pub struct SlotRelay {
  hops :: i64
}

pub struct SlotWire {
  length :: i64
}

pub struct SlotPulse {
  beats :: i64
}

pub struct SlotRadio {
  channel :: i64
}

pub struct SlotPost {
  stamps :: i64
}

pub struct SlotCable {
  pins :: i64
}

pub struct SlotBridge {
  lanes :: i64
}

pub struct SlotClerk {
  number :: i64
}

pub struct SlotDoor {
  number :: i64
}

pub struct SlotScale {
  factor :: i64
}

pub struct SlotDrawer(member) {
  last :: member
  size :: i64
}

pub struct SlotSilence {
  seconds :: i64
}

pub struct SlotButton {
  on_press :: fn(i64) -> Nil
}

pub impl SlotCloser for SlotDoor {
  pub fn close(door :: SlotDoor) -> Nil {
    SlotReport.send(door.number)
  }
}

pub impl SlotSink(i64) for SlotScale {
  pub fn push(scale :: SlotScale, value :: i64) -> Nil {
    SlotReport.send(scale.factor * value)
  }

  pub fn finish(scale :: unique SlotScale) -> Nil {
    SlotReport.send(scale.factor + 100)
  }
}

pub impl SlotSink(member) for SlotDrawer(member) {
  pub fn push(drawer :: SlotDrawer(member), _value :: member) -> Nil {
    SlotReport.send(drawer.size)
  }

  pub fn finish(drawer :: unique SlotDrawer(member)) -> Nil {
    SlotReport.send(drawer.size + 100)
  }
}

pub impl SlotSource(Nil) for SlotSilence {
  pub fn read(silence :: SlotSilence) -> Nil {
    SlotReport.send(silence.seconds)
  }
}

pub impl SlotSwitch for SlotLamp {
  pub fn flip(lamp :: SlotLamp, state :: SlotState) -> SlotState {
    case lamp.turns {
      1 -> SlotState.Off
      _ -> state
    }
  }
}

pub impl SlotSmith for SlotForge {
  pub fn extend(forge :: SlotForge, link :: SlotLink) -> SlotLink {
    %SlotLink{weight: forge.weight, next: link}
  }
}

pub impl SlotChannel(SlotState) for SlotRelay {
  pub fn relay(_relay :: SlotRelay, value :: SlotState) -> SlotState {
    value
  }
}

pub impl SlotChannel(SlotLink) for SlotWire {
  pub fn relay(_wire :: SlotWire, value :: SlotLink) -> SlotLink {
    value
  }
}

pub impl SlotChannel({}) for SlotPulse {
  pub fn relay(pulse :: SlotPulse, value :: {}) -> {} {
    SlotReport.send(pulse.beats)
    value
  }
}

pub impl SlotChannel(i64 | nil) for SlotRadio {
  pub fn relay(_radio :: SlotRadio, value :: i64 | nil) -> i64 | nil {
    value
  }
}

pub impl SlotChannel([Result(i64, String)]) for SlotPost {
  pub fn relay(_post :: SlotPost, value :: [Result(i64, String)]) -> [Result(i64, String)] {
    value
  }
}

pub impl SlotChannel(u13) for SlotCable {
  pub fn relay(_cable :: SlotCable, value :: u13) -> u13 {
    value
  }
}

pub impl SlotChannel(SlotSpan) for SlotBridge {
  pub fn relay(_bridge :: SlotBridge, value :: SlotSpan) -> SlotSpan {
    value
  }
}

pub impl SlotDesk for SlotClerk {
  pub fn find(clerk :: SlotClerk, key :: i64 | nil) -> SlotDoor | nil {
    case key {
      nil -> nil
      number -> %SlotDoor{number: clerk.number + number}
    }
  }

  pub fn grade(_clerk :: SlotClerk, marks :: [Result(i64, String)]) -> {Atom, [Result(i64, String)]} {
    {:graded, marks}
  }

  pub fn file(_clerk :: SlotClerk, marks :: %{Atom -> Result(i64, String)}) -> Map(Atom, Result(i64, String)) {
    marks
  }

  pub fn count(clerk :: SlotClerk, numbers :: List(i64)) -> List(i64) {
    [clerk.number | numbers]
  }

  pub fn mask(_clerk :: SlotClerk, bits :: u13) -> u13 {
    bits
  }

  pub fn turn(_clerk :: SlotClerk, ends :: SlotSpan) -> SlotSpan {
    {left, right} = ends
    {right, left}
  }

  pub fn scale(_clerk :: SlotClerk) -> fn(i64) -> i64 {
    fn(number :: i64) -> i64 { number * 2 }
  }
}
