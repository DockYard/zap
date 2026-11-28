# Script mode: a `raise` that nothing rescues propagates out of a struct
# function into the script's `main/1`. `main/1` cannot return the raise, so
# the compiler routes its call-site catch to the unhandled-raise terminus
# `Kernel.abort_recoverable_raise/0`, whose symbol the backend derives from the
# injective function-symbol encoding. The script must build, abort non-zero
# and print the crash header for the raised error.

pub struct Thrower {
  pub fn explode() -> i64 {
    raise "uncaught from explode"
  }
}

fn main(_args :: [String]) -> u8 {
  Thrower.explode()
  0
}
