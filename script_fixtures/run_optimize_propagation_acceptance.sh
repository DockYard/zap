#!/usr/bin/env bash
# Optimize-mode propagation acceptance (CD-21): the `-Doptimize` mode given
# to `zap run <script.zap>`, `zap test <file.zap>` and a manifest
# `zap run <target>` reaches code generation of the emitted program.
#
# The discriminator is emitted code, not binary size. The runtime's
# integer-overflow policy switches on Zig's `builtin.mode` of the compiled
# program, so an overflowing i64 `+` shows which mode was compiled:
#
#   Debug / ReleaseSafe:        traps — `** (arithmetic_error) integer overflow`,
#                               non-zero exit
#   ReleaseFast / ReleaseSmall: wraps — prints `-9223372036854775808`, exit 0
#
#   1) zap run <script>: -Doptimize before the script path selects the mode;
#      a custom -D option is rejected (script mode has no manifest)
#   2) zap test <file>: -Doptimize AFTER the test path selects the mode
#      (it used to be forwarded to the test binary, which ignores it, so the
#      build silently stayed Debug)
#   3) zap test <file>: -Doptimize before the test path, all four modes; a
#      custom -D option is rejected exactly like script mode (single-file
#      test has no manifest either, so a typo such as -Doptimise= must not
#      be accepted while the build silently stays Debug)
#   4) zap test <file>: tokens after `--` still reach the test binary
#   5) zap test <file>: a stray token after the test path is a usage error,
#      never silently forwarded
#   6) manifest zap run <target>: -Doptimize after the target selects the
#      mode, also beside a custom -D option
#
# The harness uses one fresh private script cache for its whole run, so no
# binary from an earlier run can mask a compiler change; within the run a
# repeated build identity is a cache hit by design. The manifest daemon is
# disabled.
#
# Usage: script_fixtures/run_optimize_propagation_acceptance.sh
#
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built).
set -u
cd "$(dirname "$0")/.."
repo_root=$(pwd)

ZAP=${ZAP:-./zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$repo_root/$ZAP" ;;
esac
export ZAP_LIB_DIR="$repo_root/lib"
export ZAP_NO_MANIFEST_DAEMON=1
unset ZAP_ZEST_NO_ISOLATE ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-optimize-propagation.XXXXXX")
trap 'rm -rf "$scratch_dir"' EXIT
export ZAP_SCRIPT_CACHE_DIR="$scratch_dir/script-cache"

TEST_PROBE=script_fixtures/optimize_mode_probe_test.zap
RUN_TRAP_PROBE=script_fixtures/phase_1_5_overflow_trap.zap
RUN_WRAP_PROBE=script_fixtures/phase_1_5_overflow_wrap.zap
WRAPPED_VALUE=-9223372036854775808
TRAP_MESSAGE="(arithmetic_error) integer overflow"

fail=0
output=""
code=0

run_zap() {
  # run_zap <zap arguments...> — captures combined output and exit code.
  output=$("$ZAP" "$@" 2>&1)
  code=$?
}

report_failure() {
  # report_failure <description> <reason>
  echo "  FAIL: $1 ($2, exit $code)"
  printf '%s\n' "$output" | tail -n 25 | sed 's/^/    | /'
  fail=1
}

expect_wrapped() {
  # expect_wrapped <description> — the program wrapped: fast mode compiled.
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$WRAPPED_VALUE"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"$WRAPPED_VALUE\" line"
  fi
}

expect_trapped() {
  # expect_trapped <description> — the program trapped: safe mode compiled.
  if [ "$code" -ne 0 ] && printf '%s\n' "$output" | grep -qF -- "$TRAP_MESSAGE"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected a non-zero exit and \"$TRAP_MESSAGE\""
  fi
}

expect_output_line() {
  # expect_output_line <description> <exact line>
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$2"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"$2\" line"
  fi
}

expect_usage_error() {
  # expect_usage_error <description> <diagnostic substring>
  if [ "$code" -ne 0 ] && printf '%s\n' "$output" | grep -qF -- "$2" \
    && ! printf '%s\n' "$output" | grep -qF -- "tests, "; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected a non-zero exit, \"$2\", and no test run"
  fi
}

echo "== 1) zap run <script>: -Doptimize before the script path =="
run_zap run -Doptimize=Debug "$RUN_TRAP_PROBE"
expect_trapped "Debug script traps on i64 overflow"
run_zap run -Doptimize=ReleaseSmall "$RUN_WRAP_PROBE"
expect_wrapped "ReleaseSmall script wraps on i64 overflow"
run_zap run -Dfeature=on -Doptimize=ReleaseSmall "$RUN_WRAP_PROBE"
expect_usage_error "script mode rejects a custom -D option" "unknown build flag key 'feature'"

echo "== 2) zap test <file>: -Doptimize after the test path =="
run_zap test "$TEST_PROBE" -Doptimize=ReleaseSmall
expect_wrapped "ReleaseSmall after the path wraps"

echo "== 3) zap test <file>: -Doptimize before the test path =="
run_zap test -Doptimize=ReleaseSmall "$TEST_PROBE"
expect_wrapped "ReleaseSmall wraps"
run_zap test -Doptimize=ReleaseFast "$TEST_PROBE"
expect_wrapped "ReleaseFast wraps"
run_zap test -Doptimize=ReleaseSafe "$TEST_PROBE"
expect_trapped "ReleaseSafe traps"
run_zap test -Doptimize=Debug "$TEST_PROBE"
expect_trapped "Debug traps"
run_zap test -Dfeature=on -Doptimize=ReleaseSmall "$TEST_PROBE"
expect_usage_error "single-file test rejects a custom -D option" "unknown build flag key 'feature'"
run_zap test "$TEST_PROBE" -Doptimise=ReleaseSmall
expect_usage_error "single-file test rejects a misspelled build flag" "unknown build flag key 'optimise'"

echo "== 4) zap test <file>: tokens after -- reach the test binary =="
run_zap test "$TEST_PROBE" -Doptimize=ReleaseSmall -- --timeout 4321
expect_output_line "Zest receives --timeout after --" "Timeout: 4321ms"

echo "== 5) zap test <file>: stray token after the test path =="
run_zap test "$TEST_PROBE" -Doptimize=ReleaseSmall --timeout 4321
expect_usage_error "stray --timeout is rejected, not forwarded" "unexpected argument: --timeout"

echo "== 6) manifest zap run <target>: -Doptimize after the target =="
# Each cell builds in its own copy of the project, so no cell can be served
# by another cell's caches. The daemon is disabled here; alternating modes
# in ONE project directory, with the daemon on, are covered by
# run_manifest_daemon_identity_acceptance.sh. The shutdown after each cell
# only guarantees that a regression which spawns a daemon anyway cannot
# leave one running.
project_cell=0
run_manifest_cell() {
  # run_manifest_cell <zap run arguments...> — a fresh project copy per cell.
  project_cell=$((project_cell + 1))
  local project_dir="$scratch_dir/optimize_probe_project_$project_cell"
  cp -R script_fixtures/optimize_probe_project "$project_dir"
  output=$(cd "$project_dir" && "$ZAP" run optimize_probe "$@" 2>&1)
  code=$?
  (cd "$project_dir" && "$ZAP" __manifest-incremental-daemon-shutdown-all >/dev/null 2>&1)
}
run_manifest_cell -Doptimize=ReleaseSmall
expect_wrapped "ReleaseSmall manifest build wraps"
run_manifest_cell -Doptimize=Debug
expect_trapped "Debug manifest build traps"
run_manifest_cell -Dfeature=on -Doptimize=ReleaseSmall
expect_wrapped "ReleaseSmall manifest build beside a custom -D option wraps"

if [ "$fail" -ne 0 ]; then
  echo "optimize-propagation acceptance: FAIL"
  exit 1
fi
echo "optimize-propagation acceptance: PASS"
