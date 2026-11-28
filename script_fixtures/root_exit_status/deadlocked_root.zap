# P0-01 T8: a root that waits for a message nobody sends. The scheduler
# detects the deadlock and stops (the seeded simulator always does; the
# production pool does under ZAP_DEADLOCK_ACTION=stop) without the root
# ever exiting, so the join observes no root exit. The image must not
# report success. Prints `root waits for a message nobody sends` first, so
# a runtime exit is told apart from a build failure.

fn main(_args :: [String]) -> u8 {
  IO.puts("root waits for a message nobody sends")
  _never = Process.receive_raw(i64)
  IO.puts("root received a message")
  0
}
