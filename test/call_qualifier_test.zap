## A call names a struct by its full name. `Crate` is also how the name
## `CallQualifierTest.Crate` ends, and a call on a `Crate` used to look for the
## functions of whichever of the two was declared first.

@doc = """
  A value that is shipped.
  """

pub protocol CallQualifierTest.Cargo {
  @doc = """
    Where the cargo comes from.
    """

  fn origin(cargo) -> String

  @doc = """
    The cargo's weight with `packing` added.
    """

  fn weight(cargo, packing :: i64) -> i64
}

@doc = """
  A crate whose name ends in `Crate`, the full name of another struct.
  """

pub struct CallQualifierTest.Crate(item) {
  contents :: item

  @doc = """
    The name of the struct that this function belongs to.
    """

  pub fn maker(_cargo :: cargo) -> String {
    "CallQualifierTest.Crate"
  }
}

@doc = """
  A crate on its own.
  """

pub struct Crate(item) {
  contents :: item

  @doc = """
    The name of the struct that this function belongs to.
    """

  pub fn maker(_cargo :: cargo) -> String {
    "Crate"
  }
}

@doc = """
  A list whose name ends in `Packing_List`, the full name of another struct.
  """

pub struct CallQualifierTest.Packing_List(item) {
  first :: item
}

@doc = """
  A packing list on its own.
  """

pub struct Packing_List(item) {
  first :: item
}

@doc = """
  `CallQualifierTest.Cargo` for the crate with the longer name.
  """

pub impl CallQualifierTest.Cargo for CallQualifierTest.Crate(item) {
  @doc = """
    The struct's name.
    """

  pub fn origin(_crate :: CallQualifierTest.Crate(item)) -> String {
    "CallQualifierTest.Crate"
  }

  @doc = """
    A hundred and the packing.
    """

  pub fn weight(_crate :: CallQualifierTest.Crate(item), packing :: i64) -> i64 {
    100 + packing
  }
}

@doc = """
  `CallQualifierTest.Cargo` for the crate on its own.
  """

pub impl CallQualifierTest.Cargo for Crate(item) {
  @doc = """
    The struct's name.
    """

  pub fn origin(_crate :: Crate(item)) -> String {
    "Crate"
  }

  @doc = """
    Ten and the packing.
    """

  pub fn weight(_crate :: Crate(item), packing :: i64) -> i64 {
    10 + packing
  }
}

@doc = """
  `CallQualifierTest.Cargo` for the list with the longer name.
  """

pub impl CallQualifierTest.Cargo for CallQualifierTest.Packing_List(item) {
  @doc = """
    The struct's name.
    """

  pub fn origin(_list :: CallQualifierTest.Packing_List(item)) -> String {
    "CallQualifierTest.Packing_List"
  }

  @doc = """
    Two and the packing.
    """

  pub fn weight(_list :: CallQualifierTest.Packing_List(item), packing :: i64) -> i64 {
    2 + packing
  }
}

@doc = """
  `CallQualifierTest.Cargo` for the list on its own.
  """

pub impl CallQualifierTest.Cargo for Packing_List(item) {
  @doc = """
    The struct's name.
    """

  pub fn origin(_list :: Packing_List(item)) -> String {
    "Packing_List"
  }

  @doc = """
    One and the packing.
    """

  pub fn weight(_list :: Packing_List(item), packing :: i64) -> i64 {
    1 + packing
  }
}

pub struct CallQualifierTest {
  use Zest.Case

  describe("a call on a struct whose full name ends another struct's name") {
    test("runs the struct's own functions") {
      crate = %Crate(i64){contents: 7}
      assert(CallQualifierTest.Cargo.origin(crate) == "Crate")
      assert(CallQualifierTest.Cargo.weight(crate, 1) == 11)
    }

    test("runs the struct's own functions when the name has an underscore") {
      list = %Packing_List(String){first: "lamp"}
      assert(CallQualifierTest.Cargo.origin(list) == "Packing_List")
      assert(CallQualifierTest.Cargo.weight(list, 1) == 2)
    }
  }

  describe("a call on the struct with the longer name") {
    test("runs that struct's functions") {
      crate = %CallQualifierTest.Crate(String){contents: "lamp"}
      assert(CallQualifierTest.Cargo.origin(crate) == "CallQualifierTest.Crate")
      assert(CallQualifierTest.Cargo.weight(crate, 1) == 101)

      list = %CallQualifierTest.Packing_List(i64){first: 7}
      assert(CallQualifierTest.Cargo.origin(list) == "CallQualifierTest.Packing_List")
      assert(CallQualifierTest.Cargo.weight(list, 1) == 3)
    }
  }

  describe("calls on both structs for one type") {
    test("run each struct's own functions") {
      crate = %Crate(i64){contents: 7}
      other_crate = %CallQualifierTest.Crate(i64){contents: 7}
      assert(CallQualifierTest.Cargo.origin(crate) == "Crate")
      assert(CallQualifierTest.Cargo.origin(other_crate) == "CallQualifierTest.Crate")
      assert(CallQualifierTest.Cargo.weight(crate, 1) == 11)
      assert(CallQualifierTest.Cargo.weight(other_crate, 1) == 101)
      assert(Crate.maker(7) == "Crate")
      assert(CallQualifierTest.Crate.maker(7) == "CallQualifierTest.Crate")
    }

    test("run each struct's own functions when the name has an underscore") {
      list = %Packing_List(i64){first: 7}
      other_list = %CallQualifierTest.Packing_List(i64){first: 7}
      assert(CallQualifierTest.Cargo.origin(list) == "Packing_List")
      assert(CallQualifierTest.Cargo.origin(other_list) == "CallQualifierTest.Packing_List")
      assert(CallQualifierTest.Cargo.weight(list, 1) == 2)
      assert(CallQualifierTest.Cargo.weight(other_list, 1) == 3)
    }
  }
}
