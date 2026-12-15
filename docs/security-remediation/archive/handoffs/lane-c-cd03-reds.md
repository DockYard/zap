# Lane C, cd03-reds: reds for CD-03's three uncovered Sema checks

Fork branch `lane-c-cd03` (advanced; worktree removed, branch kept). New commits on top of a8aebe2927:
- 30058ea12e test(zir-api): CD-03 reds for empty body, operand past end, body entry past end
- 63b20d1abe fix(sema): malformed-ZIR diagnostics name the opcode of an extended instruction

Archive rebuild still required to pick up CD-03 (same as lane-c-cd03.md); the tip is now 63b20d1abe.

## New tests (src/zir_api.zig, plus helper cd03InjectSlotWithRawFieldBody)
1. `CD-03 a runtime branch body with no instructions is a compile error` (addIfElseWithBodies with empty noreturn else) -> "a body has no instructions". Base: panic reached unreachable code.
2. `CD-03 an operand past the end of the ZIR is a compile error` (emit_func_ptr_type ret = Ref.static_len + 1_000_000) -> "but the ZIR has only". Base: panic index out of bounds 1000000, len 16.
3. `CD-03 a body entry past the end of the ZIR is a compile error` (zir_builder_track_body_inst(1_000_000)) -> "names instruction %1000000". Base: the old "ZAP DIAGNOSTIC GUARD" std.debug.panic. The builder does NOT range-check track_body_inst, so the Sema check is the only line of defense (not merely defense in depth); a builder-side check would be a reasonable additional follow-up.

## Critic items
- Extended instructions now print as `(extended tuple_decl)` (ZirInstLabel/zirInstLabel in Sema.zig); the two older reds expect that string.
- NOT done: collapsing the body pre-scan into mem.minMax. minMax lives inside InstMap.ensureSpaceForInstructions (also called from 6 other sites); sharing the result needs a signature change, not trivial. Left as is.

## Evidence
Command: `zig build test-unit -Dtest-filter='CD-03' --search-prefix ~/projects/zig-bootstrap/out/host -Dstatic-llvm -Dversion-string=0.16.0 --cache-dir <c> --global-cache-dir <g> --summary all`
- Red (tests at 30058ea12e with Sema.zig from 0981a00ef4, i.e. no fix): 9 pass, 6 crash (15 total); the 3 old + 3 new all crash.
- Green at tip: 15 pass (15 total).
- Unfiltered `zig build test-unit` at tip: 278 pass, 1 skip (279 total), exit 0.
