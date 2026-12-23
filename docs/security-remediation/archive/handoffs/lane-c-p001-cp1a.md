# Lane C, p001-cp1a: P0-01 CP1a reds outside the spine (Lane C half)

Program: P0-01 (checkpoint CP1a, Lane C share: spec section 8 row CP1a). Branch `lane-c-p001-cp1a`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-aadb65cee61e4120b`, base `5cf3ec87` (the campaign tip when the
worktree was created; `security/remediation-wave-4-p0-07-pattern-identity` has since gained one docs commit `69d16980`).
Spec: `tmp/lane-handoff/p0-01-spec.md`. No spine file, runtime source, `build.zig`, CLAUDE.md or ledger touched.

## What changed

Commits (tests, fixtures, runner, guard, bench only):
- `41af0282` test(raise): suites `test/raise_cleanup_test.zap` (Z-CL1..7) + `test/raise_cleanup_test/{payload,holder}.zap`,
  `test/concurrency/raise_control_flow_test.zap` (Z-CF1..7, 9 and the closure/reference/generic cells of Z-CF8),
  `test/concurrency/raise_policy_helper.zap`, `test/concurrency/raise_protocol_dispatch_test.zap` (Z-CF8 protocol case, own
  file), and `tools/raise_transport_name_guard_test.zig` (C6).
- `525b75d8` test(raise): `script_fixtures/run_process_raise_proof.sh` + `script_fixtures/process_raise/**` (S-ROOT1/2,
  S-OFF1, S-SEAL1a/b/c, S-BLK1, S-INC1, S-SEED), the five stdout-checked effect fixtures with `.expected` files, and the
  `run_error_matrix.sh` tightening (T12).
- `ce3091eb` bench: `bench/raise-latency/**` (harness) and its recorded base result.

Not done here, by the brief: K1-K8, R1-R3 and `test/concurrency/process_raise_test.zap` (Lane B); C1-C5, C7, C8 (spine, CP1b).

## Decisions assumed (spec recommended option; the user's answers are pending)
Q1 match_error/panic/nil_error not rescuable (root_match_error fixture); Q2 exit reason = the error's kind atom (S-ROOT2 report
text, P7 `a_down_reason=seed_yielding_error`); Q3 reporter by trusted-stdlib role (S-SEAL1c; the attribute SPELLING is a
placeholder `@raise_reporter` in `seal_reporter_role_claim.zap` until CP6 fixes it); Q4 transport sealed by P1-05-F's
compiler-only class (S-SEAL1b asserts the word `compiler-only` in the diagnostic: assumed wording); Q5 `after` does not run on
kill (not exercised: Z-CF9 covers normal, rescued, re-raised and propagated exits only); Q6 root keeps report + exit 1
(S-ROOT1/S-OFF1); Q7 raise escaping a `Process.blocking` entry = located compile error (S-BLK1). Each fixture/suite header says so.

## Base state: EVERY raise-bearing program is compile-blocked at this tip (read this first)

Three independent base defects stop any program that declares or raises an error before it can run. They are why every
new red is a compile failure today and none can yet fail "for the reason the spec names":
1. CD-16: `ErrorVTable_for_<Error>.zig: expected type 'zap_runtime.ProtocolBoxVTableHeader', found '...__struct_N'`.
2. Lane A queue item 1: `root source file struct 'Kernel' has no member named 'abort_recoverable_raise__0'` (stale hardcoded symbol).
3. CD-03 family (rescue arms): `malformed ZIR: control reaches the end of a N-instruction body whose last instruction (call) is
   not noreturn`, and `value with comptime-only type 'comptime_int' depends on runtime control flow`.
Cells are marked below with the blocker(s). After CD-16 + item 1 + the CD-03 rescue-arm fix land, re-run everything: the real
red text of each cell is then recorded for the first time. NEW DEFECT D1 (below) may block more than the three above.

## Red table (base: Debug, flags before the path, manifest mode where a fixture dir exists)

Zest suites (manifest-mode trees under `tmp/trees/*`, `zap test`, HOME private, ZAP_NO_MANIFEST_DAEMON=1):

| Suite | Command flags | Base result | Failure text (backend; front end passes) | Reason named by spec / owner |
|---|---|---|---|---|
| raise_cleanup_test (Z-CL1..7) | `-Doptimize=Debug -Dmemory=Memory.Tracking -Druntime-concurrency=off` | 11 compilation errors, 0 tests run | 2x ErrorVTable header (CD-16); 3x `expected type 'i64', found 'anyerror!i64'`; 4x malformed ZIR rescue-arm (CD-03); 1x comptime_int; 1x `Kernel...abort_recoverable_raise__0` (item 1) | Z-CL1, Z-CL2 T10 leak (CP3 edge drops); Z-CL5 (CP3 after-splice); Z-CL6 T3 (CP2 K1 + CP3); Z-CL3, CL4, CL7 guards |
| raise_cleanup_test | `-Doptimize=Debug` (ARC, concurrency on) | same 11 errors | same | behavioural parity run |
| raise_control_flow_test (Z-CF1..9) | `-Doptimize=Debug` | 7 compilation errors, 0 tests run | 1x `anyerror!i64` mismatch; 1x malformed ZIR; 2x comptime_int; 2x ErrorVTable (CD-16); 1x `Kernel...abort_recoverable_raise__0` | Z-CF1..8 T1/T2/T3 (CP3); Z-CF9 guard |
| raise_protocol_dispatch_test | `-Doptimize=Debug` | 5 compilation errors | `RaiseDispatchActionVTable_for_RaiseDispatchDenying: expected type 'i64', found 'anyerror!i64' ... function cannot return an error` (THIS is the real C8 base failure: a raising non-parametric impl makes a vtable type mismatch); `RaiseDispatchDenying.zig: expected type 'anyerror!i64', found 'RaiseDispatchDenied'`; ErrorVTable x3 (CD-16) | CP4 protocol-slot raise join (C8's twin) |

Script cells (`script_fixtures/run_process_raise_proof.sh -Doptimize=Debug`, `P0_01_SEED_COUNT=2`; log `tmp/evidence/proof-base.log`):
see the table in section "Runner result at base" below.

## Runner result at base (`tmp/evidence/proof-base.log`): 28 FAIL, 12 PASS, exit 1

| Case | Base outcome | Failure text | Owning checkpoint |
|---|---|---|---|
| S-ROOT1 on/off | FAIL x6 | the program does not build: CD-16 ErrorVTable + item-1 `Kernel...abort_recoverable_raise__0` (the REPRO-RAISE-TERMINUS-01 symbol) | CP6 (+ item 1 to reach runtime) |
| S-ROOT2 | FAIL x2 | does not build (CD-16, item 1); T8 (exit 0 on a signal-killed root) and T7 (raising spawn entry) are masked behind that | CP2 (K8, root status), CP6 |
| S-OFF1 match_error (both gates) | PASS x5: GUARD, runs at base, exit 1, `** (match_error) no matching case clause`, identical header both gates | none | stays green |
| S-OFF1 unhandled-raise header equal across gates | FAIL | no header (does not build) | CP6 |
| S-SEAL1a Kernel.recoverable_raise | FAIL x2 | passes the front end (the public call type-checks), dies only at the CD-16 backend error | CP3 deletes it from lib/kernel.zap, CP6 |
| S-SEAL1b :zig.RaiseTransport.take | FAIL x2 | backend only: `zap_runtime has no member named 'RaiseTransport'`; no `compiler-only` diagnostic | CP6 (Q4, P1-05-F class) |
| S-SEAL1c reporter role claim | FAIL x4: REAL red | compiles and RUNS, exit 0, prints `SEAL_REPORTER_CLAIM_RAN` (unknown attribute ignored) | CP6 (collector role, Q3) |
| S-BLK1 | FAIL x3 | does not build (CD-16, item 1) so the runtime `@compileError` of `validateBlockingEntrySignature` is not even reached | CP6 (Q7) |
| S-INC1 | FAIL x6 | cold build of the PURE callee fails: ErrorVTable (the error is declared in the caller file) AND D1 `comptime_int` in `if deny { 1 } else { 2 }`; the daemon reports `Initial incremental build failed (BackendError)` | CP3 guard (re-lowering of callers) |
| S-SEED | FAIL x2 | P7 does not build (CD-16, item 1); the seeded loops are skipped, not counted | CP2 (K3/K4) + CP6 |

Of the 12 PASS, 5 are the genuine S-OFF1 match_error guards and 7 are `refute` assertions on a program that never built
(vacuous at base; they become load-bearing once it builds).

Other cells:

| Cell | Base result | Owner |
|---|---|---|
| C6 `zig test tools/raise_transport_name_guard_test.zig` | RED, 257 forbidden occurrences in 13 files: recoverable_raise 149 (runtime.zig 55, ir.zig 32, arc_liveness.zig 26, hir.zig 16, zir_builder.zig 8, arc_param_convention.zig 4, zir_integration_tests.zig 3, monomorphize/generalized_escape/arc_ownership 1 each), raise_occurred 30 (ir 11, hir 7, monomorphize 5, zir_builder 2, runtime 2), do_raise 78 (hir 21, desugar 20, ir 15, types 6, runtime 6, zir_builder 2, arc_liveness 2, ast 1); `recoverable__raise` 0 (forward-looking: the injective respelling of item 1) | CP3 deletes hir/ir/arc/monomorphize/desugar sites, CP6 the runtime/zir_builder ones. The spec said "9 sites"; the real count is far higher |
| matrix tightening (T12) | RED then GREEN on a single fixture, see below | done |
| bench `try_no_raise` | measured, see below | — |

## Matrix tightening evidence (T12)

`script_fixtures/run_error_matrix.sh` now (a) requires the `** (` crash-report header on stderr for an `EXPECT_ABORT` fixture,
(b) compares stdout byte for byte to a sibling `<fixture>.expected`, (c) takes `ZAP` from the environment. DEVIATION from the
spec text ("and no compile `error:`"): a bare `error:` line cannot be the marker today, because EVERY script prints a bogus
`error: argument 1 expects callable 'fn() -> Nil', got 'Function'` (Lane A queue item 6) while still compiling and running. The
header requirement alone separates the two (only a program that ran prints it); a missing header is named
`compile-error-not-abort` when a build-failure banner is present.

Single-fixture evidence (the classifier of each script run on `tmp/evidence/repros/unhandled_aborts.zap`, a program with a syntax error
named like an expected abort; `tmp/classify_demo.sh`):
- OLD script (HEAD): `EXPECTED-ABORT(ok) unhandled_aborts.zap` (compile failure passes as an intended abort: the T12 hole).
- NEW script: `FAIL(abort-without-crash-report) unhandled_aborts.zap`.
- Controls on NEW: a genuinely aborting program named `unhandled_cross_fn.zap` -> `EXPECTED-ABORT(ok)`; `basic.zap` with a
  mismatching `.expected` -> `FAIL(stdout-mismatch)`, matching `.expected` -> `PASS`.
Note: at this base every compile failure that goes through the backend already contains `internal compiler error` and so is
classified `CRASH` by the pre-existing marker; the tightening matters for front-end failures and after that ICE note changes.
Whole-matrix base run (`run_error_matrix.sh` ARC, log `tmp/evidence/matrix-new.log`): stopped after 20 of the ~50 fixtures (about 80 s
each on a loaded host): all 20 `try_rescue` fixtures read `CRASH` (the backend's `internal compiler error` note), including
the new `double_raise_first_wins` and `effect_after_direct_raise`. The Tracking pass and the other two directories were not run:
every fixture that declares an error fails to compile identically at this base. Owed after CD-16/item 1: both managers, all
~50 fixtures; expected after P0-01: PASS for the new effect fixtures with their `.expected` stdout.

## Bench (`bench/raise-latency`, ledger `runtime_raise_latency_ns`)
`bench/raise-latency/run.sh --variant base=<zap> --samples 5` (commit `ce3091eb`; raw samples committed in
`bench/raise-latency/results/base-5cf3ec87-try_no_raise.tsv`). Binaries built `-Doptimize=ReleaseFast`, host shared with other lanes
(noisy). Base capture at `5cf3ec87`:

| Scenario | Base |
|---|---|
| (a) `try_no_raise` | median 0.438 ns/op (min 0.420, max 0.465; 5 samples; 1,048,576,000 iterations calibrated to ~300 ms) |
| (b) `lexical_raise_rescue`, (c) `propagate_{plain,owned}_{1,3,10}`, (d) `reraise_after`, (e) `happy_callee` | BLOCKED (target `raising`): item 1 `Kernel...abort_recoverable_raise__0` + CD-16 vtable |
| (f) `child_raise_until_down`, `kill_until_down` | BLOCKED (target `process`): CD-16 vtable, T7 `error union is discarded` |

The CP7 base for (b)-(f) CANNOT be captured at this tip: re-capture on the first commit that compiles raising programs and
before CP2, with `--variant base=... --variant change=...` for the paired interleaved comparison. Targets are separate so one
blocked group does not hide another. Scenario sources were front-end checked only (the backend stops them), so their runtime
behaviour is unverified until then. Resolution: `Process.monotonic_millis` is millisecond; the driver calibrates ~300 ms runs
and prints `ps_per_op`.

## SPINE REQUESTS
None.

Non-spine request (build.zig is off-limits to this lane): wire `tools/raise_transport_name_guard_test.zig` into `build.zig`'s
`test_step` the way `synthetic_source_guard_tests` is, at the checkpoint where it turns green (CP6). It is RED by design now,
so wiring it earlier breaks `zig build test`.

## New defects found (not fixed; owners unassigned unless stated)
D1. A bare integer literal returned from the branches of an `if` or `case` in an `i64` function does not compile at this tip:
    `value with comptime-only type 'comptime_int' depends on runtime control flow` (repro `tmp/evidence/repros/literal_arms.zap` and
    `literal_arms2.zap`: `fn pick(deny :: Bool) -> i64 { if deny { 1 } else { 2 } }`). Not CD-16; the CD-03 note
    in lane-c-cd03 mentions it only for rescue arms. It blocks the incremental S-INC1 pure callee and every cell using
    `-> -1` rescue arms or literal `if` arms. Needs an owner BEFORE CP3 (else CP3's reds fail for this reason).
D2. `List.length(args)` on `main`'s `args :: [String]` fails in the backend: `zap_runtime.zig: type '[*:0]const u8' has no members`
    (script mode and manifest mode). Use `System.arg_count()`/`System.arg_at(i)`; the fixtures and bench do.
D3. A dotted `pub error Ns.Name` declared in a project (non-lib) file whose `Ns` is also a struct: the generated
    `ErrorVTable_for_Ns_Name` reports `no member named 'kind__1'/'message__1'/'source__1'/'code__1'` on the struct (seen with
    `RaiseCleanupTest.FirstError`); plain error names do not. The suites therefore use plain names (`CleanupFirstError`).
D4. A standalone `pub error` file outside the stdlib is rejected by `validateOneStructPerFile` ("found none"): the check counts
    structs only, so error-only fixture files cannot exist. Errors live beside a struct in the same file.
D5. T7 CONFIRMED (spec: "unverified"): `zap build process` of `bench/raise-latency` reports
    `zap_runtime.zig:10847:31: error: error union is discarded` for a spawn entry that raises, plus
    `function with non-void return type 'anyerror!u0' implicitly returns` in the caller.
D6. The base `run_error_matrix.sh` classifies a front-end compile failure of an expected-abort fixture as `EXPECTED-ABORT(ok)`;
    the same blindness applies to its `TYPEERR` bucket (any non-zero exit passes) and was NOT tightened (not in the brief).
D7. Spec C6 count: "9 sites" is 257 occurrences in 13 files (table above).
D8. `S-SEAL1c` base is a real red for the right reason: the user struct claiming the role compiles AND RUNS (exit 0, prints
    `SEAL_REPORTER_CLAIM_RAN`) because an unknown attribute is ignored.
D9. `root_match_error.zap` (S-OFF1 match_error, both gates) is GREEN at base: the match_error report and exit 1 already work, so
    the S-OFF1 match_error cells are guards.

## Evidence commands (all with `tmp/zr.sh`-style env: private HOME, `ZAP_ZIG_LIB_DIR=~/projects/zig/lib`)
- Build: the canonical `zig build -Doptimize=ReleaseSafe ... --prefix <wt>/tmp/lane-install install` (exit 0).
- Suites: `cd <tree> && ZAP_NO_MANIFEST_DAEMON=1 zap test -Doptimize=Debug [-Dmemory=Memory.Tracking -Druntime-concurrency=off]`
  with `<tree>` = copy of `src/` `lib/` `build.zap` + `test/{test_runner.zap, suite, fixture dir}` (no `ZAP_LIB_DIR`).
- Guard: `zig test tools/raise_transport_name_guard_test.zig` (fork zig) -> `0 passed; 1 failed`, 257 sites.
- Proof runner: `P0_01_SEED_COUNT=2 script_fixtures/run_process_raise_proof.sh -Doptimize=Debug`.
- Matrix: `script_fixtures/run_error_matrix.sh` (ARC at base; see above).

## Owed / next
- Re-run every cell after CD-16, item 1 and the CD-03 rescue-arm/literal fixes land; record real red texts. The suites' claimed
  reasons are from the spec and the V199 packet, not yet observed at runtime.
- Matrix cells omitted at base: Tracking manager sweep (identical compile failure), ReleaseSafe/ReleaseFast/ReleaseSmall,
  x86_64/wasm/windows, seeded multi-core sweep (64 seeds): all blocked by compilation.
- The bench base for CP7 must be RE-CAPTURED once the tip compiles raising programs (scenarios b..f are BLOCKED today); `run.sh`
  takes repeated `--variant label=zap` for the paired comparison.
- Z-CL7's protocol position is covered by `raise_protocol_dispatch_test` (effect log), not by a leak-balance cell: a Tracking
  leak cell needs concurrency off, and that suite uses the mailbox log (concurrency on).
- Landing these suites adds three more red suites to the full `zap test` corpus (already uncompilable at base through
  pub_error_test/tls_test/case_literal_raise_arms_test).
