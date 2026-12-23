# Lane C handoff: p102a-res3 (+ zap-run critic follow-up)

Lane: lane-c. Items: `p102a-res3` (P1-02-A residuals, second critic follow-up,
protocol/type claim) and, per the coordinator, the zap-run critic follow-up.
Branch `lane-c-p102a-res3`, based on campaign tip `0de46aa2`.
Worktree: `/Users/bcardarella/projects/zap/.claude/worktrees/agent-a39c84c1d45892239`.
No spine files touched.

## Commits (landing order)

1. `18e9122f` fix(collector): protocols and types share one type-level name claim (P1-02-A N8, residual follow-up)
   - src/scope.zig, src/collector.zig, src/desugar.zig, src/ast.zig, src/ast_data.zig
2. `cf16ef48` fix(script): fail closed on an unresolved executable root; Error-override helpers land in the impl (zap-run critic follow-up)
   - src/main.zig, src/desugar.zig, src/collector.zig, script_fixtures/script_mode_for_in_main.zap

## Item 1: p102a-res3

### Blocking N8: protocols and types share one type-level name claim
- `ScopeGraph.typeLevelNameOwner(name)` is the one ownership authority for the
  type-level namespace. It reads `type_name_to_id` and a new
  `protocol_name_to_id`; the two maps are disjoint because their only writers,
  `registerType` and the new `registerProtocol`, both refuse a name it reports
  as owned. `TypeClaim`/`ProtocolClaim` = `TypeLevelNameClaim(Id)`, whose
  `already_defined` payload is a `TypeLevelNameOwner` (`.type` / `.protocol`).
  `typeLevelNameOwnerSpan` gives the "first defined here" span.
  `type_name_to_id` was kept (not folded into one map) because spine tests
  (types.zig:16676) write it directly.
- `collectProtocol` claims the protocol's canonical dotted name
  (`StructName.internDotted`) through `registerProtocol`; the linear
  protocol-only scan is gone.
- Diagnostics: "type 'X' is already defined as a protocol" /
  "protocol 'X' is already defined as a type", each with "first defined here".
- Question (c), function-only struct sharing a protocol's name: NOT allowed.
  Probe (`zap run`, lane binary built before the struct/protocol check, so
  base behaviour on this path): with
  `pub protocol Describe` + function-only `pub struct Describe { pub fn shout }`,
  `Describe.shout("hello")` was routed as protocol dispatch ("first argument to
  protocol `Describe` does not satisfy `Describe`"): a protocol owns the
  `Name.fn(...)` call namespace (monomorphize `isProtocolCall` keys on the
  struct name), so the struct's functions are silently unreachable. Unlike a
  union (owns no call namespace; `lib/option.zap` union + function-only struct
  still composes, test kept), a protocol cannot share a name with a struct of
  any shape. `collectStruct` refuses a struct whose name a protocol owns
  ("struct 'X' is already defined as a protocol", before any mutation);
  `collectProtocol` refuses a name any registered struct has ("protocol 'X' is
  already defined as a struct").
- End to end: `pub union Error { First Second }` in a script now reports
  "type 'Error' is already defined as a protocol" with a note at
  lib/error.zap:49:1 (before: accepted, hijacking every `:: Error`).
- Confirmed no protocol in lib/, test/ or examples/ shares a name with a type
  or struct (protocols: Arithmetic BoundedTally Callable Comparator
  Concatenable Emitter EmptyListStage Enumerable Error Membership
  Memory.Manager MultiParamStage ProbeStage ReflectionProtocol Socket.Stream
  Stage Stringable Updatable Weaver; only `Stage.*` dotted structs matched a
  prefix grep, which are different names).
- scope.zig doc comments now say exactly what is claimed (no "every kind of
  type" overstatement); the collector comments likewise.

### Non-blocking items
- Finding 3: `desugarFunctionDecl` copies the whole declaration (kept
  `name_expr`; `origin` still kept).
- Finding 5: claim-first is not possible without a placeholder scope id: the
  type entry (and the protocol entry) records the declaration's OWN scope,
  and a scope id exists only once the scope is appended. Comments at
  collectStruct / collectProtocol now say this, and that a refused claim
  leaves one inert scope (no node-scope mapping, no registry or type entry).
  The struct-name and protocol/struct namespace checks still run before any
  mutation. Note: collectProtocol's old protocol-only scan ran before scope
  creation; a refused duplicate protocol now leaves one inert scope too.
- Finding 6: "struct already defined" and "protocol already defined" carry
  the "first defined here" note (shared `addErrorWithFirstDefinition`).
- Finding 7: a dotted nested struct name is rejected: "nested struct 'Foo.Bar'
  cannot have a dotted name: ...". Qualification stays SPINE REQUEST 3.
- `ast.anonymous_function_name_prefix` added; collector.zig, desugar.zig
  (uniquify) and ast_data.zig (`decoded_... = prefix ++ "quoted_"`) use it.

### Red / green (item 1)
Unit tests ran through a focused build file (build.zig with every
`test_step.dependOn` except `run_mod_tests` [and later `run_main_tests`]
neutralized; same `-D` flags and lane caches). Command shape:
`zig build --build-file <wt>/lane_module_build.zig test --summary all -Dtest-filter=<f> -Dzap-compiler-lib=... -Dllvm-lib-path=... -Dzig-fork-root=... -Dzig-lib-dir=... --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache`
- Red 1 (scope API absent): compile errors `no field or member function named
  'registerProtocol' in 'scope.ScopeGraph'`.
- Red 2 (scope implemented, collector/desugar not), filter `P1-02-A`:
  `15/22 tests passed (7 failed)`: the 5 N8 collector tests, residual 7
  (expected 1, found 0), residual 3 (`name_expr` expected atom, found null).
- Red 3 (function-only struct vs protocol + struct-message tests), filter
  `P1-02-A N8`: `6/10 passed (4 failed)`.
- Green, filter `P1-02-A`: `24/24 tests passed`.
- Full module run (no filter) after item 1: `3232/3301 passed (68 skipped,
  1 failed)`; the failure was the load-sensitive timing budget
  `types.test.P0-07 task 474 canonical integer domain is linear...` (36.8 s vs
  30 s, load average ~25 from other lanes; TypeStore-only, untouched by this
  item). It passed in the final full run below.
- Probe: protocol+function-only struct -> "protocol 'Describe' is already
  defined as a struct" (note at the struct).

### Zap suites (lane binary, item 1 build, `-D` flags before the path)
- protocol_test 12/0, union_test 34/0, struct_test 53/0,
  for_comprehension_test 11/0, empty_list_inference_test 9/0,
  concurrency/payload_union_test 7/0.
- Manifest mode (scoped tree: build.zap, zap.lock, lib/, src/, test/ with
  test_runner.zap + suite + siblings, `ZAP_NO_MANIFEST_DAEMON=1`):
  multi_struct_test 3/0, bounded_type_variable_test 15/0, server/core_test
  5/0, server/use_test 6/0, concurrency/socket_server_protocol_test 2/0.
- Pre-existing failures, same shape as recorded baselines:
  framer_test (8 compile errors incl. malformed ZIR in
  `Enumerable_StringVTable` %10 / `Stage_..._ErrorVTable` %19; recorded in
  lane-c-cd03.md), concurrency/socket_stream_protocol_test (manifest; the 5
  compile errors `ProtocolBoxVTableHeader` vs `Socket_StreamVTable_for_*` +
  missing `close__1`/`recv__3`/`send__3`; recorded with a baseline check in
  lane-b-p105f-ipv6.md).

### SPINE REQUESTS (item 1)
1. types.zig `registerUserTypes` (~:8229-8320): delete the union/struct
   co-naming code; after the single claim it cannot run.
2. scope.zig `TypeEntry.declaration_span` (lane-owned file, but the fixtures
   are spine): make it required (drop the `= .{ .start = 0, .end = 0 }`
   default) and pass a span in every directly built entry in types.zig /
   hir.zig / ir.zig / ctfe.zig tests (scope.zig:2059 fixture already passes
   one). I did not drop the default here because that breaks spine-file
   test fixtures.
3. hir.zig: the `else 0` branch the critic named is unreachable; remove it.
4. `__anon_fn_` spelling: switch parser.zig:3590
   (`"__anon_fn_{d}"` -> `ast.anonymous_function_name_prefix ++ "{d}"`) and
   types.zig:9383 (`startsWith(..., "__anon_fn_")` ->
   `ast.anonymous_function_name_prefix`) to the new constant. Once the parser
   sets `origin = .compiler_generated` on anonymous functions, the spelling
   check in collector `anonymousFunctionOrigin` can go.
5. (Already queued) SPINE REQUEST 3 from the earlier round: qualify nested and
   struct-local type names as `Outer.Inner`. Now more pressing: the shared
   claim also makes a nested `type Foo` collide with a top-level protocol
   `Foo`.

## Item 2: zap-run critic follow-up

1. BLOCKING finding 1 (desugar): fixed, but NOT the way the critic proposed.
   With the helper moved into the generated struct (critic's fix), the probe
   `pub error E { pub fn message(e :: E) -> String { String.join(for v <- [1, 2] { Integer.to_string(v) }, ",") } }`
   + `IO.puts(Error.message(%E{}))` failed: "I cannot find a function named
   `__for_0/1`" — impl methods are collected into the impl's own scope (child
   of prelude, collector `collectImpl`), so the bare `__for_N` call does not
   resolve against the struct. The impl is the override's container: the
   overrides are now desugared inside their own helper container and their
   helpers become private functions of the generated impl. Probe then prints
   `1,2`, exit 0. Struct/impl order in `out` unchanged (struct first).
   Unit test: exactly one compiler-generated private `__for_` function in the
   impl, none in the struct or top level. Red: the helper was dropped
   (struct-placement version of the test failed `expected 1, found 0`).
2. BLOCKING finding 2 (main.zig): `resolveRootEntry(alloc, program,
   root_spec, root_origin_path, kind)`. For `.bin` an unresolved root renders
   `error: root `App.mian/1` (declared in /project/build.zap) names no
   function: no compiled function has its entry symbol `App__mian__1``
   and returns `error.RootEntryUnresolved` (added to
   `isUserDiagnosedCompileError`, so no ICE wrapper). Watch path maps it to
   `error.FrontendError`. `rootSpecOriginPath`: the script under `zap run`
   (the `script_mode` source unit), else `<project_root>/build.zap`. No line
   or column: the manifest CTFE does not retain the root's span.
   Library manifests: none exist in lib/, test/ or examples/; every manifest
   must name a root (discoverManifestSources), but a `.lib`/`.obj` build
   emits no program entry and an exported function need not have one IR
   instance (e.g. an uncalled generic), so for `.lib`/`.obj` an unresolved
   root stays non-fatal (entry unset), as before.
   Unit tests: unknown function (`App.mian/1`) and unknown struct
   (`Ghost.main/1`) both fail closed; red = compile error (old 3-arg
   signature), green below.
3. Finding 3 (no third encoder): matching on `ir.Function.struct_name` +
   `local_name` does not remove the duplicate — `struct_name` is the encoded
   prefix and `local_name` is `{mangleSymbolForZig(fn)}__{arity}`, so main.zig
   would still encode both halves. Not done. SPINE REQUEST (Lane A queue):
   export from ir.zig
   `pub fn qualifiedFunctionSymbol(allocator, struct_prefix: ?[]const u8, function_name: []const u8, arity: usize) ![]const u8`
   returning `{struct_prefix}__{mangleSymbolForZig(function_name)}__{arity}`
   (or `{mangled}__{arity}` when the prefix is null), used by
   `groupSymbolName`/`groupLocalSymbolName`, `resolveQualifiedCall`, and then
   main.zig `rootEntryIrSymbol` becomes:
   `zap.ir.qualifiedFunctionSymbol(alloc, try zap.ast.structSymbolPrefix(alloc, struct_segments), function_name, arity)`
   (arity parsed from the spec; `null` prefix for a spec with no struct
   path). `IrBuilder.structNameToPrefix` / `HirBuilder.structNameToString`
   should call `ast.structSymbolPrefix`.
4. Finding 4 (collector): a struct name segment ending in `_` is rejected
   ("struct name segment 'Alpha_' ends with an underscore: ..."); inner
   underscores stay legal (`Delta_Epsilon` accepted). Nothing in lib/, test/
   or examples/ declares a struct, union, protocol or error with any `_` in
   its name. Red: `expected 2, found 0`; green below.
5. Finding 6: `script_mode_for_in_main.zap`'s comment now says it guards the
   hoisted-main/struct-desugar path and does not pin the top-level or
   `pub error` helper placement. `run_script_mode_acceptance.sh` should fail
   on any unexpected stderr `error:` line once Lane A's queue item 1 (the
   `fn() -> Nil` vs `Function` residual diagnostic on every `zap run`) lands;
   not changed now (it would fail on every run today).

### Red / green (item 2)
- Red, filter `zap-run critic` (module + main tests): main.zig compile errors
  `expected 3 argument(s), found 5` at both new call sites; module tests
  `1/3 passed (2 failed)` (collector critic 4, desugar critic 1).
- Green, filter `zap-run critic`: `9/9 steps succeeded; 265/268 tests passed
  (3 skipped)` (main.zig 262 pass / 3 skip — the known addr2line skips; module
  3/3).
- FINAL full unit run, no filter, module + main.zig, at cf16ef48's tree:
  `Build Summary: 9/9 steps succeeded; 3497/3568 tests passed (71 skipped)`
  (module 3235 pass / 68 skip; main.zig 262 pass / 3 skip).
- Script mode (`ZAP=<lane zap> script_fixtures/run_script_mode_acceptance.sh`,
  fresh script cache): 3/3 PASS.
- Suites with the item-2 binary: for_comprehension_test 11/0, protocol_test
  12/0. pub_error_test and rescue_literal_arms_test fail with the recorded
  pre-existing CD-16 / CD-03 errors (`ErrorVTable_for_*` vs
  `ProtocolBoxVTableHeader`, `Kernel` has no `abort_recoverable_raise__0`;
  rescue also the CD-03 malformed-ZIR "control reaches the end" report) —
  see lane-c-cd-triage.md rows for both suites.

## New defects found
1. A `for` inside a user-written impl method (not a `pub error`) is likely
   still broken: `desugarTopItem` does not desugar impl functions (critic 7)
   and the compiler.zig impl desugar keeps only `top_items[0]`. Not probed.
   The impl-as-container fix here is the shape that path would need.
2. Pre-existing ledger gate: `ledger_commit_set_gate_test` fails on this
   branch ("the ACTIVE commit set is anchored to the BRANCH TIP") under the
   full `zig build test` (seen in red run 1); orchestrator ledger state.

## Next step
Land `18e9122f`, `cf16ef48`. Spine: SPINE REQUESTS 1-4 above, the
`qualifiedFunctionSymbol` export, and the queued nested-name qualification.
