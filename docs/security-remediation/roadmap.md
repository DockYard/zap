# Security Remediation Roadmap

This roadmap defines the dependency-ordered execution plan for Zap's whole-language security remediation campaign. It is intentionally a program-level guide. The ignored audit artifact contains the 331 roadmap-item details, source anchors, reproducers, and judgments; the retired ledger (final state at [`eb443e74`](https://github.com/DockYard/zap/blob/eb443e74/docs/security-remediation/ledger.json)) recorded their IDs and digests without copying those narratives here. The ledger was retired on 2026-12-15; the live backlog is the GitHub `0.1` milestone in `DockYard/zap`.

## Portfolio model

The source audit contains:

- 331 unique roadmap obligations;
- 187 normalized implementation programs;
- 17 P0 release-blocking programs;
- 22 P0 roadmap items mapped many-to-one into those 17 programs.

The portfolio is not 187 independent architectures. Overlapping findings must share one owner and one invariant rather than produce competing local fixes. The campaign organizes work around these trunks:

1. canonical semantic identity;
2. immutable compilation generations and rooted filesystem authority;
3. closed native primitive authority and typed lowering;
4. explicit control flow and pattern/shape proofs;
5. manager-relative ownership and recursive type provenance;
6. producer-authoritative transactional process transport;
7. scheduler, stack, GC, and process fault containment;
8. authoritative bounded socket and TLS state machines.

Direct vertical defects such as collection index validation, atom publication, RuntimeInfo snapshots, resolver bounds, TLS path validation, and TLS flight construction retain their own closure evidence even when they consume a shared trunk.

## Campaign invariants

Every wave preserves these rules:

- Public policy, error contracts, limits, and protocol behavior are implemented in Zap source.
- Compiler/runtime/fork code implements only generic mechanics at its layer.
- No Zap declaration, stdlib name, manager, atom, socket type, or policy is hardcoded in the Zig fork.
- Strings, paths, integers, field layouts, native addresses, and cache records are data, not authority.
- Validation occurs in the original domain before narrowing, allocation, pointer formation, ownership mutation, publication, or I/O.
- Every native extraction or indirect dispatch has a dominating exact identity/shape/provenance proof.
- Failure is transactional: validation completes before detach/adopt/publish, and every state has exactly one owner and reclaimer.
- Compilation and runtime generations are immutable or linearly/retainedly published.
- Unsupported targets and configurations fail before user execution; no fallback weakens the contract.
- Relevant code or matrix changes stale prior evidence and critic approval.

## Dependency order

The principal dependency spine is:

```text
Wave 0 ledger and baselines
  ├─ closed typed backend/native boundary
  ├─ canonical semantic identities
  ├─ immutable build generations and rooted capabilities
  └─ manager/scheduler authority
       ├─ proof-carrying control flow and dispatch
       ├─ transactional transport and ownership
       ├─ build/cache/filesystem/daemon consumers
       └─ process/network/TLS lifecycle closure
            └─ release qualification
```

The explicit typed dependency edges were recorded in the retired ledger (final state at `eb443e74`) and are now tracked in the GitHub `0.1` milestone. External P1 prerequisite IDs remain references to the ignored portfolio and are not duplicated as initial program records.

## Wave order

### Wave 0 — Foundation and baselines

**Purpose:** Establish durable state, executable restart instructions, immutable evidence references, and compatible performance comparisons before security-sensitive implementation begins.

**Tracked outputs:** this directory, the baseline runner/probe, named build steps, raw evidence indexes, and program-specific evidence packages.

**Required baseline generations:** cold direct compile, warm direct rebuild, validated snapshot/artifact hit, daemon incremental rebuild, and cold-versus-hit toolchain identity.

**Exit gate:** A stopped program can be resumed from repository commits and evidence alone; all 17 P0 entries have exact dependencies, paths, matrix obligations, checkpoint fields, critic policy, and either an executable reproducer or a recorded blocker. Compatible compile/runtime baselines are captured with at least five samples per scenario.

### Wave 1 — Independent P0 containment and typed backend migration

Run non-conflicting programs in isolated worktrees and merge serially after critic review:

- **P0-08** — eliminate Zap-to-Zig synthetic source with generic typed, length-delimited fork APIs;
- **P0-11** — bounded linearizable atom interner and immutable internal bootstrap identities;
- **P0-12** — immutable retained RuntimeInfo generations;
- **P0-13** — unified hostname validation and bounded resolver production/closure;
- **P0-16** — authoritative certificate path validation and typed DNS/IP reference identity;
- **P0-17** — capacity-safe TLS server flight construction and bounded ingress.

P0-08 owns its compiler/fork worktree and cannot overlap another `src/zir_builder.zig` migration. P0-16 and P0-17 may coordinate on TLS corpora but retain separate authentication and capacity verdicts.

**Exit gate:** Program-specific tests, source/fork tests, full `zig build test`, all applicable optimization modes, attack fixture replay, and compatible baseline deltas are recorded for each merged program.

### Wave 2 — Shared authority and immutable-generation substrate

Build the common foundations consumed by toolchain/cache/artifact security, filesystem APIs, daemon IPC, target admission, and manager authorization:

- immutable `BuildInputGeneration` and resolved target context;
- retained no-follow rooted directory/file capabilities;
- versioned digest and provenance envelopes;
- private owner roots and capability-based fork ABI;
- portable artifact basenames and typed manifest grants.

Representative prerequisite programs include P1-02-A, P1-02-D, P1-02-E, P1-05-F, P1-PROG-01, P1-PROG-02, and P1-05-K. They are referenced by ID rather than copied into this P0 ledger.

**Exit gate:** The object validated is the object compiled and published. Existence/stat metadata, path strings, or writable cache data never confer authority. Replacement, component-swap, symlink/junction/reparse, malformed-name, and daemon-path-injection cases fail closed on supported POSIX and Windows configurations.

### Wave 3 — Build, filesystem, cache, and daemon consumers

Consume Wave 2 primitives to implement:

- authenticated bootstrap and immutable Zig/toolchain snapshots;
- complete artifact bundles, cache distrust, atomic publication, and identity-correct daemon requests;
- rooted Zap `File`/`Path` APIs with typed results, bounded streaming reads, and one iterative bounded discovery/glob engine;
- authenticated connected AF_UNIX daemon IPC.

Extend existing cache correctness, script cache, artifact/sidecar, discovery, and fork `Io.Dir` coverage. Do not reopen a user-controlled pathname after authorization.

**Exit gate:** Cold, warm, cache-hit, daemon, replacement, rollback, and publication paths all consume the same authenticated generation and produce evidence-bound artifact identities.

### Wave 4 — Compiler semantic identity and safe-native proof spine

Planned P0 programs:

- **P0-01** — immediate process-owned abortive raises;
- **P0-05** — witness-based protocol coherence and existential dispatch;
- **P0-06** — exact tuple-shape proof before extraction;
- **P0-07** — lexical BindingId pin identity and row-local equality;
- **P0-15** — total recursively typed ownership-sound `Term`.

Canonical package/declaration/binding/type/function/impl/schema/callable identities land before consumers. Pattern, tuple, protocol, and `Term` work begins only after those IDs survive HIR/IR. Raises land as one compiler/runtime control-flow migration after CFG and ownership verifier design is approved.

**Exit gate:** Semantics are invariant under source/dependency/macro/cache/incremental order. Native extraction and indirect dispatch require dominating exact proofs. A raise cannot execute later effects or fabricate success data. Source cannot spoof compiler-only transport.

### Wave 5 — Native authority, manager binding, ownership, and memory safety

Planned P0 programs:

- **P0-02** — capability-typed native resources and producer-authoritative mailbox transport;
- **P0-03** — original-domain collection index validation;
- **P0-09** — fail-closed tracing-GC root coverage;
- **P0-10** — closed native primitive authority and proof-bearing receive reclamation;
- **P0-14** — mandatory stack-clash protection for every fiber-executed object.

Shared work includes a deny-by-default primitive registry, sealed nominal resources, typed manager authorization, complete manager codegen profiles, transactional relocation, nonwrapping ARC/ORC, iterative lifecycle work, complete tracing roots, receive-generation proofs, and stack probing.

**Exit gate:** The manager compatibility matrix, ownership/provenance sentinels, guarded/sanitizer tests, deep graph/stack tests, stale-generation/resource-forgery cases, and exact-once cleanup pass for receive, dead-letter, rollback, process death, and shutdown.

### Wave 6 — Scheduler, process, and network substrate

Planned P0 program:

- **P0-04** — authenticated scheduler provenance and transitive blocking effects.

Complete reactor/deadline/cancellation domains, process-local classified faults/OOM, bounded mailbox/monitor/link accounting, one-shot reply capabilities, exact endpoint/AF_UNIX codecs, truthful Windows admission, and atom/RuntimeInfo integration.

**Exit gate:** N-core starvation, worker-pool partition, idle-reactor, deadline-from-entry, stale event/fd reuse, exactly-once completion, process-local fault, schema-before-allocation, and bounded-control-traffic tests pass.

### Wave 7 — Socket.Server and TLS lifecycle completion

Complete exclusive listener/broker ownership, finite default admission, permit reservation across accept/TLS/spawn, atomic handoff, linearizable Drain/Stop, family-complete dispatch, Unix exactness, TLS record/truncation/closure state, KeyUpdate, secret ownership, ALPN, and conformance-harness integrity.

P0-16 and P0-17 evidence is replayed against the integrated server lifecycle; the programs are not reopened unless a relevant change invalidates their commit set or matrix.

Immediate safety rule: reject `Socket.Address.unix(...)` with `pool_size > 1` until a real single-listener/shared-dispatch Unix architecture exists. Every `Socket.listen` overload must remain family-aware and must not fall back silently to IPv4.

**Exit gate:** No secure-default `SO_REUSEPORT` listener pool; permits span every admitted state; drain/stop prevent late delivery; Unix does not become wildcard IPv4; TLS truncation remains distinct from authenticated closure; teardown performs no I/O after descriptor release.

### Wave 8 — P2/P3 completion and release qualification

Complete target admission, diagnostic privacy, ALPN, KeyUpdate, constant-schedule crypto, secret zeroization, BoGo evidence integrity, bounded examples, documentation/default conformance, and all residual programs. Re-rank any lower-priority program that demonstrates safe-source native memory corruption, filesystem containment failure, or configured TLS policy failure.

**Release gate:** Every roadmap finding has an exact reproducer, negative alternate-path test, applicable mode/target/manager/concurrency/cache matrix, compatible performance comparison, immutable Zap/fork/toolchain identity, independent critic approval, and a canonical program state of `verified`.

## Parallelism and merge rules

Parallel work is allowed only when programs do not edit the same semantic/compiler/runtime control plane. In particular:

- one owner at a time for canonical identities, `src/zir_builder.zig`, manager binding, scheduler provenance, and shared transport schemas;
- P0-08 uses a dedicated paired Zap/fork worktree;
- global atom and RuntimeInfo migrations use separate runtime worktrees and merge serially;
- TLS path authentication and TLS flight capacity may run separately but share no unreviewed API divergence;
- paired fork changes land as generic primitives first, Zap consumers second, then evidence checkpoints.

A merge is incomplete while an old path, generated-source fallback, name-based exception, representation authority, or compatibility weakening remains reachable.

## Universal verification gate

Every completed program runs the applicable subset of:

- the committed pre-fix reproducer and post-fix regression/refutation/negative controls;
- Zap/Zest semantics tests, Zap compiler integration tests, and generic fork unit tests;
- sequential full `zig build test`;
- Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall;
- concurrency gate on/off and affected memory-manager combinations;
- cold, warm, validated cache/snapshot hit, and daemon/incremental generations;
- supported target families, with explicit reviewed reasons for omitted cells;
- guarded allocation, ASan/TSan discipline, deterministic OOM/fault injection, stack guards, fuzz/property corpora, and interoperability where applicable;
- `ZAP_PROFILE`, daemon stage timing, toolchain-identity statistics, and the relevant existing runtime/code-size benchmark;
- an independent critic replay across macro, alias, named/dynamic, optimization, target, rollback, lifecycle, and teardown paths.

A performance regression is a failed gate unless the evidence establishes a necessary security/correctness tradeoff and an independent reviewer explicitly accepts it. Security controls may not be removed solely to recover a benchmark.
