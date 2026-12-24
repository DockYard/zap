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
#      that compile-time code had read (#496).
#   2) Changes while the program is built (#496). That program has the old
#      input, and the next build must notice. Builds used to look at their
#      inputs once more at the end, to say what the program was compiled from,
#      so what was saved meanwhile counted as compiled.
#   3) The same with the daemon, whose session outlives a build and does not
#      compile again what has not changed. Here the build itself notices: it
#      looks at the inputs when it gets the daemon's program.
#   4) A watch session compiles what is saved while it is compiling.
#   5) Scripts and single test files, which have a cache of their own.
#   6) Two targets whose programs have the same name (#541). Their daemons used
#      to link in the same directory, so one could keep what the other had
#      linked for the program of its own target.
#
# A compiler that is to have an input changed under it is stopped (SIGSTOP)
# once it has read the input, and goes on after the change. If it has finished
# before it could be stopped, the script says so and fails. The sections run
# side by side, each with a project of its own.
#
# Usage: script_fixtures/run_cached_program_inputs_acceptance.sh
#
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built).
set -u
cd "$(dirname "$0")/.."
repo_root=$(pwd)
. script_fixtures/manifest_daemons.sh

ZAP=${ZAP:-./zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$repo_root/$ZAP" ;;
esac
export ZAP_LIB_DIR="$repo_root/lib" CACHED_INPUTS_MOOD=calm
unset ZAP_NO_MANIFEST_DAEMON ZAP_PROFILE ZAP_ZEST_NO_ISOLATE ZAP_ERROR_FORMAT ZAP_LEAKS_FATAL CACHED_INPUTS_ENTRY

TARGET=cached_inputs
scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-cached-program-inputs.XXXXXX")

# ---------------------------------------------------------------------------
# Sections
# ---------------------------------------------------------------------------

section_names=()
# The numbers of the sections that nobody has waited for yet.
section_pids=()

start_section() {
  # start_section <name> — runs the function of this name beside the others.
  # Its project, log and output are in a directory of the same name.
  local section_dir="$scratch_dir/$1"
  mkdir "$section_dir"
  cp -R script_fixtures/cached_inputs_project "$section_dir/project"
  (
    project="$section_dir/project"
    build_log="$section_dir/build.log"
    fail=0
    output=""
    code=0
    "$1"
    exit "$fail"
  ) >"$section_dir/output" 2>&1 &
  section_names+=("$1")
  section_pids+=("$!")
}

cleanup() {
  local project_dir pid
  for pid in "${section_pids[@]+"${section_pids[@]}"}"; do
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
  done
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

report_failure() {
  # report_failure <description> <reason>
  echo "  FAIL: $1 ($2, exit $code)"
  printf '%s\n' "$output" | tail -n 25 | sed 's/^/    | /'
  fail=1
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
  # expect_cached <description> — the program ran without being built.
  if [ "$code" -eq 0 ] && printf '%s\n' "$output" | grep -q '^\[cached\] '; then
    echo "  PASS: $1"
  else
    report_failure "$1" "expected exit 0 and a \"[cached]\" line"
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
  cat "$project/../edited" >"$project/lib/cached_inputs/source.zap"
}

replace_version() {
  # replace_version <number> — save_version with a new file.
  edit_version "$1"
  mv "$project/../edited" "$project/lib/cached_inputs/source.zap"
}

edit_version() {
  sed "s/\"[0-9][0-9]*\"/\"$1\"/" "$project/lib/cached_inputs/source.zap" >"$project/../edited"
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

change_while_stopped() {
  # change_while_stopped <pid> <change> <check> [<argument>...] — makes the
  # change while the process is stopped. The check says whether it was stopped
  # in time. `built` tells the caller that the change was made.
  local pid=$1 change=$2
  shift 2
  kill -STOP "$pid"
  if ! "$@"; then
    echo "  FAIL: the build had finished before it was stopped"
    fail=1
  fi
  "$change"
  kill -CONT "$pid"
  built=yes
}

# ---------------------------------------------------------------------------
# 1) and 2): builds without a daemon
# ---------------------------------------------------------------------------

changes_between_builds() {
  local line
  export ZAP_NO_MANIFEST_DAEMON=1
  run_project
  for line in "source: 1" "dependency: next door" "file: one" "variable: calm" "sheets: 1"; do
    expect_line "the first build prints \"$line\"" "$line"
  done
  run_project
  expect_cached "a second build without a change uses the program"

  CACHED_INPUTS_MOOD=wild run_project
  expect_line "a changed variable of a macro is compiled" "variable: wild"
  run_project
  expect_line "and so is its old value again" "variable: calm"

  cp "$project/zap.lock" "$project/../zap.lock"
  echo "broken" >>"$project/zap.lock"
  run_project
  expect_error "a changed lock file is read" "InvalidLockfile"
  cat "$project/../zap.lock" >"$project/zap.lock"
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

finished_frontends() {
  # finished_frontends — how many builds without a daemon have finished their
  # frontend in the project: each stages the runtime under a new name then.
  find "$project/.zap-cache/zap_trusted" -name zap_runtime.zig 2>/dev/null | grep -c .
}

kept_program() {
  # kept_program — which snapshot vouches for the project's program now.
  ls -i "$project/.zap-cache/$TARGET.build-plan" 2>/dev/null
}

still_keeps() { [ "$(kept_program)" = "$1" ]; }

run_with_change() {
  # run_with_change <change> — runs the program, and if zap builds it, makes
  # the change while it does: the frontend has read the inputs then, and the
  # backend has not finished. `built` says whether that has happened.
  local kept_before frontends_before build_pid
  built=no
  kept_before=$(kept_program)
  frontends_before=$(finished_frontends)
  (cd "$project" && exec "$ZAP" run "$TARGET") >"$build_log" 2>&1 &
  build_pid=$!
  while [ "$built" = no ] && kill -0 "$build_pid" 2>/dev/null; do
    if [ "$(finished_frontends)" -gt "$frontends_before" ]; then
      change_while_stopped "$build_pid" "$1" still_keeps "$kept_before"
    else
      sleep 0.05
    fi
  done
  wait "$build_pid"
  code=$?
  output=$(cat "$build_log")
}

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
# 3) and 4): daemons and watch sessions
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
  # run_with_change_under_daemon <change> <stage> <count> — runs the program
  # and makes the change while the daemon builds it, when the daemon has
  # finished the stage this many times.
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
    elif [ "$(finished "$2" "$daemon_log")" -ge "$3" ]; then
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

changes_under_a_daemon() {
  export ZAP_PROFILE=1
  # A new daemon builds twice, and reads the sources again for its second
  # build.
  run_with_change_under_daemon replace_version_2 "memory validation" 2
  expect_line "a source that is saved during the last build of a new daemon is compiled" "source: 2"
  save_version 3
  run_with_change_under_daemon save_note_two_and_add_sheet frontend 1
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
}

changes_under_a_watch_session() {
  local watch_log="$project/../watch.log" watch_pid="" frontends_seen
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
  # line. A session that has said nothing for two minutes is waiting.
  local size=0 new_size quiet_since=$SECONDS
  while kill -0 "$watch_pid" 2>/dev/null; do
    if grep -qxF -- "$2" "$watch_log"; then
      echo "  PASS: $1"
      return
    fi
    new_size=$(wc -c <"$watch_log")
    if [ "$new_size" -ne "$size" ]; then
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
# 5) scripts and single test files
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
  export ZAP_SCRIPT_CACHE_DIR="$project/../script-cache"
  cp "$repo_root"/script_fixtures/cached_inputs_script.zap "$repo_root"/script_fixtures/cached_inputs_test.zap "$project/"
  check_file script run cached_inputs_script.zap
  check_file "test file" test cached_inputs_test.zap
}

# ---------------------------------------------------------------------------
# 6) targets with one program name
# ---------------------------------------------------------------------------

linking_directories() {
  # linking_directories — where the daemons keep the object that they link
  # their program from.
  find "$project/.zap-cache" -name 'twin_zcu.o' -exec dirname {} \; | sort -u
}

two_targets_with_one_program_name() {
  local target
  rm -rf "$project"
  cp -R "$repo_root/script_fixtures/twin_targets_project" "$project"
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
start_section changes_under_a_watch_session
start_section scripts_and_single_tests
start_section two_targets_with_one_program_name

failed_sections=0
for index in "${!section_names[@]}"; do
  wait "${section_pids[$index]}" || failed_sections=$((failed_sections + 1))
  unset "section_pids[$index]"
  echo "== $((index + 1))) ${section_names[$index]//_/ } =="
  cat "$scratch_dir/${section_names[$index]}/output"
done

if [ "$failed_sections" -ne 0 ]; then
  echo "cached program inputs acceptance: FAIL"
  exit 1
fi
echo "cached program inputs acceptance: PASS"
