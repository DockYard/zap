# Lane C, item cd03: CD-03, the fork rejects malformed ZIR instead of panicking in Sema

Lane `lane-c`, item `cd03`. Fork work only. No Zap source was changed.

- Fork branch: `lane-c-cd03` in `~/projects/zig`, based on `0981a00ef4`
  (tip of `security/remediation-wave-4-p0-07-zir-inspection`).
- Commits:
  - `a5e3e50012` test(zir-api): CD-03 malformed ZIR reds -- three Sema panic signatures
  - `a8aebe2927` fix(sema): CD-03 malformed ZIR is a compile error, not a Sema panic
- Files: `src/zir_api.zig` (3 tests + 3 test helpers), `src/Sema.zig`.
- The worktree `~/projects/zig-worktrees/lane-c-cd03` was removed; the branch is kept.

## ARCHIVE REBUILD REQUIRED

Zap only picks this up after the shared `~/projects/zig/zig-out/lib/libzap_compiler.a`
is rebuilt from a fork tree that contains `a8aebe2927`. The orchestrator must do that
when it lands the branch. The archive recipe was verified on this branch (into a
private prefix, since deleted):

```
zig build lib --search-prefix /Users/bcardarella/projects/zig-bootstrap/out/host \
  -Dstatic-llvm -Doptimize=ReleaseSafe -Dversion-string=0.16.0 \
  --prefix <prefix> --cache-dir <cache> --global-cache-dir <gcache>     # exit 0, 429,686,556-byte archive
```

## Current panic sites (re-derived at Zap c55ff197 against the shared archive)

All four suites exited 134 within about 20 s, with the line numbers recorded in the
ledger (the shared archive's Sema matches `0981a00ef4`):

| Suite | Panic | Path |
|---|---|---|
| framer_test | `attempt to use null value`, Sema.zig:2050 `resolveInst` | resolveTypeOrPoison:2115 -> resolveType:2122 -> zirFunc:8536 -> analyzeBodyInner:1833 (block_inline) -> resolveInlineBody -> type_resolution.zig:249 resolveStructLayout <- analyzeNavType <- zirDeclRef |
| socket_stream_test | same as framer | ... resolveStructLayout <- ensureLayoutResolved <- ptrCastFull:21485 (inside a runtime condbr) |
| test/zap/result_output_stage_test | same as framer | ... <- analyzeNavType <- zirDeclRef |
| rescue_literal_arms_test | `index out of bounds: index 5, len 5`, Sema.zig:1153 `analyzeBodyInner` | analyzeBodyRuntimeBreak:1034 <- zirCondbr:17709 (the ELSE body) in a nested block/condbr chain |

Signature 2 (zirParam / resolveInlineBody) no longer has a live suite witness: its
baseline suites (closure_test, stream_test) stop earlier with CollectFailed (CD-19).
It still has its own fork red below.

## Reds (one per signature), commit a5e3e50012

All in `src/zir_api.zig`, built through the builder API:

1. `CD-03 a function type whose return type is not yet analyzed is a compile error`:
   struct field `slot` typed `*const fn() T`, where `T` is a tuple_decl emitted
   untracked and tracked into the field's type body only AFTER the function-pointer
   type. This is the exact shape Zap's vtable emitter produces (see SPINE REQUEST 1).
   A comptime `@offsetOf(Slots, "slot")` forces the layout.
2. `CD-03 a function type whose parameter type is not yet analyzed is a compile error`:
   same, with the tuple as the parameter type.
3. `CD-03 a runtime branch body that falls off its end is a compile error`:
   `fn pick(flag: bool) void { if (flag) {} else { 7 } }` where the else body is
   declared noreturn (`addIfElseWithBodies(..., else_is_noreturn = true)`) but its only
   instruction is an `int`.

Each requires the update to fail AND an error message containing the named fragments
(`malformed ZIR`, the referenced instruction's tag, and `not in scope` / `control
reaches the end of a 1-instruction body` + `(int)`).

Red command (from the fork worktree, own caches):

```
~/projects/zig/zig-out/bin/zig build test-unit -Dtest-filter='CD-03' \
  --search-prefix /Users/bcardarella/projects/zig-bootstrap/out/host -Dstatic-llvm \
  -Dversion-string=0.16.0 --cache-dir <wt>/tmp-cd03/cache --global-cache-dir <wt>/tmp-cd03/gcache --summary all
```

Red result at `a5e3e50012`: `run test 9 pass, 3 crash (12 total)`, exit 1. The three
crashes are exactly the ledger signatures:
- red 1: `panic: attempt to use null value` at Sema.zig:2050 resolveInst <- resolveTypeOrPoison:2115 <- resolveType:2122 <- zirFunc:8536 <- analyzeBodyInner:1833 <- analyzeInlineBody <- resolveInlineBody:1105 <- resolveStructLayout.
- red 2: `panic: attempt to use null value` at Sema.zig:2050 resolveInst <- analyzeInlineBody:1092 <- resolveInlineBody:1105 <- zirParam:9238 <- analyzeBodyInner:1625 <- analyzeBodyInner:1833 <- ... resolveStructLayout.
- red 3: `panic: index out of bounds: index 1, len 1` at Sema.zig:1153 analyzeBodyInner <- analyzeBodyRuntimeBreak <- zirCondbr:17709.

(The 9 passing tests are other unit tests the filter matches; they pass in both runs.)

## Fix, commit a8aebe2927 (src/Sema.zig only)

- `resolveInst(sema, block, ref)` now returns `CompileError!Air.Inst.Ref`. On a miss
  it fails with `malformed ZIR: an operand references instruction %N (<tag>), which is
  not in scope: it is not an earlier instruction of the body being analyzed or of a
  body enclosing it` (or `... but the ZIR has only N instructions` for an index past
  the end). All 254 call sites take `try` and pass their block;
  `resolveInstAllowNone`, `zirInplaceArithResultTy` and `genericPoisonReason` became
  fallible. Six `_ = block;` discards became uses and were removed.
- `InstMap.contains` is range-checked, so a key outside the map's window is absent
  rather than an out-of-bounds read or an unsigned underflow (both were panic paths
  for the same malformed reference).
- `analyzeBodyInner`:
  - control reaching `i == body.len` fails with `malformed ZIR: control reaches the
    end of a N-instruction body whose last instruction, %M (<tag>), is not noreturn;
    every body must end in a noreturn instruction`;
  - before sizing the instruction map, an empty body (which asserted in
    `mem.minMax`) and a body entry naming an instruction past the end of the ZIR are
    compile errors. The latter replaces the earlier "ZAP DIAGNOSTIC GUARD"
    `std.debug.panic`, which was the same class.
- Location: `block.nodeOffset(.zero)` (the declaration being analyzed). For Zap this
  renders as `<Struct>.zig:1:1`, which names the generated struct.

### Why Sema and not the C-ABI boundary

Whether a reference is in scope depends on Sema's analysis order (inline and comptime
bodies, param type bodies, generic instantiation, comptime-break unwinding), and
whether a body falls off its end depends on whether its last call returns, which only
Sema knows (signature 3 is a `call` the frontend believes is noreturn). A builder-side
verifier would have to re-model both and would still miss the second. The Sema checks
are complete by construction at the one place every reference and every body passes
through. They encode no Zap names or policy.

## Green

- `zig build test-unit -Dtest-filter='CD-03'` (same flags): `Build Summary: 4/4 steps
  succeeded; 12/12 tests passed`, `run test 12 pass (12 total)`, exit 0.
- Existing tests for the touched files: unfiltered `zig build test-unit` (all compiler
  source unit tests, including every zir_api / zir_builder / P0-07 / P0-08 test):
  `Build Summary: 4/4 steps succeeded; 275/276 tests passed (1 skipped)`, exit 0,
  12 min. (Its log has a `failed command:` line for the `run test w` step; that is
  the known stderr-noise pattern on a passing step, and the summary and exit code are
  0 failures.)
- Not run: `zig build test-behavior` / the fork's whole `zig build test`, per the brief.

### Zap suites with the new archive (zap c55ff197 rebuilt against the private archive)

Fresh HOME/XDG cache, `ZAP_ZIG_LIB_DIR=<fork wt>/lib`, single-file mode, `-Doptimize=Debug`:

| Suite | Before (shared archive) | After (this branch) |
|---|---|---|
| rescue_literal_arms_test | exit 134 (panic) | exit 1, 5 compile errors, including `RescueLiteralArmsTest.zig:1:1: error: malformed ZIR: control reaches the end of a 5-instruction body whose last instruction, %2867 (call), is not noreturn` |
| socket_stream_test | exit 134 | exit 1, 1 compile error: `Enumerable_i64VTable.zig:1:1: error: malformed ZIR: an operand references instruction %10 (extended), which is not in scope ...` |
| framer_test | exit 134 | exit 1, 8 compile errors, including the same malformed-ZIR error in `Enumerable_StringVTable` (%10) and `Stage_String_Result_String_Framer_ErrorVTable` (%19) |
| test/zap/result_output_stage_test | exit 134 | exit 1, 8 compile errors, including the same in `Enumerable_i64VTable` (%10) and `Stage_i64_Result_i64_StringVTable` (%19) |
| catch_basin_test | 19 tests, 0 failures | 19 tests, 0 failures (regression check) |
| guard_test | 44/0 | 44 tests, 0 failures |
| pattern_matching_test | 145/0 | 145 tests, 0 failures |

The other errors in those suites are not CD-03 and were already there behind the
panic: `ErrorVTable_for_*` header mismatch and missing `Kernel.abort_recoverable_raise__0`
(P0-01/CD-16) in rescue_literal_arms_test; `List(u32)` vs `List(Result_...)` type
mismatches and `struct field '1' has conflicting types` in framer_test and
result_output_stage_test (looks like the known empty-list `[]` mis-inference).

## SPINE REQUEST 1: vtable slot function types track their tuple types too late (framer, socket_stream, result_output_stage)

Construct: a protocol vtable declaration (`emitProtocolVTableDeclaration`, src/zir_builder.zig)
for a protocol method whose parameter or return type is a tuple (here `Enumerable`
and `Stage` vtables, e.g. a `{T, ...}` or Result-shaped return). The `%N (extended)`
the fork names is the tuple_decl.

Mechanism: `emitVTableSlotFnPtrType` (src/zir_builder.zig ~2966) resolves param and
return types through `emitVTableTypeRef` -> `emitImportedTypeRef` ->
`mapTupleElementType`, which emits each tuple with `zir_builder_emit_tuple_decl_untracked`
and queues its index in `pending_ret_ty_untracked`. Then it calls
`zir_builder_emit_func_ptr_type` (which places the type's `block_inline` in the field
body at once) and only AFTER that calls `trackPendingUntrackedIntoActiveBody()`. So the
field type body is `[..., block_inline(fn type -> %tuple), %tuple]`: the function type
names the tuple before Sema has analyzed it. It also does not clear
`pending_ret_ty_untracked` on entry, so a stale index left by an earlier emission could
be tracked into this body.

Required change (in `emitVTableSlotFnPtrType`): clear `pending_ret_ty_untracked` on
entry, resolve all param and return type refs, call
`trackPendingUntrackedIntoActiveBody()` BEFORE `zir_builder_emit_func_ptr_type`, then
emit the fn-ptr type. `emitFuncPtrTypeRef` (closure types, ~1757) uses the same
untracked tuple path through `emitClosureSignatureTypeRef`; it should get the same
ordering check. Guard: a Zest suite whose protocol method returns a tuple and is
dispatched through the vtable (socket_stream_test already covers it once the error
clears).

## SPINE REQUEST 2: a rescue arm marked noreturn ends in a call that returns (rescue_literal_arms_test)

Construct: a multi-arm `try ... rescue` (catch basin) in `RescueLiteralArmsTest`. The
failing body is the ELSE body of a runtime `condbr` nested in the arm chain: 5
instructions ending in `%2867 (call)`.

Mechanism: `emitIfExpr` (src/zir_builder.zig ~11762) treats a branch as noreturn when
the IR sets `then_is_noreturn` / `else_is_noreturn` ("a rescue arm whose body ends in
a `Never`-returning re-raise `do_raise`"), and then omits the trailing `break`. But
the ZIR call that ends the arm does not have a `noreturn` result in Sema, so control
falls off the body. The callee is probably the re-raise / `abort_recoverable_raise`
path, which in the same compile is also missing (`Kernel` has no member
`abort_recoverable_raise__0`). That is CD-16 territory and should be checked first.

Required change: the IR's `*_is_noreturn` flag for a rescue arm must be true only when
the arm's last emitted ZIR instruction is noreturn in Sema (a call whose callee's
return type is `noreturn`, or `ret` / `unreachable` / `break`). Either make the
re-raise callee's Zig return type `noreturn`, or, when it is not, keep the trailing
break (or emit an explicit `unreachable` after the call where the IR proves the call
never returns). Do not hide it on the fork side.

## New defects found (not fixed)

1. Fork test harness: a `ZirContext` with no struct registered leaves module-root
   files with an undefined `sub_file_path`. The back-fill lives only in `addStructImpl`
   (src/zir_api.zig ~2851). Resolving the panic handler for a runtime safety check then
   segfaults at 0xaaaa... in `Zcu.File.fullyQualifiedNameLen` via `zirImport` /
   `ensureFilePopulated`. Red 3 hit this first; it registers a trivial struct
   (`stageTrustedStructSource(ctx, "cd03_support", ...)`), the same thing the existing
   callback test does. Zap always registers structs, so this is test-harness reachable
   only. Owner: whoever owns zir_api context setup.
2. After a malformed-ZIR error on a vtable struct, Zap also gets a second error in the
   same generated file: `unable to resolve comptime value` / `note: inline loop
   condition must be comptime-known`. It goes away with SPINE REQUEST 1. I did not
   establish whether this cascade is normal Zig behavior for a failed field type
   (another unit's inline loop over the struct's fields) or a gap. Recorded only.
3. Other malformed-ZIR asserts remain in Sema and were left as they are because no
   suite hits them: `assert(zir_ref != .none)` in resolveInst, `.value_placeholder =>
   unreachable` in analyzeBodyInner, and the duplicate-field-name assert in
   resolveStructLayout ("AstGen validated this for us"). They are the same class and
   would need their own reds if a frontend ever reaches them.

## Ledger facts (for the orchestrator)

- CD-03: status `planned` -> `implemented` (critic owed). All three signatures have a
  red -> green fork test: red `a5e3e50012`, fix `a8aebe2927`, branch `lane-c-cd03`.
- `current_shape`: framer_test, socket_stream_test, result_output_stage_test and
  rescue_literal_arms_test exited 134 at Zap c55ff197 with the shared archive. With
  this fork fix they exit 1 with located `malformed ZIR` compile errors (table above).
- Archive rebuild needed before Zap sees it.
- Frontend root causes are open as SPINE REQUEST 1 (vtable tuple tracking order) and
  SPINE REQUEST 2 (rescue arm noreturn flag vs. a returning call).

## Cleanup

The fork worktree, the Zap scratch worktree (`tmp/scratch/cd03-zap`, detached at
c55ff197), and every cache, prefix, archive and install were deleted. No background
process from this lane is left running.
