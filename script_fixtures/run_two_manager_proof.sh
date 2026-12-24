#!/usr/bin/env bash
# Programs with two memory managers: the manifest's, and the one that a child
# process is spawned with (docs/memory-manager-abi.md section 10.5).
#
# The runtime is compiled once, for the manifest's manager. What it does with
# the cells of a process must still go to that process's own manager and follow
# that manager's memory model.
#
# `Custom.BulkArena` (custom_manager_proof) is the witness. It panics when it is
# handed the context of another manager, and it reports how many blocks each of
# its heaps handed out.
#
# Cells:
#   T1  a Custom.BulkArena child takes every one of its cells from its own heap:
#       as many blocks under a Memory.ARC manifest as in a program where
#       Custom.BulkArena is the only manager (Debug and ReleaseFast)
#       The runtime's own loops grow one list there: a child that takes a
#       thousand elements from String.split, Map.keys, Map.values and List.uniq
#       takes a handful of blocks, not one per element
#   T2  the other way round: Memory.ARC, Memory.ORC and Memory.Tracking children
#       of a Custom.BulkArena program, and of a Custom.TrackingPool program, never
#       reach the manifest's manager with their contexts (Debug and ReleaseFast)
#   T3  test/concurrency/per_process_value_semantics_test.zap passes with a
#       manifest manager of every memory model. `scripts/remote.sh suites` runs
#       it with Memory.ARC in Debug, this script with the other two. In
#       ReleaseFast it runs with Memory.Tracking only: T1 has a refcounted
#       manifest there and T2 a bulk one, and one compilation of the suite takes
#       minutes.
#
# The cells run side by side, each with a copy of the project, and a build uses
# about one core. `scripts/remote.sh accept` keeps as many free for this script:
# Cores: 7
#
# Usage: script_fixtures/run_two_manager_proof.sh
# Uses `$ZAP` when set, else `zig-out/bin/zap`.
set -u
cd "$(dirname "$0")/.."
repo_root=$(pwd)

ZAP=${ZAP:-$repo_root/zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$repo_root/$ZAP" ;;
esac
export ZAP_LIB_DIR=${ZAP_LIB_DIR:-$repo_root/lib}
export ZAP_NO_MANIFEST_DAEMON=1

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-two-manager-proof.XXXXXX")
trap 'rm -rf "$scratch_dir"' EXIT
export ZAP_SCRIPT_CACHE_DIR=$scratch_dir/script-cache

fail=0
output=""
code=0

pass() { echo "  PASS: $1"; }

report_failure() {
  # report_failure <description> <reason>
  echo "  FAIL: $1 ($2, exit $code)"
  printf '%s\n' "$output" | sed 's/\x1b\[[0-9;]*m//g' | tail -n 25 | sed 's/^/    | /'
  fail=1
}

make_project() {
  # The project of this proof with the managers of the other one, for one cell.
  project_dir=$(mktemp -d "$scratch_dir/project.XXXXXX")
  cp -R script_fixtures/two_manager_proof/. "$project_dir/"
  mkdir -p "$project_dir/lib/custom" "$project_dir/src/custom"
  cp script_fixtures/custom_manager_proof/lib/custom/*.zap "$project_dir/lib/custom/"
  cp -R script_fixtures/custom_manager_proof/src/custom/. "$project_dir/src/custom/"
}

build_and_run() {
  # build_and_run <target> <manifest manager> <mode> — the combined output and
  # the exit code of the program, or of a build that failed.
  output=$(cd "$project_dir" && rm -rf zap-out .zap-cache && "$ZAP" build "$1" "-Dmemory=$2" "-Doptimize=$3" 2>&1 </dev/null)
  code=$?
  [ "$code" -eq 0 ] || return
  output=$(BULK_ARENA_REPORT=1 "$project_dir/zap-out/bin/$1" 2>&1 </dev/null)
  code=$?
}

expect_lines() {
  # expect_lines <description> <line>... — exit 0 and every line.
  local description=$1 line
  shift
  for line in "$@"; do
    if [ "$code" -ne 0 ] || ! printf '%s\n' "$output" | grep -qxF -- "$line"; then
      report_failure "$description" "expected exit 0 and a \"$line\" line"
      return
    fi
  done
  pass "$description"
}

blocks_of_heap() {
  # blocks_of_heap <number> — what the witness reported for that heap.
  printf '%s\n' "$output" | sed -n "s/^bulk-arena: heap $1: \([0-9]*\) blocks\$/\1/p"
}

own_heap_cell() {
  # own_heap_cell <mode> — T1
  local mode=$1 expected_blocks child_blocks
  echo "== T1: a Custom.BulkArena child takes its cells from its own heap ($mode) =="
  make_project
  # Alone, the manager has four heaps in this order: the driver thread's, the
  # root process's and those of the two children.
  build_and_run witness_child Custom.BulkArena "$mode"
  expect_lines "the program works with Custom.BulkArena alone" \
    "Custom.BulkArena child: 104" "Custom.BulkArena child with lists of the runtime: 4000"
  expected_blocks=$(blocks_of_heap 3)
  build_and_run witness_child Memory.ARC "$mode"
  expect_lines "the children work under a Memory.ARC manifest" \
    "Custom.BulkArena child: 104" "Custom.BulkArena child with lists of the runtime: 4000"
  child_blocks=$(blocks_of_heap 1)
  if [ -n "$child_blocks" ] && [ "$child_blocks" = "$expected_blocks" ]; then
    pass "every cell of the child comes from its own manager ($child_blocks blocks)"
  else
    report_failure "every cell of the child comes from its own manager" \
      "expected ${expected_blocks:-no} blocks as with Custom.BulkArena alone, the child's heap handed out ${child_blocks:-none}"
  fi

  child_blocks=$(blocks_of_heap 2)
  if [ -n "$child_blocks" ] && [ "$child_blocks" -lt 100 ]; then
    pass "the runtime grows its own lists in place ($child_blocks blocks)"
  else
    report_failure "the runtime grows its own lists in place" \
      "expected fewer than 100 blocks, the child's heap handed out ${child_blocks:-none}"
  fi
}

manifest_manager_cell() {
  # manifest_manager_cell <mode> — T2
  local mode=$1
  echo "== T2: other managers' children in a program of a custom manager ($mode) =="
  make_project
  build_and_run first_party_children Custom.BulkArena "$mode"
  expect_lines "the manifest's manager never gets a child's context" \
    "Memory.ARC child: 104" "Memory.ORC child: 104" "Memory.Tracking child: 104"
  # Custom.TrackingPool frees each block, so the runtime also frees in the child.
  build_and_run first_party_children Custom.TrackingPool "$mode"
  expect_lines "nor does a manifest's manager that frees each block" \
    "Memory.ARC child: 104" "Memory.ORC child: 104" "Memory.Tracking child: 104"
}

value_cell() {
  # value_cell <manifest manager> <mode> — T3
  local manager=$1 mode=$2
  echo "== T3: values stay as they are ($manager manifest, $mode) =="
  output=$("$ZAP" test "-Dmemory=$manager" -Druntime-concurrency=on "-Doptimize=$mode" \
    test/concurrency/per_process_value_semantics_test.zap 2>&1 </dev/null)
  code=$?
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qE '^[0-9]+ tests, 0 failures'; then
    pass "the value suite"
  else
    report_failure "the value suite" "expected exit 0 and no failures"
  fi
}

cells=0
pids=()
start_cell() {
  # start_cell <function> <argument>... — runs beside the others, into a log.
  ("$@"; exit "$fail") > "$scratch_dir/cell-$cells.log" 2>&1 &
  pids+=("$!")
  cells=$((cells + 1))
}

echo "============================================================"
echo " Two memory managers in one program"
echo "============================================================"

for mode in Debug ReleaseFast; do
  start_cell own_heap_cell "$mode"
  start_cell manifest_manager_cell "$mode"
done
start_cell value_cell Memory.Arena Debug
start_cell value_cell Memory.Tracking Debug
start_cell value_cell Memory.Tracking ReleaseFast
for ((cell = 0; cell < cells; cell++)); do
  wait "${pids[$cell]}" || fail=1
  echo
  cat "$scratch_dir/cell-$cell.log"
done

echo
echo "============================================================"
if [ "$fail" -eq 0 ]; then
  echo " RESULT: every process keeps to its own manager"
  exit 0
else
  echo " RESULT: FAILURES above"
  exit 1
fi
