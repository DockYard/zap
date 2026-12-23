# P1-PROG-03a spec: relocation-domain and manager-binding authority

Lane B, item p1prog03a-spec. Design only: no code, ledger or test changes were made.
Anchors are at Zap HEAD `93368630` (branch `security/remediation-wave-4-p0-07-pattern-identity`).
Inputs read: ledger records P1-PROG-03a/03b, P0-02, P0-09; audit program P1-PROG-03 and roadmap items RM02-05/RM02-09
(`tmp/analysis/security-audit-2026-07-29/`); `docs/security-remediation/roadmap.md` Wave 5;
`tmp/analysis/campaign-scoping-2026-11-26/report.md` (P0-02, P0-09, P1-PROG-03 sections); the code cited below.

Terms used below:
- A **region** is a manager-allocated container backing block that is moved between processes by pointer.
- **Detach** unlinks a region from the sender's heap. **Adopt** links it into the receiver's heap.
- An **orphan** is a detached region that no process adopts (dead letter, or the receiver dies first).
- A **flight** is a Blob or Socket reference that travels in a moved envelope but is not a manager region.

---

## 1. Current state

### 1.1 How a region move works today

Send side (`Process.send_move` → `:zig.ProcessRuntime.send_message_moved`, `lib/process.zap:370`):

1. `send_message_moved` (`src/runtime.zig:6884`) tries a move only for a flat `List(scalar)` or flat `Map(scalar, scalar)`.
   The move branch exists only when the **manifest** manager is refcounted: `comptime refcount_v1_active`
   (`src/runtime.zig:6953`, defined from the manifest caps at `src/runtime.zig:1055`).
2. `attemptRegionMoveSend` (`src/runtime.zig:6992`) runs three steps:
   - It asks `zap_proc_pid_is_refcounted(target_pid_bits)` (`src/runtime.zig:6998` → `src/runtime/concurrency/abi.zig:1830`).
     That function decodes the 2-bit model field of the **claimed** pid bits. It does no lookup.
   - It checks `rc == 1`.
   - It calls `ArcRuntime.detachRegion` (`src/runtime.zig:10739`), which dispatches to the **sender's** REFC v1.2
     `detach_region` (`currentRefcountCapability`, `src/runtime.zig:10604`).
3. `zap_proc_send_moved(process, target, root, len, movedOrphanReclaim)` (`src/runtime/concurrency/abi.zig:1797`)
   builds a `Fragment` with `moved_reclaim = movedOrphanReclaim` (`src/runtime/concurrency/mailbox.zig:184-224`).
   `ProcessContext.sendEnvelope` (`src/runtime/concurrency/scheduler.zig:1933`) resolves the target through
   `pid_table.lookup`. The lookup validates generation, occupancy and model bits in one atomic word
   (`src/runtime/concurrency/pid_table.zig:692-707`). It then pins the target (`beginSend`, `scheduler.zig:1957`),
   re-checks `isAlive`, and pushes the envelope. **It does not check the receiver's manager.**
4. If the message is not delivered (dead letter or OOM), the sender re-adopts the region into its own heap and releases it
   (`src/runtime.zig:7021`).

Receive side (`receiveMessage` / `takeCorrelatedMessage` → `decodeReceivedEnvelope`, `src/runtime.zig:7094`; call sites 7075, 7592):

1. The receiver chooses the decode arm from its **own** requested type. Each moved arm calls
   `zap_proc_envelope_take_moved` (`src/runtime/concurrency/abi.zig:1839`): the Blob arm (7108),
   the large-String arm (7132), the Socket arm (7155) and the container arm (7170).
   `take_moved` accepts **any** fragment with `moved_reclaim != null` and clears it, which drops the reclaim
   obligation **before any validation**.
2. The container arm calls `ArcRuntime.adoptRegion` (`src/runtime.zig:10769` → the **receiver's** REFC `adopt_region`)
   and only then runs the shape check `movedCellPayloadByteLength` (`src/runtime.zig:7184`). A mismatch panics
   after adoption.
3. Orphans are reclaimed by `zap_proc_envelope_free` (`abi.zig:1874`), which calls `moved_reclaim`. For regions this is
   `movedOrphanReclaim` (`src/runtime.zig:6294`) → `ArcRuntime.freeDetachedRegion` (`src/runtime.zig:10813`).
   That function dispatches through the **manifest** capability, not the manager that detached the region.

Manager side:
- ARC (`src/memory/arc/manager.zig:1207/1238/1259`) and ORC (`src/memory/orc/manager.zig:1657/1678/1693`) share one
  large-block format. That format is the `LargeHeader` layout, `LARGE_MAGIC` "ZMLG" (`arc/manager.zig:347`) and the
  `largeLeadingFor` placement rule. The definition is mirrored in both files and kept in sync by the drift test
  `src/memory/region_move_header_abi_test.zig`.
- The only check at adopt time is the manager's own `LARGE_MAGIC` comparison, which panics on mismatch.
- No other first-party manager is refcounted. Arena, NoOp, Leak, Tracking (0x2) and GC (0x4) have no REFC capability.

Binding side:
- The kernel `ProcessManagerBinding` (`abi.zig:452`) is minted per spawn by `createProcessBinding` (`abi.zig:502`).
  It holds `{core, context, arena_reset, stats, watermark}` and has **no relocation identity**.
- The pid model bits are computed separately in `spawnAtWith` (`abi.zig:1559`, `reclamationModelForCaps` at `abi.zig:633`).
  So the per-process manager facts come from two mint points.
- The runtime-side mirror (`src/runtime.zig:4164`) reads only `{core, context}`.

### 1.2 What stops an ARC region from reaching a different manager today, and where nothing checks

What does stop it (the counter-controls):
1. **Model pre-check.** The sender's model-bit check (`abi.zig:1830`) keeps Arena, NoOp, Leak, Tracking and GC receivers
   on the copy path.
2. **Forged pid bits.** Model bits forged through `Pid.of(raw)` are caught by the lookup's model check
   (`pid_table.zig:706`). The message dead-letters and the sender re-adopts.
3. **Manifest gate.** The move code exists only under a refcounted manifest (`runtime.zig:6953`).
4. **Receiver capability.** A receiver with no REFC capability panics in `adoptRegion` (`runtime.zig:10781`).
5. **Magic check.** A manager's own `LARGE_MAGIC` check panics on a foreign block. This is structural identity data,
   not authorization (P0-02 gotcha: "structural resource fields are identity data, never authorization").

Where nothing checks:

| Gap | Where it is unchecked | Consequence |
|---|---|---|
| G1. "Refcounted" is used as a stand-in for "same region format" | `abi.zig:1830`, `runtime.zig:6998`, `scheduler.zig:1933-1964` (no manager check at enqueue), `runtime.zig:7170-7173` | Any REFCOUNT_V1 v1.2 manager can trade regions with ARC/ORC. ARC↔ORC is sound only because of a convention and a drift test, not because of any runtime identity. |
| G2. Orphans are reclaimed by the manifest manager | `runtime.zig:6294`, `runtime.zig:10813-10830` (doc comment admits the "interchangeable" assumption) | A region detached by manager X is freed by manager M (the manifest). |
| G3. A moved fragment does not record its kind | `mailbox.zig:205` (`moved_reclaim` is the only marker), `abi.zig:1839-1847` | Region, Blob-flight and Socket-flight fragments look alike to the receiver. A `[i64]` receive can call `adoptRegion` on a Blob payload pointer. |
| G4. Adoption is not transactional | `abi.zig:1843-1846` clears the reclaim obligation; `runtime.zig:7173` adopts; `runtime.zig:7184` validates afterwards | Validation runs after commit. A failure means the image aborts holding a region that has already been relinked. |
| G5. The sender never checks the receiver's capability tier | `runtime.zig:6998` | A REFCOUNT v1.1 per-spawn receiver reaches `resolveRefcountCapability`'s panic (`runtime.zig:10630-10634`). |

---

## 2. Threat model (safe Zap only)

Assumptions:
- Native managers are full trust (RM02-05). The attacker cannot write Zig.
- The attacker can write any safe Zap. That includes per-spawn manager selection, `Process.send_move`, `Pid.of(raw)`
  re-typing, `Process.exit`/kill, and choosing any installed third-party manager.

| # | What the program can do | Severity | Reachability |
|---|---|---|---|
| T1 | **Cross-format adoption.** Run `Process.spawn(f, Vendor.RC)` (a well-behaved REFCOUNT_V1 v1.2 manager with its own large-block format), then `send_move` a flat List or Map of more than 4 KiB between it and an ARC/ORC process. ARC→Vendor: the vendor's `adopt_region` reads a ZMLG block as its own header, which corrupts its heap metadata and leads to an invalid free, munmap of the wrong size, or a later use-after-free. Vendor→ARC: ARC's magic check panics and the whole image aborts, or it reads before an unmapped page. | **High**: memory corruption without any malicious native code | Needs a third-party refcounted manager with relocate slots. None ships first-party today, but the ABI doc invites them (§11, §15). |
| T2 | **Wrong reclaim authority.** Queue a move, then kill the receiver before it receives. The drain calls `movedOrphanReclaim`, so the manifest manager frees a block detached by another manager. A non-ZMLG block under an ARC manifest gives a whole-image panic. A ZMLG block under a vendor-manifest gives an invalid free. Same-domain moves between two vendor processes under an ARC manifest also fail this way. | **High/Medium** | Same precondition as T1. The kill is plain safe Zap. |
| T3 | **Kind confusion.** Re-type a pid with `Pid.of`, then `send_move` a Blob (or a large String, or a Socket) to a process that does `receive [i64]` or `receive %{i64 => i64}`. `adoptRegion` runs on a Blob payload or a flight cell: the magic check panics or reads out of bounds. The reverse direction (a region delivered to a Blob receive) makes `zap_blob_adopt` build a Blob from a List cell. | **High** (memory-unsafe interpretation) | First-party managers only. Fully reachable today. P0-02 owns the end-to-end typed-transport fix; 03a closes the region/flight split. |
| T4 | **Post-commit validation.** Send a moved List to a Map receive whose byte length matches by coincidence: the program fabricates a Map from List bytes. If the lengths differ, it panics after adoption. | **Medium** (abort), High if the lengths coincide | First-party only, via `Pid.of`. The descriptor half belongs to P0-02; the order (validate, then adopt, then commit) belongs to 03a. |
| T5 | **Capability tier.** A per-spawn REFCOUNT v1.1 manager causes a whole-image panic at the first refcount dispatch or adopt. | Low (denial of service) | Third-party manager only. Recorded as finding F1 (03b admission matrix). |
| T6 | **Model forgery.** Forge model bits through `Pid.of`. **Already closed** by `pid_table.zig:706`. Keep a guard test. | — | — |

---

## 3. Design

### 3.1 Relocation-domain identity

**What it is.** A relocation domain is a set of managers whose regions are interchangeable. A region detached by one
member can be adopted, or freed as an orphan, by any other member. The identity is
`ZapRelocationDomainIdV1 = extern struct { high: u64, low: u64 }`, 128 bits:
- The all-zero value is reserved and means "not relocation-admitted".
- **A zero domain never matches anything, including another zero domain.**
- A change to a region format mints a new id. There is no separate version field, so the check is a single comparison.

**Who mints it.** The domain's **author**, as a native ABI constant. This is mechanics: only native code knows the
byte format it writes.
- First party: `ZAP_RELOCATION_DOMAIN_PAGE_BLOCK_V1`. It is a fixed random constant defined canonically in
  `src/memory/abi.zig` and mirrored in `arc/manager.zig` and `orc/manager.zig`. Its normative format specification is
  the current LargeHeader/ZMLG/placement contract, moved into a new `docs/memory-manager-abi.md` §8.9.
- Third parties generate one random constant per format. Deriving it from a name is forbidden.
- Joining the PageBlock domain is a full-trust attestation that the manager is byte-compatible with §8.9.

**How a manager attests it.** Through a new descriptor-only capability `RLOC`:
- It follows the CYCL/ARSR/STAT precedent: it has no `declared_caps` bit and is added to Appendix A as descriptor-only.
- Shape: `ZapRelocationCapabilityV1 { domain: ZapRelocationDomainIdV1 }`, `desc.version = 1`, `desc.size = 16`.
- It is served by `get_capability_desc(ctx, RLOC_TAG)`.
- ARC and ORC serve the PageBlock id. The drift test gains `arc.RELOCATION_DOMAIN == orc.RELOCATION_DOMAIN`.

**Where it lives (the binding authority).** `createProcessBinding` becomes the **single mint point** for per-process
manager facts:
- It mints an immutable `ManagerAdmission { version, model, relocation: ?RelocationAdmission }`, where
  `RelocationAdmission = { domain, free_detached_region }`.
- `relocation` is non-null only if all of these hold:
  - REFC is declared;
  - the REFC `desc.size >= 72` (the v1.2 relocate slots exist);
  - RLOC answers version 1, `size >= 16`, and a domain other than zero.
- A malformed or absent RLOC means "not relocation-admitted". This follows the §2.3/§5.1 rule that an absent
  capability degrades conservatively.
- `spawnAtWith` takes the pid model bits from `admission.model`. The separate `reclamationModelForCaps` call at
  `abi.zig:1559` moves into the mint.
- The admission travels in `process_module.ManagerContext` (it is already passed as `SpawnOptions.manager`), so it is
  stored in `PCB.manager`, immutable for that pid generation.
- `SpawnOptions.model` is derived from it instead of being a second input.
- Scheduler-test vtables get a default admission (`model` as given, `relocation = null`).

**How it is checked.**

| When | Who | What |
|---|---|---|
| Send pre-check (an optimization) | kernel `zap_proc_region_move_admissible(process, target_pid_bits)`, replacing `zap_proc_pid_is_refcounted` | `lookup` + pin + `isAlive`, then `relocationAdmissible(sender.admission, target.admission)` |
| Enqueue (authoritative) | `sendEnvelope`, after pin + `isAlive` (`scheduler.zig:1957-1960`) | For a `.region` fragment: `witness.domain == target_pcb.manager.admission.relocation.domain`, otherwise return `SendOutcome.relocation_domain_mismatch` with nothing allocated. The domain is immutable per generation and generations are never reissued, so this cannot race. |
| Begin adopt (defense in depth) | kernel `zap_proc_envelope_begin_region_adopt` | The fragment kind is `.region` and the witness domain equals the current process's admission domain, checked **before** the obligation is touched |

There is one comparison helper (`relocationAdmissible`), used by all three checks. Domains never go in pid bits:
there is no room (2 model bits), and the PCB under pin is already the authoritative per-generation record.

### 3.2 Typed manager authorization

- A manager authorizes itself into **exactly one** domain by attesting it in RLOC.
- Membership authorizes two things: detaching regions into that domain, and adopting regions **only** from that same
  domain. Cross-domain adoption is never authorized, so there are no asymmetric adopt lists (Q4).
- Authorization is typed by the ABI `(id = RLOC, version = 1)` descriptor contract and the 128-bit nominal id. It never
  uses a name, a magic number or a model bit.
- The caller never supplies a domain claim:
  - The kernel stamps the witness from the **sender's** admission (`zap_proc_send_region` takes no domain and no
    reclaim hook).
  - The kernel checks it against the **receiver's** admission.
- Layer rule:
  - **Mechanics** (format identity, comparison, transaction) live in the native manager and the runtime/kernel.
  - **Policy** lives in Zap: the observable contract of `Process.send_move` (lib/process.zap `@doc`: a move happens only
    within one relocation domain, every other receiver gets an identical copy) and each manager's documented membership
    (`lib/memory/arc.zap`, `orc.zap` `@doc`).
  - The move-or-copy choice stays in the runtime because it is not observable in Zap semantics: the result is
    identical and only the cost differs. Making it a Zap-level choice would need consuming-value-return semantics
    through the spine (Q1 covers turning it into an observable error instead).
- **No compiler change.** The compiler stays out entirely: no manager or domain names are added. The existing
  `"Memory.Manager"` string match (`src/builder.zig:2075`) is recorded as finding F4, not extended (Q2 is the alternative).

### 3.3 Transactional relocation (the interface P0-02 and P0-09 consume)

`Fragment` gets an explicit transfer kind, replacing `moved_reclaim` as the marker (`mailbox.zig:184`):

```zig
pub const Transfer = union(enum) {
    copied,                                   // ledger/pool byte block or null
    region: struct { domain: RelocationDomainId, reclaim: RegionReclaimFn }, // kernel-stamped
    flight: struct { reclaim: MovedReclaimFn },                              // Blob/Socket; P0-02 adds resource kind + descriptor
};
```

Kernel exports change as follows. There are no compatibility aliases; the old names are deleted.

| Old | New |
|---|---|
| `zap_proc_pid_is_refcounted` | `zap_proc_region_move_admissible(process, target) -> bool` |
| `zap_proc_send_moved` (region use, `runtime.zig:7003`) | `zap_proc_send_region(process, target, root, len) -> i32`: `ok`, `dead_lettered`, `relocation_domain_mismatch` (new non-negative code `3`), `out_of_memory` |
| `zap_proc_send_moved` (Blob `runtime.zig:6802/6844`, Socket `abi.zig:3356`) | `zap_proc_send_flight(process, target, root, len, reclaim)` (same behavior) |
| `zap_proc_envelope_take_moved` (region arm) | `zap_proc_envelope_begin_region_adopt(process, envelope) -> status + view`, `..._commit_region_adopt(envelope)`. An abort needs no call. |
| `zap_proc_envelope_take_moved` (Blob/String/Socket arms) | `zap_proc_envelope_take_flight(envelope)` (refuses `.region`) |
| `movedOrphanReclaim`, `ArcRuntime.freeDetachedRegion` | deleted. `envelope_free` calls `witness.reclaim`, which is the **detaching** manager's static `free_detached_region` taken from the sender's admission. |

The protocol has five steps. Exactly one of "adopt and commit" or "reclaim" happens for every region.

1. **Prepare.** `region_move_admissible`. This is advisory; a "no" goes straight to the copy send.
2. **Detach.** The sender's manager runs `detach_region` on the sender's own context. Only the sender can undo it, by
   re-adopting into its own heap.
3. **Publish.** `send_region`. The kernel validates the generation and the domain under pin, stamps
   `{sender domain, sender free_detached_region}`, and enqueues.
   - On `dead_lettered` or OOM: roll back (the sender re-adopts and releases) and return the dead-letter or OOM result.
   - On `relocation_domain_mismatch` (unreachable after a positive prepare unless something is broken): roll back, then
     send by copy, as the `send_move` contract requires.
4. **Receive.** `begin_region_adopt` refuses a non-region fragment (`not_a_region`) or a different domain
   (`relocation_domain_mismatch`) and **keeps** the obligation. The runtime then validates:
   - today, the cell-header shape (`movedCellPayloadByteLength`, moved **before** adopt; reading an orphan's bytes is
     safe because it is still mapped);
   - after P0-02, the producer descriptor, which takes the same slot.

   Then `adopt_region` runs on the receiver's own context, then `commit` clears the witness. **No safepoint may fall
   between adopt and commit.**
5. **Abort.** Raise a located fault. Interim, before P0-01: a whole-image `@panic` whose message names the receive type
   and both domain ids, with a Zap-symbolized trace to the receive site. After P0-01: a process-local abnormal exit.
   Either way `envelope_free` reclaims through the witness.

Invariants:
- **I1.** A region is linked into at most one heap at any time.
- **I2.** Only the binding's admission produces domain claims.
- **I3.** The reclaim authority is the detaching manager's static, context-free free function. It is valid after the
  sender exits and never touches a torn-down context.
- **I4.** Adopt and commit are adjacent.
- **I5.** A domain is immutable per pid generation.
- **I6.** A zero domain never matches.
- **I7.** Copy sends are unchanged: the check only runs for `.region` fragments.

What each consumer takes:
- **P0-02.**
  - It adds the producer descriptor and resource kind to `Transfer.flight` and to the region validate slot.
  - It makes `take_flight` two-phase with the same begin/commit shape.
  - It handles the end-to-end `Pid.of` reds.
  - Its sub-task "consume the P1-PROG-03 relocation-domain witness ... replace the model-bits-only same-model gate"
    (1.5 days) **is delivered by 03a**; the ledger should mark it so it is not done twice.
- **P0-09.**
  - `ManagerAdmission` is the authoritative per-process manager profile.
  - P0-09 adds root-provider admission fields, and moves `managerModelSoundOnTarget` (`abi.zig:657`) into the mint so a
    spawn fails closed when no admission can be minted.
  - Traced managers have no REFC, so their relocation is zero. A GC heap never adopts a region, and P0-09's root
    inventory does not need to cover foreign regions.
  - Rule for later: a future traced manager that attests RLOC must have its relocation admission gated on root
    registration of the adopted ranges.
- **P1-PROG-03b.** It extends `ManagerAdmission` into the binding side of `ManagerCodegenProfile`.

Performance: one kernel call per move send (the same count as today's `pid_is_refcounted`, plus a pin and lookup), one
16-byte comparison at enqueue, one extra call per moved receive (commit), and two extra descriptor probes per spawn.
Copy sends are untouched. Metrics: `message_latency_ns` (move path), `copy_move_crossover_bytes`, `spawn_latency_ns`,
measured against W0-RUNTIME-CONCURRENCY. **That baseline is still pending capture.**

---

## 4. Red-test plan

A "red" means it compiles against HEAD and fails by assertion or abort. Kernel reds use test-local RLOC
tag and struct definitions (deleted in CP2 when the canonical ones land). If an API is renamed in a green checkpoint,
its test keeps the same name and only the call changes.

### 4.1 Kernel unit tests: `src/runtime/concurrency/abi.zig`

They reuse the `TestManagerCore` / `test_refcounted_core` / `ArsrTestManager` patterns (`abi.zig:5336/5522/8315`).
Command: `zig build test -Dtest-filter='abi: relocation'`.

| id | Test | At HEAD | After the fix |
|---|---|---|---|
| K1 | `abi: relocation — spawn mints a relocation admission only from REFC v1.2 + RLOC` (cores: REFC v1.2 + RLOC A; REFC v1.2 without RLOC; REFC v1.1 + RLOC; Arena-like with no REFC) | RED: no admission (the test reads the PCB admission through a test hook; at HEAD it uses a test-local shim and the assertion fails) | Only the first core is admitted, with domain A. The others are zero. The pid model equals `admission.model`. |
| K2 | `abi: relocation — a region is never delivered across domains` (sender core domain A, receiver core domain B) | RED: `zap_proc_send_moved` returns `ok` and the receiver's mailbox has one envelope | `send_region` returns `relocation_domain_mismatch` (3). The mailbox is empty, reclaim count is 0, and nothing was allocated. |
| K3 | `abi: relocation — a sender without relocation admission cannot publish a region` (REFC v1.2, no RLOC) | RED: delivered | Mismatch, because a zero domain never matches (I6). |
| K4 | `abi: relocation — same-domain region delivers and adopt-commit clears the witness` | GREEN (regression guard) | Same, through `begin`/`commit`. `envelope_free` does not reclaim. |
| K5 | `abi: relocation — region take refuses a flight fragment and keeps its reclaim obligation` | RED: `take_moved` returns the flight root and clears it, so the flight reclaim count is 0 after free | `begin_region_adopt` returns `not_a_region`. The flight reclaim runs exactly once at `envelope_free`. |
| K6 | `abi: relocation — receive-side domain mismatch keeps the obligation` (the test builds an envelope with a domain-B witness and receives it in a domain-A process, bypassing enqueue) | RED: `take_moved` clears the fragment | `begin` returns `relocation_domain_mismatch` and the fragment is intact. Free reclaims exactly once, through the witness. |
| K7 | `abi: relocation — an orphan is reclaimed by the detaching manager` (sender core A with counting `free_detached_region` A; receiver core A′, same domain, with its own counter; receiver killed with the move queued) | RED: at HEAD the reclaim is whatever hook the caller passed. The test passes the manifest-style hook and asserts A's counter is 1, which fails. | A is 1, A′ is 0. |
| K8 | `abi: relocation — region_move_admissible tracks the target generation` (target dies, slot is recycled under a different-domain core) | RED: the symbol does not exist, so the HEAD form calls `pid_is_refcounted`, which answers `true` | `false`. The authoritative enqueue also dead-letters. |
| K9 | `abi: relocation — send_region OOM rolls back with no reclaim` (envelope pool exhausted) | GREEN guard (today's OOM path) | Returns `out_of_memory`, reclaim count is 0. The caller still owns the region. |

### 4.2 Zest suite (new): `test/concurrency/relocation_domain_test.zap`

First-party managers, ARC manifest, `-Druntime-concurrency=on`. It does not repeat the existing guards; it relies on
them instead: `orc_move_test.zap` (ARC↔ORC and ORC↔ORC same-domain moves), `move_send_test.zap:132`
(cross-model Map copies), and `cross_model_send_test.zap`, `two_manager_proof_test.zap` and
`per_process_refcount_dispatch_test.zap` as regressions.

| id | Case | At HEAD | After the fix |
|---|---|---|---|
| Z1 | ARC→Tracking: `send_move` of a 1000-element flat List. The Tracking child verifies every element. | GREEN guard (copy; `region_move_send_count` delta 0) | Same. The Tracking admission is zero. |
| Z2 | Tracking→ARC and Arena→ARC: `send_move` of a large flat Map (the sender is not relocation-admitted) | GREEN guard (copy, no detach) | Same. |
| Z3 | ARC→GC (traced) large List | GREEN guard (copy) | Same. Pins the P0-09 assumption that traced processes never adopt. |
| Z4 | Forged pid: the parent forges `Pid.of(raw with model bits = refcounted)` naming a live Arena child | GREEN guard (dead letter; `send_move` returns false; the sender reclaims) | Same, now through `region_move_admissible` and the enqueue check. |
| Z5 | ARC→ARC same domain with an `adopt_count` delta | GREEN guard | The adopt count still rises by 1 (`RuntimeInfo.region_move_adopt_count`). The witness path is exercised. |

### 4.3 Script fixture (new): `script_fixtures/relocation_domain_proof/` and `script_fixtures/run_relocation_domain_proof.sh`

Third-party managers need a package where `src/<adapter>/manager.zig` can be resolved. The precedent is
`run_custom_manager_proof.sh`; test-dir adapters would resolve into the repo's own `src/`. The fixture has:
- **`Custom.ForeignRc`**: REFCOUNT_V1 v1.2 with its own large-block format (its own header and magic) and a fresh
  random RLOC domain. It is a *provenance sentinel*:
  - `adopt_region` and `free_detached_region` count foreign blocks and foreign contexts (contexts not minted by its own
    `init`), and panic with `relocation-sentinel: foreign region` on either;
  - it exports its counters through a STAT-like debug print at deinit.
- **`Custom.LegacyRc`**: the same as ForeignRc but with **no RLOC**.
- A program per case. The manifest is ARC unless a case says otherwise.

| id | Case | At HEAD | After the fix |
|---|---|---|---|
| S1 | ARC→ForeignRc large List `send_move` | RED: ForeignRc panics with `foreign region` (T1) | Exit 0. Copy (move delta 0), data verified, zero foreign adopts reported. |
| S2 | ForeignRc→ARC large List | RED: `zap.arc: adoptRegion: corrupt LargeHeader magic` panic | Exit 0, copy, data verified. |
| S3 | ForeignRc→ForeignRc same domain | GREEN (it moves today) | Moves (delta +1). Zero foreign contexts. |
| S4 | ForeignRc→ForeignRc, receiver killed with the move queued (orphan, ARC manifest) | RED: `zap.arc: freeDetachedRegion: corrupt LargeHeader magic` (T2) | Exit 0. ForeignRc reports `orphan_reclaims=1`, with no leak. |
| S5 | LegacyRc→LegacyRc and ARC→LegacyRc | RED: the move happens (delta +1 for ARC→LegacyRc), so LegacyRc adopts a ZMLG block and panics | Copy (delta 0), exit 0. |
| S6 | **Cross-domain rejection with a located error.** The fixture's debug-only native helper replays a captured ForeignRc region envelope into an ARC receiver, bypassing enqueue. | RED: the ARC magic panic, with no domain information | Located fault: stderr contains `relocation domain mismatch`, both domain ids in hex, the receive type, and a Zap-symbolized frame at the `receive` line of the fixture source. |

S6 uses a debug-only helper because safe Zap cannot reach the receive-side check after the fix. Q1(b) would add a
send-side located error that is reachable from safe Zap, in which case S6 also covers S1 with an expected error instead
of a copy.

### 4.4 Drift and ABI unit tests

| id | Test | At HEAD | After the fix |
|---|---|---|---|
| A1 | `region_move_header_abi_test.zig`: "ARC and ORC attest the same relocation domain" | RED (no constant; written against test-local expectations) | Green. |
| A2 | `src/memory/abi.zig`: RLOC tag round-trip and layout (`size == 16`, zero domain reserved) | RED | Green. |
| A3 | ARC/ORC manager unit tests: `get_capability_desc(RLOC)` returns the PageBlock domain; other first-party managers return null | RED | Green. |

### 4.5 Proposed matrix cells, with omission reasons

- **Optimize modes:** Debug, ReleaseSafe, ReleaseFast and ReleaseSmall for 4.2 and 4.3. Debug and ReleaseFast for 4.1.
- **Scheduler:** single-core and multi-core. Multi-core is where an orphan reclaim runs on another thread.
- **Manifest:** ARC (primary) and ORC (S1-S5 again).
  - Omitted: an Arena or Tracking manifest with refcounted children. The move path is compiled out
    (`runtime.zig:6953`) and the compatibility of that matrix belongs to 03b (RM02-09 DoD).
- **Concurrency gate:** on.
  - Omitted: off. There are no processes, so nothing can move.
- **Cache:** cold_direct and warm_direct. The warm cell catches a stale manager object that predates the RLOC serving
  (known cache gotcha); the Z5 and S3 move deltas would expose it.
  - Omitted: snapshot and daemon. 03a changes no compile identity; closure and profile identity belong to 03b.
- **Sanitizer:** TSan on multi-core S3/S4 where the target supports it.
- **Fault injection:** K9 (OOM at publish).

---

## 5. Checkpoints

None of these touch a SPINE file under the recommended design. Q1(b)/(c) or Q2(b) would add SPINE or compiler work,
marked where it applies.

| CP | Days | Content | Files | Spine |
|---|---|---|---|---|
| CP1 Reds | 1-1.5 | K1-K9 (red/guard), Z1-Z5 (guards), S1-S6 fixture and script, A1-A3. Show HEAD red counts. | `src/runtime/concurrency/abi.zig` (tests only), `test/concurrency/relocation_domain_test.zap` (+ fixture dir if helpers are needed), `script_fixtures/relocation_domain_proof/**`, `script_fixtures/run_relocation_domain_proof.sh`, `src/memory/region_move_header_abi_test.zig`, `src/memory/abi.zig` (tests) | no |
| CP2 ABI and admission | 2 | RLOC tag and struct, the PageBlock constant, ARC/ORC serving RLOC; `ManagerAdmission` minted in `createProcessBinding`; pid model taken from the admission; admission in `ManagerContext` and the PCB; the runtime test-only ARC manager serves a test domain (`runtime.zig:3518-3569`); ABI doc §5, §7.2, Appendix A, new §8.9, §8.6, §10.5. Greens K1, A1-A3. | `src/memory/abi.zig`, `src/memory/arc/manager.zig`, `src/memory/orc/manager.zig`, `src/memory/region_move_header_abi_test.zig`, `src/runtime/concurrency/abi.zig`, `src/runtime/concurrency/process.zig`, `src/runtime/concurrency/scheduler.zig` (SpawnOptions), `src/runtime.zig` (test manager only), `docs/memory-manager-abi.md` | no |
| CP3 Authoritative publish and region/flight split | 2-3 | `Fragment.Transfer`; domain check in `sendEnvelope` plus the new `SendOutcome` variant; `send_region`, `send_flight`, `region_move_admissible`; `envelope_free` reclaims through the witness; delete `pid_is_refcounted`, `movedOrphanReclaim` and `ArcRuntime.freeDetachedRegion`; `attemptRegionMoveSend` rollback-then-copy on mismatch; Blob and Socket senders use `send_flight`. Greens K2, K3, K7, K8, S1-S5. | `src/runtime/concurrency/mailbox.zig`, `scheduler.zig`, `abi.zig` (incl. socket handoff 3356, trace emit switch), `src/runtime.zig` (6294, 6802, 6844, 6992-7024, 10813-10830, extern block 4303-4326) | no |
| CP4 Transactional region receive | 1.5-2 | `begin`/`commit` region adopt; `take_flight`; reorder `decodeReceivedEnvelope` so validation runs before adopt; the located-fault message; Blob, String and Socket arms on `take_flight`; ABI doc new §10.7 "Transactional relocation" (the P0-02/P0-09 contract). Greens K5, K6, S6. | `src/runtime/concurrency/abi.zig`, `src/runtime.zig` (7094-7190), `docs/memory-manager-abi.md`, `lib/process.zap` (`send_move` `@doc`), `lib/memory/arc.zap`, `lib/memory/orc.zap` (`@doc` membership) | no |
| CP5 Matrix, performance, critic | 2-3 | The 4.5 cells; concurrency suites (move_send, orc_move, cross_model_send, two_manager_proof, per_process_refcount_dispatch, socket_handoff, blob, string_blob, relocation_domain); the script fixture in four modes; paired performance against W0 (capture first if it is still pending); three-lens critic. | evidence only | no |
| *(conditional)* CP-Q1 | 2-4 | Only if Q1(b)/(c) is chosen: a send-side located error (runtime) or a static diagnostic when both managers are known. | (b) `lib/process.zap`, `src/runtime.zig`; (c) `src/monomorphize.zig` spawn-manager pass, `src/types.zig` | **SPINE** for (c) |
| *(conditional)* CP-Q2 | 2-3 | Only if Q2(b): a Zap-declared typed domain cross-checked against RLOC at build. | `lib/memory/relocatable.zap` (new), `src/builder.zig`, `src/main.zig`, `src/memory/driver.zig`, possibly `src/types.zig` / `src/monomorphize.zig` for typed protocol arguments | **SPINE** (possible) |

Total for CP1-CP5 is about 8.5-11.5 days, against the ledger's 10-18. Lane collisions: `abi.zig` `createProcessBinding`
is shared with P0-09 (ZapInitOptions), and the `runtime.zig` receive arms are shared with P0-10 (receive reclamation)
and P0-02 (Fragment). Land CP3/CP4 before those programs start their runtime halves; this is already the lane order.

---

## 6. Open questions for the user

1. Cross-domain `Process.send_move`: (a) a transparent copy, as the current `lib/process.zap:351` contract says [recommended]; (b) a runtime located error at the send site; (c) a compile-time diagnostic when both managers are statically known, otherwise (a)?
2. Who declares the domain: (a) only the native RLOC attestation, with `@doc` recording membership [recommended, no compiler change]; (b) also a Zap-typed `impl Memory.Relocatable(Domain) for Manager` cross-checked at build (adds a second stdlib-protocol name match like `builder.zig:2075`, and needs P1-02-A canonical identities)?
3. ARC and ORC: (a) one shared PageBlock domain, keeping the O(1) ARC↔ORC moves [recommended]; (b) separate domains, so ARC↔ORC moves become copies?
4. Adoption scope: (a) one domain per manager, adopting only from its own domain [recommended]; (b) managers may list extra domains they can adopt from?
5. An existing third-party v1.2 relocate manager without RLOC: (a) not relocation-admitted, every move copies (the §2.3 absent-capability rule) [recommended]; (b) rejected at spawn or build with a diagnostic?
6. A receive-side witness failure before P0-01 lands: (a) a located whole-image panic as an interim [recommended]; (b) hold CP4 until process-local faults exist?
7. Third-party domain ids: (a) a 128-bit random constant chosen by the author [recommended]; (b) a digest of a published format-specification string?

---

## 7. Findings recorded, not fixed (outside 03a, or owned elsewhere)

- **F1.** A REFCOUNT v1.1 per-spawn manager causes a whole-image panic at `runtime.zig:10630-10634` instead of a
  build-time rejection. This belongs to 03b's compatibility matrix.
- **F2.** The region/flight confusion (T3) is a live first-party memory-safety gap today. 03a CP3/CP4 closes the
  structural half; P0-02 owns the typed end-to-end reds.
- **F3.** The post-adopt shape check runs after commit (`runtime.zig:7184`). It is fixed in CP4 by reordering; the
  descriptor replacement belongs to P0-02.
- **F4.** `src/builder.zig:2075` matches the protocol name `"Memory.Manager"` as a string, and
  `src/main.zig:8728` deduplicates per-spawn managers by surface type name. Both belong to 03b / P1-02-A canonical
  identity.
- **F5.** The ledger overlap: P0-02's sub-task "consume the relocation-domain witness" (1.5 days) is delivered by 03a
  CP3. It should be re-scoped when 03a lands.
- **F6.** The W0-RUNTIME-CONCURRENCY baseline is still `pending`. CP5's performance claim needs it captured first.
