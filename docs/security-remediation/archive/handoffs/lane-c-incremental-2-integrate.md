# Lane C — incremental-2-integrate: incremental-2 on the campaign tip + sidecar-names B1 + the closure-body stale-binary fix

Program: P0-07 campaign, lane C, item `incremental-2-integrate`.
Branch: `lane-c-incremental-2-integrated`, HEAD `cb0e16bf`. It contains campaign tip
`65633b39`. Tip `ad4a3e19` is the same tree plus a ledger update, so it can land as a
campaign-first merge.
Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-aaa7403d3a9172e01

STATUS: DONE. Every check is green except the environment-only ledger gate (see Evidence).
The 11 incremental-2 commits were carried over before the no-cherry-pick order arrived.
Everything after them was done with commits and `git merge` only.

## Commits (first-parent order on lane-c-incremental-2-integrated, oldest first)
1. `98dde3ca` test(incremental): red — failed incremental backend step diagnostic (was 96b606d5)
2. `46bacf0d` fix(incremental): located diagnostic for a failed backend step (was 7051aa18)
3. `d13c60ca` test(incremental): red — merge owns each symbol by its emitting module (was 7822fd38)
4. `a32a0219` fix(incremental): merge owns each symbol by its emitting module (was 5293518b). The only conflict, in the `Entry.zap_struct` doc, is resolved so both facts hold.
5. `f9937f5d` test(incremental): red — keeps ARC ownership/analysis (was 54689c36)
6. `29bb053f` fix(incremental): keeps ARC ownership/analysis, critic B2 (was 2da722c7)
7. `458ae0a8` fix(incremental): a failed selected update discards the context (was 10873406)
8. `98633675` test(cache): entry-only edit and its revert (was 807a2f80)
9. `19fef2b1` refactor(incremental): delete the whole-context prepare path (was 9544f8af)
10. `4bca7a70` test(daemon): the installed-sidecar check matches artifact-cache entries only (was 7420482f)
11. `eb0e18e0` fix(incremental): cached final analysis allocates from the kept arena (was d5701ad8)
12. `2ea416b9` test(incremental): red — merge owns underscored/dotted structs by packed module
13. `a2a6bf01` fix(incremental): merge names a symbol's emitting module by its qualification alone (critic-sidecar-names B1)
14. `a4be0e02` merge: campaign tip 3c88dd08
15. `bef4f583` test(incremental): red — a closure-body edit recompiles the (lifted) closure with its holder
16. `53b96efd` fix(incremental): a closure's body depends on the body of the function that holds it
17. `c87f6b7b` merge: campaign tip f3343a63
18. `c0684a5b` test(incremental): red — a boxed closure's call is recompiled with its holder (adds `ast.closure_struct_name_prefix`)
19. `6f76d108` fix(incremental): a boxed closure's call depends on the body of the function that holds it
20. `cb0e16bf` merge: campaign tip 65633b39

Spine note: commits 5, 6, 11, 15, 16, 18 and 19 touch `src/compiler.zig`. Commits 16 and 19 were approved by the coordinator for the incremental-graph region only.

Fork: land `b255cda13e` on branch `lane-c-incremental-2-fork-integrated`. It is `git merge --no-ff ab8858c444` onto fork campaign tip `ddc702b960`, so the campaign branch fast-forwards to it. Its src/ is byte-identical to ab8858c444, because ddc702b960 touches only lib/std and tools.
Staged archive, built from ab8858c444 src: `/Users/bcardarella/projects/zap/.claude/worktrees/agent-aaa7403d3a9172e01/tmp/fork-install/lib/libzap_compiler.a` (429,690,920 bytes, LLVM embedded). Its build caches and the fork worktree are deleted. Every run below linked against this archive with `-Dzig-lib-dir=~/projects/zig/lib` (ddc702b960).

## B1 (critic-sidecar-names): merge namespace
After D1, `zap_struct` holds the source name (`Foo_Bar`). The selection, however, names modules by packed prefix (`Foo__Bar`). Commit 13 makes `EmittingModule.of(mangled)` take the module from the mangled symbol alone: everything before the last `.`, or the root module for a bare name. Local symbols never contain a `.`, because `mangleSymbolForZig` spells it `_dot`. `zap_struct` no longer takes part, so the merge only ever compares module names with module names.

## Closure-body edit: stale binary (new defect found at the integration; now fixed)
- **Symptom.** Editing only a closure literal's body caused a daemon rebuild that exited 0 and published the OLD closure code.
  - Lifted closure `Enum.reduce([v], 0, fn(acc, el) -> i64 { acc + el + 1 })`, edited to `+ 2`: printed 42 instead of 43.
  - Boxed closure `%Crate.Handler{op: fn() -> i64 { value + 1 }}`, edited to `+ 2`: printed 42 instead of 43.
  - At the old tip 7f1293ea the same edit failed loudly (BackendError, incremental-2 defect 1).
- **Root cause.**
  - The edit changes only the holder's declaration fingerprint.
  - The closure is its own IR function: a lifted `Crate______anon__fn__0...` or `__closure_N.call`.
  - The frontend graph had no edge from the closure to its holder, so the closure was never affected.
  - `mergeCachedAndAffectedFinalProgram` therefore took its IR from the CACHED program.
  - B2 then copied its cached analysis and ARC ownership too: tables from the old body, lowered with whatever IR ended up there. That is a memory-safety hazard, not only stale output.
- **Fix** (compiler.zig `addEnclosingFunctionEdges`, called at the end of `augmentFrontendGraphWithFunctions`; new `DependencyReason.enclosing_function = 125` in incremental_graph.zig). Each closure function's body node now depends on the holder's body node. The holder is found by identity:
  - for a lifted closure: the function named by `make_closure.function`;
  - for a boxed closure: the struct a `struct_init` constructs. A struct counts as a minted closure struct when its SOURCE name is in `ast.closure_struct_name_prefix`'s namespace. That namespace is reserved: the collector rejects user names in it, and desugar, the collector, HIR and the type checker identify closure structs the same way. Its functions are found by their decoded source struct name, so both sides are in one namespace.
- **Effect.** A closure that becomes affected is recompiled in the component, so its IR, escape facts and ARC ownership all come from the new body. `copyFunctionFacts` and `copyFunctions` cover only unaffected functions. The test asserts the closure ids are in the affected set, which is exactly the set never copied from cache.
- **Backend.**
  - A lifted closure lives in its holder's struct module, which is already selected.
  - A boxed closure's module `____closure__N` reaches the selection through the affected `call`'s `struct_name` (packed). `shouldEmitStruct` then matches it, and it is in the merge's `struct_names`, so no DuplicateMangledName.
  - zir_builder.zig is untouched, including the `__closure_` exemption.
- **Red → green.**
  - Unit "recompiles a closure whose body is edited in the function that holds it": red 1 pass / 1 fail (closure not affected). Green after 53b96efd.
  - Unit "recompiles a boxed closure whose body is edited…": red 0 pass / 1 fail. Green after 6f76d108.
  - E2E closure_edit_repro: integrated-before-fix 42 (exit 0) → 43.
  - closure_boxed_edit_repro: before-fix 42 (exit 0) → 43.
  - closure_outside_edit_repro (control): 43.

## Evidence at cb0e16bf (zap ReleaseSafe against the staged archive, lane caches)
- `zig test src/zap_symbol_table.zig`: All 21 tests passed.
- `zig build test -Dtest-filter=...`:
  - `zap_symbol_table`: 56/58 steps; 449/453 tests (3 skipped, 1 failed)
  - `mergeAndWriteSelectedSidecar`: 56/58; 438/442 (3 skipped, 1 failed)
  - `addr2line`: 56/58; 431/435 (3 skipped, 1 failed)
  - `incremental` (rerun): exit 0, every step green, including `fiber_stack_probing_gate` and the ledger gate. The first run failed 3 fiber-gate cells only because the kernel was compiled against a std without ddc702b960 (`socket_io.zig:4562 expected 'crypto.tls.PrivateKey', found pointer`).
  - The only failure in every run is `ledger_commit_set_gate_test` (environment/ledger state).
  - The unfiltered `cache_correctness_test` and `zap_addr2line_test` passed in every run.
- `run_manifest_daemon_identity_acceptance.sh`: 18/18 PASS, including "a daemon-served Debug build installs its own symbol table sidecar" and "the watch rebuild installs its own symbol table sidecar"; exit 0.
- `run_script_mode_acceptance.sh`: 5/5 PASS, exit 0.
- Probes, all as expected:
  - closure_edit 43
  - closure_outside_edit 43
  - closure_boxed_edit 43
  - flat_edit 43
  - flat_revert 42→43→42
  - dotted_edit 43
  - dotted_edit_helper 43
  - watch_repro PASS
  - failed_update: the broken build exits 1, the reverted build prints 43
  - unused_struct exit 0
  - field_change 43
  - force_full: the expected failures

## New defects found (not fixed)
1. A boxed closure whose `Callable` args tuple is non-empty (`op :: fn(i64) -> i64`) fails a CLEAN project build: `Callable_Tuple_i64_i64VTable.zig:1:1: error: malformed ZIR: an operand references instruction %8 (extended tuple_decl), which is not in scope`. The closure probe therefore uses `fn() -> i64`.
2. `"__closure_"` is still spelled as a literal in desugar.zig:2384 (the mint), collector.zig:283, hir.zig:10947, types.zig:12135 and compiler.zig (registerSynthesizedClosureTypes and others). These should migrate to `ast.closure_struct_name_prefix`; hir and types are spine files.
3. docs/zig-016-deferred-items.md:117-118 still describes the removed fork exports.

## Cleanup
Deleted:
- scratch trees and evidence worktrees
- the fork worktree; its branch `lane-c-incremental-2-fork-integrated` stays in ~/projects/zig

At the end: lane-cache, lane-gcache, lane-home, lane-install, tmp/scratch and the worktree's .zig-cache are deleted after the last run.
Kept: this file, tmp/lane-handoff/lane-c-incremental-2-integrate-probes/, and the staged archive.
