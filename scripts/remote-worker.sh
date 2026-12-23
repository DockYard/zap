#!/usr/bin/env bash
# The build machine's half of scripts/remote.sh, which is the only thing that
# starts it. It starts from the copy its client just made and does everything
# in the worktree's own directory:
#
#   zap-build/lanes/<worktree>/incoming/*  one copy per client, gone once used
#   zap-build/lanes/<worktree>/tree        what commands run in
#   zap-build/lanes/<worktree>/{cache,install,mac,home,logs}
#   zap-build/toolchains/llvm-21.1.8/<target>-baseline
#   zap-build/toolchains/fork/<commit>/{linux,macos,src}
set -euo pipefail

copy=$(cd "$(dirname "$0")/.." && pwd)
case $copy in
  */incoming/*) incoming=$copy lane_dir=$(dirname "$(dirname "$copy")") ;;
  *) incoming="" lane_dir=$(dirname "$copy") ;; # one of our own --suite, --acceptance-script or --zir-shard processes
esac
build_root=$(dirname "$(dirname "$lane_dir")")
tree=$lane_dir/tree
worker=$tree/scripts/remote-worker.sh
logs=$lane_dir/logs
zap=$lane_dir/install/bin/zap
slot_dir=$build_root/slots
slot_count=$(nproc)

# ---------------------------------------------------------------------------
# One scope per command: a memory limit, and nothing left running afterwards
# ---------------------------------------------------------------------------

if [ -z "${ZAP_REMOTE_SCOPE:-}" ]; then
  export ZAP_REMOTE_SCOPE="zap-$(basename "$lane_dir")-$$"
  exec systemd-run --user --scope --quiet --collect --unit="$ZAP_REMOTE_SCOPE" \
    -p MemoryMax=64G -p MemorySwapMax=0 -p TimeoutStopSec=5 -- bash "$0" "$@"
fi
scratch=/dev/shm/$ZAP_REMOTE_SCOPE

# Extracted Zig libraries are read-only, which stops a plain rm.
remove() {
  if [ -e "$1" ]; then
    chmod -R u+w "$1" 2> /dev/null || true
    rm -rf "$1"
  fi
}

end_everything_else() {
  local status=$? process
  for process in $(cat "/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)/cgroup.procs"); do
    [ "$process" = "$$" ] || kill -KILL "$process" 2> /dev/null || true
  done
  remove "$scratch"
  remove "$incoming"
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
    -Dllvm-lib-path="$llvm/aarch64-linux-gnu-baseline/lib" --prefix "$lane_dir/install")
  export ZAP_ZIG_LIB_DIR=$toolchain/src/lib
}

# Each core is a slot, shared by every worktree, so parallel commands queue
# instead of overloading the machine. The lock lives on descriptor 9, which
# callers close for the process they start.
take_slot() {
  local slot
  while :; do
    for ((slot = 0; slot < slot_count; slot++)); do
      exec 9> "$slot_dir/$slot"
      flock --nonblock 9 && return
    done
    sleep 0.2
  done
}

# run_logged <log name> <command...>: one slot, output to a log, status returned
run_logged() {
  local log=$logs/$1.log status=0
  shift
  mkdir -p "$(dirname "$log")"
  take_slot
  "$@" > "$log" 2>&1 9>&- || status=$?
  exec 9>&-
  return "$status"
}

# A private home in memory, so runs share no cache and leave nothing on disk.
private_home() {
  local home
  home=$(mktemp -d "$scratch/home.XXXXXX")
  export HOME=$home XDG_CACHE_HOME=$home/cache TMPDIR=$home
}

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
  if ! run_logged zap timeout 1800 "$zig" build install -Doptimize=ReleaseSafe "${linux_flags[@]}"; then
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
  ZAP_LIB_DIR=$tree/lib run_logged "$log" timeout --kill-after=5 600 "$zap" test "-Doptimize=$mode" \
    -Druntime-concurrency=on "$tree/$suite" || status=$?
  remove "$HOME"
  counts=$(grep -E '^[0-9]+ tests, [0-9]+ failures' "$logs/$log.log" | tail -1 || true)
  echo "$suite exit=$status ${counts:-no tests ran}" >> "$logs/suites-$mode/summary.txt"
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
    mapfile -t suites < <(cd "$tree" && find test -name '*_test.zap' | sort)
  fi

  start=$SECONDS
  summary=$logs/suites-$mode/summary.txt
  rm -rf "$logs/suites-$mode" && mkdir -p "$logs/suites-$mode"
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

# run_build_step <name> <zig build step> <time limit> [flags...]
run_build_step() {
  local name=$1 step=$2 limit=$3 start=$SECONDS status=0
  shift 3
  private_home
  cd "$tree"
  run_logged "$name" timeout "$limit" "$zig" build "$step" "${linux_flags[@]}" "$@" --summary all || status=1
  [ "$status" = 0 ] || report_failure "$name" "$name"
  echo "$name: $(grep 'Build Summary' "$logs/$name.log" || echo 'no summary') ($((SECONDS - start)) s)"
  return "$status"
}

run_zir_shard() { # run_zir_shard <index> <count>
  private_home
  cd "$tree"
  ZAP_BINARY=$zap ZAP_TEST_SHARD=$1/$2 run_logged "zir-test/shard-$1" timeout --kill-after=5 7200 "$lane_dir/install/bin/zir-tests"
}

run_zir_tests() {
  local start=$SECONDS status=0
  rm -rf "$logs/zir-test"
  cd "$tree"
  if ! run_logged zir-test/build timeout 1800 "$zig" build zir-test-binary -Doptimize=ReleaseSafe "${linux_flags[@]}" ${1:+"-Dzir-test-filter=$1"}; then
    report_failure "zir-test build" zir-test/build
    return 1
  fi
  seq 0 $((slot_count - 1)) | xargs -P "$slot_count" -I '{}' bash "$worker" --zir-shard '{}' "$slot_count" || status=1
  grep -HE '^failed: |^thread .* panic' "$logs"/zir-test/shard-*.log | sed "s#^$logs/zir-test/\(.*\)\.log:#  \1 #" | cut -c1-240 || true
  echo "zir-test: $(awk '/^[0-9]+ passed; / { finished++; passed += $1; skipped += $3; failed += $5 }
    END { printf "%d passed, %d skipped, %d failed", passed, skipped, failed
          if (finished < shards) printf ", %d of %d shards did not finish", shards - finished, shards }' shards="$slot_count" "$logs"/zir-test/shard-*.log) ($((SECONDS - start)) s)"
  return "$status"
}

# The scripts build projects inside the tree, so each gets its own copy.
run_acceptance_script() {
  local name=$1 start=$SECONDS status=0
  private_home
  rsync --archive --exclude-from="$tree/scripts/remote-excludes.txt" "$tree/" "$HOME/tree/"
  cd "$HOME/tree"
  ZAP=$zap run_logged "accept-$name" timeout --kill-after=5 1800 bash "script_fixtures/run_$name.sh" || status=$?
  if [ "$status" = 0 ]; then
    echo "accept $name: ok ($((SECONDS - start)) s)"
  else
    report_failure "accept $name" "accept-$name"
  fi
  return "$status"
}

run_acceptance() {
  [ $# -gt 0 ] || set -- script_mode_acceptance optimize_propagation_acceptance compile_failure_report_acceptance \
    manifest_daemon_identity_acceptance relocation_domain_proof root_exit_status_proof
  build_zap || return 1
  printf '%s\n' "$@" | xargs -P "$slot_count" -n 1 bash "$worker" --acceptance-script
}

run_command() {
  export HOME=$lane_dir/home ZAP=$zap PATH="$(dirname "$zig"):$PATH"
  export XDG_CACHE_HOME=$HOME/cache
  mkdir -p "$HOME"
  cd "$tree"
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
  if ! run_logged mac-zap timeout 1800 "$zig" build install -Doptimize=ReleaseSafe -Dtarget=aarch64-macos -Dcpu=baseline "${fork_flags[@]}" \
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
  for mode in Debug ReleaseFast; do
    run_logged "mac-kernel-$mode" timeout 900 "$zig" test -target aarch64-macos -lc -fstack-check "-O$mode" --test-no-exec \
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

# Builds in one fixed directory with one cache, so a commit that changes a few
# files reuses the rest, and appears under its commit only once it is complete.
build_toolchain() {
  local commit home work output start=$SECONDS
  commit=$(fork_commit "$incoming")
  home=$build_root/toolchains
  output=$home/fork/${commit:0:12}
  if [ -d "$output" ]; then
    echo "toolchain ${commit:0:12}: already built"
    return
  fi
  exec 7> "$home/fork.lock"
  flock 7
  work=$home/fork-work
  rm -rf "$work/src" "$work/output"
  mkdir -p "$work/src" "$work/output"
  git -C "$build_root/git/zig.git" archive "$commit" | tar -x -C "$work/src"
  cd "$work/src"
  local shared=(--zig-lib-dir "$work/src/lib" -Dstatic-llvm -Doptimize=ReleaseSafe -Dcpu=baseline -Dversion-string=0.16.0
    --cache-dir "$work/cache/local" --global-cache-dir "$work/cache/global")
  local linux=(-Dtarget=aarch64-linux-gnu --search-prefix "$home/llvm-21.1.8/aarch64-linux-gnu-baseline" --prefix "$work/output/linux")
  local macos=(-Dtarget=aarch64-macos-none --search-prefix "$home/llvm-21.1.8/aarch64-macos-none-baseline" --prefix "$work/output/macos")
  run_logged toolchain-zig "$home/zig-0.16.0/zig" build -Dno-langref "${shared[@]}" "${linux[@]}" ||
    { report_failure "toolchain ${commit:0:12}: zig" toolchain-zig; return 1; }
  run_logged toolchain-macos "$work/output/linux/bin/zig" build lib "${shared[@]}" "${macos[@]}" &
  local macos_build=$!
  run_logged toolchain-linux "$work/output/linux/bin/zig" build lib "${shared[@]}" "${linux[@]}" ||
    { report_failure "toolchain ${commit:0:12}: Linux archive" toolchain-linux; return 1; }
  wait "$macos_build" || { report_failure "toolchain ${commit:0:12}: macOS archive" toolchain-macos; return 1; }
  cp -r "$work/src" "$work/output/src"
  mkdir -p "$home/fork"
  mv "$work/output" "$output"
  echo "toolchain ${commit:0:12}: ok ($((SECONDS - start)) s)"
}

show_status() {
  echo "load $(cut -d' ' -f1-3 /proc/loadavg) on $slot_count cores; memory $(free -g | awk 'NR==2 {print $7}') GB free; disk $(df -h --output=avail "$build_root" | tail -1 | tr -d ' ') free"
  echo "running: $(systemctl --user list-units --type=scope --no-legend --plain 'zap-*' | awk '{print $1}' | grep -v "^$ZAP_REMOTE_SCOPE" | paste -sd' ' || true)"
  du -sh "$build_root"/lanes/* "$build_root"/toolchains | sed "s#$build_root/##"
}

# ---------------------------------------------------------------------------

case $1 in
  --suite | --acceptance-script | --zir-shard)
    use_toolchain
    trap 'remove "$HOME"' EXIT
    case $1 in
      --suite) run_suite "$2" "$3" ;;
      --acceptance-script) run_acceptance_script "$2" ;;
      --zir-shard) run_zir_shard "$2" "$3" ;;
    esac
    exit
    ;;
esac

# The client holds our standard input open for as long as it lives.
(cat > /dev/null && systemctl --user stop "$ZAP_REMOTE_SCOPE.scope") <&0 &
disown
exec < /dev/null
trap end_everything_else EXIT
mkdir -p "$scratch" "$logs" "$slot_dir" "$tree"

# What commands left behind when their connection broke.
find "$lane_dir/incoming" -mindepth 1 -maxdepth 1 -cmin +120 -exec rm -rf {} +
for stale in /dev/shm/zap-*; do
  systemctl --user is-active --quiet "$(basename "$stale").scope" || remove "$stale"
done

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
    # state, so look again instead of waiting for that command to end.
    exec 8> "$lane_dir/tree.lock"
    flock --shared 8
    update=(rsync --archive --delete --exclude-from="$incoming/scripts/remote-excludes.txt" "$incoming/" "$tree/")
    announced=""
    while [ -n "$("${update[@]}" --dry-run --itemize-changes)" ]; do
      if flock --nonblock 8; then
        "${update[@]}"
      else
        [ -n "$announced" ] || echo "waiting for this worktree's running commands before updating its tree" >&2
        announced=yes
        sleep 1
      fi
      flock --shared 8
    done
    use_toolchain
    case $command in
      zap) build_zap ;;
      suites) run_suites "$@" ;;
      kernel) run_build_step kernel test-kernel 1800 ;;
      unit) run_build_step unit test-unit 5400 ${1:+"-Dtest-filter=$1"} ;;
      test) run_build_step test test 7200 ;;
      zir-test) run_zir_tests "$@" ;;
      accept) run_acceptance "$@" ;;
      run) run_command "$@" ;;
      mac-zap) build_mac_zap ;;
      mac-kernel) build_mac_kernel ;;
      *) echo "error: unknown command '$command'" >&2 && exit 2 ;;
    esac
    ;;
esac
