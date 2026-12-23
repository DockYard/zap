# Security Remediation Evidence

> **The ledger is retired (2026-12-15).** `ledger.json` is no longer maintained. Its final state is at commit `eb443e74`: [`ledger.json` at `eb443e74`](https://github.com/DockYard/zap/blob/eb443e74/docs/security-remediation/ledger.json). The live backlog is the GitHub `0.1` milestone in `DockYard/zap`. References below to the ledger describe how the campaign recorded state while the ledger existed; do not update a ledger, and record current status in the program's GitHub issue instead.

This directory contains concise, repository-tracked, commit-bound closure packages. Raw logs, corpora, traces, binaries, benchmark JSON, and large test outputs stay in immutable content-addressed or CI artifacts; tracked evidence records preserve exact invocation, outcome, digest, and retrieval location.

No program evidence package is created by the initial documentation checkpoint because no reproducer, fix, matrix, benchmark, or critic run was executed during that work. Do not create a PASS record from design intent or historical audit judgment.

## Naming

Use one primary file per program:

```text
evidence/P0-01.md
...
evidence/P0-17.md
```

A program file may reference multiple runs and commit sets. Preserve historical rejected or superseded results; mark their state rather than rewriting them as current approval.

## Required closure package

Every program evidence file must identify:

1. **Program and commit set** — program ID, active commit-set ID, exact Zap commits, exact Zig-fork commits, dependency commits, branch names, atomicity, and compatibility state.
2. **Audit traceability** — roadmap IDs, candidate/verification IDs, critic job IDs, immutable audit artifact URI, and SHA-256 source digest.
3. **Threat boundary** — normalized actor/boundary labels and the claim blocked by the program. Link to the audit record; do not copy its full narrative.
4. **Original reproducer** — exact command, cwd, environment, toolchain heads, target/mode/manager/gate/cache cell, expected vulnerable behavior, observed behavior, exit code/signal, raw artifact URI, and SHA-256.
5. **Fixed behavior** — post-fix regression command and result, including the precise typed rejection, process-local failure, success value, or other allowed outcome.
6. **Refutations and negative controls** — alternate macro, alias, named/dynamic, optimization, target, rollback, lifecycle, teardown, cache, and incremental entry paths applicable to the program.
7. **Matrix coverage** — every required cell and every omitted cell with a reviewed `not_applicable_reason`.
8. **Correctness gate** — program-specific tests, source/fork tests, and sequential full `zig build test` result.
9. **Performance gate** — compatible baseline ID, result ID, sample count, raw metrics, median/minimum/p95/MAD or standard deviation/CV as applicable, absolute and percentage delta, noise floor, and verdict.
10. **Critic gate** — required lenses, iteration number, commit set, commands, findings, adjudication, verdict, and evidence digest.
11. **Residual risk and closure** — unsupported cases, accepted risk, claim wording unlocked, closed-by reviewer, and closure timestamp.
12. **Restart block** — last good commit set, current blocker, next exact command, prerequisites, gotchas, and expected next observation.

## Compact run record

Use this logical shape when recording a run in a program file or future machine-readable index:

```json
{
  "run_id": "P0-XX-<kind>-<timestamp>",
  "program_id": "P0-XX",
  "commit_set_id": "CS-P0-XX-NN",
  "kind": "pre_fix_repro|post_fix_regression|refutation|negative_control|full_suite|benchmark|critic",
  "command": "<exact command>",
  "cwd": "<absolute path>",
  "environment": {},
  "toolchain_heads": {
    "zap": "<commit>",
    "zig_fork": "<commit>"
  },
  "matrix_cell": {},
  "expected": "<machine-checkable expectation>",
  "observed": "<exact outcome>",
  "exit_code": null,
  "signal": null,
  "duration_ms": null,
  "metrics": {},
  "artifact": {
    "uri": "<immutable retrievable URI>",
    "sha256": "<digest>"
  },
  "operator": "<name or automation identity>",
  "timestamp": "<UTC timestamp>",
  "verdict": "pass|fail|blocked|inconclusive"
}
```

Use JSON `null` for unavailable data. Never reconstruct an unavailable value, replace an exit/signal with prose PASS, or omit a failing terminal state.

## Evidence immutability and freshness

- Bind every run to a named commit set and exact matrix cell.
- Store raw outputs at a retrievable immutable URI and record SHA-256. A local ignored path alone cannot close a program.
- Treat historical audit verdicts as source evidence, not approval of remediation commits.
- Any relevant source, fork, dependency, build configuration, matrix, harness, or baseline change makes the affected evidence and critic verdict stale.
- Preserve stale records for lineage; add a new run instead of mutating the old outcome.
- Never pair Zap and fork commits by timestamp. Record explicit arrays and compatibility.
- Never claim cache, artifact, TLS, memory, or process properties beyond the matrix actually run.

## Matrix rules

Required axes were normalized in the ledger (final state at `eb443e74`):

- optimization mode;
- target and architecture;
- memory manager;
- concurrency gate;
- cache/build generation;
- scheduler shape;
- sanitizer or guarded-memory mode;
- deterministic fault/OOM injection;
- interoperability peer or corpus.

Exact required cells are specified per program before implementation. An omitted cell counts as uncovered unless it has a reviewed `not_applicable_reason`. Labels such as `all modes`, `cross-platform`, or `default manager` are not evidence.

## Performance evidence

Use pinned inputs and paired/interleaved same-session comparisons. Preserve raw samples and host/load provenance. Minimum sample count is five after any required warmup.

For compile generations, retain `/usr/bin/time -l`, all available `ZAP_PROFILE` and daemon stage records, toolchain-identity statistics, cache result/miss reason, and artifact digest/size. Missing threshold-suppressed fields remain null.

For runtime and code-size work, use the relevant existing harness named by the active program and record median, minimum, p95, dispersion, absolute delta, percentage delta, and noise floor. Do not compare different commits, compiler/fork digests, targets, modes, managers, gates, cache classes, or host/load classes.

A regression is blocking unless an independent reviewer accepts a documented security/correctness tradeoff. Do not weaken a security invariant to make a benchmark green.

## Critic evidence

Each program checkpoint permits at most three iterations. Record each iteration separately with the exact immutable commit set.

The required lenses are:

- security/adversarial alternate-entry review;
- correctness, ownership, and failure-atomicity review;
- performance and compile-time review.

Stop on approval, a blocking finding, non-comparable/nondeterministic evidence, unavailable required coverage, or the third iteration. Persist the blocker and next action. Do not retry silently or carry approval to a changed commit set.

## Safety and command policy

- TDD: the reproducer/regression test is committed red before implementation.
- User-visible semantics belong in Zap/Zest where expressible.
- Generic fork behavior uses fork tests and the fork source stdlib.
- Run the full `zig build test` sequentially and alone for closure.
- Never run `zig build zir-test` as part of this campaign.
- Gate-on, daemon, TLS, and high-load benchmark runs execute alone with explicit terminal-state handling.
- External-network TLS runs are observational interoperability evidence, never the sole deterministic gate.

## Minimal program template

```markdown
# P0-XX — <title>

## State and commit set

## Audit references

## Threat boundary and blocked claims

## Pre-fix reproducer

## Fixed behavior

## Refutations and negative controls

## Matrix

## Correctness results

## Performance comparison

## Critic iterations

## Residual risk and closure

## Restart
```

A file is a closure package only after all required sections contain commit-bound evidence. Empty headings or planned commands do not advance a program's recorded status.
