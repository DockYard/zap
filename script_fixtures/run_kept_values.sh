#!/usr/bin/env bash
# Lists and maps that something keeps, in the release modes (#543, #571).
#
# A list or map is a value: whoever holds one keeps seeing what it holds,
# whatever becomes of the value that it came from. In release modes the compiler
# decides at many calls that nothing else refers to a list or map, and that the
# call may change it in place. A wrong decision changes a value under another
# name, and nothing stops the program. Debug leaves the decision to the reference
# count, so a suite that runs in Debug only cannot find that.
#
# Two suites run here in a release mode: test/kept_values_test.zap keeps values in
# every way there is, and test/replaced_calls_test.zap calls functions that call the
# runtime. The other cells run random programs: script_fixtures/kept_values/generate.py
# writes programs whose right results it knows, so each cell runs programs of its own.
#
# Whether a function may change its parameter in place depends on its callers, and the
# build daemon does not compile everything again. So one project is built three times,
# with an edit of only the callers in between, and then the first box of a type. In
# Debug as well: there the callers have to know which lists the other functions take
# over (#242).
#
# The programs run with the default manager in every optimize mode, and in ReleaseFast
# with two managers that change values in place by another rule: Memory.ORC (its counts
# carry more than the number of owners) and Memory.Arena (no counts: only where the
# compiler decided). Memory.Tracking gives each owner a copy of its own; it gets a cell
# when tuples with lists in them are right there (#549, #616).
#
# ReleaseSafe also notices a wrong decision that happens to do no harm: a binary with
# safety checks looks at the reference count where it changes a value on the
# compiler's word, and stops (`ArcRuntime.expectSoleOwner`). So the suites run there.
#
# Usage: script_fixtures/run_kept_values.sh [first seed]
#   CELLS="Memory.ARC:ReleaseFast ..."  other cells, one program each
#   PROGRAMS=n                          so many programs in each cell
#   FUNCTIONS=n CASES=n                 their size
#   JOBS=n                              so many at a time, 6 by default
#   KEEP=directory                      keeps the programs that fail there
# Uses `$ZAP` when set, else `zig-out/bin/zap`.
#
# Cores: 6
set -u
cd "$(dirname "$0")/.."
repo_root=$(pwd)
. script_fixtures/manifest_daemons.sh

ZAP=${ZAP:-$repo_root/zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$repo_root/$ZAP" ;;
esac
export ZAP ZAP_LIB_DIR=${ZAP_LIB_DIR:-$repo_root/lib}
export ZAP_NO_MANIFEST_DAEMON=1

first_seed=${1:-1}
CELLS=${CELLS:-Memory.ARC:Debug Memory.ARC:ReleaseSafe Memory.ARC:ReleaseFast Memory.ARC:ReleaseSmall Memory.ORC:ReleaseFast Memory.Arena:ReleaseFast}
PROGRAMS=${PROGRAMS:-1}
export FUNCTIONS=${FUNCTIONS:-30} CASES=${CASES:-40} KEEP=${KEEP:-}

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-kept-values.XXXXXX")
cleanup() {
  local project_dir
  for project_dir in "$scratch_dir"/warm-*/; do
    [ -d "$project_dir/.zap-cache/daemon" ] && stop_project_daemons "$project_dir"
  done
  rm -rf "$scratch_dir"
}
trap cleanup EXIT
trap 'exit 143' TERM INT
export scratch_dir

run_program() {
  # run_program <manager> <mode> <program> <output>
  ZAP_SCRIPT_CACHE_DIR=$4.cache timeout 900 "$ZAP" run "-Dmemory=$1" "-Doptimize=$2" "$3" > "$4" 2>&1 < /dev/null
  local code=$?
  rm -rf "$4.cache"
  return "$code"
}

show_output() {
  sed 's/\x1b\[[0-9;]*m//g' "$1" | grep -v '^$\|invoking LLD' | head -n "${2:-20}" | cut -c1-240 | sed 's/^/    | /'
}

suite_cell() {
  # suite_cell <suite>
  local code=0 output
  output=$scratch_dir/$(basename "$1" .zap).log
  timeout 900 "$ZAP" test -Druntime-concurrency=on -Doptimize=ReleaseSafe "$1" > "$output" 2>&1 < /dev/null || code=$?
  if [ "$code" -eq 0 ] && grep -qE '^[0-9]+ tests, 0 failures' "$output"; then
    echo "  PASS: ReleaseSafe, $1: $(grep -E '^[0-9]+ tests' "$output")"
    return 0
  fi
  echo "  FAIL: ReleaseSafe, $1 (exit $code)"
  show_output "$output" 60
  return 1
}

warm_cell() {
  # warm_cell <mode>
  local mode=$1 project=$scratch_dir/warm-$1 output=$scratch_dir/warm-$1.log
  local caller=$project/lib/warm.zap version code
  cp -R script_fixtures/kept_values/warm "$project"
  for version in 1 2 3; do
    code=0
    case $version in
      1) printf '%s\n' "taken 9 9" "looped 7 7" "method 6 6" "boxed 1 5" > "$output.wanted" ;;
      2) sed 's/, List.get(changed, 0), /, List.get(given, 0), /' "$caller" > "$output.edited"
        printf '%s\n' "taken 1 9" "looped 1 7" "method 1 6" "boxed 1 5" > "$output.wanted" ;;
      3) sed 's/Change.change(%Fixed{number: 5}, Warm.list())/Warm.through(%Fixed{number: 5}, given)/' "$caller" > "$output.edited" ;;
    esac
    if [ "$version" -gt 1 ]; then
      ! cmp -s "$output.edited" "$caller" || code=1
      cat "$output.edited" > "$caller"
    fi
    (cd "$project" && env -u ZAP_NO_MANIFEST_DAEMON timeout 900 "$ZAP" run warm "-Doptimize=$mode") > "$output" 2>&1 < /dev/null || code=$?
    if [ "$code" -ne 0 ] || ! grep -E '^(taken|looped|method|boxed) ' "$output" | cmp -s - "$output.wanted"; then
      echo "  FAIL: $mode, build $version of a project whose callers are edited (exit $code), expected $(tr '\n' ',' < "$output.wanted")"
      show_output "$output"
      return 1
    fi
  done
  echo "  PASS: $mode, three builds of a project whose callers are edited"
}

generated_cell() {
  # generated_cell <seed> <manager:mode>
  local seed=$1 manager=${2%:*} mode=${2#*:} code=0
  local program=$scratch_dir/kept_values_$seed.zap output=$scratch_dir/$seed.log
  python3 -I script_fixtures/kept_values/generate.py "$seed" "$FUNCTIONS" "$CASES" > "$program" || code=$?
  [ "$code" -ne 0 ] || run_program "$manager" "$mode" "$program" "$output" || code=$?
  if [ "$code" -eq 0 ] && grep -qxF "$CASES cases, 0 wrong" "$output"; then
    echo "  PASS: $manager, $mode, seed $seed: $CASES cases"
    return 0
  fi
  echo "  FAIL: $manager, $mode (exit $code): generate.py $seed $FUNCTIONS $CASES"
  show_output "$output"
  [ -z "$KEEP" ] || cp "$program" "$KEEP/"
  return 1
}
export -f run_program show_output suite_cell warm_cell generated_cell

fail=0
echo "== two suites, an edited project, and random programs that keep, hand on and change lists and maps =="
{
  echo "suite_cell test/kept_values_test.zap"
  echo "suite_cell test/replaced_calls_test.zap"
  echo "warm_cell Debug"
  echo "warm_cell ReleaseFast"
  echo "warm_cell ReleaseSafe"
  seed=$first_seed
  for cell in $CELLS; do
    for ((program = 0; program < PROGRAMS; program++)); do
      echo "generated_cell $seed $cell"
      seed=$((seed + 1))
    done
  done
} > "$scratch_dir/cells"
xargs -P "${JOBS:-6}" -L 1 bash -c '"$@"' _ < "$scratch_dir/cells" || fail=1

echo
if [ "$fail" -eq 0 ]; then
  echo "RESULT: every value stayed as it was"
else
  echo "RESULT: FAILURES above"
fi
exit "$fail"
