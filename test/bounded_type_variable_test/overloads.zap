@doc = """
  `where`-bounds fixture for BoundedTypeVariableTest: families whose
  clauses a call chooses by argument type, and a guarded family whose
  clauses share one bound.
  """

pub struct BoundedTypeVariableTest.Overloads {
  @doc = """
    A bounded clause beside a concrete `f64` clause, bounded clause first.
    """

  pub fn show(_value :: width) -> String where width :: Integer {
    "integer"
  }

  pub fn show(_value :: f64) -> String {
    "float"
  }

  @doc = """
    The concrete `f64` clause first, then the bounded clause.
    """

  pub fn weigh(_value :: f64) -> String {
    "float"
  }

  pub fn weigh(_value :: width) -> String where width :: Integer {
    "integer"
  }

  @doc = """
    Reached through a bare imported call.
    """

  pub fn label(_value :: whole) -> String where whole :: Integer {
    "integer label"
  }

  pub fn label(_value :: f64) -> String {
    "float label"
  }

  @doc = """
    Two clauses told apart only by their bounds.
    """

  pub fn describe(_value :: t) -> String where t :: Integer {
    "integer"
  }

  pub fn describe(_value :: t) -> String where t :: Float {
    "float"
  }

  @doc = """
    Calls `describe/1` with an `f64` from a non-generic body.
    """

  pub fn describe_bare(value :: f64) -> String {
    describe(value)
  }

  @doc = """
    A bounded family whose `Integer` clause calls another bounded function.
    """

  pub fn grow(value :: fraction) -> fraction where fraction :: Float {
    value
  }

  pub fn grow(value :: whole) -> whole where whole :: Integer {
    double_whole(value)
  }

  @doc = """
    Doubles an integer at its own width.
    """

  pub fn double_whole(value :: whole) -> whole where whole :: Integer {
    value + value
  }

  @doc = """
    A guard chooses among two clauses declaring the same bound.
    """

  pub fn sign(value :: whole) -> String where whole :: Integer if value > 0 {
    "positive"
  }

  pub fn sign(_value :: whole) -> String where whole :: Integer {
    "not positive"
  }

  @doc = """
    Calls `sign/1` with an `i64`.
    """

  pub fn sign_of(value :: i64) -> String {
    sign(value)
  }

  @doc = """
    Calls `sign/1` with an `i8`.
    """

  pub fn sign_of_small(value :: i8) -> String {
    sign(value)
  }
}
