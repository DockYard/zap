#!/usr/bin/env bash
# Differential fuzzer for fiber switches and thread-local variables on arm64 (#435, #445, #469).
#
# Usage: tools/fiber_switch_fuzz/fuzz.sh linux|macos FROM TO [TOOLCHAIN]
#   FROM, TO   seeds; each is a program of 40 functions, run with 15 inputs each
#   TOOLCHAIN  the first 12 digits of a fork commit that the build machine has; default: .zig-fork-commit
#   MODE=fresh in the environment renews every pointer to a thread-local after each suspension
#
# gen.py writes random functions that suspend at random points. On the other side of the switch rt.zig overwrites
# every register and may change the thread, so what a function reads from its registers and thread-locals afterwards
# shows whether the compiler got the switch right. ReleaseSafe, ReleaseFast and ReleaseSmall have to print what Debug
# prints. A program that differs is reported with the functions (f0, f1, ...) whose results differ.
#
# Everything is built on the build machine, in $TMPDIR. The macOS programs run here, in a directory that is deleted.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
system=$1 from=$2 to=$3 toolchain=${4:-}

job='
set -u
cd "$TMPDIR"
cat > rt.zig <<"RT_END"
'$(cat "$here/rt.zig")'
RT_END
cat > gen.py <<"GEN_END"
'$(cat "$here/gen.py")'
GEN_END
export TMP=$TMPDIR ZIG=zig LIB=$ZAP_ZIG_LIB_DIR
if [ -n "$TOOLCHAIN" ]; then
  t=$(cd "$(dirname "$ZAP_ZIG_LIB_DIR")/../../$TOOLCHAIN" && pwd); ZIG=$t/linux/bin/zig LIB=$t/src/lib
fi
program() {
  seed=$1; d=$TMP/s$seed; mkdir "$d"; cp "$TMP/rt.zig" "$d/"; cd "$d"
  python3 -I "$TMP/gen.py" "$seed" 40 $MODE > p.zig
  flags=""; [ $((seed % 2)) = 1 ] && flags="-mcpu=baseline" # half of the programs without SVE
  [ "$SYSTEM" = macos ] && flags="-target aarch64-macos -fno-strip"
  for mode in Debug ReleaseSafe ReleaseFast ReleaseSmall; do
    "$ZIG" build-exe -O$mode $flags p.zig --name $mode --zig-lib-dir "$LIB" --cache-dir "$d/c" --global-cache-dir "$TMP/g" > log 2>&1 ||
      { echo "seed $seed $mode: does not compile: $(grep -m1 error log | cut -c1-200)" >&2; break; }
    if [ "$SYSTEM" = macos ]; then cp $mode "$TMP/out/$seed-$mode"; continue; fi
    timeout 120 ./$mode > $mode.txt 2> /dev/null; status=$?
    if [ $status != 0 ] || ! cmp -s Debug.txt $mode.txt; then
      echo "seed $seed $mode $flags: exit $status, $(diff Debug.txt $mode.txt | grep -c "^>") lines differ, in $(diff Debug.txt $mode.txt | grep "^>" | cut -d" " -f2 | sort -u | tr "\n" " " | cut -c1-160)"
      echo "$seed" >> "$TMP/differ"
    fi
  done
  if [ -s Debug.txt ]; then wc -l < Debug.txt >> "$TMP/lines"; fi
  cd "$TMP"; rm -rf "$d"
}
export -f program
mkdir out; touch differ lines
seq $FROM $TO | xargs -P 10 -I{} bash -c "program {}"
if [ "$SYSTEM" = macos ]; then tar -C out -cz . | base64 -w0; else
  echo "Linux: $(wc -l < lines) programs, $(awk "{n+=\$1} END {print n+0}" lines) results compared per mode, $(sort -u differ | wc -l) programs differ"
fi'
run() {
  scripts/remote.sh run env SYSTEM="$system" FROM="$from" TO="$to" TOOLCHAIN="$toolchain" MODE="${MODE:-}" bash -c "$job"
}

if [ "$system" = linux ]; then run; exit; fi

out=$(mktemp -d "${TMPDIR:-/tmp}/zap-fuzz.XXXXXX")
trap 'rm -rf "$out"' EXIT
run | base64 -d | tar -xz -C "$out"
programs=0 lines=0 differ=0
for seed in $(seq "$from" "$to"); do
  [ -x "$out/$seed-ReleaseSmall" ] || continue
  timeout 120 "$out/$seed-Debug" > "$out/debug.txt" || { echo "seed $seed Debug: failed"; continue; }
  programs=$((programs + 1)) lines=$((lines + $(wc -l < "$out/debug.txt"))) same=1
  for mode in ReleaseSafe ReleaseFast ReleaseSmall; do
    status=0; timeout 120 "$out/$seed-$mode" > "$out/release.txt" 2> /dev/null || status=$?
    [ $status = 0 ] && cmp -s "$out/debug.txt" "$out/release.txt" && continue
    echo "seed $seed $mode: exit $status, $(diff "$out/debug.txt" "$out/release.txt" | grep -c '^>') lines differ"
    same=0
  done
  [ $same = 1 ] || differ=$((differ + 1))
done
echo "macOS: $programs programs, $lines results compared per mode, $differ programs differ"
