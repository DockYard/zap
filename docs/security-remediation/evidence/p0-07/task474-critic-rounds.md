# Task-474 red checkpoint — critic round 1

Date: 2026-08-30
Frozen bytes: SHA-256 of the 17 authorized paths, recorded per round in the
critic prompts below. The freeze manifests were scratch files and are gone;
the committed bytes are commit `f08fc4a0`.
Base HEAD: `f48f891d`, fork HEAD: `66b9c332`

## Performance / compile critic: CHANGES REQUESTED

All 17 SHA-256 prefixes verified by the critic before review.

### SEV-1 (blocking)

**P1. ~180 serial child spawns; 116 are unjustified per-row fan-out.**
Measured: ~1.3 s per spawn for a ~245 MB test image (five warm timed runs),
fully serialized because the parent blocks in `child.wait`
(`src/test_child_process.zig:762`) and the Zig test runner is single-threaded.
~180 × 1.3 s ≈ 234 s of pure process startup in every `zig build test`.

The 116 come from `expectExactCtfeChildScenariosPass`
(`src/ctfe.zig:15505-15526`) spawning one process per scenario string across 8
lists (17+9+9+9+9+21+21+21). Those bodies do no `mmap`/`mprotect` and expect no
crash, and per-row leak attribution is already available in-process via a fresh
`CtfeChildDebugAllocator` per row (`src/ctfe.zig:15495-15503`).

Tail risk: each inherits `Options.timeout = 120 s`, so a hang regression costs
116 × 120 s ≈ 3.9 h before the suite reports.

**P2. The 131,072-name sweep bounds allocator work, not CPU work.**
`src/types.zig:13664-13669` claims the coefficients "reject quadratic
publication work"; every ceiling at `:13701-13718` reads `AllocationProbe`
counters only. `TypeStore.addType` deduplicates by linear scan, so publishing
131,060 descriptors through it is Σk ≈ 8.6 × 10⁹ `typeStructEq` calls — while
`entry_attempt_count` stays under budget because a dedup *hit allocates
nothing*. The probe is blind by construction. Failure surfaces as the child
hitting the 120 s deadline, indistinguishable from a hang.

### SEV-2

- **P3.** Width-independence check normalizes only the immediate literally equal
  to `bits` (`src/zir_builder.zig:13889`, `:14204`, `:14029`), then whole-struct
  `expectEqual`. A legitimate lowering emitting a second width-derived immediate
  (`ceil(bits/8)`, `bits + bit_offset`, a limb count, a trailing mask) fails on
  data while topology is identical.
- **P4.** Undeclared absolute instruction budgets wearing buffer-size costumes:
  `p007_max_route_instructions = 32`, `p007_max_affine_instructions = 96`
  (`src/zir_builder.zig:13802-13803`, `:14076-14078`). Overrun reports as
  `error.TestUnexpectedResult` — reads as a harness bug, not "lowering too fat".
- **P5.** `expectOnlyCanonicalAliases` (`src/types.zig:12253-12271`) couples to
  the current builtin alias table: any third alias at a shared width breaks the
  whole domain sweep. (Critic confirms **no** test pins an exact builtin type
  count — this is the only incidental-shape coupling.)
- **P6.** Decision-script BFS is power-set-shaped, capped at 1024
  (`src/types.zig:12568`), 8 paths → up to 8192 store-rebuild runs; only
  `script_count > 1` is asserted, so actual cost is unpinned.

### SEV-3

- **P7.** Dead child fixture: `stdout_eof_live_stderr_child_label/_name/_marker`
  (`src/test_child_process.zig:1168-1175`) declared, never referenced, absent
  from the `child_names` array so the "every child fixture has one exact quoted
  test name" test cannot catch it. The `finishPrematureTermination` + live-stderr
  path it was written for has no test driving it.
- **P8.** Duplicated internal helper: `checkBufferedLimits` (`:623-648`) and
  `drainStderrOnly` (`:725-752`) contain byte-identical stderr
  copy/toss/overflow blocks. CLAUDE.md forbids this as strictly as a duplicated
  public function.

### Explicitly cleared by the critic

Scaffolding shape is strictly O(K); bounded-allocation claims are genuinely
measurable and double-guarded (probe + independent `FailingAllocator`); the read
window is proven by PROT_NONE guards rather than assertions, with the upper-guard
slice deliberately extending into the guard page; the Sema proof is exactly one
compile/link/run for all 12 cells; no representation coupling anywhere (wide
values specified as set-bit indices); the 8192-byte `String.repeat` fixtures are
microseconds.

### Scope question raised

`test/pattern_binary_wide_width_head_test.zap:183,191` requires an 8192-byte
integer as a first-class Zap **parameter** type crossing `:zig.Kernel.lt` — a
materially larger obligation than decoding one out of a binary. Confirm it
belongs in task 474 rather than being deferred.

## Planned response (red-first, per campaign policy — findings reopen work)

**P1 — partially accept.** Collapse the 116 non-trapping scenario spawns to 8
(one child per family, looping rows in-process under a fresh `DebugAllocator`
each, accumulating failures so no row masks another). **Reject the critic's
suggestion to also batch the 20 guarded-boundary spawns**: those genuinely
expect SIGSEGV, and batching them would let the first trap mask the other 19.
26 s is the correct price for real isolation there.

**P2 — accept.** The sweep must bound CPU work, not just allocations. Needs a
measurable non-allocator ceiling (comparison/probe counter) so a quadratic
publication path fails as a named assertion rather than a 120 s timeout.

P3–P8 to be addressed after the security critic reports, so both sets of
findings are fixed in one red-first pass rather than reworking the same helpers
twice.

## Security / correctness critic

Still running at time of writing.

## Security / correctness critic: CHANGES REQUESTED

All 17 SHA-256 prefixes verified. The critic recomputed every bit-level expected
value in the eight `.zap` files by hand and cross-checked them against the CTFE
anchors and ZIR Sema cells — the arithmetic is correct throughout.

### S1. BLOCKING — CTFE `.native` assertion is unfalsifiable, and blesses a live production bug

`src/ctfe.zig:16337`, `:16348`:

    .endianness = .native,
    .expected = if (builtin.cpu.arch.endian() == .little) 0xCAB else 0xABC,

The expected value is computed by the same rule the implementation would use, so
the test cannot fail on any host. It also contradicts the other two layers'
task-474 specs: `src/zir_builder.zig:14647` requires residual `.native` reaching
the builder to be `error.EmitFailed`, and `src/hir.zig:13167` requires `native`
to be normalized from `builder.target` with an unresolved target a hard error.
CTFE says `.native` is legal and host-resolved.

**LIVE PRODUCTION BUG.** `src/zir_builder.zig:16` defines
`const native_endian = builtin.cpu.arch.endian();`, consumed at `:11106-11185`
(`.native => if (native_endian == .little) "readIntI16Little" else
"readIntI16Big"`, plus 11 sibling lines). Cross-compiling x86_64 -> s390x, a
comptime-folded `<<x::u12-native>>` yields `0xCAB` where the target requires
`0xABC`. Nothing in the suite fails. `ctfe.zig:16119` carries the same
assumption on a zero-width read.

Fix: either assert CTFE *rejects* `.native`, or thread an explicit target and
assert `s390x -> 0xABC` **and** `x86_64 -> 0xCAB` from one host.

### S2. HIGH — Sema proof has no negative control

`src/zir_builder.zig:15100`. `p007EmitRuntimeAssert` (`:14859`) only ever asserts
a condition TRUE and every condition is a `cmp_eq`. Two plausible bugs pass
everything: wide (>64-bit) `cmp_eq` folding to `true` (one-limb comparison, or
interning distinct 65535-bit constants to one entry), and
`zir_builder_emit_cond_branch_with_bodies` (`:14895`) silently dropping the
then-body. One cell asserting `bool_not(cmp_eq(actual, expected_with_bit_32767_cleared))`
closes both.

### S3. HIGH — parser rejects a narrower set than types.zig knows is dangerous

`src/types.zig:12425` lists seven spellings the resolver must reject
(`u65536`, `i65536`, `u01`, `i00`, `u00065535`, `i1_2`, `u6_5535`); the parser's
set (`src/parser.zig:10402-10448`) covers six and omits the `i00`/`u00065535`/
`u6_5535` shapes. `parseBinaryTypeSpec` (`:5900`) is a separate path doing
`std.fmt.parseInt(u16, text[1..], 10)`, which accepts leading zeros AND
underscores. Implementing "reject leading zero **and** value != 0" (the natural
way to keep `u0` legal) passes all six parser tests while `<<value::i00>>`
still resolves to the zero-width type — whose entire contract is emit no read,
no bounds check, do not move the cursor. Also: `u65536` is the only over-domain
value tested and is exactly the one a `parseInt(u16, ...)` overflow catches for
free (add `u4294967296` wrapping to 0, `u65552` wrapping to 16); and no parser
test asserts *acceptance*, so `if (bits >= 65535) reject` passes all six.

### S4. HIGH — repeated-129 cell invariant under an offset-blind read or cache key

`src/zir_builder.zig:15257-15317`. The two `bin_read_int` differ only in
`.offset` and are built to yield the same value; the extra assertion is
`cmp_eq(first, second) == true`. If the route or a Sema-level CSE ignores
`offset`, read 2 returns read 1's value and every assertion holds. Make one read
land on a different value and assert inequality.

### S5. MEDIUM-HIGH — dynamic-size slice bounds proven nowhere

`test/pattern_binary_zero_width_dynamic_case_test.zap:12-14` and its head twin:
both "shortage" inputs (`"\x02ab"`, `"\x03ab\xA5"`) leave the body slice
*exactly* satisfiable; the failure is always the trailing `u8`. No `"\xFFab\xA5"`,
no `"\xFF"`. A missing or wrapping `cursor + length` bounds check passes all six
assertions. IR does not backstop it: `src/ir.zig:32301` hard-errors on a
`bin_slice` with no length and the dominance fixture is fixed-size end to end.
The highest-risk read in the feature — attacker-controlled length driving a
slice — has its bounds check proven nowhere.

### S6. MEDIUM — width-independence test never asserts any axis changes anything

`src/zir_builder.zig:14032` loops signed x endianness x route_kind (16 cells) but
every cell only checks invariance across *width*; no cell is compared to another.
A lowering emitting one fixed route ignoring `signed`, `endianness`, `offset`,
and `bit_offset` passes all 16. `global_count_before` is sampled after param
emission (`:13973`), so `.dynamic`'s extra param does not perturb counts either.

### S7. MEDIUM — HIR rollback test has no binders

`src/hir.zig:13245`. Every segment in both functions is a literal, so partial
binder mutation across the failure is unobservable. Sibling layers get this right
(`zir_builder.zig:14547` asserts `local_refs.get(destination) == null`;
`ir.zig:33175` asserts full artifact-set equality). Give the HIR pattern binders
and compare retry BindingIds against a from-scratch compile.

### S8. MEDIUM — `.native` on a nonzero-width field never exercised end-to-end

Across all eight `.zap` files `-native` appears only on `u0`/`i0` segments where
endianness is meaningless. The target-authority contract from `hir.zig:13167` is
never observed surviving HIR -> IR -> CTFE -> ZIR -> runtime. With S1, `native`
is the least-verified axis in the feature.

### S9. LOW-MEDIUM — decision needed: non-byte-aligned frames accept arbitrary trailing bits

`pattern_binary_packed_width_case_test.zap:15-21` with `ir.zig:33194` jointly
specify that an 18-bit pattern matches a 3-byte input regardless of the 6 padding
bits while rejecting 2 and 4 bytes. Pinned precisely and non-vacuously, but the
rule gives every non-byte-multiple pattern an unvalidated attacker-controlled
tail of up to 7 bits — `<<version::u3, length::u10, flags::u5>>` accepts 64
distinct byte-strings as the same message. Erlang does not match an 18-bit
pattern against a 24-bit binary. Only remainder 2 is covered; 1 and 7 untested.
If intentional, state it in the acceptance criteria.

### Guard-dominance gap (from the critic's helper)

`task474FindCompleteBinaryArtifactGuard` (`src/ir.zig:31465-31520`) compares
`BinReadInt`, `BinSlice`, `BinReadUtf8`, `allocation_count`, and value
materialization between the full stream and the guard body — but performs **no**
`BinLenCheck`/`range_checks` comparison, and the five
`Task474FrameGuardDoesNotDominate*` tags do not cover range checks. The
`frame_dominance` vacuity precondition (`:33494-33497`) requires
`integer_read_count`, `slice_count`, `utf8_read_count`, and `allocation_count`
nonzero but not `range_check_count`, so a fixture emitting zero `bin_len_check`
would pass the vacuity gate.

### Verified sound by the security critic (do not re-litigate)

Every expected value in all eight `.zap` files recomputed and correct, including
the little-endian 12-bit nibble geometry, mutually consistent with CTFE anchors
and the Sema cell. One-bit discrimination present at every frame boundary
(u65 64/71, u129 128/135, i129 128/135, u65535 65534/65535).
`classify_repeated_u65535`'s three negative controls each defeat a *different*
truncation. i65535 MIN/MIN+1/0/MAX with both ordering directions. The HIR 2x2
target matrix genuinely decorrelates endianness from pointer width. The CTFE
guarded decode is hardware-enforced (PROT_NONE both sides, slice starting inside
the lower guard, `.unmap` before comparison). IR guard dominance is real and
byte-exact for the artifacts it does compare, with genuine anti-vacuity
preconditions. Occurrence identity correctly splits row-local unification from
lexical pins. The canonical-domain child resolves all 131,072 names with
pairwise-distinct TypeIds and replays allocation-free.

## Remediation progress

- **S1 (BLOCKING) — FIXED.** The two unfalsifiable `.native` anchors are replaced
  by (a) `CTFE refuses a residual native endianness`, asserting
  `error.CtfeNativeEndiannessUnresolved` across signed x aligned/unaligned,
  matching the ZIR builder's existing refusal contract and HIR's sole ownership
  of normalization; and (b) `CTFE resolves u12 endianness from the segment, not
  the host`, which pins `.big -> 0xABC` and `.little -> 0xCAB` as **literals**,
  so no host-authority implementation can satisfy both from one host. The
  zero-width clamped-offset child no longer smuggles `.native` in. No
  `builtin.cpu.arch.endian()` remains in any task-474 expectation.

Remaining, in intended order: S3 (parser rejection set + acceptance test + wrap
values), S5 (dynamic slice bounds shortage rows), S2/S4 (Sema negative controls),
S6/S7/S8, guard-dominance range-check gap, then P1/P2 and P3-P8.

S9 and the wide-parameter scope question need a decision, not a fix.

- **S3 (HIGH) — FIXED.** The six hand-written parser rejection tests are replaced
  by a 12-row table covering the full dangerous set: both over-domain spellings,
  the two accumulator-wrap values the critic asked for (`u4294967296` -> 0 in a
  u32, `u65552` -> 16 in a u16), both leading-zero shapes, **both `u00`/`i00`
  zero-width-collapse shapes**, `u00065535`, and all three underscore shapes.
  Spans are derived from the spelling length rather than hand-counted.
  A new acceptance test asserts 20 canonical spellings parse with no diagnostic
  and carry exactly the signedness and width they name, including both domain
  endpoints -- which is the only thing that can catch an over-eager guard such as
  `if (bits >= 65535) reject`.

- **S5 (MEDIUM-HIGH) — FIXED.** Both dynamic suites gain a shortage test whose
  declared length genuinely exceeds the remaining input (`"\x04ab\xA5"`,
  `"\xFFab\xA5"`, `"\xFF"`), plus `"\xFF\xA5"` where `1 + 255` overflows a u8
  cursor back to 0 and would read as "fits". Every pre-existing shortage row left
  the body slice exactly satisfiable, so the arm only ever failed on the trailing
  `u8` and a missing or wrapping slice bounds check passed all six assertions.

- **S2 (HIGH) — FIXED.** Added `p007RefuteIntegerResult`, which asserts a decoded
  value is NOT equal to a comparand, and used it on the maximum-width sparse cell
  against a value differing in exactly the interior bit 32767. Every other
  runtime assertion in the proof is `cmp_eq(...) == true`, which a wide `cmp_eq`
  folding to `true` (one-limb comparison, or interning two distinct 65535-bit
  constants) and a `cond_branch` silently dropping its then-body both satisfy
  while exiting 0. One assertion that must come out FALSE separates "compared
  correctly" from "answered true", and closes both holes at once.

- **S4 (HIGH) — FIXED.** The repeated-129 cell's two reads are deliberately
  constructed to be equal, so their equality assertion is also satisfied by a
  route or Sema-level CSE that ignores `.offset` and returns read 1's value
  twice. Added a third read at byte offset 1, whose set bytes fall at
  read-relative bit positions 55/120/128 (value bits 73/8/0), asserted for its
  own exact value and then refuted against the first read's value. Ignoring the
  offset now turns a pass into a failure.

- **Guard-dominance range-check gap — FIXED.**
  `task474FindCompleteBinaryArtifactGuard` now compares `BinLenCheck` artifacts
  between the full instruction stream and the guard body, with a new
  `Task474FrameGuardDoesNotDominateRangeChecks` tag. The struct already collected
  `range_checks`; the dominance check simply never consulted them, so a bounds
  check hoisted above the complete-frame guard (running on input the guard has
  not yet accepted) or left outside it entirely (a check the guarded path never
  performs) was invisible.
  The `frame_dominance` vacuity precondition now also requires
  `range_check_count != 0`, closing the hole where a fixture emitting zero
  `bin_len_check` instructions passed the anti-vacuity gate.

- **S6 (MEDIUM) — FIXED.** Added a differentiation test asserting the four route
  kinds produce pairwise-distinct observations and that big- vs little-endian
  routes differ. Every existing cell only compared a route against *itself at
  another width*, so a lowering emitting one fixed route for everything passed
  all 16. Signedness is deliberately **not** asserted here and the exclusion is
  documented: it can legitimately ride on the reified result type, which is an
  operand reference rather than a tag or immediate, and `P007RouteObservation`
  captures neither -- asserting it would risk a false failure. The Sema cells
  already prove signedness end to end via the `typeof` check in
  `p007AssertExactIntegerResult`.

- **S7 (MEDIUM) — FIXED.** The rollback fixture's failing clause now carries
  real binders on both sides of the `.native` segment (`leading::i24-big`,
  `trailing::u65-little`), and the retry is compared against a builder that
  never saw the failure -- segment for segment, including each `fresh_bind`'s
  name, canonical `BindingId`, and span. With only literal segments there was no
  binder to disagree about, so an implementation registering binders left to
  right and returning on the failing segment without unwinding was invisible.
  The hand-counted `native_span` is now derived from the source text, so the
  fixture could gain binders without the assertion silently drifting.

### Correction to the round-2 verification

An earlier pass reported "zero compile errors" for the critic fixes. That was
wrong. The grep used was `error:.*\.zig:[0-9]+:[0-9]+`, which puts `error:`
*before* the path; Zig emits `src/parser.zig:10501:49: error: ...`, so the
pattern could never match and the count was meaningless rather than reassuring.

Two real compile errors were hiding behind it, both in the new parser acceptance
test: `ast.BinarySegment.type_spec` is not optional, so the `orelse` was invalid,
and the helper named a nonexistent `ast.BinaryTypeSpec` instead of
`ast.BinarySegmentType`. Both fixed; the correct pattern is
`\.zig:[0-9]+:[0-9]+: error:`.

This is the second time a syntax-only or malformed check gave false confidence
here (the first was `zig ast-check` accepting a `.bind` union variant that does
not exist). Compile verification for this checkpoint must use the path-first
pattern and must confirm the expected test *names* appear in the log, not merely
that a failure count is zero -- a step that fails to build reports zero test
failures, which reads identically to success.

### Round-3 verification (after the compile-error correction)

Checked with the path-first pattern and by confirming expected test names appear:

- Module layer: **0 compile errors** in both modes; 87 failures (Debug) / 85
  (ReleaseFast), **all** `P0-07 task 474`, zero non-474.
- Source suites: **16/16 valid semantic reds**, 0 disqualified, identical across
  Debug and ReleaseFast.
- New tests confirmed present in the log: the parser rejection table, both CTFE
  `.native` tests, the route-differentiation test, and the HIR transactional
  test. `parser accepts every canonical integer width` is correctly **absent
  from the failure list because it passes** -- the Debug passing count moved
  33 -> 34, which is the expected single new green. It is a regression guard
  against over-rejection, not a red.

Eight findings fixed and verified: S1-S7 plus the guard-dominance range-check
gap. Remaining: S8, and the performance set (P1-P8).

- **S8 (MEDIUM) — FIXED.** Both packed suites gain
  `native endianness decodes a byte-symmetric value end to end`, exercising
  `-native` on a `u16` -- a field where endianness is actually meaningful --
  through HIR -> IR -> CTFE -> ZIR -> runtime. Previously `-native` appeared only
  on `u0`/`i0` segments, where endianness is meaningless.

  The fixture is byte-symmetric (`\xAB\xAB`, decimal 43947), so it decodes to the
  same integer under either endianness and the assertion does not depend on which
  host runs the suite -- the mistake S1 was made of. Target authority itself is
  already proven by the HIR four-target matrix; what was missing was any
  end-to-end exercise of the `native` path on a meaningful width.

  It found a defect on its first run: five of the six rows pass, but
  `classify_native_u16("\xAB\xAB\x55\x00")` returns `:exact` where the frame
  should reject the trailing extra byte. Assertion count for the packed case
  suite moved 13 -> 14, with row 14 being the new test.

- **P1 (SEV-1) — FIXED as planned (partial accept).** The eight scenario
  families now spawn **one child each instead of 116 total**. Each child loops
  its rows in-process via `runCtfeScenarioRowsForTest`, giving every row its own
  fresh `CtfeChildDebugAllocator` -- byte-identical per-row leak attribution to
  what the per-row processes provided -- and continuing past a failing row so one
  defect still cannot mask the rest. That removes ~108 image loads, roughly
  150 s of pure startup per `zig build test`, and with it the 116 x 120 s hang
  tail the critic flagged.

  The four per-row environment keys had no remaining consumer and were removed;
  two inline scenario lists were promoted to named constants so the child runners
  could loop them.

  **The 20 guarded-boundary spawns are deliberately left alone.** Those rows
  install PROT_NONE guards and the behaviour under test *is* SIGSEGV, so batching
  them behind stderr row markers -- the critic's suggestion -- would let the first
  trap kill the child and mask the other 19. That trades real isolation for 26 s
  and reintroduces exactly the masking the four-way suite split exists to
  prevent.

  Verified: 0 compile errors, and
  `CTFE signed 63-bit rows are independently contained` still reports its
  intended red through the new in-process path.

- **P2 (SEV-1) — FIXED.** The sweep now asserts a wall-clock budget and fails
  with a named `error.CanonicalIntegerDomainSweepExceededTimeBudget`, printing
  observed vs budgeted milliseconds. The misleading comment claiming the affine
  ceilings "reject quadratic publication work" is corrected to say what they
  actually bound -- allocator work and storage -- and to point at the budget for
  the comparison-shaped case.

  A wall-clock assertion is a deliberate choice, not a shortcut. The quantity
  that goes quadratic here is `typeStructEq` calls inside `addType`'s linear
  dedup, and no *production-visible* value tracks it; counting it would mean
  adding a test-only observer counter to production `TypeStore`, which is the
  exact anti-pattern the R4-F3 hygiene checkpoint removed from `src/ir.zig`. The
  budget separates shapes rather than measuring performance: a linear path
  finishes this sweep in well under a second and a quadratic one takes minutes,
  so 30 s sits ~2 orders of magnitude above one and ~1 below the other. That
  margin is what keeps it from being load- or machine-sensitive.

  The critic's actual complaint was that a quadratic implementation surfaces as
  the harness's generic 120 s timeout, indistinguishable from a hang. It now
  surfaces as a named, self-describing failure.

## Blocking findings: all clear

S1-S8, the guard-dominance range-check gap, P1 and P2 are fixed and
compile-verified. Remaining are SEV-2/3 only: P3 (width-derived immediate
normalization), P4 (undeclared instruction budgets wearing buffer-size
costumes), P5 (builtin alias-table coupling), P6 (unpinned decision-script BFS
cost), P7 (dead child fixture no guard test can catch), P8 (duplicated stderr
drain helper).

- **P8 (SEV-3) — FIXED.** `checkBufferedLimits` carried a byte-identical copy of
  `drainStderrOnly`'s stderr capture/toss/overflow block. It now calls the
  helper, so a correction to truncation or overflow accounting cannot land on
  only one of the two paths.

- **P7 (SEV-3) — dead code removed; the coverage gap it implied is recorded, not
  faked.** The three `stdout_eof_live_stderr_*` declarations had no referent and
  were absent from the `child_names` guard array, so the "every child fixture has
  one exact quoted test name" test could never catch them. Deleted.

  **Follow-up (not task 474):** `Runner.finishPrematureTermination` and its
  live-stderr drain still have no test driving them. That is a real gap in the
  containment harness, and it matters because the harness is what makes the
  panicking child rows count as evidence rather than crashes. It belongs with the
  harness, not with arbitrary-width binary integers -- writing it means driving
  stdout EOF while stderr stays live through the test-server protocol. Recorded
  here so deleting the fixture does not erase the fact that the path is
  uncovered.

- **P5 (SEV-2) — FIXED.** `expectOnlyCanonicalAliases` no longer pins the
  builtin alias table. It required multiplicity exactly 2 at 64 bits and exactly
  1 at every other width, so adding a `c_int` alias at 32 bits or a second
  64-bit alias would have failed the whole 131,072-name sweep for a reason
  unrelated to arbitrary-width integers. It now asserts only that a present
  descriptor carries at least one spelling.

  The sweep's real guarantees are identity, not multiplicity -- one stable
  `TypeId` per `(signedness, bits)` descriptor and no collisions between
  distinct descriptors -- and both are asserted directly against resolved ids,
  so they hold however many spellings reach a descriptor.

Verified: 0 compile errors across P5, P7 and P8.

- **P3 (SEV-2) — FIXED.** Route comparison now normalizes any width-*derived*
  immediate, not just the one literally equal to `bits`:
  `p007IsWidthDerivedImmediate` also recognizes the byte count `ceil(bits/8)`,
  the 64-bit limb count, an end position for any sub-byte start offset, and the
  trailing-mask width that pairs with it. Those are legitimate ways to lower a
  read; the check exists to catch a route whose *shape* changes with width, not
  one that mentions the width twice.

- **P4 (SEV-2) — FIXED.** Both instruction budgets are now documented as real
  ceilings rather than incidental array sizes, and an overrun reports
  `Task474IntegerRouteExceededInstructionBudget`,
  `Task474IntegerRouteExceededCaptureBudget`, or
  `Task474SegmentLoweringExceededInstructionBudget` -- printing observed vs
  budgeted -- instead of a bare `TestUnexpectedResult` that read like a broken
  harness. Genuine harness confusion (captures exceeding total emissions) still
  reports `TestUnexpectedResult`, so the two causes stay distinguishable.

- **P6 (SEV-2) — FIXED.** Per-path decision-script exploration is pinned to
  `INTEGER_PUBLICATION_EXPECTED_SCRIPTS_PER_PATH_FOR_TEST = 64`, well under the
  1024 hard cap. The BFS fans out one child per remaining failable operation for
  every script that still succeeds, so its reachable set is the power set of
  rejection positions -- and the more fault-tolerant publication becomes, the
  closer it creeps to the cap, where the run would die on
  `ExpectedBoundedIntegerPublicationScriptCount` rather than reporting anything
  useful. Crossing 64 now says publication's failure surface changed shape.

## Round 1 complete

All 17 findings fixed and compile-verified: S1-S8, the guard-dominance
range-check gap, and P1-P8. Next: full Debug/ReleaseFast re-verification,
re-freeze the 17 authorized paths, and a second independent critic round on the
exact bytes.

Still requiring a decision rather than a fix:
  - S9: whether a non-byte-aligned frame should accept an arbitrary trailing
    partial byte (Erlang refuses; the current spec accepts 64 distinct
    byte-strings as one message).
  - Whether an 8192-byte integer as a first-class Zap *parameter* type belongs
    in task 474 or in its own task.

### Correction: P2's first implementation did not compile

The P2 sweep budget was written with `std.time.Timer`, which does not exist in
this fork -- `std/time.zig` carries only unit constants. It now uses
`std.Io.Clock.Timestamp.now(io, .awake)` and `durationTo`, the monotonic clock
the rest of the tree already uses, so a suspended machine cannot inflate the
measurement into a false budget failure.

**Why the earlier verification passed anyway:** those per-finding builds all
shared one `--cache-dir`, and a stale cached artifact for `src/types.zig` was
reused instead of recompiling. The evidence script caught it immediately because
it builds each run in a fresh snapshot directory with its own caches.

Verification rule, in addition to the path-first grep and the expected-test-name
check: **per-finding compile checks must use a fresh cache directory**, or they
can report success for bytes they never compiled.

# Critic round 2

Both critics re-reviewed the re-frozen bytes. Round-1 fixes verified CLOSED:
S1 (CTFE native, with every anchor re-derived), S3 (parser, acceptance test
confirmed non-vacuous), S4 (the {73, 8, 0} arithmetic independently confirmed
correct), S5, S8, S9/guard-dominance, P5, P7, P8.

## Blocking findings — two of the three were defects in MY round-1 fixes

**R2-1. HIR rollback test was unsatisfiable (regression I introduced).** Adding
binders to the fixture left the retry loop calling
`expectTask474BinaryLiteralPatternPreserved` on *every* segment, and that helper
hard-requires an integer literal. Segment 0 is now `leading`, a bind, so the test
would fail with a harness error the moment production became correct -- reading
like a production defect. **FIXED:** the literal check now selects on source
shape via `task474BinarySegmentIsIntegerLiteral`, with a guard asserting exactly
one literal segment so the selection cannot silently apply to nothing.

**R2-2. The dropped-then-body hole was still open.** `p007RefuteIntegerResult`
closed the wide-`cmp_eq`-folds-to-true half but not this one: the refutation
reaches the runtime through the same `cond_branch`, and in a passing run every
assertion takes the *else* arm. If then-bodies are dropped at emission, nothing
can fire and the binary exits 0. A sentinel checked by another assert does not
help -- that check's then-body is dropped too. **FIXED:** the success signal
itself moved into a then-body. `p007EmitThenBodyExecutionProof` guards `exit(0)`
behind a trivially true condition with `exit(1)` following the branch, so a run
that drops then-bodies falls through and fails.

**R2-3. My P1 fix did not preserve the property it claimed (perf critic).** The
per-row `defer deinitCtfeChildDebugAllocator` *panics* on leak, aborting the
child inside a row's teardown and dropping every later row -- up to 20 masked in
the 21-row family, exactly the isolation that justified collapsing the spawns.
Attribution was degraded too: the trace points at a shared frame identical for
every row. **FIXED:** `deinit()` is called inline, a `.leak` is reported by name
as a failed row and the sweep continues, and each row prints its label *before*
running so a hard failure still identifies it.

## Corrections to my own reasoning

- **My guarded-spawn rationale was wrong.** I argued the ~20-26 guarded-boundary
  spawns must stay because those rows "expect SIGSEGV". They do not: the guard
  pages exist so a defect traps instead of silently reading padding, and a
  correct run never faults. Containment is still needed -- an in-process SIGSEGV
  kills the runner -- but that is a *family*-level need, identical to the argument
  that collapsed the other 116. The critic is right; collapsing them to 3 costs
  only "which row trapped", which the row-label print now recovers.

## Recorded, not yet fixed (non-blocking)

- P3 over-normalizes: `byte_count * 8 - width == 0` for byte-multiple widths, so
  every zero immediate counts as width-derived and the
  `normalized_width_immediate_count > 0` liveness gate proves nothing in the
  aligned cells. Also asymmetric across compared pairs.
- Duplicated 33-line immediate-collection block at `src/zir_builder.zig:13918`
  and `:14303` -- the same class of defect P8 removed, in a new place.
- P4: the affine capture overrun still returns `TestUnexpectedResult`; the 32
  per-route vs 96/6-segment budgets can contradict each other.
- 6 uncollapsed zero-width spawns in `src/types.zig`, and 26 guarded spawns.
- Two dead helpers in `src/ctfe.zig` (`storeCtIntegerScenarioResultForTest`,
  `loadCtIntegerScenarioResultForTest`).
- `expectOnlyCanonicalAliases` is now a no-op duplicating a check in `capture`.

- **R2 P3 — FIXED, by restructuring rather than patching.** Classifying each
  immediate independently cannot work: the derived quantities collide with
  ordinary small constants at some widths and not others (at 65535 the trailing
  mask is 1 and the limb count 1024; at 65 they are 7 and 2), so a route emitting
  a literal `1` normalizes at one width and not the other and two identical
  routes compare unequal. And for any byte-multiple width the trailing mask is
  `byte_count * 8 - width == 0`, so every zero immediate looked width-derived --
  which made the liveness gate prove nothing in exactly the aligned cells.

  Derivation is now resolved **pairwise**: observations store raw immediates plus
  their width, shape is compared exactly, and an immediate that differs between
  the two widths is accepted only when the same rule (`width`, `byte_count`,
  `limb_count`, `end_position`, `trailing_mask_width`) derives each from its own
  width. The liveness gate became stronger as a result: at least one immediate
  must genuinely *vary* with width and reconcile, rather than merely existing.
  `trailing_mask_width` no longer matches when it is zero.

  The affine path shares one width across all its cells, so it has nothing to
  reconcile -- it records the raw immediate, which keeps a width-dependent
  constant visible instead of erasing it.

Verified: 0 compile errors; the only non-474 failure is the known ledger
commit-set gate.

## Incident: two files gutted by greedy regexes, recovered

While removing dead code I used `re.DOTALL` patterns of the form
`^fn <name>\(.*?\n\}\n\n` to delete whole functions. `.` matches newlines under
DOTALL, and the first `\n}\n\n` those patterns found was thousands of lines
below the intended function.

- `src/ctfe.zig`: 19,390 -> 4,063 lines (~15,300 deleted)
- `src/types.zig`: 25,003 -> 12,717 lines (~12,300 deleted)

Both were caught immediately by the next compile (1106 and 902 errors) and
restored from the most recent evidence snapshot under `.scratchpad/`, which the
harness leaves behind with the overlaid authorized paths. Nothing was lost:
those snapshots carry every round-1 fix, and the only work applied after them
(the P1 leak fix) was re-applied by hand.

**Lesson, recorded as a rule:** never delete a code span with a regex whose
match can cross the span's end. Deleting a top-level function means locating its
declaration line, walking back over its doc comment, walking forward to the
first column-0 `}`, and asserting the span is plausibly small before deleting --
which is how both helpers were finally removed (17 and 18 lines, with a
`span < 60` assertion that would have refused the runaway).

The evidence snapshots doubling as recovery points is worth knowing: each run of
`run-task474-red-evidence.py` leaves a complete copy of all 17 authorized paths.

### State after recovery (0 compile errors, verified)

Applied and verified: R2-1 (HIR literal selection), R2-2 (then-body execution
proof), R2-3 (per-row leak no longer masks later rows), R2-P3 (pairwise width
derivation), P4 residue + affine budgets derived from the per-route ceilings,
and both dead CTFE helpers removed.

**Not applied** -- both non-blocking, both reverted by the restore, and neither
re-attempted after the incident:
  - `expectOnlyCanonicalAliases` is still a no-op duplicating a check in
    `capture`.
  - The 6 zero-width literal-adoption spawns in `src/types.zig` are still one
    child per row, and the ~26 guarded-boundary spawns are still per-row.

# Critic round 3

Both critics verified all four round-2 fixes hold against the bytes, and the
security critic recomputed every bit-level value again and found them all
correct. Neither found a way for a broken implementation to ship silently except
the two coverage gaps below.

## Fixed this round

**R3-A. Four of six route-differentiation pairs were vacuous.**
`P007RouteObservation.width_immediate` is a recorded *input*, not an emission,
and `std.meta.eql` compared it. The test used 65 for unaligned kinds and 72 for
aligned ones, so every aligned-vs-unaligned pair was unequal before a single
instruction was examined -- alignment was enumerated but never tested, and a
lowering that ignored alignment entirely passed all six. **FIXED:** all kinds are
now observed at one shared byte-multiple width, and comparison goes through
`p007RouteShapesMatch`, which compares only what was emitted.

**R3-C. The rollback comparison could not fail.** Every field it compares is a
pure function of the AST plus the *immutable* collector graph -- `binding_id`
comes from a read-only `graph.patternOccurrence` lookup -- so the
"registers binders left to right without unwinding" defect my comment described
is not observable, and in this architecture not expressible: `HirBuilder` holds
no binder registry at that level. **FIXED by narrowing the claim, not by faking
a check.** The comment now states exactly what the comparison proves (the retry
reproduces the same lowering; a builder caching per-compile state feeding those
fields would be caught), what it does not (binder-registry rollback), and that
the transactional property actually proven here is the diagnostic one.

**Perf: my cost model was wrong by ~50x, and my leak justification was fiction.**
Measured re-exec of the test image is ~0.02 s, not the ~1.3 s an earlier round
reported -- that figure was the panic path symbolicating DWARF, which a healthy
child never touches. So the collapse saved a few seconds, not ~150. And every
row body opens its own arena over the per-row allocator, so the probe sees arena
chunk pairs and cannot report a row's own leak. Both claims corrected in the
comment; the collapse is still right, on the honest grounds that 116 processes
for 116 microsecond decodes is the wrong shape, and containment is a
*family*-level need.

**Perf: the derived affine budgets were off by the intercept.** `1 + 6*32 = 193
> 192` -- the same off-by-one contradiction the derivation was introduced to
remove. Both budgets now carry `p007_affine_scaffold_instructions`.

**The guarded spawns should stay, on grounds I had wrong twice.** Not because
those rows "expect SIGSEGV" (round 2 corrected that), and not because collapsing
them saves meaningful time (round 3 measured ~0.6-1.0 s for all 32). Because a
guard-page fault is *hard process death*: one-per-row is the only structure that
both attributes the fault and continues. Recorded so the reasoning stops
drifting.

## Open, recorded

- **R3-B (specification decision, not a defect).** The width-varying gate
  requires a plain `.int` immediate, so a lowering carrying the width in a
  reified-type operand would fail a *correct* implementation -- contradicting the
  sibling test's own exemption for signedness on exactly that carrier. This is
  over-specification, and settling it means deciding how the width is meant to
  reach the route before production is written.
- The duplicated immediate-collection block at `src/zir_builder.zig` (~50 lines
  across three near-identical blocks between `p007CollectRouteObservation` and
  `p007ObserveAffineIntegerRoutes`) is still unaddressed.
- `INTEGER_PUBLICATION_MAX_SCRIPT_COUNT_FOR_TEST = 1024` gives a ~136 KB stack
  frame against an enforced expectation of 64.
- The Sema proof is gated on task 475, not 474: `ir.ZigType` has no `int` field,
  so the strongest test in the set stays red after this task is correct.

## Duplication finally addressed (flagged in rounds 2 and 3)

`p007CollectRouteObservation` and `p007ObserveAffineIntegerRoutes` walked the
same emission window with ~50 duplicated lines across three near-identical
blocks. Now single-sourced:

- `p007ReadEmittedInstruction` -- the tag read, the `zir_builder_get_inst_int`
  switch, and its error handling. `zir_builder_get_inst_int` is down to one call
  site (plus its extern declaration), so a correction to the inspection call
  cannot land on only one observer.
- `p007RelativeInstructionIndex` -- the window bounds check and relative
  conversion. Only the check and conversion are shared, not the whole walk: the
  route observer tracks its destination inside that loop, and forcing both
  through one callback-shaped helper would have been worse than the duplication.

Verified: 0 compile errors, only the known ledger-gate failure.

# Critic round 4 (focused delta)

Scoped to the three files changed since round 3, with the fourteen unchanged
files' hashes supplied so the critic could read them only if a change could
affect them. Verdict: changes 2-5 behavior-preserving and clean; change 1 fixed
as claimed but introduced one seam.

**R4-1. The route fix narrowed a coverage axis. FIXED.** Observing all four
kinds at one shared width made all six pairs genuine, but moving that pair to a
single byte-multiple width left static-vs-dynamic offset discrimination asserted
*only* in the byte-multiple regime -- and those pairs are the only assertion in
the checkpoint that a dynamic offset is threaded at all. A lowering with a
correct byte-multiple fast path plus a bit-granular path that ignored the offset
entirely would have passed everything: the width-independence test only compares
a kind against itself, and both executable dynamic-offset cells use offset value
0. The block now runs over `{65, 72}`, so each iteration still shares one width
(keeping all six pairs live) while both regimes are covered.

**R4-4. One clause of the narrowed rollback comment still overclaimed. FIXED.**
Saying the binder-rollback defect is "not expressible in this architecture" was
wrong: `collectFunctionBinaryBindingsBudgeted` appends to
`current_binary_bindings` left to right while bumping `next_local` and can fail
mid-loop without unwinding -- exactly the defect shape, one level above
`compileParamPattern`. The comment now says it is not observable *here* and
names where it does live, so covering it means testing that pass rather than
extending this comparison.

Cleared by the critic: `p007ReadEmittedInstruction` and
`p007RelativeInstructionIndex` verified behavior-identical at both call sites
(including that `error_ref` is still caught, since it always exceeds any u32
count); the diagnostic assertion the rollback comment points to confirmed
load-bearing rather than tautological; every claim in the corrected
cost/leak/guarded-spawn comments confirmed accurate, including the 116-row
arithmetic.

Also confirmed: excluding `width_immediate` from `p007RouteShapesMatch` cannot
weaken anything, because the predicate gates a *failure* -- dropping a compared
field can only make the test fail more readily, never pass more readily.

## Recorded, out of delta scope

`P007AffineRouteObservation` has no `has_integer_immediate` array, so its
`normalized_integer_immediates` conflates "no immediate" with "immediate 0", and
the field name is stale (it stores raw values now). Pre-existing; the route
observation already carries the flag array that fixes this shape.

# COMMITTED

`f08fc4a0 test(p007): specify arbitrary-width binary integers red-first`

17 authorized paths, 16,135 insertions. Boundary verified before commit:
`build.zig`, `CLAUDE.md`, `AGENTS.md`, `.codex/config.toml`, `src/runtime.zig`
and `tools/zap_addr2line_test.zig` all remained unstaged, along with the
unfinished CD-07 work. Whitespace clean.

Final evidence on the committed bytes, both modes: 0 compile errors, 0 non-474
failures, 87/85 task-474 failures, 16/16 source-suite rows valid semantic reds.

## Carried forward to task 475

Decisions, not defects -- each changes what the tests should say:
  1. Whether the segment width reaches the route as a plain integer immediate
     or a reified-type operand. The width-varying gate currently requires the
     former and would fail a correct lowering doing the latter, contradicting
     the sibling test's own exemption for signedness on that exact carrier.
  2. Whether a non-byte-aligned frame should accept an arbitrary trailing
     partial byte. Erlang refuses to match an 18-bit pattern against 24 bits;
     the current spec accepts 64 distinct byte-strings as one message. Both
     layers now encode the permissive rule, so changing it means changing them.
  3. Whether an 8192-byte integer as a first-class Zap *parameter* type belongs
     in task 474 or its own task (`pattern_binary_wide_width_head_test.zap`
     requires it crossing `:zig.Kernel.lt`).

Known gaps, recorded rather than papered over:
  * `Runner.finishPrematureTermination` and its live-stderr drain have no test.
    This matters more than its severity suggests: the containment harness is
    what makes panicking child rows count as evidence rather than crashes.
  * `P007AffineRouteObservation` lacks a `has_integer_immediate` array, so it
    conflates "no immediate" with "immediate 0"; its
    `normalized_integer_immediates` field name is stale.
  * `INTEGER_PUBLICATION_MAX_SCRIPT_COUNT_FOR_TEST = 1024` gives a ~136 KB stack
    frame against an enforced expectation of 64.
  * The Sema proof is gated on task 475, not 474 -- `ir.ZigType` has no `int`
    field, so the strongest test in the set stays red after this task is done.
  * ~26 guarded-boundary spawns remain one child per row. Correct as-is: a
    guard-page fault is hard process death, so one-per-row is the only shape
    that both attributes the fault and continues.

## Verification rules earned the hard way in this checkpoint

  1. `zig ast-check` is syntax-only. It accepted a `.bind` union variant that
     does not exist.
  2. Zig emits `path:line:col: error:` -- a grep with `error:` first silently
     matches nothing and reads as success.
  3. A build step that fails to *compile* reports zero test failures, which
     looks identical to passing. Confirm expected test *names* appear.
  4. Per-finding compile checks need a fresh `--cache-dir`; a shared one served
     a stale artifact and reported success for bytes it never compiled.
  5. Never delete a code span with a regex that can match past the span's end.
     Locate the declaration, walk to the first column-0 `}`, and assert the span
     is plausibly small first.
  6. Each `run-task474-red-evidence.py` run leaves a complete copy of all 17
     authorized paths under `.scratchpad/` -- these are recovery points.
