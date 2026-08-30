# Ledger reconciliation gap — 44 unrecorded commits on P0-07

Date: 2026-08-30
Status: **open**, blocks `ledger_commit_set_gate_test`

## What the gate requires

`tools/ledger_commit_set_gate_test.zig:848` holds the program whose branch is
**checked out** to a strict rule: its active commit set must reach the branch
tip. Exactly one omission is allowed, only at the tip, and only for a commit
whose paths are entirely inside the campaign's document set — that is, the
reconciliation commit being authored at that moment.

The design is deliberate and worth preserving. An earlier round anchored both
ends of the range to the ledger itself, so every prefix of the true set passed;
it failed on its first live test. The tip is a fact the document cannot move.

## The gap

P0-07's active set is `P0-07-CS-28`, whose last SHA is `54906d47`.
`git log 54906d47..HEAD` is **44 commits**, and **none of the 44 are recorded
anywhere in the ledger** (checked across every `zap_commits`, `fork_commits`,
and `dependency_commits` array in the document).

Composition:
  - **4 commits from this session**: `4735bfe4` (OwnedResult adaptation),
    `9cc42b5c` (compile every test target against the fork std), `f48f891d`
    (stop publishing atomic files through debug_io), `f08fc4a0` (task-474 red
    checkpoint). Plus fork commit `66b9c332` (`Dir.writeFileAtomic`), which the
    ledger's `fork_commits` should carry.
  - **40 pre-existing commits**, `14d22c9c..f5568b28`, of which **38 touch
    source** and 2 are docs-only. By their messages these are R4-F3 red/green
    pairs completing canonical BindingId authority for binary patterns.

So the ledger was already ~40 commits behind before this session began. This is
pre-existing reconciliation debt, not drift introduced here.

## Why this is not a one-line fix

The gate is satisfiable only by naming all 44. Appending my 4 to a new active
set leaves the other 40 unnamed and *not* at the tip, so the gate still fails —
correctly.

Writing a single set covering all 44 would mean authoring `atomicity`,
`compatibility_state`, and `summary` fields for 38 source commits from a
different working session. Those fields are the ledger's actual content; the SHA
list is just the index. Summarising work I did not do, from commit subjects
alone, risks putting fiction into the campaign's system of record — which is a
worse outcome than a red gate that accurately says "unreconciled".

## Recommended shape

Two commit sets, not one:

  - **`P0-07-CS-29`** — the 40 pre-existing commits (`14d22c9c..f5568b28`).
    Needs its summary from whoever holds that context, or an explicit,
    truthful record that the set is being indexed for the gate with a
    summary deferred. Do not invent one.
  - **`P0-07-CS-30`** — this session's 4 Zap commits plus fork `66b9c332`.
    Summary can be written accurately now; the material is in
    `docs/security-remediation/evidence/p0-07/task474-critic-rounds.md`.

The reconciliation commit that writes them is the single allowed unnamed tip
commit, provided it touches only `docs/security-remediation/`.

## Also needs updating in the same pass

  - `branch_checkpoint.fork_branch` is `null`; fork work now exists on
    `security/remediation-wave-4-p0-07-zir-inspection`.
  - `next_steps` still reads "execute and commit the R4-F3 red tests before
    changing production code" — R4-F3 is committed and task 474 is now a
    committed red checkpoint.
  - `restart.current_blocker` predates all of this.
  - The three carried-forward decisions for task 475 belong in `next_steps`.
