@doc = """
  P0-03 original-domain collection index contract (security remediation
  Wave 5, audit D1-D8).

  Every public integer index/count crossing the List seams is interpreted
  as a signed 64-bit value and validated or saturated in that ORIGINAL
  domain BEFORE any narrowing to the runtime's u32 slot width — identical
  observable behavior in Debug, ReleaseSafe, ReleaseFast, and
  ReleaseSmall:

    * `take`/`drop` counts saturate at the list boundaries for any
      positive count however large; no count ever wraps modulo 2^32.
      take(count) yields the first min(count, length) elements for
      count > 0 and the empty list for count <= 0. drop(count) yields
      the empty list for count >= length and the whole list for
      count <= 0.
    * `get`/`at`/`set` on any index outside 0..length-1 abort with the
      canonical `** (index_error)` library check with zero side effects
      — never a generic integer-cast panic, never a silent wrong element
      or wrong-slot store. Those abort-contract cells live in
      `src/zir_integration_tests.zig` (a hard abort cannot be observed
      from an in-process Zest test); the pure seam helpers are pinned in
      `src/runtime.zig`; the no-per-site-narrowing gate lives in
      `tools/collection_index_narrowing_gate_test.zig`.

  Pre-fix red map for this file: in Debug/ReleaseSafe the `take`/`drop`
  cells with counts >= 2^32 abort with the generic cast-trap message
  (`** (index_error) integer index out of bounds` — an isolated
  per-test hard failure); in ReleaseFast/ReleaseSmall the unvalidated
  narrowing is UB — a truncating fold would return modulo-2^32
  artifacts (take(2^32) -> [], drop(2^32) -> the whole list) and in
  this build the cells die with `** (trap) trace/breakpoint trap`.
  The valid-half boundary cells are negative controls that must pass
  pre- and post-fix.
  """

pub struct Zap.ListIndexContractTest {
  use Zest.Case

  describe("P0-03 valid boundary indices (negative control)") {
    test("get at the first and last valid slots") {
      assert(List.get([10, 20, 30], 0) == 10)
      assert(List.get([10, 20, 30], 2) == 30)
    }

    test("at mirrors get at the valid boundaries") {
      assert(List.at([10, 20, 30], 0) == 10)
      assert(List.at([10, 20, 30], 2) == 30)
    }

    test("set at the first and last valid slots lands the value") {
      first_updated = List.set([1, 2, 3], 0, 90)
      assert(List.get(first_updated, 0) == 90)
      assert(List.get(first_updated, 1) == 2)
      assert(List.length(first_updated) == 3)
      last_updated = List.set([1, 2, 3], 2, 99)
      assert(List.get(last_updated, 2) == 99)
      assert(List.get(last_updated, 0) == 1)
      assert(List.length(last_updated) == 3)
    }

    test("take of zero, length, and length + 1 (representable counts)") {
      assert(List.length(List.take([1, 2, 3], 0)) == 0)
      assert(List.length(List.take([1, 2, 3], 3)) == 3)
      assert(List.length(List.take([1, 2, 3], 4)) == 3)
    }

    test("drop of zero, length, and length + 1 (representable counts)") {
      assert(List.length(List.drop([1, 2, 3], 0)) == 3)
      assert(List.length(List.drop([1, 2, 3], 3)) == 0)
      assert(List.length(List.drop([1, 2, 3], 4)) == 0)
    }

    test("take and drop of a negative count") {
      assert(List.length(List.take([1, 2, 3], -1)) == 0)
      assert(List.length(List.drop([1, 2, 3], -1)) == 3)
      assert(List.length(List.take([1, 2, 3], -4294967296)) == 0)
      assert(List.length(List.drop([1, 2, 3], -4294967296)) == 3)
    }

    test("tail yields the one-element-shorter suffix") {
      suffix = List.tail([1, 2, 3])
      assert(List.length(suffix) == 2)
      assert(List.head(suffix) == 2)
    }
  }

  describe("P0-03 take counts saturate in the original i64 domain") {
    test("take of 2^32 yields the whole list") {
      taken = List.take([1, 2, 3], 4294967296)
      assert(List.length(taken) == 3)
      assert(List.get(taken, 0) == 1)
      assert(List.get(taken, 2) == 3)
    }

    test("take of 2^32 plus 1 yields the whole list") {
      taken = List.take([1, 2, 3], 4294967297)
      assert(List.length(taken) == 3)
      assert(List.get(taken, 0) == 1)
    }

    test("take of 3 * 2^32 yields the whole list") {
      taken = List.take([1, 2, 3], 12884901888)
      assert(List.length(taken) == 3)
      assert(List.get(taken, 0) == 1)
    }

    test("take of maxInt(i64) yields the whole list") {
      taken = List.take([1, 2, 3], 9223372036854775807)
      assert(List.length(taken) == 3)
      assert(List.get(taken, 2) == 3)
    }

    test("take of 2^32 minus 1 yields the whole list") {
      taken = List.take([1, 2, 3], 4294967295)
      assert(List.length(taken) == 3)
      assert(List.get(taken, 0) == 1)
    }
  }

  describe("P0-03 drop counts saturate in the original i64 domain") {
    test("drop of 2^32 yields the empty list") {
      assert(List.length(List.drop([1, 2, 3], 4294967296)) == 0)
    }

    test("drop of 2^32 plus 1 yields the empty list") {
      assert(List.length(List.drop([1, 2, 3], 4294967297)) == 0)
    }

    test("drop of 3 * 2^32 yields the empty list") {
      assert(List.length(List.drop([1, 2, 3], 12884901888)) == 0)
    }

    test("drop of maxInt(i64) yields the empty list") {
      assert(List.length(List.drop([1, 2, 3], 9223372036854775807)) == 0)
    }

    test("drop of 2^32 minus 1 yields the empty list") {
      assert(List.length(List.drop([1, 2, 3], 4294967295)) == 0)
    }
  }

  describe("P0-03 saturation holds for ARC-bearing String elements") {
    test("take of 2^32 yields the whole String list fault-free") {
      assert_no_memory_faults {
        taken = List.take(["alpha", "beta", "gamma"], 4294967296)
        assert(List.length(taken) == 3)
        assert(List.get(taken, 0) == "alpha")
        assert(List.get(taken, 2) == "gamma")
      }
    }

    test("drop of 2^32 yields the empty String list fault-free") {
      assert_no_memory_faults {
        assert(List.length(List.drop(["alpha", "beta", "gamma"], 4294967296)) == 0)
      }
    }

    test("take of maxInt(i64) yields the whole String list fault-free") {
      assert_no_memory_faults {
        taken = List.take(["alpha", "beta", "gamma"], 9223372036854775807)
        assert(List.length(taken) == 3)
        assert(List.get(taken, 0) == "alpha")
      }
    }

    test("drop of maxInt(i64) yields the empty String list fault-free") {
      assert_no_memory_faults {
        assert(List.length(List.drop(["alpha", "beta", "gamma"], 9223372036854775807)) == 0)
      }
    }
  }

  describe("P0-03 saturation holds for nested List elements") {
    test("take of 2^32 yields the whole nested list fault-free") {
      assert_no_memory_faults {
        taken = List.take([[1, 2], [3, 4]], 4294967296)
        assert(List.length(taken) == 2)
        assert(List.head(List.get(taken, 0)) == 1)
        assert(List.head(List.get(taken, 1)) == 3)
      }
    }

    test("drop of 2^32 yields the empty nested list fault-free") {
      assert_no_memory_faults {
        assert(List.length(List.drop([[1, 2], [3, 4]], 4294967296)) == 0)
      }
    }
  }
}
