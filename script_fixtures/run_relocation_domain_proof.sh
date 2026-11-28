#!/usr/bin/env bash
# P1-PROG-03a relocation-domain proof (third-party managers).
#
# A region (a manager-allocated container block moved between processes by
# pointer through `Process.send_move`) may only be relocated between managers
# that write the SAME block format — one relocation domain. Every other
# `send_move` must deliver an identical copy. The fixture project
# `relocation_domain_proof/` ships two third-party REFCOUNT_V1 v1.2 managers:
#
#   Custom.ForeignRc  its own block format + its own RLOC relocation domain;
#                     a provenance sentinel that panics with
#                     `relocation-sentinel: foreign region` on any foreign
#                     block or context reaching adopt/orphan-reclaim, and
#                     prints its counters at every context teardown.
#   Custom.LegacyRc   the same, attesting NO relocation domain.
#
# Every case runs under the Memory.ARC manifest (the PageBlock domain) and
# asserts the POST-FIX contract; on a tree without the P1-PROG-03a runtime
# the cross-domain cases fail (the recorded reds), S3 passes (guard).
#
#   S1  ARC -> ForeignRc           copy, data verified, no foreign adopt
#   S2  ForeignRc -> ARC           copy, data verified, no ARC magic panic
#   S3  ForeignRc -> ForeignRc     moves (same domain), no foreign context
#   S4  ForeignRc orphan           receiver killed with the move queued:
#                                  reclaimed by ForeignRc, never the manifest
#   S5  LegacyRc -> LegacyRc and   copy (no domain is never admitted)
#       ARC -> LegacyRc
#
# S1, S2 and S5 also run the sender's rollback: the region publish is the one
# authority (there is no admissibility query before the detach), so a sender
# detaches, the publish refuses the receiver outside its domain, and the
# sender re-adopts the block into its own heap before copying. S2 and S5 pin
# that through the fixture manager's counters (one detach, one adopt, no
# orphan).
#   S6  a Blob send_moved to a     located kind fault at the receive line
#       `receive [i64]` through    ("got a moved Blob/Socket FLIGHT for a
#       a Pid.of re-typed pid      `[i64]` receive"), nothing adopted, never
#                                  the ARC magic panic; the fault ends only
#                                  the receiving child (P0-01 / CD-05): the
#                                  parent sees DOWN :runtime_error and no
#                                  blob is left live (envelope custody)
#   S7  an 8-byte Blob send_moved  the same located kind fault at the raw
#       to `Process.receive_raw    receive line ("got a moved Blob/Socket
#       (u64)`                     FLIGHT for a `u64` receive"), never the
#                                  Blob's bytes returned as a `u64`; ends
#                                  only the child, as S6
#
# The receive-side relocation-DOMAIN refusal is not reachable from a program
# once the enqueue check exists (a foreign-domain region is copied, never
# delivered), and every way to inject one would ship a check bypass. It is
# defense in depth, covered by the kernel cell K6 and the runtime renderer test
# ("the region domain-mismatch fault names both domains and the receive type").
#
# Usage: script_fixtures/run_relocation_domain_proof.sh [extra `zap build` flags]
#   e.g. ... -Doptimize=ReleaseFast
# Uses $ZAP when set, else ./zig-out/bin/zap. The caller's environment
# (HOME, XDG_CACHE_HOME, ZAP_ZIG_LIB_DIR, ZAP_LIB_DIR) is passed through.
set -u
cd "$(dirname "$0")/.."

ZAP=${ZAP:-$(pwd)/zig-out/bin/zap}
PROOF_DIR=$(pwd)/script_fixtures/relocation_domain_proof
S6_SOURCE=lib/relocation_proof/wrong_kind_receive.zap
S7_SOURCE=lib/relocation_proof/raw_receive_flight.zap

fail=0
check() { # check "<desc>" "<haystack>" "<needle>"
  if printf '%s' "$2" | grep -qF -- "$3"; then echo "  PASS: $1"; else
    echo "  FAIL: $1"; echo "    expected to contain: $3"; fail=1; fi
}
refute() { # refute "<desc>" "<haystack>" "<needle>"
  if printf '%s' "$2" | grep -qF -- "$3"; then
    echo "  FAIL: $1"; echo "    expected NOT to contain: $3"; fail=1; else echo "  PASS: $1"; fi
}
expect_exit() { # expect_exit "<desc>" <actual> <expected>
  if [ "$2" -eq "$3" ]; then echo "  PASS: $1 (exit $2)"; else
    echo "  FAIL: $1 — exit $2, expected $3"; fail=1; fi
}
# The last counter line a fixture manager printed (cumulative counters).
last_counters() { # last_counters "<output>" "<manager name>"
  printf '%s\n' "$1" | grep -F "relocation-sentinel: $2 live_contexts=" | tail -1
}

# Build the proof binary once (every case lives in it).
build_proof() { # build_proof [extra zap-build flags...]
  ( cd "$PROOF_DIR" && rm -rf zap-out .zap-cache zap.lock && "$ZAP" build proof "$@" ) >/dev/null 2>&1
  BUILD_RC=$?
}

# Run one case; OUT/RC hold the result.
run_case() { # run_case <case>
  if [ "$BUILD_RC" -ne 0 ] || [ ! -s "$PROOF_DIR/zap-out/bin/relocation_proof" ]; then
    OUT="build of the proof binary failed (exit $BUILD_RC)"
    RC=125
    return
  fi
  OUT=$("$PROOF_DIR/zap-out/bin/relocation_proof" "$1" 2>&1)
  RC=$?
  echo "  ---- output of case $1 (exit $RC) ----"
  printf '%s\n' "$OUT" | sed 's/^/  | /' | tail -12
}

echo "============================================================"
echo " P1-PROG-03a — relocation-domain proof (third-party managers)"
echo "============================================================"
build_proof "$@"
if [ "$BUILD_RC" -eq 0 ]; then echo "  PASS: proof binary built"; else echo "  FAIL: proof binary build (exit $BUILD_RC)"; fail=1; fi

echo
echo "== S1: ARC -> Custom.ForeignRc (different domains: copy) =="
run_case s1
expect_exit "S1 exits cleanly" "$RC" 0
check  "S1 data verified, copied (no region move)" "$OUT" "S1 verified=true moves=0"
refute "S1 ForeignRc never saw a foreign region" "$OUT" "relocation-sentinel: foreign region"
check  "S1 ForeignRc counters: no foreign block or context" "$(last_counters "$OUT" Custom.ForeignRc)" "region_adopts=0 orphan_reclaims=0 foreign_regions=0 foreign_contexts=0"

echo
echo "== S2: Custom.ForeignRc -> ARC (different domains: copy) =="
run_case s2
expect_exit "S2 exits cleanly" "$RC" 0
check  "S2 data verified, copied (no region move)" "$OUT" "S2 verified=true moves=0"
refute "S2 ARC never adopted a foreign block" "$OUT" "corrupt LargeHeader magic"
check  "S2 the refused publish was rolled back by the sender's own re-adopt" "$(last_counters "$OUT" Custom.ForeignRc)" "region_detaches=1 region_adopts=1 orphan_reclaims=0 foreign_regions=0 foreign_contexts=0"

echo
echo "== S3: Custom.ForeignRc -> Custom.ForeignRc (one domain: moves) =="
run_case s3
expect_exit "S3 exits cleanly" "$RC" 0
check  "S3 data intact and the list MOVED" "$OUT" "S3 ready=true total=6000 moves=1"
check  "S3 ForeignRc adopted exactly one own-format region, no foreign context" "$(last_counters "$OUT" Custom.ForeignRc)" "region_detaches=1 region_adopts=1 orphan_reclaims=0 foreign_regions=0 foreign_contexts=0"

echo
echo "== S4: Custom.ForeignRc orphan (receiver killed with the move queued) =="
run_case s4
expect_exit "S4 exits cleanly" "$RC" 0
check  "S4 the move was delivered before the kill" "$OUT" "S4 delivered=true holder_down=killed"
refute "S4 the ARC manifest never reclaimed the ForeignRc orphan" "$OUT" "corrupt LargeHeader magic"
check  "S4 ForeignRc reclaimed the orphan itself, nothing leaked" "$(last_counters "$OUT" Custom.ForeignRc)" "live_contexts=0 region_detaches=1 region_adopts=0 orphan_reclaims=1 foreign_regions=0 foreign_contexts=0"

echo
echo "== S5: Custom.LegacyRc (no relocation domain: never admitted) =="
run_case s5_legacy
expect_exit "S5 LegacyRc -> LegacyRc exits cleanly" "$RC" 0
check  "S5 LegacyRc -> LegacyRc copied (a zero domain never matches)" "$OUT" "S5 ready=true total=6000 moves=0"
check  "S5 LegacyRc -> LegacyRc rolled its refused publish back (own re-adopt, no orphan)" "$(last_counters "$OUT" Custom.LegacyRc)" "region_detaches=1 region_adopts=1 orphan_reclaims=0 foreign_regions=0"
run_case s5_arc
expect_exit "S5 ARC -> LegacyRc exits cleanly" "$RC" 0
check  "S5 ARC -> LegacyRc copied, data verified" "$OUT" "S5 verified=true moves=0"
refute "S5 LegacyRc never saw a foreign region" "$OUT" "relocation-sentinel: foreign region"

echo
echo "== S6: a Blob at a \`receive [i64]\` (located kind fault) =="
run_case s6
S6_LINE=$(grep -n 'relocation-proof: S6 receive site' "$PROOF_DIR/$S6_SOURCE" | cut -d: -f1)
S6_LINE=$((S6_LINE + 1))
expect_exit "S6 ends only the faulting child (the program exits normally)" "$RC" 0
check  "S6 parent sees the child's DOWN with the fault's kind" "$OUT" "S6 receiver ended reason=runtime_error"
check  "S6 child's teardown reclaimed the held Blob flight" "$OUT" "S6 blobs live after=0"
refute "S6 child never continued past the fault" "$OUT" "S6 receiver finished="
check  "S6 names the wrong kind that arrived" "$OUT" "Process.receive got a moved Blob/Socket FLIGHT"
check  "S6 names the receive type" "$OUT" '`[i64]` receive'
check  "S6 says nothing was adopted" "$OUT" "nothing was adopted"
check  "S6 points at the receive site" "$OUT" "wrong_kind_receive.zap:$S6_LINE"
refute "S6 never fabricated a list from the Blob" "$OUT" "S6 received="
refute "S6 is not the bare ARC magic panic" "$OUT" "corrupt LargeHeader magic"

echo
echo "== S7: an 8-byte Blob at a \`Process.receive_raw(u64)\` (located kind fault) =="
run_case s7
S7_LINE=$(grep -n 'relocation-proof: S7 receive site' "$PROOF_DIR/$S7_SOURCE" | cut -d: -f1)
S7_LINE=$((S7_LINE + 1))
expect_exit "S7 ends only the faulting child (the program exits normally)" "$RC" 0
check  "S7 parent sees the child's DOWN with the fault's kind" "$OUT" "S7 receiver ended reason=runtime_error"
check  "S7 child's teardown reclaimed the held Blob flight" "$OUT" "S7 blobs live after=0"
refute "S7 child never continued past the fault" "$OUT" "S7 receiver finished="
check  "S7 names the wrong kind that arrived" "$OUT" "Process.receive got a moved Blob/Socket FLIGHT"
check  "S7 names the receive type" "$OUT" '`u64` receive'
check  "S7 says nothing was adopted" "$OUT" "nothing was adopted"
check  "S7 points at the receive site" "$OUT" "raw_receive_flight.zap:$S7_LINE"
refute "S7 never returned the Blob's bytes as a u64" "$OUT" "S7 received="

( cd "$PROOF_DIR" && rm -rf zap-out .zap-cache zap.lock )

echo
echo "============================================================"
if [ "$fail" -eq 0 ]; then
  echo " RESULT: all relocation-domain contracts PASS"
  exit 0
else
  echo " RESULT: FAILURES above"
  exit 1
fi
