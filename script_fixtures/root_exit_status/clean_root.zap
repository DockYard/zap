# P0-01 T8 control: a root that sends itself a message, receives it and
# returns normally. Prints `root received its own message` and exits 0
# under every scheduler backend.

fn main(_args :: [String]) -> u8 {
  _sent = Process.send((Pid.of(Process.self().raw) :: Pid(i64)), 7)
  value = Process.receive_raw(i64)
  case value == 7 {
    true -> IO.puts("root received its own message")
    false -> IO.puts("root received the wrong message")
  }
  0
}
