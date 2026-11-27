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
#   S6  ForeignRc region at an     located fault: "relocation domain
#       ARC receive                mismatch", the ForeignRc (sender) and
#                                  PageBlock (receiver) domain ids, the
#                                  receive type, and the receive site
#
# Usage: script_fixtures/run_relocation_domain_proof.sh [extra `zap build` flags]
#   e.g. ... -Doptimize=ReleaseFast
# Uses $ZAP when set, else ./zig-out/bin/zap. The caller's environment
# (HOME, XDG_CACHE_HOME, ZAP_ZIG_LIB_DIR, ZAP_LIB_DIR) is passed through.
set -u
cd "$(dirname "$0")/.."

ZAP=${ZAP:-$(pwd)/zig-out/bin/zap}
PROOF_DIR=$(pwd)/script_fixtures/relocation_domain_proof
S6_SOURCE=lib/relocation_proof/cross_domain_receive.zap
FOREIGN_DOMAIN_HIGH=b6590404a99bdb43
FOREIGN_DOMAIN_LOW=e59c685351c5e1f8
# ZAP_RELOCATION_DOMAIN_PAGE_BLOCK_V1 (src/memory/abi.zig): ARC's and ORC's domain.
PAGE_BLOCK_DOMAIN_HIGH=fe91067948d2f9b3
PAGE_BLOCK_DOMAIN_LOW=2e980592b314a47e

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
check  "S5 LegacyRc -> LegacyRc detached no region" "$(last_counters "$OUT" Custom.LegacyRc)" "region_detaches=0 region_adopts=0"
run_case s5_arc
expect_exit "S5 ARC -> LegacyRc exits cleanly" "$RC" 0
check  "S5 ARC -> LegacyRc copied, data verified" "$OUT" "S5 verified=true moves=0"
refute "S5 LegacyRc never saw a foreign region" "$OUT" "relocation-sentinel: foreign region"

echo
echo "== S6: a ForeignRc region at an ARC receive (located fault) =="
run_case s6
S6_LINE=$(grep -n 'relocation-proof: S6 receive site' "$PROOF_DIR/$S6_SOURCE" | cut -d: -f1)
S6_LINE=$((S6_LINE + 1))
if [ "$RC" -eq 0 ]; then echo "  FAIL: S6 must fault, but exited 0"; fail=1; else echo "  PASS: S6 faulted (exit $RC)"; fi
check  "S6 names the failure" "$OUT" "relocation domain mismatch"
check  "S6 names the sender's domain (high half)" "$OUT" "$FOREIGN_DOMAIN_HIGH"
check  "S6 names the sender's domain (low half)" "$OUT" "$FOREIGN_DOMAIN_LOW"
check  "S6 names the receiver's PageBlock domain (high half)" "$OUT" "$PAGE_BLOCK_DOMAIN_HIGH"
check  "S6 names the receiver's PageBlock domain (low half)" "$OUT" "$PAGE_BLOCK_DOMAIN_LOW"
check  "S6 names the receive type" "$OUT" "[i64]"
check  "S6 points at the receive site" "$OUT" "cross_domain_receive.zap:$S6_LINE"
refute "S6 is not the bare ARC magic panic" "$OUT" "corrupt LargeHeader magic"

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
