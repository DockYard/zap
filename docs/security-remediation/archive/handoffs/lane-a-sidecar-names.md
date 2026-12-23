# Lane A handoff: sidecar-names (D1, D2) + CD-16b scope addition

Branch `lane-a-sidecar-names`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-ae3249b03174f1706`, base `d3cb2a03`
(`security/remediation-wave-4-p0-07-pattern-identity`). No fork change. No ledger edit.

| Commit | Program | Subject |
|---|---|---|
| 249d459a | D1 (stale-symbols follow-up, P1-02-A regression) | fix(symbols): the sidecar records a function's source struct, source name and arity |
| 7226e7a4 | D2 | fix(protocol): a concrete impl's vtable instance names the module its target's functions are emitted into |
| 891676a7 | CD-16b (coordinator scope addition) + critic items 4 (part), 5, 7 | fix(zir): vtable helpers build a ProtocolBox as the runtime box type and branch on runtime conditions at runtime |

Harness: zap built ReleaseSafe with the lane-common recipe into `tmp/lane-install`. Suites: `zap test
-Doptimize=<O> -Druntime-concurrency=on <suite>` with flags before the path (no `cache hit` in any log), private
HOME/XDG_CACHE_HOME. Fixture suites in manifest trees (copies of `src/`, `lib/`, `build.zap`, a `test/` holding only the
suite, its fixture dir and `test/test_runner.zap`), `ZAP_NO_MANIFEST_DAEMON=1`.

## 1. D1 (249d459a): the sidecar shows source names

- Cause: `ZirDriver.recordSymbolMapping` took the Zap name by stripping `__<arity>` off the PACKED local symbol
  (`Builder.stripAritySuffix`) and kept the packed struct prefix, so `Crasher.blow__up/0`, `Tool.Entry__Point`, and a
  `__try` variant or typed-clause entrypoint printed its whole suffix.
- Fix (identity, not decoding, for the function): `ir.Function.source_name` is the name of the HIR group the function
  lowers; the plain function, its typed-clause entrypoints and its `__try` variant all carry it. `IrBuilder.groupSourceName`
  is the one source (shared with `groupSymbolName`); `cloneFunction` clones it. The writer records `source_name`,
  `func.arity` and the struct's source name.
- Struct name: decoded, justified. At the writer the struct identity is only `Function.struct_name`, the packed prefix,
  which the IR builder derives only through `ast.structSymbolPrefix`; `ast.structSourceNameFromSymbolPrefix` is its exact,
  round-trip-tested inverse, and d3cb2a03 already decodes the same field the same way for incremental keys. That decode
  now lives once on `ir.Function.structSourceName`; compiler.zig's `frontendFunctionStructSourceName` calls it. A prefix
  the decoder rejects is an encoding regression, reported as the function's `EmitFailed` (with failure attribution). A
  second struct-name field would duplicate what the prefix already encodes injectively.
- `Builder.stripAritySuffix` and its test are deleted (no other caller). A function with an empty `source_name` (built
  outside the IR builder: test fixtures only) gets no sidecar entry, the existing "no Zap source identity" rule.
- Reds (before the fix, `zig build test -Dtest-filter='D1:'`, lane flags):
  - `ir` "D1: every function lowered from a group carries the group's source name": expected `blow_up`, found "".
  - `zir_builder` "D1: the symbol table records a function's source struct, source name and arity, not its packed
    symbols": expected `blow_up`, found `blow__up`.
  - `tools/zap_addr2line_test.zig` ReleaseFast and Debug: printed `Crasher.blow__up/0`.
- Green:
  - `ZAP_BINARY=tmp/lane-install/bin/zap zig test tools/zap_addr2line_test.zig` (D1 build): `All 3 tests passed.`; also
    passing inside every `zig build test` run below.
  - Both D1 unit tests OK in the `ir` filter run (direct listing of the module test binary: `301/553 ir.test.D1 ...OK`,
    `403/553 zir_builder.test.D1 ...OK`).
  - Crash trace (in-process printer, `zap run -Doptimize=Debug` of a crasher with `blow_up`/`deeper_still`): base
    `Crasher.deeper__still/0`, `Crasher.blow__up/0`; fixed `Crasher.deeper_still/0`, `Crasher.blow_up/0`.
  - `script_fixtures/run_script_mode_acceptance.sh`: PASS 4/4 (uncaught-raise case `** (runtime_error) uncaught from
    explode`, no `Kernel.do_` frame; trace shows `Thrower.explode/0`), with the D1 build and again with the final
    build (891676a7).
- The uncaught-raise fixture has no underscored name, so its trace looked the same before; the crasher above is the
  source-name evidence.

## 2. D2 (7226e7a4): a boxed dotted/underscored target's impl is found

- Cause: HIR splices an impl's groups onto its target struct, so the impl's methods are emitted under the target's packed
  prefix, the module the ZIR backend publishes them in (`ImplTargetModuleTest.Badge`, `Foo__Bar`; Step 3 names function
  modules by `struct_name` verbatim). A concrete-target vtable instance had no `impl_module`, and the backend imported
  the dot-sanitized target name, which is the struct's separate TYPE module (`ImplTargetModuleTest_Badge`, Step 3.5),
  with no functions. Not a fixture-file issue: any boxed value of a dotted or underscored target failed (reproduced with
  2- and 3-segment targets in a single file).
- Fix: both concrete-target producers (bare protocol 3.7.b, parametric-protocol 3.7.c) set `impl_module =
  structNameToPrefix(impl_entry.target_type)`, the same derivation the IR builder emits the spliced functions under; the
  backend imports `impl_module` verbatim (and the `ImplMod` alias). The applied-specialization arm keeps `null` (reached
  through the dot-sanitized target name). `implMethodReceiverConventionIsOwned` now finds concrete impls through
  `impl_module` (it never matched an underscored target's functions before).
- Reds:
  - `test/impl_target_module_test.zap` (new; fixtures `test/impl_target_module_test/{label,badge}.zap`), manifest,
    Debug, base binary: 1 compile error, `struct 'ImplTargetModuleTest_Badge' has no member named 'display__label__1'`.
  - `ir` "D2: a concrete impl's vtable instance names the module its target's functions are emitted into"
    (`zig build test -Dtest-filter='D2:'`): failed at `inst_def.impl_module orelse return error.TestUnexpectedResult`
    (null). Run summary: `425/430 tests passed (3 skipped, 2 failed)` = this + the ledger gate.
- Green: impl_target_module_test Debug 2/0, ReleaseSafe 2/0. socket_stream_protocol_test (manifest) Debug 3 tests 0
  failures (11 assertions), ReleaseSafe 3/0 (was 3 compile errors `Scripted` close__1/recv__3/send__3). Unit D2 OK
  (`223/553`).

## 3. CD-16b (891676a7, coordinator scope addition)

- Site 1, `emitVTableCloneHelper` (`share` calls `clone` under refcount/eager-free): returned an anonymous
  `.{ .data_ptr, .vtable }`. It was blocked EARLIER by a second defect: both its tests (`box.data_ptr == null` via
  `cond_return`, `box.vtable` via `cond_branch_with_bodies`) emit `block_inline` + `condbr_inline`, which Sema rejects for
  a runtime condition ("unable to resolve comptime value / inline loop condition must be comptime-known"). Both are now
  runtime `emit_if_else_bodies` branches with a noreturn then-body (`emitRuntimeReturningIf`).
- Site 2, `emitVTableGlueExpr` `reuse_receiver_cell` (bare or inside the `array_init_anon` tuple): anonymous box.
- Fix: `emitProtocolBoxValue(data_ptr, vtable)` builds every such box as a typed init of `emitProtocolBoxTypeRef`, which
  now reaches the type through `emitZapRuntimeField("ProtocolBox")`; `emitZeroedProtocolBox` uses it (its duplicate init
  code is gone).
- Reds, `test/protocol_box_value_init_test.zap` (new, single file, Debug):
  - base: 2 compile errors: `ProtocolBoxValueInitLabelVTable: unable to resolve comptime value (inline loop condition
    must be comptime-known)` and `..._VTable_for_ProtocolBoxValueInitCountdown: expected type 'zap_runtime.ProtocolBox',
    found '...__vtable_adapter__ProtocolBoxValueInitCountdown__advance__1__struct_33841'`.
  - with the branches fixed and the anonymous inits left: `expected type 'zap_runtime.ProtocolBox', found
    'ProtocolBoxValueInitLabelVTable.clone__struct_32678'` and the advance adapter's `..._struct_33842`.
- Green: Debug 2/0, ReleaseSafe 2/0. Unit pins "CD-16b: the clone helper builds its box as the runtime box type and
  branches at runtime" and "CD-16b: a reused receiver cell is re-wrapped as the runtime box type" OK (written with the
  fix; not run red separately: the Zap reds above are the reds).

## 4. Critic follow-ups (critic-cd16 non-blocking 1, 2, 4, 5, 7)

- 1: done (section 3).
- 2: NOT done. Checking the header init's TYPE needs a ZIR inspection accessor the fork does not export (only tag, int,
  int-type: `zir_builder_get_inst_tag/_int/_int_type`); a struct_init type-operand + field_val-name accessor is a fork
  C-ABI change plus a private libzap_compiler.a build. The CD-16 test now counts through the shared test helpers
  (`zirInstructionTagCountForTest`). The Zap suite protocol_box_header_test pins the type end to end.
- 4: `findMonomorphizedImplFor` DELETED with its test: it split the packed call name at the first `__` and expected the
  pre-injective `<Target>_<func>__` local-name layout; a packed local symbol doubles every source underscore, so a single
  `_` occurs only before an operator word or inside `__local_N`/`__clause_N`, and no packed name can start with
  `<Target>_<func>__`: it always returned null. The two ir.zig comments that claimed it resolves vtable slots are
  corrected. The "root-level impl function" branch (call_named, `is_cross_struct and target_struct == null`) is NOT
  changed, listed: it is reached by every unresolved call from a struct (and by a struct calling a top-level function);
  replacing it with a located failure changes how an unresolved call fails, and Zig's lazy analysis means a currently
  passing suite may hold an unanalyzed function with such a call, so it needs a full-suite run to land safely.
- 5: done (`impl_local_symbol` doc: packed `display__label__1`, `List__next____i64__1`).
- 7: done (`staticAddressOf` skips only on FileNotFound/OperationUnsupported/AccessDenied/PermissionDenied/InvalidExe).

## 5. Verify

| Check | Result |
|---|---|
| `zig build test -Dtest-filter=ir` | 1102/1107 passed, 3 skipped, 2 failed: ledger gate (every lane branch) + `test_child_process` "P0-07 task 474 child process runner clones configured cwd and environment" (filter artifact: the parent's name contains "ir" (environment), its child "...configured context child" does not, so the filtered binary has no child: TestNotFound) |
| `zig build test -Dtest-filter=symbol` (covers `stale-symbols`) | 466/470 passed, 3 skipped, 1 failed (ledger gate) |
| `zig build test -Dtest-filter=addr2line` | 428/432 passed, 3 skipped, 1 failed (ledger gate) |
| `zir` | covered by `ir` (substring) |
| tools/zap_addr2line_test.zig | 3/3 (direct and in every run above) |
| run_script_mode_acceptance.sh | PASS 4/4 (final build) |
| socket_stream_protocol_test (manifest) | Debug 3/0, ReleaseSafe 3/0 |
| impl_target_module_test (manifest, new) | Debug 2/0, ReleaseSafe 2/0 |
| protocol_box_value_init_test (new) | Debug 2/0, ReleaseSafe 2/0 |
| protocol_test | Debug 12/0, ReleaseSafe 12/0 |
| protocol_box_header_test | Debug 2/0, ReleaseSafe 2/0 |
| pub_error_test | Debug 18/0, ReleaseSafe 18/0 |

## 6. P0-01 CP1a reds against this build (lane-c-p001-cp1a 41af0282, 525b75d8, ce3091eb; not landed)

Zest suites (manifest trees, Debug, `ZAP_NO_MANIFEST_DAEMON=1`; the two concurrency suites' tree adds
`test/concurrency/raise_policy_helper.zap` to the scratch build.zap paths):

| Suite | Result now | Errors | vs lane-a-cd16 handoff |
|---|---|---|---|
| raise_cleanup_test, `-Dmemory=Memory.Tracking -Druntime-concurrency=off` | 4 compile errors | 3x `RaiseCleanupTest: expected type 'i64', found 'anyerror!i64'`; 1x `comptime_int depends on runtime control flow` | same |
| raise_cleanup_test, ARC, concurrency on | same 4 | same | same |
| raise_control_flow_test | 3 compile errors | 1x `anyerror!i64` mismatch; 2x `comptime_int` | same |
| raise_protocol_dispatch_test | 1 compile error | `RaiseDispatchActionVTable_for_RaiseDispatchDenying: expected type 'i64', found 'anyerror!i64'` (the CP4 protocol-slot raise join, the spec's reason) | same |

Proof runner (`P0_01_SEED_COUNT=2 script_fixtures/run_process_raise_proof.sh -Doptimize=Debug`, in a tree with this
branch's src/lib and the 525b75d8 fixtures), exit 1, identical to the lane-a-cd16 table:

| Case | Now | Reason |
|---|---|---|
| S-ROOT1 on/off | PASS 8/8 | |
| S-ROOT2 | PASS 3/3 | |
| S-OFF1 | PASS 6/6 | |
| S-SEAL1a | FAIL 3 | spec's reason: `Kernel.recoverable_raise(e)` compiles and exits 0 (CP3/CP6) |
| S-SEAL1b | FAIL 2, PASS 1 | spec's reason: rejected only by codegen (`zap_runtime has no member named 'RaiseTransport'`) (CP6, Q4) |
| S-SEAL1c | FAIL 4 | spec's reason: the role claim compiles and runs (CP6, Q3) |
| S-BLK1 | FAIL 2, PASS 2 | spec's reason: no located front-end diagnostic (CP6, Q7) |
| S-INC1 | FAIL 4, PASS 3 | NOT the spec's reason: the pure callee does not build (`comptime_int` in `IncrementalRaise.Callee`, lane C D1) |
| S-SEED | FAIL 10 lines (unseeded + 6 seeded runs + 3 per-core summaries) | spec's reason: child A's raise takes the image to exit 1 (CP2 K3/K4) |

The S-SEED trace also shows an unsymbolized frame `___ZapScriptMain.____fnref__eta__2__a__entry__local_936__0` (an
eta-expanded fn reference in the script root struct) next to a symbolized `SeedHost.a_entry/0`: see N-i.

C6 guard (`zig test tools/raise_transport_name_guard_test.zig` in a tree with this branch's src): RED for the spec's
reason, 268 forbidden sites (293 at lane-a-cd16, 257 at 5cf3ec87).

## SPINE REQUESTS

None (this lane owns the spine for this item).

## New defects / findings

- N-a: the fork's `zir_builder_emit_cond_return` emits `block_inline` + `condbr_inline` although its doc says "a bare
  condbr ... matches AstGen"; any runtime condition fails in Sema. Its only remaining Zap use is the IR `.cond_return`
  lowering (zir_builder `.cond_return` arm), which no IR builder path produces today (arc_ownership only copies existing
  ones). Fix in the fork (bare condbr) or route `.cond_return` through `emitRuntimeReturningIf`.
- N-b: boxed parametric-target instances (3.7.d) take `impl_module` from the monomorphizer's
  `locateGroupDefiningStruct`, which names the defining struct by its underscore-joined name (`Stage_Map`), while the
  specialized methods are emitted under the packed prefix (`Stage.Map`): the D2 failure for any namespaced defining
  struct (Stage.*, Stream.*). Not verifiable now (stage/stream/framer suites are blocked earlier: CollectFailed, CD-03).
  The applied-specialization arm (parametric target of a bare protocol) likewise reaches methods through the sanitized
  `<MangledTarget>`. Fix: derive both from `StructName.symbolPrefix` once those suites can run.
- N-c: a dotted or underscored struct has two modules since P1-02-A: the type module (dot-sanitized source name, Step
  3.5) and the functions module (packed prefix, Step 3). The sanitized type-module name is not injective (`Foo.Bar` and
  `Foo_Bar` both become `Foo_Bar`): a latent collision. The memory's "one standalone sanitized module" design is no longer
  what the backend does.
- N-d: under the concurrency gate the root process's entry frame prints `script.zap_root_process_main`: the sidecar keys
  it as `zap_root_process_main` (no module), the linker symbol is module-qualified, so `main/1` is not symbolized.
- N-e: a monomorphized specialization's sidecar name is its specialization name (`Enum_map__i64`) under the calling
  struct (unchanged from before P1-02-A); a true source identity would need the HIR group to carry its generic's name.
- N-f: `receive_reset.zig` has its own `stripAritySuffix` hand-decoder (strip at the last `__`), wrong for `__try`,
  `__clause_N` and `__local_N` local symbols; not examined further.
- N-g: building the uncaught-raise script prints `error: argument 1 expects callable 'fn() -> Nil', got 'Function'`
  (lib/process.zap:252, lib/callable.zap) yet the build succeeds and runs: an error diagnostic that does not fail the
  build.
- N-h: critic item 2 (section 4) needs a fork inspection accessor.
- N-i: a frame of a function in the script root struct (`__ZapScriptMain`, packed `____ZapScriptMain`) printed its raw
  linker name with three leading underscores (`___ZapScriptMain.____fnref__eta__...`) where the sidecar key has four,
  so it was not symbolized; suspect the leading-underscore (Mach-O) normalization in the printer's lookup for names that
  themselves begin with `_`. Not compared against the base binary; not examined further.

## Next step

Land 249d459a, 7226e7a4, 891676a7. Ledger: D1 closes (addr2line cells green; red tests above); D2 closes
(socket_stream_protocol_test green); CD-16b recorded as a new CD closed by 891676a7 with the two Zap reds; critic items
2 and the root-level call_named branch (item 4 part) stay open as listed. Route N-b with the stage/stream unblocking, N-a
to whoever next touches the fork's C-ABI.
