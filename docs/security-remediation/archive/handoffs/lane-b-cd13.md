# Lane B — CD-13 handoff

- Program: **CD-13** ("A P0-14 stack_pool timing cell fails intermittently"), relates to P0-14.
- Branch: `lane-b-cd13`, based on `6e7c913d`.
- Worktree: `/Users/bcardarella/projects/zap/.claude/worktrees/agent-a93bfae9cc6a9b782`
- Fix commit: `1ef11f21` — `fix(p014): decide the commit-prefix narrowing cell on paired rounds, not means (CD-13)`
- Only file changed by the fix: `src/runtime/concurrency/stack_pool.zig` (test section only, after `const testing = std.testing;`). No spine file, no `build.zig`, no ledger edit.
- Suggested ledger status: CD-13 `fixed`. Root-caused and reproduced; the cell decides on a stated tolerance with a measured confidence; 20/20 stability runs under load.

## Root cause (with evidence)

**What the cell compared.** It measured three wall-clock quantities over a 1 MiB mapping with 1 page committed at the top:
- `full_range`: the shipped `decommitRange` over the whole range;
- `commit_prefix`: `decommitRange` over the committed page only;
- `prefix_discovery`: one `mincore` over the whole range.

It then asserted `prefix_discovery > (full_range - commit_prefix) * 4`.

**Why the result could flip between runs.** Three defects compounded:

1. **The statistic was the arithmetic MEAN**, `total / rounds`, of 200 samples per arm. The two helper docs said "Median nanoseconds", and the round-13 ledger record repeats "median". A mean has breakdown point 0: one bad sample moves it without bound.
2. **The mean was forced by the clock.** `testMonotonicNanoseconds` read `CLOCK_MONOTONIC`, which macOS reports in whole microseconds, while the calls take 1-2 us. Every instrumented sample was a multiple of 1000 ns, and every figure the cell ever published is a multiple of 5 ns (1 us / 200).
3. **The arms ran in separate 200-call phases.** A load burst, or a move between core types, during one phase moved that arm alone. This host has 4 performance and 6 efficiency cores.

**Reproduction.** The round-6 cell was run with temporary per-arm mean/min/median/max instrumentation, uncommitted and reverted. Binary: the ReleaseFast kernel test, filter `narrowing the decommit`.

| load | runs | failed |
|---|---|---|
| ambient (other lanes building, load average about 7) | 60 | 0 |
| 20 × `yes` CPU hogs | 60 | 0 |
| 16 × fork-storm loops | 60 | 0 |
| **12 parallel copies of the cell** | **480** | **4** |

All four failing runs show the same signature: ONE full-range sample of 1.18-1.91 ms against an arm median of 2000 ns.

```
full_range mean=8290  min=1000 median=2000 max=1265000 | prefix mean=1340 median=1000 | discovery mean=24990 median=25000 -> saving=6950, 4x=27800 > 24990 FAIL
full_range mean=11990 min=1000 median=2000 max=1908000 | prefix mean=2815 median=2000 | discovery mean=28755 median=25000 -> saving=9175 FAIL
full_range mean=8260  min=1000 median=2000 max=1177000 | prefix mean=1305 median=1000 (min=0) | discovery mean=25450 -> saving=6955 FAIL
full_range mean=8545  min=1000 median=2000 max=1311000 | prefix mean=1310 median=1000 | discovery mean=25265 -> saving=7235 FAIL
```

Arithmetic for the first run: one 1.265 ms sample adds 1265000 / 200 ≈ 6.3 us to the mean. The margin only allows discovery / 4 ≈ 6.25 us. On the medians, every failing run passes by about 25x.

**Why the failure had no output.** The failing statement was the bare `try testing.expect(prefix_discovery > saving * 4)`. `testing.expect` prints nothing. The `CommitPrefixNarrowingIsWorthIt` branch does print, so it cannot have been the silent failure. The non-vacuity floors (100 / 50 / 1000 ns) are 10-25x clear of every measurement, which leaves the margin check.

In server mode the test runner prints an error return trace only if `@errorReturnTrace()` is non-null (`~/projects/zig/lib/compiler/test_runner.zig:147`). The **ReleaseFast** kernel artifact has no error return traces, and it has been wired into `zig build test` since P0-14 round 6 (`build.zig:530`). `Run.zig:1971` then reports `'<name>' failed without output`. In the Debug artifact the same failure would have printed a trace.

## What changed (commit 1ef11f21)

- The claim and the 4x margin are unchanged. The fix changes the statistic, not the threshold.
- **Clock**: `std.Io.Clock.now(.awake, testing.io)`, which is `CLOCK_UPTIME_RAW` on macOS (nanosecond resolution). This is the same idiom `p014_latency_measure.zig` already uses. `testMonotonicNanoseconds` is deleted; this cell was its only user.
- **Paired rounds**: `measureNarrowingCostRounds` replaces `measureMadviseNanoseconds` and `measureMincoreNanoseconds`. Each of its 200 rounds times the three calls back to back on one mapping, re-faulting the top page before each call. A uniform slowdown (clock speed, core type) scales both sides of a round's comparison and cannot change its answer.
- **Decision**: `judgeNarrowingCost` is a pure function over the rounds.
  - Each round votes on its own. A round with a call under its floor cannot vote that the design holds.
  - The verdict is the answer of more than half the rounds (101 of 200).
  - Verdicts: `narrowing_not_worth_it` (pass), `narrowing_worth_it`, `margin_eroded`, `calls_below_floor`.
- **Every failing verdict prints a report**: round counts, the majority needed, and the fastest and slowest sample per arm. Each verdict also returns its own error: `CommitPrefixNarrowingIsWorthIt` (kept), `CommitPrefixNarrowingMarginEroded`, `CommitPrefixNarrowingCallsBelowFloor`.
- **Two new deterministic cells** (synthetic rounds, no timing):
  - `P0-14: one preempted round cannot flip the commit-prefix narrowing verdict`: the observed failure shape, with a 1265000 ns outlier.
  - `P0-14: the commit-prefix narrowing verdict still fires when most rounds say so`: covers worth-it, margin-eroded and below-floor, each diluted by 10% interference rounds pulling the other way. This proves the robust rule is not vacuous.
- **The cell comment records it all**: root cause, tolerance, confidence and a re-measured table. The round-6 tables are annotated as means of whole-us samples, not deleted.

**Tolerance**: up to 99 of 200 rounds may be corrupted, in either direction, without changing the verdict.

**Confidence (measured)**: under the 12-way load that failed the old cell 4/480, the new cell went 480/480. The worst run had 5 of 200 rounds against the margin. Overall, 262 of 96000 rounds went against it: 0.27% per round. Assuming independent rounds, the binomial tail P(X ≥ 100 of 200) is about 3e-198 at 0.27%, and about 3e-14 even at 25%.

**Re-measured with the paired harness** (60 runs at ambient load; the range of each run's per-arm median; 1 page committed):

| quantity | range |
|---|---|
| full-range decommit | 1500-2292 ns |
| commit-prefix decommit | 1000-1416 ns |
| saving, per round | 458-1000 ns |
| mincore discovery | 23625-27667 ns |

The narrowing still loses, by more than 20x.

## Red / green evidence

Flags used for every `zig build` below:
`FLAGS="-Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache --summary all"`, with `~/projects/zig/zig-out/bin/zig`.

I used `test-kernel`, the `zig build` step that builds exactly the two kernel artifacts (Debug and ReleaseFast) through which `zig build test` runs these cells.

- **RED.** I wrote the final decision-rule tests first, against a `judgeNarrowingCost` that transcribed the round-6 mean rule. I re-confirmed this after the final test values were settled, by swapping the judge body back temporarily.
  - Command: `zig build test-kernel -Dtest-filter='narrowing verdict' $FLAGS`
  - Result: `Build Summary: 2/5 steps succeeded (2 failed); 2/6 tests passed (4 failed)`. Both artifacts fail the same two cells:
    - `one preempted round cannot flip ...`: `expected .narrowing_not_worth_it, found .margin_eroded`
    - `... still fires when most rounds say so`: `expected .narrowing_worth_it, found .narrowing_not_worth_it`
- **GREEN, focused**: `zig build test-kernel -Dtest-filter='narrowing' $FLAGS` gives `5/5 steps succeeded; 8/8 tests passed`.
- **GREEN, whole kernel suite**: `zig build test-kernel $FLAGS` gives Debug `431 pass, 1 skip (432 total)` and ReleaseFast `428 pass, 4 skip (432 total)`.
- **STABILITY, 20 in a row under load.**
  - Method: 20 consecutive runs of `zig build test-kernel -Dtest-filter=stack_pool $FLAGS`. Meanwhile 12 parallel loops ran the UNFILTERED kernel suite binaries, Debug and ReleaseFast alternating. Load average was about 21 on 10 CPUs at the end. The load script was scratch and has been deleted.
  - Result: **20/20** runs exit 0, each `Build Summary: 5/5 steps succeeded; 54/54 tests passed`. That is 26 stack_pool cells plus `concurrency.test_0`, times 2 artifacts.
- **STABILITY, the reproduction load**: the final ReleaseFast stack_pool-filtered binary, 12 parallel × 40 runs, gave **480/480** exit 0, each `All 27 tests passed`.
- **Neighbouring gate**: `zig test tools/doc_measurement_drift_gate_test.zig` gives `All 13 tests passed`. That gate reads `stack_pool.zig`'s residency tables, which are untouched. `src/runtime_os_portability_gate.zig` stops scanning `stack_pool.zig` at `const testing = std.testing;`, and every change here is after that line.
- Not run, per lane rules: the full `zig build test` and `zig build zir-test`.

## New defects / ledger facts found (not fixed here)

1. **Ledger text is wrong about the statistic.** The round-13 records (ledger around line 7809 "it measures median madvise and mincore latency", and the matching `measured_evidence` around line 9203) say "median". The cell computed the arithmetic mean. The orchestrator should correct or annotate these.
2. **The published madvise/mincore figures are means of whole-microsecond samples.** This covers the cell's round-6 tables and the ledger's P0-14 round-5/6 numbers: 1425/200 ns, 760-990 ns, 15537-19352 ns, "~16 us". They are historical and stay valid as means. But on this host and OS today, `mincore` over 1 MiB measures 23.6-27.7 us (per-run medians), not ~16 us. The conclusion only strengthens.
3. **The discovery arm ignores `mincore`'s return value** (unchanged from round 6). A failing `mincore` returns fast, and only the 1000 ns floor would catch it. Also, a genuinely sub-microsecond `mincore` would read as `calls_below_floor` rather than `narrowing_worth_it`. That verdict still fails loudly with a report, so the tripwire is not lost, only labelled differently. Recorded, not changed: out of scope.
4. **Pre-existing**: `src/runtime/concurrency/stack_pool.zig` is not `zig fmt` clean at `6e7c913d`. There is a stray blank line before the `};` closing `Stack`, around line 578. Left as is to keep the diff focused.

## SPINE REQUEST

None.

## Next step

- Orchestrator: land `1ef11f21`, mark CD-13 fixed with the evidence above, and correct the "median" wording in the round-13 records (item 1).
- The next full sequential `zig build test` should no longer list this cell. If it ever fails, it now prints the round counts and per-arm spreads, so the cause will be visible.
