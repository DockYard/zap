# Security Remediation Campaign

This directory is the repository-tracked record of Zap's whole-language security remediation campaign: its roadmap, wave records, evidence, critic decisions, and archived specifications.

> **The ledger is retired (2026-12-15).** `ledger.json` and its gates are no longer maintained and have been removed from the tree. Its final state is at commit `eb443e74`: [`ledger.json` at `eb443e74`](https://github.com/DockYard/zap/blob/eb443e74/docs/security-remediation/ledger.json). The live backlog is the GitHub issue tracker, milestone `0.1`, in `DockYard/zap`. Wherever this directory says to read, update, or regenerate from the ledger, that instruction is historical: track status and remaining work in the GitHub milestone instead. The P0 index and CD-NN tables below are a frozen snapshot, not live status.

## Current release posture

As of the ledger's final state (`eb443e74`, [`ledger.json`](https://github.com/DockYard/zap/blob/eb443e74/docs/security-remediation/ledger.json)), eight of the 17 P0 programs were `verified`: P0-03, P0-08, P0-11, P0-12, P0-13, P0-14, P0-16, and P0-17. P0-07 was `implementing`, and the remaining eight were still `planned`. The P1-02-A prerequisite was also `verified`, but it is a P1 and is not counted among the 17. Every P0 that is not `verified` remains a release blocker. Historical audit judgments establish the backlog and its initial severity; they are not remediation approval, and a `verified` program is closed only for the exact commit set recorded against it.

Until the applicable programs are `verified`, do not claim that Zap provides any of the following without a narrow qualification backed by current evidence:

- safe-source native memory safety;
- BEAM-like or OS-level process isolation;
- unforgeable native-resource or filesystem authority;
- hermetic, authenticated, or reproducible compilation;
- target-correct support beyond the recorded capability matrix;
- production-grade or fully verified TLS.

Zap's intended process isolation is same-address-space language/runtime fault containment. It is not an OS sandbox and does not make trusted native code, the Zig fork, the linker, libc, the operating system, or authorized native extensions memory-safe.

## Sources of truth

Use these artifacts in order:

1. The GitHub `0.1` milestone in `DockYard/zap` — the live backlog. The retired ledger's final state is preserved at [`eb443e74`](https://github.com/DockYard/zap/blob/eb443e74/docs/security-remediation/ledger.json).
2. [`roadmap.md`](roadmap.md) — campaign wave order and architecture dependencies.
3. [`waves/`](waves/) — immutable design/completion record for each executed wave.
4. [`evidence/`](evidence/) — commit-bound closure packages and evidence-handling rules.
5. The ignored audit artifact named by the retired ledger's `audit_source` field — detailed findings, roadmap items, verification packets, and panel judgments.

The audit normalized 331 roadmap obligations into 187 implementation programs. This directory does not duplicate that raw detail. Program records reference stable roadmap, candidate, verification, campaign, and critic-job IDs plus the SHA-256 digest of each source artifact. The local audit tree is ignored by Git; it must be published or retained as a retrievable immutable artifact before a program can close.

There are exactly 17 P0 programs but 22 P0 roadmap items. Status, branches, commit sets, critic verdicts, and closure are tracked at program level; roadmap IDs remain many-to-one traceability references.

## Architecture placement rule

Policy stays in Zap. Generic mechanics belong at the lowest layer that can implement them without knowing Zap library names.

| Layer | Permitted responsibility |
| --- | --- |
| `lib/*.zap` | Public semantics, policy, typed errors/results, limits, protocol state machines, resource APIs, TLS/server behavior, and user-facing capability contracts. |
| Zap compiler `src/*.zig` | Syntax, macro validation, canonical semantic identity, type/effect/ownership proofs, HIR/IR/ZIR mechanics, and phase-boundary verification. |
| Zap runtime `src/runtime*.zig` | Scheduler, synchronization, allocation, runtime-minted capabilities, process state, transactional transport, OS handles, and reactors. |
| Zig fork | Missing generic ZIR/C-ABI/backend/OS/crypto primitives only. The fork must not hardcode Zap declarations, stdlib modules, socket types, managers, atoms, or policy. |

The campaign forbids generated-Zig fallback, Zap-controlled source-text interpolation, pathname re-open after validation, receiver-side authority upgrades, representation-based capabilities, compatibility weakening, name hardcoding, and workaround-only fixes.

## P0 index

Frozen snapshot of the retired ledger; it is not maintained and does not reflect the final ledger state or the GitHub milestone. `—` means no hard dependency had been accepted when it was written.

| ID | Planned wave | Status | Hard dependencies | Checkpoint | Critic gate | Next action |
| --- | --- | --- | --- | --- | --- | --- |
| P0-01 | 4 | planned | P1-02-A | none | unreviewed | Specify explicit abortive CFG and ownership invariants. |
| P0-02 | 5 | planned | P1-02-A, P1-PROG-03 | none | unreviewed | Specify sealed resources and producer-authoritative transport. |
| P0-03 | 5 | verified | — | P0-03-CS-04 | approved | Closed. Evidence: `evidence/P0-03.md`. |
| P0-04 | 6 | planned | P1-PROG-04 | none | unreviewed | Specify scheduler provenance and transitive blocking effects. |
| P0-05 | 4 | planned | P1-02-A | none | unreviewed | Specify one canonical ImplId and method-witness pipeline. |
| P0-06 | 4 | planned | P1-02-A | none | unreviewed | Commit tuple-kind/arity extraction reproducers first. |
| P0-07 | 4 | implementing | P1-02-A | P0-07-CS-06 | changes_requested | Round-2 re-critic raised 4 blocking findings, all reproduced. Guard-failure row continuation (R2-F3) and the scrutinee/parameter namespace collision (`CD-08`, campaign-discovered, not a critic finding) are fixed; remaining in order: structural pin equality, occurrence identity through macro expansion, zero-byte exit. See `evidence/P0-07.md` round-2 section. |
| P0-08 | 1 | verified | — | P0-08-CS-04 | approved | Closed. Evidence: `evidence/P0-08.md`. |
| P0-09 | 5 | planned | P1-PROG-03 | none | unreviewed | Specify fail-closed root-provider admission. |
| P0-10 | 5 | planned | P0-01, P1-05-F | none | unreviewed | Separate and sequence primitive sealing and proof-bearing reset. |
| P0-11 | 1 | verified | — | P0-11-CS-02 | approved | Closed. Evidence: `evidence/P0-11.md`. |
| P0-12 | 1 | verified | — | P0-12-CS-02 | approved | Closed. Evidence: `evidence/P0-12.md`. |
| P0-13 | 1 | verified | — | P0-13-CS-02 | approved | Closed. Evidence: `evidence/P0-13.md`. |
| P0-14 | 5 | verified | — | P0-14-CS-21 | approved | Closed. Evidence: `evidence/P0-14.md`. |
| P0-15 | 4 | planned | P1-02-A | none | unreviewed | Specify recursive TypeId-derived Term descriptors. |
| P0-16 | 1 | verified | — | P0-16-CS-03 | approved | Closed. Evidence: `evidence/P0-16.md`. |
| P0-17 | 1 | verified | — | P0-17-CS-02 | approved | Closed. Evidence: `evidence/P0-17.md`. |

This table was derived from the ledger and is no longer updated. For current status use the GitHub `0.1` milestone; for the last recorded ledger state use the ledger at `eb443e74`.

## Campaign-discovered findings (`CD-NN`)

Not every defect this campaign must fix came from the audit. Findings discovered while implementing a program were recorded in the ledger's `programs` array under a separate `CD-NN` namespace, chosen so they can never be confused with the audit's normalized `P0-NN`, `P1-NN-X`, and `P1-PROG-NN` identifiers.

A `CD-NN` ledger entry differs from an audit program in three deliberate ways:

- **It carries no `audit_refs`.** The audit artifact is not tracked in this repository (`audit_source.repository_tracked` is `false`), and an audit identifier is never invented to fill a schema slot. An entry with no audit provenance says so by omitting the field.
- **It records a `verification_state`** that separates what was re-read from source on the stated date from what is carried forward from an earlier session and has not been re-executed. A finding recorded from memory is labelled as such.
- **It names a `relates_to` set** rather than claiming independence. Several `CD-NN` findings are expected to fold into an audit program once the overlap is confirmed; folding one in and retiring the `CD` entry is the preferred outcome, because the campaign tracks work once or not at all.


| ID | Relates to | Priority | Summary |
| --- | --- | --- | --- |
| CD-01 | P0-07, P1-02-A | P1 | Binary-segment size and extraction lookups scan every case arm, so one arm can be lowered against another arm's local. |
| CD-02 | P0-07 | P2 | A pinned or repeated `utf8` segment is refused in the body-time walk as if it had been discarded. |
| CD-03 | CD-01, P0-07 | P1 | A malformed ZIR local reference panics the fork in Sema instead of producing a diagnostic. |
| CD-04 | P0-07 | P2 | The pin operator is legal in every pattern position except an assignment left-hand side. |
| CD-05 | P0-01 | P1 | `match_error` aborts the whole runtime rather than terminating only the faulting process. |
| CD-06 | P0-07 | P1 | Six pre-existing `test/*.zap` files fail without reporting a test summary. |
| CD-07 | P0-07 | P1 | Embedded Zig lib extraction is a non-atomic, unsynchronized write to a machine-global directory, so two concurrent `zap` invocations destroy each other's extraction. |
| CD-08 | P0-07, R2-F2, R2-F4 | P0 | A case guard resolved a parameter reference against the scrutinee numbering, so the guard silently read the value being matched. Fixed in P0-07 `CS-06`. |

## Status vocabulary

Programs moved through the following states in the ledger; the vocabulary remains the reference for status wording in issues and evidence:

`planned` → `specifying` → `test-red` → `implementing` → `critic-review` → `verified`

`blocked` may be entered from any active state. A blocked record must retain its branch, exact commits, current failure, evidence paths, next command, and expected observation. Status is never inferred from a chat transcript, worktree contents, or an unreviewed pull request.

## Repository-tracked checkpoint protocol

Every implementation program uses a named Zap branch. Programs with fork work use a paired named branch in `/Users/bcardarella/projects/zig`.

1. Read the program's GitHub issue and the active wave document; verify both repositories' status and recorded heads.
2. Commit the failing Zap/Zest, compiler-harness, or fork unit test before behavior changes.
3. Commit coherent implementation milestones frequently. Do not carry an active security change uncommitted across a context or subscription boundary.
4. Represent coordinated work as a named commit set containing arrays of Zap commits, fork commits, dependency commits, atomicity, and compatibility state. A commit set is not inferred from timestamps.
5. For a fork seam, land the generic fork primitive/ABI first, the Zap consumer second, and the evidence checkpoint with the reviewed set. Public policy remains in Zap.
6. Update program evidence in the same repository checkpoint as the state it describes, and the GitHub milestone issue for the program.
7. If interrupted, commit the coherent partial state, record `blocked` or the precise active state, and persist the next exact command. Never leave a silent or uncommitted handoff.

No legacy fallback may remain beside the replacement. If the new path fails, surface and fix the defect rather than restoring a weaker compatibility path.

## Test, evidence, and closure workflow

TDD is mandatory. User-visible language and standard-library semantics belong under `test/` as Zap/Zest tests. Compiler/CLI, compile-fail, cache/artifact, process, and filesystem assertions that cannot be expressed in Zap belong in the existing Zig integration harness. Generic fork mechanics belong in fork unit tests.

A program can become `verified` only when its active commit set has all of the following:

- an executable pre-fix reproducer or an explicit blocking record explaining why none can yet run;
- post-fix regression, refutation, and negative alternate-path evidence;
- the full applicable optimization, target, manager, concurrency, cache-generation, sanitizer/fault, and interoperability matrix;
- a sequential full `zig build test` run plus program-specific source and fork tests;
- paired/interleaved compile-time, RSS, artifact-size, throughput, or latency comparison against a compatible Wave 0 baseline;
- independent security and performance/compile critic approval bound to the exact commit set;
- residual risk, unsupported cells, and reviewed `not_applicable_reason` entries.

Never run `zig build zir-test` as part of this campaign. Do not hide failures with skips, silent retries, fallbacks, or compatibility paths.

## Bounded critic loop

Each program checkpoint permits at most three critic iterations. Every iteration is bound to one immutable commit set and records the lens, exact commands, matrix cells, artifacts, findings, and verdict.

The loop stops immediately when:

- all required lenses approve;
- a blocking finding requires implementation work;
- evidence is nondeterministic or the environment is not comparable;
- a required baseline or matrix cell is unavailable;
- three iterations have been consumed.

A stopped loop is not retried silently. Persist the blocker, last command, evidence URI/digest, and next action in the program's GitHub issue and the evidence record. Any relevant code or matrix change makes prior critic approval stale.

## Resume procedure

At the start of every new session:

1. Read the GitHub `0.1` milestone and the active `waves/NN-*.md` file.
2. Run `git status --short` and `git rev-parse HEAD` in both `/Users/bcardarella/projects/zap` and `/Users/bcardarella/projects/zig` when the entry has fork scope.
3. Compare those heads with the active commit set recorded in the program's issue and evidence. Stop if the worktree or branch does not match.
4. Resume only programs in `test-red`, `implementing`, or `critic-review`; use the exact commands and expected observation recorded in the issue or evidence file.
5. If the checkpoint predates the current commit, rerun the exact reproducer and matching baseline before editing code.
6. Commit evidence changes atomically with the implementation or critic checkpoint.

Completion is finite and auditable: every program must pass its explicit security, correctness, performance, compile-time, matrix, and independent-critic gates. No blanket claim of perfection substitutes for those records.
