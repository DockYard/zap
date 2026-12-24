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
#      A copy of that project works like a fresh one, also when it is copied
#      over another project whose daemon runs (#112). The copied pid file used
#      to name the daemon of the original, which then got the signal, and
#      every build of the copy failed.
#      Stopping the daemons leaves no daemon process, endpoint or private
#      link directory behind.
#   3) A watch session never publishes another identity's binary. A Debug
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
#   4) Two builds of one project at once share one daemon (#487, #112). The
#      second one used to give up on the daemon that was busy with the first
#      one's build, end it, and fail with a bare DaemonTerminationFailed.
#   5) A daemon that cannot start is reported with its log, not with the name
#      of a Zig error (#487).
#   6) A daemon outlives the zap binary it was started from (#495): it goes on
#      when the same zap is installed again, and a different zap gets a daemon
#      of its own. The daemon used to look its binary up again whenever it set
#      up its session, for example after a source file was added, and on Linux
#      every such build then failed with CompilerExecutableCanonicalizationFailed.
#   7) A cross build outlives it as well: it starts Clang's assembler from the
#      zap that is running, not from what is at its path by then.
#   8) A build without the daemon publishes and runs its own program, whatever
#      else is built meanwhile (#113). It used to link in place at zap-out/bin,
#      publish what was there, and run what was there after that. When another
#      mode was built in between, that was the other mode's program, and it
#      stayed in the cache as this one's.
#   9) A program that asks for its target gets the one that it is compiled for,
#      with the daemon, without it and in a watch session (#584). A session
#      used to take the name of the manifest's target for it. `default` was
#      this machine then, also in a cross build, and any other name was no
#      target at all: `@target` did not compile, and nobody looked whether the
#      target has what the program needs.
#
# The discriminator is emitted code (CD-21): the runtime's integer-overflow
# policy switches on Zig's `builtin.mode` of the compiled program, so an
# overflowing i64 `+` traps in Debug (`** (arithmetic_error) integer
# overflow`, non-zero exit) and wraps in ReleaseSmall (prints
# `-9223372036854775808`, exit 0).
#
# Up to four sections run side by side, and a build uses about one core.
# `scripts/remote.sh accept` keeps as many free for this script:
# Cores: 4
#
# Usage: script_fixtures/run_manifest_daemon_identity_acceptance.sh
#
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built).
set -u
cd "$(dirname "$0")/.."
repo_root=$(pwd)
. script_fixtures/manifest_daemons.sh
. script_fixtures/sections.sh

ZAP=${ZAP:-./zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$repo_root/$ZAP" ;;
esac
export ZAP_LIB_DIR="$repo_root/lib"
unset ZAP_NO_MANIFEST_DAEMON ZAP_ZEST_NO_ISOLATE ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-manifest-daemon-identity.XXXXXX")

cleanup() {
  local daemon_dir
  stop_sections
  for daemon_dir in "$scratch_dir"/*/*/.zap-cache/daemon; do
    [ -d "$daemon_dir" ] && stop_project_daemons "${daemon_dir%/.zap-cache/daemon}"
  done
  rm -rf "$scratch_dir"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

WRAPPED_VALUE=-9223372036854775808
TRAP_MESSAGE="(arithmetic_error) integer overflow"
TARGET=optimize_probe

new_project() {
  # new_project <name> — a fresh copy of the probe project; prints its path.
  local project_dir="$section_dir/$1"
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
  pids=$(running_daemons_in "$project_dir")
  leftovers=$(cd "$project_dir" && ls -d .zap-cache/daemon/*.fifo .zap-cache/daemon/*.pid \
    .zap-cache/daemon/*.link 2>/dev/null)
  if [ -z "$pids" ] && [ -z "$leftovers" ]; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (daemon pids: ${pids:-none}; daemon files: ${leftovers:-none})"
    fail=1
  fi
}

wait_for_daemon() {
  # wait_for_daemon <project dir> — waits (up to 60 s) until a daemon runs in
  # the project.
  local attempt
  for attempt in $(seq 1 600); do
    [ -n "$(project_daemons "$1")" ] && return 0
    sleep 0.1
  done
  return 1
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

expect_output() {
  # expect_output <description> <text> — the command succeeded and printed a
  # line with exactly this text.
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$2"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"$2\" line"
  fi
}

one_project_opted_out_of_the_daemon() {
  opt_out_project=$(new_project opt_out)
  ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$opt_out_project" run "$TARGET" -Doptimize=ReleaseSmall
  expect_wrapped "opted-out fresh build runs its own mode"
  expect_no_daemon "no daemon after an opted-out fresh build" "$opt_out_project"
  ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$opt_out_project" run "$TARGET" -Doptimize=ReleaseSmall
  expect_wrapped "opted-out cached build runs its own mode"
  expect_no_daemon "no daemon after an opted-out cached build" "$opt_out_project"
  stop_project_daemons "$opt_out_project"
}

ended_from_outside() {
  # ended_from_outside <project dir> <pid>... — which of these daemons of the
  # project have not ended by themselves. One that nobody has used for five
  # minutes does, and builds take that long on a busy machine. It removes its
  # files then; whoever ends it from outside leaves its pid file.
  local project_dir=$1 pid running
  shift
  running=$(running_daemons_in "$project_dir")
  for pid in "$@"; do
    printf '%s\n' "$running" | grep -qxF -- "$pid" && continue
    grep -lxF -- "$pid" "$project_dir"/.zap-cache/daemon/*.pid
  done 2>/dev/null
}

one_project_with_two_optimize_modes() {
  shared_project=$(new_project shared)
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

  echo "a project directory that is copied works like a fresh one"
  original_daemons=$(running_daemons_in "$shared_project")
  copied_project="$section_dir/copied"
  cp -a "$shared_project" "$copied_project"
  run_in_project "$copied_project" run "$TARGET" -Doptimize=ReleaseSmall
  expect_wrapped "the copy runs"
  wait_for_daemon "$copied_project"
  cp -a "$shared_project/." "$copied_project/"
  printf '# A comment.\n' >>"$copied_project/lib/optimize_probe.zap"
  run_in_project "$copied_project" run "$TARGET" -Doptimize=ReleaseSmall
  expect_wrapped "a project that was copied over it runs"
  printf '# Another comment.\n' >>"$copied_project/lib/optimize_probe.zap"
  run_in_project "$copied_project" run "$TARGET" -Doptimize=ReleaseSmall
  expect_wrapped "and runs once more after a change"
  output=$(ended_from_outside "$shared_project" $original_daemons)
  if [ -n "$original_daemons" ] && [ -z "$output" ]; then
    echo "  PASS: nobody has ended the daemons of the original"
  else
    report_failure "nobody has ended the daemons of the original" "started: ${original_daemons:-none}"
  fi
  stop_project_daemons "$copied_project"

  echo "stopping the daemons leaves nothing behind"
  shutdown_project_daemons "$shared_project"
  expect_no_daemon "no daemon process, endpoint or link directory after shutdown" "$shared_project"
}

a_watch_session_beside_another_build() {
  watch_project=$(new_project watch)
  watch_log="$section_dir/watch.log"
  watch_pid=""
  trap '[ -z "$watch_pid" ] || kill -KILL "$watch_pid" 2>/dev/null' EXIT
  (cd "$watch_project" && exec "$ZAP" run "$TARGET" -Doptimize=Debug --watch) >"$watch_log" 2>&1 &
  watch_pid=$!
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
    # The session builds again after every save, also after one that changes no
    # content, but then it has nothing to relink. (A comment edit relinks: the
    # frontend invalidates the edited struct.)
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
  watch_pid=""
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
}

two_builds_at_once() {
  together_project=$(new_project together)
  build_pids=()
  for build in first second; do
    (cd "$together_project" && exec "$ZAP" build "$TARGET") >"$section_dir/$build.log" 2>&1 &
    build_pids+=("$!")
  done
  seen_daemons="$section_dir/seen_daemons"
  while kill -0 "${build_pids[@]}" 2>/dev/null; do
    running_daemons_in "$together_project" >>"$seen_daemons"
    sleep 0.2
  done
  for build in first second; do
    wait "${build_pids[0]}"
    code=$?
    build_pids=("${build_pids[@]:1}")
    output=$(cat "$section_dir/$build.log")
    if [ "$code" -eq 0 ]; then
      echo "  PASS: the $build of two builds at once succeeds"
    else
      report_failure "the $build of two builds at once succeeds" "expected exit 0"
    fi
  done
  running_daemons_in "$together_project" >>"$seen_daemons"
  output=$(sort -u "$seen_daemons")
  if [ "$(printf '%s\n' "$output" | grep -c .)" -eq 1 ]; then
    echo "  PASS: one daemon served both"
  else
    report_failure "one daemon served both" "expected one process number"
  fi
  stop_project_daemons "$together_project"
}

a_daemon_that_cannot_start() {
  blocked_project=$(new_project blocked)
  run_in_project "$blocked_project" build "$TARGET"
  [ "$code" -eq 0 ] || report_failure "build before the daemon directory is blocked" "build failed"
  stop_project_daemons "$blocked_project"
  if [ "$(id -u)" -eq 0 ]; then
    echo "  SKIP: permissions do not stop root"
  else
    # The daemon can create no files, so it ends before it is ready. Only a
    # build that needs the daemon waits for it, and hears of that.
    chmod a-w "$blocked_project/.zap-cache/daemon"
    echo "# changed" >>"$blocked_project/lib/optimize_probe.zap"
    run_in_project "$blocked_project" build "$TARGET"
    chmod u+w "$blocked_project/.zap-cache/daemon"
    if [ "$code" -ne 0 ] && printf '%s\n' "$output" | grep -q 'incremental daemon ended with exit code 2' &&
      printf '%s\n' "$output" | grep -q '\.zap-cache/daemon/[0-9a-f]*\.log' &&
      printf '%s\n' "$output" | grep -q 'could not create \.zap-cache/daemon/[0-9a-f]*\.pid'; then
      echo "  PASS: the error names the daemon, its log and what the log says"
    else
      report_failure "the error names the daemon, its log and what the log says" "unexpected message"
    fi
    run_in_project "$blocked_project" run "$TARGET"
    expect_trapped "the project builds again once the daemon can start"
  fi
  stop_project_daemons "$blocked_project"
}

install_zap() {
  # install_zap — an installation of the section's own, so that this zap finds
  # its standard library beside its binary, as an installed one does.
  installation="$section_dir/installation"
  mkdir -p "$installation/bin" "$installation/src/runtime"
  cp "$ZAP" "$installation/bin/zap"
  cp -R lib "$installation/lib"
  cp -R src/memory "$installation/src/memory"
  cp -R src/runtime/concurrency "$installation/src/runtime/concurrency"
}

install_again() {
  # install_again <zap binary> — replaces the installed binary in one step.
  cp "$1" "$installation/bin/zap.new" && mv "$installation/bin/zap.new" "$installation/bin/zap"
}

make_other_zap() {
  # make_other_zap — the same compiler in a file with other bytes.
  other_zap="$section_dir/other_zap"
  cp "$ZAP" "$other_zap"
  if command -v codesign >/dev/null; then
    codesign --force --sign - --identifier other-zap "$other_zap" 2>/dev/null
  else
    printf 'other' >>"$other_zap"
  fi
  if cmp -s "$ZAP" "$other_zap"; then
    report_failure "a different zap for the test" "it is identical"
  fi
}

run_installed_zap() {
  # run_installed_zap <zap arguments...> — captures combined output and exit code.
  output=$(cd "$replaced_project" && env -u ZAP_LIB_DIR "$installation/bin/zap" "$@" 2>&1)
  code=$?
}

add_from_other_file() {
  # add_from_other_file <number> — makes the program add a number that another
  # source file gives it, so it prints another wrapped value. A file that is
  # new makes the daemon set up its session again.
  cat >"$replaced_project/lib/addend.zap" <<ADDEND
@doc = """
  The number that the probe adds.
  """

pub struct Addend {
  @doc = """
    Returns the number.
    """

  pub fn number() -> i64 {
    $1
  }
}
ADDEND
  sed "s/value + .*/value + Addend.number()/" "$replaced_project/lib/optimize_probe.zap" >"$section_dir/edited.zap"
  mv "$section_dir/edited.zap" "$replaced_project/lib/optimize_probe.zap"
}

zap_installed_again() {
  install_zap
  make_other_zap
  replaced_project=$(new_project replaced)
  run_installed_zap run "$TARGET" -Doptimize=ReleaseSmall
  expect_output "the program runs before zap is replaced" "$WRAPPED_VALUE"
  first_daemon=$(running_daemons_in "$replaced_project")

  install_again "$ZAP"
  add_from_other_file 2
  run_installed_zap run "$TARGET" -Doptimize=ReleaseSmall
  expect_output "a changed program builds after the same zap was installed again" -9223372036854775807
  output=$(running_daemons_in "$replaced_project")
  if [ -n "$output" ] && [ "$output" = "$first_daemon" ]; then
    echo "  PASS: the first daemon built it"
  else
    report_failure "the first daemon built it" "expected process ${first_daemon:-number missing}"
  fi

  install_again "$other_zap"
  add_from_other_file 3
  run_installed_zap run "$TARGET" -Doptimize=ReleaseSmall
  expect_output "a changed program builds after a different zap was installed" -9223372036854775806
  output=$(running_daemons_in "$replaced_project" | grep -vxF -- "${first_daemon:-none}")
  if [ -n "$output" ]; then
    echo "  PASS: a daemon of its own built it"
  else
    report_failure "a daemon of its own built it" "only process ${first_daemon:-number missing} runs"
  fi
  stop_project_daemons "$replaced_project"
}

a_cross_build_while_zap_is_installed_again() {
  install_zap
  make_other_zap
  # The first build for a target makes the objects that every program starts
  # with, some of them from assembly. The build is stopped before that, and zap
  # is installed again.
  cross_project=$(new_project cross)
  (cd "$cross_project" && exec env -u ZAP_LIB_DIR ZAP_NO_MANIFEST_DAEMON=1 \
    "$installation/bin/zap" build "$TARGET" -Dtarget=aarch64-linux-gnu) >"$section_dir/cross.log" 2>&1 &
  cross_pid=$!
  until [ -d "$cross_project/.zap-cache/toolchain" ] || ! kill -0 "$cross_pid" 2>/dev/null; do
    sleep 0.05
  done
  kill -STOP "$cross_pid" 2>/dev/null
  backend_has_started=no
  [ -d "$cross_project/.zap-cache/zap_trusted" ] && backend_has_started=yes
  install_again "$other_zap"
  kill -CONT "$cross_pid" 2>/dev/null
  wait "$cross_pid"
  code=$?
  output=$(cat "$section_dir/cross.log")
  if [ "$backend_has_started" = yes ]; then
    report_failure "zap is installed again before the cross build needs it" "it was too late"
  elif [ "$code" -eq 0 ] && [ -f "$cross_project/zap-out/bin/$TARGET" ]; then
    echo "  PASS: a cross build goes on when zap is installed again"
  else
    report_failure "a cross build goes on when zap is installed again" "expected exit 0 and a program"
  fi
}

two_modes_at_once_without_a_daemon() {
  interrupted_project=$(new_project interrupted)
  installed="$interrupted_project/zap-out/bin/$TARGET"
  debug_pid=""
  trap '[ -z "$debug_pid" ] || kill -KILL "$debug_pid" 2>/dev/null' EXIT
  (cd "$interrupted_project" && exec env ZAP_NO_MANIFEST_DAEMON=1 "$ZAP" run "$TARGET" -Doptimize=Debug) \
    >"$section_dir/debug.log" 2>&1 &
  debug_pid=$!
  # The Debug build is stopped as soon as its program is there. Once the
  # backend works on it, that has to be noticed at once.
  until [ -d "$interrupted_project/.zap-cache/zap_trusted" ] || ! kill -0 "$debug_pid" 2>/dev/null; do
    sleep 0.05
  done
  until [ -s "$installed" ] || ! kill -0 "$debug_pid" 2>/dev/null; do :; done
  kill -STOP "$debug_pid" 2>/dev/null
  ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$interrupted_project" run "$TARGET" -Doptimize=ReleaseSmall
  expect_wrapped "a ReleaseSmall run in the middle of a Debug one runs its own program"
  kill -CONT "$debug_pid" 2>/dev/null
  wait "$debug_pid"
  code=$?
  debug_pid=""
  output=$(cat "$section_dir/debug.log")
  expect_trapped "the Debug run goes on with its own program"
  ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$interrupted_project" run "$TARGET" -Doptimize=Debug
  expect_trapped "and that is what it has published"
  expect_nothing_staged "nothing is left of what the builds have linked"

  if [ "$(id -u)" -eq 0 ]; then
    echo "  SKIP: permissions do not stop root"
    return
  fi
  chmod a-w "$interrupted_project/zap-out/bin"
  echo "# changed" >>"$interrupted_project/lib/optimize_probe.zap"
  ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$interrupted_project" build "$TARGET" -Doptimize=ReleaseSmall
  chmod u+w "$interrupted_project/zap-out/bin"
  if [ "$code" -eq 1 ] && printf '%s\n' "$output" | grep -qF "could not install zap-out/bin/$TARGET: "; then
    echo "  PASS: a build that cannot install its program says so"
  else
    report_failure "a build that cannot install its program says so" "expected exit 1 and the reason"
  fi
  expect_nothing_staged "and nothing is left of what it has linked"

  echo "# changed again" >>"$interrupted_project/lib/optimize_probe.zap"
  (cd "$interrupted_project" && exec env ZAP_NO_MANIFEST_DAEMON=1 "$ZAP" build "$TARGET" -Doptimize=Debug) \
    >"$section_dir/killed.log" 2>&1 &
  debug_pid=$!
  until ls "$interrupted_project"/.zap-cache/.staging/*.lease >/dev/null 2>&1 || ! kill -0 "$debug_pid" 2>/dev/null; do
    sleep 0.05
  done
  kill -KILL "$debug_pid" 2>/dev/null
  wait "$debug_pid" 2>/dev/null
  code=$?
  debug_pid=""
  output=$(ls -A "$interrupted_project/.zap-cache/.staging" 2>&1)
  if [ "$code" -eq 137 ] && [ -n "$output" ]; then
    ZAP_NO_MANIFEST_DAEMON=1 run_in_project "$interrupted_project" build "$TARGET" -Doptimize=ReleaseSmall
    expect_nothing_staged "the next build deletes what a killed one has linked"
  else
    report_failure "a build is killed while it links" "it was too late"
  fi
}

expect_nothing_staged() {
  # expect_nothing_staged <description> — no build has left the directory in
  # which it has linked.
  output=$(ls -A "$interrupted_project/.zap-cache/.staging" 2>&1)
  code=$?
  if [ -z "$output" ]; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected an empty directory"
  fi
}

expect_compiled_for() {
  # expect_compiled_for <description> <ABI> — the build succeeded, and its
  # program is the one for this ABI. The other text is not in it: the compiler
  # drops the branch of another target.
  if [ "$code" -eq 0 ] && grep -qaF "compiled for $2" "$target_project/zap-out/bin/target_probe"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a program that was compiled for $2"
  fi
}

build_for_targets() {
  # build_for_targets <with or without the daemon>
  run_in_project "$target_project" build any_name
  expect_compiled_for "a program is compiled for this machine, whatever the manifest calls its target ($1)" "another ABI"
  run_in_project "$target_project" build -Dtarget=aarch64-linux-musl
  expect_compiled_for "for the target of the command line" musl
  run_in_project "$target_project" build for_musl
  expect_compiled_for "and for the target that the manifest names" musl
  run_in_project "$target_project" build -Dtarget=wasm32-wasi
  if [ "$code" -eq 1 ] && printf '%s\n' "$output" | grep -qF 'lacks the `:terminal` capability'; then
    echo "  PASS: but not for one without a terminal, which it needs"
  else
    report_failure "but not for one without a terminal, which it needs" "expected exit 1 and the reason"
  fi
}

a_program_that_asks_for_its_target() {
  target_project="$section_dir/target"
  cp -R script_fixtures/target_probe_project "$target_project"
  build_for_targets "with the daemon"
  stop_project_daemons "$target_project"

  target_project="$section_dir/target without a daemon"
  cp -R script_fixtures/target_probe_project "$target_project"
  export ZAP_NO_MANIFEST_DAEMON=1
  build_for_targets "without it"
  unset ZAP_NO_MANIFEST_DAEMON

  target_project="$section_dir/watched target"
  cp -R script_fixtures/target_probe_project "$target_project"
  watch_log="$section_dir/watch.log"
  watch_pid=""
  trap '[ -z "$watch_pid" ] || kill -KILL "$watch_pid" 2>/dev/null' EXIT
  (cd "$target_project" && exec "$ZAP" build -Dtarget=aarch64-linux-musl --watch) >"$watch_log" 2>&1 &
  watch_pid=$!
  wait_for_watch_builds "$watch_log" "$watch_pid" 1
  code=$?
  output=$(cat "$watch_log")
  expect_compiled_for "a watch session compiles for the target of the command line" musl
  kill -TERM "$watch_pid" 2>/dev/null
  wait "$watch_pid" 2>/dev/null
  watch_pid=""
}

start_section one_project_opted_out_of_the_daemon
start_section one_project_with_two_optimize_modes
start_section a_watch_session_beside_another_build
start_section two_builds_at_once
start_section a_daemon_that_cannot_start
start_section zap_installed_again
start_section a_cross_build_while_zap_is_installed_again
start_section two_modes_at_once_without_a_daemon
start_section a_program_that_asks_for_its_target

if ! finish_sections; then
  echo "manifest-daemon identity acceptance: FAIL"
  exit 1
fi
echo "manifest-daemon identity acceptance: PASS"
