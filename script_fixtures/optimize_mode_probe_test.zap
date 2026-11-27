# Optimize-mode probe for single-file `zap test` (CD-21).
#
# The emitted program's integer-overflow policy is chosen by the optimize
# mode it was compiled in (`Kernel.integer_overflow_traps` switches on Zig's
# `builtin.mode`), so the observable outcome of an overflowing `+` tells
# which mode actually reached code generation:
#
#   Debug / ReleaseSafe:        the `+` traps — stderr carries
#                               `** (arithmetic_error) integer overflow`
#                               and the test binary exits non-zero.
#   ReleaseFast / ReleaseSmall: the `+` wraps — stdout carries
#                               `-9223372036854775808` and the test passes.
#
# `run_optimize_propagation_acceptance.sh` asserts the outcome per mode.

pub struct OptimizeModeProbeTest {
  use Zest.Case

  describe("optimize-mode probe") {
    test("i64 addition past the maximum wraps in fast modes") {
      wrapped = add_one(9223372036854775807)
      IO.puts(Integer.to_string(wrapped))
      assert(wrapped < 0)
    }
  }

  fn add_one(value :: i64) -> i64 {
    value + 1
  }
}
