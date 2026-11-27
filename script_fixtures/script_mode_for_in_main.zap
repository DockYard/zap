# Script mode: a `for` comprehension in the script's top-level `main/1`.
# Desugar lifts the comprehension into a compiler-generated `__for_N` helper;
# the helper must land beside the hoisted `main/1` in the script wrapper
# struct. Prints `2,4,6` and exits 0.

fn main(_args :: [String]) -> u8 {
  doubled = for value <- [1, 2, 3] { value * 2 }
  IO.puts(String.join(for value <- doubled { Integer.to_string(value) }, ","))
  0
}
