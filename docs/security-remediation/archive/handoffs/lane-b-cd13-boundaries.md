# lane-b cd13-boundaries

Program: P0-07 / CD-13 critic24 BLOCKING item (pin majority threshold and 4x margin).

Changed (src/runtime/concurrency/stack_pool.zig only):
- `NarrowingCostJudgement.majority` field, set once in `judgeNarrowingCost`; verdict logic and the failure report use it instead of recomputing `/ 2 + 1`.
- Two tests: "flips exactly at a majority of 200 rounds" (101/99 vs 100/100 for holding/eroded, paying/holding, holding/zeroed) and "flips exactly at the discovery margin" ({2000,1000,4000} -> margin_eroded, {2000,1000,4001} -> narrowing_not_worth_it).
- Optional item 3 (mincore error return) NOT done: non-blocking, kept scope tight.

Evidence (zig build test-kernel -Dtest-filter=narrowing, lane flags):
- Mutation `majority = len / 10 + 1`: majority test fails ("expected 101, found 21"); 10/12 tests passed.
- Mutation `NARROWING_DISCOVERY_MARGIN = 3`: margin test fails ("expected .margin_eroded, found .narrowing_not_worth_it"); 10/12.
- Reverted: green, 3 consecutive runs rc=0.
- Full `test-kernel`: 863/868 passed (5 skipped), success.

New defects: none. SPINE REQUEST: none.
