@doc = """
  P4 acceptance: the `use Server` macro-codegen layer. A `use Server`
  struct writes ONLY its callbacks; everything the hand-wired shape in
  core_test.zap spells out by hand — the spawn entry, the config-
  handshake boot stage, the serve loop, the close path, and the
  `start_link`/`start`/`start_monitor` starters — is generated.
  Exercised end-to-end: typed handles with NO `Pid.of` at any call
  site, staged warm-up completing before any mail, `{:reply, …}` and
  `{:closing, …}` verdicts, the monitored-start shape, and a
  `{:down, reason}` init refusal observed through its monitor.
  """

pub struct Server.UseTest {
  use Zest.Case

  describe("typed start_link round-trip") {
    test("requests hit the generated loop through the typed handle") {
      counter = Server.UseTest.Counter.start_link(0)
      first = (Server.request(counter, 5) :: i64)
      assert(first == 5)
      second = (Server.request(counter, 3) :: i64)
      assert(second == 8)
      read = (Server.request(counter, 0) :: i64)
      assert(read == 8)
      farewell = (Server.request(counter, -1) :: i64)
      assert(farewell == -1)
    }
  }

  describe("unlinked start") {
    test("start serves exactly like start_link") {
      counter = Server.UseTest.Counter.start(2)
      total = (Server.request(counter, 40) :: i64)
      assert(total == 42)
      _farewell = (Server.request(counter, -1) :: i64)
    }
  }

  describe("staged warm-up") {
    test("warm runs to completion before any mail is served") {
      warmed = Server.UseTest.Warming.start_link(5)
      read = (Server.request(warmed, 0) :: i64)
      assert(read == 105)
      _farewell = (Server.request(warmed, -1) :: i64)
    }
  }

  describe("monitored start") {
    test("start_monitor returns the typed handle and a live monitor") {
      {counter, _monitor} = Server.UseTest.Counter.start_monitor(0)
      bump = (Server.request(counter, 4) :: i64)
      assert(bump == 4)
      farewell = (Server.request(counter, -1) :: i64)
      assert(farewell == -1)
      down_reason = Process.await_signal()
      assert(down_reason == :normal)
    }
  }

  describe("init refusal") {
    test("a {:down, reason} boot verdict exits with the refusal reason") {
      {_refused, _monitor} = Server.UseTest.Refusing.start_monitor(7)
      refusal = Process.await_signal()
      assert(refusal == :config_rejected)
    }
  }

  describe("stopping") {
    test("Server.stop with a reason stops a non-trapping server") {
      {counter, _watch} = Server.UseTest.Counter.start_monitor(0)
      _ordered = Server.stop(counter, :shutdown)
      down_reason = Process.await_signal()
      assert(down_reason == :shutdown)
    }
  }
}
