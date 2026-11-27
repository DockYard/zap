# Script mode: the smallest `zap run` script. The parser hoists the single
# top-level `main/1` into the reserved script wrapper struct; the build roots
# at that wrapper's `main/1`. Prints one line and exits 0.

fn main(_args :: [String]) -> u8 {
  IO.puts("script mode runs")
  0
}
