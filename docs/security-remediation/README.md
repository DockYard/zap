# Security Remediation Campaign

This directory is the repository-tracked control plane for Zap's whole-language security remediation campaign. It is the durable source of truth for status, dependencies, reviewed commits, evidence, critic decisions, and restart instructions.

## Current release posture

The campaign is initialized, but no P0 program is closed by this documentation checkpoint. All 17 P0 programs remain release blockers with status `planned` in [`ledger.json`](ledger.json). Historical audit judgments establish the backlog and its initial severity; they are not remediation approval.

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

1. [`ledger.json`](ledger.json) — canonical machine-readable state for the 17 P0 programs.
2. [`roadmap.md`](roadmap.md) — campaign wave order and architecture dependencies.
3. [`waves/`](waves/) — immutable design/completion record for each executed wave.
4. [`evidence/`](evidence/) — commit-bound closure packages and evidence-handling rules.
5. The ignored audit artifact named by `ledger.json.audit_source` — detailed findings, roadmap items, verification packets, and panel judgments.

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

`—` means no hard dependency has been accepted yet; coordination edges still appear in the ledger.

| ID | Planned wave | Status | Hard dependencies | Checkpoint | Critic gate | Next action |
| --- | --- | --- | --- | --- | --- | --- |
| P0-01 | 4 | planned | P1-02-A | none | unreviewed | Specify explicit abortive CFG and ownership invariants. |
| P0-02 | 5 | planned | P1-02-A, P1-PROG-03 | none | unreviewed | Specify sealed resources and producer-authoritative transport. |
| P0-03 | 5 | planned | — | none | unreviewed | Commit original-domain index reproducers first. |
| P0-04 | 6 | planned | P1-PROG-04 | none | unreviewed | Specify scheduler provenance and transitive blocking effects. |
| P0-05 | 4 | planned | P1-02-A | none | unreviewed | Specify one canonical ImplId and method-witness pipeline. |
| P0-06 | 4 | planned | P1-02-A | none | unreviewed | Commit tuple-kind/arity extraction reproducers first. |
| P0-07 | 4 | planned | P1-02-A | none | unreviewed | Specify BindingId and row-local proof propagation. |
| P0-08 | 1 | planned | — | none | unreviewed | Design paired typed ZIR declaration APIs with no text coexistence. |
| P0-09 | 5 | planned | P1-PROG-03 | none | unreviewed | Specify fail-closed root-provider admission. |
| P0-10 | 5 | planned | P0-01, P1-05-F | none | unreviewed | Separate and sequence primitive sealing and proof-bearing reset. |
| P0-11 | 1 | planned | — | none | unreviewed | Commit atom race/quota/OOM reproducers first. |
| P0-12 | 1 | planned | — | none | unreviewed | Commit concurrent RuntimeInfo generation reproducers first. |
| P0-13 | 1 | planned | — | none | unreviewed | Commit hostname boundary and producer-cap reproducers first. |
| P0-14 | 5 | planned | — | none | unreviewed | Specify fork probing plus all-root build admission. |
| P0-15 | 4 | planned | P1-02-A | none | unreviewed | Specify recursive TypeId-derived Term descriptors. |
| P0-16 | 1 | planned | — | none | unreviewed | Freeze typed DNS/IP identity and path-policy corpus. |
| P0-17 | 1 | planned | — | none | unreviewed | Commit exact-fit/one-byte-over flight reproducers first. |

## Status vocabulary

Programs move only through the states recorded in the ledger:

`planned` → `specifying` → `test-red` → `implementing` → `critic-review` → `verified`

`blocked` may be entered from any active state. A blocked record must retain its branch, exact commits, current failure, evidence paths, next command, and expected observation. Status is never inferred from a chat transcript, worktree contents, or an unreviewed pull request.

## Repository-tracked checkpoint protocol

Every implementation program uses a named Zap branch. Programs with fork work use a paired named branch in `/Users/bcardarella/projects/zig`.

1. Read the ledger entry and active wave document; verify both repositories' status and recorded heads.
2. Commit the failing Zap/Zest, compiler-harness, or fork unit test before behavior changes.
3. Commit coherent implementation milestones frequently. Do not carry an active security change uncommitted across a context or subscription boundary.
4. Represent coordinated work as a named commit set containing arrays of Zap commits, fork commits, dependency commits, atomicity, and compatibility state. A commit set is not inferred from timestamps.
5. For a fork seam, land the generic fork primitive/ABI first, the Zap consumer second, and the ledger/evidence checkpoint with the reviewed set. Public policy remains in Zap.
6. Update the ledger and program evidence in the same repository checkpoint as the state they describe.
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

A stopped loop is not retried silently. Persist the blocker, last command, evidence URI/digest, and next action in the ledger and wave record. Any relevant code or matrix change makes prior critic approval stale.

## Resume procedure

At the start of every new session:

1. Read `docs/security-remediation/ledger.json` and the active `waves/NN-*.md` file.
2. Run `git status --short` and `git rev-parse HEAD` in both `/Users/bcardarella/projects/zap` and `/Users/bcardarella/projects/zig` when the entry has fork scope.
3. Compare those heads with the active commit set. Stop if the worktree or branch does not match the ledger.
4. Resume only entries in `test-red`, `implementing`, or `critic-review`; use the entry's `restart.exact_commands` and expected observation.
5. If the checkpoint predates the current commit, rerun the exact reproducer and matching baseline before editing code.
6. Commit ledger/evidence changes atomically with the implementation or critic checkpoint.

Completion is finite and auditable: every program must pass its explicit security, correctness, performance, compile-time, matrix, and independent-critic gates. No blanket claim of perfection substitutes for those records.
