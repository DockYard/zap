# Lane C handoff: CD-21 (optimize-mode propagation; `zap test` flags after the path)

Program: CD-21 (relates to P0-07). Lane: lane-c. Branch: `lane-c-cd21`.
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-ad798114053dc5498

Base: the harness created this worktree at `main` (5669fd28), 541 commits
behind the campaign branch. Before any work, the empty `lane-c-cd21` branch
was reset to the campaign tip `227476d0`
(security/remediation-wave-4-p0-07-pattern-identity), so the commits below
apply directly on the campaign branch.

## Verdict

CD-21 is a measurement artifact plus two real CLI defects that made it
possible.

- `-Doptimize` does reach code generation and is in every cache identity
  when it is parsed. The CD-21 Debug and "ReleaseSmall" artifacts were both
  Debug builds: the P0-07 critic harness put the flags after the suite path
  (`zap test test/x.zap -Doptimize=ReleaseSmall -Druntime-concurrency=off`,
  `.scratchpad/p0-07-closure-perf/capture.py` lines 97-106), and single-file
  `zap test` forwarded every post-path token to the test binary, whose Zest
  runner ignores unknown arguments. `-Druntime-concurrency=off` was dropped
  the same way, so those runs also had concurrency on.
- The 16-byte delta is the Mach-O stabs string table, not code: reproduced
  exactly with the pre-fix compiler (see "Reproduction").
- Second real defect (same family): any custom `-D<key>=<value>` stopped the
  shared `-D` parser and the manifest path then dropped every recognized
  override, so `zap build -Dfeature=on -Doptimize=ReleaseSmall` built Debug.

## Code path (how -Doptimize reaches the emitted program; line numbers at b07aa037)

1. CLI: `parseTargetArgs` (src/main.zig:15556) for `zap build`/`zap run <target>`/
   `zap test` and single-file `zap test` (via `parseSingleFileTestArgs`,
   src/main.zig:2031); `cmdRunScript` (src/main.zig:1438) for `zap run <file.zap>`.
   All use the one parser `parseBuildOverrides` (src/main.zig:1125) ->
   `BuildOverrides.optimize`.
2. `applyBuildOverrides` (src/main.zig:1303) -> `BuildConfig.optimize`.
3. Cache identity: script/single-file content key `computeScriptContentKey`
   (src/main.zig:9761) gets `.optimize` and `.frontend_policy_tag` (call sites
   src/main.zig:1675, 2165); manifest key `computeManifestCacheKeyHex`
   (src/main.zig:7889, `.optimize` at 7913); manifest invocation identity
   `computeManifestInvocationIdentity` (src/main.zig:4880) hashes the
   overrides. Existing unit tests already pin optimize in both keys
   ("Phase5 content key: every input flips the key",
   "computeBuildCacheKey includes frontend policy tag separately from optimize").
4. Codegen: `compileAndLink` (src/main.zig:8113) -> `optimizePolicyForBuildConfig`
   (src/main.zig:714) -> `zir_backend.compile(.optimize_mode)` (src/main.zig:8586/8613;
   daemon session 11082/11121) -> `zir_compilation_create_v4(.optimize_mode)`
   (src/zir_backend.zig:544/559), which sets Zig's `builtin.mode` for the user
   code and the injected runtime; `arithmeticOverflowTrapsForMode`
   (src/zir_backend.zig:859) sets the ZIR builder's checked-vs-wrapping policy.
5. Observable: `Kernel.integer_overflow_traps` (src/runtime.zig:20481) switches on
   `builtin.mode`: Debug/ReleaseSafe trap an i64 overflow with
   `** (arithmetic_error) integer overflow`; ReleaseFast/ReleaseSmall wrap.

## Emitted-code discriminators (not size)

- Behavioral: i64 max + 1 traps (Debug, ReleaseSafe) or prints
  `-9223372036854775808` (ReleaseFast, ReleaseSmall).
  `script_fixtures/run_optimize_propagation_acceptance.sh` asserts it for
  `zap run <script>`, single-file `zap test` (all four modes, flags before and
  after the path, beside a custom option) and a manifest `zap run <target>`.
- Symbols in real suite binaries: Zig runtime-safety panic instantiations
  `_debug.panicExtra*` and the overflow-trap `raise_with_kind`:
  tuple_test Debug 32 / 1, ReleaseSmall 0 / 0; struct_test Debug 32 / 1.

## What changed (commits on lane-c-cd21)

- 50df4725 test(cli): CD-21 red. Behavior-preserving extraction of the
  single-file test argument handling into `parseSingleFileTestArgs` (pure,
  returns a diagnostic union); 4 red unit tests; probe fixtures
  (script_fixtures/optimize_mode_probe_test.zap,
  script_fixtures/optimize_probe_project/) and the harness.
- a4e84a22 fix(cli): single-file `zap test` parses the whole command line with
  `parseTargetArgs`: flags/options on either side of the test path, only
  tokens after `--` reach the test binary, a stray token after the path is the
  "unexpected argument" error. `zap run <script.zap>` keeps its documented
  verbatim forwarding. Usage text documents single-file test mode. Adds the
  two reds for the custom-option defect.
- b07aa037 fix(cli): `parseBuildOverrides` classifies instead of stopping:
  `.ok` / `.with_custom_options` (overrides + first custom token) / `.err`
  (first malformed recognized flag). Manifest/test paths keep the overrides
  beside custom options; script mode rejects custom options with the same
  unknown-key diagnostic as before. `isRecognizedBuildFlagError` deleted.
  Behavior change: a malformed recognized flag (e.g. `-Ddebug-info=bogus`,
  `-Druntime-concurrency=maybe`) is now fatal on the manifest path too; it
  used to be silently ignored there (and it discarded every other override).

## Red / green evidence

Builds: zap installed to tmp/lane-install with the lane build command;
pre-fix compiler kept as tmp/zap-baseline (built from 227476d0 plus the
behavior-preserving extraction). Suites/harness run with
`HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib`.

Unit (`~/projects/zig/zig-out/bin/zig build test -Dtest-filter=<f> -Doptimize=ReleaseSafe ...lane flags...`):
- RED at 50df4725, filter `parseSingleFileTestArgs`: main step 262 pass,
  3 skip, 4 fail (269); the 4 are the new parseSingleFileTestArgs cells
  ("expected test/x.zap, found null", "expected .release_safe, found null",
  "accepted a manifest-only option: --watch").
- RED at a4e84a22 (filter `parse`): main 265 pass, 3 skip, 3 fail (271): the
  custom-option reds (parseTargetArgs "a custom -D build option never
  discards the recognized build flags": expected .release_small, found null;
  parseBuildOverrides "a malformed recognized flag is reported even after a
  custom option") and the single-file "-D build flags after the test path"
  cell, which carries a custom -Dgreeting option.
- GREEN at b07aa037 (filter `parse`): main 269 pass, 3 skip, 0 fail (272).
- Every run also shows one unrelated pre-existing failure:
  tools/ledger_commit_set_gate_test.zig "the ACTIVE commit set is anchored to
  the BRANCH TIP" (P0-07-CS-68 leaves 4c688c0 unnamed) — the campaign
  ledger's state, not this lane.

End to end (`ZAP=<zap> script_fixtures/run_optimize_propagation_acceptance.sh`, final harness revision):
- pre-fix compiler (tmp/zap-baseline): 9 PASS, 5 FAIL. Failing cells:
  "ReleaseSmall after the path wraps" (trapped: Debug compiled),
  "ReleaseSmall beside a custom -D option wraps" (trapped),
  "Zest receives --timeout after --" (trapped), "stray --timeout is rejected,
  not forwarded" (forwarded and ran), "ReleaseSmall manifest build beside a
  custom -D option wraps" (trapped). Passing on both compilers: zap run
  Debug/ReleaseSmall, flags-before-path single-file test in all four modes,
  manifest ReleaseSmall/Debug, script-mode custom-option rejection.
- fixed compiler (b07aa037): 14 PASS, 0 FAIL ("optimize-propagation acceptance: PASS").
- `ZAP=<fixed zap> script_fixtures/run_script_mode_acceptance.sh`: 3/3 PASS.

Correct measurement, flags BEFORE the path, fixed compiler, concurrency off
(`zap test -Doptimize=<mode> -Druntime-concurrency=off test/<suite>.zap`):

| suite | Debug | ReleaseSmall |
|---|---|---|
| tuple_test | 23/0, 2,210,680 B, panicExtra 32 | 23/0, 343,432 B, panicExtra 0 |
| pattern_matching_test | (not rerun) | 145/0, 441,400 B |
| union_test | (not rerun) | 34/0, 366,344 B |
| struct_test | 53/0, 2,488,808 B, panicExtra 32 | COMPILE FAILURE (see defects) |

## Reproduction of the 16-byte delta (pre-fix compiler, CD-21's exact shape)

`zap test test/struct_test.zap -Doptimize=<mode> -Druntime-concurrency=off`
(flags after the path, no ZAP_ZIG_LIB_DIR) with
HOME=/private/tmp/cd21-lane-c/home-main (Debug) and
HOME=/private/tmp/cd21-lane-c/home-rs-current_struct ("ReleaseSmall"):
both 53 tests / 0 failures; artifacts 7,595,048 vs 7,595,064 bytes (+16).
`otool -l` differs only in LC_SYMTAB strsize 470,075 vs 470,088 (+13 =
len("home-rs-current_struct") - len("home-main")), __LINKEDIT filesize +16
(alignment), LC_UUID and the code-signature offset. `nm -a` shows the HOME
path in one N_SO stab (`<HOME>/.cache/zap/embedded-zig-lib-v1/...`). CD-21's
HOMEs were home-main vs home-rs-current_binary / home-rs-current_pattern
(+13 / +14 chars), both padding to 16. (binary_pattern_test.zap, CD-21's
suite, does not compile at 227476d0 — see defects — so struct_test, also a
CD-21 RSMALL suite, was used.) Artifacts deleted after measurement.

## New defects found (not fixed; outside this lane)

1. RELEASE-ONLY ARC ICE, previously hidden by CD-21: `zap test
   -Doptimize=ReleaseSmall test/struct_test.zap` (also ReleaseSafe,
   ReleaseFast; concurrency on or off) fails with
   `arc_verifier: function 'StructTest__classify__1' violates ARC invariant V1:
   borrowed local must not be released within its borrow scope (local %0,
   instruction .release)` -> `error[Z9102] ... IrFailed`. Debug passes 53/0.
   Reproduced with the pre-fix compiler with flags before the path, so it is
   pre-existing. Source: test/struct_test.zap:478-484 (`classify(nil)` /
   `classify(_n :: LinkedNode)` optional dispatch, test "indirect-storage
   field passes through optional dispatch"). The P0-07 RSMALL-01 "struct_test
   ReleaseSmall green" result was a Debug build. Spine area (ARC/IR).
2. test/binary_pattern_test.zap does not compile at 227476d0 in Debug:
   "cannot perform arithmetic on `u8` and `i64`" at 616:61 and
   "this function returns the wrong type" at 653 (`need_three`).
3. Manifest daemon race (concurrency/data integrity, pre-existing): after
   every manifest build `warmManifestDaemon` (src/main.zig:14832, called at
   7643 and 7781) spawns a daemon and sends a warm request even when
   `ZAP_NO_MANIFEST_DAEMON` is set (the escape hatch only gates
   `tryManifestDaemonBuild`). The daemon session installs to the same
   `zap-out/bin/<name>` (src/main.zig:11011-11020) as the foreground build, so
   `zap run t -Doptimize=ReleaseSmall` followed by `zap run t -Doptimize=Debug`
   in one project can execute the ReleaseSmall binary for the Debug request.
   Observed once in this lane's harness (Debug cell printed the wrapped value,
   exit 0); the harness now gives every manifest cell its own project copy
   and stops the daemons. Any alternate-optimization manifest evidence taken
   in one project directory is suspect until this is fixed.
4. Existing zir-tests "CLI manifest: -Doptimize=Debug overrides manifest
   optimize: :release_fast (zap build)" and "... for zap run <target>"
   (src/zir_integration_tests.zig ~4790) only check build success; they cannot
   detect a dropped optimize mode. Not changed (zir-test not run here).
5. Possible (unverified): the single-file test/script content key does not
   include `build_opts`, which feed the memory-adapter CTFE
   (src/main.zig compileAndLink `evaluateMemoryManagerAdapterFromSources`).

## zir-test

No zir-test case was needed: every check runs in the unit filter or the
script_fixtures harness. None was run.

## Next step

- Orchestrator: land 50df4725, a4e84a22, b07aa037; re-measure the P0-07
  alternate-optimization cells with flags before the path (the RSMALL-01
  numbers are Debug evidence); route defect 1 (release-only ARC V1 in
  struct_test) as a spine item and defect 3 (daemon warm race and incomplete
  ZAP_NO_MANIFEST_DAEMON) as its own program.
