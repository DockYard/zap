# Lane B handoff: CD-07, embedded Zig lib extraction made atomic and safe under concurrency

- Program: CD-07 (P1, wave 3), relates to P0-07.
- Branch: `lane-b-cd07`, based on `c55ff197` (security/remediation-wave-4-p0-07-pattern-identity tip).
- Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a15992456c0e9dda6
- Commits: `6897c935` fix(cd07), plus the commit that adds this handoff.
- SPINE REQUEST: none. Only `src/main.zig` changed, plus a new test fixture `src/testdata/embedded_zig_lib_fixture.tar.xz`.

## What changed

`extractEmbeddedZigLibFromArchive` (src/main.zig) no longer extracts in place into `$HOME/.cache/zap/zig-lib`. It now works on a store at `$HOME/.cache/zap/embedded-zig-lib/` holding immutable, content-addressed generations:

```
<digest>/              published generation: the archive with SHA-256 <digest>, fully
                       extracted, holding .zap_bundle_digest = <digest>
<digest>.lease         shared-locked by every process using <digest>, for its lifetime
.staging/<id>/         private tree, being extracted or being deleted
.staging/<id>.lease    exclusive-locked by that private tree's owner
```

- Publication. Extraction goes into a private tree (128-bit random id). The digest marker is written inside that tree, then the tree is renamed to `<digest>` in one step. A published generation is complete by construction, and a crash before the rename leaves nothing under a published name.
- Concurrency. Each extractor fills its own private tree. The first rename wins. A directory cannot be renamed over a non-empty one, so every later rename fails. When a rename fails, the outcome counts as success only if the name now holds a complete generation for this digest. That covers the lost race on any OS, whatever errno the OS reports. The loser deletes its own copy and uses the winner's. Nothing ever deletes or writes into a published generation.
- Liveness and reclamation. Leases are `std.Io.File` advisory locks, which the OS releases when the holder exits in any way. A lease file is created before the tree it guards, and retired (unlinked while still locked) only after that tree is gone. So a lock that can be taken means the tree has no live owner. On every resolution:
  - abandoned private trees (lease lockable) are deleted;
  - generations other than this binary's whose lease can be locked exclusively, without blocking, are reclaimed. Each one is first renamed into a private tree, so a crash mid-delete never leaves a partial tree under a published name. Lease-only and lease-less leftovers are reclaimed too. Non-generation names are never touched.
- A lock counts only while its file is still the one linked under its name (inode comparison). This closes the Linux/Windows window between open and flock, where a reclaimer can retire the file. A lost attempt retries, up to 16 times. Darwin's spurious ENOENT, when racing creators use non-`O_EXCL` opens, retries the same way.
- A generation whose marker is missing or wrong is reported as the new `EmbeddedZigLibCacheCorrupt` and left in place. It is never reused or deleted. Two more error variants are new: `EmbeddedZigLibLeaseFailed` and `EmbeddedZigLibPublishFailed`.
- `resolveEmbeddedZigLibDir` keeps the generation's shared lease in a process global (`held_embedded_zig_lib_lease`) until exit. A watch-mode re-resolution takes the new lease before it drops the old one.
- Removed `extractEmbeddedZigLib`. It had no callers, and its body would no longer type-check.

Design decisions the brief left open:
- Content addressing instead of one `zig-lib` path. Replacing a stale non-empty tree at a fixed path cannot be atomic with POSIX rename. Move-aside-then-rename is a TOCTOU race: it can move a fresh tree that a concurrent same-digest extractor just published. Without a lock as the primary mechanism, which the ledger forbids, it cannot be done safely. Naming generations by digest makes them write-once.
- Store name `embedded-zig-lib`, not `zig-lib/<digest>`. Pre-CD-07 binaries `deleteTree` `zig-lib` whenever its marker is not theirs. Nesting the store inside `zig-lib` would let them wipe every new generation.
- Superseded-generation reclamation is in scope. Without it, content addressing grows the disk by about 290 MB per distinct fork-lib archive, which would regress the old one-tree footprint. A reclaimer that ignored liveness would bring back the CD-07 defect for zap processes of different versions. Hence the leases.
- Existing helpers searched first. `atomic_publication.zig` (`std.Io.File.Atomic`) publishes files only. It has no directory publication and no liveness. The directory idioms in the tree are one-offs with no reclamation: `publishScriptDebugSymbolsIfNeeded` does rename and accepts `DirNotEmpty`, and `lockfile.zig installCachedDirectory` uses `renamePreserve`. Zap had no file-lock helper. The fix reuses the rename-and-accept-loss idiom, generalized to "the destination is a complete generation".
- Runtime OS seam. `runtime_os_portability_gate.zig` scans only `src/runtime.zig` and `src/runtime/concurrency/`, so main.zig is outside it. The new code uses only `std.Io` APIs anyway, with no raw `std.c` or `std.posix`.

## Red and green evidence

Build flags for every run: `~/projects/zig/zig-out/bin/zig build test -Dtest-filter='CD-07' -Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache --summary all`

Note: `-Dtest-filter` is not wired into `main_tests` in build.zig (it has no `.filters`). Every run therefore executed all main.zig unit tests, including the pre-existing P4J2 extraction tests.

- RED, at c55ff197 plus only the new race test (8 threads, fixture archive, one cache home), against the old in-place code. `main_tests` gave 231 pass, 1 fail (232 total):
  `CD-07: concurrent embedded Zig lib extractions all observe one complete tree` failed with 7 of 8 workers reporting `extraction failed: EmbeddedZigLibArchiveExtractFailed` ("expected 0, found 7"). That is exactly the production signature in the ledger.
- GREEN, at 6897c935: `main_tests` 237 pass (237 total). That includes the race test, 5 new property tests and every P4J2 extraction test. Build Summary: 373/377 passed, 3 skipped, 1 failed. The single failure is pre-existing; see "New defects" item 1.
- 20 consecutive runs of the compiled green main test binary (`tmp/lane-cache/o/094f1fc620baf19f37a1b6a06b566400/test`, run from the worktree root): 20/20 exit 0, "All 237 tests passed.", 6/6 CD-07 tests OK in every run.
- End to end: the full test step installs the new `zap` and runs a test that spawns it with the real HOME (the 8-minute test, 1 pass). That run created `~/.cache/zap/embedded-zig-lib/396798781ae2…35ff` (290 M, marker equal to its name, `.staging` empty), so the production path publishes correctly. That directory was deleted during lane cleanup.

New tests in src/main.zig (all named `CD-07: …`):
1. concurrent embedded Zig lib extractions all observe one complete tree: 8 threads; each reads all 385 files while the others run. Afterwards there is one complete generation and no private trees.
2. a failed extraction publishes nothing and leaves no private tree: truncated archive gives `EmbeddedZigLibArchiveExtractFailed`.
3. reclamation removes abandoned private trees and spares live ones: the live owner is simulated with a separate locked open file description.
4. reclamation removes superseded generations no process holds: covers unheld, held (shared lock), lease-only, lease-less and non-generation entries.
5. a generation without its marker is reported corrupt and left in place: covers missing and wrong markers.
6. a lease is trusted only while its file is still linked under its name.

The fixture `src/testdata/embedded_zig_lib_fixture.tar.xz` (2748 bytes) holds `std/std.zig` plus 384 files. It was made with the same tar and xz that build.zig uses; the generation command is in the test's doc comment.

## Questions for the orchestrator

1. XDG_CACHE_HOME (brief step 4). Not changed, because the codebase has no single rule. `resolveScriptCacheRoot` honors `ZAP_SCRIPT_CACHE_DIR` > `XDG_CACHE_HOME` > `HOME/.cache` > `TMPDIR`. The deps cache (`lockfile.zig`, `HOME/.cache/zap/deps`) and this store use `HOME/.cache` only. Choose one rule for all three.
2. The legacy `$HOME/.cache/zap/zig-lib` tree (290 MB here) is orphaned for anyone who upgrades. New binaries never touch it; pre-CD-07 binaries still use it and may delete it. Options: delete it by hand with a release note, or reclaim it once (unsafe only against pre-CD-07 binaries running at the same moment).
3. Durability. There is no fsync before the publication rename. A process crash is fully covered. A power loss can persist the rename before the file data, publishing a generation whose marker matches but whose files are empty. Syncing would cost an fsync on about 10k files on first extraction. Decide whether CD-07 should cover power loss.

## New defects found (not fixed: out of scope)

1. Pre-existing at the campaign tip: `ledger_commit_set_gate_test` "the ACTIVE commit set is anchored to the BRANCH TIP" fails in both red and green runs. P0-07-CS-53 leaves `c55ff19` (src/compiler.zig) and `928d9a6` (src/runtime/concurrency/stack_pool.zig) unnamed. This is ledger bookkeeping for the orchestrator.
2. Script-mode staging directories leak. `$HOME/.cache/zap/.staging/<pid>-<ts>-<seq>` (from `makeScriptStagingDir`) are never reclaimed after crashed or killed runs. This machine has 30+ dating from 2026-08-13 to 2026-09-24. The mechanism was not investigated beyond that.
3. Suspected, unverified: `lockfile.zig installCachedDirectory` publishes a directory with `renamePreserve`. On Darwin, the fork's `dirRenamePreserve` is hardLink plus unlink, which cannot link a directory. The git-dependency cache install may therefore fail on macOS.
4. `-Dtest-filter` does not reach `main_tests` (build.zig), so a filtered run still executes every main.zig test.
5. Comments still name the removed `extractEmbeddedZigLib`: src/compiler.zig:12 (spine, not edited), build.zig:779 (lane may not edit), src/zir_integration_tests.zig:26, docs/phase1-spike-report.md:64. They describe the concept correctly; the function is now `extractEmbeddedZigLibFromArchive` / `resolveEmbeddedZigLibDir`.

## Not run

- `zig build zir-test` (forbidden). `zir_integration_tests.zig` spawns `zap` with HOME set (see its line 26 comment). Those spawns will now populate `HOME/.cache/zap/embedded-zig-lib` instead of `zig-lib`.

## Next step

Land `6897c935`. Record CD-07 as fixed and verified in the ledger: the dedicated concurrent test now exists, red 7/8 → green 20/20. Then answer questions 1-3.
