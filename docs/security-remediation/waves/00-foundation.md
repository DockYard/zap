# Wave 00 — Campaign Foundation and Baseline Design

## Status

**State:** documentation checkpoint established; baseline tooling and measured evidence remain pending.

**Zap checkpoint:** branch `security/remediation-wave-0`, commit `c9ce82ac6d1556c19693b77b4e71e891111977eb` at design capture.

**Zig-fork source checkpoint:** branch `feat/error-system-phase-0-dbg-var`, commit `59fce2f5b430df89f96b6954dfd239e36123a93f` at design capture.

No source, test, build, or fork file is changed by this checkpoint. No security reproducer, performance benchmark, or baseline capture is claimed by it. The files in this directory establish the repository-tracked control plane only; they do not satisfy the full Wave 0 exit gate.

## Purpose

Wave 0 makes the campaign resumable and performance-aware before security-sensitive behavior changes. It establishes:

- one canonical ledger containing exactly P0-01 through P0-17;
- explicit program dependencies, layer ownership, planned branches, commit sets, test/evidence fields, critic state, and restart commands;
- the complete Wave 0–8 order without reproducing the audit's 331 raw obligations;
- a repository-tracked checkpoint and bounded critic-loop protocol;
- a reproducible baseline methodology for compiler generations, toolchain identity, runtime performance, artifact size, and security-specific harnesses;
- evidence rules that preserve exact commands, raw artifacts, digests, and compatible comparisons.

## Audit provenance

The raw audit is under the ignored local tree:

`/Users/bcardarella/projects/zap/tmp/analysis/security-audit-2026-07-29`

It is referenced, not copied. The ledger records program-level roadmap, campaign, verification, candidate, and critic-job IDs. Before any P0 closes, the audit tree must be retained or published as a retrievable immutable artifact; a digest without a retrievable artifact is insufficient.

| Artifact | SHA-256 |
| --- | --- |
| `portfolio-program-index.json` | `801c5216f6dccd30d238aebefe80fe5fbe9d5b6702d7a94dfa7e608f452e4e6f` |
| `portfolio-p0-p1.jsonl` | `86e259e36fc6dc71cf310d7134c526a075f9b285f748756907c5144da4361e93` |
| `global-roadmap-items.jsonl` | `4fa756fffe1ae33de6199358a1e8fdc0b6d6d37cbade4be700169428d187b641` |
| `all-adversarial-verdicts.jsonl` | `b3701d70fceb065546254a760ecbed62006888b466d1dd0d33da93a68d7de8b9` |
| `all-final-judgments.jsonl` | `ca3e0f45dfab36703a2506d3c6809cee0f2ea2a0f5172ca465fe1e7c10d793ed` |
| `final-confirmed-candidates.jsonl` | `bac69979b283545fc68e53a43bd05c4d9dcc9fc8112fa0e7836c3303d6384980` |
| `final-review-panel.json` | `d3bb721b123a95bcd52bfe69041b2f683265a04f4854719c4e2b3fe459052f0c` |

## Architectural invariants

Wave 0 freezes these placement and quality rules for all later work:

1. Public behavior, policy, typed outcomes, limits, and resource contracts live in `lib/*.zap`.
2. The Zap compiler implements syntax, canonical identities, proof construction, lowering, and phase verification.
3. The runtime implements generic scheduling, allocation, synchronization, process state, OS handles, and transactional transport.
4. The Zig fork implements only genuinely missing generic ZIR/C-ABI/backend/OS/crypto mechanics.
5. No fork or compiler fix may hardcode a Zap declaration, stdlib module, socket type, manager, atom, or policy name.
6. No generated-Zig fallback, text interpolation, pathname reopen, receiver authority upgrade, representation capability, compatibility weakening, or workaround is accepted.
7. Tests are written red first and coherent checkpoints are committed frequently.
8. Every relevant code or matrix change invalidates prior evidence and critic approval for that commit set.

## Repository checkpoint protocol

The durable checkpoint is repository state, not agent memory:

- one named Zap branch per active wave or deliberately atomic program;
- one paired fork branch when generic fork work is required;
- a named commit set containing arrays of Zap, fork, and dependency commits;
- failing test commit before implementation;
- coherent implementation commits before context boundaries;
- evidence updated with the state it describes (the ledger this wave created was retired on 2026-12-15; see the directory README);
- interruption recorded with status, branch, exact commits, current failure, next command, and expected observation.

For fork work, the expected order is generic fork primitive/ABI, Zap consumer, then the Zap evidence checkpoint. A one-sided or multi-commit change remains one explicit commit set; commits are never paired by time or branch position.

## Bounded critic policy

Each program checkpoint allows at most three critic iterations. Required lenses are security, correctness/ownership, and performance/compile-time. An iteration is valid only for one immutable commit set and one recorded matrix.

Stop the loop on approval, a blocking finding, non-comparable or nondeterministic evidence, an unavailable required matrix/baseline, or the third iteration. Persist the last command, artifacts, verdict, blocker, and next action before resuming implementation. Do not retry silently.

## Test ownership map

| Behavior | Primary test home |
| --- | --- |
| User-visible language semantics, stdlib APIs, macros, and ordinary runtime behavior | `test/` as Zap/Zest tests |
| Compiler CLI/env/flag behavior, cache/artifact layout, compile-fail diagnostics, process/filesystem assertions, backend instrumentation | existing Zig compiler/integration harness |
| Generic fork ZIR, ABI, backend, OS, crypto, resolver, stack-probe behavior | `/Users/bcardarella/projects/zig` unit/integration tests |
| Scheduler, socket, resolver, TLS, manager, and adversarial runtime behavior | existing `test/concurrency/`, runtime unit tests, and benchmark harnesses |

Do not add user-visible semantics to `src/zir_integration_tests.zig` when a Zap/Zest test can express them. Never run `zig build zir-test` as a campaign command.

## Compile baseline design

### Authoritative runner

The planned canonical runner is:

```sh
/Users/bcardarella/projects/zap/tools/security-remediation-baseline.sh compile \
  --zap-repo /Users/bcardarella/projects/zap \
  --zig-repo /Users/bcardarella/projects/zig \
  --target test \
  --optimize Debug \
  --memory Memory.ARC \
  --runtime-concurrency on \
  --repetitions 5 \
  --output <absolute-evidence-directory>
```

The runner does not exist at this checkpoint. It must be committed before baseline capture and must create a fresh archived project fixture, isolated `HOME`, `XDG_CACHE_HOME`, `TMPDIR`, project `.zap-cache`, and output directory for every repetition. It must pin the Zap and fork commits and retain raw stdout, stderr, and `/usr/bin/time -l` output.

### Inseparable per-repetition sequence

Every repetition runs these generations in order against one fresh archived fixture:

1. **cold direct** — no project cache; manifest daemon servicing disabled;
2. **warm direct** — reuse toolchain/backend caches but force a semantic no-op source-content change; daemon servicing still disabled;
3. **validated snapshot hit** — unchanged input; require `[cached]` and `manifest-snapshot result=hit` markers;
4. **warm completion wait** — wait until `.zap-cache/daemon/*.req` and `*.ack` are absent; record the wait duration;
5. **daemon incremental** — apply a second semantic no-op content change; require daemon stage records and an incremental-backend summary; then shut down the manifest daemon.

Do not reuse the developer checkout, delete its cache, or edit tracked files in place. Mixing commits, toolchain identities, modes, managers, gates, targets, or host/load classes invalidates comparison.

### Toolchain identity probe

The planned probe is `tools/toolchain_identity_baseline.zig`. It must invoke `compilerIdentityDigestForPath` for the real Zap compiler and `zigLibIdentityDigest` for the real fork stdlib, then record cold and unchanged-hit calls without mutating those inputs.

The canonical planned invocation is:

```sh
/Users/bcardarella/projects/zig/zig-out/bin/zig run \
  /Users/bcardarella/projects/zap/tools/toolchain_identity_baseline.zig -- \
  --compiler /Users/bcardarella/projects/zap/zig-out/bin/zap \
  --zig-lib /Users/bcardarella/projects/zig/lib \
  --cache-dir <absolute-evidence-directory>/toolchain-cache \
  --iterations 5 \
  --output <absolute-evidence-directory>/toolchain-identity.jsonl
```

Current production callers pass `null` for `ToolchainIdentityStats`, so total compile time cannot substantiate identity-cache cost or hit status. The dedicated probe is required. If measurement needs `bytes_hashed` or `files_statted`, extend `ToolchainIdentityStats` as measurement-only fields without changing identity semantics.

Expected invariants:

- cold compiler: one file discovered and hashed;
- unchanged compiler hit: one file discovered and zero files hashed;
- cold Zig lib: N files discovered and hashed;
- unchanged Zig-lib hit: N files discovered and zero files hashed;
- cold/hit digests are equal for unchanged inputs.

### Cache-correctness gate

Wave 0 must expose the existing end-to-end cache correctness harness as a named build step, planned as `zig build cache-correctness-test`. Until then, the underlying focused test is the correctness gate for dependency-edit invalidation equivalence only. It is not evidence for concurrency races, replacement attacks, symlink/path attacks, toolchain substitution, or artifact publication safety.

## Compile metrics

Each sample records:

- schema version, run ID, UTC timestamp, scenario, repetition, exact argv, absolute cwd, exit status, and raw artifact paths;
- Zap/fork commits and dirty flags, Zig version, compiler and compiler-library SHA-256/size, stdlib/Zig-lib identity, target/CPU/optimize/manager/concurrency/tracing configuration;
- host model, CPU count, RAM, filesystem, SDK/tool versions, uptime/load immediately before the sample, and quiet-load classification;
- `/usr/bin/time -l` wall/user/system time, maximum RSS, faults, context switches, swaps, filesystem I/O, and termination status;
- all `ZAP_PROFILE` records with label, optional struct, milliseconds, and occurrence index;
- daemon planning, memory validation, frontend, incremental hash, backend prepare/update, hash commit, debug symbol, and manifest metadata stages plus update classification;
- toolchain identity files discovered/hashed/statted, bytes hashed, manifest hit, elapsed time, digest, and identity-manifest size/path;
- manifest/cache result, exact typed miss reason/path, artifact key/path/digest/size, proof markers, daemon fallback reason, and warm-wait duration;
- per-scenario minimum five samples with median, minimum, maximum, p95, median absolute deviation, delta, percentage delta, and links to raw evidence.

Never reconstruct missing phase values by subtraction. The phase sum is not total compile time because parsing, collection, backend, linking, and threshold-suppressed work remain outside it.

## Known instrumentation constraints

- `ZAP_PROFILE` is enabled by presence, not value. `ZAP_PROFILE=0` still enables profiling; controls must unset it.
- `ZapTimer` and `ProfileTimer` currently use `CLOCK.REALTIME`. `/usr/bin/time` wall time is authoritative until timers migrate to one monotonic clock.
- Per-struct compiler records below the current threshold are absent. Missing values remain null/unavailable.
- A manifest snapshot hit still dispatches asynchronous daemon warming. Record that side effect and wait deterministically before measuring daemon incremental work.
- Isolated `XDG_CACHE_HOME` remains required for reproducibility, but the old claim that the script cache omits compiler identity is stale; current script keys include compiler identity.
- Darwin `/usr/bin/time -l`, Mach-O section accounting, and uptime clocks are target-qualified metrics and must not be compared directly with Linux or Windows counters.

## Runtime and security baseline families

Compile baselines do not replace program-specific runtime gates. Wave 0 must pin and capture the applicable existing harnesses independently:

- `bench/concurrency-kernel` — scheduler spawn, lifecycle, ping-pong, pool, and parked-wake latency;
- `bench/concurrency-copy` — copy/move/string-blob transport crossover and path accounting;
- `bench/concurrency-baseline/run-baseline.sh` — ARC/Arena language benchmark comparisons;
- `bench/mm-codesize` — manager-specific artifact and text-size evidence;
- `script_fixtures/run_custom_manager_proof.sh` — capability-driven manager correctness/RSS;
- resolver/socket runtime unit and stress tests — bounds, deadlines, fd deltas, pool counters, and healthy-I/O behavior under resolver load;
- Zap TLS tests, fork TLS unit/corpus tests, pinned BoGo, and opt-in live interoperability evidence;
- new atom and RuntimeInfo contention/latency baselines required by P0-11 and P0-12.

Existing benchmark scripts with hardcoded local dependencies or build-local marker rewrites are historical harnesses, not the authoritative production-path compile baseline. Record their dependencies and run them alone on a quiet machine.

## Baseline acceptance policy

Comparisons must be paired or interleaved in the same session with pinned inputs. Absolute historical values provide context, not a gate. Never compare different commits, toolchain digests, modes, managers, gates, targets, or host/load classes.

A regression fails the gate unless evidence explains a necessary security/correctness tradeoff and an independent reviewer explicitly accepts it. Security behavior is never weakened solely to recover performance.

## Wave 0 remaining work

This documentation checkpoint leaves the following open:

1. implement and TDD the authoritative baseline runner;
2. implement the real-path toolchain identity probe and measurement-only stats fields if required;
3. add named build steps for cache correctness and identity/baseline capture;
4. capture at least five compatible compile samples per scenario;
5. capture applicable runtime, code-size, TLS, resolver, atom, and RuntimeInfo baselines;
6. commit executable pre-fix P0 reproducers or record each missing reproducer as a blocker;
7. publish or retain the ignored audit tree as an immutable retrievable artifact;
8. bind baseline/evidence records to exact commit sets and obtain the Wave 0 critic verdict.

## Exit gate

Wave 0 closes only when a fresh session can resume every P0 program from committed state and evidence alone, every initial P0 reproducer is executable or explicitly blocked, compatible baseline measurements exist, and independent critics approve the foundation. The current checkpoint does not yet meet that gate.
