# Script mode: a `for` comprehension in the script's top-level `main/1`.
# The parser hoists `main/1` into the script wrapper struct, so the
# comprehension's compiler-generated `__for_N` helper is lifted by the
# ordinary struct desugar and lands beside `main/1` in that struct. This is
# an end-to-end guard for that path; it does not pin the desugar of
# top-level functions or of `pub error` methods, whose helper placement the
# desugar unit tests cover. Prints `2,4,6` and exits 0.

fn main(_args :: [String]) -> u8 {
  doubled = for value <- [1, 2, 3] { value * 2 }
  IO.puts(String.join(for value <- doubled { Integer.to_string(value) }, ","))
  0
}
