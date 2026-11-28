# Script-mode compile failure: `main/1` is declared to return `u8` but its body
# produces a `String`. `zap run` must print the type error and exit 1 with
# nothing after it: no root-entry lookup on a program whose `main` failed to
# compile, no backend output and no internal-compiler-error report.
fn main(_args :: [String]) -> u8 {
  "not a status code"
}
