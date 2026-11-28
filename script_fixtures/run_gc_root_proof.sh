#!/usr/bin/env bash
# P0-09 traced-heap admission proof (spec `p0-09-spec.md` §7.6; user decision
# Q1). A tracing collector is sound only where every root class (execution
# stack, registers, image globals, runtime roots) has a provider for the
# execution context that owns the heap. The compiler admits a TRACED manager
# (`Memory.GC` is the first-party one) only for such a target and execution
# model, before user code runs, and refuses every other selection with one
# class-based diagnostic.
#
# Until P0-09 CP4 admits the running fiber's stack segment (the kernel
# publishes it since CP3) together with the collector that consumes it,
# process fibers (concurrency on) have no execution-stack provider, so every
# TRACED selection with concurrency on is refused: as the manifest manager, at
# a per-spawn site and through the warm manifest daemon. With concurrency off, Memory.GC stays
# admitted on darwin and linux.
#
# Cells:
#   S2   manifest Memory.GC refused for freestanding, Windows and wasm32-wasi;
#        a per-spawn Memory.GC site refused at its source location for
#        x86_64-windows-gnu
#   Q1   native, concurrency on: manifest Memory.GC refused (explicit gate and
#        the opt-out default); a per-spawn Memory.GC site refused at its source
#        location
#   Q1c  native, concurrency off: Memory.GC admitted; the live-graph stress
#        keeps every live node (125250)
#   S5   daemon incremental: an edit that makes a spawn site select Memory.GC
#        is refused through the warm daemon, and reverting it builds again
#
# Every cell deletes the script cache first: the script cache is not keyed on
# the compiler, so a stale binary could otherwise mask a behaviour change.
#
# Usage: script_fixtures/run_gc_root_proof.sh
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built). A caller that
# isolates HOME inside a worktree also sets ZAP_ZIG_LIB_DIR; it is honoured.
set -u
cd "$(dirname "$0")/.."
repo_root=$(pwd)

ZAP=${ZAP:-$repo_root/zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$repo_root/$ZAP" ;;
esac
FIXTURES="$repo_root/script_fixtures/gc_root_proof"
export ZAP_LIB_DIR=${ZAP_LIB_DIR:-$repo_root/lib}
unset ZAP_NO_MANIFEST_DAEMON ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-gc-root-proof.XXXXXX")
project_dirs=()

fail=0
output=""
code=0

clear_script_cache() {
  rm -rf "${HOME}/.cache/zap/scripts" "${XDG_CACHE_HOME:-${HOME}/.cache}/zap/scripts" 2>/dev/null || true
}

daemon_pids_in() {
  # daemon_pids_in <project dir> — pids of manifest daemons whose working
  # directory is the project.
  local project_real pid
  project_real=$(cd "$1" && pwd -P)
  for pid in $(pgrep -f -- "__manifest-incremental-daemon" 2>/dev/null); do
    if lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | grep -qxF -- "n$project_real"; then
      echo "$pid"
    fi
  done
}

stop_project_daemons() {
  # stop_project_daemons <project dir> — asks the project's daemons to exit,
  # then kills any that did not (a failed run must not leave one running).
  local project_dir=$1 attempt pid
  (cd "$project_dir" && "$ZAP" __manifest-incremental-daemon-shutdown-all >/dev/null 2>&1)
  for attempt in $(seq 1 100); do
    [ -z "$(daemon_pids_in "$project_dir")" ] && return 0
    sleep 0.1
  done
  for pid in $(daemon_pids_in "$project_dir"); do
    kill -KILL "$pid" 2>/dev/null
  done
}

cleanup() {
  local project_dir
  for project_dir in "${project_dirs[@]+"${project_dirs[@]}"}"; do
    [ -d "$project_dir" ] && stop_project_daemons "$project_dir"
  done
  rm -rf "$scratch_dir"
}
trap cleanup EXIT

plain() {
  # plain <text> — strips ANSI colour escapes.
  printf '%s\n' "$1" | sed 's/\x1b\[[0-9;]*m//g'
}

report_failure() {
  # report_failure <description> <reason>
  echo "  FAIL: $1 ($2, exit $code)"
  plain "$output" | tail -n 25 | sed 's/^/    | /'
  fail=1
}

run_script() {
  # run_script <zap run arguments...> — a fresh script build and run;
  # captures combined output and exit code.
  clear_script_cache
  output=$(cd "$FIXTURES" && "$ZAP" run "$@" 2>&1 </dev/null)
  code=$?
}

expect_refused() {
  # expect_refused <description> <expected diagnostic text> — the build was
  # refused with exit 1 and the diagnostic names the target, the execution
  # model and the missing root classes.
  if [ "$code" -eq 1 ] && plain "$output" | grep -qF -- "$2"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 1 and \"$2\""
  fi
}

expect_located_refusal() {
  # expect_located_refusal <description> <expected diagnostic text> <file:line>
  # — the refusal is reported at the spawn site's source location.
  if [ "$code" -eq 1 ] && plain "$output" | grep -qF -- "$2" && plain "$output" | grep -qF -- "$3"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 1, \"$2\" and the location $3"
  fi
}

expect_output() {
  # expect_output <description> <expected stdout line> — exit 0 and the line.
  if [ "$code" -eq 0 ] && plain "$output" | grep -qxF -- "$2"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"$2\" line"
  fi
}

refusal_text() {
  # refusal_text <manager> <triple> <on|off> <classes>
  printf '%s cannot be selected for %s with concurrency %s: no root provider for %s; select a manager whose reclamation model is not TRACED' "$1" "$2" "$3" "$4"
}

host_triple() {
  local arch os
  case "$(uname -m)" in
    arm64|aarch64) arch=aarch64 ;;
    x86_64) arch=x86_64 ;;
    *) arch=$(uname -m) ;;
  esac
  case "$(uname -s)" in
    Darwin) os=macos-none ;;
    Linux) os=linux-gnu ;;
    *) os=$(uname -s) ;;
  esac
  echo "$arch-$os"
}

HOST=$(host_triple)
PER_SPAWN_SITE="per_spawn_gc.zap:35"

echo "============================================================"
echo " P0-09 — traced-heap admission (Memory.GC)"
echo "============================================================"

echo
echo "== S2: Memory.GC as the manifest manager on targets with no root provider =="
for target in x86_64-windows-gnu x86_64-windows-msvc; do
  run_script -Dmemory=Memory.GC -Dtarget=$target "$repo_root/script_fixtures/custom_manager_alloc.zap"
  expect_refused "Memory.GC refused for $target" \
    "$(refusal_text Memory.GC $target off "execution_stack, image_globals")"
done
# Freestanding: no first-party manager's source compiles there (std.heap has
# no page size for freestanding), so the build stops at the manager compile,
# before the driver can read the declared capabilities that admission needs.
# The refusal is still before any binary exists; admission's own freestanding
# verdict is pinned by the driver's D1 unit cell.
for target in x86_64-freestanding-none aarch64-freestanding-none; do
  run_script -Dmemory=Memory.GC -Dtarget=$target "$repo_root/script_fixtures/custom_manager_alloc.zap"
  expect_refused "Memory.GC refused for $target (no manager compiles there)" \
    "compilation of memory manager 'Memory.GC' failed"
done
run_script -Dmemory=Memory.GC -Dtarget=wasm32-wasi "$repo_root/script_fixtures/custom_manager_alloc.zap"
expect_refused "Memory.GC refused for wasm32-wasi" \
  "$(refusal_text Memory.GC wasm32-wasi off "execution_stack, registers, image_globals")"

echo
echo "== S2: a per-spawn Memory.GC site on a target with no root provider =="
run_script -Dtarget=x86_64-windows-gnu per_spawn_gc.zap
expect_located_refusal "per-spawn Memory.GC refused at its spawn site for x86_64-windows-gnu" \
  "$(refusal_text Memory.GC x86_64-windows-gnu off "execution_stack, image_globals")" "$PER_SPAWN_SITE"

echo
echo "== Q1: concurrency on ($HOST) — process fibers have no execution-stack provider =="
run_script -Dmemory=Memory.GC -Druntime-concurrency=on "$repo_root/script_fixtures/custom_manager_alloc.zap"
expect_refused "manifest Memory.GC refused with concurrency on" \
  "$(refusal_text Memory.GC "$HOST" on execution_stack)"
run_script -Dmemory=Memory.GC "$repo_root/script_fixtures/custom_manager_alloc.zap"
expect_refused "manifest Memory.GC refused under the opt-out concurrency default" \
  "$(refusal_text Memory.GC "$HOST" on execution_stack)"
run_script -Druntime-concurrency=on per_spawn_gc.zap
expect_located_refusal "per-spawn Memory.GC refused at its spawn site with concurrency on" \
  "$(refusal_text Memory.GC "$HOST" on execution_stack)" "$PER_SPAWN_SITE"

echo
echo "== Q1 control: concurrency off ($HOST) — Memory.GC admitted =="
run_script -Dmemory=Memory.GC -Druntime-concurrency=off -Doptimize=ReleaseFast "$repo_root/script_fixtures/gc_live_graph_stress.zap"
expect_output "Memory.GC keeps every live node across collections with concurrency off" "125250"

echo
echo "== S5: daemon incremental — an edit that selects Memory.GC per spawn =="
project_dir="$scratch_dir/daemon_project"
cp -R "$FIXTURES/daemon_project" "$project_dir"
project_dirs+=("$project_dir")
source_file="$project_dir/lib/gc_daemon_proof.zap"
output=$(cd "$project_dir" && "$ZAP" build gc_daemon_proof 2>&1 </dev/null); code=$?
if [ "$code" -eq 0 ]; then echo "  PASS: the Memory.Arena program builds (daemon warmed)"; else report_failure "initial build" "expected exit 0"; fi
sed -i.bak 's/summing_child\/0, Memory.Arena)/summing_child\/0, Memory.GC)/' "$source_file" && rm -f "$source_file.bak"
output=$(cd "$project_dir" && "$ZAP" build gc_daemon_proof 2>&1 </dev/null); code=$?
expect_located_refusal "the warm daemon refuses the edited Memory.GC spawn site" \
  "$(refusal_text Memory.GC "$HOST" on execution_stack)" "gc_daemon_proof.zap:16"
sed -i.bak 's/summing_child\/0, Memory.GC)/summing_child\/0, Memory.Arena)/' "$source_file" && rm -f "$source_file.bak"
output=$(cd "$project_dir" && "$ZAP" build gc_daemon_proof 2>&1 </dev/null && ./zap-out/bin/gc_daemon_proof 2>&1); code=$?
expect_output "reverting the edit builds and runs again" "10"
stop_project_daemons "$project_dir"

echo
echo "============================================================"
if [ "$fail" -eq 0 ]; then
  echo " RESULT: every traced-heap admission cell PASSES"
  exit 0
else
  echo " RESULT: FAILURES above"
  exit 1
fi
