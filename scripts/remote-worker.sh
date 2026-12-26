#!/usr/bin/env bash
# The build machine's half of scripts/remote.sh, which is the only thing that
# starts it. It starts from the copy its client just made and does everything
# in the worktree's own directory:
#
#   zap-build/lanes/<worktree>/jobs/<job>  one command: the client's `copy`, the
#                                          output (`out`, `err`), how it ended
#                                          (`status`), and `alive`, which is as
#                                          old as the client's last sign of life
#   zap-build/lanes/<worktree>/tree        what commands run in
#   zap-build/lanes/<worktree>/{cache,install,steps,mac,home,logs}
#   zap-build/toolchains/llvm-21.1.8/<target>-baseline
#   zap-build/toolchains/fork/<commit>/{linux,macos,src}
set -euo pipefail

copy=$(cd "$(dirname "$0")/.." && pwd)
case $copy in
  */jobs/*/copy)
    job_dir=$(dirname "$copy")
    lane_dir=$(dirname "$(dirname "$job_dir")")
    export ZAP_JOB=$(basename "$job_dir")
    ;;
  *) lane_dir=$(dirname "$copy") ;; # one of our own --suite, --acceptance-script or --zir-test processes
esac
build_root=$(dirname "$(dirname "$lane_dir")")
tree=$lane_dir/tree
worker=$tree/scripts/remote-worker.sh
logs=$lane_dir/logs
zap=$lane_dir/install/bin/zap
slot_dir=$build_root/slots
slot_count=$(nproc)
spare_slots=8 # see cores_are_idle
complete_run_slots=6 # see take_slots
unit=zapjob-$(basename "$lane_dir")-$ZAP_JOB
scratch=/dev/shm/zapjob-$ZAP_JOB # short, because socket paths have a limit

# Extracted Zig libraries are read-only, which stops a plain rm.
remove() {
  if [ -e "$1" ]; then
    chmod -R u+w "$1" 2> /dev/null || true
    rm -rf "$1"
  fi
}

# ---------------------------------------------------------------------------
# Jobs: every command is a systemd service, so it has a memory limit, outlives
# a connection, and leaves nothing running
# ---------------------------------------------------------------------------

start_job() { # start_job <time limit of `run`> <lease> <command> [arguments]
  if [ ! -e "/var/lib/systemd/linger/$(id -un)" ]; then
    echo "error: run this once on the build machine, or no command outlives its connection: loginctl enable-linger" >&2
    exit 2
  fi
  mkdir "$job_dir/started" 2> /dev/null || return 0 # asked again, because our answer got lost
  local limits=(-p MemoryMax=64G) cores
  touch "$job_dir/out" "$job_dir/err" "$job_dir/alive"
  # All commands together leave a third of the memory to other projects. `run`
  # gets no more cores than it says, and memory for them: a program under test
  # that never stops allocating must not take everybody else's.
  systemctl --user set-property --runtime zapjobs.slice MemoryMax=80G
  if [ "$3" = run ]; then
    cores=$(cores_of_run "${@:4}")
    limits=(-p "CPUQuota=$((100 * cores))%" -p "MemoryMax=$((4 + 8 * cores))G")
  fi
  # Beyond the limits, the settings give a command what a login gives it.
  systemd-run --user --quiet --collect --expand-environment=no --unit="$unit" --slice=zapjobs.slice "${limits[@]}" \
    -p MemorySwapMax=0 -p OOMPolicy=continue -p KillSignal=SIGKILL \
    -p IgnoreSIGPIPE=no -p LimitNOFILE=500000 -p LimitMEMLOCK=infinity \
    -p "StandardOutput=append:$job_dir/out" -p "StandardError=append:$job_dir/err" \
    -p "ExecStopPost=$BASH $copy/scripts/remote-worker.sh --finish" \
    --setenv="ZAP_REMOTE_TIMEOUT=$1" --setenv="ZAP_REMOTE_LEASE=$2" -- "$BASH" "$copy/scripts/remote-worker.sh" "${@:3}"
}

cores_of_run() { if [ "${1:-}" = -j ]; then echo "$2"; else echo 1; fi; } # cores_of_run [-j <cores>] <command...>

# systemd runs this once every process of the job is gone, however it ended.
finish_job() {
  echo "$EXIT_CODE $EXIT_STATUS" > "$job_dir/status"
  remove "$scratch"
}

# Prints a job's output after what its client already has until the job ends,
# and exits with its status, or with 255 when the client is silent.
follow_job() { # follow_job <bytes of `out` the client has> <bytes of `err`>
  local main_process out_process how="" status="" follow=()
  trap 'exit 255' TERM
  trap 'kill $(jobs -p) 2> /dev/null' EXIT
  (
    while read -r -t 60 _; do touch "$job_dir/alive"; done
    kill "$$"
  ) <&0 > /dev/null 2>&1 &
  main_process=$(systemctl --user show --property=MainPID --value "$unit.service")
  [ "$main_process" = 0 ] || follow=(--follow --sleep-interval=0.2 "--pid=$main_process")
  tail "${follow[@]}" --bytes="+$(($1 + 1))" "$job_dir/out" &
  out_process=$!
  tail "${follow[@]}" --bytes="+$(($2 + 1))" "$job_dir/err" >&2 &
  wait "$out_process" "$!"
  until [ "$(systemctl --user show --property=ActiveState --value "$unit.service")" = inactive ]; do sleep 0.1; done
  [ ! -e "$job_dir/status" ] || read -r how status < "$job_dir/status"
  if [ "$how" != exited ]; then
    echo "error: the command was ended on the build machine before it finished" >&2
    exit 137
  fi
  [ "$status" != 255 ] || status=254 # 255 means a lost connection to the client
  exit "$status"
}

# ---------------------------------------------------------------------------
# Toolchain and environment
# ---------------------------------------------------------------------------

fork_commit() { cat "$1/.zig-fork-commit"; }

use_toolchain() {
  local commit
  commit=$(fork_commit "$tree")
  toolchain=$build_root/toolchains/fork/${commit:0:12}
  if [ ! -d "$toolchain" ]; then
    echo "error: the build machine has no toolchain for Zig fork $commit; run: scripts/remote.sh toolchain" >&2
    exit 2
  fi
  zig=$toolchain/linux/bin/zig
  llvm=$build_root/toolchains/llvm-21.1.8
  fork_flags=(-Dzig-fork-root="$toolchain/src" -Dzig-lib-dir="$toolchain/src/lib"
    --cache-dir "$lane_dir/cache/local" --global-cache-dir "$lane_dir/cache/global")
  linux_flags=("${fork_flags[@]}" -Dzap-compiler-lib="$toolchain/linux/lib/libzap_compiler.a"
    -Dllvm-lib-path="$llvm/aarch64-linux-gnu-baseline/lib")
  export ZAP_ZIG_LIB_DIR=$toolchain/src/lib
}

# Each core is a slot, shared by every worktree, so commands queue instead of
# overloading the machine, which makes tests with a time limit fail.
#
# One process at a time collects slots: two that need several could otherwise
# wait for each other. Short commands do it in the order in which they came. The
# many parts of a long command, say all suites, have a queue of their own
# (ZAP_LONG_COMMAND), or a short command would wait behind them. No command gets
# more than half of the slots, so these two never wait for each other either.
#
# A part of a long command gives its core back after a minute or two, and a short
# command can keep several for half an hour. So while a part of a long command
# waits, the first slots are only for them. Otherwise a complete run, which every
# landing needs, gets one or two cores of twenty.
held_slots=()
take_slots() { # take_slots <count>
  local collecting queue=commands slot descriptor stamps=() start=$SECONDS turn="" ticket="" usable first
  local announced=${ZAP_LONG_COMMAND:-}
  if [ "$1" -gt $((slot_count / 2)) ]; then
    echo "error: a command gets at most $((slot_count / 2)) of the $slot_count cores" >&2
    return 2
  fi
  if [ -n "${ZAP_LONG_COMMAND:-}" ]; then queue=collecting; else wait_for_turn "$1"; fi
  exec {collecting}> "$slot_dir/$queue"
  until flock --timeout 20 "$collecting"; do announce_wait "$1"; done
  until [ ${#held_slots[@]} = "$1" ] && enough_memory "$1"; do
    [ ${#held_slots[@]} -lt "$1" ] || sleep 1
    usable=$slot_count
    ! cores_are_idle || usable=$((slot_count + spare_slots))
    first=0
    [ "$queue" = collecting ] || flock --nonblock "$slot_dir/collecting" true || first=$complete_run_slots
    for ((slot = first; slot < usable && ${#held_slots[@]} < $1; slot++)); do
      exec {descriptor}> "$slot_dir/$slot"
      if flock --nonblock "$descriptor"; then
        held_slots+=("$descriptor")
        stamps+=("$slot_dir/$slot.started")
      else
        exec {descriptor}>&-
      fi
    done
    [ ${#held_slots[@]} = "$1" ] || sleep 0.2
    [ $((SECONDS - start)) -lt 20 ] || announce_wait "$1"
  done
  touch "${stamps[@]}"
  exec {collecting}>&-
  if [ -n "$ticket" ]; then rm "$ticket" && exec {turn}>&-; fi
}

# Every waiting command has a ticket, a file with the time of its arrival as its
# name, and holds a lock on it. A ticket that nobody holds is of a command that
# was ended.
wait_for_turn() { # wait_for_turn <count>: sets `turn` and `ticket` of take_slots
  local line=$slot_dir/line tickets
  mkdir -p "$line"
  ticket=$line/$(date +%s%N)-$BASHPID
  exec {turn}> "$slot_dir/ticket-$BASHPID"
  flock "$turn"
  mv "$slot_dir/ticket-$BASHPID" "$ticket" # it joins the line with its lock on
  while tickets=("$line"/*) && [ "${tickets[0]}" != "$ticket" ]; do
    if flock --nonblock "${tickets[0]}" true; then
      rm -f "${tickets[0]}"
    else
      [ $((SECONDS - start)) -lt 20 ] || announce_wait "$1"
      sleep 1
    fi
  done
}

announce_wait() { # announce_wait <count>: once for each time that slots are taken
  [ -n "$announced" ] || echo "waiting for $1 of the build machine's $slot_count cores, or for memory" >&2
  announced=yes
}

# A slot that is taken is not always a busy core: a command that needs seven of
# them holds the first six until the last one is free, and many builds wait for
# each other. So there are spare slots, which count only while the machine has at
# least four idle cores, beyond those that what has just started will need.
sampled_idle=0 sampled_total=0 idle_cores=0
cores_are_idle() {
  local user nice system idle iowait irq softirq steal total started
  read -r _ user nice system idle iowait irq softirq steal _ < /proc/stat
  idle=$((idle + iowait))
  total=$((user + nice + system + idle + irq + softirq + steal)) # in 1/100 s, of all cores
  if [ "$sampled_total" = 0 ] || [ $((total - sampled_total)) -ge $((300 * slot_count)) ]; then
    [ "$sampled_total" = 0 ] || idle_cores=$((slot_count * (idle - sampled_idle) / (total - sampled_total)))
    sampled_idle=$idle sampled_total=$total
  fi
  [ "$idle_cores" -ge 4 ] || return 1
  started=$(find "$slot_dir" -name '*.started' -newermt '20 seconds ago' | wc -l)
  [ $((idle_cores - started)) -ge 4 ]
}

# Memory can run out before the cores do: a build takes up to 4 GB, a build
# daemon keeps as much for five minutes, and other projects use the machine too.
# What has just started counts in full, since it takes a while to get there.
enough_memory() { # enough_memory <slots>
  local started all_commands
  started=$(find "$slot_dir" -name '*.started' -newermt '60 seconds ago' | wc -l)
  all_commands=/sys/fs/cgroup$(dirname "$(sed -n 's/^0:://p' /proc/self/cgroup)")
  awk -v needed=$((4 * (started + $1))) '
    $1 == "MemAvailable:" { machine = $2 / 2^20 - 8 }
    $1 == "anon" || $1 == "shmem" { used += $2 / 2^30 }
    FILENAME ~ /memory.max$/ { limit = $1 / 2^30 }
    END { exit !(needed <= machine && needed <= limit - used) }
  ' /proc/meminfo "$all_commands/memory.stat" "$all_commands/memory.max"
}

release_slots() {
  local descriptor
  for descriptor in "${held_slots[@]}"; do exec {descriptor}>&-; done
  held_slots=()
}

# run_logged <log name> <slots> <command...>: output to a log, status returned.
# The command does not inherit the slots, since what it starts may outlive it.
run_logged() {
  local log=$logs/$1.log slots=$2 status=0
  shift 2
  mkdir -p "$(dirname "$log")"
  take_slots "$slots" || return 2
  (release_slots && exec "$@") > "$log" 2>&1 || status=$?
  release_slots
  return "$status"
}

# Homes are in memory, so what a run leaves behind is gone with the job.
use_home() {
  mkdir -p "$1"
  export HOME=$1 XDG_CACHE_HOME=$1/.cache TMPDIR=$1
}

# A home that shares no cache with any other run.
private_home() { use_home "$(mktemp -d "$scratch/home.XXXXXX")"; }

report_failure() { # report_failure <what> <log name>
  echo "$1: FAILED (scripts/remote.sh log $2)"
  awk '/error:|error\[|FAIL|panic|terminated with signal/ && !seen[$0]++ && shown++ < 12 { print "  " substr($0, 1, 240) }' "$logs/$2.log"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

build_zap() {
  local start=$SECONDS
  cd "$tree"
  if ! run_logged zap 1 timeout 1800 "$zig" build install -Doptimize=ReleaseSafe "${linux_flags[@]}" --prefix "$lane_dir/install"; then
    report_failure "zap build" zap
    return 1
  fi
  echo "zap build: ok ($((SECONDS - start)) s)"
}

run_suite() { # run_suite <mode> <suite>: appends one line to the summary
  local mode=$1 suite=$2 status=0 counts log
  log=suites-$mode/${suite#test/}
  private_home
  cd "$tree"
  ZAP_LIB_DIR=$tree/lib run_logged "$log" 1 timeout --kill-after=5 600 "$zap" test "-Doptimize=$mode" \
    -Druntime-concurrency=on "$tree/$suite" || status=$?
  remove "$HOME"
  counts=$(grep -E '^[0-9]+ tests, [0-9]+ failures' "$logs/$log.log" | tail -1 || true)
  echo "$suite exit=$status ${counts:-no tests ran}" >> "$scratch/suites.txt"
}

run_suites() {
  local mode=Debug record="" reference start summary all=0 status=0
  local suites=()
  while [ $# -gt 0 ]; do
    case $1 in
      -m) mode=$2 && shift 2 ;;
      --record) record=$2 && shift 2 ;;
      *) suites+=("$1") && shift ;;
    esac
  done
  build_zap || return 1
  if [ ${#suites[@]} -eq 0 ]; then
    all=1
    export ZAP_LONG_COMMAND=yes
    mapfile -t suites < <(cd "$tree" && find test -name '*_test.zap' | sort)
  fi

  start=$SECONDS
  summary=$scratch/suites.txt # not among the logs, which another command may be writing too
  printf '%s\n' "${suites[@]}" | xargs -P "$slot_count" -n 1 bash "$worker" --suite "$mode"
  sort -o "$summary" "$summary"
  echo "suites $mode: ${#suites[@]} run in $((SECONDS - start)) s, $(grep -c ' exit=0 ' "$summary" || true) pass, $(grep -vc ' exit=0 ' "$summary" || true) fail"

  reference=$build_root/reference/suites-$mode.txt
  if [ -n "$record" ] && [ "$all" = 1 ]; then
    mkdir -p "$build_root/reference"
    { echo "# main $record" && cat "$summary"; } > "$reference"
    echo "recorded as the reference for main $record"
  elif [ -f "$reference" ]; then
    compare_with_reference "$reference" "$summary" || status=1
  else
    grep -v ' exit=0 ' "$summary" && status=1
  fi
  return "$status"
}

# Lists every suite whose line changed; fails when one that fails now passed
# (or did not exist) in the reference.
compare_with_reference() {
  awk -v main="$(sed -n '1s/^# main //p' "$1")" '
    /^#/ { next }
    { suite = $1; line = $0; sub(/^[^ ]+ /, "", line) }
    FNR == NR { before[suite] = line; next }
    !(suite in before) || before[suite] != line {
      changed++
      printf "  %s\n    main: %s\n    now:  %s\n", suite, (suite in before) ? before[suite] : "not in the reference", line
      if (line !~ /^exit=0 / && (!(suite in before) || before[suite] ~ /^exit=0 /)) worse++
    }
    END {
      if (!changed) print "same results as main " main
      else printf "%d suites differ from main %s, %d of them newly failing\n", changed, main, worse
      exit worse > 0
    }' "$1" "$2"
}

# run_build_step <name> <zig build step> <cores> <time limit> [flags...]
# The steps install a Debug zap, so not where the other commands have theirs. A
# test that hangs is ended after 10 minutes and the others go on.
run_build_step() {
  local name=$1 step=$2 cores=$3 limit=$4 start=$SECONDS status=0
  shift 4
  private_home
  cd "$tree"
  run_logged "$name" "$cores" timeout "$limit" "$zig" build "$step" "-j$cores" --test-timeout 10m "${linux_flags[@]}" \
    --prefix "$lane_dir/steps" "$@" --summary all || status=1
  [ "$status" = 0 ] || report_failure "$name" "$name"
  echo "$name: $(grep 'Build Summary' "$logs/$name.log" || echo 'no summary') ($((SECONDS - start)) s)"
  return "$status"
}

# run_zir_test <number>: appends one line to the results. The tests that follow
# each other on one core share a home, because a cold cache costs each of them
# the extraction of the Zig library and a build of the runtime.
run_zir_test() {
  local status=0 result
  use_home "$scratch/zir-home-$ZAP_ZIR_RUNNER"
  cd "$tree"
  ZAP_BINARY=$zap run_logged "zir-test/$1" 1 timeout --kill-after=5 1800 "$lane_dir/install/bin/zir-tests" "$1" || status=$?
  case $status in
    0) result=passed ;;
    77) result=skipped ;;
    1) result="failed: $(sed -n 's/^failed: //p' "$logs/zir-test/$1.log" | tail -1)" ;;
    124 | 137) result="did not finish: $(sed -n "$1p" "$logs/zir-test/list.log")" ;;
    *) result="crashed: $(sed -n "$1p" "$logs/zir-test/list.log")" ;;
  esac
  echo "$1 $result" >> "$logs/zir-test/results.log"
}

run_zir_tests() {
  local start alone count results=$logs/zir-test/results.log
  # The filter is compiled into the test program, and numbers its tests.
  exec {alone}> "$lane_dir/zir-test.lock"
  if ! flock --nonblock "$alone"; then
    echo "waiting for the ZIR tests that this worktree already runs" >&2
    flock "$alone"
  fi
  start=$SECONDS
  rm -rf "$logs/zir-test"
  cd "$tree"
  if ! run_logged zir-test/build 1 timeout 1800 "$zig" build zir-test-binary -Doptimize=ReleaseSafe "${linux_flags[@]}" \
    --prefix "$lane_dir/install" ${1:+"-Dzir-test-filter=$1"}; then
    report_failure "zir-test build" zir-test/build
    return 1
  fi
  "$lane_dir/install/bin/zir-tests" --list > "$logs/zir-test/list.log"
  [ -n "${1:-}" ] || export ZAP_LONG_COMMAND=yes
  count=$(wc -l < "$logs/zir-test/list.log")
  if [ "$count" = 0 ]; then
    echo "error: no ZIR test has a name with '$1' in it" >&2
    return 1
  fi
  seq "$count" | xargs -P "$slot_count" --process-slot-var=ZAP_ZIR_RUNNER -n 1 bash "$worker" --zir-test
  sort -n -o "$results" "$results"
  grep -vE '^[0-9]+ (passed|skipped)$' "$results" | cut -c1-240 | sed 's/^/  /' || true
  awk -v count="$count" -v seconds="$((SECONDS - start))" '
    { seen[$2]++ }
    END {
      printf "zir-test: %d passed, %d skipped, %d failed", seen["passed"], seen["skipped"], seen["failed:"]
      other = count - seen["passed"] - seen["skipped"] - seen["failed:"]
      if (other) printf ", %d crashed or did not finish", other
      printf " (%d s)\n", seconds
      exit seen["passed"] + seen["skipped"] != count
    }' "$results"
}

# The scripts build projects inside the tree, so each gets its own copy. One that
# runs several builds side by side says so in a line "# Cores: <number>".
run_acceptance_script() {
  local name=$1 start=$SECONDS status=0 cores
  private_home
  rsync --archive --exclude-from="$tree/scripts/remote-excludes.txt" "$tree/" "$HOME/tree/"
  cd "$HOME/tree"
  cores=$(sed -n 's/^# Cores: \([0-9][0-9]*\)$/\1/p' "script_fixtures/run_$name.sh")
  ZAP=$zap run_logged "accept-$name" "${cores:-1}" timeout --kill-after=5 1800 bash "script_fixtures/run_$name.sh" || status=$?
  if [ "$status" = 0 ]; then
    echo "accept $name: ok ($((SECONDS - start)) s)"
  else
    report_failure "accept $name" "accept-$name"
  fi
  cd "$tree"
  remove "$HOME"
  return "$status"
}

run_acceptance() {
  build_zap || return 1
  if [ $# -eq 0 ]; then
    export ZAP_LONG_COMMAND=yes
    set -- script_mode_acceptance optimize_propagation_acceptance compile_failure_report_acceptance \
      manifest_daemon_identity_acceptance cached_program_inputs_acceptance relocation_domain_proof \
      root_exit_status_proof new_project_acceptance two_manager_proof kept_values
  fi
  printf '%s\n' "$@" | xargs -P "$slot_count" -n 1 bash "$worker" --acceptance-script
}

run_command() { # run_command [-j <cores>] <command...>
  take_slots "$(cores_of_run "$@")"
  [ "$1" != -j ] || shift 2
  export HOME=$lane_dir/home TMPDIR=$scratch ZAP=$zap PATH="$(dirname "$zig"):$PATH"
  export XDG_CACHE_HOME=$HOME/.cache
  mkdir -p "$HOME"
  cd "$tree"
  # Only the other commands build zap first.
  if [ -x "$zap" ] && [ -n "$(find src build.zig build.zig.zon .zig-fork-commit -newer "$zap" -print -quit)" ]; then
    echo "note: \$ZAP is from $(date -r "$zap" "+%m-%d %H:%M") and older than the sources here; \`scripts/remote.sh zap\` builds it" >&2
  fi
  timeout --kill-after=5 "${ZAP_REMOTE_TIMEOUT:-1800}" "$@"
}

show_log() {
  if [ $# -eq 0 ]; then
    (cd "$logs" 2> /dev/null && find . -name '*.log' | sed 's#^\./##; s#\.log$##' | sort)
  else
    cat "$logs/${1%.log}.log"
  fi
}

build_mac_zap() {
  local start=$SECONDS
  cd "$tree"
  if ! run_logged mac-zap 1 timeout 1800 "$zig" build install -Doptimize=ReleaseSafe -Dtarget=aarch64-macos -Dcpu=baseline "${fork_flags[@]}" \
    -Dzap-compiler-lib="$toolchain/macos/lib/libzap_compiler.a" -Dllvm-lib-path="$llvm/aarch64-macos-none-baseline/lib" --prefix "$lane_dir/mac/zap"; then
    report_failure "macOS zap build" mac-zap
    return 1
  fi
  echo "macOS zap build: ok ($((SECONDS - start)) s)"
}

build_mac_kernel() {
  local mode status=0 builds=()
  mkdir -p "$lane_dir/mac/kernel"
  cd "$tree"
  run_logged mac-runtime-os 1 timeout 900 "$zig" test -target aarch64-macos -lc --test-no-exec \
    "-femit-bin=$lane_dir/mac/kernel/runtime-os" --cache-dir "$lane_dir/cache/local" --global-cache-dir "$lane_dir/cache/global" \
    src/runtime_os/posix.zig || { report_failure "macOS runtime_os tests" mac-runtime-os; status=1; }
  for mode in Debug ReleaseFast; do
    run_logged "mac-kernel-$mode" 1 timeout 900 "$zig" test -target aarch64-macos -lc -fstack-check "-O$mode" --test-no-exec \
      "-femit-bin=$lane_dir/mac/kernel/kernel-$mode" --cache-dir "$lane_dir/cache/local" --global-cache-dir "$lane_dir/cache/global" \
      src/runtime/concurrency/concurrency.zig &
    builds+=($!)
  done
  for mode in Debug ReleaseFast; do
    wait "${builds[0]}" || { report_failure "macOS kernel tests $mode" "mac-kernel-$mode"; status=1; }
    builds=("${builds[@]:1}")
  done
  return "$status"
}

# Builds in one fixed directory, and the new compiler with one cache, so a commit
# that changes a few files reuses the rest. The archives are built by that new
# compiler, which must not reuse what another one compiled. A toolchain appears
# under its commit only once it is complete.
build_toolchain() {
  local commit home work output start=$SECONDS
  commit=$(fork_commit "$copy")
  home=$build_root/toolchains
  output=$home/fork/${commit:0:12}
  if [ -d "$output" ]; then
    echo "toolchain ${commit:0:12}: already built"
    return
  fi
  exec 7> "$home/fork.lock"
  flock 7
  work=$home/fork-work
  rm -rf "$work/src" "$work/output" "$work/archive-cache"
  mkdir -p "$work/src" "$work/output"
  git -C "$build_root/git/zig.git" archive "$commit" | tar -x -C "$work/src"
  cd "$work/src"
  local shared=(--zig-lib-dir "$work/src/lib" -Dstatic-llvm -Doptimize=ReleaseSafe -Dcpu=baseline -Dversion-string=0.16.0)
  local compiler_cache=(--cache-dir "$work/cache/local" --global-cache-dir "$work/cache/global")
  local archive_cache=(--cache-dir "$work/archive-cache/local" --global-cache-dir "$work/archive-cache/global")
  local linux=(-Dtarget=aarch64-linux-gnu --search-prefix "$home/llvm-21.1.8/aarch64-linux-gnu-baseline" --prefix "$work/output/linux")
  local macos=(-Dtarget=aarch64-macos-none --search-prefix "$home/llvm-21.1.8/aarch64-macos-none-baseline" --prefix "$work/output/macos")
  run_logged toolchain-zig 1 "$home/zig-0.16.0/zig" build -Dno-langref "${shared[@]}" "${compiler_cache[@]}" "${linux[@]}" ||
    { report_failure "toolchain ${commit:0:12}: zig" toolchain-zig; return 1; }
  run_logged toolchain-macos 1 "$work/output/linux/bin/zig" build lib "${shared[@]}" "${archive_cache[@]}" "${macos[@]}" &
  local macos_build=$!
  run_logged toolchain-linux 1 "$work/output/linux/bin/zig" build lib "${shared[@]}" "${archive_cache[@]}" "${linux[@]}" ||
    { report_failure "toolchain ${commit:0:12}: Linux archive" toolchain-linux; return 1; }
  wait "$macos_build" || { report_failure "toolchain ${commit:0:12}: macOS archive" toolchain-macos; return 1; }
  cp -r "$work/src" "$work/output/src"
  mkdir -p "$home/fork"
  mv "$work/output" "$output"
  echo "toolchain ${commit:0:12}: ok ($((SECONDS - start)) s)"
}

taken_slots() {
  local slot taken=0
  for ((slot = 0; slot < slot_count + spare_slots; slot++)); do flock --nonblock "$slot_dir/$slot" true || taken=$((taken + 1)); done
  echo "$taken"
}

show_status() {
  echo "load $(cut -d' ' -f1-3 /proc/loadavg) on $slot_count cores, $(taken_slots) of $slot_count to $((slot_count + spare_slots)) slots taken; memory $(free -g | awk 'NR==2 {print $7}') GB free; disk $(df -h --output=avail "$build_root" | tail -1 | tr -d ' ') free"
  echo "running: $(systemctl --user list-units --type=service --no-legend --plain 'zapjob-*' | awk '{print $1}' | grep -vxF "$unit.service" | paste -sd' ' || true)"
  du -sh "$build_root"/lanes/* "$build_root"/toolchains | sed "s#$build_root/##"
}

# ---------------------------------------------------------------------------

case $1 in
  --start) start_job "${@:2}" && exit ;;
  --finish) finish_job && exit ;;
  --follow) follow_job "$2" "$3" ;;
  --suite | --acceptance-script | --zir-test)
    use_toolchain
    case $1 in
      --suite) run_suite "$2" "$3" ;;
      --acceptance-script) run_acceptance_script "$2" ;;
      --zir-test) run_zir_test "$2" ;;
    esac
    exit
    ;;
esac

(
  while [ $(($(date +%s) - $(stat -c %Y "$job_dir/alive"))) -lt "$ZAP_REMOTE_LEASE" ]; do sleep 10; done
  echo "error: ending this command, because nothing came from its client for $ZAP_REMOTE_LEASE s" >&2
  systemctl --user stop "$unit.service"
) &
disown
mkdir -p "$scratch" "$logs" "$slot_dir" "$tree"

# A process that is ended for lack of memory looks like one that crashes. The
# events of a group count `oom` for its own limit only.
report_lack_of_memory() {
  local group ended
  group=/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)
  ended=$(awk '$1 == "oom_kill" { print $2 }' "$group/memory.events")
  if [ "$ended" = 0 ]; then
    return
  elif grep -qx 'oom 0' "$group/memory.events"; then
    echo "warning: the build machine ran out of memory and ended processes of this command ($ended); do not blame the code for what failed" >&2
  else
    echo "warning: this command took more than its $(awk '{ print $1 / 2^30 }' "$group/memory.max") GB of memory, so processes of it were ended ($ended)" >&2
  fi
}
trap report_lack_of_memory EXIT

# Jobs that ended an hour ago, and those that never got to start.
(
  flock --nonblock 6 || exit 0
  find "$lane_dir/jobs" -mindepth 2 -maxdepth 2 -name status -mmin +60 -printf '%h\0' | xargs -0 --no-run-if-empty rm -rf
  find "$lane_dir/jobs" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} +
) 6> "$lane_dir/jobs.lock"

command=$1
shift
case $command in
  toolchain) build_toolchain ;;
  status) show_status ;;
  log) show_log "$@" ;;
  *)
    # Commands of one worktree may run together. The tree changes only while
    # none runs, and a command runs only in a tree equal to its client's copy.
    # When another command holds the tree it may be bringing it to that same
    # state, so look again instead of waiting for that command to end. The time
    # of a directory changes with files that are not copied, so it is ignored.
    exec 8> "$lane_dir/tree.lock"
    flock --shared 8
    update=(rsync --archive --omit-dir-times --delete --exclude-from="$copy/scripts/remote-excludes.txt" "$copy/" "$tree/")
    announced=""
    while compared=$SECONDS && [ -n "$("${update[@]}" --dry-run --itemize-changes)" ]; do
      if ! flock --nonblock 8; then
        [ -n "$announced" ] || echo "waiting for this worktree's running commands before updating its tree" >&2
        announced=yes
        # Two commands that compare at the same time keep each other from the
        # lock. This one holds nothing while it waits, for a little longer than a
        # comparison takes, so it gets the lock when the other one lets go.
        if ! flock --timeout $((SECONDS - compared + 5)) 8; then
          flock --shared 8
          continue
        fi
      fi
      # Every build of the fork calls itself 0.16.0, so zig takes what another
      # one compiled for its own.
      if [ "$(fork_commit "$copy")" != "$(fork_commit "$tree" 2> /dev/null)" ]; then
        for cache in "$lane_dir/cache" "$lane_dir/home/.cache" "$tree/.zig-cache"; do remove "$cache"; done
      fi
      "${update[@]}"
      flock --shared 8
    done
    use_toolchain
    case $command in
      zap) build_zap ;;
      suites) run_suites "$@" ;;
      kernel) run_build_step kernel test-kernel 4 1800 ;;
      unit) run_build_step "unit${1:+-$(tr -c 'A-Za-z0-9._\n-' - <<< "${1:0:100}")}" test-unit 2 5400 ${1:+"-Dtest-filter=$1"} ;;
      # The tests that drive an installed zap run many compiles, so they get the
      # ReleaseSafe one: it takes half the time of the Debug one.
      test) build_zap && export ZAP_LONG_COMMAND=yes && run_build_step test test 8 7200 "-Dzap-under-test=$zap" ;;
      zir-test) run_zir_tests "$@" ;;
      accept) run_acceptance "$@" ;;
      run) run_command "$@" ;;
      mac-zap) build_mac_zap ;;
      mac-kernel) build_mac_kernel ;;
      *) echo "error: unknown command '$command'" >&2 && exit 2 ;;
    esac
    ;;
esac
