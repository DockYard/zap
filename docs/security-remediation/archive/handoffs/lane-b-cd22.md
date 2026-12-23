# Lane B handoff: CD-22 (runtime valuesEqual compared recursive-struct boxes by address)

Program: CD-22 (P1, wave 4; relates_to CD-09, P0-07)
Lane / branch: lane-b, branch `lane-b-cd22`, based on 0807a5c0
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a010ec601b80d572b
Commit: 34ccea71a21e8315e8cd828aca89018a8be0e263
  fix(cd22): compare and hash recursive-struct boxes by contents, iteratively

## Verification state
Reproduced end to end, so the defect is no longer only argued from source.
At 0807a5c, two independently built LinkedNode chains with equal values
answered `==` false and `!=` true. This held in an `if`, a guard
(`fn f(l, r) if l == r`), a pin (`case supplied { ^expected -> ... }`) and
for mutually recursive CycleA/CycleB values. The defect was wider than the
ledger said: a recursive struct VALUE is also boxed (`*const T`, the
boxed-recursive ABI), so even a single-node comparison went through an
address compare, not only the `?*const T` field.

## What changed (src/runtime.zig, test/struct_test.zap)
- `valuesEqual` has a new `.pointer` arm, placed inside the type switch and so
  after the inline-header-cell check, which keeps List/Map on their own
  `equals`. When the operand is a recursive-struct box, the arm compares the
  pointees, with an address-equality fast path. A box equals only a box of the
  same nominal struct, and never an optional on the other side, matching the
  existing struct/optional arms. Every other pointer keeps the old identity
  fallback, so function pointers and opaque handles (ProtocolBox data/vtable,
  closure env) are unchanged.
- `recursiveStructBoxTarget(T) ?type` is the new classifier: a single-item
  pointer (or optional of one) to a struct that is not an inline-header cell.
  Justification: Zap has no source-level pointer type, and the backend emits
  single-item pointers to structs only from `boxRecursiveZigType` /
  `indirectFieldType`.
- Bounded stack: `RecursiveStructBoxWalk(Struct)` follows the struct's LAST box
  field (its "spine") in a type-erased trampoline instead of recursing once per
  node. A chain of any length takes constant stack, including chains that cross
  struct types (CycleA -> CycleB -> CycleA). Any other box field, such as a
  tree's left child, is compared through `valuesEqual`, which starts its own
  iterative walk. A tree therefore uses stack in proportion to its non-spine
  turns. Termination: values are immutable, so box graphs are acyclic.
- Sibling fixed consistently: `valueHashSeeded`'s `.pointer` arm used to hash
  every pointer by address. That broke its contract that
  "valuesEqual(a, b) implies identical seeded hashes" as soon as equality
  became structural. It now hashes boxes by contents through the same walk
  (new domain constant `RECURSIVE_STRUCT_BOX_HASH_DOMAIN`). Each node's digest
  uses the by-value struct hash's field seeds, and the next node's seed is the
  spine field's seed.
- Docs on `valuesEqual` and `valueHashSeeded` are updated.

## Red -> green evidence
Build (both phases): the lane-common ReleaseSafe zap build into
tmp/lane-install. Zap suites use the lane-common env (HOME/XDG in
tmp/lane-home, ZAP_ZIG_LIB_DIR, ZAP_LIB_DIR=<worktree>/lib).

1. Zap suite `zap test test/struct_test.zap -Doptimize=Debug`
   - RED (runtime at 0807a5c, new tests added): 49 tests, 5 failures
     (81 assertions, 5 failures). Failing: equal chains `==`, equal chains
     `!=`, guard, pin, mutually recursive. Each returned :different for equal
     values.
   - GREEN (after the fix): 49 tests, 0 failures (81 assertions, 0 failures).
2. Runtime unit tests `zig build test -Dtest-filter='CD-22'` (lane-common
   -D flags, caches under tmp/)
   - RED: runtime binary "2 pass, 4 fail (6 total)". Build Summary 374/382
     passed, 5 failed. The 5 are the 4 CD-22 tests plus the pre-existing
     ledger gate (see below). The identity test for fn/opaque pointers passed,
     as intended (it is a non-regression guard).
   - GREEN: runtime binary all pass. Build Summary 378/382 passed, 3 skipped,
     1 failed, and the 1 is the same ledger gate. The green set includes a
     1,000,000-node chain for both equality and hash. A per-node recursive
     walk would overflow the stack on that chain.
   - New tests: "CD-22 valuesEqual compares independently boxed recursive
     structs by contents", "... walks mutually recursive and branching boxes
     by contents", "... keeps identity for function and opaque pointers",
     "CD-22 valueHashSeeded hashes boxed recursive structs by contents",
     "CD-22 valuesEqual and valueHashSeeded walk long recursive chains in
     bounded stack".
3. Related runtime unit tests `-Dtest-filter='P0-07'` (covers the P0-07
   valuesEqual null/nil tests and the boxed Term list/map compare-and-hash
   tests): every runtime test passed. Build Summary 638/710 passed,
   70 skipped, 2 failed. The 2 are the ledger gate and the wall-clock test
   "P0-07 task 474 canonical integer domain is linear and stable in a fresh
   image" (38.5 s against a 30 s budget, in src/types.zig, unrelated). That
   run shared the CPU with a baseline zap build and five Zap suites.
   Budget re-run alone (`-Dtest-filter='canonical integer domain'`): it
   failed again at 33,615 ms against the 30,000 ms budget, with load averages
   of 13.6 / 18.1 / 22.2 from the other lanes. I attribute this to machine
   load, not to this change: src/types.zig does not import runtime.zig (it
   mentions it only in comments), the sweep is pure type-store work, and the
   overrun shrank as load fell (38.5 s, then 33.6 s). This matches the
   recorded note that the test fails under heavy CPU load. Not compared
   against a baseline build. Re-run it on a quiet machine before landing if
   you want it green.
4. Related Zap suites with the fixed zap:
   - test/union_test.zap: 34 tests, 0 failures
   - test/structural_equality_test.zap: 22 tests, 0 failures (list/map/tuple `==`)
   - test/tuple_test.zap: 23 tests, 0 failures
   - test/guard_test.zap: 44 tests, 0 failures
   - test/pattern_matching_test.zap: 145 tests, 0 failures
   - test/option_test.zap: 13 tests, 0 failures
   - test/map_pattern_match_test.zap: 6 tests, 0 failures
   - test/zap/map_test.zap and test/zap/list_test.zap: these do not compile,
     at 0807a5c and with the fix alike. That was shown with a separate
     baseline zap built from `git archive 0807a5c` with its own caches; its
     embedded runtime lacks `recursiveStructBoxTarget` and the lane binary
     has it. map_test fails with `CollectFailed` in both single-file and
     manifest mode. list_test fails in both modes with
     `ErrorVTable_for_RuntimeError ... expected type
     'zap_runtime.ProtocolBoxVTableHeader'` and `Kernel has no member named
     'abort_recoverable_raise__0'`. Both are in the known per-suite blind
     spot, so these two suites give no coverage of this change; the
     list/map equality paths are covered by structural_equality_test instead.

## Pre-existing failures seen (not caused by this lane)
- `ledger_commit_set_gate_test` "the ACTIVE commit set is anchored to the
  BRANCH TIP" fails at the campaign tip itself: "P0-07-CS-56: the commit set
  leaves `0807a5c` unnamed, and that commit touches `src/main.zig`". The
  orchestrator's next ledger commit must name 0807a5c.

## New defects found (not fixed; out of scope)
1. A recursive struct cannot be stored in a List or a Map; compilation fails.
   Repro: `table = %{build(4) => :found}` or `[build(4)]` where build
   returns a recursive struct, which fails with
   `expected type 'ProbeNode', found '*const ProbeNode'` at `List(T).push`
   and `Map(K, V).put`. The collection's element/key type is instantiated with
   the unboxed struct while the value has the boxed-recursive ABI
   (`*const T`). The cause is likely that collection element types never go
   through `boxRecursiveZigType` in src/zir_builder.zig (a spine file). This
   is a SPINE item for whoever owns that.
2. Latent, gated behind defect 1: `Map(K, V).keysEqual` treats
   `.pointer => a == b` and `hashKey` uses `Wyhash.hash`, which hashes the
   address. Once recursive structs can be Map keys (`K = *const T`), key
   lookup would be by box identity. The fix then is to route a box key
   (`recursiveStructBoxTarget(K) != null`) through `valuesEqual` /
   `valueHashSeeded` in both helpers. I left it alone: it is unreachable today
   and cannot be tested end to end.
3. Separate, also pre-existing: deep walks such as `releaseAny` /
   `releaseChildrenAny` and clone-on-share recurse once per node of a
   recursive struct, so dropping a very long chain may overflow the stack. I
   did not measure this. It is noted because equality and hashing are now
   iterative and those walks are not.

## Next step
Orchestrator: land 34ccea71, set CD-22 to verified/closed with the evidence
above, and file defect 1 (spine) and defect 2 (follows defect 1).
