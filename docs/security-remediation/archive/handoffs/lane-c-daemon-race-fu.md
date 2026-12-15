# Lane C handoff: daemon-race-fu

Follow-up to `lane-c-daemon-race` for critic-daemon-race B1 (blocking), N4
and N1. N2 is a SPINE REQUEST and N3 is a separate CD item (both below).

Program: daemon-race follow-up (critic `tmp/scratch/tv/critic-daemon-race.txt`).
Lane: lane-c. Branch: `lane-c-daemon-race-fu`, based on `lane-c-daemon-race`
tip df360200.
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a3324b987f9c70fd0

## Commits on lane-c-daemon-race-fu (oldest first)

| SHA | What |
|---|---|
| 18a7161d | test(daemon): red. Watch cell (section 4) in `script_fixtures/run_manifest_daemon_identity_acceptance.sh` |
| 338c39a3 | fix(watch): B1. Private per-session link directory, install from the identity-keyed cache entry, signal-driven stop that removes the directory |
| 54fc036f | refactor(cli): N4. `exitRejectingCustomBuildOption` shared by `cmdRunScript` and `cmdTestScript` |
| 85a77a22 | test(daemon): red. N1 unit test; exit cleanup moved unchanged into `deleteStoppingManifestDaemonFiles` |
| eac55591 | fix(daemon): N1. A stopping daemon deletes its endpoint, pid file and link directory only while its FIFO still holds the endpoint name |

## B1: the watch session poisoned its identity's cache entry

### Root cause (confirmed)

`watchAndRebuild` passed `.installed_output`, so the watch session's Zig
context linked in place at `zap-out/bin/<name>`. `IncrementalWatchState.rebuild`
then published `link_output_path` (that same shared path) into the cache
entry keyed by the watch identity on every successful rebuild, including
one with nothing to relink (`needs_backend_update == false`).

**Correction to the critic's trigger.** A comment-only edit does NOT reach
the no-relink path: the frontend invalidates the edited struct's surface,
so the backend relinks (trace: `affected_functions=2 selected_modules=1
backend_update=true`), and the relink overwrote the foreign binary with a
Debug one. The first red run with a comment edit therefore passed. The
no-relink path is reached by a save that changes no content (`touch`): the
`.zap` file's mtime/ctime change the watched directory's listing hash, so
the session rebuilds with `changed_paths=1 frontend_changed_structs=0
affected_functions=0 backend_update=false` and publishes the foreign
binary. Trace of the pre-fix reproduction (tmp/zap-base = df360200):

```
[cached] zap-out/bin/optimize_probe        <- foreground ReleaseSmall build installs
-9223372036854775808                       <- zap-out holds the ReleaseSmall binary
--- rebuild done (touch)
-9223372036854775808                       <- the watch rebuild ran the ReleaseSmall binary
[cached] zap-out/bin/optimize_probe        <- later `zap run -Doptimize=Debug`: snapshot hit
-9223372036854775808                       <- poisoned Debug cache entry
rebuild-summary changed_paths=1 frontend_changed_structs=0 ... backend_update=false
```

### Fix (338c39a3)

- **Every incremental session links into a directory private to it.**
  `IncrementalLinkLocation` and `incrementalLinkOutputPath` are removed.
  `IncrementalWatchState.init` and `establishIncrementalWatchState` take a
  plain `link_directory`; `link_output_path` is `<link_directory>/<file>`.
  - Daemons: `.zap-cache/daemon/<identity>.link` (unchanged).
  - Watch session: `.zap-cache/watch/<pid>.link` (`watchSessionLinkDirectoryPath`).
    Per process, so it never shares a directory with another watch session
    or with a daemon of the same identity (they can coexist).
  - Why `<pid>` and not `<identity>-<pid>`: a session can rebuild its
    context with a new identity mid-session (a `build.zap` edit tears the
    state down and re-establishes it), and the directory's contents are
    never trusted by name: each rebuild publishes under the identity it
    computed from the context that just linked there. The pid alone gives
    per-session uniqueness and makes stale directories attributable.
- **Install from the identity-keyed cache entry, then run that.** `rebuild`
  records `published_artifact_path` (the cache path it published). The
  watch loop calls `installAndRunWatchArtifact`, which calls
  `IncrementalWatchState.installPublishedArtifact` →
  `installCachedManifestArtifact` (the foreground cache-hit install) and
  then runs `zap-out/<kind>/<file>`. This happens for every run mode,
  including `zap build --watch`.
- `installCachedManifestArtifact` now takes `(cached_artifact_path,
  output_path, debug_symbols_required)`, the three values it ever read,
  instead of a whole `build_cache.Snapshot`. Its two existing callers
  (`tryManifestSnapshotHit`, the `compileAndLink` cache hit) pass those
  fields; the compile path no longer builds a partial Snapshot (with an
  allocated pipeline) just to call it.
- **Session exit deletes its directory.** The watch session had no exit
  path at all (Ctrl+C killed it outright), so "delete on exit" needed one:
  - `WatchSessionStopSignalHandlers.install` routes INT, TERM and HUP to
    `handleWatchSessionStopSignal`, except a signal inherited as ignored
    (INT in a shell background job, HUP under nohup), which stays ignored.
    `SA_RESTART` keeps interrupted syscalls from failing.
  - The first signal sets an atomic flag (and writes a one-line notice to
    stderr). The loop checks it after each 500 ms poll and before running
    the program, returns, destroys the Zig context, deletes the link
    directory, restores the previous dispositions and re-raises the signal,
    so the parent sees the conventional status (harness: 143 for TERM).
  - A repeat signal while the session is still finishing a build or a
    program run restores the default action and re-raises at once.
  - A directory left by a session that never cleaned up (SIGKILL, or a
    forced second signal mid-build) is removed by the next watch session in
    that project: `deleteAbandonedWatchSessionLinkDirectoriesIn` deletes
    each `<pid>.link` directory (canonical decimal pid, directories only)
    whose owner `processIsAlive` reports gone.
- `manifestDaemonProcessIsAlive` is renamed `processIsAlive` (a plain pid
  probe now shared by the daemon and the sweep).

### Behavior changes to note

- Ctrl+C on an idle watch session now exits within one poll (≤ 500 ms)
  after cleanup instead of instantly. During a build it waits for the build
  to finish; a second Ctrl+C stops it at once (and leaves the directory for
  the next session's sweep).
- SIGTERM sent only to the zap process (not its process group) while the
  watched program is running now waits for that program to exit. Before,
  zap died at once and orphaned the program.

## N4 (54fc036f)

`exitRejectingCustomBuildOption(alloc, custom_flag) noreturn` holds the
out-of-memory handling, print and exit; `cmdRunScript`'s
`.with_custom_options` arm and `cmdTestScript`'s `.custom_build_option`
arm call it. The diagnostic text (`unknownBuildFlagKeyDiagnostic`) is
unchanged. Pure refactor; covered by the existing CD-21 harness cell 3 and
the `parse` unit cells.

## N1 (85a77a22 red, eac55591 green)

- **Fix.** `runManifestIncrementalDaemon`'s exit cleanup is
  `deleteStoppingManifestDaemonFiles(endpoint, endpoint_path, pid_path,
  link_directory)`. It returns without deleting anything unless
  `ManifestDaemonEndpoint.isNamedBy(endpoint_path)`: the path is a FIFO
  whose inode equals the inode of the daemon's own open read fd. The FIFO
  stays open for the daemon's lifetime, so its inode cannot be reused while
  compared. This covers both successor routes the critic named (the
  lock-steal respawn deletes the endpoint first; a `.zap-cache` removal
  removes it).
- **Residual window (documented in the function doc).** The check and the
  deletions are separate syscalls; a successor would have to be spawned in
  that instant, which needs this still-running daemon to look dead or
  unresponsive to a client. Closing it fully needs the deletion to run
  under the same start lock the spawner holds (`.start-lock`), together
  with removing the lock-steal path, which is a larger change.
- **Not changed: client-side `cleanupManifestDaemonEndpointFiles`.** It
  runs after `manifestDaemonEndpointIsLive` says the daemon is gone, but
  it is not serialized with a concurrent spawner: client C1 holds the start
  lock and is between `spawnManifestDaemon`'s endpoint creation and its
  pid-file write, while client C2 reads the OLD (dead) pid, judges the
  endpoint dead, and deletes the new daemon's FIFO, pid file and link
  directory. Fix shape: perform the dead-daemon cleanup only while holding
  the identity's start lock (move it inside the lock in
  `startManifestDaemon`, re-check liveness there), and drop or bound the
  lock-steal path. Recorded for the ledger; not in this item's scope.
- Test: `a stopping manifest daemon removes its endpoint, pid file and link
  directory only while its FIFO holds the endpoint name` (replaces the
  endpoint with a successor's FIFO, pid file and link directory; the
  stopping daemon must leave all three, and the successor then removes
  them). `openManifestDaemonEndpointFifoForRead` is split out of
  `openManifestDaemonEndpointForRead` so the test needs no `.zap-cache` in
  the working directory.

## Evidence

**Environment for every zap run:**
`HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib TMPDIR=<wt>/tmp/harness-tmp ZAP=<binary>`

**Binaries** (all built with the lane build command from lane-common.md):

- Pre-fix: df360200 (`tmp/zap-base`).
- B1: the 338c39a3 + 54fc036f tree (`tmp/zap-b1`).
- Final: the eac55591 tree (`tmp/zap-final`).

### Daemon harness: `script_fixtures/run_manifest_daemon_identity_acceptance.sh`

| Compiler | Result |
|---|---|
| Pre-fix, harness at 18a7161d | **RED: 13 PASS, 3 FAIL** |
| B1 | GREEN: 16 PASS, 0 FAIL |
| Final | GREEN: 16 PASS, 0 FAIL ("manifest-daemon identity acceptance: PASS") |

The three red cells (all in section 4):

| Cell | What happened pre-fix |
|---|---|
| watch rebuild runs a Debug binary | "the rebuild ran a wrapping binary": `-9223372036854775808` |
| installed binary after the watch rebuild traps | `-9223372036854775808`, exit 0 |
| Debug run after the watch session traps | `[cached] zap-out/bin/optimize_probe`, then `-9223372036854775808`, exit 0 (the poisoned Debug entry outlives the session) |

The two section-4 lifecycle cells ("SIGTERM ends the watch session with the
signal's status" = 143, "stopping the watch session removes its link
directory") pass on both compilers: pre-fix there is no link directory and
the default action gives 143. They lock the new behavior in.

An earlier version of the cell used a comment-only edit; it passed on the
pre-fix compiler (16/0), which is how the comment-edit trigger was ruled
out (see B1 root cause).

### Other harnesses (final compiler)

| Harness | Result |
|---|---|
| `run_optimize_propagation_acceptance.sh` | 15 PASS, 0 FAIL ("optimize-propagation acceptance: PASS") |
| `run_script_mode_acceptance.sh` | 3/3 PASS |

### Manual signal and sweep check (final compiler, not committed)

A job-control (`set -m`) script ran `zap build optimize_probe -Doptimize=Debug --watch`
three times in one fresh probe project:

1. SIGINT after the first build: status 130, the notice
   `[stopping the watch session; repeat the signal to stop at once]`
   printed, and `.zap-cache/watch/` empty afterwards.
2. SIGKILL after the first build: `39810.link` left behind.
3. Next session: on startup `.zap-cache/watch/` held only its own
   `43171.link` (the abandoned `39810.link` was swept). SIGTERM: status
   143, directory empty afterwards.

### Unit tests (`zig build test -Dtest-filter=<f>`, lane flags and caches)

| Tree | Filter | Result |
|---|---|---|
| B1 + N4 | `watch session` | 56/58 steps; 409/416 passed (6 skipped, 1 failed) |
| RED 85a77a22 | `a stopping manifest daemon` | 55/58 steps; 409/417 passed (6 skipped, **2 failed**): the new N1 cell failed (the stopping daemon deleted the successor's files) |
| Final eac55591 | `daemon` | 56/58 steps; 410/417 passed (6 skipped, 1 failed) |
| Final eac55591 | `parse` | 56/58 steps; 648/655 passed (6 skipped, 1 failed) |
| Final eac55591 | `watch session` | 56/58 steps; 410/417 passed (6 skipped, 1 failed) |

The one failure in every run is not this lane's:
tools/ledger_commit_set_gate_test.zig, "the ACTIVE commit set is anchored
to the BRANCH TIP, not to its own last SHA" (same as lane-c-daemon-race
and CD-21).

New unit cells: "watch session links into a directory private to its
process, apart from the daemons", "an abandoned watch session link
directory is deleted; a live session's is kept", "a stopping manifest
daemon removes its endpoint, pid file and link directory only while its
FIFO holds the endpoint name". Updated: "manifest daemon links into an
identity-keyed private directory" (its `incrementalLinkOutputPath` half
is gone with the helper) and "incremental watch init propagates allocator
OOM" (passes a link directory).

`zig ast-check` and `zig fmt --check` pass on src/main.zig. No zir-test
was run.

TDD note: B1's red is the harness cell (18a7161d, shown failing above).
The two watch-session helper unit cells were written with the B1
implementation, so they have no separate red run. N1's unit cell was
committed and shown red before the fix.

## SPINE REQUEST (N2)

Wire both manual harnesses into `build.zig`, next to `custom-manager-proof`
(build.zig:1053-1056), so they are not manual-only evidence:

```zig
const manifest_daemon_identity_step = b.step("manifest-daemon-identity-acceptance", "Daemon opt-out, per-identity daemon and watch link isolation (run_manifest_daemon_identity_acceptance.sh)");
const manifest_daemon_identity_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_manifest_daemon_identity_acceptance.sh" });
manifest_daemon_identity_cmd.step.dependOn(b.getInstallStep());
manifest_daemon_identity_step.dependOn(&manifest_daemon_identity_cmd.step);

const optimize_propagation_step = b.step("optimize-propagation-acceptance", "-D build flags reach the emitted program in every entry point (run_optimize_propagation_acceptance.sh)");
const optimize_propagation_cmd = b.addSystemCommand(&.{ "bash", "script_fixtures/run_optimize_propagation_acceptance.sh" });
optimize_propagation_cmd.step.dependOn(b.getInstallStep());
optimize_propagation_step.dependOn(&optimize_propagation_cmd.step);
```

Both scripts default `ZAP` to `zig-out/bin/zap` and need `lsof` and `pgrep`
(the daemon harness). Otherwise record them in the ledger as manual
evidence.

## N3 for the ledger (separate CD item, not fixed)

Concurrent foreground builds of different identities in one project still
install into and then exec the shared `zap-out/<kind>/<file>`:
`tryManifestSnapshotHit` installs from the validated identity-keyed cache
entry and returns `snapshot.output_path` (main.zig, end of
`tryManifestSnapshotHit`), and that installed path is what `zap run`
executes. Another process can install a different identity's binary in
between. The watch session now has the same install-then-exec shape
(`installAndRunWatchArtifact`), by the brief's design. This is the Wave 2
exit-gate property ("the object validated is the object compiled and
published"), not P1-02-E (both writers hold the same legitimate capability
inside `zap-out`). Fix shape: execute the identity-keyed cached artifact
itself, or install and exec through a held file descriptor. Effect: a
one-off wrong-mode run under concurrent use; no lasting cache damage. When
P1-02-E is written up it should list both new emission roots,
`.zap-cache/daemon/<id>.link/` and `.zap-cache/watch/<pid>.link/`.

## New defects found (not fixed)

1. **Editing an unused struct crashes the watch session.** A project struct
   that nothing reaches (`lib/optimize_probe/note.zap`, `OptimizeProbe.Note`
   with one `pub fn`) is in the IR (`total_functions` 1432 → 1433), but
   editing its doc string makes the rebuild select backend module
   `OptimizeProbe_Note`, which the persistent Zig context never created:
   `zir_api: prepare_update selected unknown module 'OptimizeProbe_Note'`
   → `Incremental build failed (BackendError)` → the watch session exits
   with `error: BackendError`. Reproduced on df360200 (pre-existing; not
   caused by this item). Likely the same in a daemon session.
2. **`watchBuildTask` is dead code.** The critic cites it as the watch
   fallback, but nothing calls it (main.zig `fn watchBuildTask`).
3. One zap build in this lane died with `terminated with signal TERM` after
   1:43 while no command of mine signalled it (another lane's daemon
   cleanup signalling a reused pid is a plausible cause: every daemon
   cleanup kills by recorded pid). Rebuilt fine.

## Next step

- Orchestrator: land the five commits after `lane-c-daemon-race`.
- User: the two zir-tests from lane-c-daemon-race are still to be run.
- SPINE: N2 above. Ledger: N1 client-side race and N3 as new items.
