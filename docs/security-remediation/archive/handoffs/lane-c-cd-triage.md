# Lane C, item cd-triage: CD-01, CD-02, CD-06, CD-08, CD-09

Lane: `lane-c`. Item: `cd-triage`. Branch `lane-c-cd-triage`, based on the
campaign tip `6e7c913d` (security/remediation-wave-4-p0-07-pattern-identity,
CS-53 recorded; CS-54 is NOT in this tree). Worktree:
`/Users/bcardarella/projects/zap/.claude/worktrees/agent-a66ce16723a61483e`.

No spine file was edited. No compiler source was edited. The only tracked
changes are four new Zest suites and this handoff.

## Summary

| Program | Verdict | Fixing commit(s) | Guard |
|---|---|---|---|
| CD-01 | FIXED (mechanism removed) | `5d02bff2` (positional lookup), `417587a0` (name lookup); `b946753d` routes extraction through `binaryBindingLocal` | `test/pattern_binary_multi_arm_size_{case,head}_test.zap` 5/0 + 5/0 |
| CD-02 | FIXED | `b946753d` (prepare/reuse read plan) | `test/pattern_binary_utf8_pin_{case,head}_test.zap` 7/0 + 7/0 |
| CD-06 | RE-CATALOGUED: 2 pass, 11 fail (3 changed shape), closure_test needs manifest mode | `ba6f79ad` (guard_test), `0b444864` (catch_basin_test) | existing suites |
| CD-08 | FIXED, critic still owed | `87497ef2` (red `8c842e51`) | existing `test/pattern_matching_test.zap` 145/0 |
| CD-09 | FIXED, critic still owed | `729ee2d0` (red `2b5e1376`) | existing `test/pattern_matching_test.zap` 145/0 |

## How everything was built and run

Build (one build, ReleaseSafe, from this worktree at `6e7c913d`):

```
~/projects/zig/zig-out/bin/zig build -Doptimize=ReleaseSafe \
  -Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a \
  -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib \
  -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib \
  --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache \
  --prefix <wt>/tmp/lane-install install          # exit 0
```

Single suite (one zap process at a time from this lane):

```
cd <wt> && HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache \
  ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib \
  timeout 2400 <wt>/tmp/lane-install/bin/zap test test/<suite>.zap -Doptimize=Debug
```

HARNESS FINDING (affects every lane): the lane-common recipe WITHOUT
`ZAP_ZIG_LIB_DIR` fails every suite when HOME is inside the worktree. zap
extracts its embedded Zig lib to `$HOME/.cache/zap/zig-lib`, which is then
inside the project tree, and the build dies with
`error: sub-compilation of compiler_rt failed` plus thirteen
`note: import of file outside module path` lines naming
`tmp/lane-home/.cache/zap/zig-lib/std/*.zig` (exit 1, Z9102). The first
attempt at `test/pattern_binary_multi_arm_size_{case,head}_test.zap` failed
this way. Setting `ZAP_ZIG_LIB_DIR` to the fork's lib (the same tree the
binary was built with via `-Dzig-lib-dir`) avoids the extraction and every
run below used it. Whether zap should refuse or relocate an extraction under
the project root is not decided here; it is recorded, not fixed.

Scoped manifest mode (CD-06 replays): a tree holding `build.zap`, `zap.lock`,
`lib/`, and a `test/` with only `test_runner.zap`, the suite, and its
siblings; `zap test -Doptimize=Debug` with no path, `ZAP_LIB_DIR=<tree>/lib`,
same HOME/XDG/ZAP_ZIG_LIB_DIR. Daemons whose cwd was the tree were killed
after each run.

## CD-01: binary size and extraction lookups scoped to the arm

VERDICT: FIXED. Both lookups the entry describes are gone, and the multi-arm
shapes it asked for compile and decide correctly in case and head position.

Evidence that the mechanism is gone:
- The positional lookup in `emitBinarySegmentExtractions`
  (`binding.kind == .binary_element and binding.element_index == seg_idx`,
  scanning every arm) was deleted by `5d02bff2` (2026-08-16, "preserve binary
  row continuations"; `git log -S 'element_index == ' -- src/ir.zig` names it
  as the last commit to touch the string). It was replaced by
  `resolver.localForBinding(binding.binding_id)` on the segment's own
  `fresh_bind`.
- The name lookup `BinarySizeResolver.resolve(var_name: ast.StringId)` and
  `findBinaryVarLocal` were deleted by `417587a0` (2026-08-17, "preserve
  binary size provenance through codec"). `size(name)` now carries a
  `BinaryMatchSizeVariable` with the collector-issued `binding_id`, and both
  the size slice and `emitBinaryPinChecks`' size-reference collection call
  `localForBinding(variable.binding_id)`.
- `b946753d` (2026-08-21) routes extraction through `binaryBindingLocal`,
  which fails closed with a located refusal when the identity has no local.
- What remains at `src/ir.zig` `BinarySizeResolver.localForBinding`
  `.case_arms` still loops over every arm, but it matches the unique
  `BindingId`, so it cannot select another arm's local;
  `recordBinaryBindingLocal` returns `error.ConflictingPatternBindingStorage`
  if one identity were ever mapped to two locals.

Guard tests (committed in `defa6823`):
- `test/pattern_binary_multi_arm_size_case_test.zap`: 5 tests, 0 failures,
  9 assertions.
- `test/pattern_binary_multi_arm_size_head_test.zap`: 5 tests, 0 failures,
  9 assertions.

Both cover the same spelling (`length` in both arms) and different spellings
(`first_length` / `second_length`). The later arm's length sits at byte 1,
the earlier arm's at byte 0, so the old cross-arm lookup gives a different
answer on every assertion: `"\x09\x02AB"` would be rejected (reads 9), and
`"\x03\x01ABC"` would be ACCEPTED as `"ABC"` (reads 3) where the correct
answer is `"no match"`. That second assertion also answers the entry's open
memory-safety question for the current tree: the wrong-length read was an
in-bounds wrong frame, and it no longer happens.

Not done: a red run against a pre-`5d02bff2` compiler. That compiler cannot
be linked against the shared fork archive without rebuilding the fork, which
this lane must not do. The tests' discriminating power is argued from the
inputs above, not measured.

Ledger facts: the defect is gone and guards are committed. Suggested status
is `planned` -> `critic-review`, because no critic has read the guards. It
should not go to `verified` until a reading critic over the two test files
signs off. Then close it citing `5d02bff2` + `417587a0` (+ `b946753d`).
`verification_state` should record that the two observed symptoms (an
EmitFailed at `bin_slice`, and the fork null-unwrap tracked as CD-03) no
longer occur for these shapes.

## CD-02: pinned or repeated utf8 segment refused as discarded

VERDICT: FIXED. Pinned and repeated utf8 segments compile and decide
correctly in case and head position, followed by further segments.

Evidence:
- Before `b946753d`, `lowerBinarySegment`'s `.utf8` arm refused whenever
  `binding_local` was null, in every pass (`git show b946753d^:src/ir.zig`,
  line ~11093).
- `b946753d` (2026-08-21, "preserve binary match proof identity") split utf8
  lowering into a `.prepare` (condition) pass and a `.reuse` (body) pass.
  `git log -S takePreparedUtf8 -- src/ir.zig` names only `b946753d`. The
  refusal now fires only in `.prepare` when no local is supplied, and
  `emitBinaryPinChecks` supplies one for `.lexical_pin` and `.repeated_bind`.
  The body pass takes the prepared decode, checks it is for the same site and
  identity (`BinaryUtf8ReadPlanMismatch` otherwise), and advances by its
  width. It no longer refuses.

Guard tests (committed in `defa6823`):
- `test/pattern_binary_utf8_pin_case_test.zap`: 7 tests, 0 failures,
  18 assertions.
- `test/pattern_binary_utf8_pin_head_test.zap`: 7 tests, 0 failures,
  18 assertions.

They cover 1-, 2-, 3- and 4-byte code points, a mismatching pin, an invalid
and an empty input, a fixed-width `u8` read after the pinned code point at
its runtime offset, a repeated pair of equal and unequal code points
(including unequal widths), and the bound code point in the body.

Negative (genuine discard still refused): see "CD-02 negative" below.

Ledger facts: the defect is gone and guards are committed. Suggested status
is `planned` -> `critic-review`, closing on a reading critic over the two
test files, citing `b946753d`. The entry's `next_action` ("correct the
refusal text so it only fires for a genuine discard") is already met: the
refusal now lives only in the `.prepare` pass and fires only when no local
is supplied, which is a genuine discard (see "CD-02 negative").

New observation (not CD-02, not fixed): a utf8 binding has no TypeId. In
`src/types.zig` `resolveBinarySegmentBindingType` returns a type only for
`.integer` segments. So `case data { <<codepoint::utf8>> -> codepoint; _ -> 0 }`
in a `-> u64` function fails with "this function returns the wrong type ...
expected `u64`, got `i64`", while the same shape over `<<word::u64>>`
compiles and passes 1/0. Repro: `tmp/probe/probe_a_test.zap` (text below).
The guard test sidesteps it with `_ -> (0 :: u64)`. Suggested owner: whoever
owns binary-pattern typing; it is not an identity defect.

```
pub struct ProbeATest {
  use Zest.Case

  describe("probe") {
    test("utf8 codepoint with bare literal fallback") {
      assert(single_codepoint("\xC3\xA9") == (233 :: u64))
    }
  }

  fn single_codepoint(data :: String) -> u64 {
    case data {
      <<codepoint::utf8>> -> codepoint
      _ -> 0
    }
  }
}
```

## CD-08: case guard resolved a parameter against the scrutinee numbering

VERDICT: FIXED. A critic review is STILL OWED.

Evidence:
- Red committed first at `8c842e51` (four assertions in
  `test/pattern_matching_test.zap`), fix at `87497ef2` (HIR
  `ExprKind.scrutinee_get` split from `param_get`), describe block renamed
  from the retired "R2-F8" label at `d2f86ca9`.
- At `6e7c913d` `test/pattern_matching_test.zap` runs 145 tests, 0 failures,
  154 assertions; the CD-08 describe block ("a case guard reads its
  parameter, not the scrutinee (P0-07 CD-08)") is among them.
- Source check at the tip: `lowerExpr`'s `.param_get` arm reads only
  `current_param_locals` or emits `param_get`; `.scrutinee_get` resolves only
  through `active_scrutinee_map` and fails with `error.UnresolvedScrutinee` on
  a miss. `git log -L` over `lowerGuardExpr` shows `729ee2d0` as the last
  change; it publishes the map and delegates to `lowerExpr` with no per-kind
  arm.
- The later guard rewrites (CS-40, CS-44) did not open a second guard path:
  `lowerGuardExpr` has exactly two callers (the two `.guard` decision
  nodes), and every function-head refinement reaches them, because
  multi-clause dispatch puts `clause.refinement` into the decision-tree
  `PatternRow.guard`, and every flat dispatcher (`canUnionDispatch`,
  `canOptionalDispatch`, the integer switch, etc.) returns null/false on
  `clause.refinement != null`.

Critic status: the ledger's P0-07 `critic.iterations` has 19 entries. Only
iteration 2 (CS-05) names CD-08, as the discovery context for R2-F4.
Iteration 3 (CS-23, reviewed `60443055`, after CS-06/CS-07) attacked
"guarded union-switch prongs" and source `==`, and its R3-F1 (erased-union
equality) was a sibling of CD-09 that closed in CS-25. But it returned
`changes_requested` and adjudicated neither CD-08 nor CD-09. No iteration
approves CS-06. So the entry cannot move to `verified` yet. Next step: one
focused, read-only security critic over the `scrutinee_get` / `param_get`
split and `lowerGuardExpr` delegation at the current tip, which this triage
found intact. Also still owed: the retired "R2-F8" label in commit
`87497ef2`'s message cannot be changed (history). The ledger's existing note
covers it.

## CD-09: user-written `==` guard over a list or map compared cell pointers

VERDICT: FIXED. A critic review is STILL OWED.

Evidence:
- Red committed first at `2b5e1376` (the "an arm guard compares aggregates
  by content (CD-09)" block, seven tests: list equal/unequal, map, tuple,
  nested list, string, `!=`). Fixed at `729ee2d0` by deleting the duplicate
  `.binary` arm from `lowerGuardExpr`.
- At `6e7c913d` those tests pass inside `test/pattern_matching_test.zap`
  145/0.
- Standing rule holds: `lowerGuardExpr` (src/ir.zig ~15801) is a three-line
  publish-and-delegate body with no per-kind arm, unchanged since
  `729ee2d0` (`git log -L '/fn lowerGuardExpr(/,+7:src/ir.zig'`).

Critic status: same as CD-08. No critic iteration adjudicates CS-07 / CD-09.
Next step: the same focused critic as CD-08 (one review covers both).

## CD-06: the 13 pre-existing suite failures

VERDICT: RE-CATALOGUED at `6e7c913d`. 2 of the 13 now PASS, 11 still FAIL.
Of the 11, 8 fail exactly as recorded at `ffd36723`, and 3 changed shape
(macro_test, rescue_literal_arms_test, socket_stream_test). One suite,
closure_test, needs manifest mode, and it fails there too.

Method: every suite ran first in single-file mode, then every failure ran
again in scoped manifest mode (direct path, `ZAP_NO_MANIFEST_DAEMON=1`). One
zap process at a time from this lane; other lanes' zaps were running on the
machine, so the elapsed times are NOT performance evidence. Summaries are
parsed from Zest output or the first diagnostic, never from byte counts.
The single-file and manifest results agree on every row.

| Suite | Single-file | Manifest (direct) | Classification | Cause now | Owner |
|---|---|---|---|---|---|
| case_literal_raise_arms_test | exit 1, 18 s | exit 1, 32 s | FAILING, unchanged | `ErrorVTable_for_SwitchArmError` / `ErrorVTable_for_SwitchDefaultError`: expected `zap_runtime.ProtocolBoxVTableHeader`, found an anonymous struct; plus `Kernel` has no member `abort_recoverable_raise__0` | P0-01, CD-16 |
| catch_basin_test | exit 0, **16 tests, 0 failures** | not needed | PASSING | fixed by `0b444864` (CS-50, "a catch-basin step calls its function by its real name"; its ledger record says the suite compiled for the first time there) | retire row; CD-17 product half closed |
| closure_test | exit 1, Z9102 CollectFailed (siblings missing) | exit 1, 20 s: `error[Z9101]: code generation / link failed: CollectFailed`, no other bytes | NEEDS MANIFEST MODE, and FAILING there, unchanged | unlocated CollectFailed | CD-19 |
| framer_test | exit 134, 23 s | exit 134, 37 s | FAILING, unchanged | fork panic `attempt to use null value` at `Sema.resolveInst` (Sema.zig:2050) via `resolveType` / `zirFunc`, reached from `resolveStructLayout` of an inline field type body | CD-03 |
| generic_list_test | exit 1, 15 s | exit 1, 23 s | FAILING, unchanged | `ZIR emit failed in function GenericListTest__test__list__string____tail__and__pop__preserve__string__elements__0 at instruction 137 (call_named): EmitFailed` | CD-18 |
| guard_test | exit 0, **44 tests, 0 failures** | not needed | PASSING | fixed by `ba6f79ad` (CS-45, "every call into a bounded family is specialized") | retire row; CD-10 closure |
| macro_test | exit 1, **12 tests, 1 failure** | exit 1, 12 tests, 1 failure | FAILING, SHAPE CHANGED (was a compile failure, now compiles and runs) | `MacroTest - quote union type tags - macro-interned union tag splices as a literal with parser parity`: `assert(choose_tagged() == {:safe, 1})` at test/macro_test.zap:141 is false. `choose_tagged` returns `{:safe, i64} \| {unquote(hostile_tag), i64}`; `==` between that union value and an equal tuple literal answers false. Fail-closed here, but an `!=` gate on the same shape would fail OPEN | P0-07 item (4) (structural equality / coercion seam) |
| pub_error_test | exit 1, 18 s | exit 1, 33 s | FAILING, unchanged | `ErrorVTable_for_NotConnected` header mismatch, plus `abort_recoverable_raise__0` missing | P0-01, CD-16 |
| rescue_literal_arms_test | exit 134, 20 s | exit 134, 23 s | FAILING, SHAPE CHANGED (was a 900 s monomorphize TIMEOUT, exit 124) | fork panic `index out of bounds: index 5, len 5` at `Sema.analyzeBodyInner` (Sema.zig:1153) via `zirCondbr`, the same family as the recorded baseline (`index 9, len 9` via `zirCondbr`) | CD-03; no longer a CD-20 witness |
| socket_stream_test | exit 134, 19 s | exit 134, 25 s | FAILING, SHAPE CHANGED (was a 900 s TIMEOUT) | fork panic `attempt to use null value` at `Sema.resolveInst` via `resolveType` / `zirFunc`, the recorded baseline family | CD-03; no longer a CD-20 witness |
| stage_test | exit 1, 10 s | exit 1, 16 s | FAILING, unchanged (shape) | unlocated `error[Z9101]: ... CollectFailed` | CD-19 |
| stream_test | exit 1, 11 s | exit 1, 15 s | FAILING, unchanged | unlocated `error[Z9101]: ... CollectFailed` | CD-19 |
| tls_test | exit 1, 21 s | exit 1, 19 s | FAILING, unchanged | `ErrorVTable_for_ArgumentError` header mismatch, plus `abort_recoverable_raise__0` missing | P0-01, CD-16 |

Not in the 13, run once because the scoping report flagged it:
`test/zap/result_output_stage_test.zap` single-file exits 134 in 26 s with
the `Sema.resolveInst` null unwrap via `resolveType` / `zirFunc`. It is a
CD-03 witness that the catalogue does not list yet.

Consequences for the ledger:
- Retire catch_basin_test (fixed `0b444864`) and guard_test (fixed
  `ba6f79ad`) from CD-06.
- Re-attribute rescue_literal_arms_test and socket_stream_test from CD-20 to
  CD-03 only. With both of them now panicking in under 30 s, CD-20 has no
  live witness in this catalogue. The commit that removed the 900 s grind
  between `ffd36723` and `6e7c913d` (145 commits) was NOT bisected.
- Add result_output_stage_test as a CD-03 witness.
- macro_test: record the new shape (runs, 12/1, union-vs-tuple `==` false).
- CD-03 now has four exit-134 witnesses: framer_test, rescue_literal_arms_test,
  socket_stream_test, result_output_stage_test.

Harness facts learned (for whoever replays this):
- A scoped manifest tree with `ZAP_LIB_DIR=<tree>/lib` must also contain
  `src/`. Without it every replay fails before compiling with
  `watch-mode memory manager resolution failed: ManagerSourceNotFound ...
  expected package backend file '<tree>/src/memory/arc/manager.zig'`.
  `src/` is not a project source root, so copying it adds no declarations.
- In manifest mode the incremental daemon path reports closure_test as only
  `Initial incremental build failed (FrontendError)` /
  `Error: incremental daemon build failed: FrontendError`, with zero
  diagnostic bytes. The direct path (`ZAP_NO_MANIFEST_DAEMON=1`) prints the
  Z9101 CollectFailed line. Both are unlocated. The daemon path is the worse
  of the two and belongs with CD-19 (collector errors not drained) and the
  R2-F4 "no error returns without rendered bytes" rule.

Manifest replay command, per suite:

```
tree=<wt>/tmp/manifest-tree   # build.zap, zap.lock, lib/, src/,
                              # test/{test_runner.zap, <suite>.zap, siblings}
cd $tree && HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache \
  ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib ZAP_LIB_DIR=$tree/lib \
  ZAP_NO_MANIFEST_DAEMON=1 timeout 2400 <wt>/tmp/lane-install/bin/zap test -Doptimize=Debug
```

closure_test's siblings: closure_test_factory, closure_test_function_surface,
closure_test_handler, closure_test_transform. No other suite in the 13 has a
sibling file or a `<suite>/` fixture directory.

## CD-02 negative

A genuine discard is still refused, with the corrected location. It cannot
be a Zest test, because Zest has no compile-fail tests, and this lane must
not run zir-test. So it is recorded here and proposed as a zir-test cell for
the orchestrator's batched hand-off.

Probe (`tmp/probe/utf8_discard_probe_test.zap`), exit 1, 7 s:

```
pub struct Utf8DiscardProbeTest {
  use Zest.Case

  describe("probe") {
    test("a genuinely discarded utf8 segment must be refused") {
      assert(after_discard("\xC3\xA9xy") == "xy")
    }
  }

  fn after_discard(data :: String) -> String {
    case data {
      <<_::utf8, rest::String>> -> rest
      _ -> "no match"
    }
  }
}
```

Output:

```
error: a discarded `utf8` binary segment cannot be skipped
   │
11 │     case data {
12 │       <<_::utf8, rest::String>> -> rest
   │         ^^^^^^^
   │
   = help: a UTF-8 code point has a runtime width, so the following segments can only be positioned if it is bound; name it, as in `codepoint::utf8`
   │
   └─ tmp/probe/utf8_discard_probe_test.zap:12:9
```

The same probe with `<<_skipped::utf8, rest::String>>` gets the identical
refusal at 12:9, so an underscore-named utf8 segment counts as a discard.
That matches Zap's rule that `_name` binds nothing, so it is not CD-02. It is
recorded for the language-completeness register, because since `b946753d`
the condition pass already produces the width local independently of the
code-point binding. A discarded utf8 segment could be supported by decoding
into a scratch local, rather than refused. This is a design question, not a
defect, and it fails closed.

## New defects found

1. A utf8 binding has no TypeId (see CD-02). Fails closed with a type error.
2. Lane harness: HOME inside the worktree breaks Zig-lib extraction (see
   "How everything was built and run"). Fails closed with exit 1.
3. The manifest incremental daemon reports a CollectFailed compile as a
   bare `FrontendError` with zero diagnostic bytes (see CD-06). Fails
   closed, but no diagnostic is shown.
4. macro_test's union-vs-tuple `==` answers false for equal values (see
   CD-06). This was already owned by P0-07 item (4). It is listed here
   because the shape is new: it used to be a compile failure and is now a
   wrong runtime answer.

## SPINE REQUEST

None. All five verdicts are FIXED or re-catalogued, so no spine change is
needed for any of them. The open CD-06 rows belong to their named owners
(P0-01, CD-03, CD-16, CD-18, CD-19, P0-07 item (4)), not to this item.

## Not done, and why

- No pre-fix red was run for CD-01 or CD-02. A compiler older than
  `5d02bff2` / `b946753d` cannot link against the shared fork archive, and
  rebuilding the fork is forbidden to lanes. The guards' discriminating power
  rests on the input design described in each section.
- The CD-02 negative is not committed as a test. It is compile-fail, so it
  belongs in zir-test, which lanes must not run. Its text is above, ready to
  become a zir-test cell.
- CD-08 and CD-09 still need a critic. A lane cannot supply an independent
  critic verdict for work it is triaging.
- The commit that removed the CD-20 grind was not bisected.

## Commits on this branch

- `defa6823` test(security): guard CD-01 arm-scoped binary sizes and CD-02
  pinned/repeated utf8
- (this handoff) docs commit, see `git log`.
