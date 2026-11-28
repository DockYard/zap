# Script mode: a script that declares its own `use Server` struct. The
# struct's generated starters pass `&zap_server_entry/0` as a callable, so
# the macro-generated functions must be visible to the desugar's function
# reference eta-expansion. The script must build without any diagnostic,
# print `use server script runs` and exit 0.

pub struct Foo.Counter {
  use Server

  pub fn init(config :: i64) -> Server.Boot(i64) {
    {:up, config}
  }

  pub fn respond(request :: i64, _responder :: Server.Responder(i64), total :: i64) -> Server.Response(i64, i64) {
    {:reply, total + request, total + request}
  }
}

fn main(_args :: [String]) -> u8 {
  IO.puts("use server script runs")
  0
}
