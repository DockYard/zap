# Lane B handoff: d1-send-alloc (P1-PROG-03a CP5 finding D1) + P0-01 CP2 critic fixes

Programs: **P1-PROG-03a** (CP5 finding D1, the copied-send allocation; also answers N5) and **P0-01** (the CP2
three-lens critic `tmp/scratch/tv/critic-p001-cp2.txt`: B1, the CD-05 receive gap, T8, trace-pool exhaustion,
presence shims, empty-capture buffer, R3 decision). Branch `lane-b-d1-send-alloc`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a112469408bb8eef8`.

Base: `security/remediation-wave-4-p0-07-pattern-identity` at **ad0493ce**. The brief named 354a3ab6; that commit
was amended on the branch into ad0493ce (same message; the amend adds zig-fmt-only changes in observability.zig,
p014_latency_measure.zig, socket_io.zig and stack_pool.zig). All work sits on ad0493ce, the branch tip.

No spine file, build.zig, CLAUDE.md or ledger touched. No SPINE REQUEST.

## Commits (in order)

| SHA | What |
|---|---|
| `ac12cdd1` | perf(concurrency): payload-ledger blocks come from libc's allocator, not one mmap per copied send (D1) |
| `ddaef153` | fix(concurrency): reclaim the held envelope before exit signals go out (critic B1) |
| `99c378f2` | fix(raise): an exhausted trace pool says the trace is unavailable; an empty capture takes no buffer; CP1a presence shims deleted |
| `3b1cec90` | test(raise): delete the R3 placeholder cell; CP6 writes the real red (R3 decision) |
| `139422b6` | fix(concurrency): copied-payload shape faults end only the receiver; any root not ended normally exits 1 (CD-05 gap, T8) |

## D1: what changed and why

`zap_proc_send` copied every payload into a `LedgerBlock` from `std.heap.page_allocator`: an mmap per copied send,
a munmap per free. The same ledger also backs spawn closures, exit/DOWN signal payloads, dead-letter forwards and
socket flight cells, so all of them paid the same.

Ownership model (unchanged): a block is message-system property, owned by no process's manager. One thread
allocates it (the sender, the spawner, the dying process pushing a signal) and another frees it (the receiver on
any core, the sender undoing a failed send, the deinit sweep). The ledger stays the accounting and sweep authority
(`live_block_count`, intrusive list, deinit sweep, teardown-drain deferral, dead letters, P0-01 custody slot).

The fix: `Ledger` takes its backing allocator at init (`Ledger.init(block_allocator)`); production passes
`payload_block_allocator = std.heap.c_allocator`. Search found no kernel allocator that fits: the envelope pool and
the signal node pool are fixed-size, the blob domain and the ARC slabs are page- or process-bound, and the kernel
tree cannot import `src/memory/*`. libc's allocator is already linked into the kernel object (7.1a), already used
by the kernel (`process.zig` socket recv arena) and by the walker's serialized message on this very send
(`serializeMessage(..., std.heap.c_allocator)`). It is size-classed and thread-safe, frees across threads, and
returns memory under its own bounded policy. A kernel slab for these blocks would re-implement it. Retention: the
ledger caches nothing; each consumed block goes straight back to the backing allocator (pinned by a cell).
OOM: the injectable backing allocator makes the send-OOM path testable for the first time. Tracking/ARC/ORC are
unaffected (no manager ever sees a ledger block). The region/flight split is untouched (regions never use the
ledger; flight cells are ledger blocks with the same reclaim hooks).

Doc fixes in the same commit: `backing_allocator` no longer claims to back ledger blocks; the ledger is documented
as any-thread (it said "driver-thread only"); `socketFlightReclaim` doc says "ledger free".

## Red / green evidence

Commands (all with `--cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache` and the canonical
`-Dzap-compiler-lib/-Dllvm-lib-path/-Dzig-fork-root/-Dzig-lib-dir`):
- kernel: `~/projects/zig/zig-out/bin/zig build test-kernel [-Dtest-filter='<f>'] --summary all` (Debug + ReleaseFast)
- Zest: `HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=~/projects/zig/lib
  ZAP_LIB_DIR=<wt>/lib <wt>/tmp/lane-install/bin/zap test -Doptimize=<m> -Druntime-concurrency=on test/concurrency/<suite>.zap`
- fixtures: same env plus `ZAP=<wt>/tmp/lane-install/bin/zap script_fixtures/<runner>.sh`

| Cell | Where | Before | After |
|---|---|---|---|
| D1 small blocks pack densely (64 live 8-byte blocks span <= 8 pages) | `abi.zig` "payload ledger —" | RED both modes (`distinct_page_count <= block_count / 8` false: one page each) | GREEN |
| D1 send whose block cannot be allocated returns out_of_memory, takes no block, enqueues nothing, recovers | `abi.zig` | RED (compile: `no field named 'backing_allocator' in struct 'abi.Ledger'`) | GREEN |
| D1 every consumed block returns to the backing allocator (40 messages 1 B..256 KiB, allocations == deallocations == 42, bytes balance) | `abi.zig` | RED (same compile error) | GREEN |
| D1 blocks allocated on one thread freed on another while it keeps allocating (2 x 512 blocks, contents checked) | `abi.zig` | green guard (passes at base too: the page allocator was thread-safe) | GREEN |
| B1 held envelope reclaimed before DOWN reaches a monitor on another core (exit, fault); production pool, 2 cores; the reclaim hook records whether DOWN was already in the monitor's mailbox | `abi.zig` "teardown:" | RED both modes, deterministic (`!held_reclaim_order_down_preceded_reclaim` false) | GREEN; `teardown: ` filter 16/16 |
| empty capture takes no trace buffer; exhausted pool marks the trace unavailable (fault injection: hold all 1024 buffers) | `abi.zig` "raise transport:" | RED: compile (ABI absent), then `expected 0, found 1` (empty capture took a buffer) | GREEN; `raise ` filter 22/22 |
| copied payload that does not decode as `[i64]` (an i64 via `Pid.of`) ends only the child, DOWN :runtime_error | `process_fault_test.zap` | RED: whole image died at the cell (`@panic`, rc=1, no summary) | GREEN |
| `receive_raw(i64)` given an Atom ends only the child, DOWN :runtime_error | `process_fault_test.zap` | RED (same run; never reached) | GREEN |
| T8 R3 deadlocked root, `ZAP_SCHED_SEED=1` | `run_root_exit_status_proof.sh` (new) | RED: exit 0 | GREEN: exit 1 |
| T8 R4 deadlocked root, pool with `ZAP_DEADLOCK_ACTION=stop` | same | RED: exit 0 | GREEN: exit 1 |
| T8 R1/R2 clean root, seeded / pool (controls) | same | PASS exit 0 | PASS exit 0 |

Full verification at HEAD `139422b6`:
- Full kernel suite unfiltered: `941/946 tests passed (5 skipped), 0 failed` — Debug 472 pass / 1 skip, ReleaseFast
  469 pass / 4 skip (473 each). At `ac12cdd1` (D1 alone): `935/940 passed (5 skipped)`.
- Zest Debug (flags before path): process_fault 7/0 (18 assertions), dead_letter_sink 5/0, receive 10/0, move_send
  8/0, orc_move 3/0, cross_model_send 3/0, two_manager_proof 1/0, per_process_refcount_dispatch 2/0, socket_handoff
  1/0, blob 16/0, string_blob 12/0, relocation_domain 6/0, supervisor 21/0, process 12/0, signal 18/0.
  ReleaseFast: process_fault 7/0.
- `script_fixtures/run_relocation_domain_proof.sh -Doptimize=Debug`: 41 checks PASS / 0 FAIL, "RESULT: all
  relocation-domain contracts PASS".
- `script_fixtures/run_root_exit_status_proof.sh`: 4/4 PASS.
- Evidence logs: `tmp/analysis/d1-send-alloc/verification/` (kernel logs, suite log, proofs, red/green fault runs).

Tracking leak check: not possible for D1. Copied sends need concurrency on, and with concurrency on Tracking's
survivor report is not leak evidence (spec §7.8 omission); with concurrency off there is no send and no ledger.
Counter evidence instead: every kernel cell's `payloadLedgerLiveBlockCount() == 0`, the retention cell's
backing-allocator balance (42 allocations / 42 deallocations, allocated bytes == freed bytes), and the full kernel
suite's ledger oracles.

## D1 measurement

Harness: `move-bench` (raw, copy, move, small) and the kernel ping-pong, ReleaseFast, `ZAP_SCHED_CORES=1`, built
from this worktree's harness against frozen trees: BASE = `ad0493ce` src, CHANGE = `ac12cdd1` src (D1 only, so the
critic commits do not mix in). Scripts: `tmp/analysis/d1-send-alloc/scripts/`. Raw data:
`tmp/analysis/d1-send-alloc/{base-only,paired}/`.

Step 1, BASE alone, 11 interleaved samples (load1 3.9-9.1), `base-only-summary.md`: raw cell RTT median 4,307 ns
(min 4,204); kernel ping-pong 126.6 ns; list 16KB copy 17.3 us; small map 5.9 us.

Step 4, paired, 15 samples, order alternating per sample (load1 5-83, other lanes running; every file records
uptime), `paired-stats.md`. Paired median delta [bootstrap 95% CI], sign test:

| Row | BASE -> CHANGE (median) | Delta [95% CI] | Sign | Verdict |
|---|---|---|---|---|
| raw cell i64 8B RTT | 6,027 -> 262 ns | -95.8% [-96.0, -95.6] | 0/15, p<0.001 | improvement (23x) |
| small map 244B (send_move degrades to copy) | 8,859 -> 2,011 ns | -76.4% [-77.3, -74.1] | 0/15 | improvement |
| list 16KB copy | 23,962 -> 14,959 ns | -37.2% [-43.7, -29.1] | 0/15 | improvement |
| list 1MB copy | 757 -> 575 us | -23.3% [-28.2, -14.2] | 1/14, p=0.001 | improvement |
| map 16KB / 64KB / 256KB / 1MB copy | e.g. 164 -> 162 us | -4.5% / -3.4% / -6.7% / +1.3%, all CIs span 0 | — | within noise (walker reconstruct dominates) |
| move rows (6), pooled | ~235 ns | +3.7% [-2.3, +10.2], +7.5 ns [-8.7, +22.0] | 9/6, p=0.61 | within noise (moves never use the ledger) |
| kernel ping-pong | 168 -> 178 ns | +0.9% [-5.2, +2.4] | 8/7 | within noise (control: no payload block) |

N5 (the extra `receive_raw` kernel call): with D1 gone the raw cell is 262 ns per round trip against 168-178 ns for
the kernel ping-pong, so everything the runtime adds on top of the kernel (the ledger allocate and free, the send
and receive wrappers, the transfer-kind check and the extra kernel call) is about 85-95 ns per round trip, under
50 ns per message. The extra call is a part of that; this harness cannot split it further. If N5 needs a number of
its own, add a raw cell variant without the transfer-kind call and pair it.

## P0-01 CP2 critic: what changed

- **B1 (blocking):** teardown step order. The custody reclaim moved from 5c (after EXIT/DOWN) to a new 4e, with the
  other owned-reference releases and before `closeAndQuiesce`. The envelope is not in the mailbox and returns to its
  sender's page, so it needs neither the close nor the drain.
- **CD-05 gap:** both remaining whole-image receive `@panic`s (walker `CorruptMessage`, raw scalar size mismatch)
  go through one new sink, `ProcessRuntime.copiedPayloadShapeFault(receive_type_name, payload_len)` →
  `classifiedFault(.panic, "runtime_error", ...)`. Text: `zap: Process.receive got <n> copied payload bytes that do
  not decode as \`<type>\` (protocol violation — ...)`. Custody reclaims the held envelope.
- **T8:** `runRootProcessMain` exits 1 for every category but `normal` (abnormal and unjoined). The kernel docs for
  `ZapRootExitCategory.unjoined` and `zap_proc_root_exit_category` say so. New fixture runner
  `script_fixtures/run_root_exit_status_proof.sh` + `script_fixtures/root_exit_status/{clean,deadlocked}_root.zap`.
- **Trace pool:** `RaiseRecord.trace` is now `RaiseTrace = union { absent, buffered, unavailable }`. A capture with
  no frames takes no buffer (`trace_len == 0` → absent). A capture the exhausted pool cannot keep is `.unavailable`;
  new ABI `zap_proc_raise_trace_unavailable()` (runtime mirror + `RaiseRecordAccess.traceUnavailable`, always false
  for the gate-off image record). The text report's `error return trace:` section prints
  `(unavailable: the trace pool was exhausted when this error was raised)`.
- **Presence shims deleted:** `raiseRecordSurfacePresent`, the `zap_proc_fault_exit` / `zap_proc_root_exit_category`
  `@hasDecl` gates (one fell back to `zap_proc_exit`), the `abi_self` indirection, and panic_guards'
  `RaiseRecord` gate (`runRaiseRecordScenario` removed; scenarios call `violateRaiseRecordContract`).
- **R3:** the placeholder cell in runtime.zig is deleted. CP6 writes the real behavioral red with the entry terminus.
- **B2:** not done, per the orchestrator (build.zig has the user's uncommitted WIP). Still needed before CP3's
  `RaiseTransport` rename: split the record into `src/runtime/concurrency/raise_record.zig`, register it as
  `zap_raise_record` (build.zig + `zir_backend.zig` `stageTrustedModule`), delete `ImageRaiseRecord`.

Not done from the critic (outside the coordinator's list; recorded for the owner): B3 gates (golden-corpus,
abort-json-acceptance, crash-portability-acceptance, tracking-leak-freedom, raise/rescue suites both gates);
the JSON abort report still emits `"error_return_trace": []` for an unavailable trace (adding a marker is a schema-v1
change, left to its owner); the stdout-flush / `report_lock` vs `enterCrashReport` cold-path note; the `try`
happy-path poll cost until CP3; the raise path's two global spin-lock acquisitions; the CP7 doc carry
(`docs/memory-manager-abi.md` §10.7).

## New defects found (not fixed)

1. **Teardown-drained copied payloads are retained until runtime deinit.** `reclaimUndeliveredEnvelope`
   (scheduler.zig) frees moved and signal payloads but leaves a copied user payload's ledger block for the deinit
   sweep (pinned by "abi: payloads dead-lettered by receiver teardown are swept at deinit"; the held-envelope reclaim
   has the same gap). A long-running program whose processes die with queued copied mail grows without bound until
   exit. The signal payload seam already gives the scheduler a route to `ledger.free`, so the fix is small; it
   changes the pinned cell's expectation.
2. **A page mapping per spawn.** `createProcessBinding` allocates each `ProcessManagerBinding` with
   `backing_allocator.create` (the page allocator), one mmap per spawn and one munmap per exit — the D1 shape for
   spawn. (The spawn closure itself is a ledger block and is fixed by D1.)
3. **Script mode prints a non-fatal `error:` on every script that uses Process.** `zap run` of a trivial script
   prints `error: argument 1 expects callable \`fn() -> Nil\`, got \`Function\`` (note at lib/process.zap:252, origin
   lib/callable.zap) and then builds and runs normally. Seen at base and at HEAD; not caused by this lane.

## Next step

Orchestrator lands the five commits. Open items: B2 (needs the user's build.zig decision), B3 gates before CP2 is
marked verified, defect 1 above (an item of its own), defect 2 if spawn latency matters, and the N5 split cell if
N5 needs its own number.

## Cleanup

Deleted tmp/lane-cache, tmp/lane-gcache, tmp/lane-home, tmp/lane-install, tmp/bench (frozen trees + bench
binaries) and tmp/scratch. No daemon or background process of this lane remains. Kept: this handoff and
`tmp/analysis/d1-send-alloc/` (raw data, stats, scripts, verification logs; under 1 MB).
