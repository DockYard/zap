# Lane C handoff: daemon-race

Covers the manifest daemon opt-out and build-identity crossing, single-file
custom `-D` options, and the CD-21 zir-tests.

Program: daemon-race (CD-21 handoff "New defects" 3, 4, 5) plus the
coordinator's scope addition from critic-sweep-cd21 Item 2 (non-blocking 1
and 2). Lane: lane-c. Branch: `lane-c-daemon-race`, based on `lane-c-cd21`
tip b07aa037, which sits on the campaign branch.
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-af969fc59f0c4fb56

## Commits on lane-c-daemon-race (oldest first)

| SHA | What |
|---|---|
| 0c16291c | test(daemon): red harness `script_fixtures/run_manifest_daemon_identity_acceptance.sh` |
| bb62758f | fix(daemon): the opt-out is honored on every path, and each daemon links into an identity-private directory. Adds a unit test and updates a CD-21 harness comment. |
| 4fc70810 | test(zir): the two manifest `-Doptimize` zir-tests now assert the compiled mode. Not run. |
| b794035a | test(cli): red. Single-file `zap test` accepts custom `-D` options (unit cell plus harness cell 3). |
| 95f52ccf | fix(cli): single-file `zap test` rejects custom `-D` options like script mode, and passes `.build_opts = .empty`. |
| df360200 | refactor(cli): `BuildFlagKey` enum with an exhaustive switch |

## Brief item 1: the daemon

### Root cause 1a: `ZAP_NO_MANIFEST_DAEMON` was not honored on every path

The opt-out was read only inside `tryManifestDaemonBuild`, the entry point
that queries a daemon for the current build. `buildTarget` also calls
`warmManifestDaemon`, after a snapshot hit and after every foreground compile.
`warmManifestDaemon` -> `startManifestDaemon` -> `spawnManifestDaemon`
spawned a daemon and sent it a warm request regardless of the variable.

These are the only spawn paths. `startManifestDaemon` has exactly two
callers, and `buildTarget` is the only caller of both.

### Root cause 1b: a foreground build could execute another identity's binary

Each daemon is keyed by its invocation identity, which includes the optimize
mode and every other override. However, the daemon's persistent Zig context
linked in place at the shared installed path `zap-out/<kind>/<name>`
(`IncrementalWatchState.init` -> `createContext(.output_path)`). After each
request, the daemon also published that path into the artifact cache under
its own key (`publishManifestArtifactToCache(self.output_path, ...)`).

A daemon with nothing to relink therefore published whatever binary was at
`zap-out/bin/<name>`. That binary could have been linked by another
identity's daemon, or installed by another identity's foreground build.

The "observed once" warm race is one timing of this defect. The harness
reproduces a deterministic sequence:

1. `zap run t -Doptimize=Debug`: the Debug daemon links `zap-out/bin/t`.
2. `zap run t -Doptimize=ReleaseSmall`: the ReleaseSmall daemon relinks `zap-out/bin/t`.
3. `zap run t -Doptimize=Debug`: the snapshot misses. The Debug daemon's
   rebuild has no changes, so it skips the backend update and publishes
   `zap-out/bin/t` (the ReleaseSmall binary) as `.zap-cache/o/<debug key>/t`.
   The foreground then validates the Debug snapshot and installs and runs
   that file. Output: `[cached] zap-out/bin/t`, then
   `-9223372036854775808` (the wrapped value).

After this, the Debug cache entry stays poisoned: `zap build` followed by
running the installed binary also wraps.

### Fix (bb62758f)

- **One opt-out check.** `buildTarget` reads `ZAP_NO_MANIFEST_DAEMON` once
  (`manifest_daemon_enabled`). That flag gates all three daemon interactions:
  the warm after a snapshot hit, the daemon build query, and the warm after a
  compile. `tryManifestDaemonBuild` no longer reads the environment.
- **Separate link and install paths.** The new `IncrementalLinkLocation`
  (`installed_output` | `private_directory`) chooses where a session's Zig
  context links. `IncrementalWatchState` keeps `output_path`, the installed
  path, which is still what the snapshot and the daemon response name. It
  gains `link_output_path`, where the context links. Debug-symbol generation
  and the cache publish now read `link_output_path`.
- **Daemons never write `zap-out/`.** The manifest daemon links into
  `.zap-cache/daemon/<identity-hex>.link/` (`manifestDaemonLinkDirectoryPath`).
  Only a foreground build installs into `zap-out/`, copying from the
  identity-keyed cache (`tryManifestSnapshotHit` ->
  `installCachedManifestArtifact`, unchanged).
- **Watch mode is unchanged.** The interactive watch session still links in
  place (`installed_output`). It is a foreground process and runs what it
  links.
- **Lifecycle of the new directory.** On exit, a daemon tears its session
  down and deletes its link directory before it removes its endpoint and pid
  file, so no successor daemon for the same identity can be linking there
  yet. `cleanupManifestDaemonEndpointFiles`, the cleanup that runs once a
  daemon is gone, deletes the directory too.
- **No protocol change.** Daemons from an older compiler are never contacted,
  because the compiler identity is part of the invocation identity.
- **Tests.** New unit test "manifest daemon links into an identity-keyed
  private directory, never the installed output". The comment in section 6
  of `run_optimize_propagation_acceptance.sh` is updated to match.

## Brief item 2: custom -D and the single-file/script cache key

**Verdict:** the cache-key defect is not real. The scope addition now closes
the question structurally.

Code reading at b07aa037 shows that, in single-file `zap test` and
`zap run <script>`:

- `build_opts` reach exactly two consumers, both inside `compileAndLink`:
  - `zap.builder.evaluateMemoryManagerAdapterFromSources`
  - `SpawnManagerAccumulator`, which calls the same function
- That function discards them (`_ = build_opts;` at src/builder.zig:1813).
  The redesigned resolver works from the parsed source graph and no longer
  runs CTFE.
- The frontend CTFE interpreter never receives build options.
  `interp.build_opts` is set only for build.zap manifest CTFE
  (src/builder.zig:392).
- Script mode already passed `.empty`.

So no custom option could change the emitted program or its manager. The
manager comes from the recognized `-Dmemory=`, which is in the content key
(`memory_manager_name`).

Since 95f52ccf, single-file `zap test` passes `.build_opts = .empty`, like
script mode, and rejects custom options. Nothing else feeds custom options
into either path.

## Brief item 3: zir-tests (4fc70810, NOT RUN)

In src/zir_integration_tests.zig:

- `runManifestProject` delegates to the new `runManifestProjectWithProgram`,
  which takes an explicit `lib/cli.zap`. The default program is the
  unchanged marker program.
- The two tests below build the overflow probe
  `manifest_optimize_probe_program_source`. Its manifest declares
  `optimize: :release_fast`, and the tests pass `-Doptimize=Debug`.
- `expectManifestOptimizeProbeTrapped` asserts three things: a non-zero exit,
  stderr containing `(arithmetic_error) integer overflow`, and no wrapped
  value on stdout.
- A dropped override (a release_fast build) wraps and exits 0, so it now
  fails. A build failure fails the stderr check.

zir-tests for the user to run:

- `CLI manifest: -Doptimize=Debug overrides manifest optimize: :release_fast (zap build)`
- `CLI manifest: -Doptimize overrides manifest for zap run <target>`

Only `zig ast-check` and `zig fmt --check` were run on the file. Both pass.

## Scope addition

### Item 2.1: single-file `zap test` rejects custom -D options (b794035a red, 95f52ccf green)

- `ParsedArgs.first_custom_build_flag` is set by `parseTargetArgs` from the
  shared parser's `.with_custom_options` result.
- `parseSingleFileTestArgs` returns the new `.custom_build_option` result.
- `cmdTestScript` reports it through `unknownBuildFlagKeyDiagnostic`, with
  the same text as script mode:
  `unknown build flag key '<key>' in '<flag>' (supported keys: ...)`.
- Manifest commands still accept custom options; harness cell 6 keeps
  `-Dfeature=on`.
- The usage text and the docs of the parser, the diagnostic and
  `SingleFileTestArgs` state the new rule.

### Item 2.2: `BuildFlagKey` enum (df360200)

- `BUILD_FLAG_KEYS` and `isBuildFlagKey` are removed.
- `parseBuildOverrides` classifies each key with
  `std.meta.stringToEnum(BuildFlagKey, key)`, where null means a custom
  option, then dispatches with an exhaustive `switch`. The former
  `unreachable` is now a compile-time guarantee.
- `supportedBuildKeysList` iterates `std.enums.values(BuildFlagKey)`, giving
  the same order and the same text.
- The src/build_cache.zig doc reference is updated.
- The change is behavior-preserving.

## Evidence

**Environment for every zap run:**
`HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib`

**Binaries:**

- Pre-fix compiler: b07aa037.
- Daemon-fix compiler: bb62758f.
- Final compiler: built from the df360200 tree.

All three were built with the lane build command from lane-common.md. Unit
runs used `zig build test -Dtest-filter=<f>` with the same flags and caches.

### Daemon harness: `script_fixtures/run_manifest_daemon_identity_acceptance.sh`

**RED (pre-fix compiler): 6 PASS, 4 FAIL.** The failing cells:

| Cell | What happened |
|---|---|
| "no daemon after an opted-out fresh build" | A live daemon pid, plus `.fifo` and `.pid` files |
| "no daemon after an opted-out cached build" | The same daemon |
| "Debug run after a ReleaseSmall run traps" | Printed `[cached] zap-out/bin/optimize_probe`, then the wrapped value; exit 0 |
| "installed binary of a Debug build traps" | Printed the wrapped value; exit 0 |

**GREEN:** 10 PASS, 0 FAIL with the daemon-fix compiler, and 10 PASS, 0 FAIL
with the final compiler.

### Unit tests

| Run | Filter | Result |
|---|---|---|
| bb62758f | `daemon` | 55/58 steps; 405/413 tests passed (6 skipped, 2 failed). Main step: 269 pass, 3 skip, 1 fail (273). The main step includes the new link-location test and every "P4J2: manifest daemon ..." cell. |
| RED b794035a | `parseSingleFileTestArgs` | 55/58 steps; 406/414 passed (2 failed). Main step: 270 pass, 3 skip, 1 fail (274). The new cell failed with "single-file test accepted the custom build option -Dgreeting=hello". |
| GREEN 95f52ccf | `parse` | 56/58 steps; 645/652 passed (6 skipped, 1 failed) |
| GREEN df360200 | `parse` | 56/58 steps; 645/652 passed (6 skipped, 1 failed), identical to the previous run |

Failures that are not this lane's:

- **In every run:** tools/ledger_commit_set_gate_test.zig, "the ACTIVE commit
  set is anchored to the BRANCH TIP". P0-07-CS-68 leaves commits unnamed;
  CD-21 saw the same failure.
- **Once, in the bb62758f run only:** "CD-07: concurrent zap processes on one
  fresh cache home publish one generation from one extraction". All 4 child
  processes timed out, with 3 of 4 reaching `ready`, while other lanes were
  saturating the machine. It passed in all three later runs, and the
  extraction code is untouched here.

### CD-21 harness: `script_fixtures/run_optimize_propagation_acceptance.sh`

| Compiler | Result |
|---|---|
| Daemon-fix (red for cell 3) | 13 PASS, 2 FAIL. Both failures are the new cell-3 checks: `-Dfeature=on` built and ran (exit 0), and `-Doptimise=ReleaseSmall` built Debug and ran (exit 1). |
| Final | 15 PASS, 0 FAIL ("optimize-propagation acceptance: PASS") |

### Script-mode harness: `script_fixtures/run_script_mode_acceptance.sh`

3/3 PASS with the daemon-fix compiler, and 3/3 PASS with the final compiler.

### One manifest-mode suite run (final compiler, daemon on)

**Setup.** The tree is `tmp/suite-tree`, holding copies of src/, lib/ and
build.zap, plus test/ containing only test_runner.zap and tuple_test.zap.
Command, with `ZAP_LIB_DIR=<tree>/lib`:
`zap test -Doptimize=Debug -Druntime-concurrency=on`

**Result.** 23 tests, 0 failures; 39 assertions, 0 failures. The build went
through the daemon, then the foreground install (`[cached] zap-out/bin/zap_test`).

**After shutdown.** Only the daemon `.log` remains in `.zap-cache/daemon/`.
The link directory, endpoint and pid file are gone.

## SPINE REQUEST

None. All changes are in:

- src/main.zig (CLI, manifest and daemon code)
- src/build_cache.zig (one doc reference)
- src/zir_integration_tests.zig
- script_fixtures/

## New findings (not fixed; outside this item)

1. **Concurrent foreground builds can still collide.** Foreground builds of
   different identities that run at the same moment in one project directory
   still share the installed `zap-out/<kind>/<name>`. Example: two terminals
   running `zap run t -Doptimize=Debug` and `zap run t -Doptimize=ReleaseSmall`
   together. One process can install between the other's install and exec.
   Serial use is now safe, because nothing writes `zap-out/` in the
   background any more. A complete fix would execute the identity-keyed
   cached artifact instead of the shared install path.
2. **Watch sessions still link in place.** The interactive watch session
   links at `zap-out/` by design. A separate foreground build of another
   identity, in the same directory during a watch session, can still replace
   that file under it.
3. **A test orphans daemons.** `tools/cache_correctness_test.zig` deletes
   `.zap-cache` while a daemon is alive. That orphans the daemon (its pid and
   FIFO files are gone) until its 5-minute idle timeout, and the next run
   spawns a second daemon. This is pre-existing test hygiene; I killed the
   orphans by hand.
4. **Unused parameters.** `evaluateMemoryManagerAdapterFromSources` still
   takes `target_name` and `build_opts`, which it discards; its body
   documents this. Harmless.

## Next step

- **Orchestrator:** land the six commits above, after the CD-21 commits.
- **User:** run the two zir-tests listed above.
- **Re-measure:** any alternate-optimization manifest evidence taken in one
  project directory before bb62758f was exposed to defect 1b.
