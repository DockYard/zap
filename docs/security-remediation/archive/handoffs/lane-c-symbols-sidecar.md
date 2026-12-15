# Lane C handoff -- symbols-sidecar: manifest publish/install carry the .zap-symbols sidecar (re-critic B-S) + watch signal-handler nits (N-E)

Program: P0-07 (daemon-race lane, re-critic `tmp/scratch/tv/critic-daemon-race-re.txt`).
Branch: `lane-c-symbols-sidecar` (based on `3bf2596c`, campaign branch
`security/remediation-wave-4-p0-07-pattern-identity`).
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a227a9701b306c4f8

STATUS: done on the branch. B-S closed; N-E (both nits) closed.

## Commits
- `4be2ce4a` test(cache): red -- unit cells + harness cells, plus a behavior-neutral
  extraction of `finishWatchSession` (old semantics) so the re-raise cell fails on behavior.
- `d3646f44` fix(cache): green.

## What changed (src/main.zig only in publish/install helpers, watch signal handler, tests; harness)
- New `mirrorSymbolTableSidecar(allocator, source_artifact_path, destination_artifact_path)`:
  `symbolTableSidecarPath` both sides; source present -> `copyFileCwd`; source missing ->
  delete the destination sidecar if present ("no symbols => no table", the backend's own
  rule in zir_backend.zig `publishSymbolTableSidecar`). No mode parameter.
- `publishManifestArtifactToCache` and `installCachedManifestArtifact` call it inside their
  existing `!eql(source, destination)` guard, right after the binary copy. This closes the
  watch path (link dir -> cache -> zap-out), the daemon client install, and the foreground
  cache-hit / snapshot-hit installs (all go through these two functions).
- `handleWatchSessionStopSignal` saves `std.c._errno().*` on entry and restores it on return
  (defer).
- `finishWatchSession` (the tail of `watchAndRebuild`): when a stop signal was received, it
  prints the session error and/or link-directory cleanup error (if any), restores the
  dispositions and re-raises; errors are returned only if the raise did not end the process
  (or no signal arrived).
- Harness `script_fixtures/run_manifest_daemon_identity_acceptance.sh`: new
  `expect_installed_symbols_match_cache` (installed `zap-out/bin/optimize_probe.zap-symbols`
  exists, and is byte-identical to the sidecar of the cache entry whose binary is
  byte-identical to the installed one; daemon/watch private link dirs excluded). Called in
  cell 2 (daemon-served Debug build) and cell 4 (after the watch rebuild).

## Red / green evidence
Unit (fork zig, ReleaseSafe, lane caches; `zig build test -Dtest-filter=...`; the main
module ran 281 tests under both filters `manifest artifact publish` and `daemon`):
- RED at 4be2ce4a: main 274 pass, 3 skip, 4 fail --
  `manifest artifact publish then install carry the symbol table sidecar` FAIL (FileNotFound),
  `manifest artifact publish and install remove a stale sidecar when the source has none`
  (expected .missing, found .present), `the watch session stop-signal handler keeps the
  interrupted code's errno` (expected 0, found 1), `a watch session that received a stop
  signal ends by it even when the session failed` (TestUnexpectedResult: child exited, not
  signaled).
- GREEN at d3646f44 (filter `daemon`): main 281 total, all pass except 3 pre-existing skips;
  the 4 new cells OK. Build summary 414/421 passed, 6 skipped, 1 failed -- the 1 is the
  pre-existing ledger gate (see below).
Harness (`ZAP=<lane-install>/bin/zap`, HOME/XDG/TMPDIR inside the worktree):
- RED (binary built at red source): run_manifest_daemon_identity_acceptance FAIL with exactly
  2 FAIL lines: "a daemon-served Debug build installs its own symbol table sidecar (no
  optimize_probe.zap-symbols next to the installed binary)" and "the watch rebuild installs
  its own symbol table sidecar (no optimize_probe.zap-symbols ...)"; every other cell PASS.
- GREEN: run_manifest_daemon_identity_acceptance exit 0, 18 cells PASS / 0 FAIL;
  run_optimize_propagation_acceptance exit 0, 15 cells PASS / 0 FAIL;
  run_script_mode_acceptance exit 0, 3 cells PASS / 0 FAIL.

## Notes / defects found
- Pre-existing: `ledger_commit_set_gate_test` "the ACTIVE commit set is anchored to the
  BRANCH TIP" fails (CommitSetDoesNotMatchTree) on this lane branch, also before any of my
  commits; it is the orchestrator's ledger step.
- Pre-existing (memory `project_debug_io_atomic_failing_allocator`): in unit tests
  `global_io` is `std.Options.debug_io` (failing allocator), so `copyFileCwd`'s atomic copy
  returns OutOfMemory. The two sidecar cells install `std.testing.io` into `global_io` for
  their duration (save/restore), as `main` does with the process Io. The root fix (a working
  Io for every main.zig test) is a separate item.
- Naming: `mirrorSymbolTableSidecar` reuses `deleteManifestDaemonFileIfPresent`, which is a
  generic delete-if-present despite its daemon name. I did not rename it (brief limits my
  edits to the publish/install helpers and the signal handler); a rename to a generic name is
  a follow-up.
- Unchanged and still open from the re-critic: N-A (foreground compile links in place then
  publishes), N-B, N-C, N-D (SIGTERM forwarding), N2.

## Next step
Orchestrator lands 4be2ce4a + d3646f44, records the ledger facts above, then the critic
re-checks B-S.
