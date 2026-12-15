# Lane B — p1prog03a-cp1 — P1-PROG-03a checkpoint 1 (reds)

Program: **P1-PROG-03a** (relocation-domain and manager-binding authority), checkpoint **CP1 "Reds"**
(spec: `tmp/lane-handoff/lane-b-p1prog03a-spec.md` §4, §5).
Branch: `lane-b-p1prog03a-cp1`, based on campaign tip `8ae13b81`.
Worktree: `/Users/bcardarella/projects/zap/.claude/worktrees/agent-a3a4c40ca4f970a64`.

## Decisions assumed (spec-recommended options; NOT yet confirmed by the user)

Q1 (a) cross-domain `send_move` = transparent copy; Q2 (a) domain declared only by the native RLOC
attestation; Q3 (a) ARC and ORC share one PageBlock domain; Q4 (a) one domain per manager, adopt only
from it; Q5 (a) a relocate manager without RLOC is not relocation-admitted (moves copy); Q7 (a)
third-party ids are 128-bit author-chosen constants. Q6 does not affect CP1. The CP1 tests encode these
choices (e.g. S1/S2/S5 expect a copy, K3/S5 expect a zero domain never to match); if the user picks a
different option, the affected expectations change.

## What changed (tests only; no product code, no spine file, no ledger)

| Commit | Files |
|---|---|
| `377c7881` | `src/runtime/concurrency/abi.zig` (K1–K9, tests only), `src/memory/abi.zig` (A2, test only), `src/memory/region_move_header_abi_test.zig` (A1, A3), `test/concurrency/relocation_domain_test.zap` (Z1–Z5) |
| `a5bbb8b4` | `script_fixtures/relocation_domain_proof/**` (two fixture managers + proof program), `script_fixtures/run_relocation_domain_proof.sh` |

## How the reds avoid breaking the build (the bisect hazard)

Note for landing: the build (compile) is green at both commits, but the 10 unit reds (K1-K3, K5-K8 in
both kernel artifacts; A1-A3 in the root module) are real failures, so `zig build test` and
`zig build test-kernel` report them until CP2/CP3/CP4 turn them green. That is the intended red state;
land CP1 together with the knowledge that the unit-test gate is red on exactly these cells.

No CP1 test names a symbol that does not exist yet, so every commit compiles:

- **Kernel K1–K9** call today's exports (`zap_proc_send_moved`, `zap_proc_pid_is_refcounted`,
  `zap_proc_envelope_take_moved`) and fail by `expect`. The RLOC tag, domain id, RLOC vtable and the REFC
  v1.2 vtable image are test-local mirrors (`test_relocation_capability_tag`, `TestRelocationDomainId`,
  `TestRelocationCapability`, `TestRefcountCapabilityV1_2`) used by a comptime test-core generator
  `RelocationTestCore(shape)`. Each call site carries a `// CP3:` / `// CP4:` comment naming its
  replacement export. K1 reads the admission through the shim `testReadManagerAdmission`, which returns
  null at HEAD (no admission exists); CP2 replaces its body with a read of the minted `ManagerAdmission`
  and deletes the test-local types.
- **A1/A2** check `@hasDecl` of the CP2 names and run their bodies only under `if (comptime ...)`, so the
  presence check is the failing assertion today and the body is analyzed only once CP2 lands. Names CP2
  must use exactly: `src/memory/abi.zig` `RLOC_TAG`, `ZapRelocationDomainIdV1` (`high`, `low`),
  `ZapRelocationCapabilityV1` (`domain`), `ZAP_RELOCATION_DOMAIN_PAGE_BLOCK_V1`; ARC/ORC `RELOCATION_DOMAIN`.
- **A3** probes each first-party manager's live `get_capability_desc` with a test-local RLOC tag.
- **Zest/script** reds are runtime assertions, so they cannot affect compilation.

## Per-test status at HEAD and the checkpoint that turns it green

Kernel (`src/runtime/concurrency/abi.zig`, filter `abi: relocation`):

| id | test | HEAD | failure reason at HEAD | green at |
|---|---|---|---|---|
| K1 | spawn mints a relocation admission only from REFC v1.2 + RLOC | RED | `error.BindingCarriesNoManagerAdmission` (no admission minted) | CP2 |
| K2 | a region is never delivered across domains | RED | `expected 3, found 0` (send_moved delivered) | CP3 |
| K3 | a sender without relocation admission cannot publish a region | RED | `expected 3, found 0` | CP3 |
| K4 | same-domain region delivers and adopt-commit clears the witness | GREEN guard | — | stays green (CP4 swaps to begin/commit) |
| K5 | region take refuses a flight fragment and keeps its reclaim obligation | RED | `expected null, found <root>` (take_moved accepted the flight) | CP4 |
| K6 | receive-side domain mismatch keeps the obligation | RED | `expected null, found <root>` | CP4 (CP3 adds the witness stamp in the test) |
| K7 | an orphan is reclaimed by the detaching manager | RED | `expected 1, found 0` (caller hook ran, not A's free_detached_region) | CP3 |
| K8 | region_move_admissible tracks the target generation | RED | `expected false, found true` (pid_is_refcounted trusts model bits) | CP3 |
| K9 | send_region OOM rolls back with no reclaim | GREEN guard | — | stays green |

Command (Debug + ReleaseFast kernel artifacts):
`~/projects/zig/zig-out/bin/zig build test-kernel -Dtest-filter='abi: relocation' -Dzap-compiler-lib=$HOME/projects/zig/zig-out/lib/libzap_compiler.a -Dllvm-lib-path=$HOME/projects/zig-bootstrap/out/host/lib -Dzig-fork-root=$HOME/projects/zig -Dzig-lib-dir=$HOME/projects/zig/lib --cache-dir <wt>/tmp/lane-cache --global-cache-dir <wt>/tmp/lane-gcache`
Result: `Build Summary: 2/5 steps succeeded (2 failed); 6/20 tests passed (14 failed)` — 7 reds × 2 modes
fail; K4, K9 (plus one unnamed aggregate test per artifact that matches any filter) pass in both modes.
Guards alone: filters `abi: relocation — same-domain` and `abi: relocation — send_region OOM` → `4/4 tests passed` each.

ABI / drift (root module, filter `P1-PROG-03a`):

| id | test | HEAD | reason | green at |
|---|---|---|---|---|
| A1 | `region_move_header_abi_test.zig` "ARC and ORC attest the same relocation domain" | RED | `@hasDecl` presence check fails | CP2 |
| A2 | `src/memory/abi.zig` "RLOC relocation capability: tag round-trips, 16-byte layout, zero domain reserved" | RED | presence check fails | CP2 |
| A3 | "ARC and ORC serve the PageBlock domain through RLOC; other first-party managers serve none" | RED | `error.ArcServesNoRelocationDomain` | CP2 |

Command: `~/projects/zig/zig-out/bin/zig build test -Dtest-filter='P1-PROG-03a' <same -D flags and caches>`
Result: `Build Summary: 56/58 steps succeeded (1 failed); 393/403 tests passed (7 skipped, 3 failed)` — the
3 failures are exactly A1–A3; every other step passed (the extra "failed command" lines in that log are
the known diagnostic-stderr noise on passing guard steps).

Zest (`test/concurrency/relocation_domain_test.zap`), all GREEN guards, stay green through CP5:

| id | case | HEAD |
|---|---|---|
| Z1 | ARC→Tracking 1000-element List copies, child verifies every element, move delta 0 | GREEN |
| Z2 | Tracking→ARC and Arena→ARC 400-entry Map copy, move delta 0 (two tests) | GREEN |
| Z3 | ARC→GC List copy, move delta 0 | GREEN |
| Z4 | forged refcounted model bits naming a live Arena child: `send_move` returns false, delta 0 (stderr shows `dead-letter ... reason=model_mismatch`) | GREEN |
| Z5 | ARC→ARC: send delta +1 and `region_move_adopt_count` delta +1 | GREEN |

Command: `cd <wt> && HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib ZAP_LIB_DIR=<wt>/lib timeout 2400 <wt>/tmp/lane-install/bin/zap test -Doptimize=Debug -Druntime-concurrency=on test/concurrency/relocation_domain_test.zap`
Result: `6 tests, 0 failures`, `19 assertions, 0 failures`.

Script fixture (`script_fixtures/run_relocation_domain_proof.sh`):

| id | case | HEAD | observed at HEAD | green at |
|---|---|---|---|---|
| S1 | ARC→ForeignRc large List | RED | `relocation-sentinel: foreign region (Custom.ForeignRc adopt_region received a block of another format)`, `foreign_regions=1`, exit 1 (T1) | CP3 |
| S2 | ForeignRc→ARC | RED | `zap.arc: adoptRegion: corrupt LargeHeader magic`, exit 1 | CP3 |
| S3 | ForeignRc→ForeignRc same domain | GREEN | `S3 ready=true total=6000 moves=1`; last counters `region_detaches=1 region_adopts=1 orphan_reclaims=0 foreign_regions=0 foreign_contexts=0` | stays green |
| S4 | ForeignRc orphan, receiver killed with the move queued | RED | `zap.arc: freeDetachedRegion: corrupt LargeHeader magic`, exit 1 (T2: the manifest reclaims another manager's block) | CP3 |
| S5 | LegacyRc→LegacyRc; ARC→LegacyRc | RED | legacy: `S5 ... moves=1` (moved; expected 0); ARC→Legacy: sentinel panic, exit 1 | CP3 |
| S6 | ForeignRc region at an ARC receive | RED | bare `zap.arc: adoptRegion: corrupt LargeHeader magic`, no domain info | CP4 (needs the replay mechanism, see below) |

Command: `cd <wt> && HOME=<wt>/tmp/lane-home XDG_CACHE_HOME=<wt>/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib ZAP_LIB_DIR=<wt>/lib ZAP_NO_MANIFEST_DAEMON=1 ZAP=<wt>/tmp/lane-install/bin/zap timeout 2400 script_fixtures/run_relocation_domain_proof.sh`
(extra `zap build` flags such as `-Doptimize=ReleaseFast` may be appended; CP5 runs it in four modes).
Result: exit 1, `6 PASS / 22 FAIL` checks — PASS: binary built, S3 ×3, S5-legacy exit 0, S6 faulted; every
other check FAILs as listed. Mode: the manifest default (`optimize` unset in `build.zap`).

## Fixture design notes (for CP3/CP4)

- `Custom.ForeignRc` (`src/custom/foreign_rc/manager.zig`) is a small, complete REFCOUNT_V1 v1.2 manager:
  every block is `[BlockHeader][payload]`; payloads ≤ 4096 B come from a per-context arena, larger ones are
  standalone page blocks linked into the context and are the only relocatable ones. `BlockHeader` has the
  same size as the PageBlock `LargeHeader` (40 B on 64-bit) with a different layout and magic `ZFRB` at
  offset 0, so a cross-format read on either side hits the other format's magic (no read before the
  mapping). It serves RLOC with domain `{high=0xb6590404a99bdb43, low=0xe59c685351c5e1f8}`.
  Sentinel: `adopt_region` refuses foreign blocks and contexts it did not mint (context magic word),
  `free_detached_region` refuses foreign blocks; both count and panic `relocation-sentinel: foreign region`.
  Every context teardown prints `relocation-sentinel: Custom.ForeignRc live_contexts=.. region_detaches=..
  region_adopts=.. orphan_reclaims=.. foreign_regions=.. foreign_contexts=..` (cumulative).
- `Custom.LegacyRc` was derived mechanically from ForeignRc (one-off script, not kept): same
  block format, its own context magic, NO RLOC.
- One binary holds every case: `zap build proof`, then `zap-out/bin/relocation_proof <s1|s2|s3|s4|s5_legacy|s5_arc|s6>`.
- **S6 deviation from the spec.** The spec's S6 uses "the fixture's debug-only native helper" to replay a
  ForeignRc region envelope into an ARC receiver, bypassing enqueue. No mechanism exists today for a fixture
  package to ship a native helper callable from Zap, and none can push an envelope past the enqueue check
  without a kernel export. At HEAD the region reaches the ARC receive through plain `send_move`, so S6's
  program is that safe-Zap path (ForeignRc producer → ARC `receive [i64]` at a marked line) and asserts the
  post-fix located fault. After CP3 the enqueue check turns this path into a copy, so S6 stays red until
  **CP4 adds the replay mechanism** (a debug-only kernel export or equivalent — a CP4 design decision) and
  switches the program to it; the receive line stays the anchor. S6 also only checks the ForeignRc domain
  hex; CP2 should add the PageBlock id hex to the script once the constant exists.

## New defects found (not fixed; outside CP1)

1. **Dotted manifest root silently builds a broken binary.** A package root like
   `root: &RelocationProof.ArcToForeign.main/1` (struct in `lib/relocation_proof/arc_to_foreign.zap`)
   fails entry resolution without a diagnostic (`src/main.zig` ~8459-8498: the mangled-name loop finds no
   match and leaves `ir_program.entry` unset), the build then fails with
   `root source file struct '<name>' has no member named 'main'` (Z9101 "internal compiler error") and
   leaves a 0-byte binary in `zap-out/bin`. Reproduced with a trivial `main` that only prints. The fixture
   avoids it with a non-dotted root (`RelocationProof.main/1`).
2. **Tracking per-spawn processes leak received/sent containers.** In the Zest run the Tracking child of Z1
   reports `LEAK: ptr=..., size=8016` (the copied 1000-element list it received and verified) and the
   Tracking producer of Z2 reports `LEAK: ..., size=16408` (the map it `send_move`d, copy fallback). The
   tests pass; the leak is pre-existing and belongs to the Tracking receive/copy path.
3. Discovery rejects a struct that dispatches to dotted child structs which call back into it
   ("Circular struct dependency detected") — worked around in the fixture by a separate
   `RelocationProof.Support` struct; noted only because the diagnostic names no structs.

4. Running the script leaves `__manifest-incremental-daemon` processes whose cwd is the fixture dir
   (even with `ZAP_NO_MANIFEST_DAEMON=1` in the environment of `zap build`), and they re-create
   `.zap-cache/` and `zap.lock` after the script's own cleanup. Kill them after a run.

## SPINE REQUEST

None. CP1 touched no spine file.

## Next step

CP2 (ABI and admission): land the canonical RLOC declarations and PageBlock constant, ARC/ORC serving RLOC,
`ManagerAdmission` minted in `createProcessBinding`; replace the K1 shim body and delete the test-local
mirrors. Expected greens: K1, A1, A2, A3.

## Build at the CP1 tip

`zig build -Doptimize=ReleaseSafe ... install` (lane-common command) at `a5bbb8b4`: exit 0.
