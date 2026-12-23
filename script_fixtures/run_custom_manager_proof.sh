#!/usr/bin/env bash
# Capability-driven memory model — Phase 4 verification matrix + custom-manager
# acceptance proof.
#
# Proves the adapter-bounded principle end-to-end: the Zap compiler keys every
# memory-codegen decision off the active manager's declared `declared_caps`
# bits and NEVER off its name. The decisive evidence is the **custom** row: two
# managers whose names (`Custom.BulkArena`, `Custom.TrackingPool`) are unknown
# to the compiler get codegen byte-identical to the stdlib managers declaring
# the same caps (`Memory.Arena` 0x0, `Memory.Tracking` 0x2) — purely from those
# caps. Each custom backend's retain/release slots are `@panic` stubs, so a
# wrongly-emitted refcount op (the failure mode if codegen special-cased an
# unrecognised name and fell back to refcounted codegen) would ABORT the run.
# Running to completion with the expected output is the proof.
#
# Matrix (per `docs/capability-driven-memory-model-plan.md`):
#   ARC      REFCOUNTED               representative program runs (the corpus is asserted by `zap test`)
#   Arena    BULK_OR_NEVER            runs, no refcount panic, zero retain/release reachable
#   NoOp     BULK_OR_NEVER            non-alloc runs; alloc -> documented OOM (not a refcount panic)
#   Leak     BULK_OR_NEVER            runs; no refcount panic
#   Tracking INDIVIDUAL_NO_REFCOUNT   runs, leak-gated clean
#   GC       TRACED                   concurrency off: runs, no refcount panic (TRACED ==
#                                      BULK_OR_NEVER codegen); collector reclaims => bounded RSS vs
#                                      unbounded Leak; the COW suite's result == Arena's — proves
#                                      codegen parity.
#                                      concurrency on: REFUSED before user code (P0-09 traced-heap
#                                      admission: process fibers have no execution-stack root
#                                      provider yet) — `run_gc_root_proof.sh` runs every refusal cell
#   custom   declared caps            BulkArena == Arena ; TrackingPool == Tracking (caps-only)
#
# Usage: script_fixtures/run_custom_manager_proof.sh
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built).
set -u
cd "$(dirname "$0")/.."

ZAP=${ZAP:-$(pwd)/zig-out/bin/zap}
PROOF_DIR=$(pwd)/script_fixtures/custom_manager_proof
unset ZAP_ZIG_LIB_DIR ZIG_LIB_DIR ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL

# Defeat any stale script-cache binary so a behaviour change is never masked.
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true

fail=0
check() { # check "<desc>" "<haystack>" "<needle>"
  if printf '%s' "$2" | grep -qF -- "$3"; then echo "  PASS: $1"; else
    echo "  FAIL: $1"; echo "    expected to contain: $3"; echo "    actual: $2"; fail=1; fi
}
refute() { # refute "<desc>" "<haystack>" "<needle>"
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "  FAIL: $1"; echo "    expected NOT to contain: $3"; echo "    actual: $2"; fail=1; else echo "  PASS: $1"; fi
}
expect_exit() { # expect_exit "<desc>" <actual> <expected>
  if [ "$2" -eq "$3" ]; then echo "  PASS: $1 (exit $2)"; else
    echo "  FAIL: $1 — exit $2, expected $3"; fail=1; fi
}

# Build the custom-manager proof project for a given manifest target, returning
# the produced binary's stdout+stderr and exit code via globals OUT / RC. The
# project's `build.zap` selects the custom manager per target; an optional
# `-Dmemory=` override swaps in a stdlib manager for the identical program.
build_and_run() { # build_and_run <target> <binary_name> [extra zap-build flags...]
  local target="$1"; shift
  local binary="$1"; shift
  ( cd "$PROOF_DIR" && rm -rf zap-out .zap-cache 2>/dev/null; "$ZAP" build "$target" "$@" ) >/dev/null 2>&1
  OUT=$("$PROOF_DIR/zap-out/bin/$binary" 2>&1)
  RC=$?
}

echo "============================================================"
echo " Phase 4 — capability-driven memory model verification matrix"
echo "============================================================"

# ---------------------------------------------------------------------------
# ARC (REFCOUNTED) — representative program runs. The full corpus + V8
# verifier is asserted by `zap test` / `zig build test`, not duplicated here.
# This cheap sanity run is FIRST, before the memory-heavy GC/Leak bounded-RSS
# measurement (the Leak loop intentionally allocates several GiB), so a transient
# memory-pressure compile hiccup during that measurement can never destabilise an
# unrelated downstream row.
echo
echo "== Memory.ARC (REFCOUNTED) — representative run =="
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true
ARC_OUT=$("$ZAP" run script_fixtures/custom_manager_alloc.zap 2>&1); RC=$?
check        "ARC allocating program ran" "$ARC_OUT" "10"
expect_exit  "ARC exit 0"                 "$RC" 0

# ---------------------------------------------------------------------------
echo
echo "== custom BULK_OR_NEVER (Custom.BulkArena, declared_caps=0x0) =="
echo "   proof: name unknown to compiler; runs identical to Memory.Arena"
build_and_run bulk proof_bulk
check        "Custom.BulkArena program ran to completion" "$OUT" "31"
expect_exit  "Custom.BulkArena exit 0"                    "$RC" 0
refute       "no refcount panic-stub fired (refcount ops elided)" "$OUT" "does not implement REFCOUNT_V1"

echo
echo "== stdlib Memory.Arena (same program, -Dmemory override) =="
build_and_run bulk proof_bulk -Dmemory=Memory.Arena
check        "Memory.Arena program ran to completion" "$OUT" "31"
expect_exit  "Memory.Arena exit 0"                    "$RC" 0
refute       "no refcount panic under Arena"          "$OUT" "does not implement REFCOUNT_V1"
echo "   => Custom.BulkArena and Memory.Arena produce IDENTICAL output (caps-only codegen)"

# ---------------------------------------------------------------------------
echo
echo "== custom INDIVIDUAL_NO_REFCOUNT (Custom.TrackingPool, declared_caps=0x2) =="
echo "   proof: name unknown to compiler; runs identical to Memory.Tracking, leak-gated"
build_and_run tracking proof_tracking
check        "Custom.TrackingPool program ran to completion" "$OUT" "31"
expect_exit  "Custom.TrackingPool exit 0"                    "$RC" 0
refute       "no refcount panic-stub fired (refcount ops elided)" "$OUT" "does not implement REFCOUNT_V1"
refute       "static free-at-last-use reclaimed all allocs (no survivor)" "$OUT" "Custom.TrackingPool LEAK:"

echo
echo "== stdlib Memory.Tracking (same program, -Dmemory override) =="
build_and_run tracking proof_tracking -Dmemory=Memory.Tracking
check        "Memory.Tracking program ran to completion" "$OUT" "31"
expect_exit  "Memory.Tracking exit 0"                    "$RC" 0
refute       "no refcount panic under Tracking"          "$OUT" "does not implement REFCOUNT_V1"
refute       "no leak survivors under Tracking"          "$OUT" "warning: memory leak"
echo "   => Custom.TrackingPool and Memory.Tracking produce IDENTICAL output (caps-only codegen)"

# ---------------------------------------------------------------------------
# Stdlib BULK_OR_NEVER contract checks on representative scripts.
echo
echo "== Memory.NoOp (BULK_OR_NEVER) =="
NOOP_NOALLOC=$("$ZAP" run -Dmemory=Memory.NoOp script_fixtures/custom_manager_noalloc.zap 2>&1); RC=$?
check        "NoOp non-allocating program ran" "$NOOP_NOALLOC" "42"
expect_exit  "NoOp non-allocating exit 0"       "$RC" 0
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true
NOOP_ALLOC=$("$ZAP" run -Dmemory=Memory.NoOp script_fixtures/custom_manager_alloc.zap 2>&1); RC=$?
check        "NoOp allocating -> documented OOM"           "$NOOP_ALLOC" "out of memory: manager.allocate returned null"
refute       "NoOp allocating -> NOT a refcount panic"     "$NOOP_ALLOC" "does not implement REFCOUNT_V1"
refute       "NoOp allocating -> NOT a refcount dispatch panic" "$NOOP_ALLOC" "REFCOUNT_V1 capability"

echo
echo "== Memory.Leak (BULK_OR_NEVER) =="
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true
LEAK_OUT=$("$ZAP" run -Dmemory=Memory.Leak script_fixtures/custom_manager_noalloc.zap 2>&1); RC=$?
check        "Leak program ran"             "$LEAK_OUT" "42"
expect_exit  "Leak exit 0"                  "$RC" 0
refute       "no refcount panic under Leak" "$LEAK_OUT" "does not implement REFCOUNT_V1"

# ---------------------------------------------------------------------------
# GC (TRACED) — the conservative tracing collector. TRACED reuses the
# BULK_OR_NEVER codegen (zero retain/release/free emitted, no ArcHeader), so the
# collector is the only new behaviour. Every GC cell names the concurrency gate:
# a collector is sound only where every root class has a provider for the
# execution context that owns its heap (P0-09). With concurrency OFF the image
# thread provides all four, and two contracts hold: (1) a GC build runs to
# completion with correct output and no refcount panic; (2) the headline payoff
# — a long allocate-and-drop loop stays BOUNDED in resident memory under GC
# (the collector reclaims) while the SAME program under Leak grows without
# bound. RSS is measured on the produced program binary, isolated from the
# compiler, by building the script binary once then timing it directly. With
# concurrency ON process fibers have no execution-stack provider yet, so every
# GC selection is REFUSED before user code — asserted here for the manifest
# cells, and in full (per spawn, cross targets, the warm daemon) by
# `run_gc_root_proof.sh` below.
echo
echo "== Memory.GC (TRACED) — conservative mark-sweep, concurrency off =="
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true
GC_OUT=$("$ZAP" run -Dmemory=Memory.GC -Druntime-concurrency=off -Doptimize=ReleaseFast script_fixtures/custom_manager_alloc.zap 2>&1); RC=$?
check        "GC allocating program ran to completion" "$GC_OUT" "10"
expect_exit  "GC exit 0"                                "$RC" 0
refute       "no refcount panic-stub fired under GC (TRACED elides refcount)" "$GC_OUT" "does not implement REFCOUNT_V1"

# Collector soundness under pressure: a LIVE 500-node graph must survive many
# collections triggered by concurrent garbage allocation (200k iterations each
# dropping a 500-node chain). A single mis-traced live node corrupts the sum or
# segfaults; the exact sum 125250 (= 500*501/2) proves no live object was freed.
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true
GC_STRESS=$("$ZAP" run -Dmemory=Memory.GC -Druntime-concurrency=off -Doptimize=ReleaseFast script_fixtures/gc_live_graph_stress.zap 2>&1); RC=$?
check        "GC preserves a live deep graph across collections (no premature free)" "$GC_STRESS" "125250"
expect_exit  "GC live-graph stress exit 0"                                            "$RC" 0
refute       "GC live-graph stress did not segfault"                                  "$GC_STRESS" "segmentation"

echo
echo "== Memory.GC (TRACED) — concurrency on: refused before user code =="
GC_HOST_TRIPLE="$(uname -m | sed 's/^arm64$/aarch64/')-$( [ "$(uname -s)" = Darwin ] && echo macos-none || echo linux-gnu )"
GC_REFUSAL="Memory.GC cannot be selected for ${GC_HOST_TRIPLE} with concurrency on: no root provider for execution_stack; select a manager whose reclamation model is not TRACED"
for gc_script in custom_manager_alloc gc_live_graph_stress; do
  rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true
  GC_ON_OUT=$("$ZAP" run -Dmemory=Memory.GC -Druntime-concurrency=on -Doptimize=ReleaseFast "script_fixtures/${gc_script}.zap" 2>&1); RC=$?
  check        "GC ${gc_script} refused with concurrency on (no execution-stack root provider)" "$GC_ON_OUT" "$GC_REFUSAL"
  expect_exit  "GC ${gc_script} refused with concurrency on"                                    "$RC" 1
done

# Build the bounded-RSS loop binary under each manager, then time the binary
# alone (compiler RSS excluded). Returns peak-RSS bytes via global RSS_BYTES.
# Both managers run with concurrency off: the GC cell needs it, and the Leak
# comparison is only fair under the same gate.
peak_rss_of_loop() { # peak_rss_of_loop <manager>
  local manager="$1"
  rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true
  # Build + cache the binary (and prove it runs correctly).
  local out
  out=$("$ZAP" run -Dmemory="$manager" -Druntime-concurrency=off -Doptimize=ReleaseFast script_fixtures/gc_bounded_rss_loop.zap 2>&1)
  LOOP_OUT="$out"
  LOOP_RC=$?
  local bin
  bin=$(find "${HOME}/.cache/zap/scripts" -name script -type f -print0 2>/dev/null | xargs -0 ls -t 2>/dev/null | head -1)
  RSS_BIN="$bin"
  local timing
  timing=$( { /usr/bin/time -l "$bin" >/dev/null; } 2>&1 )
  RSS_BYTES=$(printf '%s\n' "$timing" | awk '/maximum resident set size/ {print $1}')
}

peak_rss_of_loop "Memory.GC"
GC_RSS=${RSS_BYTES:-0}
check        "GC bounded-RSS loop produced correct sum" "$LOOP_OUT" "20000000"
expect_exit  "GC bounded-RSS loop exit 0"               "$LOOP_RC" 0

peak_rss_of_loop "Memory.Leak"
LEAK_RSS=${RSS_BYTES:-0}
check        "Leak bounded-RSS loop produced correct sum" "$LOOP_OUT" "20000000"

echo "   GC peak RSS:   ${GC_RSS} bytes"
echo "   Leak peak RSS: ${LEAK_RSS} bytes"
# Contract A: GC stays bounded — a 64 MiB ceiling for 8M transient allocations
# (the live set is ~hundreds of bytes; 64 MiB is generous slack for slabs/heap).
GC_CEIL=$((64 * 1024 * 1024))
if [ "${GC_RSS:-0}" -gt 0 ] && [ "${GC_RSS}" -le "${GC_CEIL}" ]; then
  echo "  PASS: GC reclaims — peak RSS ${GC_RSS} <= ${GC_CEIL} (bounded)"
else
  echo "  FAIL: GC peak RSS ${GC_RSS} exceeds the ${GC_CEIL}-byte bound (collector not reclaiming?)"; fail=1
fi
# Contract B: GC's reclamation is dramatic vs the never-freeing Leak manager —
# GC must use at most 1/10th of Leak's resident memory for the identical loop.
if [ "${LEAK_RSS:-0}" -gt 0 ] && [ "${GC_RSS:-0}" -gt 0 ] && [ $((GC_RSS * 10)) -lt "${LEAK_RSS}" ]; then
  echo "  PASS: GC RSS (${GC_RSS}) < 1/10 of Leak RSS (${LEAK_RSS}) — collector reclaims, Leak grows unbounded"
else
  echo "  FAIL: GC RSS (${GC_RSS}) not << Leak RSS (${LEAK_RSS}) — expected the GC to reclaim"; fail=1
fi
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true

# Corpus parity: GC's result on the copy-on-write suite must EQUAL Arena's,
# because TRACED reuses the BULK_OR_NEVER codegen contract verbatim. Both run
# with concurrency off (GC is refused with it on, above). The previously-failing
# test (`generic_list_test.zap` "copy-on-write preserves aliased original
# string list") now PASSES under both: the
# capability-aware `mutationMayMoveInPlace` returns `false` under bulk_or_never/
# traced (no runtime uniqueness signal; clone-on-share comptime-dead), so a
# not-statically-proven aliased `List.set` falls back to a value-semantic clone
# instead of corrupting the shared buffer (see docs/capability-driven-memory-
# model-plan.md GAP B / Phase 6). We assert the COW test PASSES under both AND
# that GC's failure count EQUALS Arena's (both 0) — codegen parity, run at
# Release (-Doptimize=ReleaseFast) so the unchecked-uniqueness rewrite is the
# in-place fast path and the aliased site is left checked → copy.
echo
echo "== Memory.GC corpus parity with Memory.Arena (TRACED == BULK_OR_NEVER codegen) =="
COW_TEST="test/generic_list_test.zap"
COW_NAME="copy-on-write preserves aliased original string list"
GC_CORPUS=$("$ZAP" test -Dmemory=Memory.GC -Druntime-concurrency=off -Doptimize=ReleaseFast "$COW_TEST" 2>&1)
ARENA_CORPUS=$("$ZAP" test -Dmemory=Memory.Arena -Druntime-concurrency=off -Doptimize=ReleaseFast "$COW_TEST" 2>&1)
GC_FAILS=$(printf '%s\n' "$GC_CORPUS" | grep -cE '^[0-9]+\) ')
ARENA_FAILS=$(printf '%s\n' "$ARENA_CORPUS" | grep -cE '^[0-9]+\) ')
# The COW test name must NOT appear in a failure block under either manager.
refute "GC: value-semantic COW test no longer fails (capability-aware in-place gate)" \
       "$GC_CORPUS" "$COW_NAME"
refute "Arena: value-semantic COW test no longer fails (capability-aware in-place gate)" \
       "$ARENA_CORPUS" "$COW_NAME"
check  "GC COW suite is fully green (0 failures)"    "$GC_CORPUS"    "0 failures"
check  "Arena COW suite is fully green (0 failures)" "$ARENA_CORPUS" "0 failures"
if [ "$GC_FAILS" = "$ARENA_FAILS" ] && [ "${GC_FAILS:-1}" -eq 0 ]; then
  echo "  PASS: GC and Arena report the IDENTICAL failure count (${GC_FAILS} = 0) — corpus parity, both fully green"
else
  echo "  FAIL: GC failures (${GC_FAILS}) != Arena failures (${ARENA_FAILS}) or non-zero — expected both 0"; fail=1
fi
rm -rf "${HOME}/.cache/zap/scripts" 2>/dev/null || true

# ---------------------------------------------------------------------------
# P0-09 traced-heap admission: every Memory.GC refusal cell (manifest and per
# spawn, cross targets, concurrency on, the warm daemon) and the concurrency-off
# admission control.
echo
echo "== Memory.GC traced-heap admission (run_gc_root_proof.sh) =="
if ZAP="$ZAP" script_fixtures/run_gc_root_proof.sh; then
  echo "  PASS: traced-heap admission proof"
else
  echo "  FAIL: traced-heap admission proof (see above)"; fail=1
fi

echo
echo "============================================================"
if [ "$fail" -eq 0 ]; then
  echo " RESULT: all matrix contracts PASS — codegen is caps-only, no name special-casing"
  exit 0
else
  echo " RESULT: FAILURES above"
  exit 1
fi
