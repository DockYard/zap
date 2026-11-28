#!/usr/bin/env bash
# Compile-failure reporting acceptance: a build that fails on a diagnosed
# error prints that diagnostic and exits 1 with nothing after it.
#
#   1) zap run <script> whose `main/1` has a type error: the type error is
#      printed; the build stops there. It used to go on to look up the root of
#      a program whose `main` had been dropped (`root ... names no function`
#      followed by a Zig error-return trace), and before that to hand the
#      program to the backend, whose missing-symbol failure surfaced as backend
#      output plus an internal-compiler-error report.
#   2) zap build <target> whose manifest root names no function: the
#      unresolved root is named with the file that declared it, and the build
#      exits 1. The diagnosed failure used to escape the CLI as a bare
#      `error: RootEntryUnresolved` plus a Zig error-return trace.
#
# The script cache is a fresh private directory and the manifest daemon is
# disabled, so no cached binary or warm daemon can mask a compiler change.
#
# Usage: script_fixtures/run_compile_failure_report_acceptance.sh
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
unset ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL ZAP_BACKTRACE

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-compile-failure-report.XXXXXX")
trap 'rm -rf "$scratch_dir"' EXIT
export ZAP_SCRIPT_CACHE_DIR="$scratch_dir/script-cache"

# Output that must never follow a diagnosed compile failure.
FORBIDDEN_FRAGMENTS=(
  "error: RootEntryUnresolved"
  "main.zig:"
  "compilation error(s)"
  "internal compiler error"
)

fail=0
output=""
code=0

expect_reported_failure() {
  # expect_reported_failure <description> <expected output line> [extra forbidden fragment]
  # The build must exit 1, print the expected diagnostic line, and print none
  # of the forbidden fragments.
  local description=$1 expected=$2 extra_forbidden=${3:-} fragment
  local forbidden=("${FORBIDDEN_FRAGMENTS[@]}")
  if [ -n "$extra_forbidden" ]; then forbidden+=("$extra_forbidden"); fi
  for fragment in "${forbidden[@]}"; do
    if printf '%s\n' "$output" | grep -qF -- "$fragment"; then
      echo "  FAIL: $description (output contains \"$fragment\", exit $code)"
      printf '%s\n' "$output" | tail -n 25 | sed 's/^/    | /'
      fail=1
      return
    fi
  done
  if [ "$code" -eq 1 ] && printf '%s\n' "$output" | grep -qF -- "$expected"; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (expected exit 1 and \"$expected\", exit $code)"
    printf '%s\n' "$output" | tail -n 25 | sed 's/^/    | /'
    fail=1
  fi
}

echo "== 1) zap run <script>: a type error in main/1 =="
output=$(NO_COLOR=1 "$ZAP" run script_fixtures/script_mode_type_error_in_main.zap 2>&1)
code=$?
expect_reported_failure "the type error is the last thing reported" \
  "error: this function returns the wrong type" "names no function"

echo "== 2) zap build <target>: a manifest root that names no function =="
project_dir="$scratch_dir/unresolved_root_project"
cp -R script_fixtures/unresolved_root_project "$project_dir"
output=$(cd "$project_dir" && NO_COLOR=1 "$ZAP" build unresolved_root 2>&1)
code=$?
(cd "$project_dir" && "$ZAP" __manifest-incremental-daemon-shutdown-all >/dev/null 2>&1)
expect_reported_failure "the unresolved root is reported once" \
  "error: root \`UnresolvedRoot.mian/1\` (declared in ./build.zap) names no function"

if [ "$fail" -ne 0 ]; then
  echo "compile-failure-report acceptance: FAIL"
  exit 1
fi
echo "compile-failure-report acceptance: PASS"
