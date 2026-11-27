@doc = """
  Manifest-mode optimize-mode probe (CD-21).

  The emitted program's integer-overflow policy is chosen by the optimize
  mode it was compiled in (`Kernel.integer_overflow_traps` switches on Zig's
  `builtin.mode`). Built in Debug or ReleaseSafe the overflowing `+` traps
  with `** (arithmetic_error) integer overflow` and a non-zero exit; built
  in ReleaseFast or ReleaseSmall it wraps and prints `-9223372036854775808`.
  """

pub struct OptimizeProbe {
  @doc = """
    Adds one to the largest `i64` and prints the result.
    """

  pub fn main(_args :: [String]) -> u8 {
    IO.puts(Integer.to_string(add_one(9223372036854775807)))
    0
  }

  fn add_one(value :: i64) -> i64 {
    value + 1
  }
}
