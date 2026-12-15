//! Pooled fixed-reservation fiber stacks for the Zap concurrency kernel.
//!
//! Phase 1 item 1.1 of `docs/concurrency-implementation-plan.md` (job P1-J1),
//! implementing the binding design consequence A.2.1: **pooling is
//! mandatory**. E9 (`docs/concurrency-bench-results.md`) measured a fresh
//! stack (mmap + guard mprotect + first-page fault + munmap) at 1,646 ns
//! against an 8.99 ns spawn on a pooled stack — a 183× penalty that alone
//! consumes the entire sub-µs spawn budget. The spawn hot path therefore
//! never calls mmap: stacks come from this pool's free list, and fresh
//! mapping happens only on pool growth.
//!
//! ## Reservation shape
//!
//! Every stack is one anonymous private mapping laid out as:
//!
//! ```
//!   low addresses                                        high addresses
//!   +------------------+--------------------------------------------+
//!   | guard page       | usable stack bytes (grow downward from top)|
//!   | PROT_NONE        | READ|WRITE, committed lazily on first touch|
//!   +------------------+--------------------------------------------+
//! ```
//!
//! The guard page sits at the LOW end because stacks grow downward: an
//! overflow runs off the low end of the usable range and faults on the
//! guard page instead of silently corrupting an adjacent mapping.
//!
//! ## Lazy commit: fault-commit, not mprotect-on-acquire
//!
//! The usable range is mapped `READ|WRITE` up front and relies on the OS
//! committing anonymous pages on first touch (fault-commit). The rejected
//! alternative — reserving `PROT_NONE` and `mprotect`ing the usable range
//! on acquisition — would put a syscall on the pool-hit path and destroy
//! the E9 9 ns pooled-spawn floor this pool exists to preserve. E9's
//! measurement harness (`docs/concurrency-bench-results.md`) used this
//! exact fault-commit shape, so the recorded floor numbers price it.
//!
//! ## Free-list bounding: live-stack high-watermark
//!
//! The free list mirrors the ARC manager's empty-slab cache policy
//! (`src/memory/arc/manager.zig`, `SizeClass`/`emptyCacheCap`): the cache
//! cap derives from `live_stack_peak`, the most stacks that were ever
//! simultaneously acquired, so cached stacks can only exist strictly below
//! a live level the process already reached while the stacks held real
//! fiber frames — peak reservation is set by live demand, never by
//! caching. The structural invariant `live_stack_count + cached_stack_count
//! <= live_stack_peak` holds at all times because `acquire` reuses a cached
//! stack before it ever maps a fresh one (a fresh mmap only happens while
//! the cache is empty) and a release either moves a stack from live to
//! cached (total unchanged) or unmaps it (total shrinks).
//!
//! The A.4 item 3 stack-RSS-decay question — whether and where committed
//! stack pages `madvise` back to the OS — is DECIDED as of P6-J4 (plan
//! item 6.4), split by call shape:
//!
//!   * **Hibernate (`Process.hibernate`) DOES decommit.** An explicitly
//!     idle process's committed pages below its parked frame are released
//!     via `decommitBelowStackPointer` (Darwin `MADV_FREE_REUSABLE`,
//!     Linux `MADV_DONTNEED` — see `decommitRange` for the exact
//!     semantics) and recommit by fault on wake. The process itself
//!     signals long idleness, so the refault cost is off any hot path.
//!   * **After a deep call, the process DISCARDS its dead stack.** A
//!     process that has just returned from a call known to be deep — a TLS
//!     handshake, whose `tls.Server.init` frame alone is ~544 KiB, every
//!     page probed — asks its core to drop everything below its frame
//!     (`Scheduler.ProcessContext.discardDeadStack` →
//!     `discardBelowStackPointer`). Discard, not decommit: those frames
//!     hold key-derived values, and Darwin's `MADV_FREE_REUSABLE` keeps a
//!     page readable and resident until reclaimed, so Darwin re-maps the
//!     range instead (see `discardRange`). The caller names the deep call,
//!     so no shallow call pays the syscall.
//!   * **Release-to-cache decommits CONDITIONALLY, as of P0-14.** This
//!     reverses the original P6-J4 decision, on the workload that
//!     decision named in advance — but only for the releases where the
//!     reversal actually buys something.
//!
//!     The P6-J4 reasoning was: the pool's design invariant is ZERO
//!     syscalls on the acquire/release fast path (the E9 8.99 ns
//!     pooled-spawn floor above), and spawn/die-storm workloads — the
//!     shape that populates the cache — reuse the pages immediately, so
//!     a release-madvise would buy nothing and cost a syscall plus
//!     refaults per cycle. That reasoning rested on cached pages being
//!     CHEAP TO KEEP, which was true while a shallow fiber only ever
//!     faulted in the few KiB it used.
//!
//!     Stack probing ends that. A probed prologue touches every stride
//!     on the way down — that touching is exactly what makes the guard
//!     reachable and the whole isolation boundary work — so ONE deep
//!     call commits the entire depth it descended through, and the
//!     cache then retains it. Measured: an 11.67x
//!     `fiber_stack_rss_bytes` regression against the W0 baseline.
//!
//!     P6-J4 explicitly recorded the escape hatch ("if a future workload
//!     shows long-idle caches dominating RSS, the decommit primitive
//!     below is the ready-made mechanism to apply at `release`").
//!     Probing is that workload, so `release` calls
//!     `decommitCachedStack` — the same `decommitRange` hibernate uses —
//!     over the whole usable range, before writing the free-list node.
//!     The mapping and guard survive; only residency goes, and the next
//!     tenant re-faults exactly the pages it actually touches.
//!
//!     BUT NOT ON EVERY RELEASE, and the P6-J4 reasoning is why. The
//!     round-2 form of this remediation was unconditional, and measured
//!     at 1539–8321 ns per release against a 0–2 ns floor — a fixed
//!     syscall cost that a tenant which committed NOTHING still paid in
//!     full. Charging that to the tight spawn/die reuse path makes the
//!     pool slower than the fresh mmap it exists to replace, which is
//!     precisely the trade P6-J4 refused.
//!
//!     So the two halves are both kept: `decommitCachedStack` skips the
//!     syscall while the free list is shallower than
//!     `DECOMMIT_HOT_RESERVE`, and spends it beyond. A stack released
//!     into the reserve is about to be handed straight back out, so its
//!     pages are the ones P6-J4 was right about; a stack that sinks
//!     past the reserve is genuinely idle, so its residency is the RSS
//!     P0-14 was right about. See `DECOMMIT_HOT_RESERVE` for the
//!     measurements, the bound on what the reserve retains, and the two
//!     commit-depth instruments that were built and rejected first.
//!
//!     ### What this costs, stated against the behaviour it replaces
//!
//!     Round 4 corrected how these numbers are READ; round 5 corrected
//!     the numbers themselves in two ways, and the corrections move the
//!     verdict, so the superseded table is not reproduced here.
//!
//!     What round 5 found:
//!
//!       * The harness ran at 256 KiB while production stacks are 1 MiB
//!         (`abi.production_fiber_stack_size`), so the DEEP arm's
//!         557056-byte frame was CLAMPED to 262144. Every "deep" figure
//!         described a tenant less than half the modelled depth. Both
//!         geometries are now swept and the constant is imported.
//!
//!       * The published per-stack figure was DIVIDED TWICE.
//!         `measureArm` already returns ns per stack; the artifact and
//!         this file then divided the worst cell by the working set
//!         again, printing 8296 ns as "~519 ns per stack" and concluding
//!         from the halved number that the cost stays under a fresh
//!         mapping. That conclusion is RETRACTED.
//!
//!       * The fresh-mapping reference was E9's 1646 ns, measured on a
//!         host this one is not. A FRESH arm now measures it here.
//!
//!     ROUND 6 found the round-5 figures did not REPRODUCE. The
//!     published cond/fresh1p at ws=4/8/16 was 4.84 / 6.44 / 8.39;
//!     independent re-runs of the same harness read 2.22 / 3.04 / 3.72,
//!     and 5.95. Two corrections were needed before any magnitude could
//!     be stated:
//!
//!       * The FRESH arms omitted the miss path's fail-closed guard
//!         READBACK (`verifyGuardProtection` — a `mach_vm_region`
//!         syscall), so they priced a cheaper operation than
//!         `StackPool.acquire` performs. Measured here, adding it moves
//!         FRESH1P by +730 ns (2244 -> 2974) and FRESH by +438 ns
//!         (23047 -> 23485), both at 1 MiB over 11 paired samples. The
//!         FRESH columns are the DENOMINATOR of `cond/fresh*`, so
//!         understating them understated how expensive not pooling is.
//!
//!       * The sample count is raised from 7 to 11 and every arm now
//!         publishes min/median/max, so a reader can see the width
//!         rather than a point estimate.
//!
//!     Measured on this machine, ns PER STACK per pooled spawn/die
//!     cycle, at the PRODUCTION 1 MiB geometry, deep
//!     (`crypto.tls.Server.init`-depth) tenants, ACROSS THREE
//!     independent runs of the corrected harness
//!     (`docs/security-remediation/evidence/p0-14/deep-frame-latency.txt`):
//!
//!       working set   no decommit     conditional      FRESH1P   cond/fresh1p
//!                 1    171-207 ns      169-203 ns   2860-6393 ns    0.03-0.06x
//!                 2    167-212 ns      167-213 ns   2847-6429 ns    0.03-0.06x
//!                 4    176-185 ns   9934-10779 ns   2831-5530 ns    1.95-3.51x
//!                 8    196-205 ns  15630-16179 ns   3089-5423 ns    2.93-5.19x
//!                16    211-224 ns  18463-19750 ns   3106-5441 ns    3.47-6.36x
//!
//!     FRESH1P is E9's own measurement shape — mmap, guard mprotect,
//!     guard readback, ONE first-page fault, munmap — measured here
//!     rather than imported. So, stated to the RANGE the runs establish
//!     rather than to any single run's point estimate:
//!
//!       * At or below the reserve the conditional policy is FREE and
//!         the pool is worth having: ~170-215 ns against ~2.8-6.4 us.
//!         This holds in every run, by more than an order of magnitude,
//!         and it is the claim the design rests on.
//!
//!       * PAST THE RESERVE, POOLED REUSE IS SLOWER THAN NOT POOLING for
//!         a deep tenant. The DIRECTION is stable — cond/fresh1p > 1 at
//!         every ws >= 4 point of every run — and the MAGNITUDE is NOT
//!         settled: 1.95x-3.51x at ws=4, 2.93x-5.19x at ws=8,
//!         3.47x-6.36x at ws=16 across three runs, with the intra-run
//!         extremes the artifact prints widening those further. The
//!         round-5 text stated 4.84x / 6.44x / 8.39x as fixed values;
//!         those specific magnitudes are RETRACTED. What is claimed is
//!         the direction and the range.
//!
//!       * The "still under a fresh mapping" claim from rounds 3-4
//!         remains false. It was false because of the double division
//!         and the imported constant, not because anything changed in
//!         the code.
//!
//!     Why that is ACCEPTED rather than fixed by removing the reserve:
//!     the alternative is the UNCONDITIONAL policy, which is worse in
//!     the same region (18882-21352 ns per stack at ws=4..16, against
//!     the conditional's 9934-19750) AND gives up the free region
//!     entirely. The deep-tenant-past-the-reserve cell is a workload
//!     that oscillates over more deep stacks than the reserve holds; for
//!     it, `decommit_hot_reserve = 0` is not the remedy (it is slower
//!     still) and neither is a larger reserve (it trades the latency for
//!     the residency below). Such a workload is better served by not
//!     pooling, and the honest statement is that the pool does not help
//!     it — recorded here, in the ledger verdict, and not netted out.
//!
//!     ### The residual this retains, in bytes
//!
//!     The other side of "free at or below the reserve" is that the
//!     probed frame STAYS RESIDENT there. Measured across working sets
//!     1..16 at both production sizes (`rss-adjudication.txt`,
//!     phys_footprint held by the cache after release,
//!     `crypto.tls.Server.init`-depth tenants). Round 6 raises the sweep
//!     from n=1 to 7 paired interleaved samples per point and publishes
//!     min/max beside the median; the round-5 sweep took ONE sample per
//!     point while the program mandates >= 5, so the residual its model
//!     was fitted to could not be told from noise. In fact the arm is
//!     quantized — every point's min, median and max coincide within a
//!     run — so what is left to publish is the CROSS-RUN spread, and
//!     every cell below is stated as the RANGE over the three runs:
//!
//!       BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
//!       working set   256 KiB stack        1 MiB stack
//!                 1   262144 B             573440 B
//!                 2   524288 B             1163288 B
//!                 3   524288 B             1163288 B
//!                 4   524288 B             1163288 B
//!                 6   524288 B             1179672 B
//!                 8   540696 B             1196056-1212464 B
//!                12   540696 B             1228824-1245232 B
//!                16   540696 B             1261592-1278000 B
//!       END P0-14 RESIDENCY TABLE
//!
//!     Every within-run min/median/max coincides — the quantity is
//!     quantized — so the width above is CROSS-PROCESS variation. It is
//!     zero at thirteen of the sixteen points and exactly 16408 B at the
//!     other three (1 MiB, ws=8/12/16), which is the same quantum the
//!     residual column carries. A cell with a single figure is one every
//!     run agreed on; a cell with a range is one they did not, and the
//!     range is published rather than a favourable end of it. That is
//!     what n=7 samples per point across three processes buys over n=1:
//!     the ability to say the residual is stable rather than to hope it
//!     is, and to say WHERE it is not.
//!
//!     THE FIGURES ABOVE ARE DERIVED FROM THE ARTIFACT, NOT MAINTAINED
//!     BY HAND. `tools/doc_measurement_drift_gate_test.zig` parses this
//!     table and the sweep rows of `rss-adjudication.txt` and fails
//!     `zig build test` if they disagree. Round 8 regenerated that
//!     artifact and did not touch this file, so both of this module's
//!     residency tables drifted — and disagreed with EACH OTHER at
//!     1 MiB / ws=8. The gate exists so a regeneration cannot leave a
//!     shipped table behind again.
//!
//!     THE ROUND-4 BOUND WAS WRONG. This file claimed the retention is
//!     "at most `DECOMMIT_HOT_RESERVE` stacks' committed depth,
//!     INDEPENDENT OF CACHE SIZE" — 2 x 557056 = 1114112 B. The 1 MiB
//!     row exceeds that at EVERY working set from 2 up, and grows
//!     monotonically with the cache. The round-4 artifact's own ws=8
//!     figure (1196056 B) was already over it; the sweep stopped at
//!     three points, which is not enough to show a trend.
//!
//!     THE BOUND:
//!
//!       retained <= min(cached_stack_count, DECOMMIT_HOT_RESERVE)
//!                     x committed_depth
//!                 + cached_stack_count x page_size
//!                 + a few pages of harness overhead
//!
//!     The first term is what the reserve retains — that part of the
//!     round-4 claim survives, with the round-6 correction that the
//!     reserve cannot retain more stacks than the CACHE holds. Round 5
//!     wrote it as `DECOMMIT_HOT_RESERVE x depth` unconditionally and
//!     called the model "exact at all 16 points"; at ws=1 the cache
//!     holds one stack and that form over-predicts by a whole 557056 B
//!     frame, which made the bound unfalsifiable there. THE EXACTNESS
//!     CLAIM IS RETRACTED — the model is an upper bound, tight at some
//!     points and not at others, and the residual column below now
//!     includes ws=1 so a reader can see where.
//!
//!     The second term is the part round 4 missed: every cached stack
//!     keeps its `FreeNode` page resident, because the node lives IN the
//!     stack's own lowest usable page and writing it re-faults that page
//!     immediately after the decommit. So the retention grows by ONE
//!     PAGE per cached stack, and `cached_stack_count` is bounded by
//!     `cacheCapacity` (`live_peak / 2`, clamped to 256), not by the
//!     reserve.
//!
//!     At the 256-stack cache ceiling that second term is 4 MiB on a
//!     16 KiB-page host. It is bounded, it is disclosed, and it is not
//!     the constant the previous text claimed.
//!
//!     An operator who wants the residency back has two mechanisms:
//!     `decommit_hot_reserve = 0` (every release decommits, at the
//!     latency the table above prices) and `trim` (unmaps every cached
//!     stack outright, returning both terms).
//!
//!     No caller invokes `trim` on an idle timer today. That is a known
//!     gap, recorded here and in the ledger rather than papered over.
//!
//! ## The fiber-stack-lifetime invariant (release-side enforcement)
//!
//! From the G2 triage (`docs/concurrency-bench-results.md`) of the
//! Dispatch backend's fiber-lifetime race: **a finished fiber's stack may
//! not be freed or recycled until the finishing fiber has provably left
//! it.** `release` enforces the local half of that invariant structurally:
//! it panics if the caller's own frame lives inside the stack being
//! released, so the API cannot be used to release the stack one is
//! currently executing on. The scheduling half (release only ever happens
//! on the scheduler's stack, after the finishing fiber's final context
//! switch has returned control) is enforced by `fiber_context.zig`, whose
//! `resumeFiber` post-switch path is the only kernel release site.
//!
//! ## Concurrency
//!
//! A `StackPool` is per-scheduler state (plan A.2.1/A.3): it is owned and
//! accessed by exactly one scheduler thread and performs no atomic
//! operations. Cross-scheduler stack traffic is a Phase 4 policy question.
//!
//! ## Toolchain
//!
//! Pure data-structure/syscall code — no fiber context switches — so this
//! file itself has no special compiler requirement; see `concurrency.zig`
//! for the kernel-wide fork-compiler requirement.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

/// DEFAULT for `Options.poison_on_release`: whether `release` fills the
/// usable range with `poison_byte` before the stack enters the cache (or
/// is unmapped). Debug-only: the memset commits every page of the
/// released stack, which is exactly the diagnostic trade-off wanted in
/// Debug (use-after-release of a cached stack reads poison and fails
/// loudly) and exactly wrong for optimized builds.
///
/// A DEFAULT rather than the policy itself, since P0-14 round 6. Poison
/// and decommit are mutually exclusive over the same range — decommitting
/// the poison would defeat the check it exists for — so a pool that
/// poisons never decommits, and while this was a compile-time global that
/// made the entire decommit policy unreachable in Debug. Every round-5
/// decommit cell opened with `if (poison_on_release) return
/// error.SkipZigTest`, and `build.zig` wires only the DEBUG kernel test
/// into `test_step`: six standing assertions about the shipping policy,
/// none of them executing in the suite that reports them green.
///
/// Making it a per-pool option is the same move `decommit_hot_reserve`
/// already made, for the same reason: a policy the cells must be able to
/// vary without rebuilding the kernel in another optimize mode.
pub const default_poison_on_release = builtin.mode == .Debug;

/// Whether the PROCESS-DEFAULT pool poisons on release.
///
/// Kept as the name the kernel's other modules already gate their own
/// Debug-only cells on (`fiber_context.zig`, `panic_guards.zig`), and as
/// what `p014_latency_measure.zig` reads to decide whether its arms are
/// measurable at all — those are genuinely questions about the build, not
/// about a particular pool.
pub const poison_on_release = default_poison_on_release;

/// Fill byte for released stacks in Debug builds. Distinct from common
/// sentinel values (0x00, 0xFF) and from `undefined`'s 0xAA-adjacent
/// patterns is not required — 0xAA is used deliberately so a poisoned
/// pointer/length read from a stale stack is glaringly non-canonical.
pub const poison_byte: u8 = 0xAA;

/// Number of leading and trailing usable bytes sampled by the debug
/// poison-integrity check on cache-hit acquisition.
const poison_sample_length: usize = 64;

/// Default usable stack size (excluding the guard page): 256 KiB, matching
/// the E9 measurement geometry (`docs/concurrency-bench-results.md`
/// `fiber_stack_size`) so the recorded floor numbers stay comparable.
pub const default_usable_size: usize = 256 * 1024;

/// Cache cap = clamp(live_stack_peak / CACHE_PEAK_DIVISOR,
///                   CACHE_RETAIN_FLOOR, CACHE_RETAIN_CEILING).
///
/// * `CACHE_PEAK_DIVISOR = 2` — retain at most half the demonstrated peak,
///   mirroring `EMPTY_CACHE_PEAK_DIVISOR` in `src/memory/arc/manager.zig`.
/// * `CACHE_RETAIN_FLOOR = 2` — small working sets whose peak/2 rounds to
///   0–1 still avoid mmap/munmap thrash when oscillating around one stack.
/// * `CACHE_RETAIN_CEILING = 256` — bounds worst-case idle retention to
///   256 × (usable + guard) reservations (~68 MiB of address space at the
///   256 KiB default; resident bytes stay bounded by pages actually
///   touched). Deliberately more conservative than the ARC slab ceiling
///   (1024 × 64 KiB) because stacks are 4× larger than slabs; revisited by
///   Phase 1.7 per plan Appendix A.4 item 3.
const CACHE_PEAK_DIVISOR: u32 = 2;
const CACHE_RETAIN_FLOOR: u32 = 2;
const CACHE_RETAIN_CEILING: u32 = 256;

/// How many of the most recently released stacks keep their residency
/// instead of being decommitted (P0-14 round 3).
///
/// ## Why the decommit must be conditional
///
/// The round-2 remediation decommitted UNCONDITIONALLY, which put a
/// syscall on a path whose design invariant is zero syscalls (the E9
/// 8.99 ns pooled-spawn floor). Measured on this machine
/// (aarch64-macos, ReleaseFast, 20000 cycles at the 256 KiB default),
/// the `madvise` cost is a FIXED SYSCALL FLOOR, not a walk proportional
/// to what is reclaimed:
///
///   tenant committed   cycle without   cycle with decommit
///   0 bytes                     0 ns              1539 ns
///   1 page                      0 ns              1804 ns
///   3 pages                     0 ns              2573 ns
///   4 pages                     1 ns              3103 ns
///   256 KiB (all)              33 ns              8321 ns
///
/// A tenant that committed NOTHING still paid 1539 ns. So the cost
/// cannot be attributed to the pages being reclaimed, and charging it
/// to every release makes the pool slower than the fresh mmap it exists
/// to replace.
///
/// ## Why the FREE-LIST DEPTH, and not the tenant's commit depth
///
/// The obvious gate is the departing tenant's own commit depth, and two
/// ways of reading it were built and MEASURED before this one:
///
///   * A SENTINEL word planted at a threshold depth on acquire and
///     checked on release. Rejected as UNSOUND, and the test caught it:
///     a probed prologue touches one byte per stride, so a tenant that
///     descends far past the threshold can step over the single marked
///     word without ever writing it. The check then reports "shallow"
///     for a deep tenant — a silent failure to reclaim, which is the
///     original RSS defect with a false alibi.
///
///   * A GUARD BAND of one sentinel per page from the threshold down.
///     Sound, but self-defeating: ARMING it commits every page it
///     covers, so the instrument creates the residency it exists to
///     avoid. Measured at 7137-8708 ns/cycle — worse than the
///     unconditional madvise it was meant to replace.
///
///   * `mincore` on the threshold page — asking the OS the residency
///     question directly. Sound and correct, but it is itself a
///     syscall: measured 228 ns standalone, and 400-494 ns/cycle in
///     place, against a floor of 0-2 ns. It replaces an expensive
///     syscall with a cheaper one rather than removing it.
///
///     Round 5 note: that 228 ns is `mincore` over ONE PAGE, which is
///     what a threshold check needs. Discovering the tenant's actual
///     COMMITTED PREFIX — the round-4 proposal for narrowing the
///     decommit — needs `mincore` over the WHOLE range, measured at
///     15537-19352 ns for 1 MiB. The two numbers describe different
///     questions and the standing cost cell pins the second one, since
///     it is the one the narrowing proposal turns on.
///
/// What all three miss is that the quantity that matters is not how
/// deep ONE tenant went — it is whether the stack is about to be reused
/// immediately. A spawn/die storm oscillates over a handful of stacks:
/// the pages it decommits are the pages it re-faults microseconds
/// later, so the syscall buys nothing and the refaults cost again. A
/// stack that sinks DEEPER into the free list than the working set ever
/// reaches is the one that is genuinely idle, and its residency is what
/// accumulates.
///
/// The free-list depth is a counter the pool already maintains, so
/// reading it costs one compare and no syscall. Measured with the same
/// harness, cycling a working set through the pool:
///
///   working set   tenant     no decommit   unconditional   hot-reserve
///   1 stack       3 pages           2 ns         3257 ns          1 ns
///   1 stack       544 KiB          38 ns         8751 ns         36 ns
///   2 stacks      3 pages           1 ns         2540 ns          1 ns
///   2 stacks      544 KiB          68 ns         8206 ns         69 ns
///   3 stacks      3 pages           3 ns         2393 ns       2541 ns
///   8 stacks      544 KiB          81 ns         8756 ns       8257 ns
///
/// The tight reuse path — the shape the pool exists for, and the shape
/// the E9 floor was measured on — returns to the floor exactly. Working
/// sets larger than the reserve still decommit, so the residency of
/// genuinely idle stacks is still returned.
///
/// ## Why TWO
///
/// It matches `CACHE_RETAIN_FLOOR`, and for the same reason: two is the
/// smallest reserve that lets a workload oscillating around a single
/// stack avoid thrash, since one stack live plus one cached is the
/// steady state of a spawn/die loop.
///
/// ## What the reserve retains, corrected in round 5
///
/// The reserve's own contribution IS a constant:
/// `DECOMMIT_HOT_RESERVE` × the committed depth of the deepest tenant to
/// occupy those two slots. That much of the earlier claim holds.
///
/// The earlier claim went further — "independent of how many stacks the
/// pool ever caches" — and that half is FALSE, measured across working
/// sets 1..16 at both production sizes (`p014_rss_measure.zig`, three
/// runs, 7 paired samples per point; each cell is the RANGE over the
/// three runs, so no single run's end is published as settled):
///
///   BEGIN P0-14 RESIDENCY TABLE (rss-adjudication.txt)
///   working set   256 KiB stack        1 MiB stack
///             1   262144 B             573440 B
///             2   524288 B             1163288 B
///             3   524288 B             1163288 B
///             4   524288 B             1163288 B
///             6   524288 B             1179672 B
///             8   540696 B             1196056-1212464 B
///            12   540696 B             1228824-1245232 B
///            16   540696 B             1261592-1278000 B
///   END P0-14 RESIDENCY TABLE
///
/// This is THE SAME TABLE the module doc above publishes, in the same
/// shape, because round 8 regenerated the artifact and updated neither:
/// the two drifted apart and CONTRADICTED each other at 1 MiB / ws=8,
/// where this one said 1212464 B and the other said 1196056 B. Both are
/// real — they are the two ends of the cross-run range, and each was
/// published as a settled point. Both tables now state the range, and
/// `tools/doc_measurement_drift_gate_test.zig` parses both against the
/// artifact so a regeneration fails the build rather than the review.
///
/// The 1 MiB row grows monotonically past 2 × 557056 = 1114112 B. The
/// mechanism is `FreeNode`: it is stored IN the cached stack's own
/// lowest usable page, so writing it immediately re-faults one page of
/// the range `decommitCachedStack` just returned. Every cached stack
/// therefore retains one page regardless of the reserve, and the true
/// bound is
///
///   DECOMMIT_HOT_RESERVE × committed_depth
///     + cached_stack_count × page_size
///
/// with `cached_stack_count` bounded by `cacheCapacity` (`live_peak / 2`,
/// clamped to 256) rather than by the reserve. The second term reaches
/// 4 MiB at the cache ceiling on a 16 KiB-page host.
///
/// ROUND 6 corrects the FIRST term and retracts the exactness claim that
/// stood here. The reserve cannot retain more stacks than the CACHE
/// holds, so the term is
///
///   min(cached_stack_count, DECOMMIT_HOT_RESERVE) × committed_depth
///
/// At ws=1 the cache holds ONE stack and the unconditional form
/// over-predicts by a whole 557056-byte frame — which is why the round-5
/// text calling the fit "exact at all 16 measured points" was false
/// there, and why the bound could not fail at that point. This is an
/// UPPER BOUND, tight at some points and loose at others; the residual
/// table above publishes ws=1 so a reader can see where. `trim` returns
/// both terms.
pub const DECOMMIT_HOT_RESERVE: u32 = 2;

/// Errors surfaced by `StackPool.acquire` when the pool must grow.
pub const AcquireError = error{
    /// The anonymous reservation mmap failed (address space or commit
    /// charge exhaustion).
    StackReservationFailed,
    /// The reservation succeeded but the guard page could not be
    /// protected; the mapping is unmapped before this is returned, so no
    /// unguarded stack ever escapes the pool.
    GuardProtectionFailed,
};

/// One pooled stack: a single mapping with a PROT_NONE guard region at the
/// low end and the usable stack bytes above it. Plain value type — the
/// pool retains no reference to acquired stacks; ownership travels with
/// the value until `release` hands it back.
pub const Stack = struct {
    /// The whole reservation, including the guard region at the low end.
    mapping: []align(std.heap.page_size_min) u8,
    /// Byte length of the PROT_NONE guard region at the low end of
    /// `mapping` (one OS page).
    guard_length: usize,

    /// The writable stack bytes (everything above the guard region).
    pub fn usable(stack: Stack) []u8 {
        return stack.mapping[stack.guard_length..];
    }

    /// The PROT_NONE guard region at the low end of the reservation.
    /// Touching these bytes faults by design.
    pub fn guard(stack: Stack) []u8 {
        return stack.mapping[0..stack.guard_length];
    }

    /// One past the highest usable address — the initial stack top a fiber
    /// grows downward from.
    pub fn top(stack: Stack) usize {
        return @intFromPtr(stack.mapping.ptr) + stack.mapping.len;
    }

};

/// Release the committed pages of `stack` STRICTLY BELOW `stack_pointer`
/// back to the OS — the `Process.hibernate` stack shrink (plan item 6.4,
/// P6-J4; the A.4 item 3 decision recorded in the module doc). The released
/// range is dead stack (a downward-growing stack never holds live data below
/// its SP), and the pages recommit by fault on the next deep call — the
/// pool's lazy-commit design working in reverse.
///
/// The caller must guarantee NO execution can be on `stack` for the duration
/// of the call (the kernel's one call site runs on the scheduler's stack
/// against a `.suspended` fiber it still exclusively owns —
/// `scheduler.zig`'s `.hibernating` dispatch, strictly before the park is
/// published to potential revivers).
///
/// One whole page below the page containing `stack_pointer` is preserved in
/// addition to the SP page itself: the tier-1 ABIs' 128-byte red zone lives
/// below SP (AAPCS64 / SysV x86-64), and the cushion also covers any spill
/// slots the saved frame's resume path touches before pushing a new frame.
/// Returns the byte length released (0 when the range is empty, when
/// `stack_pointer` lies outside the usable range — a contract violation
/// answered conservatively — or when the platform has no decommit
/// primitive).
pub fn decommitBelowStackPointer(stack: Stack, stack_pointer: usize) usize {
    const dead = deadRangeBelowStackPointer(stack, stack_pointer) orelse return 0;
    decommitRange(dead.start, dead.length);
    return dead.length;
}

/// DISCARD the dead stack of `stack` strictly below `stack_pointer`: its
/// contents are gone for good and its pages leave the task's resident set at
/// once, recommitting as zero-filled pages on the next deep call. The stack
/// shrink a process asks for right after a DEEP call returns
/// (`Scheduler.ProcessContext.discardDeadStack` — a TLS handshake): such a
/// call commits hundreds of KiB of probed frames that an idle process would
/// otherwise keep resident for its whole life, and the frames of
/// `std.crypto`'s signing routines hold key-derived values, so merely
/// decommitting them is not enough — `decommitBelowStackPointer`'s Darwin
/// `MADV_FREE_REUSABLE` leaves every byte readable (and resident) until the
/// kernel happens to reclaim the page.
///
/// The same contract as `decommitBelowStackPointer`: no execution may be on
/// `stack` for the duration of the call, so the caller runs on another stack
/// against a suspended fiber it exclusively owns (the scheduler's
/// `.discarding_dead_stack` dispatch). The pages go from the same range — the
/// SP page and one cushion page below it stay mapped and resident — but no
/// dead byte survives in those two pages either: everything below the ABI red
/// zone under `stack_pointer` (`stack_red_zone_bytes`) is zeroed, since a
/// shallow call (a key parse) leaves all of its frames inside the cushion.
/// Returns the byte length whose pages were discarded (0 for an empty or
/// out-of-range request, or when the OS refused — see `discardRange`).
pub fn discardBelowStackPointer(stack: Stack, stack_pointer: usize) usize {
    const dead = deadRangeBelowStackPointer(stack, stack_pointer) orelse return 0;
    if (!discardRange(dead.start, dead.length)) return 0;
    const live_floor = stack_pointer - stack_red_zone_bytes;
    const cushion_start = dead.start + dead.length;
    if (live_floor > cushion_start) {
        const cushion_pointer: [*]u8 = @ptrFromInt(cushion_start);
        std.crypto.secureZero(u8, cushion_pointer[0 .. live_floor - cushion_start]);
    }
    return dead.length;
}

/// The bytes directly below a suspended fiber's stack pointer that may still
/// hold live data: the 128-byte red zone of the tier-1 ABIs (AArch64 Darwin,
/// SysV x86-64), which a leaf function may use without moving SP. Nothing
/// further below SP is live once the fiber is suspended.
const stack_red_zone_bytes: usize = 128;

/// A page-aligned range of a stack's usable bytes that holds no live frame.
const DeadStackRange = struct {
    start: usize,
    length: usize,
};

/// The dead range of `stack` below `stack_pointer`: from the bottom of the
/// usable range up to (excluding) the page below the page holding
/// `stack_pointer` — the red-zone and spill cushion
/// `decommitBelowStackPointer` documents. Null when that range is empty or
/// `stack_pointer` lies outside the usable range.
fn deadRangeBelowStackPointer(stack: Stack, stack_pointer: usize) ?DeadStackRange {
    const usable_bytes = stack.usable();
    const usable_start = @intFromPtr(usable_bytes.ptr);
    const usable_end = usable_start + usable_bytes.len;
    if (stack_pointer < usable_start or stack_pointer > usable_end) return null;
    const page = std.heap.pageSize();
    const sp_page_floor = std.mem.alignBackward(usize, stack_pointer, page);
    if (sp_page_floor < usable_start + page) return null;
    const keep_boundary = sp_page_floor - page;
    if (keep_boundary <= usable_start) return null;
    return .{ .start = usable_start, .length = keep_boundary - usable_start };
}

/// Per-OS DISCARD of a page-aligned range of a private anonymous mapping:
/// after it returns true, no byte the range held can be read back (every page
/// reads as zero) and none of its pages is resident.
///
/// * **Darwin — re-map the range** (`mmap` with `MAP_FIXED`, private,
///   anonymous, read-write, the stack's own protection): the range's old
///   pages are released immediately and a fresh zero-fill-on-demand mapping
///   takes their place. Neither madvise form does both: `MADV_FREE_REUSABLE`
///   only takes the pages off the footprint ledger and leaves their contents
///   readable and their residency counted until a reclaim, and `MADV_ZERO`
///   zeroes them but keeps every one resident. On failure xnu restores the
///   original mapping (`vm_map_enter`'s overwrite path keeps the old entries
///   until the new one is in place), so a refused re-map leaves the stack
///   intact and this returns false — the stack is still usable, its dead
///   bytes simply stay.
/// * **Linux — `MADV_DONTNEED`**: for a private anonymous mapping it drops the
///   pages at once and the next touch faults in a zero page, which is exactly
///   a discard (and why `decommitRange` uses the same call).
/// * **Other targets — false.** The concurrency kernel runs only on Darwin and
///   Linux (`concurrency_driver.kernelSupportsOperatingSystem`).
fn discardRange(address: usize, length: usize) bool {
    if (comptime builtin.os.tag.isDarwin()) {
        const range_pointer: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(address);
        const remapped = posix.mmap(
            range_pointer,
            length,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true },
            -1,
            0,
        ) catch return false;
        return @intFromPtr(remapped.ptr) == address;
    }
    if (comptime builtin.os.tag == .linux) {
        return std.os.linux.madvise(@ptrFromInt(address), length, std.os.linux.MADV.DONTNEED) == 0;
    }
    return false;
}

/// Per-OS decommit of a page-aligned anonymous-mapping range (both `address`
/// and `length` are page multiples by construction in
/// `decommitBelowStackPointer`: the usable range starts one page above the
/// page-aligned mapping base and the keep boundary is page-floored).
///
/// * **Darwin — `MADV_FREE_REUSABLE`, falling back to `MADV_FREE`.** Plain
///   `MADV_FREE` on xnu only marks pages clean-and-reclaimable: physical
///   pages leave the task lazily under memory pressure, so RSS and
///   `phys_footprint` do not visibly drop — useless for an observable
///   hibernate. `MADV_FREE_REUSABLE` (Darwin-specific; the primitive
///   WebKit's bmalloc and jemalloc's Darwin `pages_purge` use for exactly
///   this decommit-without-unmap purpose) additionally marks the range
///   "reusable", removing the pages from the task's `phys_footprint` ledger
///   IMMEDIATELY and making them reclaimable at any time. Data correctness
///   on re-touch does not require the paired `MADV_FREE_REUSE`: a write
///   fault re-dirties the page and xnu's fault path takes it back out of
///   the reusable set (the `FREE_REUSE` pairing exists for exact footprint
///   RE-accounting, which a fault-recommitted dead-stack page can
///   harmlessly under-report — jemalloc ships the same asymmetry). The
///   fallback covers kernels/ranges where `FREE_REUSABLE` returns an error
///   (it is stricter about range shape than `MADV_FREE`).
/// * **Linux — `MADV_DONTNEED`** (direct syscall, no libc dependency):
///   immediate decommit semantics for private anonymous mappings — RSS
///   drops at once and the next touch faults in a fresh zero page.
///   Deliberately not Linux `MADV_FREE`, whose RSS effect is deferred to
///   memory pressure and thus unobservable/undeterministic for tests.
/// * **Other targets — no-op** (returning the stack to the OS wholesale at
///   `munmap` remains the only decay). Windows would use
///   `VirtualFree(MEM_DECOMMIT)` over a `MEM_RESERVE`d region and wasm has
///   no virtual-memory decommit; both are follow-ons recorded at plan item
///   6.4's deferral list.
fn decommitRange(address: usize, length: usize) void {
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => {
            const range_pointer: *align(std.heap.page_size_min) anyopaque = @ptrFromInt(address);
            if (std.c.madvise(range_pointer, length, std.c.MADV.FREE_REUSABLE) != 0) {
                _ = std.c.madvise(range_pointer, length, std.c.MADV.FREE);
            }
        },
        // On Linux a private anonymous mapping's decommit IS a discard.
        .linux => _ = discardRange(address, length),
        else => {},
    }
}

/// Return a departing tenant's committed pages to the OS as a stack
/// enters the pool cache, so a cached stack costs address space but not
/// residency.
///
/// ## Why this exists (P0-14)
///
/// A fiber stack is one lazily-paged anonymous mapping, and before stack
/// probing a fiber that only used a few KiB of its 1 MiB stack faulted
/// in only those pages. Probing changes that BY DESIGN: a deep prologue
/// touches every stride on the way down — that touching is exactly what
/// makes the guard reachable and the whole boundary work — so one deep
/// call commits the entire depth it descended through. Measured as an
/// 11.67x `fiber_stack_rss_bytes` regression.
///
/// The probing is not negotiable. The RESIDENCY AFTER THE FIBER IS DONE
/// is, and this is the mechanism the module doc's P6-J4 decision named
/// in advance for exactly this case.
///
/// ## Why the whole usable range, not `decommitBelowStackPointer`
///
/// `decommitBelowStackPointer` preserves a live parked frame plus a
/// red-zone cushion, because a hibernating process WAKES on that frame.
/// A released stack has no tenant and no frame to preserve — the
/// lifetime invariant enforced above guarantees the caller has left it —
/// so the whole usable range goes.
///
/// ## Why this runs BEFORE the free-list node is written
///
/// `release` stores an intrusive `FreeNode` in the first bytes of the
/// usable range, and that range is what gets decommitted. Decommitting
/// after the write would discard the node: Linux `MADV_DONTNEED` hands
/// back a zero page on the next touch, which would silently turn the
/// free list into a null terminator and leak every stack behind it.
/// Running first, the node's page simply re-faults on the store.
///
/// ## Cost
///
/// One `madvise` per release, on a path whose design invariant was ZERO
/// syscalls (the E9 9 ns pooled-spawn floor). That floor was set when a
/// cached stack's pages were cheap to keep; under probing they are not,
/// and unbounded residency across every stack the pool ever caches is
/// the worse of the two. The reuse cost is a re-fault of the pages the
/// next tenant actually touches — which, for the shallow tenants that
/// dominate spawn/die storms, is a small fraction of what the deepest
/// tenant committed.
///
/// Poisoning pools skip it: the poison fill writes a byte to every page
/// precisely to detect use-after-release, and decommitting the poison
/// would defeat the check it exists for.
/// Return the departing tenant's committed pages to the OS as a stack
/// enters the pool cache, UNLESS the stack is landing inside the hot
/// reserve — the shallowest `DECOMMIT_HOT_RESERVE` free-list slots,
/// which a tight spawn/die loop reuses immediately.
///
/// `cached_depth` is how many stacks are already on the free list, i.e.
/// the depth this one is about to occupy. Returns whether the syscall
/// was actually spent, so `release` can count it.
///
/// `poisoning` comes from the POOL rather than from `builtin.mode`
/// (P0-14 round 6): the exclusion between poison and decommit is real,
/// but while it was compile-time it made this whole policy — and the six
/// cells asserting it — unreachable in the only optimize mode `zig build
/// test` wires the kernel into. See `Options.poison_on_release`.
///
/// See `DECOMMIT_HOT_RESERVE` for the measurements behind the policy,
/// including the two commit-depth instruments that were built and
/// rejected before this one.
fn decommitCachedStack(
    stack: Stack,
    cached_depth: u32,
    hot_reserve: u32,
    poisoning: bool,
) bool {
    // A poisoning pool fills the released range precisely to catch
    // use-after-release, and decommitting the poison would defeat that
    // check.
    if (poisoning) return false;
    const usable_bytes = stack.usable();
    if (usable_bytes.len == 0) return false;
    // Inside the reserve: this stack is about to be handed straight
    // back out. Decommitting it would trade a syscall now for refaults
    // in microseconds and reclaim nothing that stays reclaimed.
    if (cached_depth < hot_reserve) return false;
    decommitRange(@intFromPtr(usable_bytes.ptr), usable_bytes.len);
    return true;
}

/// Intrusive free-list node stored in the first bytes of a cached stack's
/// usable range (the lowest, coldest usable page — the bytes a fiber only
/// reaches at maximum stack depth). Using the stack's own memory keeps the
/// pool allocation-free; the node clobbers the first `@sizeOf(FreeNode)`
/// bytes of the Debug poison fill, which the poison-integrity sample
/// accounts for.
const FreeNode = struct {
    next: ?*FreeNode,
};

/// Pool statistics snapshot for tests and the Phase 1.6 observability
/// skeleton.
pub const Statistics = struct {
    /// Stacks currently acquired and not yet released.
    live_stack_count: u32,
    /// High-watermark of `live_stack_count`.
    live_stack_peak: u32,
    /// Stacks currently cached on the free list.
    cached_stack_count: u32,
    /// Current cache cap derived from the high-watermark.
    cache_capacity: u32,
    /// How many releases have spent a decommit syscall since the pool
    /// was created (P0-14 round 3).
    ///
    /// Exposed so the conditional-decommit cells can assert the SYSCALL
    /// rather than time it: a timing assertion on a loaded machine is a
    /// flake, and what the policy is actually about is whether the call
    /// happens at all.
    release_decommit_count: u64,
};

/// Per-scheduler pool of fixed-reservation, guard-paged, lazy-commit fiber
/// stacks with a high-watermark-bounded free list. See the module doc for
/// the full policy rationale.
pub const StackPool = struct {
    /// Construction options.
    pub const Options = struct {
        /// Requested usable stack bytes (excluding the guard page);
        /// rounded up to a whole number of OS pages. Must be non-zero.
        usable_size: usize = default_usable_size,
        /// Guard `acquire`/`release`/`trim` with a spinlock (P4-J1). Required
        /// when a stack may be RELEASED on a different scheduler thread than the
        /// one that acquired it: under M:N work stealing a process is spawned on
        /// its origin core (acquire) but, if stolen, exits on another core,
        /// whose `resumeFiber` releases the stack back to this origin pool
        /// (`KernelFiber.origin_stack_pool`) — a cross-thread free list mutation.
        /// The lock makes both ends serialize on the ORIGIN pool, keeping its
        /// counters exact. Default false — a standalone (single-scheduler,
        /// deterministic) pool is owner-only and pays nothing, preserving the E9
        /// pooled-spawn floor byte-for-byte.
        thread_safe: bool = false,
        /// How many of the shallowest free-list slots keep their
        /// residency instead of being decommitted at release
        /// (P0-14 round 3). Defaults to `DECOMMIT_HOT_RESERVE`, which
        /// is the measured production policy.
        ///
        /// Configurable so the reserve can be varied without rebuilding
        /// the kernel, which is what makes the A/B in
        /// `p014_latency_measure.zig` honest: setting this to 0
        /// reproduces the round-2 UNCONDITIONAL behaviour exactly, so
        /// the two arms differ in this one policy decision and in
        /// nothing else — same working set, same tenant depth, same
        /// cache capacity, same process. An A/B that varied the working
        /// set instead would be comparing two different amounts of
        /// mmap/munmap traffic and attributing the difference to the
        /// decommit.
        decommit_hot_reserve: u32 = DECOMMIT_HOT_RESERVE,
        /// Whether `release` fills the usable range with `poison_byte`
        /// before the stack enters the cache (P0-14 round 6). Defaults to
        /// `default_poison_on_release` — Debug-only, the mode where the
        /// diagnostic is worth committing every page for.
        ///
        /// Poison and decommit are mutually exclusive over the same
        /// range, since decommitting the poison would defeat the
        /// use-after-release check it exists for. While this was a
        /// compile-time global, that exclusion made the entire decommit
        /// policy unreachable in Debug — and `build.zig` wires only the
        /// Debug kernel test into `test_step`, so six standing round-5
        /// assertions about the shipping policy skipped in the suite that
        /// reported them green.
        ///
        /// The exclusion is real and stays; what changed is that it is
        /// now a property of the POOL, so a cell can construct a
        /// non-poisoning pool and exercise the shipping decommit in
        /// whatever mode it is running in. Same move
        /// `decommit_hot_reserve` already made, for the same reason.
        poison_on_release: bool = default_poison_on_release,
    };

    /// Usable bytes per stack (page-multiple, fixed for the pool's
    /// lifetime — every cached stack is geometry-compatible with every
    /// acquisition).
    usable_length: usize,
    /// Guard bytes per stack (one OS page).
    guard_length: usize,
    /// LIFO free list of cached stacks (LIFO keeps the most recently
    /// touched — most likely still resident — stack on top).
    free_list_head: ?*FreeNode,
    /// Length of `free_list_head`'s list.
    cached_stack_count: u32,
    /// Stacks currently acquired and not yet released.
    live_stack_count: u32,
    /// High-watermark of `live_stack_count`; the cache cap derives from it.
    live_stack_peak: u32,
    /// How many releases have spent a decommit syscall (P0-14 round 3).
    /// Monotonic for the pool's lifetime; `trim` does not reset it.
    release_decommit_count: u64,
    /// Whether `acquire`/`release`/`trim` take `lock` (see `Options.thread_safe`).
    thread_safe: bool,
    /// Free-list depth below which `release` skips the decommit syscall
    /// (see `Options.decommit_hot_reserve`).
    decommit_hot_reserve: u32,
    /// Whether `release` poisons the usable range, which also suppresses
    /// the decommit (see `Options.poison_on_release`).
    poison_on_release: bool,
    /// Spinlock guarding the free list and counters when `thread_safe`
    /// (`std.atomic.Mutex`, kernel convention). Untouched otherwise.
    lock: std.atomic.Mutex,

    /// Create an empty pool. Performs no syscalls; the first `acquire`
    /// maps the first stack.
    pub fn init(options: Options) StackPool {
        std.debug.assert(options.usable_size > 0);
        const page_length = std.heap.pageSize();
        return .{
            .usable_length = std.mem.alignForward(usize, options.usable_size, page_length),
            .guard_length = page_length,
            .free_list_head = null,
            .cached_stack_count = 0,
            .live_stack_count = 0,
            .live_stack_peak = 0,
            .release_decommit_count = 0,
            .thread_safe = options.thread_safe,
            .decommit_hot_reserve = options.decommit_hot_reserve,
            .poison_on_release = options.poison_on_release,
            .lock = .unlocked,
        };
    }

    /// Acquire `lock` when `thread_safe` (a no-op for an owner-only pool).
    inline fn lockPool(pool: *StackPool) void {
        if (pool.thread_safe) {
            while (!pool.lock.tryLock()) std.atomic.spinLoopHint();
        }
    }

    inline fn unlockPool(pool: *StackPool) void {
        if (pool.thread_safe) pool.lock.unlock();
    }

    /// Tear the pool down: every acquired stack must already have been
    /// released (asserted), and all cached stacks are unmapped.
    pub fn deinit(pool: *StackPool) void {
        std.debug.assert(pool.live_stack_count == 0);
        pool.trim();
        pool.* = undefined;
    }

    /// Hand out a stack: pool hit pops the free list (no syscalls — the
    /// E9 9 ns pooled-spawn floor path); pool miss maps a fresh
    /// reservation and protects its guard page (the E9-measured 1,646 ns
    /// growth path).
    pub fn acquire(pool: *StackPool) AcquireError!Stack {
        pool.lockPool();
        defer pool.unlockPool();
        if (pool.free_list_head) |cached_node| {
            pool.free_list_head = cached_node.next;
            pool.cached_stack_count -= 1;
            const stack = pool.stackFromFreeNode(cached_node);
            if (pool.poison_on_release) verifyPoisonIntegrity(stack);
            pool.noteStackEnteredService();
            // NO guard re-verification here, deliberately — see
            // `verifyGuardProtection`'s doc for why once per mapping is
            // the whole property, and `guard_verification_count` for the
            // cell that fails if it ever creeps onto this path.
            return stack;
        }

        const mapping = posix.mmap(
            null,
            pool.reservationLength(),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        ) catch return error.StackReservationFailed;
        if (std.c.mprotect(@ptrCast(mapping.ptr), pool.guard_length, .{}) != 0) {
            posix.munmap(mapping);
            return error.GuardProtectionFailed;
        }
        const stack: Stack = .{ .mapping = mapping, .guard_length = pool.guard_length };
        // Fail-closed admission. A successful `mprotect` return says the
        // call was accepted, not that the region is unreadable now; the
        // guard is this stack's ENTIRE isolation from whatever the OS
        // placed below it, which on this pool is routinely another
        // fiber's live stack. So ask the OS for its own view before the
        // stack enters service, and unmap rather than hand out a
        // reservation whose guard cannot be shown to be PROT_NONE.
        verifyGuardProtection(stack) catch |err| {
            posix.munmap(mapping);
            return err;
        };
        pool.noteStackEnteredService();
        return stack;
    }

    /// Confirm from the OS's own view of the address space that `stack`'s
    /// guard region is neither readable nor writable.
    ///
    /// `acquire` calls this ONCE PER FRESH MAPPING and never again. That
    /// is not an optimization that trades away coverage; it is the full
    /// extent of the property. The guard mapping is immutable after
    /// creation: nothing in the pool, the scheduler, or the fiber API
    /// re-protects, re-maps, or resizes a live stack's guard between
    /// release and reuse, and a `release` either caches the mapping
    /// untouched or `munmap`s it whole. A stack coming off the free list
    /// is the SAME mapping whose guard was already read back from the
    /// kernel, so a second query can only re-derive the same answer.
    ///
    /// The cost makes that worth stating precisely. Measured on this
    /// machine (aarch64-macos, ReleaseFast, 2000 stacks x 5 rounds):
    ///
    ///   * pooled acquire+release — 6 ns/stack, the E9 9 ns floor
    ///     preserved intact, because the reuse path performs NO syscall;
    ///   * fresh-mapping acquire — 1274 ns/stack end to end, of which
    ///     539 ns is this verification;
    ///   * the E9 baseline SHAPE (mmap + guard mprotect + first-page
    ///     fault, recorded floor 1646 ns/stack) measures 2452 ns/stack
    ///     with one verification and 2882 ns/stack with a second added,
    ///     so a per-REUSE re-verification would cost ~430 ns on every
    ///     spawn — a ~70x regression against a 6 ns floor — to re-derive
    ///     an answer that cannot have changed.
    ///
    /// It stays public so a caller holding a stack can re-establish the
    /// property at any point without reaching into the pool's internals
    /// (the P0-14 admission cells use it to prove a tampered guard is
    /// rejected).
    ///
    /// Returns `error.GuardProtectionFailed` when the OS reports the
    /// region as accessible. A platform with no supported query answers
    /// null, which is treated as "cannot disprove" and permitted — the
    /// alternative would be to refuse every stack on such a platform,
    /// disabling concurrency outright rather than protecting it.
    pub fn verifyGuardProtection(stack: Stack) AcquireError!void {
        if (comptime enable_test_instrumentation) guard_verification_count += 1;
        const protection = readRegionProtection(@intFromPtr(stack.mapping.ptr)) orelse return;
        if (protection.readable or protection.writable) return error.GuardProtectionFailed;
    }

    /// Return a stack to the pool: poisons the usable range in Debug
    /// builds, then either caches the stack (free list below the
    /// high-watermark-derived cap) or unmaps it.
    ///
    /// Enforces the fiber-stack-lifetime invariant locally: panics if the
    /// caller's frame lives inside the stack being released (releasing the
    /// stack one is currently executing on is exactly the Dispatch-backend
    /// bug the G2 triage documented). This check is active in ALL build
    /// modes — it is two integer compares on a path that runs once per
    /// process exit.
    pub fn release(pool: *StackPool, stack: Stack) void {
        // Geometry must match: stacks are not transferable between pools
        // with different reservation shapes.
        std.debug.assert(stack.guard_length == pool.guard_length);
        std.debug.assert(stack.mapping.len == pool.reservationLength());

        // Serialize the free-list/counter mutation with a possibly-concurrent
        // `acquire` on the ORIGIN pool: under M:N a stolen process's stack is
        // released here on its runner's thread while its origin core may be
        // spawning (P4-J1). No-op for an owner-only pool.
        pool.lockPool();
        defer pool.unlockPool();

        // Fiber-stack-lifetime invariant, local half (module doc): the
        // caller must have LEFT this stack. Active in all build modes.
        const releasing_frame_address = @frameAddress();
        const stack_start = @intFromPtr(stack.mapping.ptr);
        const stack_end = stack_start + stack.mapping.len;
        if (releasing_frame_address >= stack_start and releasing_frame_address < stack_end) {
            @branchHint(.cold);
            @panic("StackPool.release called from a frame on the stack being released " ++
                "(fiber-stack-lifetime invariant violation)");
        }

        if (pool.poison_on_release) {
            pool.assertNotAlreadyCached(stack);
            @memset(stack.usable(), poison_byte);
        }

        std.debug.assert(pool.live_stack_count > 0);
        pool.live_stack_count -= 1;

        if (pool.cached_stack_count < pool.cacheCapacity()) {
            // Return the departing tenant's committed pages to the OS
            // BEFORE writing the free-list node — see
            // `decommitCachedStack` for why the order is load-bearing.
            if (decommitCachedStack(
                stack,
                pool.cached_stack_count,
                pool.decommit_hot_reserve,
                pool.poison_on_release,
            )) {
                pool.release_decommit_count += 1;
            }
            const node: *FreeNode = @ptrCast(@alignCast(stack.usable().ptr));
            node.* = .{ .next = pool.free_list_head };
            pool.free_list_head = node;
            pool.cached_stack_count += 1;
        } else {
            posix.munmap(stack.mapping);
        }
        std.debug.assert(pool.live_stack_count + pool.cached_stack_count <= pool.live_stack_peak);
    }

    /// Unmap every cached stack, returning the address space to the OS.
    /// Live stacks are unaffected. The high-watermark is deliberately NOT
    /// reset: demonstrated peak demand remains the cache bound.
    pub fn trim(pool: *StackPool) void {
        pool.lockPool();
        defer pool.unlockPool();
        while (pool.free_list_head) |cached_node| {
            pool.free_list_head = cached_node.next;
            pool.cached_stack_count -= 1;
            posix.munmap(pool.stackFromFreeNode(cached_node).mapping);
        }
        std.debug.assert(pool.cached_stack_count == 0);
    }

    /// Snapshot the pool counters (tests + Phase 1.6 observability).
    pub fn statistics(pool: *const StackPool) Statistics {
        return .{
            .live_stack_count = pool.live_stack_count,
            .live_stack_peak = pool.live_stack_peak,
            .cached_stack_count = pool.cached_stack_count,
            .cache_capacity = pool.cacheCapacity(),
            .release_decommit_count = pool.release_decommit_count,
        };
    }

    /// Maximum number of stacks the free list may hold, derived from the
    /// live-stack high-watermark (see the constant block above).
    fn cacheCapacity(pool: *const StackPool) u32 {
        const peak_fraction = pool.live_stack_peak / CACHE_PEAK_DIVISOR;
        return @min(@max(peak_fraction, CACHE_RETAIN_FLOOR), CACHE_RETAIN_CEILING);
    }

    /// Total reservation bytes per stack (guard + usable).
    fn reservationLength(pool: *const StackPool) usize {
        return pool.guard_length + pool.usable_length;
    }

    /// Record that a stack entered service (fresh mmap or cache reuse):
    /// bump the live count and advance the high-watermark. Mirrors
    /// `noteSlabEnteredService` in `src/memory/arc/manager.zig`.
    fn noteStackEnteredService(pool: *StackPool) void {
        pool.live_stack_count += 1;
        if (pool.live_stack_count > pool.live_stack_peak) {
            pool.live_stack_peak = pool.live_stack_count;
        }
    }

    /// Reconstruct the `Stack` value from its intrusive free-list node
    /// (which sits at the base of the usable range, one guard-length above
    /// the mapping start).
    fn stackFromFreeNode(pool: *const StackPool, node: *FreeNode) Stack {
        const mapping_start = @intFromPtr(node) - pool.guard_length;
        const mapping_pointer: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(mapping_start);
        return .{
            .mapping = mapping_pointer[0..pool.reservationLength()],
            .guard_length = pool.guard_length,
        };
    }

    /// Debug: leading/trailing poison samples of a cache-hit stack must be
    /// intact — a mismatch means someone wrote to a stack after releasing
    /// it (use-after-release). The first `@sizeOf(FreeNode)` bytes are the
    /// intrusive node and are exempt.
    fn verifyPoisonIntegrity(stack: Stack) void {
        const usable_bytes = stack.usable();
        const sample_start = @sizeOf(FreeNode);
        const leading_end = @min(sample_start + poison_sample_length, usable_bytes.len);
        for (usable_bytes[sample_start..leading_end]) |byte| {
            if (byte != poison_byte) {
                @panic("StackPool: cached stack was written after release (use-after-release)");
            }
        }
        const trailing_start = usable_bytes.len -| poison_sample_length;
        for (usable_bytes[@max(trailing_start, leading_end)..]) |byte| {
            if (byte != poison_byte) {
                @panic("StackPool: cached stack was written after release (use-after-release)");
            }
        }
    }

    /// Debug: walk the free list and assert `stack` is not already on it
    /// (double-release detection; the list is bounded by the cache cap, so
    /// the walk is short).
    fn assertNotAlreadyCached(pool: *const StackPool, stack: Stack) void {
        const stack_node_address = @intFromPtr(stack.usable().ptr);
        var cursor = pool.free_list_head;
        while (cursor) |cached_node| : (cursor = cached_node.next) {
            if (@intFromPtr(cached_node) == stack_node_address) {
                @panic("StackPool: stack released twice");
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Guard verification: read a region's protection from the OS, never by
// faulting.
// ---------------------------------------------------------------------------
//
// `mprotect` returning success says the call was accepted; it does not
// say the region is unreadable now. Asking the OS for its own view of
// the mapping does. `StackPool.acquire` consults this before a fresh
// stack enters service, so "the guard is PROT_NONE" is a verified
// property of every live stack rather than an assumption inherited from
// a syscall return value.
//
// The alternative — probing by writing and catching the fault — would
// require a signal handler, would be unsound under a debugger, and on a
// pool whose stacks are mapped back-to-back would corrupt the
// neighbouring fiber's stack in exactly the case the check exists to
// prevent.

const RegionProtection = struct {
    readable: bool,
    writable: bool,
};

/// Whether the guard-verification counter is compiled in. Test builds
/// only — the counter and its increment vanish entirely from shipping
/// builds (the same pattern as `envelope_pool.enable_test_instrumentation`
/// and `mailbox.enable_test_instrumentation`).
pub const enable_test_instrumentation = builtin.is_test;

/// How many times `verifyGuardProtection` has run, in test builds.
///
/// The amortization it exists to police — verify ONCE per fresh mapping,
/// never on the pooled reuse path — is a property of which code path
/// calls what, and a comment cannot hold it. A future edit that adds a
/// re-verification to the reuse path would be invisible to every
/// behavioural test in this file (the answer would be identical, only
/// slower) and would silently put a ~430 ns syscall on a 6 ns hot path.
/// This counter makes the call COUNT observable so a cell can assert on
/// it directly.
pub var guard_verification_count: usize = 0;

/// Query the protection of the mapping containing `address`, where the OS
/// exposes it (Darwin: `mach_vm_region`; Linux: `/proc/self/maps`).
/// Returns null on platforms without a supported query so callers can skip.
fn readRegionProtection(address: usize) ?RegionProtection {
    if (comptime builtin.os.tag.isDarwin()) return readMachRegionProtection(address);
    if (comptime builtin.os.tag == .linux) return readLinuxRegionProtection(address);
    return null;
}

fn readMachRegionProtection(address: usize) ?RegionProtection {
    var region_address: std.c.mach_vm_address_t = address;
    var region_size: std.c.mach_vm_size_t = 0;
    var region_info: std.c.vm_region_basic_info_64 = undefined;
    var info_count: std.c.mach_msg_type_number_t = std.c.VM.REGION.BASIC_INFO_COUNT;
    var object_name: std.c.mach_port_t = 0;
    const kern_result = std.c.mach_vm_region(
        std.c.mach_task_self(),
        &region_address,
        &region_size,
        std.c.VM.REGION.BASIC_INFO_64,
        @ptrCast(&region_info),
        &info_count,
        &object_name,
    );
    if (kern_result != 0) return null;
    // mach_vm_region rounds forward to the next region when `address` sits
    // in a hole; only accept an answer that actually contains the address.
    if (address < region_address or address >= region_address + region_size) return null;
    return .{
        .readable = region_info.protection.READ,
        .writable = region_info.protection.WRITE,
    };
}

/// Bytes read from `/proc/self/maps` per syscall.
///
/// The whole table is NOT buffered. An earlier revision declared a 4 MiB
/// stack buffer to slurp it in one pass — a frame FOUR TIMES the
/// production fiber stack (1 MiB), declared inside the function whose
/// entire purpose is making deep stacks safe, on the fiber-CREATION
/// path. It would have overflowed a fiber stack instantly, and because
/// the frame is a single `sub sp` far past any guard, it would have done
/// so by writing straight through the guard into the neighbouring
/// fiber's stack: the exact P0-14 primitive, planted in the P0-14 fix.
///
/// A page is more than enough because the table is consumed a LINE at a
/// time — the read is a scan, not a slurp, and the scan stops at the
/// first region containing the address.
const maps_read_chunk_bytes = 4096;

/// Bytes of each `/proc/self/maps` line retained for parsing.
///
/// Everything the query needs is the line's PREFIX: `<start>-<end>
/// <perms>` is at most 16 + 1 + 16 + 1 + 4 characters on any LP64
/// kernel. The remainder of a line (offset, device, inode, and a
/// pathname that can be arbitrarily long) is parsed by nobody here, so
/// it is dropped rather than buffered. 128 bytes leaves an ample margin
/// over the ~40 the fields occupy.
const maps_line_prefix_bytes = 128;

fn readLinuxRegionProtection(address: usize) ?RegionProtection {
    // procfs reports a zero file size, so read through raw syscalls
    // rather than size-driven helpers.
    const linux = std.os.linux;
    const open_result = linux.open("/proc/self/maps", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.E.init(open_result) != .SUCCESS) return null;
    const maps_fd: linux.fd_t = @intCast(open_result);
    defer _ = linux.close(maps_fd);

    var chunk: [maps_read_chunk_bytes]u8 = undefined;
    var line_prefix: [maps_line_prefix_bytes]u8 = undefined;
    var line_prefix_length: usize = 0;

    while (true) {
        const read_result = linux.read(maps_fd, &chunk, chunk.len);
        if (linux.E.init(read_result) != .SUCCESS) return null;
        if (read_result == 0) break;

        for (chunk[0..read_result]) |byte| {
            if (byte != '\n') {
                // Bytes past the prefix are DROPPED, not buffered: the
                // overflow is the pathname tail, which nothing here
                // parses. A long mapping name must not be able to
                // truncate the fields that matter, and it cannot —
                // they sit in the first ~40 bytes.
                if (line_prefix_length < line_prefix.len) {
                    line_prefix[line_prefix_length] = byte;
                    line_prefix_length += 1;
                }
                continue;
            }
            if (parseMapsLine(line_prefix[0..line_prefix_length], address)) |protection| {
                return protection;
            }
            line_prefix_length = 0;
        }
    }

    // A final line with no trailing newline (procfs always emits one, but
    // the parse must not depend on that).
    if (line_prefix_length != 0) {
        if (parseMapsLine(line_prefix[0..line_prefix_length], address)) |protection| {
            return protection;
        }
    }
    return null;
}

/// Parse one `/proc/self/maps` line prefix — `<start>-<end> <perms> …`
/// with hex addresses — returning its protection only when the region
/// CONTAINS `address`.
fn parseMapsLine(line: []const u8, address: usize) ?RegionProtection {
    const dash = std.mem.indexOfScalar(u8, line, '-') orelse return null;
    const space = std.mem.indexOfScalarPos(u8, line, dash, ' ') orelse return null;
    const start = std.fmt.parseInt(usize, line[0..dash], 16) catch return null;
    const end = std.fmt.parseInt(usize, line[dash + 1 .. space], 16) catch return null;
    if (address < start or address >= end) return null;
    const permissions = line[space + 1 ..];
    if (permissions.len < 2) return null;
    return .{ .readable = permissions[0] == 'r', .writable = permissions[1] == 'w' };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "StackPool: acquire returns a guard-paged stack with the configured usable size" {
    var pool = StackPool.init(.{});
    defer pool.deinit();

    const stack = try pool.acquire();
    defer pool.release(stack);

    const page_length = std.heap.pageSize();
    try testing.expectEqual(page_length, stack.guard_length);
    try testing.expectEqual(default_usable_size, stack.usable().len);
    try testing.expectEqual(default_usable_size + page_length, stack.mapping.len);
    try testing.expectEqual(@intFromPtr(stack.mapping.ptr) + stack.mapping.len, stack.top());

    // The usable range is writable and readable end to end (touch the
    // first and last usable bytes; the first touch also proves fault-
    // commit works).
    const usable_bytes = stack.usable();
    usable_bytes[0] = 0x11;
    usable_bytes[usable_bytes.len - 1] = 0x22;
    try testing.expectEqual(@as(u8, 0x11), usable_bytes[0]);
    try testing.expectEqual(@as(u8, 0x22), usable_bytes[usable_bytes.len - 1]);

    const stats = pool.statistics();
    try testing.expectEqual(@as(u32, 1), stats.live_stack_count);
    try testing.expectEqual(@as(u32, 1), stats.live_stack_peak);
    try testing.expectEqual(@as(u32, 0), stats.cached_stack_count);
}

test "StackPool: usable size is rounded up to a whole page" {
    var pool = StackPool.init(.{ .usable_size = 1 });
    defer pool.deinit();

    const page_length = std.heap.pageSize();
    try testing.expectEqual(page_length, pool.usable_length);

    const stack = try pool.acquire();
    defer pool.release(stack);
    try testing.expectEqual(page_length, stack.usable().len);
}

test "StackPool: release caches the stack and acquire reuses it LIFO" {
    var pool = StackPool.init(.{});
    defer pool.deinit();

    const first = try pool.acquire();
    const first_base = first.mapping.ptr;
    pool.release(first);

    {
        const stats = pool.statistics();
        try testing.expectEqual(@as(u32, 0), stats.live_stack_count);
        try testing.expectEqual(@as(u32, 1), stats.cached_stack_count);
        try testing.expectEqual(@as(u32, 1), stats.live_stack_peak);
    }

    // Pool hit: the exact same reservation comes back (LIFO top).
    const second = try pool.acquire();
    try testing.expectEqual(first_base, second.mapping.ptr);
    {
        const stats = pool.statistics();
        try testing.expectEqual(@as(u32, 1), stats.live_stack_count);
        try testing.expectEqual(@as(u32, 0), stats.cached_stack_count);
        // Reuse does not raise the peak.
        try testing.expectEqual(@as(u32, 1), stats.live_stack_peak);
    }
    pool.release(second);
}

test "StackPool: cache is bounded by the live-stack high-watermark and trim unmaps" {
    var pool = StackPool.init(.{ .usable_size = 16 * 1024 });
    defer pool.deinit();

    // Drive the live peak to 6 simultaneously-acquired stacks.
    var stacks: [6]Stack = undefined;
    for (&stacks) |*slot| slot.* = try pool.acquire();
    try testing.expectEqual(@as(u32, 6), pool.statistics().live_stack_peak);

    // Release all six: cap = clamp(6/2, 2, 256) = 3, so exactly three are
    // cached and the other three unmap immediately.
    for (stacks) |stack| pool.release(stack);
    {
        const stats = pool.statistics();
        try testing.expectEqual(@as(u32, 0), stats.live_stack_count);
        try testing.expectEqual(@as(u32, 3), stats.cache_capacity);
        try testing.expectEqual(@as(u32, 3), stats.cached_stack_count);
        // The watermark survives the releases.
        try testing.expectEqual(@as(u32, 6), stats.live_stack_peak);
    }

    // trim returns every cached reservation to the OS.
    pool.trim();
    {
        const stats = pool.statistics();
        try testing.expectEqual(@as(u32, 0), stats.cached_stack_count);
        try testing.expectEqual(@as(u32, 6), stats.live_stack_peak);
    }
}

test "StackPool: small peaks retain up to the cache floor" {
    var pool = StackPool.init(.{ .usable_size = 16 * 1024 });
    defer pool.deinit();

    // Peak of 1: cap = clamp(0, 2, 256) = 2 — the floor still absorbs
    // oscillation around a single stack.
    const only = try pool.acquire();
    pool.release(only);
    const stats = pool.statistics();
    try testing.expectEqual(@as(u32, 2), stats.cache_capacity);
    try testing.expectEqual(@as(u32, 1), stats.cached_stack_count);
}

test "StackPool: live + cached never exceeds the live peak across acquire/release cycles" {
    var pool = StackPool.init(.{ .usable_size = 16 * 1024 });
    defer pool.deinit();

    var held: [8]?Stack = @splat(null);
    // Deterministic acquire/release pattern exercising growth, reuse, and
    // cache eviction; the structural invariant must hold at every step.
    const script = [_]struct { slot: usize, acquire: bool }{
        .{ .slot = 0, .acquire = true },  .{ .slot = 1, .acquire = true },
        .{ .slot = 2, .acquire = true },  .{ .slot = 0, .acquire = false },
        .{ .slot = 3, .acquire = true },  .{ .slot = 4, .acquire = true },
        .{ .slot = 1, .acquire = false }, .{ .slot = 2, .acquire = false },
        .{ .slot = 5, .acquire = true },  .{ .slot = 6, .acquire = true },
        .{ .slot = 7, .acquire = true },  .{ .slot = 3, .acquire = false },
        .{ .slot = 4, .acquire = false }, .{ .slot = 5, .acquire = false },
        .{ .slot = 6, .acquire = false }, .{ .slot = 7, .acquire = false },
    };
    for (script) |step| {
        if (step.acquire) {
            try testing.expect(held[step.slot] == null);
            held[step.slot] = try pool.acquire();
        } else {
            pool.release(held[step.slot].?);
            held[step.slot] = null;
        }
        const stats = pool.statistics();
        try testing.expect(stats.live_stack_count + stats.cached_stack_count <= stats.live_stack_peak);
    }
    try testing.expectEqual(@as(u32, 0), pool.statistics().live_stack_count);
}

test "StackPool: guard page is PROT_NONE and the usable range is read+write" {
    var pool = StackPool.init(.{});
    defer pool.deinit();

    const stack = try pool.acquire();
    defer pool.release(stack);

    // Verified by READING the region's protection from the OS (not by
    // faulting): mach_vm_region on Darwin, /proc/self/maps on Linux.
    const guard_protection = readRegionProtection(@intFromPtr(stack.mapping.ptr)) orelse
        return error.SkipZigTest;
    try testing.expect(!guard_protection.readable);
    try testing.expect(!guard_protection.writable);

    // The queries below skip like the first one: on a platform where the
    // guard query answered, these normally answer too, but a null (e.g.
    // a transient procfs read failure) must skip rather than panic.
    const usable_low = readRegionProtection(@intFromPtr(stack.usable().ptr)) orelse
        return error.SkipZigTest;
    try testing.expect(usable_low.readable);
    try testing.expect(usable_low.writable);

    const usable_high = readRegionProtection(stack.top() - 16) orelse
        return error.SkipZigTest;
    try testing.expect(usable_high.readable);
    try testing.expect(usable_high.writable);
}

test "StackPool: the guard is verified once per fresh mapping, never on reuse" {
    // The amortization, asserted STRUCTURALLY rather than left to a
    // comment. `verifyGuardProtection` costs ~539 ns on this machine
    // (measured, aarch64-macos ReleaseFast) against a 6 ns pooled
    // acquire+release — so a re-verification that crept onto the reuse
    // path would be a ~70x regression on the kernel's hottest path, and
    // it would be INVISIBLE to every behavioural test here because the
    // answer it re-derives is identical. Only the call count catches it.
    if (!enable_test_instrumentation) return error.SkipZigTest;

    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    // Three fresh mappings: three verifications, one each.
    guard_verification_count = 0;
    var fresh: [3]Stack = undefined;
    for (&fresh) |*slot| slot.* = try pool.acquire();
    try testing.expectEqual(@as(usize, fresh.len), guard_verification_count);

    // Returning them populates the cache (peak 3 → cap ≥ 3).
    for (fresh) |stack| pool.release(stack);
    try testing.expect(pool.statistics().cached_stack_count > 0);

    // Now every acquire is a REUSE. Not one of them may verify: the
    // guard mapping is immutable after creation, so a second query can
    // only re-derive the answer the first one already established.
    const verifications_after_growth = guard_verification_count;
    var round: usize = 0;
    while (round < 16) : (round += 1) {
        const reused = try pool.acquire();
        pool.release(reused);
    }
    try testing.expectEqual(verifications_after_growth, guard_verification_count);

    // Non-vacuous: the counter DOES move when verification actually
    // runs. Without this the cell would pass just as happily against a
    // counter that was never incremented at all, i.e. against a build
    // where the instrumentation itself had been removed.
    const witness = try pool.acquire();
    defer pool.release(witness);
    try StackPool.verifyGuardProtection(witness);
    try testing.expectEqual(verifications_after_growth + 1, guard_verification_count);
}

test "StackPool: the maps line parser answers only for a containing region" {
    // `readLinuxRegionProtection` reads `/proc/self/maps` INCREMENTALLY,
    // a chunk at a time, and hands each line's prefix here. Parsing is
    // the part with no OS dependency, so it is pinned directly on both
    // architectures rather than only exercised on Linux.
    const containing = parseMapsLine("7f0000001000-7f0000002000 r-xp 00000000 00:00 0", 0x7f0000001500).?;
    try testing.expect(containing.readable);
    try testing.expect(!containing.writable);

    const guard = parseMapsLine("7f0000000000-7f0000001000 ---p 00000000 00:00 0", 0x7f0000000000).?;
    try testing.expect(!guard.readable);
    try testing.expect(!guard.writable);

    const writable = parseMapsLine("7f0000002000-7f0000003000 rw-p 00000000 00:00 0", 0x7f0000002fff).?;
    try testing.expect(writable.readable);
    try testing.expect(writable.writable);

    // The end address is EXCLUSIVE: answering for it would report the
    // neighbouring region's protection for this one, which on a pool of
    // back-to-back stacks is precisely the wrong answer.
    try testing.expect(parseMapsLine("7f0000001000-7f0000002000 rw-p 00000000 00:00 0", 0x7f0000002000) == null);
    try testing.expect(parseMapsLine("7f0000001000-7f0000002000 rw-p 00000000 00:00 0", 0x7f0000000fff) == null);

    // Malformed input answers null (skip) rather than a wrong protection.
    try testing.expect(parseMapsLine("", 0x1000) == null);
    try testing.expect(parseMapsLine("not-a-maps-line", 0x1000) == null);
    try testing.expect(parseMapsLine("7f0000001000-7f0000002000", 0x7f0000001500) == null);
    try testing.expect(parseMapsLine("zzzz-7f0000002000 rw-p", 0x7f0000001500) == null);
}

test "StackPool: guard verification fits in a fiber stack's frame budget" {
    // P0-14 self-application. This whole verification path exists to
    // make deep stacks safe, and it RUNS on the fiber-creation path —
    // so a large frame here is not an inefficiency, it is the very
    // hazard the module is defending against, planted in the defence.
    //
    // An earlier revision of `readLinuxRegionProtection` declared a
    // 4 MiB stack buffer to slurp `/proc/self/maps` in one read: FOUR
    // TIMES the production fiber stack (1 MiB). Since a frame that size
    // is reached by a single `sub sp` far past any guard, it would not
    // merely overflow — it would write through the guard into the
    // neighbouring fiber's live stack.
    //
    // The bound is asserted on the DECLARED BUFFERS rather than on a
    // measured frame because the buffers are the part this module
    // controls and the part that regressed; a stray zero on one of
    // these constants fails here.
    const verification_buffer_bytes = maps_read_chunk_bytes + maps_line_prefix_bytes;
    try testing.expect(verification_buffer_bytes <= 16 * 1024);
    // Non-vacuous in the other direction: a chunk smaller than a line
    // would still be CORRECT (the scan spans chunks) but pointlessly
    // syscall-heavy, and a prefix shorter than the fields would silently
    // stop parsing every line.
    try testing.expect(maps_line_prefix_bytes >= 40);
    try testing.expect(maps_read_chunk_bytes >= maps_line_prefix_bytes);
}

test "StackPool: poison-on-release fills the usable range" {
    // The mirror of the decommit cells' round-6 correction: this one
    // skipped in every OPTIMIZED build for the same structural reason
    // the others skipped in Debug. Asking the pool for the poisoning
    // policy runs it in whatever mode this binary was built in, so both
    // halves of the exclusion are exercised by every kernel test run
    // rather than one half per mode.
    var pool = StackPool.init(.{
        .usable_size = 32 * 1024,
        .poison_on_release = true,
    });
    defer pool.deinit();

    const stack = try pool.acquire();
    const usable_bytes = stack.usable();
    // Dirty the stack the way a fiber would.
    @memset(usable_bytes, 0x5A);
    pool.release(stack);
    // peak == 1 → cap == floor (2) → the stack is cached, so its memory is
    // still mapped and inspectable.
    try testing.expectEqual(@as(u32, 1), pool.statistics().cached_stack_count);

    // Everything except the intrusive free-list node at the base of the
    // usable range must now read poison.
    const node_length = @sizeOf(FreeNode);
    for (usable_bytes[node_length..], node_length..) |byte, index| {
        if (byte != poison_byte) {
            std.debug.print("unpoisoned byte at usable offset {d}\n", .{index});
            return error.TestUnexpectedResult;
        }
    }
}

// ---------------------------------------------------------------------------
// P6-J4 — `decommitBelowStackPointer` (the hibernate stack shrink)
// ---------------------------------------------------------------------------

test "decommitBelowStackPointer: geometry — keep boundary, empty ranges, out-of-range SP" {
    var pool = StackPool.init(.{});
    defer pool.deinit();
    const stack = try pool.acquire();
    defer pool.release(stack);

    const page_length = std.heap.pageSize();
    const usable_bytes = stack.usable();
    const usable_start = @intFromPtr(usable_bytes.ptr);

    // An SP outside the usable range is a contract violation answered with 0.
    try testing.expectEqual(@as(usize, 0), decommitBelowStackPointer(stack, usable_start - 1));
    try testing.expectEqual(@as(usize, 0), decommitBelowStackPointer(stack, stack.top() + 1));

    // An SP within the two lowest usable pages leaves nothing to release
    // (the SP page and one cushion page below it are always preserved).
    try testing.expectEqual(@as(usize, 0), decommitBelowStackPointer(stack, usable_start));
    try testing.expectEqual(@as(usize, 0), decommitBelowStackPointer(stack, usable_start + 2 * page_length - 1));

    // An SP at the very top (page-aligned: its page floor is itself, so only
    // the one cushion page below it is preserved) releases everything except
    // that cushion page.
    const released = decommitBelowStackPointer(stack, stack.top());
    if (builtin.os.tag == .macos or builtin.os.tag == .linux) {
        try testing.expectEqual(usable_bytes.len - 1 * page_length, released);
    }
}

test "decommitBelowStackPointer: bytes at and above the keep boundary survive; released range recommits by fault" {
    var pool = StackPool.init(.{});
    defer pool.deinit();
    const stack = try pool.acquire();
    defer pool.release(stack);

    const page_length = std.heap.pageSize();
    const usable_bytes = stack.usable();
    const usable_start = @intFromPtr(usable_bytes.ptr);

    // Commit the whole usable range with a position-derived pattern.
    for (usable_bytes, 0..) |*byte, index| byte.* = @truncate(index);

    // A mid-stack SP: everything below (sp_page - 1 page) is released.
    const synthetic_sp = usable_start + usable_bytes.len / 2;
    const sp_page_floor = std.mem.alignBackward(usize, synthetic_sp, page_length);
    const keep_boundary = sp_page_floor - page_length;
    const released = decommitBelowStackPointer(stack, synthetic_sp);
    if (builtin.os.tag == .macos or builtin.os.tag == .linux) {
        try testing.expectEqual(keep_boundary - usable_start, released);
    }

    // Everything from the keep boundary up must be byte-identical — the
    // preserved cushion page, the SP page, and all live frames above.
    var offset = keep_boundary - usable_start;
    while (offset < usable_bytes.len) : (offset += 1) {
        try testing.expectEqual(@as(u8, @truncate(offset)), usable_bytes[offset]);
    }

    // The released range recommits by fault: writes land and read back —
    // the wake-after-hibernate path in miniature. (Its PRIOR contents are
    // legitimately gone or stale — either is allowed; only re-use must work.)
    var probe_offset: usize = 0;
    while (probe_offset < keep_boundary - usable_start) : (probe_offset += page_length) {
        usable_bytes[probe_offset] = 0x5C;
        try testing.expectEqual(@as(u8, 0x5C), usable_bytes[probe_offset]);
    }
}

test "discardBelowStackPointer: nothing below the keep boundary reads back or stays resident; everything above survives" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var pool = StackPool.init(.{});
    defer pool.deinit();
    const stack = try pool.acquire();
    defer pool.release(stack);

    const page_length = std.heap.pageSize();
    const usable_bytes = stack.usable();
    const usable_start = @intFromPtr(usable_bytes.ptr);

    // Commit the whole usable range with a position-derived pattern that is
    // never zero, standing in for the frames a deep call left.
    for (usable_bytes, 0..) |*byte, index| byte.* = @as(u8, @truncate(index % 251)) + 1;

    const synthetic_sp = usable_start + usable_bytes.len / 2;
    const keep_boundary = std.mem.alignBackward(usize, synthetic_sp, page_length) - page_length;
    const dead_length = keep_boundary - usable_start;
    try testing.expectEqual(dead_length, discardBelowStackPointer(stack, synthetic_sp));

    // None of the discarded pages is resident (asked before anything reads
    // them, since a read faults a page back in) ...
    var residency: [1024]u8 = undefined;
    const dead_pages = dead_length / page_length;
    try testing.expect(dead_pages <= residency.len);
    const residency_status = switch (builtin.os.tag) {
        .linux => std.os.linux.mincore(@ptrCast(@alignCast(usable_bytes.ptr)), dead_length, &residency),
        else => @as(usize, @bitCast(@as(isize, std.c.mincore(@ptrCast(@alignCast(usable_bytes.ptr)), dead_length, &residency)))),
    };
    try testing.expectEqual(@as(usize, 0), residency_status);
    for (residency[0..dead_pages]) |page_state| try testing.expectEqual(@as(u8, 0), page_state & 1);

    // ... and none of their bytes reads back.
    for (usable_bytes[0..dead_length]) |byte| try testing.expectEqual(@as(u8, 0), byte);

    // The cushion stays mapped, but its dead bytes — everything below the red
    // zone under SP — are zeroed too: a shallow call's frames lie entirely
    // inside it.
    const live_floor_offset = synthetic_sp - stack_red_zone_bytes - usable_start;
    for (usable_bytes[dead_length..live_floor_offset]) |byte| try testing.expectEqual(@as(u8, 0), byte);

    // The red zone and every live frame above are intact.
    var offset = live_floor_offset;
    while (offset < usable_bytes.len) : (offset += 1) {
        try testing.expectEqual(@as(u8, @truncate(offset % 251)) + 1, usable_bytes[offset]);
    }

    // The discarded range is ordinary stack again: writes land and read back.
    var probe_offset: usize = 0;
    while (probe_offset < dead_length) : (probe_offset += page_length) {
        usable_bytes[probe_offset] = 0x5C;
        try testing.expectEqual(@as(u8, 0x5C), usable_bytes[probe_offset]);
    }
}

test "discardBelowStackPointer: the same empty and out-of-range answers as the hibernate decommit" {
    var pool = StackPool.init(.{});
    defer pool.deinit();
    const stack = try pool.acquire();
    defer pool.release(stack);

    const page_length = std.heap.pageSize();
    const usable_start = @intFromPtr(stack.usable().ptr);
    try testing.expectEqual(@as(usize, 0), discardBelowStackPointer(stack, usable_start - 1));
    try testing.expectEqual(@as(usize, 0), discardBelowStackPointer(stack, stack.top() + 1));
    try testing.expectEqual(@as(usize, 0), discardBelowStackPointer(stack, usable_start));
    try testing.expectEqual(@as(usize, 0), discardBelowStackPointer(stack, usable_start + 2 * page_length - 1));
}

/// Current `phys_footprint` of this task (Darwin) — the ledger the hibernate
/// shrink must visibly reduce (`MADV_FREE_REUSABLE` removes reusable pages
/// from it immediately, unlike `MADV_FREE`'s lazy reclaim). 0 elsewhere.
fn testCurrentPhysFootprint() usize {
    if (builtin.os.tag != .macos) return 0;
    var info: std.c.task_vm_info_data_t = undefined;
    var count: std.c.mach_msg_type_number_t = std.c.TASK.VM.INFO_COUNT;
    const kr = std.c.task_info(
        std.c.mach_task_self(),
        std.c.TASK.VM.INFO,
        @ptrCast(&info),
        &count,
    );
    if (kr != 0) return 0;
    return @intCast(info.phys_footprint);
}

test "decommitBelowStackPointer: the released pages leave the task's physical footprint (Darwin)" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    // A deliberately large stack so the measured delta dwarfs allocator /
    // runtime footprint noise during the test.
    const touched_length: usize = 32 * 1024 * 1024;
    var pool = StackPool.init(.{ .usable_size = touched_length });
    defer pool.deinit();
    const stack = try pool.acquire();
    defer pool.release(stack);

    const usable_bytes = stack.usable();
    // Commit every page.
    var offset: usize = 0;
    while (offset < usable_bytes.len) : (offset += std.heap.pageSize()) {
        usable_bytes[offset] = 0xA5;
    }
    const footprint_committed = testCurrentPhysFootprint();

    // Hibernate-shape shrink: SP parked near the top, everything below
    // released.
    const released = decommitBelowStackPointer(stack, stack.top());
    try testing.expect(released >= touched_length - 1 * std.heap.pageSize());
    const footprint_shrunk = testCurrentPhysFootprint();

    // The footprint must drop by at least half the released range (generous
    // slack for unrelated allocations racing the two samples; the real delta
    // is ~the full 32 MiB).
    try testing.expect(footprint_committed > footprint_shrunk);
    try testing.expect(footprint_committed - footprint_shrunk >= released / 2);
}

// ---------------------------------------------------------------------------
// P0-14 round 2 — probed-then-cached stacks must not retain their pages
// ---------------------------------------------------------------------------

test "P0-14: a released stack returns its probed pages to the lazy state" {
    // THE RSS REGRESSION, and its remediation.
    //
    // A fiber stack is one lazily-paged anonymous mapping: before
    // probing, a fiber that only ever used a few KiB of its 1 MiB stack
    // faulted in only those pages, and the rest never became resident.
    // Stack probing changes that by design — a deep prologue TOUCHES
    // every stride on the way down, which is exactly what makes the
    // guard reachable — so a single deep call now commits the whole
    // depth it descended through. Measured as an 11.67x
    // `fiber_stack_rss_bytes` regression against the W0 baseline.
    //
    // The probing itself is not negotiable: it IS the boundary. What is
    // negotiable is whether those pages stay resident after the fiber
    // is DONE with them. `release` cached the stack with every page the
    // deepest tenant ever faulted in still committed, and the module
    // doc above recorded that as a deliberate decision — with the
    // explicit note that "if a future workload shows long-idle caches
    // dominating RSS, the decommit primitive below is the ready-made
    // mechanism to apply at `release`". Probing is that workload.
    //
    // So a released stack now returns its pages to the OS through the
    // same `decommitRange` the hibernate path uses
    // (`MADV_FREE_REUSABLE` on Darwin, `MADV_DONTNEED` on Linux), and
    // the next tenant re-faults them exactly as a fresh mapping would.
    // The mapping and the guard survive: only the residency goes.
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    // Large enough that the delta dwarfs allocator noise, matching the
    // hibernate cell above.
    //
    // `poison_on_release = false` is not a weakening: poisoning and
    // decommitting are mutually exclusive over the same range (the
    // poison is what the use-after-release check reads back), so a
    // poisoning pool never decommits and this cell would have nothing
    // to measure. Round 5 expressed that as
    // `if (poison_on_release) return error.SkipZigTest`, which coupled
    // the cell to the BUILD MODE — and since `build.zig` wires only the
    // Debug kernel test into `test_step`, the cell never ran in the
    // suite that reported it green. Asking the POOL for the
    // non-poisoning policy runs the shipping code path in whatever mode
    // this binary was built in.
    const usable_length: usize = 32 * 1024 * 1024;
    var pool = StackPool.init(.{
        .usable_size = usable_length,
        .poison_on_release = false,
    });
    defer pool.deinit();

    // A working set LARGER than the hot reserve, so the stack under
    // measurement sinks past it and is subject to the decommit. The
    // reserve deliberately retains the shallowest few (P0-14 round 3;
    // see `DECOMMIT_HOT_RESERVE`), and measuring inside it would be
    // measuring the exemption rather than the property.
    const working_set = DECOMMIT_HOT_RESERVE + 1;
    var held: [DECOMMIT_HOT_RESERVE + 1]Stack = undefined;
    for (&held) |*slot| slot.* = try pool.acquire();

    // Simulate what a probed deep prologue does: touch every page on the
    // way down. This is the residency the regression is made of.
    for (held) |stack| {
        const usable_bytes = stack.usable();
        var offset: usize = 0;
        while (offset < usable_bytes.len) : (offset += std.heap.pageSize()) {
            usable_bytes[offset] = 0xA5;
        }
    }
    const footprint_committed = testCurrentPhysFootprint();

    // Release the whole set to the CACHE. The releases beyond the
    // reserve are the ones that must return their pages, and with
    // `working_set` stacks at least one of them does.
    var released: usize = 0;
    while (released < working_set) : (released += 1) pool.release(held[released]);
    const footprint_after_release = testCurrentPhysFootprint();

    if (footprint_after_release >= footprint_committed or
        footprint_committed - footprint_after_release < usable_length / 2)
    {
        std.debug.print(
            "\n=== P0-14 PROBED-STACK RSS RETENTION ===\n" ++
                "a stack whose pages were all committed (the shape stack probing now\n" ++
                "produces on every deep call) was released to the pool cache and kept\n" ++
                "{d} bytes resident. Probing pages a stack that used to stay lazy, so\n" ++
                "release must return those pages or the residency accumulates across\n" ++
                "every fiber the pool ever caches.\n",
            .{footprint_committed - footprint_after_release},
        );
        return error.TestUnexpectedResult;
    }

    // And a stack must still WORK when reused: the mapping is intact,
    // the pages re-fault, and the bytes written are readable.
    const reused = try pool.acquire();
    defer pool.release(reused);
    const reused_bytes = reused.usable();
    var probe_offset: usize = 0;
    while (probe_offset < reused_bytes.len) : (probe_offset += std.heap.pageSize()) {
        reused_bytes[probe_offset] = 0x5C;
        try testing.expectEqual(@as(u8, 0x5C), reused_bytes[probe_offset]);
    }
}

test "P0-14: a release into the hot reserve skips the decommit syscall" {
    // The round-3 finding this closes. The round-2 remediation
    // decommits UNCONDITIONALLY, so every release pays one `madvise` —
    // including the tight spawn/die reuse path that is the entire
    // reason the pool exists.
    //
    // Measured on this machine (aarch64-macos, ReleaseFast, 20000
    // cycles at the production 256 KiB default), the madvise cost is a
    // FIXED SYSCALL FLOOR, not a range walk: a tenant that committed
    // NOTHING still paid 1539 ns, and one that committed 3 pages paid
    // 2573 ns against a floor of 0 ns. See `DECOMMIT_HOT_RESERVE` for
    // the full table and for the two commit-depth instruments that
    // were built and rejected before the free-list-depth gate.
    //
    // Asserted by COUNTING the syscall rather than timing it: a timing
    // assertion on a loaded machine is a flake, and the policy is about
    // whether the call happens at all.
    //
    // A NON-POISONING pool, because poison and decommit exclude each
    // other and round 5 spelled that exclusion as a build-mode skip that
    // stopped this cell running at all. See
    // `Options.poison_on_release`.
    var pool = StackPool.init(.{
        .usable_size = 256 * 1024,
        .poison_on_release = false,
    });
    defer pool.deinit();

    // A working set that fits inside the reserve: acquire one, drive it
    // to a real depth, release. Repeated, this is the spawn/die storm
    // shape, and every release lands at free-list depth 0 or 1.
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        const stack = try pool.acquire();
        const usable_bytes = stack.usable();
        var offset: usize = 0;
        while (offset < usable_bytes.len) : (offset += std.heap.pageSize()) {
            usable_bytes[usable_bytes.len - 1 - offset] = 0xA5;
        }
        pool.release(stack);
    }

    const spent = pool.statistics().release_decommit_count;
    if (spent != 0) {
        std.debug.print(
            "\n=== P0-14 HOT-RESERVE RELEASE CHARGED THE FULL DECOMMIT ===\n" ++
                "8 spawn/die cycles over a working set of ONE stack spent {d} decommit\n" ++
                "syscall(s). Every one of those releases lands inside the hot reserve\n" ++
                "and is handed straight back out, so the syscall reclaims pages that\n" ++
                "are re-faulted microseconds later — pure loss, on the path whose\n" ++
                "design invariant is zero syscalls (the E9 8.99 ns floor).\n",
            .{spent},
        );
        return error.TestUnexpectedResult;
    }
}

test "P0-14: a release BEYOND the hot reserve still decommits" {
    // The other half, and the half that must not regress: the RSS
    // remediation only works if stacks that sink past the reserve — the
    // genuinely idle ones, whose residency is what accumulates — still
    // hand their pages back. A conditional decommit that never fires is
    // the original defect with extra steps.
    var pool = StackPool.init(.{
        .usable_size = 256 * 1024,
        .poison_on_release = false,
    });
    defer pool.deinit();

    // Build a live set large enough that the cache capacity admits more
    // than the reserve, then release them all. The first
    // `DECOMMIT_HOT_RESERVE` releases land inside the reserve; every
    // one after that lands beyond it and must decommit.
    const live_count = 8;
    var held: [live_count]Stack = undefined;
    for (&held) |*slot| slot.* = try pool.acquire();
    for (held) |stack| {
        const usable_bytes = stack.usable();
        var offset: usize = 0;
        while (offset < usable_bytes.len) : (offset += std.heap.pageSize()) {
            usable_bytes[usable_bytes.len - 1 - offset] = 0xA5;
        }
    }

    var released: usize = 0;
    while (released < live_count) : (released += 1) {
        pool.release(held[released]);
    }

    // Cache capacity at peak 8 is 8/2 = 4, so 4 stacks are cached and 4
    // are unmapped. Of the 4 cached, the first 2 land in the reserve
    // and the next 2 beyond it.
    const spent = pool.statistics().release_decommit_count;
    try testing.expect(spent > 0);
    try testing.expectEqual(
        pool.statistics().cached_stack_count - DECOMMIT_HOT_RESERVE,
        @as(u32, @intCast(spent)),
    );
}

test "P0-14: the reserve is a CONSTANT, not a fraction of the cache" {
    // What bounds the residency the conditional buys back. If the
    // reserve scaled with the cache, a workload with a large peak would
    // retain proportionally more and the remediation would weaken
    // exactly where it is most needed.
    //
    // Driving the peak up by 4x must leave the retained set the same
    // size: every additional cached stack beyond the reserve pays.
    var small_pool = StackPool.init(.{
        .usable_size = 256 * 1024,
        .poison_on_release = false,
    });
    defer small_pool.deinit();
    var large_pool = StackPool.init(.{
        .usable_size = 256 * 1024,
        .poison_on_release = false,
    });
    defer large_pool.deinit();

    for ([_]struct { pool: *StackPool, live: usize }{
        .{ .pool = &small_pool, .live = 8 },
        .{ .pool = &large_pool, .live = 32 },
    }) |arm| {
        var held: [32]Stack = undefined;
        var index: usize = 0;
        while (index < arm.live) : (index += 1) held[index] = try arm.pool.acquire();
        index = 0;
        while (index < arm.live) : (index += 1) arm.pool.release(held[index]);

        // Whatever the cache ended up holding, exactly
        // DECOMMIT_HOT_RESERVE of it was retained without a syscall.
        const statistics = arm.pool.statistics();
        try testing.expectEqual(
            statistics.cached_stack_count - DECOMMIT_HOT_RESERVE,
            @as(u32, @intCast(statistics.release_decommit_count)),
        );
    }
}

test "P0-14: the decommit policy is exercisable in the build mode this test runs in" {
    // ROUND 6, and it is a cell about the CELLS.
    //
    // Every round-5 decommit cell opened with
    // `if (poison_on_release) return error.SkipZigTest`, and
    // `poison_on_release` was `builtin.mode == .Debug`. `build.zig` wires
    // the DEBUG kernel test into `test_step` and the ReleaseFast one only
    // into `test-kernel`, so in the suite the ledger calls green, NONE of
    // those cells executed. Six standing assertions about the shipping
    // decommit policy, all skipped, all reported as passing.
    //
    // The coupling was never a property of the POLICY — it was a property
    // of the build mode, because poisoning was a compile-time global. A
    // pool can perfectly well run the shipping decommit while the process
    // around it is a Debug build; what it cannot do is poison AND
    // decommit the same range, since the poison is what the
    // use-after-release check reads back. So poisoning became a per-pool
    // option (`Options.poison_on_release`, defaulting to the same
    // build-mode-derived constant), exactly as `decommit_hot_reserve`
    // already is and for the same reason: a policy the cells must be able
    // to vary without rebuilding the kernel in another mode.
    //
    // This cell fails if that ever regresses — if a future change
    // re-couples the decommit to the build mode, the six cells would go
    // back to skipping silently and this one would not.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;

    var pool = StackPool.init(.{
        .usable_size = 256 * 1024,
        .poison_on_release = false,
        .decommit_hot_reserve = 0,
    });
    defer pool.deinit();

    const stack = try pool.acquire();
    const usable_bytes = stack.usable();
    var offset: usize = 0;
    while (offset < usable_bytes.len) : (offset += std.heap.pageSize()) {
        usable_bytes[usable_bytes.len - 1 - offset] = 0xA5;
    }
    pool.release(stack);

    // THE PROPERTY: the release spent a decommit, in WHATEVER mode this
    // binary was built in. Under the round-5 coupling this assertion was
    // unreachable in Debug and the cells that made it never ran.
    try testing.expect(pool.statistics().release_decommit_count >= 1);

    // And the OTHER half of the option is still honoured: a poisoning
    // pool does NOT decommit, because decommitting the poison would
    // defeat the use-after-release check it exists for.
    var poisoning_pool = StackPool.init(.{
        .usable_size = 256 * 1024,
        .poison_on_release = true,
        .decommit_hot_reserve = 0,
    });
    defer poisoning_pool.deinit();
    const poisoned_stack = try poisoning_pool.acquire();
    poisoning_pool.release(poisoned_stack);
    try testing.expectEqual(
        @as(u64, 0),
        poisoning_pool.statistics().release_decommit_count,
    );
    // Non-vacuously poisoning: the range reads back the fill byte, past
    // the intrusive free-list node the release writes into its base.
    const poisoned_bytes = poisoned_stack.usable();
    const node_length = @sizeOf(FreeNode);
    try testing.expectEqual(poison_byte, poisoned_bytes[node_length]);
    try testing.expectEqual(poison_byte, poisoned_bytes[poisoned_bytes.len - 1]);
}

test "P0-14: the release decommit preserves the free-list node it writes" {
    // The ordering hazard the remediation has to respect, made explicit.
    //
    // `release` writes an intrusive `FreeNode` into the FIRST bytes of
    // the usable range — the lowest, coldest page — and the decommit
    // covers that same range. Decommitting AFTER the node is written
    // would discard the free list; `MADV_DONTNEED` on Linux hands back a
    // zero page on next touch, which would silently turn the list into
    // a null terminator and leak every stack behind it.
    //
    // So the decommit runs BEFORE the node is written, and the node's
    // page re-faults on the store. This cell proves the list survived by
    // acquiring back exactly what was released, in LIFO order.
    var pool = StackPool.init(.{ .usable_size = 256 * 1024 });
    defer pool.deinit();

    const first = try pool.acquire();
    const second = try pool.acquire();
    const first_base = @intFromPtr(first.mapping.ptr);
    const second_base = @intFromPtr(second.mapping.ptr);

    pool.release(first);
    pool.release(second);
    try testing.expectEqual(@as(u32, 2), pool.statistics().cached_stack_count);

    // LIFO: the most recently released comes back first.
    const reacquired_second = try pool.acquire();
    try testing.expectEqual(second_base, @intFromPtr(reacquired_second.mapping.ptr));
    const reacquired_first = try pool.acquire();
    try testing.expectEqual(first_base, @intFromPtr(reacquired_first.mapping.ptr));

    pool.release(reacquired_first);
    pool.release(reacquired_second);
}

// ---------------------------------------------------------------------------
// P0-14 rounds 4-5 — the residual, in bytes, and the cost, in syscalls
// ---------------------------------------------------------------------------
//
// The round-3 cells above assert the SYSCALL: whether `release` spends a
// decommit inside the reserve and beyond it. That is the right shape for
// the mechanism and it leaves two claims untested. Round 4 added cells
// for both; round 5 found that each tested something adjacent to the
// claim it was named for, and replaced both.
//
//   * WHAT IS RETAINED, in bytes. The round-4 cell pinned
//     `working_set == DECOMMIT_HOT_RESERVE` and asserted
//     `retained <= reserve * depth` — the one point where that bound
//     cannot fail, since nothing has decommitted and nothing beyond the
//     reserve is cached. The shipped artifact's own ws=8 row was already
//     over the same bound. The replacement sweeps 1..16 at both
//     production geometries against the corrected model, and carries its
//     own in-process mutation check.
//
//   * WHAT A SHALLOW RELEASE COSTS. The round-4 cell was named for "a
//     shallow release does not pay for range it never touched" and
//     compared a 64 KiB stack against a 1 MiB stack, both shallow —
//     but `decommitCachedStack` passes the full usable length
//     UNCONDITIONALLY, so a shallow release paying the full-range call
//     is true by construction and cannot be what the cell discovered.
//
//     The round-4 REFUTATION that kept the reserve also said madvise "is
//     dominated by a fixed syscall floor, not by range length" (1146 ns
//     full-range against 827 ns commit-prefix, 1.39x). Re-measured in
//     round 5 over the SAME 1 MiB mapping, 400 iterations:
//
//       committed   full-range   commit-prefix   ratio
//         1 page       1425 ns          200 ns   7.13x
//         4 pages      1427 ns          170 ns   8.39x
//        16 pages      1822 ns          362 ns   5.03x
//        64 pages      3170 ns         2932 ns   1.08x
//
//     ROUND 6 RETRACTS THAT READING. The 7-8x figures were an artefact:
//     the harness committed the mapping's TOP pages (correct — a stack
//     grows down) and timed the decommit from the mapping BASE, so the
//     "commit-prefix" arm decommitted an untouched range at the opposite
//     end and measured the syscall's empty-range floor. Re-measured with
//     both anchored at the same end, the ratio is 0.78x-2.05x across
//     three runs — the ROUND-4 PREMISE STANDS at roughly its original
//     magnitude.
//
//     The CONCLUSION is unchanged and rests where it always did:
//     `mincore` over the same range costs ~16 microseconds against a
//     saving of at most ~0.5, so discovering the prefix is ~30x more
//     expensive than narrowing could save. The cell pins THAT
//     comparison, because it is the half that decides the design and it
//     survives either reading of the range term.

test "P0-14: retained bytes are bounded by the STATED model across the whole cache range" {
    // The BYTE-SHAPED regression cell, rewritten in round 5.
    //
    // The round-4 version pinned `working_set == DECOMMIT_HOT_RESERVE`
    // and asserted `retained <= DECOMMIT_HOT_RESERVE * probed_depth`.
    // That is the ONE point at which the assertion cannot fail: at
    // exactly the reserve, nothing has decommitted and nothing beyond
    // the reserve is cached, so the bound is met by construction. The
    // shipped artifact's own ws=8 row (1196056 B at 1 MiB) was already
    // over the same bound, and no cell saw it — because no cell looked
    // anywhere else.
    //
    // This version SWEEPS the working set 1..16 at both production
    // geometries and checks the model the module doc now states:
    //
    //   retained <= DECOMMIT_HOT_RESERVE * committed_depth
    //             + cached_stack_count * page_size
    //             + slack
    //
    // The second term is the part round 4 missed. `FreeNode` lives in
    // the cached stack's own lowest usable page, so writing it re-faults
    // one page of the range `decommitCachedStack` just returned. Every
    // cached stack keeps a page, and `cached_stack_count` is bounded by
    // `cacheCapacity` — `live_peak / 2`, clamped to 256 — not by the
    // reserve. That is why the retention grows with the cache and the
    // "independent of cache size" claim was false.
    //
    // ROUND 6 corrects the first term. `DECOMMIT_HOT_RESERVE * depth`
    // over-predicts wherever the CACHE holds fewer stacks than the
    // reserve: at ws=1 exactly one stack is cached, so at most one
    // stack's depth can be retained, and the model predicted two —
    // 557056 B of headroom that made the bound unfalsifiable at that
    // point. The "exact at all 16 points" claim was false there, and it
    // is retracted; the residual column below now includes ws=1 and the
    // model reads `min(cached, DECOMMIT_HOT_RESERVE) * depth`.
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    const probed_depth: usize = 557056; // the crypto.tls.Server.init frame
    const page = std.heap.pageSize();

    // Both PRODUCTION geometries. The 256 KiB rows clamp the frame to
    // the usable length, which the model accounts for by using the
    // EFFECTIVE committed depth rather than the nominal one.
    for ([_]usize{ 256 * 1024, 1024 * 1024 }) |usable_size| {
        const committed_depth = @min(probed_depth, usable_size);
        for ([_]usize{ 1, 2, 3, 4, 6, 8, 12, 16 }) |working_set| {
            const measured = try measureRetainedBytes(usable_size, working_set, probed_depth);

            // `cacheCapacity` is `clamp(live_peak / 2, CACHE_RETAIN_FLOOR, 256)`
            // and the peak this workload reaches is `working_set`, so the
            // cache holds `min(working_set, capacity)` stacks. Computed
            // here from the same rule the pool uses rather than read back
            // from `statistics()`, so the cell's bound does not depend on
            // the counter it is bounding.
            const capacity: usize = @min(
                @max(working_set / CACHE_PEAK_DIVISOR, CACHE_RETAIN_FLOOR),
                CACHE_RETAIN_CEILING,
            );
            const cached = @min(working_set, capacity);

            // ROUND 6: the reserve can only retain stacks the cache
            // actually holds. At ws=1 the cache holds ONE stack, so at
            // most one stack's depth is retained — the round-5 model
            // predicted `DECOMMIT_HOT_RESERVE * depth` = two, which
            // over-predicts by a whole 557056-byte frame and made the
            // bound unfalsifiable at that point.
            //
            // The `@as(usize, ...)` on the product is load-bearing, not
            // decoration: `@min` NARROWS its result type to the tighter
            // operand's range, so `@min(cached, 2)` is a `u2` and
            // `committed_depth` (from `@min(probed_depth, usable_size)`)
            // is a `u20`. Their product resolves to `u20`, and
            // 2 * 557056 wraps to 65536 there — which reads as a bound
            // of 98304 B and fails every point of the sweep. Caught by
            // this cell on the first run after the model change.
            const retained_depth_slots: usize = @min(cached, @as(usize, DECOMMIT_HOT_RESERVE));
            const bound: usize =
                retained_depth_slots * @as(usize, committed_depth) + cached * page;
            const slack = 4 * page;
            if (measured > bound + slack) {
                std.debug.print(
                    "\n=== P0-14 RETENTION OVER THE STATED BOUND ===\n" ++
                        "usable={d} working_set={d} cached={d}\n" ++
                        "  measured {d} B against bound {d} B (+{d} B slack)\n" ++
                        "The module doc's model is\n" ++
                        "  min(cached, DECOMMIT_HOT_RESERVE)*depth + cached*page\n" ++
                        "and this point exceeds it. Either the mechanism changed or\n" ++
                        "the model is wrong; both need the doc updated, not the slack.\n",
                    .{ usable_size, working_set, cached, measured, bound, slack },
                );
                return error.RetentionExceedsStatedBound;
            }

            // NON-VACUITY, per point. A bound is meaningless over a
            // measurement that committed nothing, so every point must
            // retain at least one reserve slot's worth of depth. This is
            // what makes the sweep an assertion rather than a survey.
            if (measured < committed_depth / 2) {
                std.debug.print(
                    "\n=== P0-14 RETENTION MEASURED NOTHING ===\n" ++
                        "usable={d} working_set={d}: {d} B retained, below the\n" ++
                        "{d} B floor. The bound above passed over a measurement\n" ++
                        "that never committed the frame it is supposed to bound.\n",
                    .{ usable_size, working_set, measured, committed_depth / 2 },
                );
                return error.RetentionMeasurementVacuous;
            }
        }
    }
}

test "P0-14: the retention bound FAILS when the working set is raised past the model" {
    // The MUTATION CHECK for the cell above, run in-process rather than
    // by hand-editing the source.
    //
    // The round-4 cell could not fail, and the way that was discovered
    // was by reading it. This cell proves the round-5 one CAN fail, by
    // evaluating the same bound with the round-4 model — the one that
    // omits the per-cached-stack page — at a working set where the
    // omission matters. If that model still held at ws=16, the round-5
    // correction would be describing a difference that does not exist.
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    const probed_depth: usize = 557056;
    const usable_size: usize = 1024 * 1024;
    const working_set: usize = 16;

    const measured = try measureRetainedBytes(usable_size, working_set, probed_depth);

    // The ROUND-4 bound: reserve * depth, "independent of cache size".
    const round_four_bound = DECOMMIT_HOT_RESERVE * probed_depth;
    // It must be EXCEEDED here. If this ever stops being true, the
    // round-5 doc correction is over-stating the problem and should be
    // revisited rather than left in place.
    try testing.expect(measured > round_four_bound);

    // And the CURRENT model must cover the same point, so the failure
    // above is attributable to the missing term rather than to noise.
    // At ws=16 the cache holds 8, so `min(cached, reserve)` is the
    // reserve and this point does not distinguish the round-6 first-term
    // correction — the point that does is ws=1, checked by the sweep.
    const page = std.heap.pageSize();
    const capacity: usize = @min(
        @max(working_set / CACHE_PEAK_DIVISOR, CACHE_RETAIN_FLOOR),
        CACHE_RETAIN_CEILING,
    );
    const cached = @min(working_set, capacity);
    const retained_depth_slots: usize = @min(cached, @as(usize, DECOMMIT_HOT_RESERVE));
    const bound: usize =
        retained_depth_slots * probed_depth + @as(usize, cached) * page + 4 * page;
    try testing.expect(measured <= bound);
}

test "P0-14: the round-5 retention model over-predicts where the cache is smaller than the reserve" {
    // ROUND 6, and the MUTATION CHECK for the first-term correction —
    // the counterpart to the cell above, which mutates the second term.
    //
    // The round-5 model's first term was `DECOMMIT_HOT_RESERVE * depth`,
    // unconditionally. The reserve is a bound on how many CACHED stacks
    // skip the decommit, so it cannot retain more stacks than the cache
    // holds — and at ws=1 the cache holds exactly one. The round-5 doc
    // called the model "exact at all 16 points"; at ws=1 it over-predicts
    // by a whole 557056-byte frame, which is what made the bound
    // unfalsifiable there.
    //
    // Asserted as a MEASURED gap rather than as arithmetic on the
    // constants, so it fails if the mechanism changes rather than only
    // if somebody edits the formula.
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    const probed_depth: usize = 557056;
    const usable_size: usize = 1024 * 1024;
    const page = std.heap.pageSize();

    const measured = try measureRetainedBytes(usable_size, 1, probed_depth);

    // At ws=1: peak 1 -> capacity clamp(0, 2, 256) = 2, cache holds
    // min(1, 2) = 1.
    const cached: usize = 1;
    const round_five_bound: usize =
        @as(usize, DECOMMIT_HOT_RESERVE) * probed_depth + cached * page;
    const retained_depth_slots: usize = @min(cached, @as(usize, DECOMMIT_HOT_RESERVE));
    const round_six_bound: usize = retained_depth_slots * probed_depth + cached * page;

    // The round-6 bound is STRICTLY tighter, by one stack's depth.
    try testing.expect(round_six_bound < round_five_bound);
    try testing.expectEqual(probed_depth, round_five_bound - round_six_bound);

    // And the measurement fits the tighter one — so the loosening was
    // headroom, not a description of anything the mechanism does.
    try testing.expect(measured <= round_six_bound + 4 * page);
    // Non-vacuous: the point retained a real frame rather than nothing.
    try testing.expect(measured >= probed_depth / 2);
}

/// Retained `phys_footprint` after a working set of `working_set` stacks
/// at `usable_size`, each driven to `depth`, is released into the pool
/// cache under the SHIPPING policy.
///
/// Shared by the bound cell and its mutation checks so all three measure
/// the same quantity the same way; a second copy would let them drift and
/// the mutation checks would stop checking the bound cell.
///
/// `poison_on_release = false` asks for the SHIPPING policy explicitly
/// rather than inheriting it from the build mode — see
/// `Options.poison_on_release` for why round 6 moved it there. A
/// poisoning pool commits every page of every released stack, which would
/// make this function measure a memset rather than a retention policy.
fn measureRetainedBytes(usable_size: usize, working_set: usize, depth: usize) !usize {
    var pool = StackPool.init(.{
        .usable_size = usable_size,
        .poison_on_release = false,
    });
    defer pool.deinit();

    var held: [16]Stack = undefined;
    std.debug.assert(working_set <= held.len);

    const before = testCurrentPhysFootprint();

    // Acquire the whole working set FIRST so `working_set` distinct
    // mappings exist, then commit into each. Releasing between
    // acquisitions would reuse one cached stack and measure a single
    // mapping's residency, which is the same number at every point and
    // would make the sweep flat by construction.
    var held_count: usize = 0;
    while (held_count < working_set) : (held_count += 1) held[held_count] = try pool.acquire();
    for (held[0..held_count]) |stack| {
        const usable_bytes = stack.usable();
        const clamped = @min(depth, usable_bytes.len);
        var offset: usize = 0;
        while (offset < clamped) : (offset += std.heap.pageSize()) {
            usable_bytes[usable_bytes.len - 1 - offset] = 0xA5;
        }
    }

    // `release` is where the policy acts, so the quantity is what the
    // CACHE holds afterwards.
    while (held_count > 0) {
        held_count -= 1;
        pool.release(held[held_count]);
    }

    const after = testCurrentPhysFootprint();
    return if (after > before) after - before else 0;
}

test "P0-14: narrowing the decommit to the commit prefix is not worth the prefix discovery" {
    // The COST-SHAPED cell, rewritten in round 5 — and the rewrite
    // CHANGED THE ANSWER, so the reasoning is set out in full.
    //
    // WHAT THE ROUND-4 CELL TESTED. It was named "a shallow release pays
    // one syscall, not a per-page walk" and compared releasing a 64 KiB
    // stack against a 1 MiB stack, both shallow. But
    // `decommitCachedStack` passes `usable_bytes.len` UNCONDITIONALLY —
    // the full usable range, whatever the tenant committed — so "a
    // shallow release pays the full-range call" is true by construction
    // and could not be what the cell discovered. It measured whether
    // release cost scales with the STACK SIZE, which is a different
    // property from the one its name claims.
    //
    // WHAT THIS CELL TESTS. The property the design actually rests on:
    // the round-4 review proposed narrowing the madvise to the tenant's
    // committed prefix, and that proposal was REFUTED on the grounds
    // that "madvise is dominated by a fixed syscall floor, not by range
    // length" (1146 ns full-range against 827 ns commit-prefix, 1.39x).
    // The refutation is what kept the reserve, so it needs a standing
    // cell over the same range in one process.
    //
    // ROUND 5 GOT THE ANSWER WRONG, AND ROUND 6 RETRACTS IT. The round-5
    // version reported 7.13x / 8.39x / 5.03x and concluded the round-4
    // premise was refuted — madvise "does scale with the range". That
    // conclusion was an artefact of a bug in the harness, not a
    // measurement.
    //
    // The round-5 harness committed the TOP `commit_bytes` of the
    // mapping — correct, since a stack grows downward and the tenant's
    // committed prefix is at the top. It then timed
    // `decommitRange(mapping.ptr, madvise_length)`, from the mapping
    // BASE. So the "commit-prefix" arm decommitted the BOTTOM
    // `madvise_length` bytes: a range at the opposite end of the mapping
    // from every page the tenant touched, with nothing resident in it.
    // That is not a narrower version of the same call — it is a
    // different call, and what it measured was the syscall's empty-range
    // floor. Hence 170-200 ns, hence 7-8x.
    //
    // RE-MEASURED with the timed range anchored at the same end the
    // tenant commits (1 MiB mapping, 200 iterations, aarch64 macOS,
    // 16 KiB pages, three independent runs). Every figure in this table
    // and the next two is the MEAN of 200 samples read off a clock that
    // ticks in whole microseconds, which is why each is a multiple of
    // 5 ns (1 us / 200) — see CD-13 below:
    //
    //   committed   full-range   commit-prefix   ratio
    //     1 page     760-990 ns     385-935 ns   0.94-2.05x
    //     4 pages    910-1425 ns    545-735 ns   1.34-1.94x
    //    16 pages   1545-1750 ns   990-1230 ns   1.30-1.56x
    //    64 pages   3085-3440 ns  2975-3950 ns   0.78-1.10x
    //
    // and the same harness with the BASE anchoring, reproducing the
    // round-5 artefact so the difference is attributable:
    //
    //   committed   full-range   commit-prefix   ratio
    //     1 page        905 ns         155 ns    5.84x
    //     4 pages      1110 ns         175 ns    6.34x
    //    16 pages      1510 ns         310 ns    4.87x
    //    64 pages      2955 ns        2795 ns    1.06x
    //
    // So the ROUND-4 PREMISE STANDS, at roughly its original magnitude:
    // the call is dominated by a syscall floor plus a modest range term
    // (~1.4-2x for a shallow tenant, not ~7x), and narrowing would save
    // a few hundred nanoseconds rather than ~1200. Round 5's "the
    // premise was wrong" is retracted.
    //
    // THE CONCLUSION IS UNCHANGED AND HELD FOR THE SAME REASON IT ALWAYS
    // WAS: DISCOVERING the prefix costs more than the whole call.
    // `mincore` over the same 1 MiB range, measured in the same harness:
    //
    //   committed   mincore(full range)
    //     1 page          15425-16220 ns
    //     4 pages         15525-15895 ns
    //    16 pages         15940-16310 ns
    //    64 pages         15645-16075 ns
    //
    // ~16 microseconds to save at most ~0.5. The narrowing is ~30x
    // net-negative. The reserve is kept because the prefix cannot be
    // discovered cheaply — which is what the judgement below pins, and
    // why it is the right thing to pin: it is the half of the argument
    // that actually decides the design, and it survives either reading
    // of the range term.
    //
    // CD-13: WHAT THE CELL DECIDES ON, AND WITH WHAT CONFIDENCE.
    //
    // The round-6 version of this cell failed on unchanged trees, as
    // "failed without output" in the full suite. Reproduced with 12
    // parallel copies of it: 4 failures in 480 runs, and every failing
    // run had ONE full-range call of 1.18-1.91 ms (a preemption) against
    // an arm median of 2000 ns. Three defects compounded:
    //
    //   1. The statistic was the arithmetic MEAN of each arm,
    //      `total / rounds`, although both helpers were documented as
    //      returning the median and the round-13 record repeated that.
    //      One 1.27 ms sample lifts a 200-sample mean by ~6.3 us, past
    //      the ~6.25 us (discovery / 4) the margin allowed. A mean
    //      tolerates no bad sample at all.
    //   2. The mean was forced by the CLOCK. `CLOCK_MONOTONIC` on macOS
    //      ticks in whole microseconds and the decommits take 1-2 us, so
    //      one sample read 0, 1000 or 2000 ns. Only an average could
    //      recover the magnitudes in the tables above.
    //   3. The three arms ran in separate phases of 200 calls, so a load
    //      burst or a core change (this host has 4 performance and 6
    //      efficiency cores) during one phase moved that arm alone.
    //
    // The failure was SILENT because the margin check was a bare
    // `testing.expect`, which prints nothing, and the ReleaseFast kernel
    // artifact wired into `zig build test` has no error return trace for
    // the test runner to dump in its place.
    //
    // The claim and the 4x margin are unchanged. What changed is the
    // quantity the cell decides on:
    //
    //   * a nanosecond clock (`Io.Clock.awake`, `CLOCK_UPTIME_RAW` on
    //     macOS), so one call is one measurement;
    //   * PAIRED rounds, the three calls back to back over one mapping,
    //     so a uniform slowdown scales both sides of a round's
    //     comparison and cannot change its answer;
    //   * a verdict per round, with the cell's verdict being the answer
    //     of more than half the rounds. A preemption corrupts only the
    //     round it lands in.
    //
    // TOLERANCE: up to 99 of the 200 rounds may be corrupted, in either
    // direction, without changing the verdict. The rule still fires on
    // a real change; the two cells after this one prove both halves.
    //
    // CONFIDENCE, measured on this host (aarch64 macOS, ReleaseFast):
    //
    //   load                  runs   failed   worst run, rounds
    //                                         against the margin
    //   ambient                 60        0       3 of 200
    //   12 parallel copies     480        0       5 of 200
    //
    // Under the 12-way load that failed the round-6 cell 4 times in
    // 480, 262 of 96000 rounds went against the margin: 0.27% per round.
    // A false failure needs 100 in one run. Taking rounds as independent
    // (a stall lands inside one round's timed window, and at that rate
    // stalls are milliseconds apart while a round lasts tens of
    // microseconds), the binomial tail P(X >= 100 of 200) is ~3e-198 at
    // 0.27%, and ~3e-14 even at 25%, ninety times the measured rate.
    //
    // RE-MEASURED with the paired harness: the range, over 60 runs at
    // ambient load, of each run's median per arm (1 page committed):
    //
    //   full-range decommit       1500-2292 ns
    //   commit-prefix decommit    1000-1416 ns
    //   saving, per round          458-1000 ns
    //   mincore over the range   23625-27667 ns
    //
    // The discovery reads higher on this host and OS than round 6's
    // ~16 us, and the saving is about what round 6 said, so the
    // narrowing still loses, by more than 20x.
    if (builtin.os.tag != .macos) return error.SkipZigTest;

    const usable_size: usize = 1024 * 1024;
    const shallow_commit = std.heap.pageSize();

    var rounds: [200]NarrowingCostRound = undefined;
    try measureNarrowingCostRounds(usable_size, shallow_commit, &rounds);
    const judgement = judgeNarrowingCost(&rounds);
    if (judgement.verdict == .narrowing_not_worth_it) return;

    // Every other verdict FAILS, and every failure says what it saw.
    // Round 6 ended on a bare `testing.expect`, which prints nothing,
    // and the ReleaseFast kernel artifact has no error return trace to
    // dump in its place — which is why CD-13's failures read "failed
    // without output".
    std.debug.print(
        "\n=== P0-14 COMMIT-PREFIX NARROWING COST: {t} ===\n" ++
            "{d} paired rounds over a {d} B mapping, {d} B committed at the top.\n" ++
            "A verdict needs {d} rounds.\n" ++
            "  rounds with every call over its floor:       {d}\n" ++
            "  rounds where the saving beat the discovery:  {d}\n" ++
            "  rounds where discovery > {d}x the saving:     {d}\n" ++
            "  full-range decommit:     fastest {d} ns, slowest {d} ns\n" ++
            "  commit-prefix decommit:  fastest {d} ns, slowest {d} ns\n" ++
            "  mincore over the range:  fastest {d} ns, slowest {d} ns\n",
        .{
            judgement.verdict,
            judgement.round_count,
            usable_size,
            shallow_commit,
            judgement.majority,
            judgement.rounds_with_real_calls,
            judgement.rounds_narrowing_paid,
            NARROWING_DISCOVERY_MARGIN,
            judgement.rounds_margin_held,
            judgement.full_range.fastest_ns,
            judgement.full_range.slowest_ns,
            judgement.commit_prefix.fastest_ns,
            judgement.commit_prefix.slowest_ns,
            judgement.prefix_discovery.fastest_ns,
            judgement.prefix_discovery.slowest_ns,
        },
    );
    switch (judgement.verdict) {
        .narrowing_not_worth_it => unreachable,
        .narrowing_worth_it => {
            std.debug.print(
                "The round-4 refutation that kept the hot reserve rested on the\n" ++
                    "discovery costing more than the saving. It no longer does, so\n" ++
                    "`decommitCachedStack` should narrow the call and the reserve\n" ++
                    "should be re-adjudicated.\n",
                .{},
            );
            return error.CommitPrefixNarrowingIsWorthIt;
        },
        .margin_eroded => {
            std.debug.print(
                "The narrowing still loses, but in too few rounds by the stated\n" ++
                    "margin. The argument that kept the hot reserve has weakened\n" ++
                    "and must be re-measured.\n",
                .{},
            );
            return error.CommitPrefixNarrowingMarginEroded;
        },
        .calls_below_floor => {
            std.debug.print(
                "Most rounds timed a call under its floor, so they did not time\n" ++
                    "the syscalls the argument is about. Nothing was measured.\n",
                .{},
            );
            return error.CommitPrefixNarrowingCallsBelowFloor;
        },
    }
}

test "P0-14: one preempted round cannot flip the commit-prefix narrowing verdict" {
    // CD-13. The exact shape of the observed failures: a run whose
    // rounds all say "not worth it" by ~25x, except that ONE full-range
    // call absorbed a scheduler preemption. 1265000 ns is the outlier
    // recorded in a failing run of the round-6 cell under parallel load
    // (full-range median 2000 ns, commit-prefix median 1000 ns,
    // discovery median 25000 ns, all at the 1 us clock that cell used).
    var rounds: [200]NarrowingCostRound = undefined;
    @memset(&rounds, .{
        .full_range_ns = 2000,
        .commit_prefix_ns = 1000,
        .prefix_discovery_ns = 25000,
    });
    rounds[117].full_range_ns = 1265000;

    const judgement = judgeNarrowingCost(&rounds);
    try testing.expectEqual(NarrowingCostJudgement.Verdict.narrowing_not_worth_it, judgement.verdict);
}

test "P0-14: the commit-prefix narrowing verdict still fires when most rounds say so" {
    // The counterpart to the preemption cell: a rule that shrugs off one
    // corrupted round must not also shrug off a REAL change. Each case
    // holds in most rounds and is diluted by interference rounds pulling
    // the other way, so a verdict that tracked the outliers instead of
    // the rounds would miss it.
    var rounds: [200]NarrowingCostRound = undefined;

    // The discovery became cheaper than the saving — the case the cell
    // is the tripwire for — while every call is still over its floor.
    // One stalled discovery call in every tenth round pulls the other
    // way.
    @memset(&rounds, .{
        .full_range_ns = 5000,
        .commit_prefix_ns = 1000,
        .prefix_discovery_ns = 1500,
    });
    for (0..rounds.len / 10) |stalled| rounds[stalled * 10].prefix_discovery_ns = 2_000_000;
    try testing.expectEqual(
        NarrowingCostJudgement.Verdict.narrowing_worth_it,
        judgeNarrowingCost(&rounds).verdict,
    );

    // The discovery still costs more than the saving, but by less than
    // the stated margin.
    @memset(&rounds, .{
        .full_range_ns = 2000,
        .commit_prefix_ns = 1000,
        .prefix_discovery_ns = 3000,
    });
    for (0..rounds.len / 10) |stalled| rounds[stalled * 10].prefix_discovery_ns = 2_000_000;
    try testing.expectEqual(
        NarrowingCostJudgement.Verdict.margin_eroded,
        judgeNarrowingCost(&rounds).verdict,
    );

    // The timed calls are not real syscalls (a stubbed decommit, a
    // broken clock): every comparison would hold vacuously.
    @memset(&rounds, .{
        .full_range_ns = 0,
        .commit_prefix_ns = 0,
        .prefix_discovery_ns = 0,
    });
    for (0..rounds.len / 10) |stalled| rounds[stalled * 10] = .{
        .full_range_ns = 2000,
        .commit_prefix_ns = 1000,
        .prefix_discovery_ns = 25000,
    };
    try testing.expectEqual(
        NarrowingCostJudgement.Verdict.calls_below_floor,
        judgeNarrowingCost(&rounds).verdict,
    );
}

/// Fill `rounds` with `first_count` copies of `first` followed by the rest
/// as copies of `second`.
fn fillTwoKinds(
    rounds: []NarrowingCostRound,
    first_count: usize,
    first: NarrowingCostRound,
    second: NarrowingCostRound,
) void {
    for (rounds, 0..) |*round, index| round.* = if (index < first_count) first else second;
}

test "P0-14: the commit-prefix narrowing verdict flips exactly at a majority of 200 rounds" {
    // CD-13 critic: nothing pinned the majority threshold, so
    // `rounds.len / 2 + 1` could weaken to `/ 10 + 1` unnoticed. Each
    // pair below sits on either side of the 101-round majority.
    var rounds: [200]NarrowingCostRound = undefined;
    const holding: NarrowingCostRound = .{ .full_range_ns = 2000, .commit_prefix_ns = 1000, .prefix_discovery_ns = 25000 };
    const eroded: NarrowingCostRound = .{ .full_range_ns = 2000, .commit_prefix_ns = 1000, .prefix_discovery_ns = 3000 };
    const paying: NarrowingCostRound = .{ .full_range_ns = 5000, .commit_prefix_ns = 1000, .prefix_discovery_ns = 1500 };
    const zeroed: NarrowingCostRound = .{ .full_range_ns = 0, .commit_prefix_ns = 0, .prefix_discovery_ns = 0 };
    const Verdict = NarrowingCostJudgement.Verdict;

    fillTwoKinds(&rounds, 101, holding, eroded);
    try testing.expectEqual(@as(usize, 101), judgeNarrowingCost(&rounds).majority);
    try testing.expectEqual(Verdict.narrowing_not_worth_it, judgeNarrowingCost(&rounds).verdict);
    fillTwoKinds(&rounds, 100, holding, eroded);
    try testing.expectEqual(Verdict.margin_eroded, judgeNarrowingCost(&rounds).verdict);

    fillTwoKinds(&rounds, 101, paying, holding);
    try testing.expectEqual(Verdict.narrowing_worth_it, judgeNarrowingCost(&rounds).verdict);
    fillTwoKinds(&rounds, 100, paying, holding);
    try testing.expectEqual(Verdict.margin_eroded, judgeNarrowingCost(&rounds).verdict);

    fillTwoKinds(&rounds, 101, holding, zeroed);
    try testing.expectEqual(Verdict.narrowing_not_worth_it, judgeNarrowingCost(&rounds).verdict);
    fillTwoKinds(&rounds, 100, holding, zeroed);
    try testing.expectEqual(Verdict.calls_below_floor, judgeNarrowingCost(&rounds).verdict);
}

test "P0-14: the commit-prefix narrowing verdict flips exactly at the discovery margin" {
    // Discovery must exceed NARROWING_DISCOVERY_MARGIN (4) times the
    // 1000 ns saving: 4000 ns is on the margin and does not count, 4001
    // does. Lowering the margin to 3 moves the first case.
    var rounds: [200]NarrowingCostRound = undefined;
    @memset(&rounds, .{ .full_range_ns = 2000, .commit_prefix_ns = 1000, .prefix_discovery_ns = 4000 });
    try testing.expectEqual(NarrowingCostJudgement.Verdict.margin_eroded, judgeNarrowingCost(&rounds).verdict);
    @memset(&rounds, .{ .full_range_ns = 2000, .commit_prefix_ns = 1000, .prefix_discovery_ns = 4001 });
    try testing.expectEqual(NarrowingCostJudgement.Verdict.narrowing_not_worth_it, judgeNarrowingCost(&rounds).verdict);
}

/// How many times over the prefix discovery must out-cost the narrowing's
/// saving, within one round, for that round to say the narrowing is not
/// worth it.
///
/// Round 6's figure, unchanged by CD-13: the fix changed the statistic,
/// not the bar. A margin rather than a bare inequality, so a round where
/// the two land close together counts AGAINST the design instead of
/// quietly weakening the argument.
const NARROWING_DISCOVERY_MARGIN: u64 = 4;

/// Per-call floors, in nanoseconds, below which a timed call cannot have
/// been the syscall it is named for. A stubbed decommit or a stopped clock
/// would make every comparison hold vacuously — a zero saving is smaller
/// than any discovery — so a round with a call under its floor cannot
/// vote that the design holds.
const NARROWING_FULL_RANGE_FLOOR_NS: u64 = 100;
const NARROWING_COMMIT_PREFIX_FLOOR_NS: u64 = 50;
const NARROWING_DISCOVERY_FLOOR_NS: u64 = 1000;

/// One PAIRED round of the commit-prefix narrowing cost cell: the three
/// calls the narrowing argument compares, timed back to back over one
/// mapping in the same state.
///
/// Back to back is the point. A round spans a few tens of microseconds,
/// so its three calls run on the same core, at the same clock speed,
/// inside the same scheduling slice. Whatever slows a whole round down
/// scales both sides of its comparison alike, and a preemption corrupts
/// only the round it lands in.
const NarrowingCostRound = struct {
    /// The shipped decommit: `decommitRange` over the full usable range.
    full_range_ns: u64,
    /// The proposed narrowed decommit: `decommitRange` over the committed
    /// prefix alone, at the top of the mapping where the tenant committed.
    commit_prefix_ns: u64,
    /// The price of narrowing: one `mincore` over the full range, which a
    /// narrowed decommit would have to pay first to learn where the
    /// prefix ends.
    prefix_discovery_ns: u64,

    /// The most the narrowing could save in this round.
    fn saving(round: NarrowingCostRound) u64 {
        return round.full_range_ns -| round.commit_prefix_ns;
    }
};

/// The verdict `judgeNarrowingCost` reached, and the round counts it was
/// reached from, so a failing cell can print what it saw.
const NarrowingCostJudgement = struct {
    verdict: Verdict,
    round_count: usize,
    /// How many rounds a verdict needs: more than half of `round_count`.
    majority: usize,
    /// Rounds in which every call cleared its floor.
    rounds_with_real_calls: usize,
    /// Rounds with real calls in which the saving exceeded the discovery.
    rounds_narrowing_paid: usize,
    /// Rounds with real calls in which the discovery exceeded
    /// `NARROWING_DISCOVERY_MARGIN` times the saving.
    rounds_margin_held: usize,
    full_range: Spread,
    commit_prefix: Spread,
    prefix_discovery: Spread,

    const Verdict = enum {
        /// In most rounds the discovery costs more than
        /// `NARROWING_DISCOVERY_MARGIN` times the saving: the design holds.
        narrowing_not_worth_it,
        /// In most rounds the saving exceeds the discovery: narrowing
        /// pays, and the hot reserve must be re-adjudicated.
        narrowing_worth_it,
        /// Neither: the margin holds in too few rounds to call it.
        margin_eroded,
        /// Most rounds have a call under its floor, so nothing real was
        /// measured.
        calls_below_floor,
    };

    /// The fastest and slowest sample of one arm. Reported, never judged:
    /// the fastest is the uncontended cost, and the slowest is the worst
    /// interference the run absorbed.
    const Spread = struct {
        fastest_ns: u64 = std.math.maxInt(u64),
        slowest_ns: u64 = 0,

        fn include(spread: *Spread, sample_ns: u64) void {
            spread.fastest_ns = @min(spread.fastest_ns, sample_ns);
            spread.slowest_ns = @max(spread.slowest_ns, sample_ns);
        }
    };
};

/// Decide the commit-prefix narrowing question from paired rounds.
///
/// Each round answers on its own, and a verdict needs MORE THAN HALF of
/// them: it is the median round's answer, not the answer of the mean
/// round. See the cost cell for why, and for the tolerance and
/// confidence that gives.
fn judgeNarrowingCost(rounds: []const NarrowingCostRound) NarrowingCostJudgement {
    std.debug.assert(rounds.len > 0);
    var judgement: NarrowingCostJudgement = .{
        .verdict = undefined,
        .round_count = rounds.len,
        .majority = rounds.len / 2 + 1,
        .rounds_with_real_calls = 0,
        .rounds_narrowing_paid = 0,
        .rounds_margin_held = 0,
        .full_range = .{},
        .commit_prefix = .{},
        .prefix_discovery = .{},
    };
    for (rounds) |round| {
        judgement.full_range.include(round.full_range_ns);
        judgement.commit_prefix.include(round.commit_prefix_ns);
        judgement.prefix_discovery.include(round.prefix_discovery_ns);

        const calls_are_real = round.full_range_ns >= NARROWING_FULL_RANGE_FLOOR_NS and
            round.commit_prefix_ns >= NARROWING_COMMIT_PREFIX_FLOOR_NS and
            round.prefix_discovery_ns >= NARROWING_DISCOVERY_FLOOR_NS;
        if (!calls_are_real) continue;
        judgement.rounds_with_real_calls += 1;

        const saving = round.saving();
        if (saving > round.prefix_discovery_ns) judgement.rounds_narrowing_paid += 1;
        if (round.prefix_discovery_ns > saving *| NARROWING_DISCOVERY_MARGIN) {
            judgement.rounds_margin_held += 1;
        }
    }

    judgement.verdict = if (judgement.rounds_with_real_calls < judgement.majority)
        .calls_below_floor
    else if (judgement.rounds_narrowing_paid >= judgement.majority)
        .narrowing_worth_it
    else if (judgement.rounds_margin_held < judgement.majority)
        .margin_eroded
    else
        .narrowing_not_worth_it;
    return judgement;
}

/// Fill `rounds` with paired timings over ONE fresh mapping of
/// `usable_size` bytes. The top `commit_bytes` are faulted in before
/// every timed call, so each call starts from the same state: only the
/// tenant's committed prefix resident. A decommitted range is cheap to
/// decommit again, so without the re-fault every call after the first
/// would price the second call rather than the first.
///
/// Deliberately calls `decommitRange` — the pool's own decommit — rather
/// than `madvise` directly, so the cell measures the code path that
/// ships, including its macOS `FREE_REUSABLE`-then-`FREE` fallback.
///
/// ## Which END of the mapping (round 6)
///
/// A stack grows DOWNWARD, so a tenant's committed prefix is the TOP
/// `commit_bytes` of the usable range, and the narrowed decommit is timed
/// over exactly those bytes. Round 5 timed it from the mapping BASE: an
/// untouched range at the opposite end, so it measured the syscall's
/// empty-range floor and reported it as the cost of narrowing. That is
/// where its retracted 7-8x came from.
///
/// ## Which CLOCK (CD-13)
///
/// `Io.Clock.awake`, which is `CLOCK_UPTIME_RAW` on macOS. The round-6
/// helpers read `CLOCK_MONOTONIC`, which macOS reports in whole
/// microseconds, coarser than the calls being timed. A single sample was
/// 0, 1000 or 2000 ns, so only a mean over many could say anything, and
/// the mean is what one preemption could move.
fn measureNarrowingCostRounds(
    usable_size: usize,
    commit_bytes: usize,
    rounds: []NarrowingCostRound,
) !void {
    const page = std.heap.pageSize();
    // Sized for a 1 MiB range at the smallest page size the pool
    // supports; a larger range would need a heap buffer, and the cell
    // only ever asks about the production stack size.
    var residency: [1024]u8 = undefined;
    if (usable_size / page > residency.len) return error.SkipZigTest;

    const mapping = posix.mmap(
        null,
        usable_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    ) catch return error.SkipZigTest;
    defer posix.munmap(mapping);

    std.debug.assert(commit_bytes <= mapping.len);
    const mapping_start = @intFromPtr(mapping.ptr);
    const commit_prefix_start = mapping_start + (mapping.len - commit_bytes);

    for (rounds) |*round| {
        faultInTopBytes(mapping, commit_bytes);
        var started = std.Io.Clock.now(.awake, testing.io);
        decommitRange(mapping_start, mapping.len);
        round.full_range_ns = nanosecondsSince(started);

        faultInTopBytes(mapping, commit_bytes);
        started = std.Io.Clock.now(.awake, testing.io);
        decommitRange(commit_prefix_start, commit_bytes);
        round.commit_prefix_ns = nanosecondsSince(started);

        faultInTopBytes(mapping, commit_bytes);
        started = std.Io.Clock.now(.awake, testing.io);
        _ = std.c.mincore(@ptrCast(mapping.ptr), mapping.len, &residency);
        round.prefix_discovery_ns = nanosecondsSince(started);
        // Return the range so the next round's first commit re-faults,
        // keeping every timed call in the same state.
        decommitRange(mapping_start, mapping.len);
    }
}

/// Write one byte into each page of the top `commit_bytes` of `mapping`,
/// the end a downward-growing stack commits from.
fn faultInTopBytes(mapping: []u8, commit_bytes: usize) void {
    var offset: usize = 0;
    while (offset < commit_bytes) : (offset += std.heap.pageSize()) {
        mapping[mapping.len - 1 - offset] = 0xA5;
    }
}

/// Nanoseconds elapsed on the `awake` clock since `started`.
fn nanosecondsSince(started: std.Io.Timestamp) u64 {
    const ended = std.Io.Clock.now(.awake, testing.io);
    return @intCast(@max(0, ended.nanoseconds - started.nanoseconds));
}
