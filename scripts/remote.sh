#!/usr/bin/env bash
# Compile and test Zap on the build machine instead of on this one.
#
# Every command copies this worktree there first (committed or not, without
# scratch or build output), runs in that copy, and returns the command's exit
# status. Each worktree has its own copy, caches and logs on the build machine,
# so several can work at once. When the connection drops, the command goes on
# and this script connects again and prints what it missed. Ending this script
# ends the command and everything it started.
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
#   zir-test [FILTER]       the ZIR integration tests, one per core at a time;
#                           `log zir-test/N` shows test N
#   accept [NAME...]        acceptance scripts, script_fixtures/run_NAME.sh
#   run [-j CORES] CMD...   any command, in the copied tree. It gets as many
#                           cores as it says, 1 by default, with 8 GB of memory
#                           for each and 4 GB more, and waits until they are
#                           free. What it leaves in $TMPDIR is deleted when it
#                           ends.
#   log [NAME]              print a log of the last runs, or list them
#   mac zap                 build Zap for macOS there, copy it to tmp/mac/
#   mac kernel              build the tests of the kernel and of the runtime's
#                           OS backend for macOS there, run them here
#   mac accept [NAME...]    mac zap, then acceptance scripts here with that zap
#                           (script_mode_acceptance by default)
#   toolchain               build the Zig fork that .zig-fork-commit names
#   status                  load, disk and running commands
#   disconnect              drop this worktree's connection, for example after
#                           a change of network; running commands connect again
#   clean                   end this worktree's commands and delete its copy,
#                           caches and logs there
#
# Setup, once per clone:
#   git config zap.buildHost <ssh-host>     (key login, aarch64 Linux)
#   git config zap.zigFork <path>           (default: ~/projects/zig)
# Setup, once on the build machine:
#   loginctl enable-linger                  (commands outlive the connection)
#
# ZAP_REMOTE_TIMEOUT=<seconds> limits `run` (default 1800).
# ZAP_REMOTE_LEASE=<seconds> is how long a command goes on without a sign of this
# script, and how long this script tries to reach the machine (default 300).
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

lease=${ZAP_REMOTE_LEASE:-300}
lane=$(git symbolic-ref --quiet --short HEAD || basename "$PWD")
lane=$(printf '%s' "$lane" | tr -c 'A-Za-z0-9._-' '-')
lane_dir=zap-build/lanes/$lane
local_dir=$(mktemp -d "${TMPDIR:-/tmp}/zap-remote.XXXXXX")
ssh_log=$local_dir/ssh.log # what ssh itself says, apart from a command's errors
ssh_options=(-E "$ssh_log" -o BatchMode=yes -o ConnectTimeout=20 -o ControlMaster=auto -o ControlPersist=1800
  -o "ControlPath=$HOME/.ssh/zap-$(printf '%s %s' "$host" "$PWD" | cksum | cut -d' ' -f1)"
  -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

running="" # what this script waits for now, see `run`
heartbeat=""
job_unit=""
exec < /dev/null

end_group() { [ -z "$1" ] || kill -- "-$1" 2> /dev/null || true; }

clean_up() {
  end_group "$heartbeat"
  rm -rf "$local_dir"
}
trap clean_up EXIT

# Ends what runs here and there. Nothing waits for the message to the build
# machine, so it is still sent when this script is killed a moment later.
abandon() {
  trap '' INT TERM HUP
  end_group "$running"
  if [ -n "$job_unit" ]; then
    set -m
    remote "systemctl --user stop $job_unit" > /dev/null 2>&1 &
  fi
  exit 143
}
trap abandon INT TERM HUP

# Runs a command as a process group of its own and waits for it, so a signal to
# this script is handled at once and can end the whole command.
run() {
  local status=0
  set -m
  "$@" &
  set +m
  running=$!
  wait "$running" || status=$?
  running=""
  return "$status"
}

# ---------------------------------------------------------------------------
# The connection
# ---------------------------------------------------------------------------

remote() { ssh "${ssh_options[@]}" "$host" "$@"; }

# Runs an ssh or rsync command, again while the build machine cannot be
# reached, so only commands that may run twice.
reach() {
  local status waiting_since="" log=$local_dir/reach.log
  while :; do
    status=0
    run "$@" 2> "$log" || status=$?
    case $status in
      255 | 10 | 12 | 30 | 35) ;; # a lost connection: ssh's status, and rsync's
      *)
        cat "$log" >&2
        return "$status"
        ;;
    esac
    if [ -z "$waiting_since" ]; then
      waiting_since=$SECONDS
      echo "the build machine does not answer; trying again" >&2
    elif [ $((SECONDS - waiting_since)) -ge "$lease" ]; then
      echo "error: the build machine has not answered for $lease s: $(cat "$log" "$ssh_log" | tail -1)" >&2
      return 255
    fi
    run sleep 3
  done
}

fetch() { # fetch <path under the worktree's directory there> <local directory>
  mkdir -p "$2"
  reach rsync --archive --compress --delete -e "ssh ${ssh_options[*]}" "$host:$lane_dir/$1" "$2"
}

# ---------------------------------------------------------------------------
# Jobs: one command on the build machine
# ---------------------------------------------------------------------------

size() { wc -c < "$1" | tr -d ' '; }

# Prints what the job wrote since the last call and goes on to its end. The two
# files hold exactly what arrived, so that the next call asks for the rest. A
# `tee` fails when whoever reads our output is gone; that ends all of this.
follow() {
  {
    {
      local status=0
      remote "bash $job_copy/scripts/remote-worker.sh --follow $(size "$local_dir/out") $(size "$local_dir/err")" <&3 || status=$?
      echo "$status" > "$local_dir/status"
    } 2>&1 >&4 | { tee -a "$local_dir/err" >&2 || kill 0; }
  } 4>&1 | { tee -a "$local_dir/out" || kill 0; }
}

run_job() { # run_job <worker command> [arguments]
  local job=$$-$RANDOM status=0
  job_copy=$lane_dir/jobs/$job/copy
  job_unit=zapjob-$lane-$job
  : > "$local_dir/out"
  : > "$local_dir/err"

  reach remote "mkdir -p $lane_dir/tree $job_copy"
  reach rsync --archive --compress --delete --link-dest=../../../tree/ -e "ssh ${ssh_options[*]}" \
    --exclude-from=scripts/remote-excludes.txt ./ "$host:$job_copy/"
  reach remote "$(printf '%q ' bash "$job_copy/scripts/remote-worker.sh" --start "${ZAP_REMOTE_TIMEOUT:-1800}" "$lease" "$@")"

  # A line every ten seconds tells the build machine that this script lives.
  mkfifo "$local_dir/heartbeat"
  exec 3<> "$local_dir/heartbeat"
  set -m
  while kill -0 $$ 2> /dev/null; do echo && sleep 10; done >&3 2> /dev/null &
  set +m
  heartbeat=$!
  disown "$heartbeat"

  while :; do
    run follow || [ $? != 143 ] || abandon # 143: it ended itself, see there
    status=$(cat "$local_dir/status")
    [ "$status" = 255 ] || break
    reach remote true || break
  done

  end_group "$heartbeat"
  heartbeat=""
  exec 3>&-
  rm "$local_dir/heartbeat"
  job_unit=""
  return "$status"
}

build_mac_zap() {
  run_job mac-zap
  fetch mac/zap/ tmp/mac/zap/
}

# ---------------------------------------------------------------------------

{ # bash reads a script while it runs; it has all of this before it starts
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
    if [ "$command" = run ] && [ "${1:-}" = -j ] && ! [[ ${2:-} =~ ^[1-9][0-9]*$ ]]; then
      echo "error: 'run -j' needs a number of cores" >&2
      exit 2
    fi
    run_job "$command" "$@"
    ;;
  mac)
    target=${1:-}
    [ $# -eq 0 ] || shift
    case $target in
      zap)
        build_mac_zap
        echo "tmp/mac/zap/bin/zap"
        ;;
      accept)
        [ $# -gt 0 ] || set -- script_mode_acceptance
        build_mac_zap
        status=0
        for name in "$@"; do
          home=$(mktemp -d /tmp/zap-mac-accept.XXXXXX) # not under the worktree: #169
          log=tmp/mac/accept-$name.log
          if HOME=$home XDG_CACHE_HOME=$home/.cache TMPDIR=$home ZAP=$PWD/tmp/mac/zap/bin/zap bash "script_fixtures/run_$name.sh" > "$log" 2>&1; then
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
        run_job mac-kernel
        fetch mac/kernel/ tmp/mac/kernel/
        status=0
        for mode in Debug ReleaseFast; do
          log=tmp/mac/kernel/$mode.log
          "tmp/mac/kernel/kernel-$mode" > "$log" 2>&1 || status=1
          echo "macOS kernel $mode: $(grep -E '^([0-9]+ passed|All [0-9]+ tests passed)' "$log" || echo "did not finish, see $log")"
        done
        # dyld loads an inserted library before the program, which is then no
        # longer its first image.
        for inserted in "" /usr/lib/libz.1.dylib; do
          log=tmp/mac/kernel/runtime-os${inserted:+-inserted}.log
          DYLD_INSERT_LIBRARIES=$inserted tmp/mac/kernel/runtime-os > "$log" 2>&1 || status=1
          echo "macOS runtime_os${inserted:+ with an inserted library}: $(grep -E '^([0-9]+ passed|All [0-9]+ tests passed)' "$log" || echo "did not finish, see $log")"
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
    reach remote true
    GIT_SSH_COMMAND="ssh ${ssh_options[*]}" git -C "$zig_fork" push --quiet --force \
      "ssh://$host/~/zap-build/git/zig.git" "$commit:refs/heads/toolchain/${commit:0:12}"
    run_job toolchain
    ;;
  disconnect)
    remote -O exit 2> /dev/null || { echo "there is no connection to drop" >&2 && exit 1; }
    ;;
  clean)
    # Extracted Zig libraries are read-only, which stops a plain rm.
    reach remote "[ ! -e $lane_dir ] || {
      for job in \$(ls $lane_dir/jobs 2> /dev/null); do systemctl --user stop zapjob-$lane-\$job 2> /dev/null; done
      chmod -R u+w $lane_dir && rm -rf $lane_dir; }"
    ;;
  *)
    echo "error: unknown command '$command'" >&2
    usage >&2
    exit 2
    ;;
esac
exit
}
