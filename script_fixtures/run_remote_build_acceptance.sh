#!/usr/bin/env bash
# Acceptance harness for scripts/remote.sh, the command that compiles and tests
# Zap on the build machine instead of on the machine you edit on.
#
# Agents trust its exit status and trust it to leave nothing running, so those
# are the properties asserted here, against the real build machine:
#
#   1) a command runs on the build machine, in the synced tree
#   2) arguments arrive unchanged (spaces, quotes)
#   3) the command's exit status is returned
#   4) git data, scratch and build output are not synced, and a change to them
#      keeps no command waiting for the running ones
#   5) a command over its time limit is ended and returns 124
#   6) a background process a command leaves behind is ended with it, and what
#      it leaves in $TMPDIR is deleted
#   7) ending the local script ends the remote command
#   8) a command survives its connection: the script connects again and the
#      output and the exit status are complete
#   9) a command whose script was killed outright ends when its lease does
#  10) an uncommitted file is synced, and disappears there once deleted here
#  11) two commands started together after an edit run at the same time
#
# Cell 1 syncs the tree. Cells 2 to 9 use that tree, so they run side by side.
#
# Usage: script_fixtures/run_remote_build_acceptance.sh
# Needs `git config zap.buildHost <ssh-host>`; without it the run fails.
set -u
cd "$(dirname "$0")/.."

remote=scripts/remote.sh
probe_file="remote-acceptance-probe-$$.txt"
marker=$((700000 + $$ % 100000))
output_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-remote-acceptance.XXXXXX")
trap 'rm -rf "$probe_file" "$output_dir"' EXIT

check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then
    echo "  PASS: $1"
  else
    echo "  FAIL: $1 (expected '$2', got '$3')"
  fi
}

still_running() { # still_running <sleep-seconds>: how many such sleeps run on the build machine
  "$remote" run sh -c 'ps -eo args= | grep -cx "sleep $1"' sh "$1" 2>/dev/null
}

wait_until() { # wait_until <count> <sleep-seconds>: prints the last count, after 20 s at most
  local count="" start=$SECONDS
  while [ $((SECONDS - start)) -lt 20 ]; do
    count=$(still_running "$2")
    [ "$count" = "$1" ] && break
    sleep 1
  done
  echo "$count"
}

cell_1() {
  check "1) runs on the build machine, in the synced tree" "Linux build.zig" \
    "$("$remote" run sh -c 'echo "$(uname -s) $(ls build.zig)"' 2>/dev/null)"
}

cell_2() {
  check "2) arguments arrive unchanged" "a b|c\"d|e'f|\$HOME|%n|" \
    "$("$remote" run printf '%s|' 'a b' 'c"d' "e'f" '$HOME' '%n' 2>/dev/null)"
}

cell_3() {
  "$remote" run sh -c 'exit 7' > /dev/null 2>&1
  check "3) the exit status is returned" 7 $?
}

cell_4() {
  mkdir -p tmp zig-out
  touch "tmp/$probe_file" "zig-out/$probe_file"
  check "4a) git data, scratch and build output are not synced" "none" \
    "$("$remote" run sh -c 'ls -d .git "tmp/$1" "zig-out/$1" 2>/dev/null | head -1 | grep . || echo none' sh "$probe_file" 2> "$output_dir/ignored-err")"
  check "4b) a change to them keeps no command waiting" "" "$(cat "$output_dir/ignored-err")"
  rm -f "tmp/$probe_file" "zig-out/$probe_file"
  rmdir tmp zig-out 2>/dev/null
}

cell_5() {
  ZAP_REMOTE_TIMEOUT=2 "$remote" run sleep 30 > /dev/null 2>&1
  check "5) a command over its time limit returns 124" 124 $?
}

cell_6() {
  local scratch
  scratch=$("$remote" run sh -c "touch \$TMPDIR/left; sleep $((marker + 1)) > /dev/null 2>&1 & echo \$TMPDIR" 2>/dev/null)
  check "6a) a background process is ended with its command" 0 "$(still_running $((marker + 1)))"
  check "6b) its scratch is deleted" "zapjob gone" \
    "$("$remote" run sh -c 'echo "$(basename "$1" | cut -d- -f1) $([ -e "$1" ] && echo there || echo gone)"' sh "$scratch" 2>/dev/null)"
}

cell_7() {
  "$remote" run sleep $((marker + 2)) > /dev/null 2>&1 &
  local client=$!
  check "7a) the remote command was running" 1 "$(wait_until 1 $((marker + 2)))"
  kill "$client" 2>/dev/null
  wait "$client" 2>/dev/null
  check "7b) ending the local script ends it" 0 "$(wait_until 0 $((marker + 2)))"
}

cell_8() {
  "$remote" run sh -c 'echo before; echo first >&2; sleep 15; echo after; echo last >&2; exit 9' \
    > "$output_dir/out" 2> "$output_dir/err" &
  local client=$!
  for _ in $(seq 20); do
    grep -q before "$output_dir/out" && break
    sleep 0.5
  done
  "$remote" disconnect > /dev/null 2>&1
  check "8a) the connection drops" 0 $?
  wait "$client"
  check "8b) the exit status arrives over the next one" 9 $?
  check "8c) so does the output, all of it, once" "before after " "$(tr '\n' ' ' < "$output_dir/out")"
  check "8d) and the errors" "first last " "$(grep -E '^(first|last)$' "$output_dir/err" | tr '\n' ' ')"
}

cell_9() {
  # Killed outright, it cannot delete its own temporary directory.
  TMPDIR=$output_dir ZAP_REMOTE_LEASE=15 "$remote" run sleep $((marker + 3)) > /dev/null 2>&1 &
  local client=$!
  check "9a) the remote command was running" 1 "$(wait_until 1 $((marker + 3)))"
  kill -KILL "$client"
  wait "$client" 2>/dev/null
  sleep 25
  check "9b) a command whose script was killed ends with its lease" 0 "$(wait_until 0 $((marker + 3)))"
}

cell_10() {
  echo "uncommitted" > "$probe_file"
  check "10a) an uncommitted file is synced" "uncommitted" "$("$remote" run cat "$probe_file" 2>/dev/null)"
  rm -f "$probe_file"
  check "10b) a deleted file is deleted there" "gone" \
    "$("$remote" run sh -c '[ -e "$1" ] && echo there || echo gone' sh "$probe_file" 2>/dev/null)"
}

cell_11() {
  local start=$SECONDS first second
  echo "edited" > "$probe_file"
  "$remote" run sleep 8 > /dev/null 2>&1 &
  first=$!
  "$remote" run sleep 8 > /dev/null 2>&1 &
  second=$!
  wait "$first" && wait "$second"
  check "11) two commands started together run together" "0, in less than 16 s" \
    "$?, $([ $((SECONDS - start)) -lt 16 ] && echo "in less than 16 s" || echo "in $((SECONDS - start)) s")"
}

echo "== remote build acceptance =="
cell_1 > "$output_dir/results" 2>&1
for cell in 2 3 4 5 6 7 8 9; do
  "cell_$cell" > "$output_dir/cell-$cell" 2>&1 &
done
wait
for cell in 2 3 4 5 6 7 8 9; do cat "$output_dir/cell-$cell"; done >> "$output_dir/results"
{ cell_10; cell_11; } >> "$output_dir/results" 2>&1
cat "$output_dir/results"

if [ "$(grep -c '^  PASS: ' "$output_dir/results")" = 19 ] && [ "$(grep -vc '^  PASS: ' "$output_dir/results")" = 0 ]; then
  echo "remote build acceptance: PASS"
else
  echo "remote build acceptance: FAIL"
  exit 1
fi
