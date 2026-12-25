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
#   8) to 13) Memory managers, whose backends the Zig compiler reads by itself: of
#      a project, also one that the target refuses, of a project with a daemon,
#      in a watch session, and of scripts and single test files. The key of a
#      project's program used to miss the managers that it spawns with, and the
#      key of a script held only the name of its manager (#133). A manager that
#      is saved during a build makes zap build again, and so does the
#      concurrency kernel. A second name for its file, as a backup with hard
#      links gives it, changes the state of the file and not its content, so
#      that is no reason to.
#   14) Functions that `manifest/1` calls, in build.zap and in the library. The
#      result of a manifest was kept under a hash of `manifest/1` alone, so
#      an edit of such a function had no effect. The key also joined the
#      options of a build without their lengths (#583).
#   15) Two targets whose programs have the same name (#541). Their daemons used
#      to link in the same directory, so one could keep what the other had
#      linked for the program of its own target.
#   16) Two scripts, and two single test files, with the same text in different
#      directories (#591). Their macros read the files beside them, but the
#      second one used to get the program of the first.
#   17) A copy of a project or of a library, made with the cache of the original.
#      The records in the cache name the files of the original by their full
#      paths, so they say nothing about the copy.
#   18) Files that zap cannot rely on: one with a time in the future, whose
#      time never says when it was saved, and one that the manager does not
#      need any more and that nobody can read.
#   19) Links. A source of a dependency or of the library keeps their rules when
#      its file lies elsewhere. A library is known by the path that names it,
#      not by where a link in the path leads: a watch session has to notice when
#      that is another version, and the kernel lies beside that path.
#   20) A memory manager and a source of the kernel that are replaced by a file
#      of the same size and time (#590), as `cp -p` does with files of
#      reproducible archives. zap compiled them again, but the Zig compiler took
#      the text of the old file from its own cache.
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
  local daemon_dir project_dir pid
  stop_sections
  find "$scratch_dir" -type d -path '*/.zap-cache/daemon' | while IFS= read -r daemon_dir; do
    project_dir=${daemon_dir%/.zap-cache/daemon}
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

ran_kept_file() { printf '%s\n' "$output" | grep -q '^\[script-cache hit\] '; }

expect_kept() {
  # expect_kept <description> — the script or test file ran as it was compiled
  # before.
  if [ "$code" -eq 0 ] && ran_kept_file; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"[script-cache hit]\" line"
  fi
}

expect_compiled() {
  # expect_compiled <description> — it was compiled for this run.
  if [ "$code" -eq 0 ] && ! ran_kept_file; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and no \"[script-cache hit]\" line"
  fi
}

expect_repeated_build() {
  # expect_repeated_build <description> <file> — zap says that it has built
  # again because the file was saved during the build.
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -qF -- "$2 may have been changed during the build, so zap builds again]"; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a line that says so"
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
  # run_project [<option>...] — runs the project's program; captures combined
  # output and exit code.
  output=$(cd "$project" && "$ZAP" run "$TARGET" "$@" 2>&1)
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
  for cache_file in "$project/.zap-cache/$TARGET".* "$project"/.zap-cache/o/*/found-inputs; do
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

start_watch_session() {
  # start_watch_session — runs the program in a watch session, which ends with
  # the section.
  export ZAP_PROFILE=1
  watch_log="$section_dir/watch.log"
  : >"$watch_log"
  (cd "$project" && exec "$ZAP" run "$TARGET" --watch) >"$watch_log" 2>&1 &
  watch_pid=$!
  trap 'kill -KILL "$watch_pid" 2>/dev/null' EXIT
}

changes_under_a_watch_session() {
  local frontends_seen
  copy_project cached_inputs_project
  start_watch_session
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
  local runs
  copy_project cached_inputs_project
  mkdir "$project/lib/templates"
  start_watch_session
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
  # line.
  expect_in_watch_log "$1" "$2" --line-regexp
}

expect_in_watch_log() {
  # expect_in_watch_log <description> <text> [<grep option>] — the session says
  # this, before it has waited for changes for two minutes. A build may be
  # silent for longer when the machine is busy.
  local size=0 new_size quiet_since=$SECONDS
  while kill -0 "$watch_pid" 2>/dev/null; do
    if grep -qF ${3:+"$3"} -- "$2" "$watch_log"; then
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
  report_failure "$1" "no \"$2\"${3:+ line}"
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
  expect_kept "a $kind is not compiled again without a change"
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
# 8) to 13): memory managers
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
announce_kernel_import() {
  # Only the Zig compiler knows that the kernel has this file in it.
  announce "$library/src/runtime/concurrency/pid_table.zig" "    pub fn init(allocator: std.mem.Allocator, config: Config)" kernel
}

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
  expect_repeated_build "zap has compiled the $kind again with that manager" arc/manager.zig
  run_with_note one "$@"
  expect_kept "and keeps it for the next run"
  comment_manager
  run_with_note one "$@"
  expect_compiled "a $kind is compiled again when its memory manager has changed"
  if staged '*/.staging/*'; then
    output=$(ls "$ZAP_SCRIPT_CACHE_DIR/zap/.staging")
    report_failure "nothing is left of the builds of the $kind" "there is something"
  else
    echo "  PASS: nothing is left of the builds of the $kind"
  fi
}

copy_project_with_manager() {
  # copy_project_with_manager — a copy of the project that runs a process under
  # a memory manager of its own. A link leads out of the directory of its
  # backend.
  TARGET=spawned_manager
  copy_project spawned_manager_project
  backend="$project/src/spawned_manager/labelled"
  ln -s "$repo_root/src/memory/leak/manager.zig" "$backend/base.zig"
}

save_label() { printf %s "$1" >"$backend/label.txt"; }
break_manager() {
  cp "$backend/manager.zig" "$section_dir/manager.zig"
  echo "const broken = ;" >>"$backend/manager.zig"
}
correct_manager() { cat "$section_dir/manager.zig" >"$backend/manager.zig"; }
save_label_five() { save_label five; }

managers_of_a_project() {
  copy_project_with_manager
  export ZAP_NO_MANIFEST_DAEMON=1
  run_project
  expect_line "the first build prints the label of its manager" "label: one"
  run_project
  expect_cached "a build without a change uses the program"
  save_label two
  run_project
  expect_line "a file that a manager embeds is compiled when it has changed" "label: two"
  save_label three
  mv "$backend/label.txt" "$section_dir/label.txt"
  ln -s "$section_dir/label.txt" "$backend/label.txt"
  run_project
  expect_line "a link in its place counts as what it leads to" "label: three"
  printf four >"$section_dir/label.txt"
  run_with_change save_label_five
  expect_line "a manager that is saved during a build is compiled" "label: five"
  expect_repeated_build "by another build" labelled/label.txt
  run_project
  expect_cached "which is the one that counts"

  save_label six
  run_with_change break_manager
  expect_error "a build that fails because a manager is saved meanwhile starts again" \
    "labelled/manager.zig may have been changed during the build, so zap builds again]"
  correct_manager
  run_project
  expect_line "and the next one compiles the corrected manager" "label: six"
}

a_manager_that_the_target_refuses() {
  # A kept program runs without anybody asking whether its managers fit the
  # target, so another manager must not go with it.
  local backend
  export ZAP_NO_MANIFEST_DAEMON=1
  project="$section_dir/project"
  cp -R "$repo_root/script_fixtures/gc_root_proof/provider_project" "$project"
  backend="$project/src/custom/provider_probe/manager.zig"
  build_provider_processes
  if [ "$code" -eq 0 ]; then
    echo "  PASS: a program with a manager of its project builds"
  else
    report_failure "a program with a manager of its project builds" "expected exit 0"
  fi
  sed 's/^const DECLARED_CAPS: u64 = 0x0;/const DECLARED_CAPS: u64 = 0x4;/' "$backend" >"$section_dir/manager.zig"
  cat "$section_dir/manager.zig" >"$backend"
  build_provider_processes
  expect_error "the manager is refused once it wants its roots scanned" "cannot be selected for"
}

build_provider_processes() {
  output=$(cd "$project" && "$ZAP" build provider_processes 2>&1)
  code=$?
}

managers_under_a_daemon() {
  copy_project_with_manager
  run_project
  expect_line "the first build prints the label of its manager" "label: one"
  save_label two
  run_project
  expect_line "a daemon compiles a manager when it has changed" "label: two"
  run_project
  expect_cached "and does not without a change"
}

managers_under_a_watch_session() {
  copy_project_with_manager
  start_watch_session
  expect_watch_line "the first build prints the label of its manager" "label: one"
  save_label two
  expect_watch_line "a watch session compiles a manager when it has changed" "label: two"
  # The label is not read while the backend does not parse.
  break_manager
  expect_in_watch_log "a manager that does not compile is reported where it lies" "labelled/manager.zig:"
  save_label three
  correct_manager
  expect_watch_line "and is compiled once it is corrected" "label: three"
}

linked_manager() {
  # linked_manager — the manager gets a second name while zap compiles the
  # script.
  export ZAP_SCRIPT_CACHE_DIR="$section_dir/cache of a linked manager"
  run_with_change_when frontend_has_staged_the_runtime link_manager has_not_linked run cached_inputs_script.zap
  expect_line "a script runs whose memory manager got a second name during its build" "file: one"
  if [ "$built" = yes ] && ! printf '%s\n' "$output" | grep -qF "so zap builds again"; then
    echo "  PASS: zap has compiled the script once"
  else
    report_failure "zap has compiled the script once" "the manager got its second name: $built"
  fi
}

managers_of_scripts_and_single_tests() {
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
# 14) the functions of a manifest
# ---------------------------------------------------------------------------

functions_of_the_manifest() {
  TARGET=editions
  copy_library
  project="$section_dir/project"
  try_editions "with a daemon"
  project="$section_dir/project without a daemon"
  export ZAP_NO_MANIFEST_DAEMON=1
  try_editions "without a daemon"
}

edit_current_edition() {
  # edit_current_edition <edition> — which edition the library's function names.
  printf 'pub struct Editions {\n  pub fn current() -> String { "%s" }\n}\n' "$1" >"$library/lib/editions.zap"
}

try_editions() {
  # try_editions <with or without a daemon>
  cp -R "$repo_root/script_fixtures/editions_project" "$project"
  edit_current_edition trial
  run_project
  expect_line "a manifest takes the edition from a function of the library ($1)" "edition: trial"
  edit_current_edition full
  run_project
  expect_line "also when that function was edited" "edition: full"
  sed 's/_ -> Editions.current()/_ -> "student"/' "$project/build.zap" >"$section_dir/edited"
  cat "$section_dir/edited" >"$project/build.zap"
  run_project
  expect_line "and when the function in build.zap was that calls it" "edition: student"
  run_project -Dedition=trial
  expect_line "an option selects an edition" "edition: trial"
  run_project -Deditio=ntrial
  expect_line "and one with another name and value does not" "edition: student"
}

# ---------------------------------------------------------------------------
# 15) targets with one program name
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

# ---------------------------------------------------------------------------
# 16) copies of a script
# ---------------------------------------------------------------------------

check_copies() {
  # check_copies <kind> <file> <zap command> — one copy of the file for each
  # year. They have the same path from their own directories, and another one
  # from the directory above.
  local kind=$1 name=$2 command=$3 year
  for year in 2025 2026; do
    mkdir -p "$section_dir/$kind/$year/assets"
    cp "$repo_root/script_fixtures/$name" "$section_dir/$kind/$year/"
    printf %s "$year" >"$section_dir/$kind/$year/assets/note.txt"
  done
  for year in 2025 2026; do
    output=$(cd "$section_dir/$kind" && "$ZAP" "$command" "$year/$name" 2>&1)
    code=$?
    expect_line "a $kind is compiled from the file beside it ($year)" "file: $year"
  done
  for year in 2025 2026; do
    output=$(cd "$section_dir/$kind" && "$ZAP" "$command" "$year/$name" 2>&1)
    code=$?
    expect_line "and runs its own program again ($year)" "file: $year"
    expect_kept "without another compile"
  done
  for year in 2025 2026 2025; do
    output=$(cd "$section_dir/$kind/$year" && "$ZAP" "$command" "$name" 2>&1)
    code=$?
    expect_line "also from its own directory ($year)" "file: $year"
  done
  expect_kept "where both programs are kept"
}

copies_of_scripts_and_single_tests() {
  export ZAP_SCRIPT_CACHE_DIR="$section_dir/script-cache"
  check_copies script cached_inputs_script.zap run
  check_copies "test file" cached_inputs_test.zap test
}

# ---------------------------------------------------------------------------
# 17) copies of a project and of a library
# ---------------------------------------------------------------------------

go_to_copy() {
  # go_to_copy <directory> — copies the directory with all caches, and goes on
  # with the project in the copy.
  local copy="$section_dir/copy"
  rm -rf "$copy"
  # The socket of a daemon cannot be copied everywhere.
  cp -a "$1" "$copy" 2>/dev/null
  project="$copy${project#"$1"}"
}

copies_of_a_project() {
  copy_project_with_manager
  export ZAP_NO_MANIFEST_DAEMON=1
  run_project
  expect_line "the original prints the label of its manager" "label: one"
  copied_project "a copy"
  unset ZAP_NO_MANIFEST_DAEMON
  project="$section_dir/project"
  run_project
  expect_line "the original runs with a daemon" "label: one"
  copied_project "a copy with a daemon"
}

copied_project() {
  # copied_project <name> — a copy of the project is built with a manager that
  # has changed in it.
  go_to_copy "$project"
  backend="$project/src/spawned_manager/labelled"
  save_label two
  run_project
  expect_line "$1 is built with its own manager" "label: two"
  run_project
  expect_cached "and its program is used while nothing changes"
}

copy_script() {
  # A script among the sources of the project would be one of them.
  mkdir "$project/scripts"
  cp "$repo_root/script_fixtures/cached_inputs_script.zap" "$project/scripts/"
}

copies_of_a_library() {
  # The project and its library lie beside each other.
  local original="$section_dir/original" outer_dir="$section_dir"
  mkdir "$original"
  section_dir="$original"
  copy_library
  copy_project cached_inputs_project
  section_dir="$outer_dir"
  copy_script
  export ZAP_NO_MANIFEST_DAEMON=1 ZAP_LIB_DIR=../zap/lib ZAP_SCRIPT_CACHE_DIR="$section_dir/script-cache"
  run_project
  expect_line "a project is built with a library beside it" "source: 1"
  run_with_note one run scripts/cached_inputs_script.zap
  expect_line "and so is a script" "file: one"

  go_to_copy "$original"
  library="$section_dir/copy/zap"
  announce_kernel_import
  run_project
  expect_line "a copy of both is built with the kernel in it" "kernel: changed"
  run_with_note one run scripts/cached_inputs_script.zap
  expect_line "and so is a script" "kernel: changed"
  unset ZAP_NO_MANIFEST_DAEMON
  run_project
  expect_line "and with a daemon" "kernel: changed"
}

a_project_with_the_library_in_it() {
  # What a Zap checkout is.
  local fixture="$repo_root/script_fixtures/cached_inputs_project"
  copy_library
  project="$library"
  cp -R "$fixture/assets" "$fixture/dep" "$project/"
  cp -R "$fixture/lib" "$project/tools"
  sed 's#"lib/#"tools/#' "$fixture/build.zap" >"$project/build.zap"
  copy_script
  export ZAP_NO_MANIFEST_DAEMON=1 ZAP_SCRIPT_CACHE_DIR="$section_dir/script-cache"
  local library_name
  for library_name in lib ./lib; do
    export ZAP_LIB_DIR="$library_name"
    run_with_note one run scripts/cached_inputs_script.zap
    expect_line "a script is built with the library $library_name in the working directory" "file: one"
  done
  unset ZAP_LIB_DIR
  run_project
  expect_line "a project is built with the library in it" "source: 1"

  go_to_copy "$library"
  library="$project"
  announce_kernel_import
  run_project
  expect_line "a copy is built with the kernel in it" "kernel: changed"
  for library_name in lib ./lib; do
    export ZAP_LIB_DIR="$library_name"
    run_with_note one run scripts/cached_inputs_script.zap
    expect_line "and so is a script with the library $library_name" "kernel: changed"
  done
}

# ---------------------------------------------------------------------------
# 18) files that zap cannot rely on
# ---------------------------------------------------------------------------

files_with_a_time_in_the_future() {
  copy_project_with_manager
  # Only the program is compiled from the label, not the object by which zap
  # validates the manager.
  touch -t 203701010000 "$backend/label.txt"
  export ZAP_NO_MANIFEST_DAEMON=1
  run_project
  expect_line "a project is built whose manager has a file from the future" "label: one"
  run_project
  expect_cached "and its program is used while nothing changes"
  unset ZAP_NO_MANIFEST_DAEMON
  comment_backend
  run_project
  expect_line "a daemon builds it as well" "label: one"
}

comment_backend() { printf '// A comment.\n' >>"$backend/manager.zig"; }

files_that_nobody_can_read() {
  copy_project_with_manager
  export ZAP_NO_MANIFEST_DAEMON=1
  run_project
  expect_line "the first build prints the label of its manager" "label: one"
  sed 's/@embedFile("label.txt")/"none"/' "$backend/manager.zig" >"$section_dir/manager.zig"
  cat "$section_dir/manager.zig" >"$backend/manager.zig"
  rm "$backend/label.txt"
  ln -s label.txt "$backend/label.txt"
  run_project
  expect_line "a manager is built without a file that it no longer needs" "label: none"
}

# ---------------------------------------------------------------------------
# 19) links
# ---------------------------------------------------------------------------

grow_garden() {
  # grow_garden <plants> <file> — the source that a dependency names itself by.
  # Only a project has to put each of its structs into a file of its own.
  mkdir -p "$(dirname "$2")"
  cat >"$2" <<SOURCE
pub struct Neighbor.Garden {
  pub fn plants() -> String { "$1" }
}

pub struct Neighbor.Fence {
  pub fn height() -> i64 { 1 }
}
SOURCE
}

links_to_sources() {
  local sources
  copy_project cached_inputs_project
  copy_library
  export ZAP_NO_MANIFEST_DAEMON=1
  sources="$project/dep/lib"
  sed 's/"next door"/Neighbor.Garden.plants()/' "$sources/neighbor.zap" >"$section_dir/edited"
  cat "$section_dir/edited" >"$sources/neighbor.zap"
  grow_garden roses "$sources/neighbor/garden.zap"
  run_project
  expect_line "a dependency may have two structs in a file" "dependency: roses"

  grow_garden tulips "$project/dep/core/garden.zap"
  ln -sf ../../core/garden.zap "$sources/neighbor/garden.zap"
  run_project
  expect_line "the file may be a link to another one of the dependency" "dependency: tulips"
  grow_garden lilies "$section_dir/elsewhere/garden.zap"
  ln -sf "$section_dir/elsewhere/garden.zap" "$sources/neighbor/garden.zap"
  run_project
  expect_line "and to one that lies elsewhere" "dependency: lilies"
  grow_garden daisies "$section_dir/elsewhere/garden.zap"
  rm -r "$sources/neighbor"
  ln -s "$section_dir/elsewhere" "$sources/neighbor"
  run_project
  expect_line "and its directory may be a link" "dependency: daisies"

  mv "$library/lib/io.zap" "$section_dir/io.zap"
  ln -s "$section_dir/io.zap" "$library/lib/io.zap"
  save_version 2
  run_project
  expect_line "a file of the library may be a link, too" "source: 2"
}

name_library() {
  # name_library <name> — the library in $library has a function that says this.
  printf 'pub struct Edition {\n  pub fn name() -> String { "%s" }\n}\n' "$1" >"$library/lib/edition.zap"
}

another_library_under_a_watch_session() {
  local installed="$section_dir/current"
  copy_project cached_inputs_project
  sed 's/"1"/Edition.name()/' "$project/lib/cached_inputs/source.zap" >"$section_dir/edited"
  cat "$section_dir/edited" >"$project/lib/cached_inputs/source.zap"
  copy_library
  name_library first
  mkdir "$library/bin"
  cp -R "$library" "$section_dir/other"
  ln -s "$library" "$installed"
  library="$section_dir/other"
  name_library second
  # As a script in the version's `bin` finds its library.
  export ZAP_LIB_DIR="$installed/bin/../lib"
  start_watch_session
  expect_watch_line "a watch session builds with the library that a link leads to" "source: first"
  ln -sfn "$library" "$installed"
  expect_watch_line "and with another one when the link leads there" "source: second"
}

a_kernel_beside_a_link_to_the_library() {
  copy_project cached_inputs_project
  copy_library
  rm -r "$library/lib"
  ln -s "$repo_root/lib" "$library/lib"
  announce_kernel_import
  export ZAP_NO_MANIFEST_DAEMON=1
  run_project
  expect_line "the kernel in a tree is used when its library is a link" "kernel: changed"
  unset ZAP_NO_MANIFEST_DAEMON
  save_version 2
  run_project
  expect_line "and by a daemon" "kernel: changed"
}

# ---------------------------------------------------------------------------
# 20) Zig sources of the same size and time
# ---------------------------------------------------------------------------

announce_with_old_time() {
  # announce_with_old_time <file> <function> <name> — the function prints that
  # name, and nothing but the content of the file changes when the name before
  # was as long.
  local original="$section_dir/original_$(basename "$1")"
  [ -f "$original" ] || cp "$1" "$original"
  cat "$original" >"$1"
  announce "$1" "$2" "$3"
  touch -t 202601010000 "$1"
}

check_old_time() {
  # check_old_time <what> <file> <function> <name>...
  local what=$1 file=$2 function=$3 name
  shift 3
  for name in "$@"; do
    announce_with_old_time "$file" "$function" "$name"
    run_project
    expect_line "$what of the same size and time is compiled ($name)" "$name: changed"
  done
}

zig_sources_with_their_old_times() {
  local manager_function="fn arcInit(" kernel_function="export fn zap_proc_runtime_init("
  copy_library
  local manager="$library/src/memory/arc/manager.zig" kernel="$library/src/runtime/concurrency/abi.zig"
  copy_project cached_inputs_project
  check_old_time "a manager" "$manager" "$manager_function" red dog
  check_old_time "a kernel source" "$kernel" "$kernel_function" cat sun
  stop_project_daemons "$project"
  export ZAP_NO_MANIFEST_DAEMON=1
  check_old_time "without a daemon, a manager" "$manager" "$manager_function" one two
  check_old_time "without a daemon, a kernel source" "$kernel" "$kernel_function" six ten
}

start_section changes_between_builds
start_section changes_during_a_build
start_section changes_under_a_daemon
start_section a_program_that_cannot_be_stored
start_section changes_under_a_watch_session
start_section new_directories_under_a_watch_session
start_section scripts_and_single_tests
start_section managers_of_a_project
start_section a_manager_that_the_target_refuses
start_section managers_under_a_daemon
start_section saved_managers_under_a_daemon
start_section managers_under_a_watch_session
start_section managers_of_scripts_and_single_tests
start_section functions_of_the_manifest
start_section two_targets_with_one_program_name
start_section copies_of_scripts_and_single_tests
start_section copies_of_a_project
start_section copies_of_a_library
start_section a_project_with_the_library_in_it
start_section files_with_a_time_in_the_future
start_section files_that_nobody_can_read
start_section links_to_sources
start_section another_library_under_a_watch_session
start_section a_kernel_beside_a_link_to_the_library
start_section zig_sources_with_their_old_times

if ! finish_sections; then
  echo "cached program inputs acceptance: FAIL"
  exit 1
fi
echo "cached program inputs acceptance: PASS"
