#!/usr/bin/env bash
# Manifest incremental-daemon acceptance: the daemon opt-out is honored, and
# a build never executes a binary produced for a different build identity.
#
#   1) ZAP_NO_MANIFEST_DAEMON opts the invocation out of the daemon on every
#      path: after a fresh build and after a cached (snapshot-hit) build no
#      daemon process runs in the project and no daemon endpoint exists.
#      (The post-build warm step used to spawn a daemon regardless.)
#   2) With the daemon on, builds of different optimize modes in ONE project
#      directory each execute a binary of their own mode. A daemon used to
#      link into the shared zap-out/bin path; a later request for a mode
#      whose daemon was already warm then published, installed and executed
#      the binary another daemon had linked there.
#   3) Stopping the daemons leaves no daemon process, endpoint or private
#      link directory behind.
#
# The discriminator is emitted code (CD-21): the runtime's integer-overflow
# policy switches on Zig's `builtin.mode` of the compiled program, so an
# overflowing i64 `+` traps in Debug (`** (arithmetic_error) integer
# overflow`, non-zero exit) and wraps in ReleaseSmall (prints
# `-9223372036854775808`, exit 0).
#
# Usage: script_fixtures/run_manifest_daemon_identity_acceptance.sh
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
unset ZAP_NO_MANIFEST_DAEMON ZAP_ZEST_NO_ISOLATE ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-manifest-daemon-identity.XXXXXX")
project_dirs=()

shutdown_project_daemons() {
  # shutdown_project_daemons <project dir> — asks every daemon of the project
  # to exit and waits (up to 10 s) for the processes to end.
  local project_dir=$1 attempt
  (cd "$project_dir" && "$ZAP" __manifest-incremental-daemon-shutdown-all >/dev/null 2>&1)
  for attempt in $(seq 1 100); do
    [ -z "$(daemon_pids_in "$project_dir")" ] && return 0
    sleep 0.1
  done
  return 1
}

stop_project_daemons() {
  # stop_project_daemons <project dir> — shuts the project's daemons down and
  # kills any that did not exit (a failed run must not leave one running).
  local project_dir=$1 pid
  shutdown_project_daemons "$project_dir" && return 0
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

WRAPPED_VALUE=-9223372036854775808
TRAP_MESSAGE="(arithmetic_error) integer overflow"
TARGET=optimize_probe

fail=0
output=""
code=0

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

new_project() {
  # new_project <name> — a fresh copy of the probe project; prints its path.
  local project_dir="$scratch_dir/$1"
  cp -R script_fixtures/optimize_probe_project "$project_dir"
  echo "$project_dir"
}

run_in_project() {
  # run_in_project <project dir> <zap arguments...> — captures combined
  # output and exit code.
  local project_dir=$1
  shift
  output=$(cd "$project_dir" && "$ZAP" "$@" 2>&1)
  code=$?
}

run_installed_binary() {
  # run_installed_binary <project dir> — executes zap-out/bin/<target>.
  output=$(cd "$1" && "./zap-out/bin/$TARGET" 2>&1)
  code=$?
}

report_failure() {
  # report_failure <description> <reason>
  echo "  FAIL: $1 ($2, exit $code)"
  printf '%s\n' "$output" | tail -n 25 | sed 's/^/    | /'
  fail=1
}

expect_wrapped() {
  # expect_wrapped <description> — the program wrapped: ReleaseSmall compiled.
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$WRAPPED_VALUE"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"$WRAPPED_VALUE\" line"
  fi
}

expect_trapped() {
  # expect_trapped <description> — the program trapped: Debug compiled.
  if [ "$code" -ne 0 ] && printf '%s\n' "$output" | grep -qF -- "$TRAP_MESSAGE"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected a non-zero exit and \"$TRAP_MESSAGE\""
  fi
}

expect_no_daemon() {
  # expect_no_daemon <description> <project dir> — no daemon process runs in
  # the project and it holds no daemon endpoint, pid file or link directory.
  local description=$1 project_dir=$2 pids leftovers
  pids=$(daemon_pids_in "$project_dir")
  leftovers=$(cd "$project_dir" && ls -d .zap-cache/daemon/*.fifo .zap-cache/daemon/*.pid \
    .zap-cache/daemon/*.link 2>/dev/null)
  if [ -z "$pids" ] && [ -z "$leftovers" ]; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (daemon pids: ${pids:-none}; daemon files: ${leftovers:-none})"
    fail=1
  fi
}

echo "== 1) ZAP_NO_MANIFEST_DAEMON opts out of the daemon on every path =="
opt_out_project=$(new_project opt_out)
project_dirs+=("$opt_out_project")
ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$opt_out_project" run "$TARGET" -Doptimize=ReleaseSmall
expect_wrapped "opted-out fresh build runs its own mode"
expect_no_daemon "no daemon after an opted-out fresh build" "$opt_out_project"
ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$opt_out_project" run "$TARGET" -Doptimize=ReleaseSmall
expect_wrapped "opted-out cached build runs its own mode"
expect_no_daemon "no daemon after an opted-out cached build" "$opt_out_project"
stop_project_daemons "$opt_out_project"

echo "== 2) daemon on: alternating optimize modes in one project =="
shared_project=$(new_project shared)
project_dirs+=("$shared_project")
run_in_project "$shared_project" run "$TARGET" -Doptimize=Debug
expect_trapped "first Debug run traps"
run_in_project "$shared_project" run "$TARGET" -Doptimize=ReleaseSmall
expect_wrapped "first ReleaseSmall run wraps"
run_in_project "$shared_project" run "$TARGET" -Doptimize=Debug
expect_trapped "Debug run after a ReleaseSmall run traps"
run_in_project "$shared_project" run "$TARGET" -Doptimize=ReleaseSmall
expect_wrapped "ReleaseSmall run after a Debug run wraps"
run_in_project "$shared_project" build "$TARGET" -Doptimize=Debug
if [ "$code" -ne 0 ]; then
  report_failure "Debug build after the run sequence" "build failed"
else
  run_installed_binary "$shared_project"
  expect_trapped "installed binary of a Debug build traps"
fi

echo "== 3) stopping the daemons leaves nothing behind =="
shutdown_project_daemons "$shared_project"
expect_no_daemon "no daemon process, endpoint or link directory after shutdown" "$shared_project"

if [ "$fail" -ne 0 ]; then
  echo "manifest-daemon identity acceptance: FAIL"
  exit 1
fi
echo "manifest-daemon identity acceptance: PASS"
