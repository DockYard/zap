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
#   4) A watch session never publishes another identity's binary. A Debug
#      watch session runs while a foreground ReleaseSmall build installs its
#      binary at zap-out/bin; saving a source file without changing it (a
#      touch) then triggers a watch rebuild with nothing to relink. The watch
#      session used to link in place at zap-out/bin and publish that path,
#      the ReleaseSmall binary, into the Debug cache entry: the rebuild ran a
#      wrapping binary, and every later Debug build of the project hit the
#      poisoned entry. Now the session links into its own private directory,
#      installs zap-out/bin from its identity-keyed cache entry, runs that,
#      and removes the directory when it stops. The installed binary's
#      .zap-symbols sidecar travels with it: publish and install carry it,
#      so it matches the cache entry rather than the foreground build's.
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
watch_pids=()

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
  local project_dir pid
  for pid in "${watch_pids[@]+"${watch_pids[@]}"}"; do
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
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

WATCH_READY_LINE="[watching for changes...]"

watch_builds_in() {
  # watch_builds_in <watch log> — how many builds the watch session has
  # finished (each one ends with the ready line).
  grep -cxF -- "$WATCH_READY_LINE" "$1" 2>/dev/null
}

wait_for_watch_builds() {
  # wait_for_watch_builds <watch log> <watch pid> <count> — waits (up to
  # 15 min) until the session has finished <count> builds; fails if the
  # session exits first.
  local watch_log=$1 watch_pid=$2 count=$3 attempt
  for attempt in $(seq 1 4500); do
    [ "$(watch_builds_in "$watch_log")" -ge "$count" ] && return 0
    kill -0 "$watch_pid" 2>/dev/null || return 1
    sleep 0.2
  done
  return 1
}

watch_build_output() {
  # watch_build_output <watch log> <build number> — the output of the watch
  # session's <build number>th build (1 is the initial build), including the
  # program run that followed it, without the screen-clearing escapes the
  # session writes before each rebuild.
  awk -v build="$2" -v ready="$WATCH_READY_LINE" \
    '{ gsub(/\033\[2J\033\[H/, "") } $0 == ready { finished++; next } finished == build - 1' "$1"
}

expect_no_watch_link_directory() {
  # expect_no_watch_link_directory <description> <project dir> — no watch
  # session link directory is left in the project.
  local description=$1 project_dir=$2 leftovers
  leftovers=$(cd "$project_dir" && ls -d .zap-cache/watch/* 2>/dev/null)
  if [ -z "$leftovers" ]; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (left behind: $leftovers)"
    fail=1
  fi
}

expect_installed_symbols_match_cache() {
  # expect_installed_symbols_match_cache <description> <project dir> — the
  # installed binary has a .zap-symbols sidecar, byte-identical to the
  # sidecar of the artifact-cache entry it was installed from (the entry
  # whose binary is byte-identical to it). The program's crash reporter
  # loads <its own path>.zap-symbols, so a missing sidecar, or one another
  # build left there, misreports every crash.
  local description=$1 project_dir=$2 installed cached="" candidate
  installed="$project_dir/zap-out/bin/$TARGET"
  if [ ! -f "$installed.zap-symbols" ]; then
    echo "  FAIL: $description (no $TARGET.zap-symbols next to the installed binary)"
    fail=1
    return
  fi
  # Private link directories (daemon, watch session) are not cache entries.
  while IFS= read -r candidate; do
    if cmp -s "$candidate" "$installed"; then
      cached=$candidate
      break
    fi
  done < <(find "$project_dir/.zap-cache" -type f -name "$TARGET" \
    -not -path "$project_dir/.zap-cache/daemon/*" -not -path "$project_dir/.zap-cache/watch/*" 2>/dev/null)
  if [ -z "$cached" ]; then
    echo "  FAIL: $description (no artifact-cache entry holds the installed binary)"
    fail=1
  elif [ ! -f "$cached.zap-symbols" ]; then
    echo "  FAIL: $description (the cache entry $cached has no .zap-symbols sidecar)"
    fail=1
  elif ! cmp -s "$cached.zap-symbols" "$installed.zap-symbols"; then
    echo "  FAIL: $description (the installed sidecar differs from the cache entry's)"
    fail=1
  else
    echo "  PASS: $description"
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
  expect_installed_symbols_match_cache \
    "a daemon-served Debug build installs its own symbol table sidecar" "$shared_project"
fi

echo "== 3) stopping the daemons leaves nothing behind =="
shutdown_project_daemons "$shared_project"
expect_no_daemon "no daemon process, endpoint or link directory after shutdown" "$shared_project"

echo "== 4) a watch session never publishes another identity's binary =="
watch_project=$(new_project watch)
project_dirs+=("$watch_project")
watch_log="$scratch_dir/watch.log"
(cd "$watch_project" && exec "$ZAP" run "$TARGET" -Doptimize=Debug --watch) >"$watch_log" 2>&1 &
watch_pid=$!
watch_pids+=("$watch_pid")
if ! wait_for_watch_builds "$watch_log" "$watch_pid" 1; then
  output=$(cat "$watch_log")
  code=1
  report_failure "Debug watch session finishes its initial build" "no initial build"
else
  # The watch session reports a program's exit code only in its output.
  output=$(watch_build_output "$watch_log" 1)
  code=1
  expect_trapped "initial watch build runs a Debug binary"
  run_in_project "$watch_project" build "$TARGET" -Doptimize=ReleaseSmall
  if [ "$code" -ne 0 ]; then
    report_failure "foreground ReleaseSmall build during the watch session" "build failed"
  fi
  # Let any rebuild the foreground build might trigger finish before counting.
  sleep 2
  builds_before_save=$(watch_builds_in "$watch_log")
  # A save that changes no content still changes the watched directory
  # listing, so the session rebuilds, but it has nothing to relink. (A
  # comment edit relinks: the frontend invalidates the edited struct.)
  touch "$watch_project/lib/optimize_probe.zap"
  if ! wait_for_watch_builds "$watch_log" "$watch_pid" $((builds_before_save + 1)); then
    output=$(cat "$watch_log")
    code=1
    report_failure "watch session rebuilds after an unchanged save" "no rebuild"
  else
    output=$(watch_build_output "$watch_log" $((builds_before_save + 1)))
    code=1
    if printf '%s\n' "$output" | grep -qxF -- "$WRAPPED_VALUE"; then
      report_failure "watch rebuild runs a Debug binary" "the rebuild ran a wrapping binary"
    else
      expect_trapped "watch rebuild runs a Debug binary"
    fi
    run_installed_binary "$watch_project"
    expect_trapped "installed binary after the watch rebuild traps"
    expect_installed_symbols_match_cache \
      "the watch rebuild installs its own symbol table sidecar" "$watch_project"
  fi
fi
kill -TERM "$watch_pid" 2>/dev/null
wait "$watch_pid" 2>/dev/null
watch_status=$?
if [ "$watch_status" -eq 143 ]; then
  echo "  PASS: SIGTERM ends the watch session with the signal's status"
else
  echo "  FAIL: SIGTERM ends the watch session with the signal's status (status $watch_status, expected 143)"
  fail=1
fi
expect_no_watch_link_directory "stopping the watch session removes its link directory" "$watch_project"
run_in_project "$watch_project" run "$TARGET" -Doptimize=Debug
expect_trapped "Debug run after the watch session traps"
stop_project_daemons "$watch_project"

if [ "$fail" -ne 0 ]; then
  echo "manifest-daemon identity acceptance: FAIL"
  exit 1
fi
echo "manifest-daemon identity acceptance: PASS"
