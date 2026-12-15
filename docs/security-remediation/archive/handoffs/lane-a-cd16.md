# Lane A handoff: CD-16 (typed protocol-box vtable header) + stale-symbols follow-ups

Branch `lane-a-cd16`, worktree
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a64b516e11535274d`, base `1d7c5384`
(tip of lane-a-stale-symbols). No fork change. No ledger edit.

| Commit | Program | Subject |
|---|---|---|
| a0c95dc4 | stale-symbols follow-up (coordinator priority 1) | fix(ctfe): attribute-evaluation fixtures name IR functions by the packed symbol |
| c6b988b7 | stale-symbols critic B1, N1, N3, N4; silent-nil critic (a), (b) | fix(symbols): addr2line looks up the packed symbol and fails when it is absent; delete impl_function_name; packer-compare the bare-name fallback |
| a08b0431 | CD-16 | fix(zir): protocol vtable instances build __box_header__ as zap_runtime.ProtocolBoxVTableHeader |
| 29bd0257 | CD-16 fallout (script fixture) + critic N5 | test(script-mode): the uncaught-raise case expects the kind-atom crash header and no Kernel raise frame |

Harness: zap built ReleaseSafe with the lane-common recipe into `tmp/lane-install`. Suites: `zap test -Doptimize=<O>
-Druntime-concurrency=on <suite>` with flags before the path, private HOME and XDG_CACHE_HOME per run, fresh cache per run.
Fixture suites ran in manifest trees (copy of `src/`, `lib/`, `build.zap` and a `test/` holding only the suite).

## 1. CTFE regression (a0c95dc4)

- Cause: `resolveCalleeName` (1d7c5384) packs callees through `ir.qualifiedFunctionSymbol`, the same encoding the IR builder
  gives every function, and `Interpreter.function_by_name` is keyed on `func.name`. Four fixtures still named their callee
  `Foo__compute` (old form, no arity), which only the deleted resolver produced. The constant call was NotComputable, and
  attribute evaluation maps NotComputable to "not folded", so the attribute was silently left alone (`expected 1, found 0`)
  and the P4J2 failing attribute never raised its division-by-zero diagnostic (`expected error.IrFailed, found void`).
- Fix: the fixtures name `Foo__compute__0` (ctfe "call expression", "failing attribute records attribute context", compiler
  `makeP4J2CtfeFailingAttributeFixture`) and `Foo__compute__1` ("call expression with computed args"). Assertions unchanged.
- Red: the coordinator's full run at the campaign tip (5 failures listed in the request).
- Green: the full module test binary at the branch tip (see section 5): every `evaluateComputedAttributes`, `P4J2`,
  `constant-call`, `ctfe` and `stale-symbols` test passes.

## 2. Stale-symbols critic (c6b988b7)

- B1, done. `tools/zap_addr2line_test.zig` looks up `Crasher.blow__up__0` (a named constant whose doc cites
  `ir.qualifiedFunctionSymbol`). `staticAddressOf` returns null only when `nm` cannot be spawned (callers skip with "nm
  unavailable"); a failing `nm` is `error.NmFailed` and an absent symbol is `error.SymbolAbsent`, each printing what `nm`
  said. The false comment is gone.
  - Red (B1 was a silent skip, not a failure): a crasher built by the CD-16 zap lists `_Crasher.blow__up__0` and
    `_Crasher.deeper__0` in `nm`; there is no `Crasher.blow_up__0`, so the old lookup returned null and both cases would
    have skipped "nm unavailable".
  - After: the cases no longer skip; they fail on a real defect (D1 below).
- N1, done. `ProtocolVTableInstanceMethod.impl_function_name` is deleted (field, three builders, clone, false doc, four
  test assertions). Its only consumer, the vtable-instance cache-identity comparison in compiler.zig, now compares
  `impl_local_symbol` (the symbol the adapter actually calls; the comparison's own comment asks that a renamed
  monomorphized impl method invalidate).
- N3, done.
  - `findFunctionByLocalName`: the base-name fallback (strip at the last `__`) is replaced by a packer comparison: the bare
    name packed at the function's arity must equal its `local_name`. New test "stale-symbols: a bare call name finds an
    imported function by its packed local symbol" (`begin_test` -> `begin__test__0`). Red: see section 6.
  - The call_named "strip at the first `__`" fallback (for impl functions compiled at the root) is deleted: HIR splices
    every impl's groups onto its target struct, so no impl function is root-level. Suites below are unaffected.
- N4, done: `enclosingStructIrPrefix` doc describes the packed prefix.
- N5, done in 29bd0257: the uncaught-raise script case refutes `Kernel.do_`.
- N2, NOT done (ledger it): `findManifestFunction` (builder.zig ~1572) matches `manifest` by suffix and takes the first
  struct with a `manifest/1`, not the root's. Fix: derive the root's symbol through `structFunctionSymbol`. Predates
  stale-symbols.
- Silent-nil (a), done: the compileForCtfe comment and the builder S2 test comment state the real reason
  (`collectAllFromUnits` already hands that pass a desugared program; the refresh keeps impl entries on the same
  generation).
- Silent-nil (b), done: `HirBuilder.containerStructNameForScope` is the one "struct scope, else impl target" lookup;
  `currentStructName` and `functionEmitsErrorUnion` both use it.
- Silent-nil (c), NOT done (ledger it, route to P0-05): `updateImplDeclsInProgram` (compiler.zig ~7145) refreshes every
  impl entry whose protocol name and target match, ignoring `protocol_type_args`, so `impl P(i64) for T` and
  `impl P(String) for T` both end up holding the second declaration. This is P0-05 threat T11 ("staged refresh rebinds every
  entry whose protocol and target names match"); the fix needs impl identity (P0-05 `ImplEntry.header`/ImplKey) or a
  structural TypeExpr equality that does not exist today, so it is not contained.

## 3. CD-16 (a08b0431)

- Cause: the `<Protocol>VTable` struct declares `__box_header__: zap_runtime.ProtocolBoxVTableHeader`, but
  `emitVTableInstanceConst` built the slot value with `zir_builder_emit_struct_init_anon`. Since Zig 0.14 an anonymous
  struct literal has its own struct type, which does not coerce to a named struct, so Sema rejected every instance:
  `ErrorVTable_for_<E>.zig: expected type 'zap_runtime.ProtocolBoxVTableHeader', found '..._struct_N'`.
- Fix: the header initializer is `zir_builder_emit_struct_init_typed` with type `zap_runtime.ProtocolBoxVTableHeader`.
  The new `emitProtocolBoxVTableHeaderType` is the one source of that type for the vtable declaration's slot and every
  instance initializer. No fork change was needed; no Zap names are hardcoded. P0-05 extends this typed init with the v2
  identity fields (a typed init is what makes added fields checkable; the anonymous one could not have carried them).
- Reds (both shown failing before the fix):
  - `zir_builder` "CD-16: a vtable instance builds its box header as the runtime header type": emits the instance
    constant on a fresh driver and walks the instruction tags (`zir_builder_get_inst_tag`): no `struct_init_anon`, two
    typed `struct_init`. Red: `expected 0, found 1` (filter `CD-16`, 1 pass 1 fail = this cell + root). Green in the
    full run.
  - `test/protocol_box_header_test.zap`: a boxed user protocol (`display_label`, underscored) and a `pub error` boxed as
    `Error`, dispatched through their vtables, no raise. Red: 2 compilation errors, both the header mismatch
    (`ErrorVTable_for_ProtocolBoxHeaderFault`, `ProtocolBoxHeaderLabelVTable_for_ProtocolBoxHeaderBadge`). Green: Debug 2/0,
    ReleaseSafe 2/0.

## 4. Suites after CD-16 (tip binary, Debug and ReleaseSafe)

| Suite | Debug | ReleaseSafe | Before |
|---|---|---|---|
| protocol_box_header_test (new) | 2/0 | 2/0 | CD-16 |
| pub_error_test | 18/0 | 18/0 | CD-16 |
| case_literal_raise_arms_test | 4/0 | 4/0 | CD-16 |
| rescue_literal_arms_test | 21/0 | 21/0 | CD-16 |
| tls_test | 23/0 | 23/0 | CD-16 |
| protocol_test | 12/0 | 12/0 | green |
| script_mode acceptance (`run_script_mode_acceptance.sh`) | 4/4 PASS | n/a | uncaught-raise case did not build |
| tools/zap_addr2line_test.zig (in the full run) | 1 pass, 2 fail | n/a | did not build (CD-16) |
| socket_stream_protocol_test (manifest) | 3 compile errors | same | CD-16 |
| closure_test (single file) | CollectFailed | same | same at base (stale-symbols handoff) |
| test/zap boxed-Callable suites (closure_boxed, closure_boxed_inline, closure_noncap_boxed, combinator_boxed, boxed_param, closure_container_return), single file | "I cannot find a type named `Zap.<Helper>`" | same | not run before |
| same suites in a manifest tree (suites + their `test/zap` helpers, helpers added to the scratch build.zap paths) | CollectFailed, no diagnostic (daemon off); also with closure_boxed_test + closure_factory alone | same | not run before |
| test/zap/protocol_box_composite_test (single file) | 3 compile errors | same | not run before |
| test/zap/parametric_multiparam_protocol_box_test (single file) | CollectFailed | same | not run before |

Next errors:
- script-mode uncaught raise: the program now builds and aborts with exit 1 and `** (runtime_error) uncaught from explode`.
  The fixture expected `** (RuntimeError) ...`, written while the script could not build. The runtime matches the documented
  format (lib/error.zap: `** (argument_error) ...`), so 29bd0257 corrects the expectation.
- zap_addr2line: the ReleaseFast and Debug cases now fail on D1 (`Crasher.blow__up/0` printed where
  `Crasher.blow_up/0` is expected). The no-sidecar case passes.
- protocol_box_composite_test: `Emitter_i64VTable.zig` and `Weaver_String_i64VTable.zig` (vtable DECLARATION modules):
  `malformed ZIR: an operand references instruction %10 (extended tuple_decl), which is not in scope`, plus `unable to
  resolve comptime value` (D4). CD-16 changed only how the declaration's header slot type is reached (the same import +
  field_val instructions through the new helper), so this is not from CD-16; it was not measured on the base binary.
- Boxed-Callable manifest: CollectFailed with no diagnostic even with `ZAP_NO_MANIFEST_DAEMON=1` (D5). The stale-symbols
  handoff saw closure_test fail CollectFailed identically on base and new; this manifest was not measured on the base.
- socket_stream_protocol_test: `Socket_StreamVTable_for_Concurrency_SocketStreamProtocolTest_Scripted: struct
  'Concurrency_SocketStreamProtocolTest_Scripted' has no member named 'close__1' / 'recv__3' / 'send__3'` (D2). The same
  three errors appear with a zap built from a0c95dc4 plus the CD-16 change alone, so c6b988b7 did not cause them.

## 5. Unit tests

Full `zig build test --summary all -Doptimize=Debug` (lane -D flags, `--prefix tmp/lane-install-test`) at a08b0431:
`Build Summary: 54/58 steps succeeded (3 failed); 4564/4644 tests passed (76 skipped, 4 failed)`. The four failures:
1. `ledger_commit_set_gate_test` "the ACTIVE commit set is anchored to the BRANCH TIP": fails on every lane branch.
2. `types` "P0-07 task 474 canonical integer domain is linear and stable in a fresh image": a 30 s wall-clock budget
   (64.7 s in the run, 30.5 s in a direct re-run, both on a host running 3-4 other builds and suites). Load, not a regression: a third direct run of the same module
   test binary once this lane's other jobs had finished passed it, `3264 passed; 68 skipped; 0 failed.`
3. and 4. `zap_addr2line` ReleaseFast and Debug cases: D1.

Module tests (src/root.zig): 3263 pass, 68 skip, 1 fail (the timing cell) in the run; 3264/68/0 in the quiet direct re-run. main.zig tests: 270 pass, 3 skip.
Kernel tests: 450/1 skip (Debug), 447/4 skip (ReleaseFast). The filtered names the brief and the coordinator asked for are
all inside that module binary; a direct run of it (`tmp/lane-cache-test/o/<hash>/test`) lists each test by name: every
`ctfe.*`, `evaluateComputedAttributes`, `P4J2`, `constant-call`, `stale-symbols`, `CD-16`, `protocol`, `vtable`,
`zir_builder.*` and `ir.*` test reads OK (the only skips among them are "exact child" cells their parent test re-runs).
Named: `zir_builder CD-16 ...` OK; `compiler P4J2: whole-program CTFE attribute errors fail IR phase` OK; `compiler P4J2:
per-struct CTFE attribute semantic failure remains IR failure` OK; `ctfe evaluateComputedAttributes: call expression` /
`failing attribute records attribute context` / `call expression with computed args` OK.

## 6. N3 red

A tree at the branch tip with only the old base-name fallback restored in `findFunctionByLocalName` (separate cache),
`zig build test -Dtest-filter='stale-symbols: a bare call'`: `run test 1 pass, 1 fail (2 total)`, failing at
`findFunctionByLocalName("begin_test")) orelse return error.TestUnexpectedResult`. Green at the tip (full run).

## 7. P0-01 CP1a reds against this build (lane-c-p001-cp1a 41af0282, 525b75d8, ce3091eb; not landed)

Zest suites (manifest trees, Debug, `ZAP_NO_MANIFEST_DAEMON=1`):

| Suite | Result now | Errors now | Fails for the spec's reason? |
|---|---|---|---|
| raise_cleanup_test, Tracking + concurrency off | 4 compile errors (was 11) | 3x `RaiseCleanupTest: expected type 'i64', found 'anyerror!i64'`; 1x `comptime_int depends on runtime control flow` (lane C D1) | No: still compile-blocked. CD-16, the abort symbol and the CD-03 malformed-ZIR errors are gone |
| raise_cleanup_test, ARC | same 4 | same | No |
| raise_control_flow_test | 3 compile errors (was 7) | 1x `anyerror!i64` mismatch; 2x comptime_int | No |
| raise_protocol_dispatch_test | 1 compile error (was 5) | `RaiseDispatchActionVTable_for_RaiseDispatchDenying: expected type 'i64', found 'anyerror!i64'` | YES: lane C names this as the real C8 base failure (CP4 protocol-slot raise join) |

Proof runner (`P0_01_SEED_COUNT=2 script_fixtures/run_process_raise_proof.sh -Doptimize=Debug`), exit 1:

| Case | Now | Reason |
|---|---|---|
| S-ROOT1 on/off | PASS 8/8 | was blocked by CD-16 + abort symbol; the root report, exit 1, raising frame, nothing-after all hold today |
| S-ROOT2 | PASS 3/3 | non-zero exit, child raise reported, root does not survive |
| S-OFF1 | PASS 6/6 | incl. "unhandled-raise header identical under both gates" (was blocked) |
| S-SEAL1a | FAIL 3 | YES: `Kernel.recoverable_raise(e)` compiles and exits 0 (CP3/CP6) |
| S-SEAL1b | FAIL 2, PASS 1 | YES: rejected only by codegen (`zap_runtime has no member named 'RaiseTransport'`), no compiler-only diagnostic (CP6, Q4) |
| S-SEAL1c | FAIL 4 | YES: the role claim compiles and runs (CP6, Q3) |
| S-BLK1 | FAIL 2, PASS 2 | YES: the raising blocking entry now builds, runs and aborts at runtime; no located front-end diagnostic (CP6, Q7) |
| S-INC1 | FAIL 4, PASS 3 | No: the pure callee does not build: lane C D1 `comptime_int` in `IncrementalRaise.Callee` |
| S-SEED | FAIL 9 | YES: P7 builds and runs; child A's raise (`** (seed_yielding_error) A's message, produced after yielding`) takes the image to exit 1 under every core count and seed, where survival (exit 0) is expected (CP2 K3/K4) |

C6 guard (`zig test tools/raise_transport_name_guard_test.zig` in a tree with this branch's src): RED for the spec's reason,
293 forbidden sites (lane C counted 257 at 5cf3ec87; the stale-symbols packer spelling adds `recoverable__raise` sites).
Error matrix and bench not re-run (bench base re-capture for scenarios b..f is now possible: the raising target compiles).

## SPINE REQUESTS

None (the brief gave this lane the spine; the spine edits are in the commits above).

## New defects

- D1 (high, user-visible): the `.zap-symbols` sidecar records a function's Zap name by stripping `__<arity>` from the
  PACKED local symbol (`ZirDriver.recordSymbolMapping` -> `Builder.stripAritySuffix`), so every underscored or operator
  name is shown packed: `zap addr2line` and the in-process crash trace print `Crasher.blow__up/0`, `Atom.to__string/1`,
  `Kernel.do__raise/1`, where the source name is `blow_up`. A regression of P1-02-A's injective encoding. Fix: carry the
  source function name on `ir.Function` (or decode with the packer's inverse) and record that. It is the red for
  `tools/zap_addr2line_test.zig` now.
- D2: an impl declared in a fixture file for a dotted target (`pub impl Socket.Stream for
  Concurrency.SocketStreamProtocolTest.Scripted`) is not published into the target struct module: the vtable adapters
  reference `close__1`, `recv__3`, `send__3` on `Concurrency_SocketStreamProtocolTest_Scripted`, which has no such members.
  Blocks socket_stream_protocol_test. Present without c6b988b7.
- D3: `test/zap/*` suites that use a sibling helper (`Zap.ClosureFactory` in `test/zap/closure_factory.zap`) cannot run in
  single-file mode ("I cannot find a type named `Zap.ClosureFactory`"), and the repo build.zap's test paths
  (`test/**/*_test.zap`, `test/**/*_test/*.zap`) do not include such helpers either.
- D4: vtable declaration modules for parametric protocol instantiations (`Emitter_i64VTable`,
  `Weaver_String_i64VTable`) reference a `tuple_decl` instruction outside its body: malformed ZIR (CD-03 family shape).
  Blocks test/zap/protocol_box_composite_test.
- D5: CollectFailed with no diagnostic for the boxed-Callable test/zap suites in manifest mode and for
  test/zap/parametric_multiparam_protocol_box_test in single-file mode. A silent internal failure: it should at least name
  what failed to collect.

## Next step

Land a0c95dc4, c6b988b7, a08b0431, 29bd0257. Ledger: CD-16 closes with the two reds above; the addr2line cells move from
"expected red, owner CD-16" to "expected red, owner D1"; the script-mode uncaught-raise case is green. Route D1 (sidecar
names) ahead of anything that reads crash traces; D2 to whoever owns dotted impl targets; N2 and silent-nil (c) to the
ledger (c under P0-05 T11).
