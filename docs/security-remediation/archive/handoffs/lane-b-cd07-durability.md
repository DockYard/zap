# Lane B handoff: CD-07 critic follow-up (durability, process-level test, robustness)

- Program: CD-07 (P1, wave 3), relates to P0-07. Follow-up to 0807a5c0, answering the CHANGES REQUESTED critic (tmp/scratch/tv/critic-cd07.txt in the main repo).
- Branch: `lane-b-cd07-durability`, based on `0807a5c0`.
- Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a0563c554e2079f10
- Commit: `32b39895` fix(cd07): flush the embedded Zig lib before publishing it; harden the store
- Files: `src/main.zig`, `src/root.zig` (one export: `pub const test_child_process`), new fixture `src/testdata/embedded_zig_lib_nested_fixture.tar.xz` (340 bytes).
- SPINE REQUEST: none.

## What changed, by critic item

- **B1, durability.** Before the publishing rename the store now flushes every regular file in the private tree, then every directory bottom-up (deepest depth first, one depth at a time), then writes and flushes the digest marker, then flushes the tree root. After the rename it flushes the store directory. The seam is a normal interface parameter, `EmbeddedZigLibDurability { context, syncFn }`. Production passes `.stable_storage` (`std.Io.File.sync`). Directories are flushed through a `std.Io.File` view of the `Dir` handle, which is the idiom `std.Io.Threaded.dirStat` uses. Flushes are issued concurrently through `std.Io.Group`, with up to 16 in flight per batch (`max_embedded_zig_lib_concurrent_syncs`).
  - A failed flush before the rename fails the resolution (`EmbeddedZigLibSyncFailed`, new) and publishes nothing.
  - A failed store-directory flush after the rename is ignored, by design (see N3). If the rename does not survive a power loss, the tree comes back as an abandoned private tree and the next run re-extracts. That outcome is as consistent as the rename surviving.
- **B2, process-level tests.** These use the existing `test_child_process` runner (re-exec of the test binary plus the test-server protocol), exported from `root.zig` so `main_tests` can use it. Each parent test has a companion `CD-07 child:` test, which skips unless its parent launched it.
  - 4 concurrent child processes run against one fresh cache home behind a ready/go gate. All pass. There is exactly one `<digest>/` directory, classified complete with a matching marker. `.staging/` is empty. Exactly one child extracted (its flush recorder saw flushes; the others saw none). All children report the same generation inode, which equals the published inode.
  - A child is SIGKILLed at its first flush. At that point the private tree is fully extracted and unpublished, and the child holds the generation lease, the `.extract` lock and the private-tree lease. The kill is synchronized: the child's durability hook writes its pid, then blocks, and the parent kills that pid. The test asserts `Term{ .signal = .KILL }`, nothing published, and `.staging/` holding exactly the dead child's tree and lease. A fresh run then succeeds, publishes a complete generation and leaves `.staging/` empty.
- **N3.**
  - Reclamation is best-effort and propagates only `OutOfMemory` (`propagateOutOfMemoryOnly`).
  - Nothing returns an error after a successful publish. The generation path is allocated before anything can be published. Post-publish cleanup goes through `EmbeddedZigLibPrivateTree.discard`, which swallows every failure.
  - An existing lease is locked through a read-only `openFile`. It is created only when missing, with `O_EXCL`. Lease outcomes are typed unions (`held` / `contended` / `missing` / `retired`, and `taken` for creation). This also removes the Darwin non-`O_EXCL` ENOENT retry path.
  - `.staging/` is created lazily, by `claim()`, when a private tree (for extraction or for reclaiming a superseded generation) is first needed.
- **N4.** An exclusive blocking `<digest>.extract` lock is taken after the generation lease and after a first `absent` classification. The generation is re-classified once the lock is held, and extracted only if still absent. The rename remains the correctness mechanism (lost-rename adoption is unchanged), and a crashed holder releases the lock with its process. A superseded generation's `.extract` file is deleted under its exclusive generation lease; only lease holders ever take it. Store listing now recognises `<digest>.extract` leftovers too.
- **N5.** On `EmbeddedZigLibCacheCorrupt`, `resolveEmbeddedZigLibDir` prints `EmbeddedZigLibCorruptGenerationReport`: the generation path, what is wrong (the marker is missing or does not match), and `rm -rf '<path>'`. The bare error line the callers already print follows it.
- **N6.** The store is now `embedded-zig-lib-v1`. The doc comment says any lease-protocol change needs a new name.
- **N7.** `claim()` draws a fresh id on every attempt (up to 16). `claimNamed` returns null for a taken name (`PathAlreadyExists`), or a contended or retired fresh file, so the caller picks another id.
- **N8.** `EmbeddedZigLibResolver` (process global `embedded_zig_lib_resolver`) resolves and leases once per process. Re-resolution, for example in watch mode, returns a caller-owned copy of the cached path without touching the store.
- **N13.** Deterministic lost-rename tests (clean: success, D's inode unchanged, staging empty; corrupt-D: `EmbeddedZigLibCacheCorrupt`, D and its marker unchanged, staging empty). A retired-lease re-lock test: a waiter blocked on a reclaimer's exclusive lock ends up on the newly linked file, and a later exclusive attempt is contended. The 8-thread race test now also asserts one extraction and one inode.
- Not done, per the brief: N9 (separate item), N11 (no auto-delete of legacy `zig-lib`), N12 (left as recorded).

## Red and green evidence

Command, every run (worktree root `W`):
`~/projects/zig/zig-out/bin/zig build test -Dtest-filter=CD-07 -Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir $W/tmp/lane-cache --global-cache-dir $W/tmp/lane-gcache --summary all`
(`-Dtest-filter` does not reach `main_tests`, so every main.zig test runs.)

- RED (new tests plus a compile-only scaffold that kept the old behaviour): `main_tests` 237 pass, 2 skip, 15 fail (254 total). All 15 failures are new CD-07 tests:
  - the race test (expected 1 extraction, found 0)
  - flush coverage and order
  - a failed flush publishes nothing
  - failure after publication
  - superseded reclamation with `.extract` leftovers
  - undeletable superseded generation
  - read-only lease files
  - lazy `.staging`
  - versioned store name
  - corrupt report
  - lost rename to a corrupt generation (old `claim` needed `.staging/` to exist)
  - taken private-tree name
  - resolve-once
  - concurrent processes (expected 1 extraction, found 0)
  - killed child (the child never reached a flush)

  The 1 leak was the red-state artifact of an `expectError` that received a success value. The ledger gate failure is pre-existing (see below).
  - Note: the first red run's process test instead timed out at the 60 s ready gate. An immediate rerun reached the real assertion. Cause: slow startup of 4 copies of the 260 MB test binary on a machine at load average about 25 (other lanes). A standalone probe of `test_child_process` showed 4 children ready within 110 ms when unloaded. The gate now waits up to the children's own 120 s timeout.
- GREEN (implementation, before removing the temporary measurement test): `main_tests` 253 pass, 2 skip (255 total). The 2 skips are the two `CD-07 child:` tests, which skip in the parent run. Build Summary: 389/395 tests passed, 5 skipped, 1 failed (the pre-existing ledger gate).
- VERIFY (committed `32b39895`, same command): `main_tests` 252 pass, 2 skip (254 total). Build Summary: 56/58 steps succeeded (1 failed); 388/394 tests passed, 5 skipped, 1 failed (the pre-existing ledger gate).
- 20 consecutive runs of the verified binary (`tmp/lane-cache/o/a89f385d0fa34dd5f44cd496c0534b48/test`, run from the worktree root in terminal mode): 20/20 exited 0 with "252 passed; 2 skipped; 0 failed." Every run printed all 23 CD-07 lines: the 21 parent tests OK and the 2 child tests SKIP.
- Gap-pinning tests pass on the old code and the new code alike, as expected: the clean lost-rename test, retired-lease re-lock and lease-linked. The corrupt lost-rename test was red only because of lazy `.staging`. No mutation runs were done.

## First-run cost (B1)

- Real embedded archive (290 MB; 36,919 files and 1,163 directories, so about 38k flushes), extracted with the real code by a temporary test that was not committed. Three interleaved rounds per mode, macOS APFS, on a machine at load average about 25:

  | mode | round 0 | round 1 | round 2 | mean |
  |---|---|---|---|---|
  | no flush (pre-B1 behaviour) | 15.8 s | 14.3 s | 16.9 s | 15.7 s |
  | flush, serialized | 15.6 s | 18.5 s | 15.2 s | 16.4 s |
  | flush, concurrent (shipped) | 14.9 s | 15.2 s | 14.1 s | 14.7 s |

  The flush cost is inside the run-to-run noise. Extraction is dominated by single-threaded xz decompression and tar writes.
- Flush-only microbenchmark (open plus fsync on a freshly extracted 19,037-entry subset, `std c libc include compiler_rt` from the fork lib dir, about half the real archive): serial 0.76 to 0.82 s; 16 concurrent 0.58 s. On APFS, `File.sync` is a plain `fsync`, not `F_FULLFSYNC`.
- Linux was not measured (no Linux host here). Per-fsync cost on ext4 is typically much higher, and concurrent fsyncs share journal commits. That is why the flushes are issued concurrently rather than serially.

## End to end

- ReleaseSafe `zap` built from `32b39895`, using the lane-common build command with `--prefix tmp/lane-install`.
- Three concurrent `zap build hello` runs. Each ran in its own copy of `examples/hello` under `tmp/e2e/work/`, sharing one fresh scratch HOME (`tmp/e2e/home-new`), with `ZAP_ZIG_LIB_DIR`/`ZIG_LIB_DIR` unset so the embedded store is used. The cwd was not an ancestor of HOME; see defect 3.
- Result: all 3 exited 0 (about 89 s wall each), and all 3 built binaries printed "Hello World!" and exited 0.
- The store is `home-new/.cache/zap/embedded-zig-lib-v1/` and holds exactly `396798781a…35ff/` (290 M, 36,919 files, marker equal to its name), `…35ff.lease`, `…35ff.extract`, and an empty `.staging/`. No legacy `zig-lib` or `embedded-zig-lib` store was created.
- The `zig build test` runs also exercised the new binary against the real HOME. They produced the same layout under `~/.cache/zap/embedded-zig-lib-v1/`.
- Baseline for comparison: the 0807a5c0 ReleaseSafe `zap` building the same project from a fresh HOME also succeeds (136 s, single run). End-to-end wall times are dominated by compilation, so the first-run cost above is measured at the extraction level instead.

## Questions for the orchestrator

1. Legacy stores. Upgraders now carry up to two orphaned trees under `$HOME/.cache/zap`: pre-CD-07 `zig-lib` and 0807a5c0's unversioned `embedded-zig-lib` (290 MB each). N11 says do not auto-delete. A release note telling users to delete both by hand would cover it.

## New defects found (not fixed: out of scope)

1. Pre-existing and unchanged: `ledger_commit_set_gate_test` "the ACTIVE commit set is anchored to the BRANCH TIP" fails in red, green and verify alike (ledger bookkeeping for the orchestrator).
2. `zap run hello.zap` (script mode) fails at the campaign tip (0807a5c0, baseline binary) with a frontend error unrelated to the Zig lib: "argument 1 expects callable `fn() -> Nil`, got `Function`" at lib/process.zap:238. This also happens with `-Druntime-concurrency=off`. `zap build` of a project works.
3. Pre-existing Zig path quirk: when the extracted Zig lib lies under the current working directory, a compile fails with "import of file outside module path". This happens when HOME is inside the cwd tree. It is why lane suites need `ZAP_ZIG_LIB_DIR` when HOME is in the worktree.
4. `zig build test` spawns the installed `zap` with the real HOME, so the green and verify runs create `~/.cache/zap/embedded-zig-lib-v1/<digest>` (290 MB) on the host. See cleanup below.
5. The embedded archive carries 9 macOS AppleDouble files at its top level (`._c`, `._std`, `._libc`, ...). The build.zig `tar -cf` step runs without `COPYFILE_DISABLE=1` / `--no-mac-metadata`, unlike the recipe documented for the test fixtures. They are harmless but get extracted into every generation. Its `libc/` also holds 34,388 files against 16,660 in today's fork `lib/libc`, so the embedded set does not match the current fork tree; not investigated.

## Cleanup

- Removed from the worktree: `tmp/lane-cache` (2.8 G), `tmp/lane-gcache`, `tmp/lane-install`, `tmp/lane-install-base`, `tmp/e2e` (2.0 G: scratch HOMEs and project copies), `tmp/fsync-bench`, probe, fixture-generation and log scratch, plus `.zig-cache/`, `zig-out/` and `.zap-cache/`, which the test step creates. Only this handoff remains under `tmp/`.
- Stopped 4 lingering `__manifest-incremental-daemon` processes started from this worktree: 1 from the test step and 3 from the e2e builds. None remain.
- Host HOME: deleted `~/.cache/zap/embedded-zig-lib-v1` (290 M). My green and verify test-step runs created it at 06:16; `lsof +D` showed no process using it, and only binaries built from this branch know the `-v1` name. I left `~/.cache/zap/embedded-zig-lib` alone: it predates this session (05:15) and belongs to other lanes or 0807a5c0 users.

## Next step

Land `32b39895`. Re-run the CD-07 critic against it. If accepted, record CD-07 as fixed and verified with this evidence.
