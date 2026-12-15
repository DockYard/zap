# Lane A handoff: module-naming (escalated stale-symbols items 3/4) + sidecar-names critic B2, N-b, source names

Branch `lane-a-module-naming`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a46b2e46724bc4a4f`, built directly on
`security/remediation-wave-4-p0-07-pattern-identity` as it stood at the start (e4b63ae7); the tip has since moved
(3c88dd08), see Next step.

| Commit | Program | Subject |
|---|---|---|
| 38b19383 | sidecar-names critic B2 (coordinator addition) | refactor(zir): the vtable clone helper's runtime returns use emitStatementIf |
| f9d4caf2 | module-naming (stale-symbols items 3/4) | test(module-naming): red — declarations whose names differ only by `.` versus `_` share a native module |
| c54cbf62 | module-naming (items 3/4) + sidecar-names N-b | fix(module-naming): every native module is named by one injective encoding of its type name |
| 3bf3d5e2 | sidecar-names non-blocking 1 / N-e + the `__mm_` gap (coordinator addition) | fix(symbols): specializations and memory-model clones carry their origin group's source name |
| 9b8df18e | module-naming | test(hir): the call-qualifier matcher test expects packed qualifiers and no allocation |

Harness: zap ReleaseSafe built with the lane-common recipe (`tmp/lane-install` = tip, `tmp/lane-install-base` =
e4b63ae7). Suites: `zap test -Doptimize=<O> -Druntime-concurrency=on <suite>` (flags before the path), private
HOME/XDG_CACHE_HOME, `ZAP_ZIG_LIB_DIR`; fixture suites in manifest trees (copies of `src/`, `lib/`, `build.zap`, a
`test/` holding only the suite, its fixture dir and `test/test_runner.zap`), `ZAP_NO_MANIFEST_DAEMON=1`. Unit reds ran
in a scratch export of the base tree with only the tests applied (adapted to base APIs) and a separate `--cache-dir`.

## 1. The encoding (design decision)

ONE encoder, `ast.nativeModuleName(type_name)`: every `_` doubles, every `.` stays. It is exactly the packed symbol
prefix (`ast.structSymbolPrefix`) for a declaration's dotted name, so:

- a struct's functions and its type now share ONE module (`Foo.Bar`, `Foo__Bar`, `____closure__0`); the dual-module
  layout (functions in `Foo.Bar`, type in `Foo_Bar`, sidecar-names N-c) is gone;
- specialization, vtable and vtable-instance modules encode their IR type names the same way
  (`Socket.StreamVTable`, `Socket__StreamVTable`, `LabelVTable__for__Foo.Bar`, `Option__i64`);
- injective because the escape is (each underscore run of a module name is twice its source run).

Why the dotted form and not the critic's `_`->`__` then `.`->`_`: function modules (and so linker symbols, the symbol
sidecar, addr2line) have used the dotted packed prefix since P1-02-A, so the fork's module registry already takes dots
for every module (`@import` of a name not ending in `.zig` is a module lookup). The dotted form changes no function
symbol; the flattening form would have renamed every dotted function module and symbol.

Shared pieces (every producer and consumer goes through them):
- `ast.nativeModuleName`, `ast.isNativeModuleNameOf` (non-allocating compare), `ast.StructName.symbolPrefixEquals`
  (non-allocating compare of a packed qualifier with a StructName).
- `ir.protocolVTableTypeName(family)` = `{family}VTable`, `ir.protocolVTableInstanceName(family, target)` =
  `{family}VTable_for_{target}`, composed from the declarations' TYPE names (`IrBuilder.declarationTypeName`, the
  dotted name; formerly `protocolNamePrefix`, which joined parts with a bare `_`).
- Composed type names keep their nominal leaves' dots (`types.typeIdMangledName`, `ir.mangledNameForArgZigType`):
  `Option(Foo.Bar)` is `Option_Foo.Bar`, distinct from `Option(Foo_Bar)` = `Option_Foo_Bar`.

Deleted normalizers / private decoders: zir_builder `dotSanitizeModuleNameInPlace`, `moduleNamesMatchIgnoringDots`,
`dottedPrefixToImportName`, `structToImportName` (which also silently fell back to the UNENCODED name past 256
bytes), the dot-flattening `buildTypeDeclIndex`/`classifyTypeDef` (now keyed by module name, no scratch buffer), the
dead `structUsesStruct`, the `_`-splitting namespace re-export modules (old Steps 2/4: under packed names they injected
junk parent modules such as `____closure_` with `pub const 0 = ...`), and the dotted-name selective-emission bypasses
(Steps 2.5/3.5/3.6; vtable steps now gate on the module name); ir `dotSanitizedName`, `namesEqlDotSanitized`,
`structNameEqualsJoined`, the `.`-or-`_` protocol-name matcher; types `appendDotSanitized` and the raises-key
`.`->`_` normalization; hir `structNameMatchesCallQualifier`'s `_`-join/dotted branches (and `ambiguousBareStructReference`,
`resolveProtocolParamOwnerships` now compare packed qualifiers); monomorphize `structNameMatchesQualifier` /
`resolveNamedCallGroup` `_`-join/dotted branches (both non-allocating now; the two OOM tests of the old allocating
matcher were deleted with it) and `locateGroupDefiningStruct`'s `_` join. main.zig / compiler.zig residues were already
gone (d4a6bf23, d3cb2a03); the backend selection names function modules = the same encoder.

Other consumers fixed on the way (same defect class):
- The HIR operator-dispatch named call carried the operand type's SOURCE name as its qualifier; it now carries the impl
  target's packed prefix like every other `NamedCall`.
- The IR protocol-dispatch path compared the `.protocol_box` type name with the packed qualifier modulo dots; it now
  decodes the qualifier through `ast.structSourceNameFromSymbolPrefix` (the exact inverse) and compares type names.
- Raises rows: every producer and consumer keys by the packed prefix (types checker, closure rows, monomorphize,
  hir, ir `calleeRaises`, `computeCallableInstantiationRaises`/`implMethodRaises`). Before, the IR's packed
  `current_struct_prefix` never found an underscored struct's row (incl. every `__closure_N`), and `Foo.Bar`/`Foo_Bar`
  shared a key.
- 3.7.d (sidecar-names N-b): `impl_module` = defining struct's packed prefix (`Stage.Map`, not `Stage_Map`); the dotted
  protocol is found by `graph.protocol_name_to_id` (a one-part StructName of the dotted text matched no multi-part
  protocol, so a dotted parametric protocol's boxed instantiation got NO vtable instance: EmitFailed). The 3.7.b
  applied-specialization arm also names its defining struct's module (critic N-b part 2) and now matches a dotted
  parametric target at all (its base name was compared with the `_`-joined target). Every instance with methods
  carries `impl_module`; the backend has no fallback to the target name. ir.zig `ProtocolVTableInstanceDef.impl_module`
  doc (349-354) rewritten.
- `emitVTableTargetTypeRef` goes through `emitStructTypeRef` (it used to field-access the last dotted segment).

Cache identity: `hashInvocationIdentity` version 7 -> 8 (module names, raises keys and composed type names changed).

## 2. Red / green evidence

Zap suite `test/module_naming_test.zap` (new, single-file; 4 tests):
- Red on e4b63ae7 (Debug, one describe at a time via scratch copies):
  - structs `ModuleNamingTest.Pair.Left` / `Pair_Left`: `no field named 'count' in struct 'ModuleNamingTest_Pair_Left'`;
  - protocols `ModuleNamingTest.Wire.Stream` / `Wire_Stream`: the above plus
    `root source file struct 'ModuleNamingTest_Wire_StreamVTable' has no member named 'dispatch_read'`;
  - boxed `ModuleNamingTest.Box.Cell(i64)` as `ModuleNamingTest.Holder(i64)`: `ZIR emit failed ... (box_as_protocol):
    EmitFailed`; with a one-part protocol: `no module named 'ModuleNamingTest_Box_Cell' available within module
    'NamingHolder_i64VTable_for_ModuleNamingTest_Box_Cell_i64'`.
- Green at tip: Debug `4 tests, 0 failures`, ReleaseSafe `4 tests, 0 failures`.

Unit reds (base tree + tests, filter `module-naming`): `1 passed; 0 skipped; 6 failed.` (root.test_0 passes):
ir vtables/instances `duplicate type definition name: Socket_StreamVTable`; ir boxed parametric `no Probe.Holder_i64
instance for target Probe.Box.Cell`; types raises key; zir type-decl index `expected 0, found null`; monomorphize
qualifier (`Zap_CombinatorFactory` matched `Zap.CombinatorFactory`) and named-call (`expected 8, found null` for
`Foo__Bar`). The ast encoder test does not compile on base (new API). Filter `sidecar-names` on base:
`expected pick_first, found Mapper_pick_first__i64`.

Unit green at tip (module-test binary run directly, or the full filtered `zig build test` step):
- `module-naming`: All 8 tests passed (ast, types, ir x2, zir, monomorphize x2 + root).
- `stale-symbols`: All 7 tests passed.
- `sidecar-names` (full filtered test step): Build Summary 56/58 steps succeeded (1 failed); 427/431 tests passed
  (3 skipped, 1 failed) — the one failure is the known `ledger_commit_set_gate_test ... anchored to the BRANCH TIP`
  cell that fails on every lane branch; the step includes main.zig, cache_correctness, zap_addr2line, kernel and tool
  tests.
- `P1-02-A` (full filtered test step): 451/455 tests passed (3 skipped, 1 failed = the same ledger cell).
- main.zig tests: 285 passed; 3 skipped; 0 failed.
- `protocol`, `incremental`, `ir`, plus `vtable`, `CD-16`, `boxed`, `mangl` and the two hir matcher tests: section 2a.
- `zir`: matches no test name besides root.test_0 (test names do not carry the file name; recorded in the
  stale-symbols handoff too) — zir_builder tests are covered by `module-naming`, `stale-symbols`, `CD-16`.
- `CD-16` (after the B2 dedup): All 4 tests passed.

Zap suites at tip (Debug / ReleaseSafe):

| Suite | Debug | ReleaseSafe |
|---|---|---|
| module_naming_test (new) | 4/0 | 4/0 |
| protocol_test | 12/0 | 12/0 |
| protocol_box_header_test | 2/0 | 2/0 |
| protocol_box_value_init_test | 2/0 | 2/0 |
| impl_target_module_test (manifest) | 2/0 | 2/0 |
| concurrency/socket_stream_protocol_test (manifest) | 3/0 | 3/0 |
| pub_error_test | 18/0 | 18/0 |
| stage_test | CollectFailed (same on base) | CollectFailed |
| stream_test | CollectFailed (same on base) | CollectFailed |

tools/cache_correctness_test.zig (`ZAP_BINARY=<zap> zig test tools/cache_correctness_test.zig`): tip All 2 tests passed.
The new daemon step (a body edit of the dotted struct WITH fields `CacheBug.Box`, which re-emits the one module that
now holds its type and functions) is a guard: base also 2/2 (base re-emitted the separate dotted type module through
the bypass, so it was not observably red).

script_fixtures/run_manifest_daemon_identity_acceptance.sh: FAIL on tip and IDENTICALLY on base: 16 PASS, 2 FAIL —
"a daemon-served Debug build installs its own symbol table sidecar (the cache entry ... has no .zap-symbols sidecar)"
and "the watch rebuild installs its own symbol table sidecar". Pre-existing; not caused by this item (see defects).

### 2a. Full filtered test-step runs (`zig build test -Dtest-filter=<f> --summary all`, Debug, lane flags)
Each run is the whole test step with the module tests filtered: main.zig (285 pass, 3 skip), the kernel tests
(30 pass), cache_correctness, zap_addr2line and every tool test run unfiltered every time. The ledger cell
(`ledger_commit_set_gate_test ... anchored to the BRANCH TIP`) fails on every lane branch.

| Filter | Module tests | Build Summary | Failures besides the ledger cell |
|---|---|---|---|
| sidecar-names | (no failure reported) | 56/58 steps, 427/431 tests (3 skip, 1 fail) | none |
| P1-02-A | (no failure reported) | 56/58 steps, 451/455 tests (3 skip, 1 fail) | none |
| protocol | 60 pass, 3 skip, 2 fail (65) | 55/58 steps, 484/493 tests (6 skip, 3 fail) | 2x `test_child_process ... P0-07 task 474 child process runner rejects {forged protocol outcomes, trailing protocol and unclean exit}`: `error.TestNotFound` in `resolveExactIndex` — the known filter artifact (the cell re-runs a child test by exact name that the filter compiled out); unrelated |
| incremental | 69 pass (69) | 56/58 steps, 493/497 tests (3 skip, 1 fail) | none |
| ir (after 9b8df18e) | 556 pass, 1 fail (557) | 55/58 steps, 1106/1111 tests (3 skip, 2 fail) | `test_child_process ... clones configured cwd and environment`: `error.TestNotFound`, the same filter artifact (recorded for `ir` in the stale-symbols handoff too) |
| distinguishes no match (the two hir matcher tests) | 3 pass (3) | 55/58 steps, 426/431 tests (3 skip, 2 fail) | main.zig P4J2 (below) |
| vtable | 18 pass (18) | 55/58 steps, 445/450 tests (3 skip, 2 fail) | main.zig P4J2 (below) |
| CD-16 | 4 pass (4) | 55/58 steps, 427/432 tests (3 skip, 2 fail) | main.zig P4J2 (below) |
| boxed | 15 pass (15) | 55/58 steps, 438/443 tests (3 skip, 2 fail) | main.zig P4J2 (below) |
| mangl | 10 pass (10) | 55/58 steps, 433/438 tests (3 skip, 2 fail) | main.zig P4J2 (below) |

main.zig `P4J2: manifest daemon request reports requested progress setup failure` failed only in the runs where two
filter chains ran `zig build test` concurrently in this one worktree: the test writes fixed paths under the cwd's
`.zap-cache/daemon/` (identity 0xd5, pid 0x1237, `p4j2-progress-blocker-d5`), so the two runs collided and left
`p4j2-progress-blocker-d5` as a directory, after which even a lone run failed (`Error writing ...: error.IsDir`). With
that stale `.zap-cache` removed, the same main.zig test binary run alone: `285 passed; 3 skipped; 0 failed.` Not a
regression; a test-isolation finding (defect 8).

The first `ir` run did NOT compile the module tests: `src/hir.zig:12935: expected error union type, found 'bool'` — the
hir test "multi-segment struct matching distinguishes no match from OutOfMemory" still asserted the old allocating
dot-or-underscore qualifier matcher. Fixed in 9b8df18e; the `ir` row above is the re-run. (A filter compiles only the tests it
selects, so a stale test that no filter here selects is invisible to these runs. I grepped every test for the
APIs and name forms this item changes; the hir test was the only stale one found.)

## 3. B2 (38b19383)
`emitRuntimeReturningIf` deleted; the clone helper's two runtime branches call
`emitStatementIf(data_is_null, null_return_insts.items, true)` / `emitStatementIf(vtable_non_null,
vtable_return_insts.items, true)`. Pure dedup; filter `CD-16` 4/4.

## 4. Source names (3bf3d5e2)
`hir.FunctionGroup.source_name` = the origin group's source name on every monomorphizer-derived group
(`cloneGroupWithSubs`, which the `__mm_<model>` clones also go through; a derived group of a derived group keeps the
first origin). `IrBuilder.groupSourceName` reads it; the symbol packer packs the derived name (`groupNameText`), so no
symbol changes. Tests: `sidecar-names: a monomorphized specialization carries its generic group's source name` (ir;
red on base, see above) and `sidecar-names: a memory-model clone carries its origin group's source name`
(monomorphize; needs the new field, so no base run).

## 5. NOT done (deliberately) — needs its own item
- **receive_reset.zig `stripAritySuffix`** (brief item; critic N-f). This decoder feeds `nameDenotes`, the
  SOUNDNESS-CRITICAL superset predicate of the arena auto-reset proof (a missed reference is a use-after-free; the
  module doc condition 2). Replacing it changes which references the proof attributes to a function; doing that
  correctly needs an audit of every reference-name producer (`call_named`/`tail_call`/`try_call_named` names, the
  receive_reset unit fixtures that use bare `step`-style names) and a sound replacement (e.g. a shared inverse of
  `ir.qualifiedFunctionSymbol` next to the packer, used to compute each function's base forms). The brief did not flag
  the soundness dependency, so I left it unchanged rather than narrow the predicate. Route as its own item with that
  audit.
- **zap_symbol_table sidecar merge namespace (critic B1)** — routed to Lane C by the coordinator; untouched. Selection
  names are still the functions' module names, so B1's fix (decode the selected packed names) is unaffected.

## 6. New defects / findings
1. Composite type names are not tree-injective (pre-existing, type mangler, not module naming): `_` is both the
   composition separator and a legal source character, so `Tuple(Foo_Bar)` and `Tuple(Foo, Bar)` both mangle to
   `Tuple_Foo_Bar`; a bare protocol `Foo_Bar` and the instantiation `Foo(Bar)` share the family `Foo_Bar`; a source
   struct named like a specialization (`Option_i64`) shares the specialization's name; and `Tuple` nesting is
   ambiguous (`Triple(Tuple(), Tuple(), i64)` vs `Triple(Tuple(Tuple(), i64), ...)`). Only underscored or
   compiler-made names reach the first three. Fix direction: a composition syntax outside the source-name alphabet,
   or arity-delimited components.
2. A bare protocol with a parametric target (`impl ModuleNamingTest.Label for Box.Cell(value)`, also all one-part:
   `impl NamingLabel for NamingCell(value)`) is never boxed: `expected type 'zap_runtime.ProtocolBox', found
   'NamingCell_i64'` on base and tip. Dropped from the new suite (unrelated to naming).
3. hir `resolveGenericReturnType` matches its struct qualifier by LAST PART only (`std.mem.eql(last_part, mod_name)`),
   so a generic call qualified by a dotted struct (`Foo.Bar.f`) never substitutes its return type there. Not changed
   (not a `.`/`_` normalizer); should use `structNameMatchesCallQualifier`.
4. The manifest-daemon identity acceptance fails on base and tip (2 sidecar cases above): a daemon-served Debug build
   and a watch rebuild install a cache entry without its `.zap-symbols` sidecar.
5. `shouldEmitStruct`'s `__closure_` exemption (critic side observation, Lane C) never matches a closure's module
   name `____closure__N`; since this item it governs the closure's type declarations too (they now live in the same
   module), with no new exposure: a closure type change is a type-definition change, which takes the fresh-context path.
6. monomorphize `cloneGroupWithSubs` composes specialization names as `{struct_prefix}_{name}__{types}` (a bare `_`
   join of prefix and name; e.g. `Mapper_pick_first__i64`). These are group names packed into symbols, not module
   names; recorded, not changed.
7. Running the full filtered test step leaves `.zig-cache/` in the worktree root (std.testing.tmpDir) and, if the
   build runner is killed, orphaned cache-test runners keep spawning manifest daemons; both cleaned.
8. main.zig P4J2 daemon-request tests write FIXED paths under the cwd's `.zap-cache/daemon/`; two `zig build test`
   runs in one tree collide, and the collision leaves state that fails later lone runs (see 2a).
9. zir-test (not run, per the standing rule): the P0-08 symbol-equivalence cells compare a binary's full symbol table,
   raw `___anon_N` indices included, against baselines captured at P0-08. This item changes module names (vtable,
   vtable-instance, specialization and dotted type modules) and removes the junk namespace re-export modules; the
   baselines list no such symbols today, but the anon indices may move. Check them when zir-test is next run.

## 7. Next step
Land 38b19383, f9d4caf2, c54cbf62, 3bf3d5e2, 9b8df18e. The branch is built on e4b63ae7; the campaign tip has since
moved (3c88dd08), so it needs the orchestrator's update procedure before an ff-only landing. Ledger: stale-symbols items 3/4 close except the receive_reset
decoder (new item, soundness audit); sidecar-names B2 and N-b close; N-e and the `__mm_` gap close; N-c closes (one
module per struct). Findings 1-4 to the queue.
