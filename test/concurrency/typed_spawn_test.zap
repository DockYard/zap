@doc = """
  Typed spawn (Wave 2): `Process.spawn(&entry/0)` reads the entry
  function's `@receives(M)` annotation through compile-time reflection
  and yields a TYPED `Pid(M)` handle — sends to the child type-check
  against M with no ascription at the spawn site. A capture without
  `@receives` (and any runtime fn value) still spawns as the bare
  untyped `Pid`. The typedness proofs here are COMPILE-TIME: the
  handle is passed to parameters only its exact `Pid(...)`
  instantiation satisfies.
  """

pub struct Concurrency.TypedSpawnTest {
  use Zest.Case

  describe("typed spawn — @receives(M) reflected at the spawn site") {
    test("a capture with @receives(i64) spawns as Pid(i64) and round-trips a typed send") {
      child = Process.spawn(&Concurrency.TypedSpawnTest.adder_entry/0)
      # COMPILE-TIME PROOF: only a Pid(i64) satisfies this parameter —
      # a bare Pid(Pid.Any) here is an argument type mismatch.
      assert(Concurrency.TypedSpawnTest.is_i64_channel(child))
      # Handshake the reply channel as raw bits over a u64 view, then
      # send the typed payload with NO ascription at the send site.
      _channel = Process.send((Pid.of(child.raw) :: Pid(u64)), Process.self().raw)
      _sent = Process.send(child, 41)
      reply = receive i64 { value -> value }
      assert(reply == 42)
    }

    test("a capture without @receives spawns as the bare untyped Pid") {
      child = Process.spawn(&Concurrency.TypedSpawnTest.untyped_noop_entry/0)
      # COMPILE-TIME PROOF: only the bare (erased) Pid satisfies this
      # parameter — a typed Pid(M) here is an argument type mismatch.
      assert(Concurrency.TypedSpawnTest.is_untyped_handle(child))
      assert(child.raw != (0 :: u64))
    }

    test("a QUALIFIED cross-struct capture reflects @receives through the macro round-trip") {
      # The capture names another struct, so the spawn macro's
      # reflection must survive the qualified `&Mod.fn/arity` AST
      # round-trip (the encoder preserves the struct-name parts).
      child = Process.spawn(&Concurrency.TypedSpawnHelper.doubler_entry/0)
      assert(Concurrency.TypedSpawnTest.is_i64_channel(child))
      _channel = Process.send((Pid.of(child.raw) :: Pid(u64)), Process.self().raw)
      _sent = Process.send(child, 21)
      reply = receive i64 { value -> value }
      assert(reply == 42)
    }
  }

  @doc = """
    Compile-time witness that its argument is EXACTLY a `Pid(i64)` —
    the typed-spawn proofs pass spawn results here so a wrongly-bare
    handle fails to compile.
    """

  pub fn is_i64_channel(_channel :: Pid(i64)) -> Bool {
    true
  }

  @doc = """
    Compile-time witness that its argument is EXACTLY the bare
    (untyped) `Pid` — the untyped-fallback proof passes spawn results
    here so a wrongly-typed handle fails to compile.
    """

  pub fn is_untyped_handle(_handle :: Pid) -> Bool {
    true
  }

  @doc = """
    Typed child: declares `@receives(i64)`, handshakes its reply
    channel as raw bits, then token-less-receives one i64 and replies
    with its successor.
    """

  @receives(i64)
  pub fn adder_entry() -> Nil {
    parent_bits = Process.receive_raw(u64)
    value = receive { received -> received }
    _sent = Process.send((Pid.of(parent_bits) :: Pid(i64)), value + 1)
    nil
  }

  @doc = """
    Untyped child: no `@receives`, so its spawn stays the bare `Pid`.
    """

  pub fn untyped_noop_entry() -> Nil {
    nil
  }
}
