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
