#!/usr/bin/env bash
# Script-mode acceptance harness: `zap run <script.zap>` builds and runs a
# single-file script end to end. Each fixture is compiled from source (the
# script cache is redirected to a fresh private directory, so no cached binary
# can mask a compiler change) and must print its expected line and exit 0.
#
#   1) the smallest script: a top-level `main/1` that prints
#   2) a `for` comprehension in the top-level `main/1` (its `__for_N` helper)
#   3) a top-level `main/1` that calls the stdlib `Process` struct
#
# Usage: script_fixtures/run_script_mode_acceptance.sh
#
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built).
set -u
cd "$(dirname "$0")/.."

ZAP=${ZAP:-./zig-out/bin/zap}
export ZAP_LIB_DIR="$(pwd)/lib"

script_cache_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-script-mode-acceptance.XXXXXX")
trap 'rm -rf "$script_cache_dir"' EXIT
export ZAP_SCRIPT_CACHE_DIR="$script_cache_dir"

fail=0

run_fixture() {
  # run_fixture <description> <fixture.zap> <expected stdout line>
  local description=$1 fixture=$2 expected=$3 output code
  output=$("$ZAP" run "script_fixtures/$fixture" 2>&1)
  code=$?
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$expected"; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (exit $code, expected a line \"$expected\")"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  fi
}

echo "== script mode =="
run_fixture "trivial top-level main/1"            script_mode_trivial_main.zap    "script mode runs"
run_fixture "for comprehension in main/1"         script_mode_for_in_main.zap     "2,4,6"
run_fixture "stdlib Process call in main/1"       script_mode_process_in_main.zap "process self is stable"

if [ "$fail" -ne 0 ]; then
  echo "script-mode acceptance: FAIL"
  exit 1
fi
echo "script-mode acceptance: PASS"
