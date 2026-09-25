pub struct RecursionTest {
  use Zest.Case

  describe("recursion") {
    test("factorial of 0") {
      assert(factorial(0) == 1)
    }

    test("factorial of 1") {
      assert(factorial(1) == 1)
    }

    test("factorial of 5") {
      assert(factorial(5) == 120)
    }

    test("factorial of 10") {
      assert(factorial(10) == 3628800)
    }

    test("fibonacci of 0") {
      assert(fib(0) == 0)
    }

    test("fibonacci of 1") {
      assert(fib(1) == 1)
    }

    test("fibonacci of 6") {
      assert(fib(6) == 8)
    }

    test("sum of 0") {
      assert(sum(0) == 0)
    }

    test("sum of 5") {
      assert(sum(5) == 15)
    }

    test("tail recursive countdown reaches zero") {
      assert(countdown(10) == 0)
    }

    test("a bare self-call in the last clause of a guarded function recurses a million deep") {
      assert(drain(1000000) == 0)
    }

    test("a self-call passing its callback on recurses a million deep") {
      assert(apply_times(fn(value :: i64) -> i64 { value + 1 }, 1000000, 0) == 1000000)
    }

    test("a self-call that swaps its callbacks runs the swapped callbacks") {
      assert(alternate(fn(value :: i64) -> i64 { value + 1 }, fn(value :: i64) -> i64 { value * 10 }, 3, 1) == 21)
    }

    test("a self tail call leaving a defaulted argument out passes the default") {
      assert(reset_accumulator(6) == 100)
      assert(count_down(3) == 100)
    }
  }

  pub struct LoopState {
    a :: f64
    b :: f64
  }

  describe("byref tail-call loopification") {
    test("recurses 10000 deep without blowing the stack") {
      ## Without IR-level loopification, by-ref state recursion
      ## can't use LLVM `musttail` (rejected for fastcc-bound argument
      ## shapes) and the call uses a real frame per iteration. At a
      ## depth that overflows the 8 MB macOS thread stack the program
      ## segfaults. With loopification the recursion compiles to a
      ## stack-slot loop and runs in bounded stack regardless of
      ## depth.
      s0 = %LoopState{a: 0.0, b: 0.0}
      sN = RecursionTest.byref_step(s0, 10000 :: i64)
      assert(sN.a == 10000.0)
      assert(sN.b == 20000.0)
    }
  }

  pub fn byref_step(s :: LoopState, 0 :: i64) -> LoopState {
    s
  }

  pub fn byref_step(s :: LoopState, n :: i64) -> LoopState {
    next = %LoopState{a: s.a + 1.0, b: s.b + 2.0}
    RecursionTest.byref_step(next, n - 1)
  }

  fn factorial(0 :: i64) -> i64 {
    1
  }

  fn factorial(n :: i64) -> i64 {
    n * factorial(n - 1)
  }

  fn fib(0 :: i64) -> i64 {
    0
  }

  fn fib(1 :: i64) -> i64 {
    1
  }

  fn fib(n :: i64) -> i64 {
    fib(n - 1) + fib(n - 2)
  }

  fn sum(0 :: i64) -> i64 {
    0
  }

  fn sum(n :: i64) -> i64 {
    n + sum(n - 1)
  }

  fn countdown(0 :: i64) -> i64 {
    0
  }

  fn countdown(n :: i64) -> i64 {
    countdown(n - 1)
  }

  fn drain(n :: i64) -> i64 if n <= 0 {
    0
  }

  fn drain(n :: i64) -> i64 {
    drain(n - 1)
  }

  fn apply_times(step :: fn(i64) -> i64, remaining :: i64, value :: i64) -> i64 if remaining > 0 {
    apply_times(step, remaining - 1, step(value))
  }

  fn apply_times(_step :: fn(i64) -> i64, _remaining :: i64, value :: i64) -> i64 {
    value
  }

  fn alternate(first :: fn(i64) -> i64, second :: fn(i64) -> i64, remaining :: i64, value :: i64) -> i64 if remaining > 0 {
    alternate(second, first, remaining - 1, first(value))
  }

  fn alternate(_first :: fn(i64) -> i64, _second :: fn(i64) -> i64, _remaining :: i64, value :: i64) -> i64 {
    value
  }

  fn reset_accumulator(remaining :: i64, accumulator :: i64 = 100) -> i64 {
    if remaining == 0 {
      accumulator
    } else {
      if remaining == 5 {
        reset_accumulator(remaining - 1, 1)
      } else {
        reset_accumulator(remaining - 1)
      }
    }
  }

  fn count_down(remaining :: i64, accumulator :: i64 = 100) -> i64 {
    case remaining {
      0 -> accumulator
      2 -> count_down(1, 7)
      _ -> count_down(remaining - 1)
    }
  }
}
