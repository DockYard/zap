pub protocol BoundedTally(member) {
  fn describe(tally :: BoundedTally(member), item :: member) -> String
}

pub struct BoundedCounter(member) {
  seed :: member
}

pub impl BoundedTally(member) for BoundedCounter(member) {
  pub fn describe(_tally :: BoundedCounter(member), _item :: member) -> String where member :: Integer {
    "integer"
  }

  pub fn describe(_tally :: BoundedCounter(member), _item :: member) -> String where member :: Float {
    "float"
  }
}

pub struct BoundedMeters {
  value :: i64
}

pub impl Comparator for BoundedMeters {
  pub fn ==(_left :: BoundedMeters, _right :: count) -> Bool where count :: Integer {
    true
  }

  pub fn ==(left :: BoundedMeters, right :: BoundedMeters) -> Bool {
    left.value == right.value
  }

  pub fn !=(left :: BoundedMeters, right :: BoundedMeters) -> Bool {
    left.value != right.value
  }

  pub fn <(left :: BoundedMeters, right :: BoundedMeters) -> Bool {
    left.value < right.value
  }

  pub fn >(left :: BoundedMeters, right :: BoundedMeters) -> Bool {
    left.value > right.value
  }

  pub fn <=(left :: BoundedMeters, right :: BoundedMeters) -> Bool {
    left.value <= right.value
  }

  pub fn >=(left :: BoundedMeters, right :: BoundedMeters) -> Bool {
    left.value >= right.value
  }
}

pub struct BoundedTypeVariableTest {
  use Zest.Case
  import BoundedTypeVariableTest.Overloads, only: [label: 1]

  describe("where bounds on type variables") {
    test("a bounded generic function runs at each integer width it is called with") {
      assert(identity_i64(41) == 41)
      assert(identity_u8(200) == 200)
      assert(identity_i16(-300) == -300)
    }

    test("a bounded generic body computes at the bound width") {
      assert(double_u8(100) == 200)
      assert(double_i32(-21) == -42)
    }

    test("a bounded clause beside a concrete clause resolves by argument type") {
      assert(kind_of_i64(1) == "exact i64")
      assert(kind_of_u8(1) == "any integer")
    }

    test("a bounded generic caller relays its own bounded variable") {
      assert(relay_u16(65535) == 65535)
    }

    test("the checker and the code generator select the same clause for a discarded bounded parameter") {
      assert(show_float(1.5) == "float")
      assert(show_integer(7) == "integer")
    }

    test("a relayed bounded variable selects the clause whose bound it carries") {
      assert(route_u8(3) == "integer route")
    }

    test("a struct-qualified call into a mixed family runs the clause the checker selected") {
      assert(qualified_show_float(1.5) == "float")
      assert(qualified_show_integer(7) == "integer")
    }

    test("an imported bare call into a mixed family runs the clause the checker selected") {
      assert(imported_label_float(1.5) == "float label")
      assert(imported_label_integer(7) == "integer label")
    }

    test("clauses told apart only by their bounds stay distinct") {
      assert(BoundedTypeVariableTest.Overloads.describe_bare(2.5) == "float")
      assert(qualified_describe_float(2.5) == "float")
      assert(qualified_describe_integer(3) == "integer")
    }

    test("a call through a function reference runs the clause the checker selected") {
      assert(referenced_show_float(1.5) == "float")
      assert(referenced_weigh_float(1.5) == "float")
    }

    test("a bounded caller keeps the clause the checker selected for its variable") {
      assert(relay_kind(5) == "any integer")
    }

    test("a bounded clause of a mixed family specializes the generic calls in its body") {
      assert(grow_u8(21) == 42)
      assert(grow_f64(2.5) == 2.5)
    }

    test("a guard chooses among clauses that declare the same bounds") {
      assert(BoundedTypeVariableTest.Overloads.sign_of(3) == "positive")
      assert(BoundedTypeVariableTest.Overloads.sign_of(-3) == "not positive")
      assert(BoundedTypeVariableTest.Overloads.sign_of_small(-8) == "not positive")
    }

    test("a call through a protocol runs the clause whose bound the argument satisfies") {
      assert(describe_float(2.5) == "float")
      assert(describe_integer(3) == "integer")
    }

    test("an operator reaches a bounded clause of a user impl only for a type its bound admits") {
      meters = %BoundedMeters{value: 5}
      assert(meters == 5)
      assert(meters == %BoundedMeters{value: 5})
      assert(meters != %BoundedMeters{value: 6})
    }
  }

  fn same(value :: width) -> width where width :: Integer {
    value
  }

  fn double(value :: width) -> width where width :: Integer {
    value + value
  }

  fn relay(value :: inner) -> inner where inner :: Integer {
    same(value)
  }

  fn show(_value :: width) -> String where width :: Integer {
    "integer"
  }

  fn show(_value :: f64) -> String {
    "float"
  }

  fn show_float(value :: f32) -> String {
    show(value)
  }

  fn show_integer(value :: u8) -> String {
    show(value)
  }

  fn route(_value :: fraction) -> String where fraction :: Float {
    "float route"
  }

  fn route(_value :: whole) -> String where whole :: Integer {
    "integer route"
  }

  fn relay_route(value :: inner) -> String where inner :: Integer {
    route(value)
  }

  fn route_u8(value :: u8) -> String {
    relay_route(value)
  }

  fn kind(_value :: i64) -> String {
    "exact i64"
  }

  fn kind(_value :: width) -> String where width :: Integer {
    "any integer"
  }

  fn identity_i64(value :: i64) -> i64 {
    same(value)
  }

  fn identity_u8(value :: u8) -> u8 {
    same(value)
  }

  fn identity_i16(value :: i16) -> i16 {
    same(value)
  }

  fn double_u8(value :: u8) -> u8 {
    double(value)
  }

  fn double_i32(value :: i32) -> i32 {
    double(value)
  }

  fn kind_of_i64(value :: i64) -> String {
    kind(value)
  }

  fn kind_of_u8(value :: u8) -> String {
    kind(value)
  }

  fn relay_u16(value :: u16) -> u16 {
    relay(value)
  }

  fn relay_kind(value :: i64) -> String {
    relay_to_kind(value)
  }

  fn relay_to_kind(value :: inner) -> String where inner :: Integer {
    kind(value)
  }

  fn qualified_show_float(value :: f32) -> String {
    BoundedTypeVariableTest.Overloads.show(value)
  }

  fn qualified_show_integer(value :: u8) -> String {
    BoundedTypeVariableTest.Overloads.show(value)
  }

  fn imported_label_float(value :: f32) -> String {
    label(value)
  }

  fn imported_label_integer(value :: u8) -> String {
    label(value)
  }

  fn qualified_describe_float(value :: f64) -> String {
    BoundedTypeVariableTest.Overloads.describe(value)
  }

  fn qualified_describe_integer(value :: u16) -> String {
    BoundedTypeVariableTest.Overloads.describe(value)
  }

  fn referenced_show_float(value :: f32) -> String {
    &BoundedTypeVariableTest.Overloads.show/1(value)
  }

  fn referenced_weigh_float(value :: f32) -> String {
    &BoundedTypeVariableTest.Overloads.weigh/1(value)
  }

  fn grow_u8(value :: u8) -> u8 {
    BoundedTypeVariableTest.Overloads.grow(value)
  }

  fn grow_f64(value :: f64) -> f64 {
    BoundedTypeVariableTest.Overloads.grow(value)
  }

  fn describe_float(value :: f64) -> String {
    describe_through(%BoundedCounter(f64){seed: value}, value)
  }

  fn describe_integer(value :: i64) -> String {
    describe_through(%BoundedCounter(i64){seed: value}, value)
  }

  fn describe_through(tally :: BoundedTally(member), item :: member) -> String {
    BoundedTally.describe(tally, item)
  }
}
