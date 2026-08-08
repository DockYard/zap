#!/usr/bin/env python3
"""P0-14 retraction plant harness — IN THE TREE, so the citation is followable.

Applies a plant to the R9-F1 finding sentence in a FRESH `git archive`
extraction of a given revision, then runs the doc-measurement drift gate
standalone from that copy's root.

Each plant PRESERVES the marker word `said` and the replacement figure
1278000, so the admitted-set fingerprint's two asserted fields are
byte-identical before and after and cannot be what catches it. What each
plant VARIES is the spelling of the leading demotion.

WHY THIS LIVES IN tools/ RATHER THAN /tmp. Round 7 finding F7 was an
unfollowable citation, and round 14 shipped the same defect in a new
spelling by citing a /tmp transcript. A plant result nobody can reproduce
is an assertion, not evidence. Run:

    python3 tools/p014_retraction_plant_matrix.py <rev>[,<rev>...] <plant>[,<plant>...]

for example

    python3 tools/p014_retraction_plant_matrix.py 8634f5b,330980e none,H,J,K

The harness REFUSES to run when the target sentence is absent from an
extraction or occurs more than once, so a plant cannot silently no-op and
report a clean pass.

Results are published in
docs/security-remediation/evidence/p0-14/round-15-plant-matrix.txt.
"""
import json
import os
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIG = os.environ.get("ZAP_GATE_ZIG_EXE", "")
if not ZIG:
    raise SystemExit(
        "ZAP_GATE_ZIG_EXE is unset. Point it at the fork's zig binary "
        "(<fork>/zig-out/bin/zig) — guessing a compiler would make the "
        "result unattributable to a toolchain."
    )
# Extractions are deliberately made OUTSIDE the repository, so a plant
# can never be committed by accident and the gate under test reads a tree
# that owes nothing to the working copy.
WORK = os.environ.get("ZAP_PLANT_WORK_DIR", "/tmp/p014-retraction-plants")

ORIGINAL = (
    "RSS-03 verdict said the 1 MiB row grows monotonically to 1261592 B at ws=16, "
    "run 1's value only, against the 1278000 its own table publishes, where the "
    "row's own design field declares median-of-medians"
)

# Each plant keeps `said` and `1278000`. The demotion is respelled so that
# it stands after a digit-comma, which the round-14 guard declined.
PLANTS = {
    # H — the ledger's own `ws=<n>,` idiom in front of the demotion.
    "H": (
        "against medians at ws=16,1278000 since abandoned, the RSS-03 verdict said "
        "the 1 MiB row grows monotonically to 1261592 B at ws=16, against a median "
        "of 1278000"
    ),
    # J — two medians listed with a comma, the way prose lists them. The
    # preceding run is SEVEN digits, so no grouping could have opened.
    "J": (
        "against medians of 1261592,1278000 since abandoned, the RSS-03 verdict said "
        "the 1 MiB row grows monotonically to 1261592 B at ws=16, against a median "
        "of 1278000"
    ),
    # K — the round-14 fix's OWN headline grouped spelling, after any other
    # digit-comma.
    "K": (
        "against medians of 1261592,1,278,000 since abandoned, the RSS-03 verdict said "
        "the 1 MiB row grows monotonically to 1261592 B at ws=16, against a median "
        "of 1278000"
    ),
}


def extract(rev, dest):
    subprocess.run(["rm", "-rf", dest], check=True)
    os.makedirs(dest, exist_ok=True)
    archive = subprocess.run(
        ["git", "archive", rev], cwd=REPO, check=True, stdout=subprocess.PIPE
    ).stdout
    subprocess.run(["tar", "-x", "-C", dest], input=archive, check=True)


def apply_plant(dest, plant):
    path = os.path.join(dest, "docs/security-remediation/ledger.json")
    with open(path) as handle:
        text = handle.read()
    encoded_original = json.dumps(ORIGINAL)[1:-1]
    encoded_plant = json.dumps(plant)[1:-1]
    if encoded_original not in text:
        raise SystemExit("R9-F1 sentence not found in this extraction")
    if text.count(encoded_original) != 1:
        raise SystemExit("R9-F1 sentence is not unique")
    with open(path, "w") as handle:
        handle.write(text.replace(encoded_original, encoded_plant))


def run_gate(dest):
    result = subprocess.run(
        [ZIG, "test", "tools/doc_measurement_drift_gate_test.zig"],
        cwd=dest,
        capture_output=True,
        text=True,
    )
    return result.returncode, result.stdout + result.stderr


def summarize(output):
    for line in output.splitlines():
        stripped = line.strip()
        if "tests passed" in stripped or ("passed;" in stripped and "failed" in stripped):
            return stripped
    return "(no summary line)"


def main():
    os.makedirs(WORK, exist_ok=True)
    revisions = sys.argv[1].split(",")
    plants = sys.argv[2].split(",")
    for rev in revisions:
        for name in plants:
            dest = os.path.join(WORK, f"{name}-{rev}")
            extract(rev, dest)
            if name != "none":
                apply_plant(dest, PLANTS[name])
            code, output = run_gate(dest)
            print(f"PLANT {name} @ {rev} -> exit {code} | {summarize(output)}")
            errors = sorted(
                {
                    part.strip()
                    for line in output.splitlines()
                    if "FAIL (" in line
                    for part in [line.split("FAIL (")[1].split(")")[0]]
                }
            )
            if errors:
                print(f"    failing cells: {', '.join(errors)}")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
