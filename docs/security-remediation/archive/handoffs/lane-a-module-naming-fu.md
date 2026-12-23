# Lane A — module-naming-fu (critic follow-up before landing module-naming)

Program: P0-07 (security campaign), item module-naming critic follow-up.
Branch: `lane-a-module-naming-fu` in worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a1cbbe9b5294d1172`.
Base: `lane-a-module-naming` at 67944424, then two `--no-ff` merges of the campaign tip
(65633b39 for TLS by-reference and ad4a3e19 for the CS-77 record). The tip
`security/remediation-wave-4-p0-07-pattern-identity` (ad4a3e19) is an ancestor of HEAD, so
the branch lands with `git merge --ff-only`.

## Commits (landing order, on top of the campaign tip)
The lane-a-module-naming commits that are not yet on the tip:
- 38b19383 refactor(zir): vtable clone helper runtime returns use emitStatementIf
- f9d4caf2 test(module-naming): red
- c54cbf62 fix(module-naming): one injective encoding
- 3bf3d5e2 fix(symbols): specializations carry origin source name
- 9b8df18e test(hir): call-qualifier matcher test
- 67944424 merge: campaign tip (CS-76) into lane-a-module-naming

This item's commits:
- fb3f878f fix(symbols): a cross-struct specialization prints its declaring struct; the sidecar keeps the emitting module apart (B1)
- 94972312 merge: campaign tip (TLS private key by reference) into lane-a-module-naming-fu
- 250ab2cf fix(hir): a generic return type resolves through a packed call qualifier; doc and test-hygiene follow-ups (fold-ins)
- 92ef506e merge: campaign tip (CS-77 record) into lane-a-module-naming-fu

## What changed
B1 (blocking). A cross-struct specialization is placed in its calling struct. Since 3bf3d5e2 its
sidecar row printed `UseSite.pick_first/2` for `Mapper.pick_first`.
- `hir.FunctionGroup.source_struct: ?ast.StructName` is the struct that declares the origin
  group. It is set in `monomorphize.cloneGroupWithSubs` next to `source_name`. Every derived
  group passes through there: type specializations, memory-model clones and boxed-impl
  specializations. Its value is `group.source_struct orelse <containing struct of group>`.
  The specialization name prefix is unchanged.
- `ir.Function.declaring_struct_name: ?[]const u8` is the packed prefix of that struct, built
  through `IrBuilder.groupDeclaringStructPrefix`. All three Function construction sites set it,
  and `cloneFunction` copies it.
- `ir.Function.declaringStructSourceName()` decodes `declaring_struct_name orelse struct_name`
  through `ast.structSourceNameFromSymbolPrefix`. `structSourceName()` is unchanged; compiler.zig
  frontend owner keys still use the emitting struct.
- Sidecar format ZSYM v2:
  - `Entry.zap_module` is the emitting native module (`Function.struct_name`, packed).
  - `zap_struct` is now the declaring struct's source name.
  - A packed entry is 9 u32. `zap_module_offset` and `zap_module_length` are appended, so the
    runtime crash printer's field offsets are unchanged.
  - `Builder.record` now takes an `Entry`.
  - `Builder.adoptFromSidecar` decides by `zap_module`.
  - `src/runtime.zig` (ZapSymbolReader, version 2 and size 9 plus its test blob builder) and
    `tools/zap_symbol_abi_drift_test.zig` are updated in step.
- This also fixes a latent bug. `adoptFromSidecar` used to compare `zap_struct`, a source name
  (`Foo_Bar`), against selected module names, which are packed (`Foo__Bar`). For underscored
  structs a selected rebuild therefore adopted stale baseline rows next to the rebuilt ones,
  which gives `DuplicateMangledName`, or kept dropped rows.
- `main.hashStableFunction` now hashes `source_name` and `declaring_struct_name`. Without this, a
  selected rebuild would not reselect a module whose rows' printed identity changed.

Fold-ins:
- `hir.resolveGenericReturnType` uses `structNameMatchesCallQualifier`.
- The ir.zig `groupNameText` doc no longer merges the stale source_name paragraph.
- zir_builder's field-only-struct note no longer cites Step-2.5 or `zap test`.
- The P4J2 "manifest daemon request reports requested progress setup failure" test uses
  `std.testing.tmpDir`.

## Red / green evidence
Unit command (worktree caches, ReleaseSafe):
`zig build test -Dtest-filter=<f> -Doptimize=ReleaseSafe -Dzap-compiler-lib=... -Dllvm-lib-path=... -Dzig-fork-root=... -Dzig-lib-dir=... --cache-dir tmp/lane-cache --global-cache-dir tmp/lane-gcache --prefix tmp/lane-install`

Red:
- `sidecar-names`: 2 pass, 2 fail. Both new ir fixtures fail at `expectEqualStrings("Mapper", ...)`
  and `("Util.Pick_Mapper", ...)`. The field and method existed; the IR builder did not set the
  field yet.
- `generic return type through a dotted`: hir test 1 pass, 1 fail ("expected 5, found 18"). The
  test was re-added on top of the B1 commit with the old matcher.
- The new zap_symbol_table, zir_builder D1 and main hash tests use the new API. Their red was a
  compile failure, not a runtime failure.

Green (after 250ab2cf, tip 65633b39 merged; the only failure in each run is listed):
- `zap_symbol_table`: 444/448 (3 skipped). Failure: the ledger_commit_set_gate (see below).
- `ZapSymbolReader`: 430/434. Failure: the ledger gate.
- `P4J2: manifest daemon request`: 427/431. Failure: the ledger gate.
- `module-naming`, `stale-symbols`, `incremental` and `addr2line` all exit 0, all green. Every
  run includes `tools/zap_addr2line_test.zig` (3 e2e cells), `cache_correctness_test` and the
  drift test, and all of them pass.
- `ir`: 1117/1122 (4 skipped). This run covers `hir.test.*` and `zir_builder.test.*` (D1 plus
  the new cross-struct row test). The only failure is
  `test_child_process ... clones configured cwd and environment`. That is a filter artifact:
  its name contains "ir" (envIRonment), but its child test "configured context child" does
  not, so the filtered binary lacks it and the result is `TestNotFound`.
  `test_child_process.zig` is untouched.
- The ledger gate failure ("ACTIVE commit set anchored to BRANCH TIP", CS-76 commits unnamed)
  is in the campaign tip's ledger, not in code here. Later runs printed "SKIPPING" for the
  lane branch.

Zap suites (`zap test -Doptimize=<m> -Druntime-concurrency=on`, HOME/XDG in the worktree, ZAP_ZIG_LIB_DIR=fork lib):

| Suite | Debug | ReleaseSafe |
| --- | --- | --- |
| module_naming_test | 4/0 | 4/0 |
| protocol_test | 12/0 | 12/0 |
| protocol_box_header_test | 2/0 | 2/0 |
| pub_error_test | 18/0 | 18/0 |
| impl_target_module_test (manifest mode) | 2/0 | 2/0 |

- There is no `socket_stream_protocol` suite. I ran `socket_stream_test` instead. It fails in
  both modes with the known pre-existing CD-03 "malformed ZIR ... Enumerable__i64VTable"
  compile error. The ledger already lists socket_stream_test among the CD-03 malformed-ZIR
  suites, and Lane C owns it.

## Critic HIGH items NOT started here (queue them)
1. In `callQualifierScope`/`structNameMatchesCallQualifier` (and the monomorphize/ir mirrors),
   an exact match must win over a leaf match. Examples: `Server` vs `Socket.Server`, `Map` vs
   `Stage.Map`. Today discovery order decides.
2. Composite type-name mangling collides on tuple nesting.
   `Callable({{i64,i64},i64}, i64)` and `Callable({{i64,i64,i64}}, i64)` both become
   `Callable_Tuple_Tuple_i64_i64_i64_i64`, and the vtable is silently reused.
3. Specialization group names collide. `A.Cache.get` and `B.Cache.get` at the same type in one
   calling struct both become `Cache_get__T`. `deduplicateFunctions` keeps one of them, which is
   a miscompile. The name prefix is the last segment only (`monomorphize.cloneGroupWithSubs`).
   `source_struct` now carries the full declaring struct, so the fix can use it.

## New findings (not fixed)
- `selectAffectedIncrementalModulesFromFunctions` treats the entry function as root
  (`include_root`) even when it has a `struct_name`. Its sidecar row (mangled `main`) has
  `zap_module` = that struct. With `include_root` set and the struct not selected, the baseline
  `main` row may be adopted beside the rebuilt one. This is unverified; it existed before this
  item (the row keyed on zap_struct = that struct before too).
- The frontend graph owner key (`compiler.frontendFunctionOwnerKey`) uses the emitting struct
  for a cross-struct specialization. So an edit to `Mapper`'s declaration may not reach the
  `UseSite`-owned specialization node through declaration roots. Not examined; record only.

## Next step
Land with `git merge --ff-only lane-a-module-naming-fu`.
