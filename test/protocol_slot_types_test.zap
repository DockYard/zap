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
