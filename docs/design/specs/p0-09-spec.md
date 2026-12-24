# P0-09 spec: tracing-GC root coverage is explicit and fails closed

Design only: no code, ledger or test changes were made, and nothing was built.
Anchors are at Zap HEAD `1288eec0` (branch `security/remediation-wave-4-p0-07-pattern-identity`) and fork HEAD
`ddc702b960` (branch `security/remediation-wave-4-p0-07-zir-inspection`). Every anchor in the audit record
(`driver.zig:509-551`, `gc/manager.zig:685-807/919-977`, `abi.zig:643-661`, fork `zir_api.zig:1631-1655`) has
drifted; the current lines are used below.

Inputs read:
- the ledger record P0-09 in full, plus the P1-PROG-03a, P0-01, P0-04 and P1-PROG-04 edges and records, the
  `performance_baselines` block, and `canonical_commands`;
- audit program P0-09 (`portfolio-p0-p1.jsonl`), verification packet V295 and panel jobs J767-J769
  (`tmp/analysis/security-audit-2026-07-29/`);
- `docs/security-remediation/roadmap.md` (Wave 5);
- `tmp/analysis/campaign-scoping-2026-11-26/report.md` (the P0-09 section, the lane plan, and the P0-04 and
  P1-PROG-03 risks);
- `docs/memory-manager-abi.md` §4.1, §4.7, §8.8-§8.9, §9.1, §10.5-§10.7, Appendix A.2 and C.1;
- the specs `tmp/lane-handoff/p0-01-spec.md` and `lane-b-p1prog03a-spec.md` (structure and interfaces);
- the code cited below, including P0-01 CP2's process-owned `RaiseRecord` and the `blocking_phase_process`
  publication (`13b9c5af`, `c511172a`).

Terms used below:
- A **traced heap** is a manager context whose manager declares the TRACED reclamation model (`declared_caps`
  Axis A = `0b10`). `Memory.GC` is the only first-party one.
- A **root class** is one kind of memory a collector must scan to find every live reference into a traced heap.
  There are four: the **execution stack**, the **registers**, the **image globals** and the **runtime roots**.
- An **execution context** is what is running on an OS thread right now: the gate-off image, the gate-on driver
  thread outside a quantum, a core running a process quantum, a blocking-pool thread running a process's
  blocking phase, or nothing (a foreign thread).
- The **execution segment** is the exact mapped address range of the stack the current execution context runs on.
  For a process this is its fiber's usable stack, never an OS thread's stack.
- A **root provider** is the runtime-owned interface that answers "what are the roots of the heap being collected,
  in the current execution context". It refuses when the current context does not own that heap.
- **Admission** is the decision whether a traced manager may be selected for a target and execution model. It is
  made before user code runs.
- **Coverage** is the set of root classes one collection actually scanned. The sweep needs complete coverage.

---

## 1. Current state

### 1.1 How `Memory.GC` finds roots today

| Step | What happens | Where |
|---|---|---|
| Init | `gcInit` ignores its options (`_ = options`) and stores `stack_bottom = currentStackBase()`, the calling OS thread's pthread stack base. | `src/memory/gc/manager.zig:1098-1130` (`1099`, `1126`) |
| Stack-base query | On darwin: `pthread_get_stackaddr_np`. On linux: `pthread_getattr_np` + `pthread_attr_getstack`. Every failure, null result, overflow or failed sanity check returns `currentStackPointer()` instead. Any other OS returns the current SP directly. | `gc/manager.zig:695-732` (fallbacks at `705-707`, `711-713`, `717-719`, `726-728`, `730`) |
| Trigger | `gcAllocate` collects when `live_bytes >= next_collect_bytes`. The first threshold is `MIN_HEAP_BYTES` = 256 KiB. | `gc/manager.zig:256`, `1172-1186` |
| Registers | `flushRegisters` stores x0-x29 (aarch64) or 15 GPRs (x86_64) into a buffer. It stores no FP/SIMD register. On any other arch it does nothing. | `gc/manager.zig:734-789` (no-op arm `781-787`) |
| Stack | Scans `[current SP, stack_bottom)` only `if (ctx.stack_bottom > stack_top)`. Otherwise it scans no stack at all. | `gc/manager.zig:947-949` |
| Globals | Mach-O: every writable segment of `_mh_execute_header`. ELF: `[__data_start, _end)`. Any other format: nothing. | `gc/manager.zig:801-896` (no-op arm `805`) |
| Interior rule | An address marks the object with `base <= addr < base + size` (cell size). | `gc/manager.zig:495-513` (`511`) |
| Mark | Explicit worklist. If the worklist cannot grow, it falls back to native recursion. | `gc/manager.zig:538-548` |
| Sweep | Runs unconditionally after marking. Nothing records whether any root class was scanned. | `gc/manager.zig:957-973` |
| Statistics | Serves no capability descriptor, so `Process.heap_bytes()` reports 0 for a GC process. | `gc/manager.zig:1202-1206`; `abi.zig` `processHeapByteCountThunk` |

### 1.2 Where a traced heap runs today

| Execution context | Thread | Stack the mutator runs on | Heap | Bound the collector uses | Sound? |
|---|---|---|---|---|---|
| Gate-off image | main | the main OS stack | the image heap | the main thread's base, captured at `zapMemoryStartup` (`runtime.zig:4021`, `core.init(null)`) | yes, except the query fallbacks (T3) and the register and interior gaps (T5, T6) |
| Gate-on driver, outside a quantum (startup, atexit, between quanta) | main | the main OS stack | the bootstrap heap | the main thread's base | yes, with the same exceptions |
| Gate-on root process | a core thread | a pooled 1 MiB fiber mapping (`stack_pool.zig:555-580`) | the root's private heap | the **driver's** OS stack base, captured when `zap_proc_spawn` ran `createProcessBinding` on the driver thread (`runtime.zig:9935`, `abi.zig:1781`, `abi.zig:627`) | **no** (T1) |
| Gate-on spawned process | any core, migrating | its own fiber | its private heap | the spawner's thread base, or the spawner's fiber SP (T2) | **no** |
| Gate-on blocking phase | a blocking-pool thread | the process's own fiber (`scheduler.zig:4157-4189` resumes `pcb.fiber`) | its private heap | as above | **no** |
| Gate-on foreign thread, outside a quantum | a core, blocking-pool or resolver worker | its own OS stack | falls back to the shared bootstrap heap (`runtime.zig:11093-11103`) | the driver's base | **no** (T8) |

The kernel creates the manager context **before** the fiber exists. `spawnAtWith` calls `createProcessBinding`
(`abi.zig:1781`), and only then calls `spawn_core.spawn`, which acquires the stack (`scheduler.zig:3152-3160`).
No later step tells the collector which stack the process runs on.

### 1.3 Admission today

The decision is split three ways, and none of the three parts knows about the execution model:
- **Driver** (`src/memory/driver.zig:543-587`, `enforceManagerTargetSupport`):
  - rejects TRACED only for windows and wasi;
  - returns early for a native build (`554`);
  - is bypassed for every per-spawn manager by `gate_target_support = false` (`430`, `553`; set in
    `main.zig:8860`).
- **Kernel** (`abi.zig:811-817`, `managerModelSoundOnTarget`):
  - rejects TRACED only for windows and wasi;
  - the kernel is only ever built for aarch64/x86_64 on darwin/linux (`concurrency_driver.zig:500-527`), so this
    check can never reject anything.
- **Nothing** checks the architecture, the object format or the libc, and nothing checks whether processes run
  on fibers.
  - The fork admits `x86_64`/`aarch64` `freestanding` and `linux-musl` (fork `src/zir_api.zig:1837-1862`), and
    nothing rejects TRACED there.
- **Default.** Concurrency is on by default on aarch64/x86_64 macOS and Linux (`main.zig:9733-9737`). So the
  unsound rows of §1.2 are the default configuration.

### 1.4 What the tests cover

- The two manager unit tests run on the test runner's OS thread (`gc/manager.zig:1481-1555`), never on a fiber.
- The only process-level GC test, `relocation_domain_test.zap:55-60`, sends a 1000-element List to a GC child.
  That is far below the 256 KiB threshold, so the child never collects.
- `run_custom_manager_proof.sh:152-166` runs `gc_live_graph_stress.zap` through `zap run`, which resolves
  concurrency on by default. If T1 holds, that cell should fault or print a wrong sum. Its status at HEAD is
  unverified; CP1a SP-1 records it.

---

## 2. Threat model (safe Zap only)

Assumptions:
- The application author selected `Memory.GC` as the manifest manager or at a spawn site. Safe Zap code is
  entitled to memory safety under that selection.
- The attacker controls input to a GC process: network data, messages, or request work that drives allocation
  past the collection threshold.
- Native managers, the fork, the linker and libc are trusted (RM02-05).

| # | Defect and reachable shape | Evidence | Severity |
|---|---|---|---|
| T1 | **Fiber stack against an OS-thread bound.** Under default concurrency, every GC process collects with `stack_top` = its fiber SP and `stack_bottom` = the driver's or spawner's OS stack base. If the base is above the fiber, `scanRange` reads from the fiber mapping across unmapped address space and faults, and the image dies (remote DoS). If it is below, the stack scan is skipped and every fiber-held reference is swept (UAF, stale-value corruption). | `gc/manager.zig:919-977`, `1126`; `abi.zig:627`, `1781`; `scheduler.zig:3156`, `3993-3995`; `runtime.zig:9930-9945`; V295, J767-J769 (confirmed-current, high) | Critical (default configuration) |
| T2 | **Capture on the spawner's context.** A child spawned from a process gets its context created on the parent's fiber, on a core thread. The darwin sanity check compares the core thread's base with the *fiber's* SP and may fall back to the parent's fiber SP. The child later scans `[child SP, parent SP)`. | `gc/manager.zig:699-707`; `abi.zig:1762-1828` | High |
| T3 | **Silent query fallbacks.** Any pthread failure stores a nested SP. Entry-frame roots then lie above the bound and are swept. Linux `pthread_getattr_np` can fail under resource pressure. | `gc/manager.zig:705-730`; V295 | High (rare) |
| T4 | **Admitted tuples with no providers.** On x86_64/aarch64 freestanding, `currentStackBase` returns the SP and `scanElfGlobals` needs `__data_start`, a glibc crt symbol. On linux-musl, `__data_start` is unverified. Neither tuple is rejected. | fork `zir_api.zig:1852`; `gc/manager.zig:730`, `892-896`; `driver.zig:543-587` | Medium (distribution) |
| T5 | **Registers not covered.** AAPCS64 makes d8-d15 callee-saved. A pointer that LLVM keeps in d8 across the call into `gcAllocate` is never stored to memory. In single-manager builds the manager is a sibling module of the runtime, so `collect` can be inlined. Then caller-saved SIMD registers can also carry live values across the flush, because its asm clobbers no FP register. | `gc/manager.zig:740-758`; ABI §10.5 (sibling-module binding) | Medium-High (expected red, unverified) |
| T6 | **Exclusive end.** A one-past-the-end derived pointer to an object exactly the size of its class marks the next cell, not this one. If it is the only live form of the reference (loop strength reduction), the object is swept. | `gc/manager.zig:511` | Medium (optimizer-dependent, unverified) |
| T7 | **Runtime-held roots are never scanned.** PCBs live in kernel memory, which no collector scans. Between stash and take, the raise record's box (`process.zig:860`) is referenced only from the PCB. Until P0-01 CP3, the T1 continuation of P0-01 lets the body allocate in that window. A collection then sweeps the box, and the rescue arm uses freed memory. Thread-local storage is outside every scanned segment: TLV instances are allocated by dyld or libc. Today no thread-local holds a heap reference (§2.1), but nothing forbids one. | `process.zig:605-690`, `855-860`; P0-01 spec T1 | High until P0-01 CP3; a guard after |
| T8 | **Shared bootstrap heap on foreign threads.** A thread with no published binding allocates into the bootstrap context (`runtime.zig:11093-11103`). The GC context is not thread-safe, and ABI §4.7 requires thread safety (`docs/memory-manager-abi.md:629-633`). Its collector would scan that thread's stack against the driver's bound. No caller is known to do this. | `runtime.zig:11082-11103`; `process.zig:245` | Medium (reachability unverified) |
| T9 | **Recursive mark fallback.** When the worklist cannot grow, the collector recurses natively per object. A deep graph overflows the 1 MiB fiber stack onto its guard page, and the image faults. | `gc/manager.zig:545-547` | Low-Medium (OOM-conditional) |
| T10 | **Admission is split and name/OS-keyed.** §1.3. The build cache and the validation sidecar carry no root-contract fact, and the diagnostic hardcodes stdlib manager names (`driver.zig:566`, `581`). | `driver.zig:430`, `553-554`; `abi.zig:811-817`; `main.zig:8860` | High (it is what admits T1) |
| T11 | **Tests cannot see T1.** §1.4. | `relocation_domain_test.zap:55-60`; `gc/manager.zig:1481-1555` | Low (test integrity) |
| T12 | **Stale third-party traced managers.** A TRACED manager built against core ABI 1.0 knows no root contract. A fix that changes only `Memory.GC` would still admit it. | ABI §4.1 (`docs/memory-manager-abi.md:394`) | Medium (future) |

### 2.1 Root-class inventory

| Holder | Can it hold a reference into a traced heap? | Evidence | Covered today | After P0-09 |
|---|---|---|---|---|
| Executing fiber stack `[SP, top)` | Yes: every mutator frame, including runtime Zig frames such as the receive decoder | `runtime.zig:5887-5990`: `deserializeValue` recurses natively and keeps partial cells in locals | No (T1, T2) | Execution stack, from the published fiber segment |
| Other fibers of the same process | Not applicable: one fiber per process, and a collection runs only on the owning fiber | `process.zig:714` (`fiber`, one per PCB) | — | Structural; the provider's ownership check |
| Registers of the collecting thread | Yes | `gc/manager.zig:734-789` | GPRs only (T5) | Registers: clobber-all spill |
| Blocking-pool thread's own OS stack | No. The blocking op runs on the process's fiber stack, and the pool frame holds only the record pointer. | `scheduler.zig:4157-4189`; `blocking_pool.zig:418-450` | — | Execution stack via the `blocking_phase` publication |
| Core and driver OS stacks | No for process heaps (scheduler frames hold PCB pointers). Yes for the bootstrap heap on the driver thread. | `scheduler.zig:3954-3999` | — | Driver execution segment, for the bootstrap heap only |
| Image writable segments | Yes for the image heap: the gate-off `ImageRaiseRecord.box` (`runtime.zig:1840-1843`). No known process-heap reference. | `gc/manager.zig:801-896` | Mach-O and glibc ELF only, silent otherwise | Image globals, from runtime-provided ranges, mandatory |
| Thread-locals | None today. The 10 definitions are budgets, counters, static vtable pointers, a binding pointer, a PCB pointer, a scheduler pointer and a dead-letter reason. | `process.zig:190`, `202`, `245`, `693`; `scheduler.zig:2518`; `abi.zig:1883`; `runtime.zig:9860`, `11142-11143`, `23564` | Never scanned | A guard test forbids heap references (§5.5) |
| List and map buffers | Yes: every element | `runtime.zig` `List.bufferAlloc`, `Map.bufferAlloc` | Gate on: heap tracing, because they are objects of the heap. Gate off: no, they come from the C allocator (#508) | Heap tracing; a root class of its own, so that a build without it is refused |
| PCB / `ProcessRecord` (kernel memory) | Yes: `raise_record.box` | `process.zig:860`; `scheduler.zig:898-` | Never (T7) | Runtime roots: enumerated ranges, plus a field-classification guard |
| Mailbox, envelopes, the custody slot (`held_envelope`) | No. Payloads are copied bytes in pool or ledger memory, and flights are kernel Blob/Socket objects. A traced heap never adopts a region (P1-PROG-03a: no REFC means no relocation admission). | `mailbox.zig` (Fragment); `relocation_domain_test.zap:55-60`; `abi.zig:663-670` | — | Classified "no heap reference" |
| Blocks that the runtime allocates for a process: list and map buffers, iterator cells, boxed values, indirect struct storage | Yes, as objects of the heap: an iterator cell holds the only reference to its list or map | `runtime.zig` `managerAllocate`: every raw allocation goes to the manager of the running process | No in a binary with several managers: iterator cells and the reuse path went to the manifest's manager with the context of the process's own manager (#505) | Heap tracing: the heap that is scanned owns every one of these blocks |
| TLS and socket state | No. `TlsServerConfig` owns copies of the cert, key and ALPN, `TlsSession` owns its buffers, and receive chunks live in the per-process `socket_recv_arena` (c_allocator). | `socket_io.zig:4077-4100`; `process.zig` `socket_recv_arena` field doc | — | Classified |
| Closures | Environments live in the heap and are referenced from stacks and heap objects only. A spawn entry with captures is a compile error. | `runtime.zig:9700-9717` | Execution stack and heap tracing | Same |
| Spawn closure, timer entries, signal payloads, raise trace buffers | No. They hold a C entry and argument (ledger), no payload (`timing_wheel.zig:118-137`), atoms, or return addresses. | as cited | — | Classified |

---

## 3. Target invariant

**I. Fail closed.** For every collection of a traced heap, the sweep runs only if every root class has been
scanned for that heap in the execution context that owns it. If any class cannot be established, the collection
does not sweep. The runtime then ends the offending execution context through the refusal policy (Q2). There is
no narrowed root set and no unbounded non-sweeping mode.

The root classes, each mandatory:

| Class | Who provides it | What it is |
|---|---|---|
| **Execution stack** | runtime provider | The exact mapped segment `[low, high)` of the stack the current execution context runs on. The collector requires `low <= SP < high` and scans `[SP, high)`. |
| **Registers** | the manager, inside its collect frame | Every live register value, spilled into the frame being scanned. |
| **Image globals** | runtime provider | Every writable segment of the main image, discovered once at startup. |
| **Runtime roots** | runtime provider | Enumerated ranges of runtime memory that belong to the owning context and can reference the heap: the process's raise record (gate-on) or the image raise record (gate-off). |
| **List and map buffers** | runtime provider | The buffers of lists and maps. With the gate on they are objects of the process's heap. With it off they came from the C allocator, where no collector finds what they hold (#508); until that is fixed the class has no provider there and the selection is refused. |

**II. Admission before execution.** A traced manager is selectable for a target and execution model only when
both of these hold:
- every class has a provider there (one predicate, §5.1);
- the manager declares core ABI ≥ 1.3, the root-contract minor.

The check runs at four points, all before user code:
- the build (driver): manifest and per-spawn selections, native and cross, gate on and off;
- startup (runtime): the manifest manager;
- registration (kernel): per-spawn registry slots;
- spawn (kernel).

An unsupported selection produces one precise diagnostic that names the target, the execution model and the
missing classes.

**III. Ownership.** A traced heap is collected only by its owning execution context:
- the process's fiber, on whichever core or pool thread runs it;
- the image thread;
- the driver thread, for the bootstrap heap.

The provider refuses any other context.

**IV. Single source.** One table decides which classes exist for a tuple. Compiler admission, runtime startup,
kernel spawn and the collector agree with it, and a drift test enforces that (§5.1).

---

## 4. Design decision: conservative roots with exact bounds, enumerated runtime roots

### 4.1 Options

| Option | What becomes exact | Compiler / fork work | Runtime cost | Native runtime code (36k lines of Zig holding heap pointers) | Verdict |
|---|---|---|---|---|---|
| **A. Conservative mutator roots, with exact segments, a clobber-all register spill, an inclusive end, mandatory globals, and enumerated runtime roots** | Runtime-held roots and segment bounds. Stacks and registers are complete at the collection call by the C ABI argument (§4.2). | None. The clobber set has a fork precedent: `lib/std/Io/fiber.zig:29-120` clobbers every GPR and `z0-z31`. | Scanning the live span and the globals | Covered automatically: every runtime frame is on the scanned stack | **Chosen** |
| B. A + keep-alive barriers at derived-pointer lowering sites (Boehm-Chase GC-safe compilation) | Closes optimizer pointer hiding | ZIR emission in the Lane A spine (+5-10 days) | Small | Manual barriers needed in runtime Zig | Fallback rung 1, only if the spike finds hiding (Q7) |
| C. Precise shadow-stack roots emitted by the Zap compiler | Precise mutator roots; would allow a moving collector later | IR/ZIR, liveness and ARC passes, all spine (+15-30 days) | Push/pop on every call with heap locals, and locals forced into memory | Every runtime function holding a heap pointer across an allocation must register it. That is a new soundness surface larger than the one it removes. | Not now (Q7) |
| D. LLVM statepoint stack maps through the fork | Precise | Fork LLVM backend changes, plus the self-hosted backends (used for Debug on x86_64), which have no statepoints | Low | Same as C | Rejected |

### 4.2 Why A is sound, and what could break it

At the moment the mutator calls `core.allocate`, the C calling convention places every value it will still need
in one of these:
- its stack frame;
- a callee-saved register;
- a frame above it.

`collect` first executes an empty asm block that clobbers every general-purpose and FP/SIMD register. It copies
the fork fiber switch's clobber set for aarch64 and the full x86_64 GPR/XMM set (plus YMM/ZMM when the target
has the feature). It also explicitly stores the frame-pointer register, which may be a GPR under frame-pointer
omission. This forces every live callee-saved value, and in an inlined collect every live caller-saved value,
into frame slots at or above the SP that `collect` reads next.

`collect` is never a leaf function, so no spill lands in the x86_64 red zone. The scan of `[SP, high)` therefore
sees every register-held reference. This closes T5 for every architecture whose clobber names Zig supports,
without per-architecture store lists.

The hazards A cannot close by construction, which the spike (§4.3) measures:
- **H1. Derived pointers outside `[base, base + size]`**: `base - k`, or a scaled index with the base dead.
  - One-past-the-end is closed by the inclusive-end rule (§5.4).
  - Any other form is the Boehm-Chase case.
- **H2. Hidden pointers**: tag bits, XOR, compressed offsets.
  - The runtime representations use none today. A grep for tag/XOR idioms in `runtime.zig` finds only hash
    bits (`33339-33363`).
  - P0-06's Term layout must keep pointers untagged or interior (§5.6).
- **H3. Unaligned pointer storage**: packed or `align(1)` fields holding a heap pointer.
  - The scan is word-aligned. None is known; the spike audits for them.

### 4.3 Spike (CP1a, 2 days, before any ABI work)

All instrumentation is local and uncommitted. Evidence goes to `tmp/analysis/p0-09-spike/`, and the decision
record is appended to this spec.

| id | Question | Method | Decides |
|---|---|---|---|
| SP-1 | What does HEAD do under default concurrency? | Run `gc_live_graph_stress.zap` and `gc_bounded_rss_loop.zap` with gate on and off, in Debug and ReleaseFast. Print the root fiber's `stack.top()` against `gcInit`'s `stack_bottom` (an lldb breakpoint, or a local print). | The T1 outcome (fault, wrong sum or pass), and the S1 red's exact expectation |
| SP-2 | Do registers hide roots? | Zig unit tests with inline asm that put the sole reference into `d8`/`v8` (aarch64) and `xmm`/`ymm` (x86_64 under Rosetta) across a collecting `gcAllocate`. | Confirms T5 red at HEAD; the spill set |
| SP-3 | Does the optimizer hide roots? | A local collect-every-allocation, poison-on-sweep and quarantine build of the manager. Run 30 suites (lists, maps, strings, binary patterns, closures, recursion, `for`, `~>` pipelines) with gate off, in ReleaseFast, ReleaseSmall and Debug, on aarch64 and on x86_64 under Rosetta. Disassemble each failing site. | H1-H3. A failure that §5.4 cannot close goes to Q7 |
| SP-4 | How big are the image globals? | `size -m` on `hello`, `http_server` and a `zap test` binary, with GC and gate on and off. | The pause cost of Q3(a) |
| SP-5 | Do ELF globals resolve everywhere? | Cross-link a GC program for x86_64/aarch64 linux-gnu and linux-musl. Check whether `__data_start` resolves, and whether `dl_iterate_phdr` gives the main object's `PF_W` `PT_LOAD` segments in static musl. | The ELF global provider (`dl_iterate_phdr` is the design) |
| SP-6 | Is second-architecture evidence possible? | `arch -x86_64` on the host (Rosetta 2) | The x86_64 matrix cells |

Exit rule: if SP-3 finds a sole-reference shape that the inclusive end and the spill cannot close, P0-09 stops and
returns to the user with the evidence (Q7a). It does not grow into B or C silently.

---

## 5. Design

### 5.1 One admission table

The canonical table lives in `src/memory/abi.zig`:

```zig
pub const RootClass = enum(u5) { execution_stack, registers, image_globals, runtime_roots, list_and_map_buffers };
pub const RootClassSet = std.EnumSet(RootClass);
pub const ExecutionModel = enum { image_thread, process_fibers }; // gate off / gate on
pub const traced_root_contract_abi_minor: u16 = 2;

/// The root classes the runtime and a first-party traced manager can provide for a tuple.
pub fn tracedRootSupport(arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag, abi: std.Target.Abi, model: ExecutionModel) RootClassSet;
```

| Class | Provided when |
|---|---|
| execution_stack | `process_fibers`: the kernel is target-supported (aarch64/x86_64 on darwin/linux; mirrors `concurrency_driver.kernelTargetSupported`). `image_thread`: darwin (`pthread_get_stackaddr_np` + `pthread_get_stacksize_np`) or linux, gnu or musl (`pthread_getattr_np`). |
| registers | aarch64 or x86_64 (the spill of §4.2) |
| image_globals | darwin (Mach-O main-image load commands) or linux (`dl_iterate_phdr` over the main object's `PF_W` `PT_LOAD` segments, pending SP-5) |
| runtime_roots | always |
| list_and_map_buffers | `process_fibers`: always. `image_thread`: when the buffers come from the manager's heap (#508) |

A TRACED selection is admitted only when every class is present **and** the manager's `abi_minor` is at
least `traced_root_contract_abi_minor`.
- Rejected: windows (no TIB stack bounds, no COFF image walk), wasi (no machine stack), freestanding (no
  thread-stack query, no image walk), every other architecture.
- The diagnostic (no stdlib manager names; this fixes `driver.zig:566`) reads:
  `<Manager> cannot be selected for <triple> with concurrency <on|off>: no root provider for <classes>; select a
  manager whose reclamation model is not TRACED`.
- For a manager below ABI 1.3:
  `<Manager> declares TRACED but not the root-provider contract (core ABI 1.3)`.
- The contract is minor 3, not 2 as this document first had it: `docs/memory-manager-abi.md` already gives minor 2
  another meaning (#145).
- A manager that declares a newer minor than the compiler, the runtime or the kernel knows is refused, whatever its
  reclamation model (ABI §2.1).

The attestation uses `abi_minor` and not a descriptor:
- the driver already reads it statically from `meta` into `ValidatedSection.abi_minor` (`driver.zig:2486-2490`);
- the runtime and kernel can read it from `core` without a live context. A descriptor-only capability needs a
  context, which a per-spawn registry slot does not have at registration;
- the validation sidecar already records it (`driver.zig:1159`).

This **retires the scoping risks on the sidecar and on manager-object cache identity**:
- no sidecar layout changes;
- the validation record is keyed by the manager's source content digest and the compiler identity
  (`driver.zig:1139-1154`);
- admission is evaluated on every resolve, both on the cache-hit and on the compile path (`driver.zig:456`,
  `478`, `504`).

Where the table is used:
- **Driver.** `enforceManagerTargetSupport` is replaced by `admitManagerSelection(type_name, declared_caps,
  abi_minor, target, execution_model, diag)`.
  - It also evaluates the native host; the early return at `554` is deleted.
  - `ResolveOptions.gate_target_support` is deleted. A per-spawn selection is a static spawn-site fact, so
    rejecting it is a compile error at the site, and the backend no longer needs a runtime spawn error.
  - `ResolveOptions` gains `execution_model`, from the resolved gate. `main.zig` passes it on the build, script,
    single-file test, watch/daemon and per-spawn paths (`8479`, `8541`, `8862`, `11002`, `11438`).
- **Spawn site.** `monomorphize.zig:5146-5155` already reports a resolver failure at `call_expr.span`. A Lane A
  micro-commit carries the driver's diagnostic text into that located error, so the user sees one message.
  - The resolver gains an out-parameter for that text; this is about 15 lines in a spine file.
- **Runtime startup** (`runtime.zig` `zapMemoryStartup`): a TRACED manifest core with `abi_minor < 3` panics
  with the ABI-1.3 diagnostic before user code. The comptime class set is always complete on admitted builds,
  so the class check there is defense in depth.
- **Kernel** (`abi.zig`):
  - `managerModelSoundOnTarget` is deleted.
  - `createProcessBinding` and `zap_proc_register_manager` (`1590-1599`) admit TRACED only with
    `abi_minor >= 3`, an installed root provider, and the comptime class set for `process_fibers`.
  - Registration happens at startup (`runtime.zig` `concurrencyStartupForEntry`), so a stale traced per-spawn
    manager stops the image before user code.
- **Mirrors.** The table cannot be imported across the self-contained module roots (the manager, the kernel and
  the runtime), so each keeps a pure mirror function:
  - `concurrency_driver.kernelTargetSupported`, already the compiler-side mirror of the kernel gates;
  - two new `RuntimeOs.caps` booleans in `src/runtime_os/{posix,windows,wasi}.zig`, `supports_thread_stack_bounds`
    and `supports_image_global_ranges`. The posix backend switches on the OS internally, because it is also the
    `else` arm for freestanding (`compiler.zig:12855-12873`);
  - the manager's `registerSpillSupported(arch)`.

  The new drift test `src/memory/traced_root_matrix_test.zig` evaluates every mirror against the canonical
  function. It covers every Appendix C.1 triple (mirroring fork `isSupportedTriple`) under both execution models.
  This follows the `target_caps.zig` single-source precedent (`target_caps.zig:405-440`).

### 5.2 Root-provider ABI (core ABI 1.3)

`ZapInitOptions` grows in place, as ABI §4.1 already prescribes (`docs/memory-manager-abi.md:394`):

```zig
pub const ZapInitOptions = extern struct {
    size: u32,                               // @sizeOf as the caller built it
    reserved: u32,                           // 0
    root_provider: ?*const ZapRootProviderV1, // 1.3: non-null for every init the runtime performs
    stress_collection_stride: u32,           // Q4(a) only: 0 = normal policy
    _reserved_tail: u32,
};

pub const ZapRootRangeV1 = extern struct { low: usize, high: usize };

pub const ZapRootSetV1 = extern struct {
    size: u32,
    provided: u32,                          // RootClassSet bits the provider filled; it assigns the field
    execution_stack: ZapRootRangeV1,        // exact mapped segment of the executing fiber or thread
    image_globals: [*]const ZapRootRangeV1, // computed once at startup; immutable after
    image_global_count: usize,
    runtime_roots: [*]const ZapRootRangeV1, // owner-only memory of the owning context
    runtime_root_count: usize,
};

pub const ZapRootProviderV1 = extern struct {
    size: u32,
    version: u16, // 1
    _reserved: u16,
    /// Fill `roots` for a collection of `manager_context` on the calling thread. No allocation, no yield.
    /// Refuses (via `refuse`, never returning) when the current execution context does not own the heap.
    resolve_roots: *const fn (manager_context: *anyopaque, roots: *ZapRootSetV1) callconv(.c) void,
    /// End the offending execution context under the refusal policy (Q2). Never returns.
    refuse: *const fn (manager_context: *anyopaque, reason: ZapRootRefusal) callconv(.c) noreturn,
};

pub const ZapRootRefusal = enum(u32) {
    foreign_execution_context = 1,
    stack_pointer_outside_segment = 2,
    root_class_unavailable = 3,
    _, // a newer manager's reason; still a refusal
};
```

Which files change:
- `src/memory/abi.zig` (canonical), the `runtime.zig` `AbiV1` mirror (`2312-2391`), a new kernel mirror in
  `abi.zig`, and the GC mirror.
- Every other manager keeps its v1.0 local mirror (`arc`, `orc`, `arena`, `tracking`, `leak`, `no_op`,
  `zap_active_manager_stub.zig`, the four `script_fixtures` managers). They never read past `size`, so the
  "11 mirrors" cost is four files plus a prefix test.
- The new test `src/memory/init_options_abi_test.zig` asserts that every mirror keeps `size@0` and `reserved@4`.

Rules:
- A 1.3 TRACED manager's `init` returns null when `options` is null, too small, or has no provider. The runtime
  then cannot create a traced heap without the contract.
- There are two init call sites: `runtime.zig:4021` (the manifest or bootstrap context) and `abi.zig:627`
  (process contexts). Both pass options carrying the runtime's provider.
- One provider implementation lives in `runtime.zig` (namespace `RootProvider`), because the runtime is linked
  into every binary, gate on or off:
  - **Image globals**: `RuntimeOs.imageWritableRanges` at startup, cached in a static array and immutable after.
  - **Gate on**: the execution stack and the runtime roots come from the kernel accessor
    `zap_proc_execution_roots(manager_context, *ZapRootSetV1) -> status`, which performs the ownership check
    (§5.3).
  - **Gate off**: the image record. The heap must be `active_manager_state.context`; the segment is the main
    thread's; the runtime roots are `ImageRaiseRecord`'s storage.
  - The kernel receives the provider pointer once, through `zap_proc_install_root_provider(provider)`, called in
    `concurrencyStartupForEntry` before any spawn.
- Startup discovery failures are pre-execution: if the main-thread segment query or the image-range walk fails,
  a traced manifest, or a binary that registers a traced per-spawn manager, stops at startup with a precise
  diagnostic (Q6).
- The OS primitives go into the runtime_os seam, following the project rule against raw `std.c` outside the
  seam:
  - `RuntimeOs.threadStackSegment() ?ZapRootRangeV1` and `RuntimeOs.imageWritableRanges(buffer) ?[]ZapRootRangeV1`;
  - the posix backend implements darwin and linux; windows, wasi and freestanding return null;
  - the query results are parsed by pure functions (for example `segmentFromPthreadAttributes(rc, low, size,
    stack_pointer)`), so R2 can test every failure branch without libc interposition.

### 5.3 Execution-context publication (landed by P0-09, consumed by P0-04)

In `src/runtime/concurrency/process.zig` (the kernel's leaf module):

```zig
pub const ExecutionKind = enum(u8) { none, driver, core_quantum, blocking_phase };
pub const ExecutionContext = struct {
    kind: ExecutionKind,
    process: ?*ProcessControlBlock,        // core_quantum, blocking_phase
    binding: ?*anyopaque,                  // the heap this context owns; equals zap_proc_active_arc_context
    segment: StackSegment,                 // exact [low, high) of the stack this thread runs on
};
pub threadlocal var current_execution: ExecutionContext = ExecutionContext.none;
pub fn enterExecution(next: ExecutionContext) ExecutionContext; // returns the previous one; also writes zap_proc_active_arc_context
pub fn leaveExecution(previous: ExecutionContext) void;
```

Where it is written:
- **`runQuantum`** (`scheduler.zig:3954-3999`): enter `core_quantum` with `segment = [pcb.fiber.stack.usable().ptr,
  pcb.fiber.stack.top())` around `resumeFiber`. This replaces the two `zap_proc_active_arc_context` writes at
  `3993-3996`.
- **`runBlockingPhase`** (`4157-4189`): enter `blocking_phase` with the same fiber segment.
  - P0-01's `blocking_phase_process` (`process.zig:693`) is deleted.
  - `currentRaiseRecord()` (`abi.zig:5519-5530`) resolves through `current_execution.process`. This is the
    re-base P0-01's spec assigned to P0-09.
- **Driver**: `zap_proc_publish_driver_execution(segment, bootstrap_binding)`, called from
  `memoryStartupForEntry` right after `zapMemoryStartup` creates the bootstrap context and before any other
  allocation. `concurrencyStartupForEntry`'s seeding at `runtime.zig:4921` becomes this call.
- **Gate off**: there is no kernel. The runtime's image record (`ImageExecution`: segment and globals) is set in
  `memoryStartupForEntry` before `zapMemoryStartup`.

Rules:
- **Single writer.** `zap_proc_active_arc_context` stays the allocation hot path's only TLS read, so the hot path
  is unchanged. It is written only by `enterExecution`/`leaveExecution` and the driver publication; a guard
  checks this (§5.5).
- **Exact segment.** The fiber's usable range is fixed for the process's life. Hibernate decommits pages below
  the SP but unmaps nothing (`stack_pool.zig:578-585`), and the collector never reads below the SP.
  - Migration and blocking phases change the thread, not the segment.
- **Ownership.** `zap_proc_execution_roots(manager_context, out)` refuses through the provider's `refuse` when:
  - `kind == .none`;
  - `binding.context != manager_context`;
  - the kind is `driver` and the context is not the bootstrap binding's.
- **Owner-only contexts (Q5a).** The `currentManagerContext()` fallback (`runtime.zig:11093-11103`) is taken only
  when `zap_proc_active_arc_context` is null. It now requires `current_execution.kind == .driver`, otherwise it
  is a kernel invariant fault. That branch is already the out-of-quantum cold path. This also corrects ABI §4.7:
  a manager context is used only by its owning execution context, so a manager need not be thread-safe for its
  own context.
- **No new races.** `segment` and `process` are read only on the thread that published them. The PCB's fiber
  stack is immutable after spawn. The pool thread's exclusive access to the PCB is the existing submit and
  re-attach release/acquire edges (`blocking_pool.zig:46`).

What P0-04 adds on top, unchanged by P0-09:
- a `resolver_worker` kind;
- sealing after startup;
- authentication of Process ABI entries using `current_execution.kind`.

It must not introduce a second discriminator.

### 5.4 The collector's proof (`src/memory/gc/manager.zig`)

Deleted, with no fallback kept:
- `stack_bottom`, `currentStackBase` and the pthread externs (`657-732`);
- `scanGlobals`, `scanMachoGlobals`, `scanElfGlobals` and `segmentNameEquals` (`801-896`);
- the `RegisterBuffer` store-only flush (`572-589`, `734-789`);
- the recursive mark fallback (`545-547`);
- the two RT-05 tests (`1470-1555`), whose mechanism no longer exists.

New `collect` (one function; the order matters):

```zig
fn collect(gc: *GcContext) void {
    var frame_pointer_word: usize = spillAllRegisters(); // clobber-all asm + explicit fp store (§4.2)
    const stack_top = currentStackPointer();             // after the spill, in the same frame
    var roots = ZapRootSetV1.empty;
    gc.root_provider.resolve_roots(gc, &roots);          // refuses (noreturn) on a foreign context
    var coverage = RootCoverage{};
    beginMark(gc);
    if (registerSpillSupported(builtin.cpu.arch)) { scanWord(gc, frame_pointer_word); coverage.add(.registers); }
    if (roots.has(.execution_stack)) {
        if (!(roots.execution_stack.low <= stack_top and stack_top < roots.execution_stack.high))
            gc.root_provider.refuse(gc, .stack_pointer_outside_segment);
        scanOwnedRange(gc, stack_top, roots.execution_stack.high);
        coverage.add(.execution_stack);
    }
    if (roots.has(.image_globals)) { for (roots.imageGlobals()) |range| scanSharedRange(gc, range); coverage.add(.image_globals); }
    if (roots.has(.runtime_roots)) { for (roots.runtimeRoots()) |range| scanOwnedRange(gc, range.low, range.high); coverage.add(.runtime_roots); }
    drainWithOverflowRecovery(gc);
    const proof = coverage.complete() orelse gc.root_provider.refuse(gc, .root_class_unavailable);
    sweep(gc, proof);
}
```

Each part:
- **`CompleteRootCoverage`** has one private field. Its only constructor is `RootCoverage.complete()`, which
  returns null unless every class is present. `sweep(gc, proof: CompleteRootCoverage)` is the only code that
  frees a record. A guard test checks both facts (G9), and G2 runs every one of the 16 coverage subsets.
- **Inclusive end.**
  - Records gain `requested_size`.
  - A word marks the object with `base <= word < base + size`.
  - When the word equals some record's `base`, it also marks the preceding record if
    `preceding.base + preceding.requested_size == word`. That is at most two marks, and over-retention is safe.
  - This closes one-past-the-end (T6, H1 part).
- **Mark-stack overflow recovery** (Boehm's scheme).
  - A failed worklist append sets `mark_overflow` and does not push.
  - After the drain, while `mark_overflow` is set: clear it, then rescan the interior of every marked record.
  - Marks only grow, so this terminates within n passes, with no recursion and no allocation (T9).
- **Shared-memory loads.** `scanSharedRange` reads image globals with `@atomicLoad(usize, .monotonic)`, which is a
  plain load on aarch64 and x86_64. Other cores write globals concurrently, so this keeps the scan defined under
  the memory model. In TSan builds it brackets the walk with the ignore-reads annotation, following the
  `fiber_context` tsan precedent. Owned ranges (the fiber stack, the PCB) use plain loads.
- **Poisoning.**
  - In safety-checked builds (`std.debug.runtime_safety`), sweep fills each freed slab cell with a fixed poison
    word, following Zig's own `undefined` convention.
  - Large objects are unmapped, which is a natural poison.
  - Under the stress seam (Q4a), freed cells are also quarantined for one cycle.
- **STAT.** The manager serves `ZapStatsCapabilityV1` (ABI §8.8). `heap_byte_count` reads an atomic mirror of
  `live_bytes`, because STAT is read cross-thread by introspection. `Process.heap_bytes()` then becomes evidence of
  reclamation (Z8).
- **`abi_minor = 3`** in both `meta` and `core`, and `gcInit` requires the provider (§5.2).
- **Refusal** never returns into the manager, so there is no non-sweeping state to bound. The heap is intact at
  refusal, and the refusal policy (Q2a) reclaims it wholesale at teardown.

### 5.5 Non-stack roots: inventory and guards

- **Runtime roots for a process** are `[&pcb.raise_record, &pcb.raise_record + 1)`. The struct holds the box's data
  pointer. This is load-bearing at HEAD (T7) and defense in depth once P0-01 CP3 removes allocation from the
  pending window.
- **Runtime roots for the gate-off image** are `ImageRaiseRecord`'s storage. It is also in the globals, but it is
  listed explicitly so the class does not depend on another class.
- **K11, comptime field classification.** A kernel test reflects over `ProcessControlBlock` and `ProcessRecord`
  fields. Each field must appear in a table as either `runtime_root` or `no_heap_reference`, with a one-line
  reason. A new field without a classification fails the build of the test.
- **`tools/runtime_heap_reference_guard_test.zig` (T-G2).** Every `threadlocal var` and every mutable top-level
  `var` in `src/runtime.zig` and `src/runtime/concurrency/*.zig` must be in a reviewed list with the reason it
  cannot reference a process heap. It also checks that `zap_proc_active_arc_context` has exactly the writers of
  §5.3. Precedent: `tools/synthetic_source_guard_test.zig`.
- **Audits recorded in CP5, with evidence, and no code change unless one fails:**
  - mailbox, envelope, custody, timer and signal payloads (§2.1);
  - TLS and socket state (`socket_io.zig:4077-4100`);
  - the receive decoder's native recursion (`runtime.zig:5887-5990`);
  - the absence of packed or unaligned pointer fields in runtime value representations (H3).

### 5.6 Interfaces with other programs

- **P0-04** (coordinates; P0-09 lands first in Lane B):
  - P0-09 delivers `ExecutionContext`, `enterExecution`/`leaveExecution`, the driver publication and the owner-only
    fallback check.
  - P0-04 extends the kinds and seals them. It must reuse this one threadlocal.
  - Both programs edit `scheduler.zig` `runQuantum`/`runBlockingPhase`, so P0-09 CP3 lands before P0-04's runtime
    half.
- **P0-01**: CP2 has landed. P0-09 deletes `blocking_phase_process` and re-bases `currentRaiseRecord()`. P0-01's
  blocking-phase and migration tests (`abi.zig:11191-11345`) must stay green. After P0-01 CP3, the pending window
  has no allocation, and the raise-record root stays as defense in depth.
- **P1-PROG-03a** (`requires`; verified; the ledger edge still reads `open`):
  - `ManagerAdmission` (`process.zig:324-343`) gains `traced: ?TracedAdmission { contract_minor: u16 }`, and
    `current_version` becomes 2.
  - P0-09 builds on 03a's placement of `managerModelSoundOnTarget` inside `createProcessBinding` and then deletes
    the function.
  - 03a's rule stays: a future traced manager that attests RLOC must register the adopted ranges as runtime
    roots before relocation admission.
- **P1-PROG-03b**: it extends `ManagerAdmission` into `ManagerCodegenProfile`. P0-09 changes no codegen (TRACED
  keeps BULK_OR_NEVER codegen), so there is no rework.
- **P0-10**: if its ReceiveArena puts objects that can reference a traced heap outside the manager's heap, it must
  register those ranges as runtime roots.
- **P0-06 / P0-15**: a Term or descriptor representation must keep heap pointers word-aligned and untagged (or
  tagged only within the object) (H2, H3).
- **P0-14** (verified): its fiber geometry (`usable()`, `top()`, the guard at the low end) is the segment. The
  collector never reads the guard.
- **P1-PROG-04**: it coordinates through P0-04.
- **Fork**: no change expected. The clobber-set syntax already exists (fork `lib/std/Io/fiber.zig:29-120`). Fork
  `zir_api.zig:1837-1862` is the input domain of the drift test, as a reference only.

---

## 6. Invariants

| # | Invariant | Enforced by |
|---|---|---|
| I1 | Sweep runs only with `CompleteRootCoverage` for that collection | Type, G2 (16 subsets), G9 guard |
| I2 | The execution stack is the exact published segment of the owning context, and `low <= SP < high` | K1-K3, G3, provider |
| I3 | A traced heap is collected only by its owning execution context | K4, K6, the provider's `refuse` |
| I4 | Registers are spilled into the scanned frame on every admitted architecture | G5, the spill implementation, admission |
| I5 | Image globals and runtime roots are mandatory for every traced heap | G2, R1, K7 |
| I6 | Unsupported tuples and stale traced managers are rejected before user code, with one precise diagnostic | D1-D3, K8, K9, S2, S3 |
| I7 | Driver, runtime, kernel and manager agree on one table | `traced_root_matrix_test.zig` |
| I8 | No thread-local or mutable global holds a process-heap reference; every PCB/record field is classified | T-G2, K11 |
| I9 | Marking completes without recursion or allocation | G8 |
| I10 | A refused collection ends the offending context without sweeping, and its heap is reclaimed exactly once | G1, R3, K12 |
| I11 | Out-of-quantum allocation happens only on the driver or image thread | R3 (Q5a) |
| I12 | Live objects survive and dropped objects are reclaimed (eventual reclamation) | Z suites, Z8, S1 RSS |

---

## 7. Test plan

A **red** compiles against the P0-09 base and fails by assertion, wrong output or abort. A red that cannot
compile at base is recorded as such and written against test-local expectations, as P1-PROG-03a did. Test names
stay fixed when a later checkpoint renames an API.

### 7.1 How GC correctness is proven

| Claim | How | Evidence |
|---|---|---|
| Sweep is unreachable without complete coverage | Type-level proof, plus exhaustive fault injection: the provider is an injected ABI vtable, so tests pass a provider that withholds any subset of classes | G2: the record table is unchanged for each of the 15 incomplete subsets and swept for the complete one. G9: one `sweep(` call site and one `CompleteRootCoverage` constructor. |
| Roots are found where they live | Sole-reference canaries: each object carries a 64-bit pattern and its own address. The sole reference sits in one place: an address-taken local, a frame 1000 deep, a register (inline asm), a one-past-end pointer, a runtime root range or a global. Then 3 or more collections are forced. | The object's record is present and the canary is intact. With poisoning on, a missed root reads the poison word deterministically instead of stale data. |
| Fiber execution, migration and blocking phases | Seeded scheduler (`ZAP_SCHED_SEED`, `ZAP_SCHED_CORES` = 1, 2, 4), a 64-seed sweep, the production pool for the multi-core run, and blocking-phase allocations | Z1-Z9 and K12: no fault and every canary intact. The seed is printed so any failure replays exactly. |
| Collection points are deterministic | The collector is single-threaded per heap and triggers on allocation volume (a fixed 256 KiB threshold). The stress seam (Q4a) collects every n-th allocation, with n in {1, 7, 64}, so collection points move across allocation sites. | The same seed and stride give the same collection sequence. |
| No optimizer hiding | The stress corpus (S4): the whole Zest corpus under `Memory.GC` with the stress seam, in all four optimize modes, gate on and off, on aarch64 and on x86_64 under Rosetta. Freed cells are poisoned and quarantined. | Pass/fail parity with the same corpus under `Memory.ARC` (differential). Any premature free reads poison and fails an assertion or faults. |
| Eventual reclamation | STAT (`Process.heap_bytes()`) and peak RSS | Z8: heap bytes fall below a bound after roots are dropped. S1: the bounded-RSS contract with gate on and off. |
| Admission | Table-driven driver tests over every C.1 triple and both models, plus cross-builds | D1-D3, S2, S3 |

### 7.2 Manager unit reds (`src/memory/gc/manager.zig`, P0-09-TEST-01; `zig build test -Dtest-filter='P0-09'`)

| id | Test | At base | After |
|---|---|---|---|
| G1 | `P0-09 gc: a provider that refuses the execution context ends the collection before any sweep` | RED: no provider input | No record freed; the test provider's `refuse` is observed |
| G2 | `P0-09 gc: every incomplete root-coverage subset leaves the record table untouched` (16 subsets) | RED | Only the full set sweeps |
| G3 | `P0-09 gc: a stack pointer outside the provided segment refuses the collection` | RED | `refuse(.stack_pointer_outside_segment)` |
| G4 | `P0-09 gc: init without a root provider creates no heap` | RED: `gcInit(null)` succeeds | Null |
| G5 | `P0-09 gc: a sole reference held only in a callee-saved FP register survives a collection` (aarch64 `d8`; x86_64 `xmm` variant under Rosetta) | Expected RED on aarch64, unverified; x86_64 is a guard | Survives |
| G6 | `P0-09 gc: a one-past-the-end pointer keeps an exactly-class-sized object alive` | Expected RED | Survives |
| G7 | `P0-09 gc: a sole reference in a provided runtime root range survives` | RED | Survives |
| G8 | `P0-09 gc: mark-stack exhaustion recovers by rescanning marked objects without recursion` (failing worklist allocator, 200k-deep chain, run through the child-process harness) | RED: recursion overflow | Completes; every chain node marked |
| G9 | `tools/gc_sweep_gate_guard_test.zig` (run with `zig test`): one `sweep(` call site, and `CompleteRootCoverage` built only in `RootCoverage.complete` | RED: symbols absent | Green |
| G10 | `P0-09 gc: freed cells are poisoned in safety-checked builds` | RED | Green |
| G11 | `P0-09 gc: STAT reports live bytes that fall after a collection` | RED: no descriptor | Green |

### 7.3 Kernel reds (`zig build test-kernel -Dtest-filter='P0-09'`)

Kernel tests get the real backend through a test-only module import added in `build.zig` (`zap_gc_backend` →
`src/memory/gc/manager.zig`). It is imported only from `concurrency.zig`'s `test {}` block, so the production
kernel object never analyzes it.

| id | Test | At base | After |
|---|---|---|---|
| K1 | `P0-09 execution: a core quantum publishes the running fiber's exact usable segment` | RED: no publication | `[usable.ptr, top())` |
| K2 | `P0-09 execution: a blocking phase publishes the offloaded process's fiber segment on the pool thread` | RED | Same segment, pool thread |
| K3 | `P0-09 execution: the driver thread outside a quantum publishes its OS thread segment and the bootstrap binding` | RED | Published |
| K4 | `P0-09 execution: a foreign thread has no execution context and the provider refuses it` | RED | `refuse(.foreign_execution_context)` |
| K5 | `P0-09 execution: the previous context is restored after a quantum, a blocking phase and a migration` | RED | Restored |
| K6 | `P0-09 roots: the provider refuses a manager context the current execution does not own` | RED | Refused |
| K7 | `P0-09 roots: a process's runtime root ranges cover its raise record` (stash a box, force a collection, take) | RED: box swept | Box intact |
| K8 | `P0-09 admission: a TRACED core below ABI 1.3 never gets a heap and its registration fails` | RED: spawns | Invalid pid; `manager_root_contract_missing` |
| K9 | `P0-09 admission: the kernel's class set for process_fibers equals the canonical table` | RED: absent | Green |
| K10 | `P0-09 raise: currentRaiseRecord resolves through the execution context on a core and on a pool thread` | Guard (P0-01 behavior) | Green after the re-base |
| K11 | `P0-09 classification: every ProcessControlBlock and ProcessRecord field is classified` | RED | Green |
| K12 | `adversarial_stress: GC churn — sole fiber references survive yields, migration, blocking phases and process churn` (P0-09-TEST-02; seeded 1, 2 and 4 cores and the production pool; TSan build where the host supports it) | RED: fault or canary corruption expected | Green over a 64-seed sweep |

### 7.4 Runtime and driver reds (`zig build test -Dtest-filter='P0-09'`)

| id | Test | At base | After |
|---|---|---|---|
| R1 | `P0-09 image roots: the gate-off provider resolves the main-thread segment, the image ranges and the image raise record` | RED | Green |
| R2 | `P0-09 runtime_os: a thread-stack query failure is a typed failure and never a substituted stack pointer` (pure parser, every darwin and linux branch) | RED | Green |
| R3 | `P0-09 allocation: out-of-quantum allocation on a non-driver thread is a kernel invariant fault` (child-process harness; Q5a) | RED: falls back to bootstrap | Fault with the diagnostic |
| R4 | `P0-09 startup: a traced manifest whose stack or global discovery fails stops before user code` | RED | Diagnostic and exit 1 |
| D1 | `P0-09 admission: TRACED is refused for every tuple missing a root class` (all C.1 triples × both models) | RED: freestanding and musl accepted; message names managers | Exact class-based diagnostics |
| D2 | `P0-09 admission: a TRACED manager below ABI 1.3 is refused on the compile path and on the cached-sidecar path` | RED | Refused on both |
| D3 | `P0-09 admission: the native host is evaluated, not skipped` | RED (`driver.zig:554`) | Evaluated |
| D4 | `traced_root_matrix_test.zig: every mirror agrees with tracedRootSupport` | RED | Green |
| D5 | `init_options_abi_test.zig: every ZapInitOptions mirror keeps the v1.0 prefix` | RED: absent | Green |

### 7.5 Zest suites (new)

**`test/gc_root_coverage_test.zap`** (`GcRootCoverageTest`). Gate-agnostic, with no Process operations. The runner
executes it under `-Dmemory=Memory.GC` with gate on (the root process runs on a fiber) and gate off. It also runs
under `Memory.ARC` as the negative control. `GcRootCoverageTest.churn/1` allocates 1 MiB of garbage, which forces
at least 3 collections.

| id | Case | At base (gate on / off) |
|---|---|---|
| C1 | A sole reference in a `main`-frame local survives churn | RED (fault or wrong value) / guard |
| C2 | A sole reference 1000 frames up a non-tail recursion survives | RED / guard |
| C3 | A list traversed while the loop body allocates keeps its buffer alive (derived pointers) | RED / guard, possibly RED (H1) |
| C4 | A binary or string slice whose base is dropped keeps its bytes alive (interior) | RED / guard |
| C5 | A closure environment held only through a `Callable` survives | RED / guard |
| C6 | A map rebuilt across collections keeps every value | RED / guard |

**`test/concurrency/gc_process_roots_test.zap`** (`Concurrency.GcProcessRootsTest`). ARC manifest, `Memory.GC`
children, gate on. Each child verifies its canaries and sends a verdict to the parent; the parent asserts the
verdict and a normal DOWN. The runner repeats it with `ZAP_SCHED_SEED` (a 64-seed sweep) and cores 1, 2 and 4.

| id | Case | At base |
|---|---|---|
| Z1 | A GC child's sole entry-frame reference survives three forced collections | RED |
| Z2 | A GC child's reference 1000 frames deep survives | RED |
| Z3 | A GC child's reference survives receive yields and core migration | RED |
| Z4 | A GC child that allocates and collects inside `Process.blocking` keeps its caller-frame reference | RED |
| Z5 | A message adopted into a GC heap survives collections while held only in a local | RED |
| Z6 | A hibernated GC child keeps its references across wake and collection | RED |
| Z7 | A GC child spawned by a GC child collects on its own fiber (T2) | RED |
| Z8 | A GC child's `Process.heap_bytes()` falls below 512 KiB after it drops 4 MiB of references | RED: reports 0 |
| Z9 | Fifty GC children churn concurrently and each verifies its own canaries | RED |

**`test/concurrency/gc_socket_peer_test.zap`** (interop peer). A program-defined TCP peer streams 8 MiB into a GC
child. The child parses the data into Maps and Lists, holds the results across collections and echoes digests. The
negative control is an ARC child with the same protocol. It lives in its own file so that a network-capability or
compile failure cannot hide Z1-Z9. At base: RED.

### 7.6 Script fixtures (runner `script_fixtures/run_gc_root_proof.sh`; `run_custom_manager_proof.sh` is P0-09-TEST-03)

Agents run these; none goes through `zig build zir-test`. Each cell deletes `~/.cache/zap/scripts` first.

| id | Cell | At base | After |
|---|---|---|---|
| S1 | `gc_live_graph_stress.zap` and `gc_bounded_rss_loop.zap` with gate on and gate off explicitly, in four optimize modes; the RSS contract holds | RED (gate on; exact shape from SP-1) / green | Green, bounded RSS |
| S2 | Build `-Dmemory=Memory.GC` for x86_64 and aarch64 `freestanding`, `windows-gnu`, `windows-msvc` and `wasm32-wasi`. Also a per-spawn `Memory.GC` site under `-Dtarget=wasm32-wasi` and `windows-gnu`. | RED: freestanding accepted; the per-spawn site compiles; messages name managers | One located, class-based diagnostic; exit 1 |
| S3 | A stale TRACED manager at core ABI 1.0 (`script_fixtures/gc_root_proof/src/custom/legacy_traced/manager.zig`, a bump allocator that never collects), as manifest and per spawn | RED: accepted | Rejected at build (manifest) and at the spawn site |
| S4 | Stress corpus: `zap test -Dmemory=Memory.GC` over the per-suite recipe with `ZAP_GC_STRESS=1`, `7` and `64` (Q4a), gate on and off, four modes | Not runnable at base (no seam) | Parity with ARC |
| S5 | Daemon-incremental: an edit adds and then removes a per-spawn `Memory.GC` site in a project targeting `wasm32-wasi` | RED: accepted | Rejected, then accepted again |
| S6 | Linux cross-builds (x86_64 and aarch64, gnu and musl) of S1's programs link and are admitted (SP-5 decides the ELF provider) | Record | Admitted and linked |

`run_custom_manager_proof.sh` itself changes:
- its GC cells name the gate explicitly;
- the stale "942/0" comments are refreshed;
- it calls `run_gc_root_proof.sh`.

### 7.7 Existing gates that must stay green

- `zig build test` and `zig build test-kernel`, including P0-01's raise-record tests and P0-14's fiber gates.
- `test/concurrency/relocation_domain_test.zap` (Z3 ARC→GC; it now collects legitimately), `two_manager_proof`,
  `per_process_refcount_dispatch`, `blocking`, `hibernate`, `process_raise` and `process_fault`.
- `run_custom_manager_proof.sh` and `run_target_capability_matrix.sh`.
- The 166-suite regression, using the per-suite base-versus-change recipe.
- `tools/*_guard_test.zig`.
- The full sequential `zig build test` (P0-09-TEST-FULL), which only the user runs. Agents record it as owed.

### 7.8 Matrix cells, with omission reasons

- **Optimize:**
  - all four modes for §7.5, §7.6 and S4;
  - Debug and ReleaseFast for §7.2-§7.4 (`test-kernel` runs both).
- **Targets:**
  - native aarch64-macos: every cell;
  - x86_64-macos under Rosetta 2: §7.5, S1, S4 (reduced to 30 suites), and G5's x86 variant. If Rosetta is absent
    (SP-6), these become build-only, with a reviewed reason;
  - linux x86_64 and aarch64, gnu and musl: build, admission, R2's pure parsers, and S6. Running them is omitted:
    no Linux host is available to this lane (reviewed);
  - windows, wasi and freestanding: rejection only (S2). These are `all_affected_supported_targets`.
- **Managers:**
  - `Memory.GC` as the manifest manager and per spawn, under an ARC manifest and under a GC manifest (GC parent and
    GC children);
  - `Memory.ARC` as the negative control for every Zest suite;
  - the stale traced manager (S3).
- **Concurrency gate:**
  - on: the primary;
  - off: the negative control for the fiber cells, and the primary for R1, C1-C6 and S1.
- **Cache states:**
  - cold_direct and warm_direct for S1-S3. Warm catches a stale script binary, because the script cache is not
    keyed on the compiler;
  - snapshot_hit: one cell. A snapshot built by the base compiler with GC under gate on must not be served (the
    compiler identity is in the key);
  - daemon_incremental: S5;
  - omitted elsewhere: P0-09 adds no cache key, and admission runs on every resolve (`driver.zig:456`, `478`,
    `504`).
- **Scheduler shapes:** single core (seeded, 1 core); multi-core (seeded 2 and 4 cores, and the production pool).
- **Sanitizers:**
  - `guarded_or_asan`: poisoning plus stress-seam quarantine. Zig 0.16 has no ASan for Zap binaries; a reviewed
    reason records this;
  - TSan: K12 multi-core, with the global walk annotated;
  - production control: ReleaseFast with no seam.
- **Fault injection:**
  - every provider class (G2), every refusal reason (G1, G3, K4, K6), every pthread branch (R2), worklist OOM (G8),
    the existing record-table OOM path, and startup discovery failure (R4);
  - normal control: every provider succeeds.
- **Interop peer:** the program-defined socket peer, with the ARC child as the negative control.

---

## 8. Checkpoints

| CP | Days | Content | Files | Spine | Lane |
|---|---|---|---|---|---|
| CP0 (prerequisites, not P0-09 days) | — | Reconcile the ledger: the P1-PROG-03a edge to verified; scope paths; base commits (the recorded `c9ce82ac`/`59fce2f5` are stale); the drifted anchors. Capture W0-MM-CODESIZE and finish W0-RUNTIME-CONCURRENCY (`run-baseline.sh` is pending). User answers to Q1-Q7. P0-01 CP2 has landed. | ledger | no | C |
| CP1a Spike | 2 | SP-1 to SP-6 (§4.3); decision record | `tmp/analysis/p0-09-spike/**` only | no | B (SP-1 to SP-3), C (SP-4 to SP-6) |
| CP1b Reds | 2.5 | G1-G11, K1-K12, R1-R4, D1-D5, C1-C6, Z1-Z9, the socket-peer suite, S1-S6, the T-G2 guard. Base red counts recorded. Also the `bench/gc-roots/` harness (§10), so the base can be measured with the same code. | `src/memory/gc/manager.zig` (tests), `src/runtime/concurrency/{abi,scheduler,process,adversarial_stress,concurrency}.zig` (tests), `src/runtime/concurrency/gc_root_stress.zig` (new), `build.zig` (kernel-test import), `src/runtime.zig` and `src/runtime_os/posix.zig` (tests), `src/memory/driver.zig` (tests), `src/memory/{traced_root_matrix,init_options_abi}_test.zig` (new), `tools/{gc_sweep_gate,runtime_heap_reference}_guard_test.zig`, `test/gc_root_coverage_test.zap`, `test/concurrency/{gc_process_roots,gc_socket_peer}_test.zap`, `script_fixtures/run_gc_root_proof.sh`, `script_fixtures/gc_root_proof/**`, `bench/gc-roots/**` | no | B (unit, kernel, runtime), C (Zest, fixtures, guards, bench) |
| CP2 Admission | 2.5 | The canonical table; `admitManagerSelection` replaces `enforceManagerTargetSupport`; `gate_target_support` deleted; `execution_model` in `ResolveOptions` and on every `main.zig` path; the runtime_os caps fields; kernel `createProcessBinding` and `zap_proc_register_manager` admission; `managerModelSoundOnTarget` deleted; runtime startup check; the located spawn-site message; the drift test. Under Q1(a), the `process_fibers` execution-stack entry is false until CP3, so TRACED under gate on is rejected. Greens: D1-D4, K8, K9, S2, S3, S5. | `src/memory/abi.zig`, `src/memory/driver.zig`, `src/main.zig`, `src/runtime_os/{posix,windows,wasi}.zig`, `src/runtime/concurrency/abi.zig`, `src/runtime.zig`, `src/monomorphize.zig` (Lane A micro-commit), `src/concurrency_driver.zig` (mirror export only) | **yes** (monomorphize micro-commit only) | B (+A micro-commit) |
| CP3 Provider ABI and execution publication | 3.5 | `ZapInitOptions` 1.3 and `ZapRootProviderV1`/`ZapRootSetV1` (canonical and three mirrors); `ExecutionContext` with `enterExecution`/`leaveExecution`; `runQuantum`/`runBlockingPhase`; `blocking_phase_process` deleted and `currentRaiseRecord` re-based; `zap_proc_execution_roots`, `zap_proc_install_root_provider`, `zap_proc_publish_driver_execution`; the runtime `RootProvider` and `ImageExecution`; the startup ordering; the seam's `threadStackSegment`/`imageWritableRanges`; both init sites pass options; the table's fiber entry becomes true. Greens: K1-K7, K10, R1, R2, R4, D5. | `src/memory/abi.zig`, `src/runtime.zig`, `src/runtime_os/{posix,windows,wasi}.zig`, `src/runtime/concurrency/{process,scheduler,abi}.zig`, `docs/memory-manager-abi.md` §4.1 and §4.8 (new) | no | B |
| CP4 Collector proof | 3 | §5.4 in full: the spill; provider consumption; coverage, proof and sweep; inclusive end; overflow recovery; shared loads; poisoning; STAT; `abi_minor` 2; deletions. Greens: G1-G11, C1-C6, Z1-Z9, the socket peer, S1, K12. | `src/memory/gc/manager.zig`, `lib/memory/gc.zap` (`@doc` roots section) | no | B |
| CP5 Non-stack roots, guards, owner-only contexts | 1.5 | K11 field classification; T-G2; the `currentManagerContext` discipline (Q5a); CP5 audits recorded with evidence. Greens: K11, T-G2, R3. | `src/runtime/concurrency/{process,scheduler}.zig` (tests), `src/runtime.zig`, `tools/runtime_heap_reference_guard_test.zig` | no | B (+C guard) |
| CP6 Stress seam and matrix | 3 | The Q4 seam through `ZapInitOptions`; S4 over the per-suite recipe; seed sweeps; Rosetta cells; cross-builds (S6); cache cells; `run_custom_manager_proof.sh` refresh | `src/runtime.zig` (seam read), `src/memory/gc/manager.zig` (stride and quarantine), `script_fixtures/**`, evidence | no | B + C |
| CP7 Docs, performance, critic | 3 | ABI §4.1, §4.7 (owner-only), §4.8, §10.5, §10.6 (TRACED row), Appendix C.1 (traced column); `lib/memory/gc.zap`, `lib/process.zap` (spawn-site rejection), `docs/guides/concurrency.md:775`; paired performance (§10); the three-lens critic (security; correctness, ownership and failure atomicity; performance and compile time) | docs, `lib/*.zap`, evidence, ledger | no | C (+all for fixes) |

- **Total:** CP1a-CP7 is 21 days, plus about 3.5 days absorbing checkpoint defects, so about 24.5 days.
  - The scoping estimate is 10-20 days before its growth factor, or 11.5-27 after.
  - The GC manager had two unit tests, so latent collector bugs are likely to surface in CP4 and CP6.
- **Precise fallback (Q7b/c):** not in the total. B adds 5-10 days and C adds 15-30 days, both in the Lane A spine.
- **Order inside Lane B:** P0-09 sits where the lane plan puts it, after the P0-01 runtime half and before the
  P0-15 carrier, P0-10 and P0-04's runtime half. CP3 must land before P0-04 touches `runQuantum` and
  `runBlockingPhase`.
- **Collisions:**
  - `abi.zig` `createProcessBinding` is shared with P0-02, P0-10 and 03b;
  - `runtime.zig` startup and the receive paths are shared with P0-10 and P0-02;
  - `process.zig` is shared with P0-04;
  - CP2 needs one Lane A micro-commit, scheduled into Lane A's queue between its commit sets.
- **Rebase rule:** only CP2 touches the spine, so it needs full re-verification on rebase. Every other set is a
  disjoint lane and needs a focused re-run (`parallel_landing_rule`).

---

## 9. Open questions for the user

1. **When does the interim fail-closed admission land?**
   - (a) In CP2, before the providers exist. The table truthfully reports that `process_fibers` has no
     execution-stack provider, so `Memory.GC` under concurrency is rejected at build, manifest and per spawn, for
     the roughly 1.5 weeks between CP2 and CP4. `relocation_domain_test` Z3 and the gate-on GC proof cells are
     recorded as expected rejections for those checkpoints. No code is temporary: only that one table entry's
     value changes, in the commit that lands its provider **[recommended: closes a remote DoS/UAF in the default
     configuration first, as J767-J769 ask]**.
   - (b) Order CP3 and CP4 before CP2, so no supported configuration is ever rejected. The defect stays live on the
     campaign tip until CP4.
2. **What happens when a collection is refused** (a foreign execution context, an SP outside its segment, or a
   missing class)? In every case the heap is left unswept.
   - (a) The provider's `refuse` ends the offending process through P0-01's classified-fault terminus with reason
     `:gc_roots_unavailable`, and its heap is reclaimed wholesale at teardown. A root process, the gate-off image,
     an off-core blocking phase and a foreign thread end the image with status 1 **[recommended]**.
   - (b) Always a whole-image kernel invariant fault.
   - (c) A non-sweeping mode with a heap cap, ending in a typed OOM. This keeps an unsound context running.
3. **Do per-process heaps scan the image globals?**
   - (a) Yes, in every collection. This is the audit's "mandatory global roots" invariant. It costs one pass over
     data and bss per pause (SP-4 sizes it), using monotonic loads and TSan annotations **[recommended]**.
   - (b) No. An isolation invariant replaces it: no image global holds a process-heap reference, enforced by T-G2
     plus a safety-mode cross-scan that faults on any hit. It is cheaper, but release builds trust a review-level
     guarantee.
4. **How do stress cells force collections end to end?**
   - (a) A runtime test seam, `ZAP_GC_STRESS=<n>`: collect every n-th allocation, and quarantine and poison freed
     cells. It is read once by the runtime and passed through `ZapInitOptions.stress_collection_stride`, following
     the `ZAP_SCHED_SEED` precedent. It changes when collections happen, never what they keep **[recommended]**.
   - (b) A Zap-declared `Memory.GC` collection policy in the manifest (GOGC-like public tuning). It needs a
     manifest-to-`ZapInitOptions` configuration channel, which is scope growth.
   - (c) No seam: collections forced by allocation volume only. This is weak, because most allocation sites never
     collect.
5. **How strictly are manager contexts owner-only?**
   - (a) For every manager: an out-of-quantum allocation on a thread that is not the driver is a kernel invariant
     fault. CP1b's R3 and an instrumented concurrency-suite run show first whether anything does this today **[recommended]**.
   - (b) Only for traced heaps.
   - (c) Leave it to P0-04, and accept T8 for GC until then.
6. **What happens when the main thread's stack bounds cannot be discovered at startup** (Linux
   `pthread_getattr_np` reads `/proc/self/maps`)?
   - (a) A GC image stops before user code with a precise diagnostic **[recommended]**.
   - (b) Derive the main-thread bound from the initial process stack (argv/auxv) when `/proc` is unavailable. This
     is a second code path that needs its own proof.
7. **What if the spike finds an optimizer shape that hides the sole reference from a conservative scan, and the
   inclusive end and the spill cannot close it?**
   - (a) Stop and return to you with the evidence before any spine or fork work **[recommended]**.
   - (b) Pre-authorize keep-alive barriers emitted in ZIR at derived-pointer sites (Lane A, +5-10 days).
   - (c) Pre-authorize precise shadow-stack roots (Lane A plus runtime, +15-30 days).

---

## 10. Performance plan

Baselines and rules:
- W0-RUNTIME-CONCURRENCY is `captured_partial`: `bench/concurrency-kernel` and `concurrency-copy` were captured at
  `5cf3ec87`, and `run-baseline.sh` is pending.
- W0-MM-CODESIZE and W0-COMPILE-GENERATIONS are `pending`. Lane C captures them in CP0.
- Every comparison is paired and interleaved, with at least 5 samples per side, the same host and load class (the
  host-load note in the W0 record applies), and the same toolchain digests.
- At HEAD a gate-on GC heap is unsound, so **no gate-on GC baseline exists**. Gate-on results are reported as
  absolute values against the gate-off after-state, with a reviewed omission recorded for the missing base.

| Metric (ledger id) | Measured on | Baseline | Expectation |
|---|---|---|---|
| `gc_pause_ns` | The new `bench/gc-roots/` harness (committed in CP1b so the base can run it): a Zig benchmark linking the GC backend with a synthetic provider. Live heap 0, 1 and 16 MiB; stack span 1, 64 and 512 KiB; global bytes from SP-4. Also end-to-end pause counts from `gc_live_graph_stress.zap`. | The base commit, gate off | Gate off within +5% (spill, inclusive-end lookup, monotonic loads). Gate on reported absolute, with the global-scan share broken out (it feeds Q3). |
| `allocation_throughput_per_s` | A `gc_bounded_rss_loop.zap`-style program, 8M allocations, ReleaseFast and ReleaseSmall | The base commit, gate off | Within noise: the allocation path and the collection frequency are unchanged |
| `max_rss_bytes` | The same programs under `/usr/bin/time -l` | The base commit, gate off; the RSS contract of `run_custom_manager_proof.sh` | Within noise; the stress seam is off |
| `artifact_size_bytes` | `bench/mm-codesize/e4_mm_codesize.zap` under GC and ARC (negative control) in Debug, ReleaseFast and ReleaseSmall | W0-MM-CODESIZE | ±2 KiB: the provider and the seam functions are added; the pthread externs and the format walks leave the manager |
| `spawn_latency_ns` (supporting) | `bench/concurrency-kernel` spawn rows | W0-RUNTIME-CONCURRENCY | Within noise: options construction and one `abi_minor` compare per spawn |
| Quantum switch and `blocking_offload` round trip (supporting) | `bench/concurrency-kernel` yield and blocking rows | W0-RUNTIME-CONCURRENCY | Within noise: `enterExecution` adds 2-3 TLS stores per quantum and per blocking phase. A regression beyond noise needs reviewer acceptance. |
| `message_latency_ns` (control) | `bench/concurrency-copy` | W0-RUNTIME-CONCURRENCY | Unchanged |
| Compile time (`compile_wall_ns`) | A cold_direct and warm_direct build of `hello` and one GC project | W0-COMPILE-GENERATIONS | Within noise: admission is O(1) per resolve |

---

## 11. Findings recorded, not fixed here (or owned elsewhere)

- **F1.** The current driver diagnostic hardcodes the stdlib manager names (`driver.zig:566`, `581`). CP2 replaces
  that message, so this is fixed in scope.
- **F2.** ABI §4.7 says every manager must be thread-safe, and `Memory.GC` is not. CP7 rewrites §4.7 to
  owner-only contexts, enforced by Q5.
- **F3.** `lib/memory/gc.zap:56-62` and `docs/guides/concurrency.md:775` describe init-time stack capture and
  per-process GC as sound. CP4 and CP7 rewrite them.
- **F4.** `run_custom_manager_proof.sh` cites a stale "942/0" corpus. CP6 refreshes it.
- **F5.** A Blob-backed String held by a collected GC object keeps its blob reference until the process exits
  (BULK semantics for ledger entries). A long-lived GC process can grow its blob footprint without bound. This is
  not memory-unsafe. Owner: the blob tier or P0-02.
- **F6.** The GC record table and worklist grow through `page_allocator` (one mmap per resize). This is a
  performance issue only.
- **F7.** Ledger reconciliation (CP0):
  - the P1-PROG-03a edge state (`open` → satisfied);
  - `scope.zap_paths` gains `src/runtime/concurrency/process.zig`, `src/runtime_os/{posix,windows,wasi}.zig`,
    `src/monomorphize.zig` (micro), `build.zig`, `src/concurrency_driver.zig`, `lib/process.zap`,
    `docs/memory-manager-abi.md`, `docs/guides/concurrency.md`, the new test and guard files, and
    `bench/gc-roots/`;
  - `fork_paths` stays reference-only;
  - the stale base commits;
  - the drifted anchors (the current lines are in §1).
- **F8.** `e8_fiber_scan.zig` duplicates `findOwningRecord` on purpose: it is a self-contained experiment. No
  action.
- **F9.** `managerModelSoundOnTarget` can never reject anything, because the kernel is only built for targets
  where it returns true. CP2 deletes it.
- **F10.** Every existing GC script proof runs through `zap run`, so it silently became a gate-on proof when
  concurrency defaulted on. CP6 names the gate in every cell.
