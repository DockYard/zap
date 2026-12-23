#!/usr/bin/env bash
# Script-mode acceptance harness: `zap run <script.zap>` builds and runs a
# single-file script end to end. Each fixture is compiled from source (the
# script cache is redirected to a fresh private directory, so no cached binary
# can mask a compiler change) and must print its expected line and exit 0.
#
#   1) the smallest script: a top-level `main/1` that prints
#   2) a `for` comprehension in the top-level `main/1` (its `__for_N` helper)
#   3) a top-level `main/1` that calls the stdlib `Process` struct
#   4) a `raise` nothing rescues, propagated into the top-level `main/1`: the
#      script must build, abort non-zero and print the raised error's crash
#      header, `** (<kind atom>) <message>` (`Kernel.abort_recoverable_raise/0`
#      must link), and its trace must not show the Kernel raise plumbing frame
#   5) a script that declares its own `use Server` struct (the generated
#      starters' `&zap_server_entry/0` callable must type-check)
#   6) the smallest script on a machine that never ran zap: an empty home
#      directory, a script in a directory below it, and none of the variables
#      that point zap at a library. zap must unpack its embedded Zig library
#      into the home directory before it can compile anything
#
# Every fixture compiles cleanly: an output line that starts a compiler
# diagnostic (`error:` or `error[<code>]:`) fails the fixture even when the
# expected line is printed and the exit status is right.
#
# Usage: script_fixtures/run_script_mode_acceptance.sh
#
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built).
set -u
cd "$(dirname "$0")/.."

ZAP=${ZAP:-./zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$(pwd)/$ZAP" ;;
esac
export ZAP_LIB_DIR="$(pwd)/lib"

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-script-mode-acceptance.XXXXXX")
trap 'rm -rf "$scratch_dir"' EXIT
export ZAP_SCRIPT_CACHE_DIR="$scratch_dir/script-cache"

fail=0

has_diagnostic_error_line() {
  # has_diagnostic_error_line <output>: true when a line starts a compiler
  # error diagnostic (`error: ...` or `error[Z9100]: ...`).
  printf '%s\n' "$1" | grep -qE '^error(\[[A-Za-z0-9]+\])?:'
}

run_fixture() {
  # run_fixture <description> <fixture.zap> <expected stdout line>
  local description=$1 fixture=$2 expected=$3 output code
  output=$("$ZAP" run "script_fixtures/$fixture" 2>&1)
  code=$?
  report_run "$description" "$expected" "$output" "$code"
}

run_fixture_on_new_machine() {
  # run_fixture_on_new_machine <description> <fixture.zap> <expected stdout line>
  local description=$1 fixture=$2 expected=$3 output code
  local home="$scratch_dir/home"
  # Not in the home directory itself: the library would lie under the working
  # directory (#169).
  mkdir -p "$home/project"
  cp "script_fixtures/$fixture" "$home/project/"
  output=$(cd "$home/project" && env -u ZAP_ZIG_LIB_DIR -u ZIG_LIB_DIR -u ZAP_LIB_DIR -u ZAP_SCRIPT_CACHE_DIR -u XDG_CACHE_HOME \
    HOME="$home" "$ZAP" run "$fixture" 2>&1)
  code=$?
  report_run "$description" "$expected" "$output" "$code"
  if ls "$home"/.cache/zap/embedded-zig-lib-v1/*/std/std.zig > /dev/null 2>&1; then
    echo "  PASS: $description unpacked the embedded Zig library"
  else
    echo "  FAIL: $description did not unpack the embedded Zig library"
    fail=1
  fi
}

report_run() {
  # report_run <description> <expected stdout line> <output> <exit status>
  local description=$1 expected=$2 output=$3 code=$4
  if has_diagnostic_error_line "$output"; then
    echo "  FAIL: $description (output has a compiler error line)"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  elif [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$expected"; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (exit $code, expected a line \"$expected\")"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  fi
}

run_abort_fixture() {
  # run_abort_fixture <description> <fixture.zap> <expected output line> [forbidden fragment]
  # The script must compile, then abort with a non-zero exit and print the
  # expected crash-header line. A build failure also exits non-zero, so the
  # header line is what tells an abort from a compile error. When a forbidden
  # fragment is given, no output line may contain it.
  local description=$1 fixture=$2 expected=$3 forbidden=${4:-} output code
  output=$("$ZAP" run "script_fixtures/$fixture" 2>&1)
  code=$?
  if has_diagnostic_error_line "$output"; then
    echo "  FAIL: $description (output has a compiler error line)"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  elif [ -n "$forbidden" ] && printf '%s\n' "$output" | grep -qF -- "$forbidden"; then
    echo "  FAIL: $description (output contains the forbidden fragment \"$forbidden\")"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  elif [ "$code" -ne 0 ] && printf '%s\n' "$output" | grep -qxF -- "$expected"; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (exit $code, expected a non-zero exit and a line \"$expected\")"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  fi
}

echo "== script mode =="
run_fixture "trivial top-level main/1"            script_mode_trivial_main.zap    "script mode runs"
run_fixture "for comprehension in main/1"         script_mode_for_in_main.zap     "2,4,6"
run_fixture "stdlib Process call in main/1"       script_mode_process_in_main.zap "process self is stable"
run_abort_fixture "uncaught raise in main/1"      script_mode_uncaught_raise_in_main.zap "** (runtime_error) uncaught from explode" "Kernel.do_"
run_fixture "script-declared use Server struct"   script_mode_use_server_struct.zap "use server script runs"
run_fixture_on_new_machine "first run on a machine" script_mode_trivial_main.zap  "script mode runs"

if [ "$fail" -ne 0 ]; then
  echo "script-mode acceptance: FAIL"
  exit 1
fi
echo "script-mode acceptance: PASS"
