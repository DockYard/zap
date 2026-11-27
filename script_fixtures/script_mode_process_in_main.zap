# Script mode: the script's `main/1` calls the stdlib `Process` struct.
# Prints `process self is stable` and exits 0.

fn main(_args :: [String]) -> u8 {
  first = Process.self()
  second = Process.self()
  case first.raw == second.raw {
    true -> IO.puts("process self is stable")
    false -> IO.puts("process self changed")
  }
  0
}
