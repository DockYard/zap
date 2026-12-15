# Lane B — cd07-nfs (CD-07 re-critic fixes on f65c66fe)

Program: P0-07, item CD-07 (re-critic: tmp/scratch/tv/critic-cd07b.txt, CD-07 paragraph).
Branch: `lane-b-cd07-nfs` (based on fbb41980). Worktree:
/Users/bcardarella/projects/zap/.claude/worktrees/agent-a40a4f16e109de16b
Commit: 1eb4027c5bc384e75d5bdcd6f3144a72ca1a6dbe — fix(cd07): open exclusive leases writable; type DT_UNKNOWN tree entries; shell-quote the corrupt report
File touched: src/main.zig only.

## What changed
1. BLOCKING (NFS/CIFS flock emulation): `openEmbeddedZigLibLease` opens with
   `.read_write` for exclusive locks and `.read_only` for shared ones.
   Also, `createEmbeddedZigLibLease` now creates with `.read = true` (O_RDWR).
   This mirrors the same defect the critic did not name: `createFile` defaults
   to O_WRONLY, and LOCK_SH on an O_WRONLY fd is EBADF on NFSv4 (nfs4_proc_lock
   checks FMODE_READ for F_RDLCK), so a first run on an NFS home would fail
   creating its shared generation lease.
   Test "existing lease files are locked through read-only opens" was renamed to
   "a read-only lease file serves shared leases and is skipped by exclusive ones":
   the 0444 own lease still serves the shared lease; the 0444 superseded
   generation is now left in place (generation and lease present, no private
   tree), not reclaimed.
   New tests: "an exclusive lease on an existing lease file holds it open for
   writing", "a lease on an existing lease file holds it open for reading"
   (shared and exclusive; a guard), "a created lease file is held open for
   reading and writing" (shared and exclusive).
2. DT_UNKNOWN: the tree walk now uses `walkSelectively` through a new
   `EmbeddedZigLibTreeInventory.add`, which types `.unknown` entries with a
   no-follow `statFile` and then records/flushes and descends them. Test:
   "tree entries listed without a type are typed without following links, then
   flushed and descended" (it forces every entry to `.unknown`; a directory
   symlink is neither recorded nor descended).
3. Corrupt report: `rm -rf` path printed through a new `ShellSingleQuotedWord`
   formatter (`'` becomes `'\''`). Test: "the corrupt-generation report quotes a
   path holding a single quote for the shell" (HOME `/home/o'brien`).
4. Test reliability:
   - Re-lock test: the 100 ms sleep is gone. A new test-only
     `EmbeddedZigLibLockWaitProbe` polls the kernel until the waiter is
     blocked on the lock. On Linux it reads `/proc/self/task/<tid>/syscall` and
     waits for SYS_flock. On Darwin it uses `thread_info` run_state
     TH_STATE_WAITING (Darwin takes the lock inside open()). It is bounded at
     10 s, and the test skips on other OSes. A failed wait releases the
     reclaimer and joins the waiter, so it cannot hang.
     The Linux branch was type-checked standalone for x86_64-linux-gnu and
     aarch64-linux-gnu but NOT run on Linux.
   - SIGKILL test: the re-run is now the child test "CD-07 child: resolve over
     the store a killed run left", run with `expectCompletedPass` and the
     120 s child timeout.

## Evidence
Build/test command (lane flags):
`~/projects/zig/zig-out/bin/zig build test -Dtest-filter='CD-07' -Doptimize=ReleaseSafe -Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache --summary all`
- RED (new tests, old implementation): main.zig step 252 pass, 2 skip, 5 fail.
  Failing: read-only lease test (superseded std.zig absent), exclusive-writable,
  created-lease read/write, DT_UNKNOWN (expected 3, found 0), shell quote.
  Build Summary 56/58 steps, 388/399 tests passed (6 skipped, 5 failed).
- GREEN: Build Summary 58/58 steps succeeded; 393/400 tests passed (7 skipped).
  main.zig step: 257 pass, 3 skip (the three `CD-07 child:` tests skip in
  parent mode).
- 10 repeated runs of the compiled test binary (copy of
  tmp/lane-cache/o/ea90dfd7.../test): every run printed "257 passed; 3 skipped; 0 failed".
- Stderr lines such as "failed command: ... run test w", the guard
  AGGREGATOR messages and "script artifact ... sidecar" are diagnostic noise
  from passing steps; those steps report success in the Build Summary.

## Recorded, not done (per brief)
- Directory fsync EINVAL is fatal (fork change: map to a typed unsupported
  error, non-fatal for directories only). Not in scope.
- macOS durability stops at the drive cache (fsync, not F_FULLFSYNC). State it
  in the ledger.
- N9/N11/N12: not in scope.

## New defects found
- (Fixed here, beyond the critic's text) created lease files were O_WRONLY:
  a shared lock on them is EBADF under NFS flock emulation. See item 1.

## SPINE REQUEST
None.

## Next step
Orchestrator lands 1eb4027c. Ideally run the CD-07 filter once on a Linux host
to exercise the /proc probe branch.
