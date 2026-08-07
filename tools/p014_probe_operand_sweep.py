#!/usr/bin/env python3
"""P0-14 round-7 emission sweep: classify every probe-shaped SP operand.

Compiles the SAME fixture the fork's `frame_fixture_source` declares, on
every admitted target at every optimize mode, and counts the SP-based
probe-shaped memory operands by the FOUR axes the round-7 rule
discriminates: displacement class, index presence, displacement
magnitude, and index scale.

The point of the sweep is not the recogniser's own verdict — that is
what the gate cells assert. It is the COST of the tightened rule on real
compiler output: how many operands each admitted target/mode emits in
the classes the rule still admits, and how many in the classes round 7
newly rejects. A cell that loses every admitted operand loses its probed
classification, which turns correctly probed code into reported
violations, so "no cell drops to zero" is the measurement that licenses
the tightening.

The classifier here is written from the AT&T operand grammar
independently of both Zig implementations, on purpose: a sweep that
imported the recogniser would report what the recogniser does rather
than what the compiler emits, and could not detect the two disagreeing.

Usage:

    ZAP_GATE_ZIG_EXE=<fork zig> tools/p014_probe_operand_sweep.py \
        [--fixture <path>]
    tools/p014_probe_operand_sweep.py --zig <fork zig> [--fixture <path>]

The compiler is REQUIRED and is never resolved from PATH: the table is a
property of the compiler that produced it, and a PATH `zig` on a
developer host produces different figures (see `main`). An unspecified
compiler exits 2 rather than guessing.

Prints one row per (target, optimize) cell and a MEASURED/ASSUMED
summary line. Exit status is non-zero when any cell has zero admitted
operands, because that is the condition the tightening must not create.
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile

# The probe stride the policy pins: the minimum page size across
# supported targets, mirrored from `probe_stride_bytes` in both gates.
PROBE_STRIDE_BYTES = 4096

# Every target `supportsStackProbing` admits under the LLVM backend that
# this host can cross-compile and disassemble.
TARGETS = [
    "aarch64-macos",
    "aarch64-linux-gnu",
    "x86_64-linux-gnu",
    "x86-linux-gnu",
]

OPTIMIZE_MODES = ["Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall"]

# The fixture the fork's `frame_fixture_source` declares, verbatim. Kept
# here as a file the caller points at rather than duplicated inline, so
# the sweep and the fork cells cannot describe different frames.
DEFAULT_FIXTURE = "tools/p014_frame_fixture.zig"

INSTRUCTION_RE = re.compile(r"^\s*[0-9a-f]+:\s+(?:[0-9a-f]{2} )+\s*(\S+)\s*(.*)$")

X86_STACK_POINTERS = {"%rsp", "%esp", "%sp"}


def is_x86_stack_pointer(text):
    return text.strip() in X86_STACK_POINTERS


def split_operand_fields(operands):
    """Split AT&T operands on commas OUTSIDE parentheses."""
    fields = []
    depth = 0
    current = []
    for character in operands:
        if character == "(":
            depth += 1
        elif character == ")":
            depth -= 1
        if character == "," and depth == 0:
            fields.append("".join(current).strip())
            current = []
            continue
        current.append(character)
    if current:
        fields.append("".join(current).strip())
    return fields


def strip_objdump_comment(operands):
    for marker in ("#", "//", ";"):
        at = operands.find(marker)
        if at != -1:
            operands = operands[:at]
    return operands.strip()


def parse_memory_operand(field):
    """Return (displacement_text, base, index, scale) or None."""
    field = field.strip()
    open_at = field.find("(")
    if open_at == -1:
        return None
    close_at = field.find(")", open_at)
    if close_at == -1:
        return None
    displacement = field[:open_at].strip()
    inside = field[open_at + 1 : close_at]
    parts = [part.strip() for part in inside.split(",")]
    base = parts[0] if parts else ""
    index = parts[1] if len(parts) > 1 else ""
    scale = parts[2] if len(parts) > 2 else ""
    return displacement, base, index, scale


def parse_integer(text):
    text = text.strip()
    if not text:
        return None
    negative = text.startswith("-")
    if negative:
        text = text[1:]
    try:
        value = int(text, 0)
    except ValueError:
        return None
    return -value if negative else value


def classify_operand(field):
    """Classify one SP-based memory operand into a round-7 bucket.

    Returns one of:
      "empty"           admitted: empty/zero displacement, no index
      "neg"             admitted: negative displacement, no index
      "neg_idx"         admitted: negative >= stride, unscaled index
      "bare_idx"        rejected: empty/zero displacement WITH an index
      "neg_idx_bad"     rejected: negative with an index, but sub-stride
                        magnitude or a scale other than 1
      "positive"        rejected: positive displacement
      None              not an SP-based memory operand
    """
    parsed = parse_memory_operand(field)
    if parsed is None:
        return None
    displacement, base, index, scale = parsed
    if not is_x86_stack_pointer(base):
        return None
    has_index = index != ""

    if displacement.startswith("-"):
        if not has_index:
            return "neg"
        magnitude = parse_integer(displacement)
        if magnitude is None:
            return "neg_idx_bad"
        if abs(magnitude) < PROBE_STRIDE_BYTES:
            return "neg_idx_bad"
        # No scale field means scale 1; an explicit "1" is the same.
        if scale == "":
            return "neg_idx"
        scale_value = parse_integer(scale)
        if scale_value != 1:
            return "neg_idx_bad"
        return "neg_idx"

    if has_index:
        return "bare_idx"
    if displacement == "":
        return "empty"
    value = parse_integer(displacement)
    if value is None:
        return "positive"
    return "empty" if value == 0 else "positive"


def line_is_probe_shaped(mnemonic, fields):
    """True when the line is a probe SHAPE: a zero write or discarded read.

    This is the population the recogniser examines, and the population
    the BARE-INDEXED column counts. Real emission contains many
    bare-indexed SP operands that are ordinary indexed loads and stores;
    those are not probe shaped and are deliberately NOT counted here.
    """
    if len(fields) != 2:
        return False
    source, destination = fields[0], fields[1]
    if "(" not in destination:
        return False
    if mnemonic.startswith("mov") or mnemonic.startswith("xor"):
        return source in ("$0x0", "$0")
    if mnemonic.startswith("test"):
        return is_x86_stack_pointer(source)
    return False


AARCH64_PROBE_RE = re.compile(r"\b(str|ldr)\s+xzr,\s*\[sp(.*)$")


def classify_aarch64(operands_text):
    """Classify an aarch64 `xzr` access through SP.

    aarch64 has no index+scale addressing in the forms the backends emit
    for probes, so its operands land in `empty`, `neg`, or `positive`
    only. Counted so the sweep's per-cell floors mean something on the
    primary target.
    """
    rest = operands_text
    if rest.startswith("]"):
        return "empty"
    if not rest.startswith(", #"):
        return None
    immediate = rest[3:]
    end = 0
    while end < len(immediate) and (
        immediate[end] in "0123456789abcdefABCDEFx-"
    ):
        end += 1
    value = parse_integer(immediate[:end])
    if value is None:
        return None
    if value < 0:
        return "neg"
    return "empty" if value == 0 else "positive"


BUCKETS = ["empty", "neg", "neg_idx", "bare_idx", "neg_idx_bad", "positive"]


def sweep_listing(listing):
    counts = {bucket: 0 for bucket in BUCKETS}
    for raw_line in listing.splitlines():
        line = raw_line.rstrip("\r")

        aarch64_match = AARCH64_PROBE_RE.search(line)
        if aarch64_match is not None:
            bucket = classify_aarch64(aarch64_match.group(2).strip())
            if bucket is not None:
                counts[bucket] += 1
            continue

        match = INSTRUCTION_RE.match(line)
        if match is None:
            continue
        mnemonic = match.group(1)
        operands = strip_objdump_comment(match.group(2))
        if "%" not in operands:
            continue
        fields = split_operand_fields(operands)
        if not line_is_probe_shaped(mnemonic, fields):
            continue
        bucket = classify_operand(fields[1])
        if bucket is not None:
            counts[bucket] += 1
    return counts


def compile_and_disassemble(zig, fixture, target, optimize, work_dir):
    object_path = os.path.join(work_dir, f"p014-{target}-{optimize}.o")
    compile_result = subprocess.run(
        [
            zig,
            "build-obj",
            fixture,
            "-target",
            target,
            f"-O{optimize}",
            f"-femit-bin={object_path}",
            "-fstack-check",
        ],
        capture_output=True,
        text=True,
    )
    if compile_result.returncode != 0:
        return None, compile_result.stderr

    argv = ["objdump", "-d"]
    if target.endswith("-macos"):
        argv.append("--macho")
    argv.append(object_path)
    disassemble_result = subprocess.run(argv, capture_output=True, text=True)
    if disassemble_result.returncode != 0:
        return None, disassemble_result.stderr
    return disassemble_result.stdout, None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default=os.environ.get("ZAP_GATE_ZIG_EXE"))
    parser.add_argument("--fixture", default=DEFAULT_FIXTURE)
    arguments = parser.parse_args()

    # P0-14 ROUND 8. NO PATH FALLBACK. The sweep's output is a property of the
    # compiler that produced it, so silently resolving `zig` from PATH would let
    # the same command print two different tables depending on which compiler
    # the shell happened to expose. On this host that is not hypothetical: the
    # asdf shim on PATH fails all 8 aarch64 cells outright and reports 597 in
    # x86_64-linux-gnu Debug's positive column where the fork reports 589. A
    # table published as evidence must name its compiler, so an unspecified
    # compiler is a hard error, never a guess.
    zig = arguments.zig
    if zig is None:
        print(
            "P0-14 sweep: no compiler specified.\n"
            "  The published table is compiler-specific — the fork and a PATH\n"
            "  `zig` do NOT produce the same figures — so this tool refuses to\n"
            "  guess. Set ZAP_GATE_ZIG_EXE or pass --zig with the fork build\n"
            "  the evidence is to be attributed to, e.g.\n"
            "    ZAP_GATE_ZIG_EXE=~/projects/zig/zig-out/bin/zig \\\n"
            "      tools/p014_probe_operand_sweep.py",
            file=sys.stderr,
        )
        return 2
    if not (os.path.isfile(zig) and os.access(zig, os.X_OK)):
        print(
            f"P0-14 sweep: compiler is not an executable file: {zig}",
            file=sys.stderr,
        )
        return 2
    fixture = os.path.abspath(arguments.fixture)
    if not os.path.exists(fixture):
        print(f"fixture not found: {fixture}", file=sys.stderr)
        return 2

    print("P0-14 round-7 probe-operand emission sweep")
    print(f"compiler: {zig}")
    print(f"fixture:  {fixture}")
    print(f"stride:   {PROBE_STRIDE_BYTES}")
    print()
    print("Columns are counts of PROBE-SHAPED SP-based memory operands —")
    print("zero-valued writes and discarded reads through an SP base. They are")
    print("NOT counts of SP-based operands in general; ordinary indexed loads")
    print("and stores off SP are not probe shaped and are not counted.")
    print()
    header = (
        f"{'target':<20}{'mode':<14}"
        f"{'empty':>7}{'neg':>6}{'neg+idx':>9} | "
        f"{'bare-idx':>9}{'neg+idx':>9}{'positive':>10}"
    )
    print(header)
    print(
        f"{'':<20}{'':<14}{'':>7}{'':>6}{'':>9} | "
        f"{'(probe-':>9}{'bad mag':>9}{'':>10}"
    )
    print(
        f"{'':<20}{'':<14}{'':>7}{'':>6}{'':>9} | "
        f"{'shaped)':>9}{'or scale':>9}{'':>10}"
    )
    print("-" * len(header))

    failures = []
    totals = {bucket: 0 for bucket in BUCKETS}
    cell_count = 0
    with tempfile.TemporaryDirectory() as work_dir:
        for target in TARGETS:
            for optimize in OPTIMIZE_MODES:
                listing, error = compile_and_disassemble(
                    zig, fixture, target, optimize, work_dir
                )
                if listing is None:
                    print(f"{target:<20}{optimize:<14}  FAILED: {error.strip()[:60]}")
                    failures.append(f"{target} {optimize}: compile/disassemble failed")
                    continue
                counts = sweep_listing(listing)
                cell_count += 1
                for bucket in BUCKETS:
                    totals[bucket] += counts[bucket]
                admitted = counts["empty"] + counts["neg"] + counts["neg_idx"]
                print(
                    f"{target:<20}{optimize:<14}"
                    f"{counts['empty']:>7}{counts['neg']:>6}{counts['neg_idx']:>9} | "
                    f"{counts['bare_idx']:>9}{counts['neg_idx_bad']:>9}"
                    f"{counts['positive']:>10}"
                )
                if admitted == 0:
                    failures.append(
                        f"{target} {optimize}: ZERO admitted probe operands — "
                        "this cell loses its probed classification"
                    )

    print("-" * len(header))
    print(
        f"{'TOTAL':<20}{'':<14}"
        f"{totals['empty']:>7}{totals['neg']:>6}{totals['neg_idx']:>9} | "
        f"{totals['bare_idx']:>9}{totals['neg_idx_bad']:>9}{totals['positive']:>10}"
    )
    print()
    print(f"cells measured: {cell_count}")
    newly_rejected = totals["bare_idx"] + totals["neg_idx_bad"]
    print(
        "operands the round-6/round-7 axes newly reject: "
        f"{newly_rejected} (bare-indexed {totals['bare_idx']}, "
        f"negative with bad magnitude or scale {totals['neg_idx_bad']})"
    )
    if failures:
        print()
        print("FAILURES:")
        for failure in failures:
            print(f"  {failure}")
        return 1
    print(
        "every measured cell keeps at least one admitted probe operand: "
        "no target/mode combination loses its probed classification"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
