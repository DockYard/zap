#!/bin/sh
# E1 kernel benchmark runner (P1-J6; re-run by every later phase).
#
# Builds `bench.zig` against the REAL concurrency kernel
# (`src/runtime/concurrency/concurrency.zig`), then runs each requested mode
# foreground with `uptime` recorded immediately before every invocation (the
# ledger's quiet-machine discipline).
#
# Usage:  ./run-kernel-bench.sh [mode ...]    # default: pingpong spawn spawn-serial wake
#         ZAP_FORK_ZIG=/path/to/zig ./run-kernel-bench.sh
#         ZAP_TREE=/path/to/zap-checkout BENCH_BUILD_DIR=/path/to/out ./run-kernel-bench.sh
#
# ZAP_TREE (default: the checkout holding this script) is the zap tree whose
# kernel is MEASURED; the harness source (`bench.zig`) always comes from this
# directory, so one harness measures any commit's kernel. BENCH_BUILD_DIR
# (default: .kernel-bench-build here) receives the Zig cache and the `bench`
# binary; it is wiped first.
#
# MUST build with the Zap Zig fork: stock Zig 0.16.0 drops the aarch64 x30
# clobber of the fiber context switch (E9). The image is built with
# `-fstack-check`: the kernel's spawn admission refuses a fiber stack in an
# image compiled without stack probes (`fiber_context.zig`,
# `stackCheckPolicyOfRunningImage`) — the same policy `build.zig` sets on the
# production kernel.
set -eu

FORK_ZIG="${ZAP_FORK_ZIG:-$HOME/projects/zig/zig-out/bin/zig}"
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

ZAP_TREE="$(cd "${ZAP_TREE:-$HERE/../..}" && pwd)"
BUILD_DIR="${BENCH_BUILD_DIR:-$HERE/.kernel-bench-build}"
echo "# fork compiler: $FORK_ZIG ($("$FORK_ZIG" version))"
echo "# measured zap tree: $ZAP_TREE"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd "$BUILD_DIR" && pwd)"

echo "# building kernel bench (ReleaseFast, stack-check, real kernel)..."
"$FORK_ZIG" build-exe -OReleaseFast -fstack-check --name bench \
  --dep concurrency \
  -Mmain=bench.zig \
  "-Mconcurrency=$ZAP_TREE/src/runtime/concurrency/concurrency.zig" \
  --cache-dir "$BUILD_DIR/zig-cache" \
  "-femit-bin=$BUILD_DIR/bench"

if [ "$#" -eq 0 ]; then
  set -- pingpong spawn spawn-serial wake
fi
for mode in "$@"; do
  echo
  echo "# ==== mode=$mode ===="
  uptime
  "$BUILD_DIR/bench" "$mode"
done
