@code Z9991
pub error BoomError {}

struct TestProg {
  fn main() -> u8 {
    err = %BoomError{message: "boom"}
    text = Error.message(err)
    kind = Error.kind(err)
    case {text, kind} {
      {"boom", :boom_error} -> 0
      _ -> 1
    }
  }
}
