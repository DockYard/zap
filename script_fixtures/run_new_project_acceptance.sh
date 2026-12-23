#!/usr/bin/env bash
# New project acceptance: the project that `zap init` creates builds, runs and
# passes its tests.
#
#   1) `zap init` in an empty directory creates a project named after it.
#   2) Every `zap` command that `zap init` prints, and every one in the new
#      project's README, succeeds there. The commands are read from that text,
#      so it cannot name one that does not work.
#   3) `zap run` prints the new program's greeting.
#
# Usage: script_fixtures/run_new_project_acceptance.sh
#
# Uses `$ZAP` when set, else `zig-out/bin/zap` (freshly built).
set -u
cd "$(dirname "$0")/.."

ZAP=${ZAP:-./zig-out/bin/zap}
case "$ZAP" in
  /*) ;;
  *) ZAP="$(pwd)/$ZAP" ;;
esac
export ZAP_LIB_DIR="$(pwd)/lib"
export ZAP_NO_MANIFEST_DAEMON=1 # a daemon would outlive this script

scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-new-project-acceptance.XXXXXX")
trap 'rm -rf "$scratch_dir"' EXIT
mkdir "$scratch_dir/my-first-app"
cd "$scratch_dir/my-first-app"

fail=0

report() {
  # report <description> <exit status> <output> <expected line>
  local description=$1 status=$2 output=$3 expected=$4
  if [ "$status" -eq 0 ] && printf '%s\n' "$output" | grep -qxF -- "$expected"; then
    echo "  PASS: $description"
  else
    echo "  FAIL: $description (exit $status, expected a line \"$expected\")"
    printf '%s\n' "$output" | sed 's/^/    | /'
    fail=1
  fi
}

echo "== new project =="
output=$("$ZAP" init 2>&1)
report "zap init" $? "$output" "Created project 'my_first_app'"

commands=$({ printf '%s\n' "$output"; cat README.md; } | sed -n 's/^  *zap //p' | awk '!seen[$0]++')
for expected_command in build run test; do
  report "zap init names zap $expected_command" 0 "$commands" "$expected_command"
done

while IFS= read -r command; do
  # shellcheck disable=SC2086 # split into words on purpose
  output=$("$ZAP" $command 2>&1 < /dev/null)
  status=$?
  case "$command" in
    build)
      output+=$'\n'$(ls zap-out/bin/my_first_app 2>&1)
      expected="zap-out/bin/my_first_app"
      ;;
    run) expected="Howdy!" ;;
    *) expected="Test Suite TBD" ;;
  esac
  report "zap $command" "$status" "$output" "$expected"
done <<< "$commands"

if [ "$fail" -ne 0 ]; then
  echo "new project acceptance: FAIL"
  exit 1
fi
echo "new project acceptance: PASS"
