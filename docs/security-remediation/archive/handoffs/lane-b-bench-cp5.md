# lane-b / bench-cp5 handoff (P1-PROG-03a CP5)

- Program: P1-PROG-03a, checkpoint CP5 (measurement). Branch lane-b-bench-cp5, commit 42e8fe88 (on top of 5cf3ec87).
- What changed: the bench harnesses (bench/concurrency-copy, bench/concurrency-kernel) are repaired and run unpatched at the tip. There is a new receive_raw cell (`move-bench raw`), a new run-kernel-bench.sh, ZAP_TREE/BENCH_BUILD_DIR support in every runner, and a .gitignore entry for .kernel-bench-build/.
- Red: at 5cf3ec87, run-copy-bench.sh and run-move-bench.sh failed with "no module named 'zap_atom_interner'", and the kernel bench failed with "missing struct field: admission".
- Green: tmp/analysis/p1prog03a-cp5/scripts/build-variant.sh ran all 4 runners at BASE 0fb7be27 and at CHANGE 5cf3ec87, and all 8 returned rc=0.
- Measurement: BASE 0fb7be27 vs CHANGE 5cf3ec87, paired and interleaved, ReleaseFast, ZAP_SCHED_CORES=1. 15 full samples plus 25 focused samples (move rows, raw cell, kernel ping-pong). Load1 was 6.5-75.
- (a) The 1MB List move does not show a size-specific regression: +6.0% [+1.8, +10.3] (271 -> 283 ns), against +13.7% at CP5. Pooled over the 6 move rows, the move path is +4.0% [+0.9, +8.5], +11 ns RTT, p=0.0009. This is a small size-independent per-move cost.
- (b) No established copy-path regression from the 88-byte envelope. The walker copy, the kernel-path copy rows and the small-message rows are all within noise. Kernel ping-pong is +2.9% [-0.9, +9.3]; its min is +4.6% [+0.4, +6.3], p=0.043 (about 4 ns per message, borderline). Recommendation: amend I7 to state the size cost; compaction only if a measurement taken after D1 is fixed shows it.
- (c) receive_raw: -2.3% [-6.5, +2.2], within noise. The cell's RTT (8-13 us) is dominated by D1, so it bounds N5 below about 0.5 us and cannot resolve it further.
- New defect D1 (pre-existing since P2-J1, 8ac3cb31): zap_proc_send allocates every payload LedgerBlock from std.heap.page_allocator (abi.zig:126, :1876). That means an mmap/munmap per copied message: an 8-byte scalar RTT costs 8-13 us through the runtime, against about 200 ns for the kernel ping-pong.
- Watch: kernel spawn is +11% [-4.9, +31.8] with 15-19% dispersion.
- Report: the tool refused to write report-tip.md. The full report is in the agent's final message. Raw data, perf tables and scripts are in tmp/analysis/p1prog03a-cp5/ in this worktree.
- Next step: open an item for D1. Amend I7 (envelope size). Re-run `move-bench raw` after D1 to answer N5 at ns resolution.
