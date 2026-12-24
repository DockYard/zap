#!/usr/bin/env bash
# Cached program acceptance: a program that zap has kept from an earlier build
# is used only while it fits everything that it was compiled from.
#
# The test project prints one line for each kind of input, so a program that
# no longer fits shows itself:
#
#   source      the text of a source file
#   dependency  the text of a source file of a path dependency
#   file        the content of a file that a macro reads
#   variable    an environment variable that a macro looks up
#   sheets      the number of files that a macro finds by a pattern
#
#   1) Changes between two builds. The second build used to miss everything
#      that compile-time code had read (#496). A directory without sources is
#      none, and a cache file that is cut off is as good as none.
#   2) Changes while the program is built (#496). That program has the old
#      input, and the next build must notice. Builds used to look at their
#      inputs once more at the end, to say what the program was compiled from,
#      so what was saved meanwhile counted as compiled.
#   3) The same with the daemon, whose session outlives a build and does not
#      compile again what has not changed. Here the build itself notices: it
#      looks at the inputs when it gets the daemon's program. A directory
#      without sources may go away, too: the session used to look for sources
#      in it in every build, and all of them failed.
#   4) A program that the daemon has compiled and cannot store. The session
#      goes on with it, and used to forget what macros had read for it.
#   5) A watch session compiles what is saved while it is compiling.
#   6) A new directory is no reason for it to run the program again, nor is one
#      without sources that gets another name. The first build makes one itself.
#   7) Scripts and single test files, which have a cache of their own.
#   8) A memory manager that is saved while a script or a test file is
#      compiled with it. The Zig compiler reads it, not zap, so zap compiles
#      again. A second name for the file, as a backup with hard links gives
#      it, changes its state and not its content, so that is no reason to.
#   9) A memory manager and the concurrency kernel that are saved while a
#      daemon compiles with them.
#   10) Two targets whose programs have the same name (#541). Their daemons used
#      to link in the same directory, so one could keep what the other had
#      linked for the program of its own target.
#
# A compiler that is to have an input changed under it is stopped (SIGSTOP)
# once it has read the input, and goes on after the change. If it has finished
# before it could be stopped, the script says so and fails.
#
# Up to four sections run side by side, each with a project of its own, and a
# build uses about one core. `scripts/remote.sh accept` keeps as many free for
# this script:
# Cores: 4
#
# Usage: script_fixtures/run_cached_program_inputs_acceptance.sh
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
export ZAP_LIB_DIR="$repo_root/lib" CACHED_INPUTS_MOOD=calm ZAP_INCREMENTAL_TRACE=1
unset ZAP_NO_MANIFEST_DAEMON ZAP_PROFILE ZAP_ZEST_NO_ISOLATE ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL CACHED_INPUTS_ENTRY

TARGET=cached_inputs
scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-cached-program-inputs.XXXXXX")

cleanup() {
  local project_dir pid
  stop_sections
  for project_dir in "$scratch_dir"/*/project; do
    [ -d "$project_dir/.zap-cache/daemon" ] || continue
    for pid in $(project_daemons "$project_dir"); do
      kill -CONT "$pid" 2>/dev/null
    done
    stop_project_daemons "$project_dir"
  done
  rm -rf "$scratch_dir"
}
trap cleanup EXIT
trap 'exit 143' TERM INT

copy_project() {
  # copy_project <name> — a fresh copy of the test project for the section.
  project="$section_dir/project"
  build_log="$section_dir/build.log"
  cp -R "$repo_root/script_fixtures/$1" "$project"
}

expect_line() {
  # expect_line <description> <line> — the program ran and printed this line.
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$2"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"$2\" line"
  fi
}

expect_cached() {
  # expect_cached <description> — the program ran, and by its snapshot nothing
  # had changed. "[cached]" would not say so: zap prints it also for a program
  # that the daemon has just compiled, whose snapshot holds after a first miss.
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -q 'manifest-snapshot result=hit ' &&
    ! printf '%s\n' "$output" | grep -q 'manifest-snapshot result=miss '; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a snapshot that still holds"
  fi
}

expect_error() {
  # expect_error <description> <text> — the build failed and said this.
  if [ "$code" -ne 0 ] && printf '%s\n' "$output" | grep -qF -- "$2"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected a non-zero exit and \"$2\""
  fi
}

run_project() {
  # run_project — runs the project's program; captures combined output and
  # exit code.
  output=$(cd "$project" && "$ZAP" run "$TARGET" 2>&1)
  code=$?
}

# ---------------------------------------------------------------------------
# Changes
# ---------------------------------------------------------------------------

save_version() {
  # save_version <number> — a source file gets another version. Editors save
  # in two ways, and the first one is in place.
  edit_version "$1"
  cat "$section_dir/edited" >"$project/lib/cached_inputs/source.zap"
}

replace_version() {
  # replace_version <number> — save_version with a new file.
  edit_version "$1"
  mv "$section_dir/edited" "$project/lib/cached_inputs/source.zap"
}

edit_version() {
  sed "s/\"[0-9][0-9]*\"/\"$1\"/" "$project/lib/cached_inputs/source.zap" >"$section_dir/edited"
}

save_version_2() { save_version 2; }
replace_version_2() { replace_version 2; }
save_note_two() { printf two >"$project/assets/note.txt"; }
add_sheet() { printf b >"$project/assets/sheets/second.txt"; }
add_source_file() { cp "$project/dep/lib/neighbor.zap" "$project/lib/neighbor.zap"; }
save_note_two_and_add_sheet() {
  save_note_two
  add_sheet
}
comment_source() { printf '# A comment.\n' >>"$project/lib/cached_inputs/source.zap"; }
break_lock_file() {
  cp "$project/zap.lock" "$section_dir/zap.lock"
  echo "broken" >>"$project/zap.lock"
}
restore_lock_file() { cat "$section_dir/zap.lock" >"$project/zap.lock"; }

change_while_stopped() {
  # change_while_stopped <pid> <change> <check> [<argument>...] — makes the
  # change while the process is stopped. The check says whether it was stopped
  # in time. `built` tells the caller that the change was made.
  local pid=$1 change=$2
  shift 2
  kill -STOP "$pid"
  if ! "$@"; then
    output=$(cat "${daemon_log:-${watch_log:-$build_log}}")
    report_failure "the build is stopped before it has finished" "it was not"
  fi
  "$change"
  kill -CONT "$pid"
  built=yes
}

run_with_change_when() {
  # run_with_change_when <moment> <change> <check> <zap arguments...> — runs
  # zap and makes the change once the moment has come, unless zap ends before.
  # `built` says whether the change was made.
  local moment=$1 change=$2 check=$3 zap_pid
  shift 3
  built=no
  (cd "$project" && exec "$ZAP" "$@") >"$build_log" 2>&1 &
  zap_pid=$!
  while [ "$built" = no ] && kill -0 "$zap_pid" 2>/dev/null; do
    if "$moment"; then
      change_while_stopped "$zap_pid" "$change" "$check"
    else
      sleep 0.05
    fi
  done
  wait "$zap_pid"
  code=$?
  output=$(cat "$build_log")
}

# ---------------------------------------------------------------------------
# 1) and 2): builds without a daemon
# ---------------------------------------------------------------------------

changes_between_builds() {
  local line
  copy_project cached_inputs_project
  export ZAP_NO_MANIFEST_DAEMON=1
  run_project
  for line in "source: 1" "dependency: next door" "file: one" "variable: calm" "sheets: 1"; do
    expect_line "the first build prints \"$line\"" "$line"
  done
  run_project
  expect_cached "a second build without a change uses the program"
  rm -rf "$project/zap-out"
  mkdir -p "$project/coverage/html" "$project/lib/empty"
  run_project
  expect_cached "directories without sources are no change"
  cut_cache_files
  run_project
  expect_line "a build does without cache files that are cut off" "source: 1"
  run_project
  expect_cached "and writes them anew"

  CACHED_INPUTS_MOOD=wild run_project
  expect_line "a changed variable of a macro is compiled" "variable: wild"
  run_project
  expect_line "and so is its old value again" "variable: calm"

  break_lock_file
  run_project
  expect_error "a changed lock file is read" "InvalidLockfile"
  restore_lock_file
  run_project
  expect_cached "the program is used with the old lock file again"

  # The new comment makes zap evaluate the manifest again. The result of its
  # function is known already, and so is the variable that it has looked up.
  echo "# A comment." >>"$project/build.zap"
  run_project
  expect_line "the program runs with a comment in the manifest" "source: 1"
  CACHED_INPUTS_ENTRY=short run_project
  expect_line "a changed variable of the manifest is used" "short"
}

cut_cache_files() {
  # cut_cache_files — as after a crash of the system, or on a full disk.
  local cache_file
  for cache_file in "$project/.zap-cache/$TARGET".* "$project"/.zap-cache/o/*/compile-time-inputs; do
    head -c 20 "$cache_file" >"$section_dir/cut"
    cat "$section_dir/cut" >"$cache_file"
  done
}

finished_frontends() {
  # finished_frontends — how many builds without a daemon have finished their
  # frontend in the project: each stages the runtime under a new name then.
  find "$project/.zap-cache/zap_trusted" -name zap_runtime.zig 2>/dev/null | grep -c .
}

kept_program() {
  # kept_program — which snapshot vouches for the project's program now.
  ls -i "$project/.zap-cache/$TARGET.build-plan" 2>/dev/null
}

run_with_change() {
  # run_with_change <change> — runs the program, and if zap builds it, makes
  # the change while it does: the frontend has read the inputs then, and the
  # backend has not finished. `built` says whether that has happened.
  local kept_before frontends_before
  kept_before=$(kept_program)
  frontends_before=$(finished_frontends)
  run_with_change_when another_frontend_has_finished "$1" keeps_the_program_before run "$TARGET"
}

another_frontend_has_finished() { [ "$(finished_frontends)" -gt "$frontends_before" ]; }
keeps_the_program_before() { [ "$(kept_program)" = "$kept_before" ]; }

next_build_notices() {
  # next_build_notices <description> <line> <change> — the next build
  # notices what was changed during the last one, so the program prints the
  # line. While it is built, the next change is made.
  run_with_change "$3"
  expect_line "$1" "$2"
  if [ "$built" = no ]; then
    # The next change needs a build.
    comment_source
    run_with_change "$3"
  fi
}

changes_during_a_build() {
  copy_project cached_inputs_project
  export ZAP_NO_MANIFEST_DAEMON=1
  run_with_change save_version_2
  expect_line "a build compiles the source that it has read" "source: 1"
  next_build_notices "a source that was saved during the last build is compiled" "source: 2" save_note_two
  next_build_notices "a file that a macro has read during the last build is read again" "file: two" add_sheet
  next_build_notices "a file that came to match a pattern during the last build is found" "sheets: 2" add_source_file
  run_project
  expect_error "a source file that was added during the last build is compiled" "struct 'Neighbor' is already defined"
  rm "$project/lib/neighbor.zap"
  run_project
  expect_line "the program runs without that file" "sheets: 2"
  run_project
  expect_cached "a build that has seen no change uses the program"
}

# ---------------------------------------------------------------------------
# 3) to 6): daemons and watch sessions
# ---------------------------------------------------------------------------

finished() {
  # finished <stage> <log> — how often the stage has finished, by the log of a
  # daemon or a watch session that runs with ZAP_PROFILE.
  grep -cF "[daemon stage $1]" "$2"
}

still_builds() {
  # still_builds <log> — the last build has read its sources and has not
  # written its snapshot.
  [ "$(finished "manifest metadata" "$1")" -lt "$(finished "memory validation" "$1")" ]
}

run_with_change_under_daemon() {
  # run_with_change_under_daemon <change> — runs the program and makes the
  # change while the daemon builds it, when the daemon has finished a
  # frontend.
  local client_pid daemon_pid daemon_log=""
  built=no
  daemon_pid=$(project_daemons "$project")
  if [ -n "$daemon_pid" ]; then
    daemon_log=$(ls "$project"/.zap-cache/daemon/*.log)
    # A build starts with an empty log.
    : >"$daemon_log"
  fi
  (cd "$project" && exec "$ZAP" run "$TARGET") >"$build_log" 2>&1 &
  client_pid=$!
  while [ "$built" = no ] && kill -0 "$client_pid" 2>/dev/null; do
    if [ -z "$daemon_pid" ]; then
      daemon_pid=$(project_daemons "$project")
      daemon_log=$(ls "$project"/.zap-cache/daemon/*.log 2>/dev/null)
    elif [ "$(finished frontend "$daemon_log")" -ge 1 ]; then
      change_while_stopped "$daemon_pid" "$1" still_builds "$daemon_log"
    else
      sleep 0.05
    fi
  done
  wait "$client_pid"
  code=$?
  output=$(cat "$build_log")
  [ "$built" = yes ] || report_failure "the daemon builds the program" "it did not"
}

await_idle_daemon() {
  # await_idle_daemon — a client leaves its daemon a last request, to look
  # whether anything has changed since. A change that is saved before then is
  # compiled by that request, and not by the next client's.
  while ls "$project"/.zap-cache/daemon/*.req >/dev/null 2>&1; do
    sleep 0.05
  done
}

changes_under_a_daemon() {
  copy_project cached_inputs_project
  mkdir "$project/lib/templates" "$project/dep/lib/templates"
  export ZAP_PROFILE=1
  run_with_change_under_daemon replace_version_2
  expect_line "a source that is saved while a new daemon builds is compiled" "source: 2"
  await_idle_daemon
  save_version 3
  run_with_change_under_daemon save_note_two_and_add_sheet
  expect_line "a saved source is compiled" "source: 3"
  expect_line "a file that a macro has read during that build is read again" "file: two"
  expect_line "and a file that came to match a pattern during it is found" "sheets: 2"

  save_version 4
  run_project
  expect_line "a source is compiled without the macros of another" "source: 4"
  printf three >"$project/assets/note.txt"
  run_project
  expect_line "what those macros have read counts nevertheless" "file: three"
  CACHED_INPUTS_MOOD=wild run_project
  expect_line "a changed variable of a macro is compiled" "variable: wild"
  run_project
  expect_line "and so is its old value again" "variable: calm"
  run_project
  expect_cached "a build without a change uses the program"

  save_version 5
  run_with_change_under_daemon break_lock_file
  expect_error "a lock file that is saved while the daemon builds is read" "InvalidLockfile"
  restore_lock_file
  save_version 6
  run_with_change_under_daemon add_source_file
  expect_error "a source file that is added while it builds is compiled" "struct 'Neighbor' is already defined"
  rm "$project/lib/neighbor.zap"
  run_project
  expect_line "the program runs without that file" "source: 6"

  await_idle_daemon
  mv "$project/lib/templates" "$project/lib/pages"
  run_project
  expect_cached "a directory without sources gets another name"
  mv "$project/dep/lib/templates" "$project/dep/lib/pages"
  run_project
  expect_cached "and one of a dependency"
  save_version 7
  run_project
  expect_line "the daemon goes on without them" "source: 7"
}

a_program_that_cannot_be_stored() {
  if [ "$(id -u)" -eq 0 ]; then
    echo "  SKIP: permissions do not stop root"
    return
  fi
  copy_project cached_inputs_project
  run_project
  expect_line "the first program is stored" "file: one"
  await_idle_daemon
  # A macro reads another file now, and then the disk is full, so to speak.
  sed 's/Baked.note()/Baked.other_note()/' "$project/lib/cached_inputs/report.zap" >"$section_dir/edited"
  cat "$section_dir/edited" >"$project/lib/cached_inputs/report.zap"
  chmod a-w "$project/.zap-cache/o"
  run_project
  chmod u+w "$project/.zap-cache/o"
  expect_error "a build fails whose program cannot be stored" "daemon build failed: CacheMetadataError"
  printf changed >"$project/assets/other_note.txt"
  run_project
  expect_line "the session knows what macros have read for that program" "file: changed"
}

changes_under_a_watch_session() {
  local watch_log="$section_dir/watch.log" watch_pid="" frontends_seen
  copy_project cached_inputs_project
  export ZAP_PROFILE=1
  trap '[ -z "$watch_pid" ] || kill -KILL "$watch_pid" 2>/dev/null' EXIT
  : >"$watch_log"
  (cd "$project" && exec "$ZAP" run "$TARGET" --watch) >"$watch_log" 2>&1 &
  watch_pid=$!

  change_during_watch_build 1 save_version_2
  expect_watch_line "the first build compiles the source that it has read" "source: 1"
  expect_watch_line "a source that was saved during the first build is compiled" "source: 2"
  frontends_seen=$(finished frontend "$watch_log")
  save_version 3
  change_during_watch_build $((frontends_seen + 1)) save_note_two
  expect_watch_line "a saved source is compiled" "source: 3"
  expect_watch_line "a file that a macro has read during that build is read again" "file: two"
  add_sheet
  expect_watch_line "a file that comes to match a pattern is found" "sheets: 2"
}

new_directories_under_a_watch_session() {
  # The first build makes a directory itself: zap-out.
  local watch_log="$section_dir/watch.log" watch_pid="" runs
  copy_project cached_inputs_project
  mkdir "$project/lib/templates"
  trap '[ -z "$watch_pid" ] || kill -KILL "$watch_pid" 2>/dev/null' EXIT
  : >"$watch_log"
  (cd "$project" && exec "$ZAP" run "$TARGET" --watch) >"$watch_log" 2>&1 &
  watch_pid=$!
  expect_watch_line "the program runs" "sheets: 1"
  mkdir -p "$project/coverage" "$project/lib/empty"
  mv "$project/lib/templates" "$project/lib/pages"
  # Time to look at them.
  sleep 3
  save_version 2
  expect_watch_line "and again when a source is saved" "source: 2"
  runs=$(grep -c "^source: 1$" "$watch_log")
  if [ "$runs" -eq 1 ]; then
    echo "  PASS: but not for new directories"
  else
    code=0
    output=$(grep "^source: \|watch-changed-path" "$watch_log")
    report_failure "but not for new directories" "it ran $runs times with the first source"
  fi
}

change_during_watch_build() {
  # change_during_watch_build <number> <change> — makes the change when the
  # session's <number>th frontend has finished.
  built=no
  while [ "$built" = no ] && kill -0 "$watch_pid" 2>/dev/null; do
    if [ "$(finished frontend "$watch_log")" -ge "$1" ]; then
      change_while_stopped "$watch_pid" "$2" still_builds "$watch_log"
    else
      sleep 0.05
    fi
  done
}

expect_watch_line() {
  # expect_watch_line <description> <line> — the session's program prints the
  # line, before the session has waited for changes for two minutes. A build may
  # be silent for longer when the machine is busy.
  local size=0 new_size quiet_since=$SECONDS
  while kill -0 "$watch_pid" 2>/dev/null; do
    if grep -qxF -- "$2" "$watch_log"; then
      echo "  PASS: $1"
      return
    fi
    new_size=$(wc -c <"$watch_log")
    if [ "$new_size" -ne "$size" ] || [ "$(tail -n 1 "$watch_log")" != "[watching for changes...]" ]; then
      size=$new_size
      quiet_since=$SECONDS
    elif [ $((SECONDS - quiet_since)) -ge 120 ]; then
      break
    fi
    sleep 0.2
  done
  output=$(cat "$watch_log")
  code=1
  report_failure "$1" "no \"$2\" line"
}

# ---------------------------------------------------------------------------
# 7) scripts and single test files
# ---------------------------------------------------------------------------

run_with_note() {
  # run_with_note <text> <zap arguments...> — writes the file that the macro
  # reads and runs zap; captures combined output and exit code.
  printf %s "$1" >"$project/assets/note.txt"
  shift
  output=$(cd "$project" && "$ZAP" "$@" 2>&1)
  code=$?
}

check_file() {
  # check_file <kind> <zap arguments...>
  local kind=$1
  shift
  run_with_note one "$@"
  expect_line "a $kind prints the file that its macro has read" "file: one"
  run_with_note two "$@"
  expect_line "a $kind is compiled again when that file has changed" "file: two"
  run_with_note two "$@"
  if printf '%s\n' "$output" | grep -q '^\[script-cache hit\] '; then
    echo "  PASS: a $kind is not compiled again without a change"
  else
    report_failure "a $kind is not compiled again without a change" "expected a \"[script-cache hit]\" line"
  fi
  run_with_note one "$@"
  expect_line "a $kind prints the old file when it has changed back" "file: one"
}

scripts_and_single_tests() {
  copy_project cached_inputs_project
  export ZAP_SCRIPT_CACHE_DIR="$section_dir/script-cache"
  cp "$repo_root"/script_fixtures/cached_inputs_script.zap "$repo_root"/script_fixtures/cached_inputs_test.zap "$project/"
  check_file script run cached_inputs_script.zap
  check_file "test file" test cached_inputs_test.zap
}

# ---------------------------------------------------------------------------
# 8) and 9): memory managers
# ---------------------------------------------------------------------------

copy_library() {
  # copy_library — gives the section a Zap library of its own, whose memory
  # managers it may change.
  library="$section_dir/zap"
  mkdir -p "$library/src/runtime"
  cp -R "$repo_root/lib" "$library/lib"
  cp -R "$repo_root/src/memory" "$library/src/memory"
  cp -R "$repo_root/src/runtime/concurrency" "$library/src/runtime/concurrency"
  export ZAP_LIB_DIR="$library/lib"
}

comment_manager() { printf '// A comment.\n' >>"$library/src/memory/arc/manager.zig"; }
announce_manager() { announce "$library/src/memory/arc/manager.zig" "fn arcInit(" manager; }
announce_kernel() { announce "$library/src/runtime/concurrency/abi.zig" "export fn zap_proc_runtime_init(" kernel; }

announce() {
  # announce <file> <function> <name> — the function prints that the file has
  # changed.
  awk -v start="$2" -v name="$3" '
    { print }
    index($0, start) == 1 { printf "    @import(\"std\").debug.print(\"%s: changed\\n\", .{});\n", name }
  ' "$1" >"$section_dir/announced"
  cat "$section_dir/announced" >"$1"
}
link_manager() { ln "$library/src/memory/arc/manager.zig" "$section_dir/linked_manager.zig"; }

staged() {
  # staged <pattern> — whether zap has a file at such a path in the directory
  # where it compiles a script or a test file.
  find "$ZAP_SCRIPT_CACHE_DIR/zap/.staging" -path "$1" 2>/dev/null | grep -q .
}

frontend_has_staged_the_runtime() { staged '*/zap_trusted/*/zap_runtime.zig'; }
has_not_linked() { ! staged '*/zap-out/bin/*'; }

saved_manager() {
  # saved_manager <kind> <zap arguments...> — the manager is saved while zap
  # compiles the file.
  local kind=$1
  shift
  export ZAP_SCRIPT_CACHE_DIR="$section_dir/cache of a $kind"
  run_with_change_when frontend_has_staged_the_runtime comment_manager has_not_linked "$@"
  expect_line "a $kind runs whose memory manager was saved during its build" "file: one"
  if printf '%s\n' "$output" | grep -qF "arc/manager.zig was changed during the build, so zap builds again]"; then
    echo "  PASS: zap has compiled the $kind again with that manager"
  else
    report_failure "zap has compiled the $kind again with that manager" "zap does not say so"
  fi
  if staged '*/.staging/*'; then
    output=$(ls "$ZAP_SCRIPT_CACHE_DIR/zap/.staging")
    report_failure "nothing is left of either build of the $kind" "there is something"
  else
    echo "  PASS: nothing is left of either build of the $kind"
  fi
}

linked_manager() {
  # linked_manager — the manager gets a second name while zap compiles the
  # script.
  export ZAP_SCRIPT_CACHE_DIR="$section_dir/cache of a linked manager"
  run_with_change_when frontend_has_staged_the_runtime link_manager has_not_linked run cached_inputs_script.zap
  expect_line "a script runs whose memory manager got a second name during its build" "file: one"
  if [ "$built" = yes ] && ! printf '%s\n' "$output" | grep -qF "was changed during the build"; then
    echo "  PASS: zap has compiled the script once"
  else
    report_failure "zap has compiled the script once" "the manager got its second name: $built"
  fi
}

saved_memory_managers() {
  copy_project cached_inputs_project
  copy_library
  cp "$repo_root"/script_fixtures/cached_inputs_script.zap "$repo_root"/script_fixtures/cached_inputs_test.zap "$project/"
  saved_manager script run cached_inputs_script.zap
  saved_manager "test file" test cached_inputs_test.zap
  linked_manager
}

saved_managers_under_a_daemon() {
  copy_project cached_inputs_project
  copy_library
  export ZAP_PROFILE=1
  run_with_change_under_daemon announce_manager
  expect_line "a memory manager that is saved while a daemon builds is compiled" "manager: changed"
  comment_source
  run_with_change_under_daemon announce_kernel
  expect_line "and so is the concurrency kernel" "kernel: changed"
}

# ---------------------------------------------------------------------------
# 10) targets with one program name
# ---------------------------------------------------------------------------

linking_directories() {
  # linking_directories — where the daemons keep the object that they link
  # their program from.
  find "$project/.zap-cache" -name 'twin_zcu.o' -exec dirname {} \; | sort -u
}

two_targets_with_one_program_name() {
  local target
  copy_project twin_targets_project
  for target in one two; do
    output=$(cd "$project" && "$ZAP" run "$target" 2>&1)
    code=$?
    expect_line "target $target has its own program" "$target"
  done
  output=$(linking_directories)
  if [ "$(printf '%s\n' "$output" | grep -c .)" -eq 2 ]; then
    echo "  PASS: the daemons of the two targets link in different directories"
  else
    report_failure "the daemons of the two targets link in different directories" "expected two directories"
  fi
}

start_section changes_between_builds
start_section changes_during_a_build
start_section changes_under_a_daemon
start_section a_program_that_cannot_be_stored
start_section changes_under_a_watch_session
start_section new_directories_under_a_watch_session
start_section scripts_and_single_tests
start_section saved_memory_managers
start_section saved_managers_under_a_daemon
start_section two_targets_with_one_program_name

if ! finish_sections; then
  echo "cached program inputs acceptance: FAIL"
  exit 1
fi
echo "cached program inputs acceptance: PASS"
