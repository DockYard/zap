#!/usr/bin/env bash
# P0-01 T8 root exit status proof: an image whose root process did not end
# normally must never exit 0.
#
# The driver joins the root (`zap_proc_run_until_exit`) and reads how it
# ended (`zap_proc_root_exit_category`): normal, abnormal, or unjoined (the
# join observed no root exit). Only `normal` is success. A deadlock the
# scheduler detects and stops on leaves the root unjoined: the seeded
# simulator (`ZAP_SCHED_SEED`) always stops, and the production pool stops
# under `ZAP_DEADLOCK_ACTION=stop`. Before this fix only `abnormal` exited
# non-zero, so a deadlocked seed exited 0 and blinded seed sweeps.
#
#   R1  clean root, seeded simulator           exit 0 (control)
#   R2  clean root, production pool            exit 0 (control)
#   R3  deadlocked root, seeded simulator      exit 1   (red before: 0)
#   R4  deadlocked root, production pool with  exit 1   (red before: 0)
#       ZAP_DEADLOCK_ACTION=stop
#
# Each fixture prints a line before it can deadlock, so a runtime exit is
# told apart from a build failure (which also exits non-zero).
#
# Usage: script_fixtures/run_root_exit_status_proof.sh
# Uses $ZAP when set, else ./zig-out/bin/zap. The caller's environment
# (HOME, XDG_CACHE_HOME, ZAP_ZIG_LIB_DIR, ZAP_LIB_DIR) is passed through.
set -u
cd "$(dirname "$0")/.."

ZAP=${ZAP:-$(pwd)/zig-out/bin/zap}
FIXTURES=script_fixtures/root_exit_status

script_cache_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-root-exit-status.XXXXXX")
trap 'rm -rf "$script_cache_dir"' EXIT
export ZAP_SCRIPT_CACHE_DIR="$script_cache_dir"

fail=0

run_case() {
  # run_case <description> <fixture.zap> <expected exit> <expected line> [env assignments...]
  local description=$1 fixture=$2 expected_exit=$3 expected_line=$4 output code
  shift 4
  output=$(env "$@" timeout 300 "$ZAP" run "$FIXTURES/$fixture" 2>&1)
  code=$?
  if [ "$code" -eq "$expected_exit" ] && printf '%s\n' "$output" | grep -qxF -- "$expected_line"; then
    echo "  PASS: $description (exit $code)"
  else
    echo "  FAIL: $description (exit $code, expected exit $expected_exit and a line \"$expected_line\")"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  fi
}

echo "== root exit status (P0-01 T8) =="
run_case "R1 clean root, seeded simulator" clean_root.zap 0 "root received its own message" ZAP_SCHED_SEED=1
run_case "R2 clean root, production pool" clean_root.zap 0 "root received its own message" ZAP_DEADLOCK_ACTION=stop
run_case "R3 deadlocked root, seeded simulator" deadlocked_root.zap 1 "root waits for a message nobody sends" ZAP_SCHED_SEED=1
run_case "R4 deadlocked root, production pool (stop on deadlock)" deadlocked_root.zap 1 "root waits for a message nobody sends" ZAP_DEADLOCK_ACTION=stop

if [ "$fail" -ne 0 ]; then
  echo "RESULT: root exit status proof FAIL"
  exit 1
fi
echo "RESULT: root exit status proof PASS"
