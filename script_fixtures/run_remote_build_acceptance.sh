#!/usr/bin/env bash
# Acceptance harness for scripts/remote.sh, the command that compiles and tests
# Zap on the build machine instead of on the machine you edit on.
#
# Agents trust its exit status and trust it to leave nothing running, so those
# are the properties asserted here, against the real build machine:
#
#   1) a command runs on the build machine, in the synced tree
#   2) an uncommitted file is synced, and disappears there once deleted here
#   3) arguments arrive unchanged (spaces, quotes)
#   4) the command's exit status is returned
#   5) scratch and build output are not synced
#   6) a command over its time limit is ended and returns 124
#   7) a background process a command leaves behind is ended with it
#   8) ending the local script ends the remote command
#   9) two commands started together after an edit run at the same time
#  10) a command survives its connection: the script connects again and the
#      output and the exit status are complete
#  11) a command whose script was killed outright ends when its lease does
#
# Usage: script_fixtures/run_remote_build_acceptance.sh
# Needs `git config zap.buildHost <ssh-host>`; without it the run fails.
set -u
cd "$(dirname "$0")/.."

remote=scripts/remote.sh
probe_file="remote-acceptance-probe-$$.txt"
marker=$((700000 + $$ % 100000))
fail=0
output_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-remote-acceptance.XXXXXX")
trap 'rm -rf "$probe_file" "$output_dir"' EXIT

check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then
    echo "  PASS: $1"
  else
    echo "  FAIL: $1 (expected '$2', got '$3')"
    fail=1
  fi
}

still_running() { # still_running <sleep-seconds>: how many such sleeps run on the build machine
  "$remote" run sh -c 'ps -eo args= | grep -cx "sleep $1"' sh "$1" 2>/dev/null
}

wait_until_gone() { # wait_until_gone <sleep-seconds>: 0 once none is left, else the count after 15 s
  local count=""
  for _ in 1 2 3 4 5; do
    count=$(still_running "$1")
    [ "$count" = 0 ] && break
    sleep 2
  done
  echo "$count"
}

echo "== remote build acceptance =="

check "1) runs on the build machine, in the synced tree" "Linux build.zig" \
  "$("$remote" run sh -c 'echo "$(uname -s) $(ls build.zig)"' 2>/dev/null)"

echo "uncommitted" > "$probe_file"
check "2a) an uncommitted file is synced" "uncommitted" "$("$remote" run cat "$probe_file" 2>/dev/null)"
rm -f "$probe_file"
check "2b) a deleted file is deleted there" "gone" \
  "$("$remote" run sh -c '[ -e "$1" ] && echo there || echo gone' sh "$probe_file" 2>/dev/null)"

check "3) arguments arrive unchanged" "a b|c\"d|e'f|\$HOME|" \
  "$("$remote" run printf '%s|' 'a b' 'c"d' "e'f" '$HOME' 2>/dev/null)"

"$remote" run sh -c 'exit 7' > /dev/null 2>&1
check "4) the exit status is returned" 7 $?

check "5) scratch and build output are not synced" "none" \
  "$("$remote" run sh -c 'ls -d .git tmp zig-out .zig-cache .claude 2>/dev/null | head -1 | grep . || echo none' 2>/dev/null)"

ZAP_REMOTE_TIMEOUT=2 "$remote" run sleep 30 > /dev/null 2>&1
check "6) a command over its time limit returns 124" 124 $?

"$remote" run sh -c "sleep $((marker + 1)) > /dev/null 2>&1 & exit 0" > /dev/null 2>&1
check "7) a background process is ended with its command" 0 "$(wait_until_gone $((marker + 1)))"

"$remote" run sleep $((marker + 2)) > /dev/null 2>&1 &
client=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(still_running $((marker + 2)))" = 1 ] && break
  sleep 1
done
started=$(still_running $((marker + 2)))
kill "$client" 2>/dev/null
wait "$client" 2>/dev/null
check "8a) the remote command was running" 1 "$started"
check "8b) ending the local script ends it" 0 "$(wait_until_gone $((marker + 2)))"

echo "edited" > "$probe_file"
start=$SECONDS
"$remote" run sleep 8 > /dev/null 2>&1 &
"$remote" run sleep 8 > /dev/null 2>&1 &
wait
elapsed=$((SECONDS - start))
check "9) two commands started together run together" yes "$([ "$elapsed" -lt 15 ] && echo yes || echo "no, $elapsed s")"

"$remote" run sh -c 'echo before; echo first >&2; sleep 15; echo after; echo last >&2; exit 9' \
  > "$output_dir/out" 2> "$output_dir/err" &
client=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  grep -q before "$output_dir/out" && break
  sleep 1
done
"$remote" disconnect > /dev/null 2>&1
check "10a) the connection drops" 0 $?
wait "$client"
check "10b) the exit status arrives over the next one" 9 $?
check "10c) so does the output, all of it, once" "before after " "$(tr '\n' ' ' < "$output_dir/out")"
check "10d) and the errors" "first last " "$(grep -E '^(first|last)$' "$output_dir/err" | tr '\n' ' ')"

ZAP_REMOTE_LEASE=15 "$remote" run sleep $((marker + 3)) > /dev/null 2>&1 &
client=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(still_running $((marker + 3)))" = 1 ] && break
  sleep 1
done
kill -KILL "$client"
wait "$client" 2>/dev/null
sleep 30
check "11) a command whose script was killed ends with its lease" 0 "$(wait_until_gone $((marker + 3)))"

if [ "$fail" -eq 0 ]; then
  echo "remote build acceptance: PASS"
else
  echo "remote build acceptance: FAIL"
fi
exit "$fail"
