#!/usr/bin/env bash
# Compile and test Zap on the build machine instead of on this one.
#
# Every command copies this worktree there first (committed or not, without
# scratch or build output), runs in that copy, and returns the command's exit
# status. Each worktree has its own copy, caches and logs on the build machine,
# so several can work at once. Ending this script ends the remote command and
# everything it started.
#
# Usage: scripts/remote.sh <command> [arguments]
#
#   zap                     build Zap (ReleaseSafe)
#   suites [-m MODE] [F...] run Zest suites (every test/**/*_test.zap by
#                           default) and list what changed against main
#   suites --record         same, and make the result main's new reference
#   kernel                  concurrency kernel tests, Debug and ReleaseFast
#   unit [FILTER]           unit tests of the compiler and the CLI
#   test                    the whole of `zig build test`
#   zir-test [FILTER]       the ZIR integration tests, one shard per core;
#                           `log zir-test/shard-N` shows one
#   accept [NAME...]        acceptance scripts, script_fixtures/run_NAME.sh
#   run CMD...              any command, in the copied tree
#   log [NAME]              print a log of the last runs, or list them
#   mac zap                 build Zap for macOS there, copy it to tmp/mac/
#   mac kernel              build the kernel tests for macOS there, run them here
#   mac accept [NAME...]    mac zap, then acceptance scripts here with that zap
#                           (script_mode_acceptance by default)
#   toolchain               build the Zig fork that .zig-fork-commit names
#   status                  load, disk and running commands
#   clean                   delete this worktree's copy, caches and logs there
#
# Setup, once per clone:
#   git config zap.buildHost <ssh-host>     (key login, aarch64 Linux)
#   git config zap.zigFork <path>           (default: ~/projects/zig)
#
# ZAP_REMOTE_TIMEOUT=<seconds> limits `run` (default 1800).
set -euo pipefail
cd "$(dirname "$0")/.."

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }

if [ $# -eq 0 ] || [ "$1" = help ] || [ "$1" = --help ]; then
  usage
  exit 0
fi

host=$(git config zap.buildHost || true)
if [ -z "$host" ]; then
  echo "error: no build machine is configured; run: git config zap.buildHost <ssh-host>" >&2
  exit 2
fi

lane=$(git symbolic-ref --quiet --short HEAD || basename "$PWD")
lane=$(printf '%s' "$lane" | tr -c 'A-Za-z0-9._-' '-')
lane_dir=zap-build/lanes/$lane
incoming=$lane_dir/incoming/$$-$RANDOM
ssh_options=(-o BatchMode=yes -o ControlMaster=auto -o "ControlPath=$HOME/.ssh/zap-%C" -o ControlPersist=300
  -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

# The remote side takes the end of its standard input as "the client is gone".
# This pipe never ends while the ssh process that reads it lives.
stdin_pipe=$(mktemp -u "${TMPDIR:-/tmp}/zap-remote.XXXXXX")
mkfifo "$stdin_pipe"
exec 3<> "$stdin_pipe"
rm -f "$stdin_pipe"

sync_tree() {
  ssh "${ssh_options[@]}" "$host" "mkdir -p $lane_dir/tree"
  rsync --archive --compress --mkpath --link-dest=../../tree/ -e "ssh ${ssh_options[*]}" \
    --exclude-from=scripts/remote-excludes.txt \
    ./ "$host:$incoming/"
}

# Runs in the background and waits, so a signal to this script reaches ssh.
worker() {
  local command status=0
  command=$(printf '%q ' env "ZAP_REMOTE_TIMEOUT=${ZAP_REMOTE_TIMEOUT:-1800}" bash "$incoming/scripts/remote-worker.sh" "$@")
  ssh "${ssh_options[@]}" "$host" "$command" <&3 &
  local ssh_process=$!
  trap 'kill "$ssh_process" 2>/dev/null' INT TERM HUP
  wait "$ssh_process" || status=$?
  trap - INT TERM HUP
  return "$status"
}

fetch() { # fetch <path under the lane directory> <local directory>
  mkdir -p "$2"
  rsync --archive --compress --delete -e "ssh ${ssh_options[*]}" "$host:$lane_dir/$1" "$2"
}

fetch_mac_zap() {
  worker mac-zap
  fetch mac/zap/ tmp/mac/zap/
}

command=$1
shift
case $command in
  zap | suites | kernel | unit | test | zir-test | accept | run | log | status)
    if [ "$command" = suites ] && [ "${1:-}" = --record ]; then
      if [ -n "$(git status --porcelain --untracked-files=no)" ] || ! git merge-base --is-ancestor HEAD main; then
        echo "error: only a clean checkout of a commit on main can be the reference" >&2
        exit 2
      fi
      set -- --record "$(git rev-parse --short=12 HEAD)"
    fi
    sync_tree
    worker "$command" "$@"
    ;;
  mac)
    sync_tree
    target=${1:-}
    [ $# -eq 0 ] || shift
    case $target in
      zap)
        fetch_mac_zap
        echo "tmp/mac/zap/bin/zap"
        ;;
      accept)
        [ $# -gt 0 ] || set -- script_mode_acceptance
        fetch_mac_zap
        status=0
        for name in "$@"; do
          home=$(mktemp -d /tmp/zap-mac-accept.XXXXXX) # not under the worktree: #169
          log=tmp/mac/accept-$name.log
          if HOME=$home XDG_CACHE_HOME=$home/cache TMPDIR=$home ZAP=$PWD/tmp/mac/zap/bin/zap bash "script_fixtures/run_$name.sh" > "$log" 2>&1; then
            echo "macOS accept $name: ok"
          else
            echo "macOS accept $name: FAILED, see $log"
            status=1
          fi
          chmod -R u+w "$home" # extracted Zig libraries are read-only
          rm -rf "$home"
        done
        exit "$status"
        ;;
      kernel)
        worker mac-kernel
        fetch mac/kernel/ tmp/mac/kernel/
        status=0
        for mode in Debug ReleaseFast; do
          log=tmp/mac/kernel/$mode.log
          "tmp/mac/kernel/kernel-$mode" > "$log" 2>&1 || status=1
          echo "macOS kernel $mode: $(grep -E '^([0-9]+ passed|All [0-9]+ tests passed)' "$log" || echo "did not finish, see $log")"
        done
        exit "$status"
        ;;
      *)
        echo "error: use 'mac zap', 'mac kernel' or 'mac accept'" >&2
        exit 2
        ;;
    esac
    ;;
  toolchain)
    zig_fork=$(git config zap.zigFork || echo "$HOME/projects/zig")
    commit=$(cat .zig-fork-commit)
    git -C "$zig_fork" push --quiet --force "ssh://$host/~/zap-build/git/zig.git" "$commit:refs/heads/toolchain/${commit:0:12}"
    sync_tree
    worker toolchain
    ;;
  clean)
    # Extracted Zig libraries are read-only, which stops a plain rm.
    ssh "${ssh_options[@]}" "$host" "[ ! -e $lane_dir ] || { chmod -R u+w $lane_dir; rm -rf $lane_dir; }"
    ;;
  *)
    echo "error: unknown command '$command'" >&2
    usage >&2
    exit 2
    ;;
esac
