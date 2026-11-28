#!/bin/sh
# P6-J3 string-blob crossover benchmark runner (plan item 6.3).
#
# Builds `string-blob-bench.zig` against the REAL runtime (`src/runtime.zig`,
# real ARC manager binding — identical module graph to `run-copy-bench.sh`)
# plus the REAL blob domain (`src/runtime/concurrency/blob.zig`), then runs
# each mode foreground with `uptime` recorded before every invocation.
# Results go to `docs/concurrency-bench-results.md` § "P6-J3 string-blob
# crossover"; the measured crossover sets `string_blob_promotion_threshold`
# in `src/runtime.zig`.
#
# Usage:  ./run-string-blob-bench.sh [reps]     # default reps = 7
#         ZAP_FORK_ZIG=/path/to/zig ./run-string-blob-bench.sh
#         ZAP_TREE=/path/to/zap-checkout BENCH_BUILD_DIR=/path/to/out ./run-string-blob-bench.sh
#
# ZAP_TREE (default: the checkout holding this script) is the zap tree whose
# `src/` runtime and blob domain are MEASURED; the harness source always comes
# from this directory. BENCH_BUILD_DIR (default: .string-blob-bench-build
# here) receives the rewritten runtime copy, the Zig cache and the binary; it
# is wiped first.
set -e

FORK_ZIG="${ZAP_FORK_ZIG:-$HOME/projects/zig/zig-out/bin/zig}"
REPS="${1:-7}"
HERE="$(cd "$(dirname "$0")" && pwd)"
cd "$HERE"

echo "# fork compiler: $FORK_ZIG ($("$FORK_ZIG" version))"
echo "# building string-blob bench (ReleaseFast, real runtime + real ARC manager + real blob domain)..."

ZAP_TREE="$(cd "${ZAP_TREE:-$HERE/../..}" && pwd)"
BUILD_DIR="${BENCH_BUILD_DIR:-$HERE/.string-blob-bench-build}"
RUNTIME_SOURCE="$ZAP_TREE/src/runtime.zig"
echo "# measured zap tree: $ZAP_TREE"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
BUILD_DIR="$(cd "$BUILD_DIR" && pwd)"
grep -q 'const RUNTIME_ACTIVE_MANAGER_SOURCE_DEFAULT: bool = false;' "$RUNTIME_SOURCE" || {
  echo "error: RUNTIME_ACTIVE_MANAGER_SOURCE_DEFAULT marker not found in $RUNTIME_SOURCE" >&2
  exit 1
}
sed -e 's/const RUNTIME_ACTIVE_MANAGER_SOURCE_DEFAULT: bool = false;/const RUNTIME_ACTIVE_MANAGER_SOURCE_DEFAULT: bool = true;/' \
  "$RUNTIME_SOURCE" > "$BUILD_DIR/runtime_bound.zig"

# The runtime imports the atom interner and the UTF-8 validator as sibling
# modules (`zap_atom_interner`, `zap_binary_utf8`); the compiler registers
# them for every user binary, so the bench registers them the same way.
"$FORK_ZIG" build-exe -OReleaseFast --name string-blob-bench \
  --dep zapruntime \
  --dep blobdomain \
  -Mmain=string-blob-bench.zig \
  --dep zap_active_manager \
  --dep zap_atom_interner \
  --dep zap_binary_utf8 \
  "-Mzapruntime=$BUILD_DIR/runtime_bound.zig" \
  "-Mzap_active_manager=$ZAP_TREE/src/memory/arc/manager.zig" \
  "-Mzap_atom_interner=$ZAP_TREE/src/runtime/atom_interner.zig" \
  "-Mzap_binary_utf8=$ZAP_TREE/src/runtime/binary_utf8.zig" \
  "-Mblobdomain=$ZAP_TREE/src/runtime/concurrency/blob.zig" \
  --cache-dir "$BUILD_DIR/zig-cache" \
  "-femit-bin=$BUILD_DIR/string-blob-bench"

for mode in send append; do
  echo
  echo "# ==== mode=$mode reps=$REPS ===="
  uptime
  "$BUILD_DIR/string-blob-bench" "$mode" "$REPS"
done
