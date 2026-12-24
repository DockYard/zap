# P0-05 spec: witness-based protocol coherence and existential dispatch

Design only: no code, ledger or test changes were made, and no build was run.
Anchors are at Zap HEAD `20417270` (branch `security/remediation-wave-4-p0-07-pattern-identity`) and fork HEAD
`c412090437` (branch `security/remediation-wave-4-p0-07-zir-inspection`). P0-07 still owns the spine, and its remaining
work (CS-55 follow-up, R4-F4) will move line numbers in `src/hir.zig`, `src/ir.zig` and `src/types.zig`. Every anchor
below therefore also names its function.

Inputs read:
- ledger record P0-05 in full (audit refs, dependencies, scope and `scope_expansion_note_2026_11_27`, tests, matrix,
  performance, restart). It has no `assigned_findings` and no `repro_cases`. Also read: P1-02-A (`claim_scope`,
  `residual_work` RESIDUAL-01..03, `recritic_2026_11_27` RESIDUAL-04..07, `residuals_progress_2026_11_27`), P0-15 (scope,
  edges, RECON-F06), CD-16, CD-20, `pending_user_decisions` (DEC-P0-05-ORPHAN-RULE, DEC-P0-05-TARGET-METHOD-ACCESS,
  DEC-P0-05-PRIVATE-IMPL-VISIBILITY, DEC-P1-02-A-SHORT-NAME), `parallel_landing_rule`, `performance_baselines` and
  `canonical_commands`;
- audit program P0-05 (`portfolio-p0-p1.jsonl`: correct_fix_order, nonnegotiable_invariants, definition_of_done) and the
  first verdicts of V142, V147, V150, V157, V458, V459, V484, V485 and V495 (`final-confirmed-candidates.jsonl`) in
  `tmp/analysis/security-audit-2026-07-29/`;
- `docs/security-remediation/roadmap.md` (Wave 4, parallelism rules), `tmp/analysis/campaign-scoping-2026-11-26/report.md`
  (P0-05, P0-15, lane plan, cross-program risks), `docs/CORE_LANGUAGE_DESIGN.md` ("Coherence Matters"),
  `docs/first-class-closures-plan.md`;
- `tmp/lane-handoff/lane-b-p1prog03a-spec.md` and `tmp/lane-handoff/p0-06-spec.md` (structure and matrix conventions);
- the code cited below, in Zap and in the fork, plus `lib/**/*.zap` and `test/**/*.zap` (inventories in §4.15).

Terms used below:
- A **protocol instance** is a protocol applied to exact type arguments: `Error`, `Enumerable(i64)`,
  `Callable({String}, Bool)`. For a bare protocol the argument list is empty.
- An **impl header** is what an `impl` declares about itself: the protocol, the protocol's type arguments, the target
  type, and the impl's type variables. `impl Enumerable(member) for List(member)` has protocol `Enumerable`, arguments
  `[member]`, target `List(member)` and variables `{member}`.
- The **head** of a target is its outermost type constructor: a declared struct, union or opaque, or a native kind
  (`List`, `Map`, `String`, `Range`, the integer family, the float family, `Bool`, `Atom`, `Tuple`, `Function`).
- A **witness** is the evidence that one value's type satisfies one protocol instance: the selected `ImplId`, the
  substitution of that impl's variables, and, per protocol method, the impl's function family.
- An **existential** (or **box**) is a value of a protocol-instance type at runtime: a `zap_runtime.ProtocolBox`
  `{data_ptr, vtable}` (`src/runtime.zig:1366-1394`).
- **Static dispatch** is a protocol call whose impl is chosen at compile time. **Existential dispatch** goes through the box
  vtable.

---

## 1. Current state

### 1.1 How a protocol call works today

| Stage | What happens | Where |
|---|---|---|
| Parse | `impl P(args) for T(v1..vn) { fns }`. The target is a `StructName` plus bare variable names. The protocol arguments are full type expressions. A top-level `impl` without `pub` is `priv_impl_decl`. | `src/parser.zig:1530-1650`, `:590`, `:705`; `src/ast.zig:447-462` |
| Desugar | Generates `impl Error for X` for every `pub error X`, and `impl Callable({A..}, R) for __closure_N` for every escaping capturing closure. | `src/desugar.zig:574-586`, `:2521-2530` |
| Collect | `collectImpl` creates the impl scope, collects its functions, and **appends** an `ImplEntry {protocol_name, target_type, scope_id, decl, is_private}`. There is no duplicate, overlap, package or visibility check, and no id. | `src/collector.zig:1060-1079`; `src/scope.zig:690-696` |
| Conformance | `validateImplConformance` checks that the protocol exists by name, and that each required method name exists with the arity of its **first clause**. Parameter types, results, ownership and effects are never compared. | `src/collector.zig:1081-1132` |
| Namespace splice | `registerImplFunctionsInTargetScopes` copies every impl family into the **target struct's** scope, keeping the first one when a name and arity already exist. | `src/collector.zig:1296-1310` |
| Type check | `resolveProtocolDispatch` maps the first argument's type to a struct name through `typeToStructName` (base names only, a hardcoded table for primitives). It takes the first impl whose protocol and target names match, and returns the **target name**, not an impl. | `src/types.zig:3669-3714`, `:1043-1068` |
| Existential call | Infers the non-receiver arguments but never checks them. Binds the protocol formals into `type_var_scope` without restoring them. | `src/types.zig:12092-12148`, `:12357-12371` |
| Type relations | `typeEquals` and `unify` accept **any** type against a `protocol_constraint` ("verification deferred to monomorphization"). `callMatchCostWithSubs` accepts two existentials when only `protocol_name` matches. | `src/types.zig:1128`, `:1857`, `:5179-5183` |
| HIR | Splices every impl's function groups onto the target struct (`Integer.+`). Rewrites `Protocol.method(x)` and operators to `Target.method(x)` by re-running a name-based impl search (`hasImpl`, `hasImplByText`, `protocolDispatchStruct`). Builds one `ImplInfo` per graph impl in **every** per-struct pass. | `src/hir.zig:5611-5700`, `:7605-7660`, `:11025-11039`, `:11244-11254` |
| Monomorphize | `isProtocolCall` and `resolveProtocolDispatch` rescan `program.impls` comparing `typeToStructName` strings (`List(i64)` and `List(String)` look identical). `bindProtocolTypeArgsFromImpl` discards failed unifications. Boxed instantiation forces **every** compatible impl. | `src/monomorphize.zig:989-1146`, `:1151-1478`, `:2795-2816` (ignored results at `:1125`, `:1145`) |
| IR types | `ZigType.protocol_box` carries a string: the bare name, or a mangled instantiation name from `typeIdMangledName`. | `src/ir.zig:3817`, `:22945-22972` |
| IR boxing | `maybeBoxAsProtocol` passes a box of a *different* family through unchanged ("Sema rejects at the type level"). It cannot: every box is the same Zig type. | `src/ir.zig:19656-19724` |
| Vtables | One instance per `ImplEntry`, named `"{P}VTable_for_{T}"` with `_`-joined names. Slots point at `"{T}__{method}__{arity}"`, the target namespace's function, not the impl's. Construction-site lookup is first-match. | `src/ir.zig:17044-17095`, `:17126+`, `:17718-17770`, `:22073-22089` |
| Emission | Typed ZIR modules per vtable family and per instance. Adapters call `TargetMod.<method>__<arity>`. The dispatcher casts `box.vtable` to the expected vtable type with no check. | `src/zir_builder.zig:3185-3219`, `:3228-3310`, `:3363-3372`, `:3839-3895` |
| Runtime | `ProtocolBoxVTableHeader` is three function pointers (`retain`, `drop`, `clone`), with no family, instance, ABI or slot identity. | `src/runtime.zig:1896-1924` |
| Fork | `addStructImpl` uses `root_mod.deps.put`, which silently replaces, and swallows dependency-sharing errors. `addZirToStructImpl` replaces a module's current ZIR. | fork `src/zir_api.zig:2765-2800`, `:3634-3720` (replacement at `:3710-3713`) |

### 1.2 Every impl or protocol selection site at HEAD

Every row is a name- or order-based answer to "which impl?" or "is T a P?". Every row is deleted or rerouted to the one
matcher (§4.5).

| File | Sites | What they compare |
|---|---|---|
| `src/scope.zig` | `findProtocol` `:1751`, `findImpl` `:1759`, `findImplsForProtocol` `:1768`, `findImplByScope` `:1622` | StructName parts; first match |
| `src/collector.zig` | `validateImplConformance` `:1081`, `refreshImplDeclaration` `:1226`, `registerImplFunctionsInTargetScopes` `:1296` | names; first wins |
| `src/types.zig` | `implTargetForProtocolArgument` `:3697`, `implTargetForProtocolId` `:3706`, current-impl search `:4628`, `findImplByScope` `:9629`, `closureStructCallableConstraint` `:12214` | `typeToStructName` + names; `"Callable"` text |
| `src/hir.zig` | impl splice `:5616`, `ImplInfo` build `:5677`, raises-key search `:9435`, `redirectClosureStructToCallable` `:10956`, `hasImpl` `:11025`, `hasImplByText` `:11033`, `isProtocolName`, `protocolDispatchStruct` `:11244`, operator dispatch `:7620` | names; `"Callable"`, `"Arithmetic"`, `"Comparator"` text |
| `src/monomorphize.zig` | `isProtocolCall` `:989`, `resolveProtocolDispatch` `:998`, `typeImplementsProtocol` `:1023`, `bindProtocolTypeArgsFromImpl` `:1089`, `forceBoxedImplSpecializationsForInstantiation` `:1212`, `forceBoxedImplForUnderdeterminedTarget` `:1300-1315`, `inferEmptyListProtocolReceiverType` `:1840` | `typeToStructName` strings |
| `src/ir.zig` | `collectParametricVTableInstantiations` `:16597`, `computeCallableInstantiationRaises` `:16888`, `populateProtocolVTables` `:17044`, `:17126`, `findProtocolMethodSlotForReceiver` `:18064`, `maybeBoxAsProtocol` (`findImpl`) `:19795`, `baseProtocolName` `:20170`, `findProtocolImplVTable` `:22073` | strings, longest-prefix decode, `namesEqlDotSanitized` (`Foo.Bar` equals `Foo_Bar`) |
| `src/zir_builder.zig` | `implMethodReceiverConventionIsOwned` `:3340`, `emitVTableImplMethodRef` `:3363` | `moduleNamesMatchIgnoringDots`, `"<method>__<arity>"` |
| `src/compiler.zig` | staged impl desugar `:6535`, `findUndesugaredMacroFormInGraphImpls` `:6703`, `updateImplDeclsInProgram` `:7058-7072`, per-pass `ImplInfo` merges `:6899`, `:7162`, closure-impl filter by `"__closure_"` prefix `:7025` | names; prefixes |
| `src/builder.zig` | `resolveMemoryManagerBackendFromSourceGraph` `:2076` | `"Memory.Manager"` text |
| `src/macro_eval.zig` | `sourceGraphImplsIntrinsic` `:4757` | raw `graph.impls` |

### 1.3 The fork

- `addStructImpl` (fork `src/zir_api.zig:2765`) creates a module and calls `ctx.root_mod.deps.put(ar, name, mod)`
  (`:2791`). A second registration of the same name silently replaces the first. Dependency sharing (`:2795-2801`)
  swallows errors with `catch {}`.
- `addZirToStructImpl` (`:3634`) registers on first use. When the module already has ZIR it frees that ZIR and installs
  the new one (`:3710-3713`). A second injection under one name is therefore last-writer-wins.
- The incremental path is legitimate and must survive: `zir_compilation_prepare_update` moves the current ZIR to
  `file.prev_zir` and leaves `file.zir == null`, and the next injection fills it (`:1270-1320`, `:1440-1520`).

---

## 2. Threat model (safe Zap source and lower-trust dependencies)

Assumptions:
- The attacker writes safe Zap: application code, a macro, or a **dependency package** in the same build. A dependency
  must not be able to change which body runs for code it does not own.
- Native code (`runtime.zig`, the fork) is trusted.
- "Verified" means reproduced by the audit at Zap `c9ce82ac`. "Status at HEAD" is inferred from code read at `20417270`.
  CP1a reds settle every inferred row.

| # | What happens | Evidence | Severity | Reachability |
|---|---|---|---|---|
| T1 | **Overlap or duplicate impls split dispatch.** Two impls whose headers overlap are both accepted. Direct calls take the first name match; boxed instantiation forces every compatible impl; the construction site takes the first emitted vtable. Dependency order decides what runs. | **Verified (V142, V458):** with dependencies `[default_policy, override_policy]`, `AccessPolicy.allowed` on one `Credential(i64)` printed `direct: deny`, `boxed: allow`; reversing the order reversed both. Code: `collector.zig:1060-1079`, `types.zig:3697-3714`, `monomorphize.zig:1212-1267`, `ir.zig:17044-17095`, `:22073-22089`. | **High** (policy bypass) | Any build with a dependency |
| T2 | **Foreign and private dependency impls take over.** `ImplEntry` has no package. `is_private` is read only by reflection (`macro_eval.zig:4758`). Duplicate synthetic vtable modules are last-writer in the fork. | **Verified (V147, V459):** a dependency that owned neither `Marker` nor `Victim` added a bare private duplicate impl; the app's existential call changed from 111 to 7331, and the build exited 0. Code: `scope.zig:690-696`, `discovery.zig:961-995` (privacy only for structs), fork `zir_api.zig:3710-3713`. | **High** | Any dependency |
| T3 | **Namespace flattening runs the wrong body.** Impl methods are spliced into the target's namespace, first wins. `Protocol.method` and operators are rewritten to `Target.method`. Vtable slots and adapters name `Target.<method>__<arity>`, which may be an inherent method or another protocol's impl. | **Verified (V150):** protocols A and B both had `choose/1` for one target, and `A.choose(t)` returned B's 42; `Target.choose` (inherent, 11) ran a protocol body (22). Code: `collector.zig:1296-1310`, `hir.zig:5611-5656`, `:7605-7660`, `:11244-11254`, `ir.zig:17736-17741`, `zir_builder.zig:3363-3372`. **Status at HEAD (inferred):** when both same-symbol functions reach emission, P1-02-A's barrier (`zir_builder.zig:6446-6466`) now fails with an unlocated internal `DuplicateNativeSymbol`. When one is dead, the protocol call still runs the inherent body: `Integer`, `Float`, `Atom` and `Bool` each have an inherent `to_string/1` and a `Stringable` `to_string/1`, and `Stringable.to_string(n)` resolves to the inherent family. | **High** (silent wrong body); Medium where the barrier turns it into a compile failure | Any target with two protocols, or an inherent method, sharing a method name |
| T4 | **Unchecked conformance: ownership and ABI mismatch.** Only the name and the first clause's arity are checked. Dispatch argument modes come from the protocol, the impl's conventions from its own annotations. The bare-protocol instance path omits `receiver_consuming`. | **Verified (V157, critical):** a protocol-shared impl-unique parameter double-releases a boxed value, and a bare consuming instance leaks. Code: `collector.zig:1095-1131`, `ir.zig:17718-17770` (no `receiver_consuming`). | **Critical** (UAF / double release) | Any impl whose annotations differ from the protocol |
| T5 | **Existential restamping across families.** A box declared as `AuditQ` is accepted as `AuditP`: the type relations are wildcards, `maybeBoxAsProtocol` passes the box through, every box is the same `ProtocolBox`, the header has no identity, and the dispatcher casts without a check. | **Verified (V484):** a function declared to return `AuditP` returned an `AuditQ` box and printed 777 from the `AuditQ` impl. Code: `types.zig:1128`, `:1857`, `:5179-5183`, `ir.zig:19715-19724`, `zir_builder.zig:3204-3208`, `runtime.zig:1896-1924`. | **Critical** (ABI confusion, memory disclosure) | Arguments, returns, fields, collections, branches, defaults, generics |
| T6 | **Cross-instantiation boxes.** `ParamP(i64)` passed where `ParamP(String)` is expected, and `Callable({String}, Bool)` passed where `Callable({i64, i64}, i64)` is expected. Vtable families are distinct, but the check compares only `protocol_name`. | **Verified (V484, V485):** printed 111 then 999; the closure read `{1, 1000}` as a slice with pointer 1 and length 1000 and faulted. Code as T5, plus `callMatchCostWithSubs` `types.zig:5179-5183`. | **Critical** | Every parametric protocol, including every escaping closure |
| T7 | **Unchecked existential arguments.** Non-receiver arguments of `P.m(box, x)` are inferred, never checked against the substituted slot. A `Callable` value call `f(x)` packs `x` without checking it against `args`. The IR finds the slot by name. | **Verified (V495):** an `ActualProtocol` box passed at an `ExpectedProtocol` slot was cast to the wrong vtable. Code: `types.zig:12092-12148`, `:11671-11695`, `:12162-12173`, `ir.zig:18064-18110`. Zig Sema catches most representation-incompatible concrete mismatches (as an unlocated backend error). Same-representation mismatches (two boxes, `Atom` vs `u32`) pass silently. | **High** | Any existential call with more than one argument |
| T8 | **Non-injective protocol naming.** `"{P}VTable_for_{T}"` joins names with `_` (`protocolNamePrefix` `ir.zig:17793-17800`). The text matcher accepts `_` or `.` (`:17818-17843`, `namesEqlDotSanitized` `:22063`, `moduleNamesMatchIgnoringDots` `zir_builder.zig:3340`). `typeIdMangledName` is element-blind for `List` and `Map` and unframed for tuples and applications (`types.zig:2604-2624`, `:2706+`), so `Callable({[i64]}, i64)` and `Callable({[String]}, i64)` share one family name. `baseProtocolName` decodes by longest prefix (`ir.zig:20170-20178`). `VTable_for_` is not reserved (`collector.zig:281-288`), so a user struct `FooVTable` or `ErrorVTable_for_Bar` shares a module name with generated code, which the fork then overwrites. | Inferred from code. The likely outcome is a Zig Sema error at a generated site (fail-closed by accident, unlocated) or a silent deduplication that drops one instance. | **Medium-High** | Parametric protocols over containers; hostile struct names |
| T9 | **Base-name matching and discarded unification.** `typeToStructName` equates `List(i64)` with `List(String)` and maps every integer width to `Integer` from a hardcoded table. Monomorphization binds protocol arguments from the first base-name match and ignores failed `unify` results (`monomorphize.zig:1125`, `:1145`). `inferEmptyListProtocolReceiverType` defaults to `List(i64)` (`:1838-1860`). | Inferred; V485 records the discarded unification. | Medium (wrong specialization; feeds T1/T6) | Generic code with protocol bounds |
| T10 | **Wildcard constraints.** Any type satisfies any `protocol_constraint` in `typeEquals` and `unify`. The deferred check in monomorphization is T9's base-name test. | `types.zig:1128`, `:1857` | **High** (enables T5/T6 and constraint violations) | Every generic signature with a protocol bound |
| T11 | **Late and staged admission bypass checks.** Closure impls are collected after the project-level conformance pass (`compiler.zig:7025-7037`). Staged refresh rebinds **every** entry whose protocol and target names match (`compiler.zig:7058-7072`, `collector.zig:1226-1287`). | V458 (refresh by name pair); code | Medium | Duplicate headers; incremental builds |
| T12 | **Rescue re-tag.** A rescue arm binds an `Error` box as an unrelated protocol and dispatches through that protocol's vtable. The IR falls back to the name `"Error"` (`ir.zig:13939`). | **Verified (V484, third reproducer):** exited 0 after routing an `Error` box through a helper as another protocol. | **Critical** | Any `rescue` with a protocol annotation |
| T13 | **Fork last-writer registration.** See §1.3. | fork `zir_api.zig:2791`, `:2798-2800`, `:3710-3713` | Medium (defense-in-depth gap under T2/T8) | Generated or hostile module-name collisions |

Not threats here:
- **Struct and protocol declaration identity.** P1-02-A owns it. CS-69 (`typeLevelNameOwner`) already guarantees one owner
  per type-level name (`scope.zig:1134-1190`). P0-05 builds on that and does not reopen it.
- **`Term` storage of boxes.** P0-15 owns `Term`. P0-05 supplies the identity it needs (§4.16).

---

## 3. Target invariants

- **I1 (canonical identities).**
  - `PackageId`: one per package (stdlib, project, each manifest dependency), assigned from the discovery source roots.
    There is no fallback attribution.
  - `ProtocolId`: the existing CS-69 claim (`registerProtocol`).
  - `ImplId`: one per admitted impl.
  - Protocol instance: the canonical TypeStore id of `protocol_constraint {protocol: ProtocolId, args}`.

  Names and numbers are never compared for identity across these. Emitted identities derive from one injective encoder
  (§4.1).
- **I2 (coherence).** For each `ProtocolId`, no two admitted impl headers unify after renaming each header's variables
  fresh (target **and** protocol arguments). Hence at most one impl is visible program-wide per (protocol instance, type
  instantiation). The check runs once, after expansion and collection and before HIR. It is all-or-nothing, and its
  verdicts and diagnostics do not depend on source, dependency, macro, cache or incremental order.
- **I3 (locality and visibility).** Every admitted impl satisfies the orphan rule (Q1) and the visibility rule (Q3).
- **I4 (conformance).** Every clause of every impl method matches the protocol method's fully substituted signature:
  receiver relation, every parameter and the result, ownership and consumption qualifiers, generic arity, and receiver
  coverage of the target. Effects are recorded per witness. Boxability (object safety) is decided per protocol instance
  (§4.4).
- **I5 (one matcher).** `ImplRegistry.select` is the only answer to "does T satisfy P(args), and with which impl?". No
  other code reads `graph.impls` to select.
- **I6 (witness carried).**
  - Every protocol call in HIR carries (protocol instance, method index, selection).
  - Direct, protocol-qualified, operator, constrained-generic, monomorphized, reflected and boxed paths execute the same
    `ImplId`'s method family.
  - Protocol methods are not in the target's inherent namespace.
  - Witness symbols are injective and distinct from inherent symbols.
- **I7 (exact existentials).**
  - A box gets its exact protocol instance and `ImplId` at construction (`box_as_protocol`), and no operation changes them.
  - Existential to existential assignment requires the identical instance.
  - Concrete to existential coercion requires a selected witness.
  - Existential to concrete happens only through an explicit guarded downcast.
  - Non-receiver arguments are checked before HIR.
  - Dispatch reads only the box's vtable and a slot index.
- **I8 (ownership and effects from the witness).** Dispatch argument modes, `receiver_consuming`, adapter conventions and
  the ARC passes all read the protocol slot. Conformance makes the slot equal to every witness. There is one source.
- **I9 (defense in depth).** Before loading a slot, the dispatcher checks the vtable header's instance fingerprint, slot
  fingerprint, method count and ABI version, and that the vtable is non-null. A source mismatch must already have failed
  before emission.
- **I10 (verifier).** A pre-ZIR verifier rejects slot, adapter, ABI, return-glue, ownership and symbol drift.
- **I11 (fork).** Registering a module name twice, or injecting ZIR twice into a module that has current ZIR outside a
  prepared incremental update, fails closed.
- **I12 (no names, no fallback).** No Zap protocol or struct name is hardcoded in the compiler for the paths P0-05
  rewrites. Language roles and native kinds come from attributes on the Zap declarations. No path keeps an old
  name-based selection beside the new one.

---

## 4. Design

### 4.1 Identities (shared interface with P0-15 and P0-02)

All new ids are non-exhaustive `enum(u32) { _ }`, not bare `u32`, so that an `ImplId` cannot be passed where a
`ProtocolId` is expected. `scope.ProtocolId` (`scope.zig:15`) converts to the same form; its uses are the
`protocol_name_to_id` map and `TypeLevelNameOwner`.

- **PackageId** (`src/scope.zig`):
  - `PackageEntry {id, kind: enum {stdlib, project, dependency}, manifest_name: []const u8}` in `ScopeGraph.packages`.
  - `SourceFileEntry.package: PackageId` is required, with no default.
  - Discovery records `FileGraph.file_package` from the root that discovered each file.
  - `sourceRootNameForFile(...) orelse "project"` (`discovery.zig:451`) becomes an error.
  - A file under the selected stdlib directory is in the stdlib package even when that directory is also the project's
    `lib/` (the zap-repo self-test layout; see memory "stdlib resolver project tier"). A file reachable from roots of
    two different non-stdlib packages is an error.
  - The emitted key is `kind` plus `manifest_name`. The `"stdlib"` versus `"zap_stdlib"` display names
    (`builder.zig:843`, `main.zig:6770`) stop mattering.
- **ImplId** (`src/scope.zig`):
  - `ImplEntry {id, protocol: ProtocolId, package: PackageId, origin, decl, scope_id, header: ?ImplHeader,
    method_families: []FunctionFamilyId, helper_scope}`. `origin` is `.source`, `.error_declaration` or `.closure`,
    taken from desugar provenance, never from a name prefix.
  - `method_families` is indexed by protocol method slot.
  - `ScopeGraph.registerImpl(candidate) -> ImplClaim` is the **only** writer. It replaces `impls.append` at
    `collector.zig:1069` and in tests.
  - `findImpl`, `findImplsForProtocol` and `findImplByScope` are deleted. Their callers use the registry (§4.5) or the
    impl's own scope id.
- **Protocol instance.** The canonical `TypeId` of `protocol_constraint`. `Type.ProtocolConstraintType` becomes
  `{protocol: ProtocolId, args: []const TypeId}` (`types.zig:275-278`). `typeStructEq` (`:693`) compares the id and
  the arguments. Display names come from a `TypeStore.protocol_display_names` table indexed by `ProtocolId`, filled
  from the graph when the checker starts. They are never compared.
- **One injective type encoder.** `types.typeIdMangledName` is the single encoder (built with #98 and #155). A name is
  the type as a program writes it, without the spaces (`types.type_name_spelling`): `Option([i64])`, `%{Atom=>String}`,
  `Callable({i64},String)`, `fn!(unique [i64])->Bool`, `({:ok,i64}|{:error,String})`.
  - Every composite has a constructor of its own, and its brackets and separators frame its parts. No declared name
    contains these characters. So a name needs no counts and no lengths to be unique, stays readable in leak reports,
    backend errors and symbols, and the protocol of an instance is what stands before its `(`.
  - `List` and `Map` have their element types, integers and floats their width, and `usize` and `isize` their own names.
  - The name of a type definition leaves out the literal tag of a tuple, because `{:ok, i64}` is a `{Atom, i64}` at run
    time and the checker takes one for the other. A union of tagged tuples keeps every tag in it: each such union has a
    definition of its own, with a variant for each tag. The name of a specialized function
    (`types.specializedFunctionName`) keeps every tag, because a call in its body that names its struct selects its
    clause in each specialization.

  A decoder exists only in tests, for the round-trip property. `build_cache.zig` `identity_version` is 9 since then.
- **Fingerprint.** The first 16 bytes of SHA-256 over the encoder's bytes, stored as `[2]u64` so 32-bit targets keep
  8-byte alignment. This is used only for runtime defense-in-depth headers (§4.9) and P0-15 descriptors. It is never a
  compile-time identity.
- **ImplKey.** The encoder applied to the impl header in canonical form, with the impl's variables numbered by first
  occurrence (`V0`, `V1`). Coherence makes overlapping headers impossible, so distinct impls have distinct keys. It is
  used in witness symbols and vtable module names (§4.6).
- **Language roles** (`src/scope.zig`, `src/collector.zig`):
  - `ProtocolRole = enum {callable, error_value, arithmetic, comparator}` and
    `ScopeGraph.protocol_roles: EnumArray(ProtocolRole, ?ProtocolId)`.
  - The registry is filled from a `@protocol_role = "<role>"` attribute on the protocol declaration in `lib/callable.zap`,
    `lib/error.zap`, `lib/arithmetic.zap` and `lib/comparator.zap`. This mirrors `@native_type` and
    `native_type_names` (`scope.zig:699-725`, `collector.zig:512-540`).
  - A duplicate role is a diagnostic. These are the roles the rewritten compiler sites need (§4.13). Desugar's
    source-level protocol names are left as they are (F5).
- **Native kinds.** `NativeTypeKind` gains `integer`, `float`, `bool`, `atom` and `function` (`tuple` exists). Their
  declarations get `@native_type` in `lib/integer.zap`, `lib/float.zap`, `lib/bool.zap`, `lib/atom.zap` and
  `lib/function.zap`. `TypeStore.typeToStructName` reads the registry instead of its hardcoded table (`types.zig:1059-
  1066`). There is one source of truth.

### 4.2 Impl headers and target patterns

`ImplHeader {head: HeadKey, target: TypeId, protocol_args: []const TypeId, vars: []const TypeVarId}`, resolved once by
the type checker after `registerUserTypes`:
- **Head.**
  - `HeadKey = union(enum) {nominal: scope.TypeId, native: NativeTypeKind}`. The target name must denote a struct, union
    or opaque declaration, or a native-kind struct.
  - An alias or protocol target is a diagnostic.
  - Resolution is exact, by full dotted name, through the single type-level resolver (P1-02-A RESIDUAL-04). The leaf
    fallback in `resolveImplTargetTypePattern` (`hir.zig:4226-4230`) is deleted.
- **Arity.**
  - Zero impl variables means one fresh variable per declared parameter (`impl Membership for List`).
  - Otherwise the count must equal the declaration's parameter count.
  - The native integer, float, `Bool`, `Atom` and `String` heads take no parameters. `Tuple` and `Function` heads match
    any tuple or function.
- **Single resolution.** The header is stored on `ImplEntry.header`. It replaces HIR's duplicate resolution
  (`resolveImplProtocolTypeData`, `resolveImplTargetTypePattern`, `hir.zig:4193-4272`) and `ImplInfo.target_type_pattern`.

### 4.3 The coherence phase (one place, transactional)

The new module `src/protocol_coherence.zig` holds pure functions over (`ScopeGraph`, `TypeStore`, resolved headers). It
replaces `validateImplConformance` and `registerImplFunctionsInTargetScopes`, which is deleted. It is invoked once per
compilation at the existing project-level point, `validateAndRegisterImplConformanceForProject`
(`compiler.zig:578-605`, five call sites), after a project-level `registerUserTypes` on the shared store.

Rules, applied to every candidate:
- **R1.** The protocol name resolves exactly to a `ProtocolId`.
- **R2.** The header resolves (§4.2).
- **R3 (duplicate and overlap).**
  - Candidates are bucketed by `(ProtocolId, HeadKey)`.
  - Within a bucket, each pair is tested by instantiating both headers with fresh variables in a **scratch**
    `SubstitutionMap`, unifying target arguments pairwise and protocol arguments pairwise, then discarding the map.
  - A satisfiable pair is an overlap. The diagnostic names both spans and the unifier's witness instantiation, e.g.
    "both impls apply to `Credential(i64)`".
  - Exact duplicates are the trivial case.
  - Protocol arguments participate, so `impl Convert(i64) for Foo` and `impl Convert(String) for Foo` coexist (Q4).
  - Until CP4 removes the wildcards in `unify`, a wildcard makes a pair look overlapping. That fails closed. No stdlib or
    test pair shares a bucket today (§4.15).
- **R4 (locality).** The orphan rule (Q1; recommended: the protocol or the target head is declared in the impl's
  package).
- **R5 (visibility).** Q3 (recommended: a top-level `impl` without `pub` is a diagnostic; zero exist today).
- **R6 (conformance).** §4.4.

Transaction:
- Collection records candidates.
- The phase computes every verdict, sorts diagnostics by (source path, span start), and then either publishes the frozen
  `ImplRegistry` or publishes nothing and stops the compilation.
- No scope is mutated, because target-scope splicing no longer exists.

Late admission:
- `ImplRegistry.admitLate(candidate)` is the same rule set, applied to one candidate against the frozen set. It is used for
  closure impls synthesized during per-struct desugar (`compiler.zig:7025-7037`). Those targets are fresh compiler-owned
  structs, so they never share a bucket, but they are still checked.
- Each admission is atomic: under deterministic OOM, the registry is unchanged.

Staged refresh:
- Keyed by `ImplId`, not by `(protocol_name, target_type)`.
- It may replace function bodies only. A refreshed header or method signature set that is not AST-equal to the admitted
  one is an internal error (`compiler.zig:7058-7072`, `collector.zig:1226-1287`).

Incremental and daemon builds: the registry is derived state of one graph generation and is rebuilt whenever any
protocol, impl or type declaration changes.

### 4.4 Conformance (the full substituted signature)

The protocol method signature is classified by position:
- **Receiver.** Parameter 0. Unannotated, or annotated as the protocol's own instance, it is **Self**.
- **Self positions.** `P(formals)` anywhere in the signature, e.g. Enumerable's
  `{Atom, element, Enumerable(element)}`.
- **Formal positions.** The protocol's type parameters. They are substituted by the impl's protocol arguments.
- **Concrete positions.** Ordinary types.
- **Holes.** Unannotated non-receiver parameters and `any` (which resolves to `UNKNOWN`, `types.zig:1009`). They exist
  today in Arithmetic, Comparator, Concatenable, Membership and Updatable.

For every clause of the impl's family for that method:
- **Receiver.** The clause's receiver type is a member of the target pattern. The receivers across clauses cover the
  pattern exactly once: `impl Arithmetic for Integer` has one clause per width for each operator, and
  `impl Enumerable(member) for List(member)` has one `List(member)` clause.
- **Formal and concrete positions** are equal after substitution. The relation is invariant: no widening, no `Term`, no
  wildcard.
- **Self positions** accept exactly Self (the target instantiation) or the existential `P(args)`. The existing return glue
  boxes the first form.
- **Holes** accept anything. The clause's type is recorded in the witness.
- **Ownership.** `unique` and shared match parameter by parameter and on the result. This closes V157.
- **Effects.** `ProtocolFunctionSig` has no `raises`. The witness records each impl method's inferred `raises`. An
  instance slot's `raises` is the order-invariant join over that instance's admitted impls, as `Callable` does today
  (`ir.zig:16888`).
- **Missing method**, and any `pub fn` in an impl that is not a protocol method (zero today, §4.15), are diagnostics.
  Private helper functions stay in the impl's scope.

Boxability (object safety) of a protocol instance:
- every slot is free of holes after substitution;
- no non-receiver parameter is a Self position.

Boxing a non-boxable instance is a diagnostic at the boxing site (Q6, Q7). Vtable slot types come from these TypeStore
signatures. The `.any` fallback in `astTypeExprToZigTypeForProtocol` (`ir.zig:18187-18220`) is deleted.

### 4.5 The canonical matcher

`ImplRegistry` (in `src/protocol_coherence.zig`, frozen after publication):

```
select(protocol: ProtocolId, protocol_args: []const TypeId, receiver: TypeId) -> MatchResult
MatchResult = union(enum) {
    selected: WitnessSelection,   // impl, var substitution, completed protocol args
    none,                         // T does not satisfy P(args)
    deferred,                     // receiver still contains type variables (generic body)
}
```

- Lookup goes through the `(ProtocolId, HeadKey)` index: O(1) to find the single candidate, then one scratch
  unification. A second candidate is impossible after coherence and is an internal error.
- The selection completes partially known protocol arguments from the impl's protocol arguments. This replaces
  `bindProtocolTypeArgsFromImpl` and `inferEmptyListProtocolReceiverType`.
- The caller applies the bindings only on `selected`. A failed match changes nothing.
- Results are memoized by (`ProtocolId`, argument TypeIds, receiver TypeId); all three are canonical.
- `TypeStore` gets a `protocol_registry: ?*const ImplRegistry` handle, so `unify` can solve constraints (§4.7).
- Every row of §1.2 is deleted or calls `select`. `typeImplementsProtocol`, `resolveProtocolDispatch` (both copies),
  `hasImpl`, `hasImplByText`, `protocolDispatchStruct`, `implTargetFor*`, `findProtocolImplVTable`, `baseProtocolName`,
  `protocolNamePrefix` and its text matchers, and `isProtocolCall`'s name map are deleted.

### 4.6 The witness through HIR, monomorphization, IR and emission

- **Type checker.** It computes each protocol call's selection once and records it in a side table keyed by the call
  expression. This covers protocol-qualified calls, operators, constrained-generic calls and `Callable` value calls.
  HIR consumes the table and never re-runs a search (V142, V150: "HIR re-runs first-match searches").
- **HIR.**
  - `CallTarget.witness {protocol_instance: TypeId, method_index: u32, selection: union {static: {impl, substitution},
    deferred, existential}}`.
  - Impl method groups and helper groups are listed in `Program.impl_witness_tables: []ImplWitnessTable {impl,
    method_group_ids (slot order), helper_group_ids}`. The table is built once from the registry, not once per pass.
  - Impl groups are **not** spliced into `Struct.functions` (`hir.zig:5611-5656` deleted).
  - The per-struct pass that compiles an impl is still the pass of its head's declaring struct (placement only).
  - The operator table (`hir.zig:3733-3745`) maps operators to `(ProtocolRole, method spelling)`.
- **Monomorphization.**
  - `static` calls the method group, specialized by the substitution.
  - `deferred` runs `select` on the concrete receiver.
  - `existential` stays a dispatch.
  - A failed protocol-argument unification is an internal error, never ignored.
  - Boxed-instance forcing enumerates the `(instance, ImplId)` pairs from the registry for instances boxed somewhere.
- **IR.**
  - A static witness becomes `call_direct` to the specialized group.
  - An existential becomes `protocol_dispatch {instance, method_index}`.
  - A vtable instance is per `(instance, ImplId, target instantiation)`. Its slots reference method **group ids**, which
    become symbols only at emission. This is the same ID-bound principle as P1-02-A RESIDUAL-01.
- **Symbols.**
  - A witness method's local name is `__impl_<escaped ImplKey>__<mangled method>`, followed by the standard
    `__<arity>` suffix and the placement module's `structSymbolPrefix`. Helpers use `__impl_<ImplKey>__<helper>`.
  - `__impl_` is added to the reserved generated namespaces (`collector.zig:281-288`).
  - Vtable family and instance modules live in a namespace source cannot spell: generated module names start with `__`
    and type identifiers are uppercase-initial. The forms are `__vtable.<instance key>` and
    `__vtable.<instance key>.<ImplKey>`.
  - Injectivity follows from the reserved prefixes, the injective encoder and the P1-02-A escaping. A property test
    covers it (U19), and the P1-02-A emission barrier remains a backstop.

### 4.7 Exact existential identity

- **Type relations** (`types.zig`):
  - The `protocol_constraint` arms of `typeEquals` (`:1128`) and `unify` (`:1857`) are deleted.
  - Symmetric `typeEquals` answers identity only: the same `ProtocolId` and equal arguments.
  - `unify(P(args), P(args'))` unifies the arguments.
  - `unify(P(args), concrete)`, the constraint-solving case for bounded generics, calls `select` and unifies `args` with
    the selection's completed arguments. Otherwise it fails.
  - `functionCallableEquiv` and `unifyFunctionWithCallable` stay; they test the `callable` role, not the text
    `"Callable"`.
  - Directional sites (call arguments, returns, field initializers, annotated bindings, collection elements, defaults)
    use `callMatchCostWithSubs`:
    - existential to existential needs the identical instance; generic variables are bound under `subs`;
    - concrete to existential needs `select` to return `selected`;
    - existential to concrete is never implicit.
- **Calls.**
  - In an existential call, the method comes from the slot index. Each non-receiver argument is checked by
    `callMatchCostWithSubs` against the slot parameter after substituting the receiver's arguments (V495).
    `bindProtocolFormalsFromReceiver` runs inside an entered and restored type-variable scope.
  - A `Callable` value call checks the argument tuple against `args` (`types.zig:11671-11695`, `:12162-12173`).
- **Rescue.** A `rescue x :: A` annotation must be the `error_value` role existential, or a concrete type with an admitted
  `impl Error for A`. The second form is a downcast guarded by `vtable_eq` on that `ImplId`'s instance. Any other
  protocol is a diagnostic. The `orelse "Error"` fallback (`ir.zig:13939`) is deleted.
- **IR types.**
  - `ZigType.protocol_box` becomes `{instance: TypeId, family_name: []const u8}`. Equality is by `instance`; the name is
    the derived emission name.
  - `BoxAsProtocol`, `ProtocolDispatch`, `ProtocolBoxUnbox` and `ProtocolBoxVtableEq` (`ir.zig:2151-2400`) carry
    `instance` and, where relevant, `impl: ImplId` and `target_type: TypeId`. Their name fields become derived or
    diagnostic-only.
  - `maybeBoxAsProtocol` treats an already-boxed value of a different instance as an internal error (the front end
    rejected it). There is no pass-through (`ir.zig:19715-19724`). Its HIR check compares instances, not base names
    (`:19685-19694`).
- **Walkers that switch on these ops** absorb the payload change: `arc_drop_insertion.zig`, `arc_liveness.zig`,
  `arc_ownership.zig`, `ctfe.zig`, `generalized_escape.zig`, `interprocedural.zig`, `receive_reset.zig`,
  `region_solver.zig` and `compiler.zig` (dump).

### 4.8 Ownership and effects from the witness

- `ProtocolDispatch.arg_modes` and `receiver_consuming` come from the instance slot, which conformance (§4.4) makes equal
  to every witness.
- Both the bare and the parametric instance paths set `receiver_consuming` from the slot. The bare path omits it at
  HEAD (`ir.zig:17718-17770`, V157).
- Adapter disposal reads the witness group's convention by group id, not `implMethodReceiverConventionIsOwned`'s name
  scan (`zir_builder.zig:3330-3346`).
- The verifier (§4.10) checks that slot modes, adapter conventions and the ARC passes' view agree.

### 4.9 Vtable header v2 and checked dispatch (absorbs or extends CD-16)

```
pub const ProtocolBoxVTableHeader = extern struct {
    retain: *const fn (?*anyopaque) callconv(.c) void,          // offset 0, unchanged
    drop:   *const fn (?*anyopaque) callconv(.c) void,          // unchanged
    clone:  *const fn (?*anyopaque) callconv(.c) ?*anyopaque,   // unchanged
    abi_version: u32,
    method_count: u32,
    instance_fingerprint: [2]u64,   // fingerprint of the protocol instance
    slot_fingerprint: [2]u64,       // fingerprint over ordered slot signatures, ownership and raises bits
    pub fn matches(self: *const ProtocolBoxVTableHeader, expected: Expected) bool { ... }
};
pub const protocol_box_abi_version: u32 = 2;
```

- The generic deep walk reads only offsets 0 to 2, so the existing comptime layout asserts (`runtime.zig:1926+`) extend
  rather than change. The runtime helpers are generic; they know no protocol.
- Every `dispatch_<m>` helper checks `vtable != null` and
  `header.matches({abi, method_count, instance_fp, slot_fp})` with comptime-literal expectations. A mismatch takes the
  runtime's internal-invariant path, `@panic("zap runtime: protocol box vtable identity mismatch")`, as at
  `runtime.zig:2742`. The check is unconditional; it is not a debug assert and stays in ReleaseFast.
- `unbox` stays gated by `vtable_eq`, the exact instance-address compare, which becomes exact because modules are
  unique.
- The header initializer is emitted **typed**: a `ProtocolBoxVTableHeader` declaration type, never the anonymous struct
  init at `zir_builder.zig:3705-3722`. That init is CD-16's site. If CD-16 has landed (the Lane A order puts it first),
  P0-05 extends its typed builder. If not, P0-05 absorbs CD-16 and closes it with CD-16's own red.

### 4.10 Pre-ZIR verifier

A new file, `src/protocol_witness_verifier.zig`, follows P0-06's verifier pattern. It runs after IR build and after the
last rewriting pass, and before ZIR. It rejects:
- a `protocol_dispatch` whose receiver is not `protocol_box(instance)` with the same instance;
- a `method_index` out of range;
- argument count or types that differ from the slot;
- a `box_as_protocol` whose value type is not the `ImplId`'s target instantiation for that instance;
- a vtable instance with a missing slot, or with an adapter whose signature, ownership or raises differs from the slot
  fingerprint inputs;
- return glue inconsistent with the slot;
- two distinct (impl, method, specialization) triples with one symbol;
- any remaining `.any` slot type.

### 4.11 Fork (`src/zir_api.zig`, generic, no Zap names)

- `addStructImpl` uses `getOrPut`. On `found_existing` it fails with `error.DuplicateModuleRegistration` and a `logErr`
  naming the module. The dependency share propagates errors instead of `catch {}`. It refuses to rebind a dependency name
  that an existing module already maps to a different module.
- `addZirToStructImpl` fails with `error.DuplicateStructInjection` when `file.zir != null` and `file.prev_zir == null`
  (current ZIR outside a prepared update). The prepared-update path (`file.zir == null`) is unchanged.
- `zir_builder_inject_struct` and `zir_compilation_add_struct` return a distinct code (-2) for the duplicate cases. Zap
  maps -2 to a named error that carries the module name.
- Fork tests (in `zir_api.zig` test blocks):
  - "zir api refuses a second module registration under one name";
  - "zir api refuses a second struct injection while current ZIR is present";
  - "zir api accepts replacement struct ZIR after prepare_update" (regression guard for the incremental path).
- The `libzap_compiler.a` archive is rebuilt with the LLVM-21 recipe (`canonical_commands.full_suite.basis`).
- Landing order follows `checkpoint_protocol.fork_order`, with one precondition. Before the archive is promoted, the
  per-suite regression sweep runs against it (memory "zap suite regression method"). Any Zap pass that re-injects a
  module is a Zap emission defect. It becomes a red and is fixed on the Zap side, never by allowing replacement.

### 4.12 Reflection and documentation

`sourceGraphImplsIntrinsic` (`macro_eval.zig:4740-4770`) reads the published registry and lists admitted impls with
their protocol arguments:
- `.closure`-origin impls are excluded;
- `.error_declaration` impls are included.

`resolveMemoryManagerBackendFromSourceGraph` (`builder.zig:2070-2100`) reads the registry. Its `"Memory.Manager"` text is
F6. The documentation generator then lists exactly the executable conformance set.

### 4.13 What is deleted

- `registerImplFunctionsInTargetScopes`.
- The target-scope splice and HIR group splice.
- `findImpl`, `findImplsForProtocol` and `findImplByScope`.
- `implTargetForProtocolArgument` and `implTargetForProtocolId`.
- `hasImpl`, `hasImplByText`, `isProtocolName` and `protocolDispatchStruct`.
- `redirectClosureStructToCallable` and `closureStructCallableConstraint`'s name scans. They become a lookup of the closure
  impl's `ImplId` by its target's `scope.TypeId`.
- `isProtocolCall`'s name map, the two `resolveProtocolDispatch` functions, `typeImplementsProtocol`,
  `bindProtocolTypeArgsFromImpl` and `inferEmptyListProtocolReceiverType`.
- `findProtocolImplVTable`, `baseProtocolName`, `protocolNamePrefix`, `protocolNamePrefixLengthInText`,
  `protocolNameEqualsText` and `protocolNameFamilyPrefixLength`.
- The `namesEqlDotSanitized` and `moduleNamesMatchIgnoringDots` uses on protocol paths.
- `astTypeExprToZigTypeForProtocol`'s `.any` fallback.
- The `"Callable"` text compares at `types.zig:1440`, `:12220`, `:12343`; `hir.zig:10770`, `:10853`, `:10928`,
  `:10960`, `:11096`, `:11203`; `ir.zig:4021`, `:17900`, `:19950-19954`, `:20183`; and `monomorphize.zig:3353`,
  `:3367`. All become `role == .callable`.
- The `"Error"` interning at `types.zig:9469` and `ir.zig:13939`. It becomes the `error_value` role.
- The `"Arithmetic"` and `"Comparator"` operator table entries.
- `typeToStructName`'s hardcoded table.
- The `"__closure_"` prefix filter at `compiler.zig:7025`. It becomes an `origin` check.
- `ImplEntry.is_private` (if Q3 is option (a)).

### 4.14 Design split with exact files

**SPINE** (Lane A only, after P0-07 closes or hands over; `types.zig` is treated as spine, as in the P0-06 spec, although
the lane rule lists only `hir/ir/zir_builder/monomorphize/compiler`; see F8):

| File | P0-05 change |
|---|---|
| `src/types.zig` | `ProtocolConstraintType {protocol, args}`; display table; header resolution; conformance; wildcard removal; constraint solving in `unify`; directional checks; existential and `Callable` argument checks; rescue rule; role use; `typeToStructName` via the registry; injective `typeIdMangledName`; witness side table |
| `src/hir.zig` | `CallTarget.witness`; `impl_witness_tables`; delete the splice and name searches; operator roles; remove duplicate header resolution |
| `src/monomorphize.zig` | witness specialization; `deferred` via `select`; failed unification is an error; boxed pairs from the registry |
| `src/ir.zig` | `protocol_box {instance}`; op payloads; vtable instances per (instance, ImplId); slot types from the TypeStore; `receiver_consuming`; deletions of §4.13; rescue |
| `src/zir_builder.zig` | witness and vtable symbols; typed header (CD-16); checked dispatch; adapters by group id; `-2` mapping |
| `src/compiler.zig` | project-level coherence call; `registerUserTypes` order; `SourceUnit.package`; late admission; staged refresh by `ImplId`; verifier wiring; delete per-pass `ImplInfo` merges |
| `src/arc_drop_insertion.zig`, `src/arc_liveness.zig`, `src/arc_ownership.zig`, `src/arc_param_convention.zig`, `src/ctfe.zig`, `src/generalized_escape.zig`, `src/interprocedural.zig`, `src/receive_reset.zig`, `src/region_solver.zig` | payload changes of protocol ops; witness-derived modes |
| `src/protocol_witness_verifier.zig` (new), `src/root.zig` (export) | §4.10 |
| `src/build_cache.zig` | `identity_version` 8 (unowned file per the P1-02-A re-critic; assigned to Lane C in RESIDUAL-03) |

**Front end, the Lane C identity substrate** (not spine):

| File | P0-05 change |
|---|---|
| `src/scope.zig` | `PackageId`, `PackageEntry`, `SourceFileEntry.package`, `ImplId`, `ImplEntry` fields, `registerImpl`, `ProtocolRole` registry, `NativeTypeKind` extension, `ProtocolId` to enum, deletion of `findImpl*` (after the spine stops calling them) |
| `src/collector.zig` | `collectImpl` through `registerImpl` with package from `span.source_id`; `@protocol_role` scan; private-impl rejection (Q3a); `__impl_` reservation; protocol resolution to `ProtocolId`; delete `validateImplConformance` and `registerImplFunctionsInTargetScopes` (with the spine wiring) |
| `src/discovery.zig` | `FileGraph.file_package`; remove the `"project"` fallback; stdlib-wins rule |
| `src/protocol_coherence.zig` (new) | rules R1-R5, buckets, scratch unification, `ImplRegistry`, `select`, memo, `admitLate`; unit tests with hand-built headers (it needs only the TypeStore's public API) |
| `src/desugar.zig` | stamp `origin` on generated impls (`.error_declaration`, `.closure`) and the source id of the declaring construct |
| `src/macro_eval.zig`, `src/builder.zig` | reflection and memory-manager selection through the registry (§4.12) |
| `src/main.zig` | source roots to `PackageEntry` (Lane B owns `main.zig`; P0-05 contributes this share in Lane B's turn) |
| `lib/*.zap` | roles, native kinds, migration (§4.15) |

**Fork** (Lane C): fork `src/zir_api.zig` (§4.11) and the archive rebuild.

**Runtime** (Lane B share): `src/runtime.zig`, the header v2 and its generic `matches` predicate with unit tests.

### 4.15 Migration of the stdlib and tests

Counts (commands are in F10):
- **lib:** 52 impl declarations in 52 files; 12 protocols (14 grep hits, of which 2 are doc-comment lines in `kernel.zap`
  and `error.zap`).
- **test:** 30 impl declarations in 15 files; 8 protocols.
- **examples:** 0 impls.
- **Private impls:** 0 anywhere.
- **Impl contents:** 297 protocol-method clauses and 74 private-helper clauses. There is no `pub` non-protocol function in
  any impl.
- **No shared buckets.** No two impls share a `(protocol, head)` bucket in lib or test, so R3 rejects nothing that
  exists.

Rewrite rules, applied in this order:
1. **Impl helper calls qualified through the target** become bare calls inside the impl. There are 84 sites, all inside
   the declaring file (`lib/stage/*.zap`, `lib/stream/{transform,unfold,zip}.zap`, and six test files, e.g.
   `Stage.Filter.decide(...)` at `lib/stage/filter.zap:24`). CP-LIB checks whether bare calls already resolve in the
   impl scope at HEAD. If they do, this lands early. If not, the failure becomes the namespace-split red.
2. **`Target.method` to `Protocol.method`** for protocol methods that have no inherent counterpart: 3 sites, all
   `String.concat(...)` in `test/zap/union_tuple_payload_test.zap`, which become `Concatenable.concat(...)`. No lib site
   needs rewriting.
3. **Inherent and impl pairs** keep both bodies; they become distinct functions:
   - `to_string/1` on `Integer`, `Float`, `Atom` and `Bool`;
   - `concat` on `List`;
   - `recv`, `send` and `close` on `Socket`.

   Their `@doc` text that describes the flattening workaround (`lib/integer/stringable.zap`, `lib/bool/stringable.zap`,
   `lib/socket/stream.zap:101-116`) is corrected in the same set. Whether to simplify their delegation is left to the
   authors (not required).
4. **Roles and native kinds:**
   - `@protocol_role` goes on 4 protocols: `Callable`, `Error`, `Arithmetic`, `Comparator`.
   - `@native_type` goes on 5 structs: `Integer`, `Float`, `Bool`, `Atom`, `Function`. Each attribute keeps the
     blank-line and heredoc rules.
5. **Conformance fixes** for whatever the strict checker rejects. Pre-read candidates: none found in the Enumerable,
   Stage, Membership, Updatable or Socket.Stream impls checked by hand. CP3 records the real list.
6. **Generated code:**
   - The `pub error` desugar's `impl Error` and the closure desugar's `impl Callable` already conform by construction.
     The red set proves it with one fixture each.
   - The closure impl helper (`call`) is a witness method like any other.

### 4.16 Interfaces with other programs

- **CD-16** (lands before P0-01 in Lane A, therefore before P0-05). Its fix builds the header initializer typed. P0-05 §4.9
  extends that builder with identity fields and must keep CD-16's red green. If CD-16 has not landed when P0-05 reaches
  CP9, CP9 absorbs it and closes CD-16 with its own red.
- **P1-02-A residuals:**
  - **RESIDUAL-01** (ID-bound generated call sites). §4.6 binds witness methods and vtable slots to group ids through
    HIR and IR, which is the same principle. Whichever lands first defines the carrier, and the other reuses it. Lane A
    order puts the residual first.
  - **RESIDUAL-02** (short-name fallbacks; DEC-P1-02-A-SHORT-NAME). Impl headers and protocol qualifiers resolve through
    the one resolver under that decision. P0-05 deletes the impl-target leaf fallback (`hir.zig:4226-4230`) in any case,
    because headers are resolved once, exactly.
  - **RESIDUAL-03** (cache-key property matrix, module-overwrite fixtures). Coherence order-invariance and
    `identity_version` 8 join its property matrix. §4.11's fork fail-closed is its module-overwrite backstop.
  - **RESIDUAL-04** (one exact-first qualifier resolver). It is a **prerequisite** for P0-05 header and qualifier
    resolution.
  - **RESIDUAL-06** (`DuplicateNativeSymbol` barrier test). It is a **prerequisite**, because P0-05 relies on the barrier
    as a backstop for witness symbols.
  - **RESIDUAL-05/07** are done (CS-69). `ProtocolId` is already a transactional claim.
  - The spine request to delete the `protocolNamePrefix` bare `_` join is fulfilled by §4.13.
- **P0-15** (coordinates_with; lands after P0-05). P0-05 gives P0-15:
  - **C1:** the canonical protocol-instance TypeId;
  - **C2:** the injective encoder and fingerprint (§4.1), to use for every descriptor rather than a second encoder;
  - **C3:** header v2, so that a checked unwrap of a box stored in a `Term` compares the descriptor's instance
    fingerprint with `header.instance_fingerprint`;
  - **C4:** `ProtocolRole`, for any `Term` behavior keyed on `Callable` or `Error`.

  P0-15 must not add a parallel identity. This is P0-05's half of the shared identity and descriptor specification that
  the ledger asks Lane C to write after P0-05.
- **P0-02** (coordinates_with). It uses C2 for resource and Pid descriptors. No other coupling.
- **First-class closures (`Callable`):**
  - Closure impls are admitted through `admitLate` with `origin = .closure` (§4.3).
  - Closure boxes get exact instance keys: lists are no longer element-blind (T8).
  - `fn(A) -> R` versus `Callable({A}, R)` equivalence survives wildcard removal, through the `callable` role.
  - Value calls check their argument tuple (T7).
  - The per-instance `raises` join becomes keyed by instance TypeId instead of the mangled string
    (`ir.zig:16888`).
  - Risk (scoping): paths that relied on the wildcard to pass `Callable` values break. CP4's per-suite sweep over
    `closure_test`, `test/fixtures/raise_closure/*` and the FCC script fixtures (`script_fixtures/fcc_phase*`) is the
    gate.
- **CD-20** (Lane A, before P0-05). See §7. P0-05 adds no unbounded pass. Its matcher and buckets remove
  `monomorphize.zig`'s per-call linear impl scans, which memory records as part of the full-suite grind
  (`isProtocolCall`/`mem.eql`).
- **P0-01.** The header mismatch is an internal-invariant panic, not a Zap raise, so the two programs share no code.
- **P0-06.** No shared code. Both verifiers follow the same wiring pattern.
- **P0-07** (sequenced_after). It owns every spine file above until it closes.

### 4.17 Non-goals

- Specialization or overlapping impls (Q4b).
- Protocol inheritance, default methods and associated types.
- Desugar's source-level protocol names (`Membership`, `Updatable`, `Stringable`, `Enumerable` in comprehensions): they
  resolve like source text, and type-level names are unique (F5).
- Visibility of protocols themselves (`priv protocol` across packages): name resolution, not dispatch (F7).
- Renaming generic monomorphization symbols beyond what the injective encoder changes automatically.

---

## 5. Test plan

A red compiles against HEAD and fails by assertion, wrong output, or compiler abort. A compile-fail red is a program that
**must** be rejected with a located diagnostic and is accepted (or aborts) at HEAD.
- Zest command (the flags come before the path): `zap test -Doptimize=<mode> -Druntime-concurrency=<off|on> <suite>`.
- Unit command: the canonical `full_suite` command with `-Dtest-filter='P0-05'`.
- Agents never run `zig build zir-test`.

### 5.1 Zest suites (valid programs; runtime-observable)

**`test/zap/protocol_witness_namespace_test.zap`, struct `Zap.ProtocolWitnessNamespaceTest`.** It is one abort-isolation
file, because HEAD likely fails to compile it (T3: `DuplicateNativeSymbol`).

| id | Test | At HEAD | After |
|---|---|---|---|
| N1 | `"two protocols sharing a method name on one target each run their own body"` (A.choose 31, B.choose 42) | RED (compile failure or wrong body) | 31 / 42 |
| N2 | `"an inherent method and a protocol method with one name each run their own body"` (`Target.choose` 11, `Pick.choose(t)` 22) | RED | 11 / 22 |
| N3 | `"a protocol method is not callable through the target name"` | moved to §5.3 as a compile-fail fixture | — |
| N4 | `"an operator on a user type runs its Arithmetic impl, not an inherent function of the same spelling"` | RED | impl body |
| N5 | `"boxing the target as each protocol dispatches each protocol's body"` (the boxed variant of N1) | RED | 31 / 42 |

**`test/zap/protocol_witness_existential_test.zap`, struct `Zap.ProtocolWitnessExistentialTest`** (guards against
over-rejection; GREEN at HEAD and after):

| id | Test |
|---|---|
| E1 | `"a concrete impl and its boxed form run the same body for a parametric protocol"` |
| E2 | `"Callable boxes over list arguments of different element types keep distinct vtables"` (`{[i64]}` and `{[String]}`; RED at HEAD if T8 bites, otherwise a guard) |
| E3 | `"a consuming Enumerable loop over a boxed source releases every cell"` (with `assert_no_leaks`) |
| E4 | `"a bounded generic over Enumerable(element) binds element from the selected impl"` |
| E5 | `"a rescue arm downcasts an Error box to its concrete error"` |
| E6 | `"two impls of one protocol with different protocol arguments for one target are both usable"` (`Convert(i64)` / `Convert(String)` for `Foo`) |

### 5.2 Ledger suites (TEST-01..03, guards)

- **TEST-01** `test/protocol_test.zap`: add E4-style and operator guards. Existing tests stay as guards.
- **TEST-02** `test/zap/protocol_box_composite_test.zap` and **TEST-03**
  `test/zap/parametric_multiparam_protocol_box_test.zap` are guards. Their `assert_no_leaks` blocks pin consuming
  dispatch ownership through the witness migration.

### 5.3 Script fixtures: compile-fail and package evidence (agents may run)

The driver is `script_fixtures/run_protocol_coherence_acceptance.sh`, modeled on `run_custom_manager_proof.sh`
(`check`/`refute`/`expect_exit`). Each compile-fail case expects:
- exit 1;
- the diagnostic text;
- `file:line:col` at the declaration or use;
- **no** exit 134, `panic`, `reached unreachable`, `InternPool` or `DuplicateNativeSymbol`.

Single-file cases live in `script_fixtures/protocol_coherence/*.zap` and run with `zap run`:

| id | File | Expected diagnostic | HEAD |
|---|---|---|---|
| S1 | `duplicate_same_package.zap` | duplicate impl, both spans | accepted |
| S2 | `overlap_parametric.zap` (`AccessPolicy(context) for Credential(context)` + `AccessPolicy(i64) for Credential(context)`) | overlap at `Credential(i64)` | accepted (V142) |
| S3 | `conformance_param_type.zap`, `conformance_return_type.zap`, `conformance_generic_substitution.zap` (`impl Stage(i64, i64)` whose `step` takes `String`) | signature mismatch, slot named | accepted |
| S4 | `conformance_ownership_shared_vs_unique.zap`, `conformance_ownership_unique_receiver.zap` | ownership mismatch | accepted (V157) |
| S5 | `conformance_receiver_not_target.zap`, `conformance_receiver_coverage.zap` (an integer-family impl missing `u64`) | receiver relation | accepted |
| S6 | `conformance_pub_non_protocol_fn.zap` | not a member of P | accepted |
| S7 | `restamp_cross_family_return.zap` (V484: `-> AuditP` returns an `AuditQ` box) | instance mismatch at the return | runs, prints 777 |
| S8 | `restamp_cross_instantiation_arg.zap` (`ParamP(i64)` to a `ParamP(String)` parameter), `callable_cross_instantiation.zap` (V485) | instance mismatch at the argument | runs / faults |
| S9 | `existential_nonreceiver_arg.zap` (V495), `callable_value_call_arg.zap` | argument mismatch at the argument | runs or unlocated Sema error |
| S10 | `rescue_protocol_retag.zap` (V484 third reproducer) | rescue annotation must be Error or an implementing type | runs |
| S11 | `box_non_object_safe.zap` (a protocol with a hole, and one with Self in a non-receiver parameter) | not boxable | inferred unlocated error |
| S12 | `private_impl.zap` (if Q3a) | impl must be `pub` | accepted |
| S13 | `target_method_access.zap` (if Q2a: `Target.m` for a protocol-only method) | `m` is a `P` method; call `P.m` | accepted |
| S14 | `struct_named_like_vtable.zap` (`pub struct ErrorVTable_for_Boom` and `pub struct ErrorVTable` beside a `pub error Boom`) | **compiles and runs** (generated names are unspellable) | likely compile failure (T8) |

Multi-package cases are manifest projects in `script_fixtures/protocol_coherence_packages/<case>/` (`build.zap` with
`deps: [%Zap.Dep{name: ..., path: "deps/..."}]`, the precedent at `src/zir_integration_tests.zig:880-921`):

| id | Case | Expected | HEAD |
|---|---|---|---|
| P1 | `cross_package_duplicate`: the app owns P and T and implements; a dependency also implements | Q1a: orphan diagnostic on the dependency's impl (it owns neither); otherwise a duplicate | builds; order decides (V147) |
| P2 | `cross_package_overlap_order`: the V142 two-dependency policy project, built twice with the dependency order swapped | the same diagnostic text, byte for byte, both orders | builds; direct and boxed flip |
| P3 | `foreign_for_foreign_private`: a dependency adds a bare private duplicate | rejected (Q1/Q3) | 7331 |
| P4 | `local_protocol_foreign_type`: a dependency implements its own protocol for a stdlib `List` | builds and runs (legal under Q1a) | builds |
| P5 | `foreign_protocol_local_type`: the app implements stdlib `Stringable` for its own type | builds and runs | builds |
| P6 | `stdlib_overlap_attempt`: a dependency implements `Enumerable(i64) for List(i64)` | orphan diagnostic (and an overlap with the stdlib impl) | builds; splits dispatch |

### 5.4 Unit tests (in-process; run under `zig build test`)

| id | File: test | At HEAD | After |
|---|---|---|---|
| U1 | `scope.zig`: `"P0-05 registerImpl assigns one ImplId per impl and records its package"` | new API | green |
| U2 | `scope.zig`: `"P0-05 a refused impl claim mutates nothing"` (FailingAllocator at every allocation) | new API | green |
| U3 | `discovery.zig`: `"P0-05 every discovered file has a package and no file falls back to project"`; `"P0-05 a file under the stdlib root is in the stdlib package when it is also the project lib"` | RED (fallback) | green |
| U4 | `collector.zig`: `"P0-05 protocol roles come from @protocol_role and a duplicate role is rejected"`; `"P0-05 integer float bool atom and function kinds come from @native_type"` | new | green |
| U5 | `protocol_coherence.zig`: `"P0-05 exact duplicate headers are rejected with both spans"`, `"P0-05 overlapping parametric headers are found by fresh-variable unification"`, `"P0-05 impls differing only in protocol arguments do not overlap"`, `"P0-05 impls in different head buckets are never compared"`, `"P0-05 coherence verdicts and diagnostics are identical under every candidate order"` (all permutations of five candidates) | new | green |
| U6 | `protocol_coherence.zig`: `"P0-05 orphan rule matrix"` (local/foreign protocol × local/foreign head × stdlib natives × closure and error origins), `"P0-05 late admission checks a closure impl against the frozen registry"`, `"P0-05 late admission under OOM leaves the registry unchanged"` | new | green |
| U7 | `protocol_coherence.zig`: `"P0-05 select returns the single impl and completes protocol arguments"`, `"P0-05 select is deferred for a receiver with type variables"`, `"P0-05 a failed select leaves the substitution untouched"`, `"P0-05 select memoizes on canonical ids"` | new | green |
| U8 | `types.zig`: `"P0-05 conformance compares every parameter and the result after substitution"`, `"P0-05 conformance compares ownership per parameter"`, `"P0-05 conformance requires receiver coverage of the integer family"`, `"P0-05 Self positions accept the target or the existential only"` | RED | diagnostics |
| U9 | `types.zig`: `"P0-05 typeEquals distinguishes protocol instances by exact arguments"`, `"P0-05 unify solves a bounded protocol variable through the matcher"`, `"P0-05 callMatchCost rejects a box of another instance"` | RED (wildcards) | green |
| U10 | `types.zig`: `"P0-05 existential call arguments are checked against the substituted slot"`, `"P0-05 Callable value call arguments are checked against args"`, `"P0-05 protocol formals do not leak out of an existential call"` | RED | green |
| U11 | `types.zig`: `"P0-05 typeIdMangledName is injective"` (property: List/Map elements, tuple and applied framing, dotted and underscored nominal leaves, float widths; decode round-trip over a generated corpus) | RED (`List` element-blind) | green |
| U12 | `hir.zig`: `"P0-05 protocol-qualified, operator and constrained calls carry a witness"`, `"P0-05 impl groups are not spliced into the target struct"` | RED | green |
| U13 | `monomorphize.zig`: `"P0-05 a deferred witness resolves through the matcher at specialization"`, `"P0-05 a failed protocol argument unification is an error"` | RED | green |
| U14 | `ir.zig`: `"P0-05 a box of a different instance is never passed through"`, `"P0-05 vtable slots reference witness groups by id"`, `"P0-05 a bare consuming slot sets receiver_consuming on its instance"` | RED | green |
| U15 | `zir_builder.zig`: `"P0-05 every dispatch helper checks the vtable header before loading a slot"`, `"P0-05 the vtable header initializer is typed"` (CD-16's red reused if landed), `"P0-05 generated vtable modules use the reserved namespace"` | RED | green |
| U16 | `runtime.zig`: `"ProtocolBoxVTableHeader keeps retain drop clone at offsets 0 1 2"`, `"ProtocolBoxVTableHeader.matches rejects each mismatched field"`, `"ProtocolBoxVTableHeader.matches rejects a null vtable"` | new | green |
| U17 | `protocol_witness_verifier.zig`: rejects each drift of §4.10 (one test per class); accepts valid programs; one "pass output verifies" test per rewriting pass | new | green |
| U18 | fork `zir_api.zig`: the three tests of §4.11 | RED (replaces) | green |
| U19 | `zir_builder.zig` or `ir.zig`: `"P0-05 witness and inherent symbols never collide"` (property over impl keys, methods and arities) | new | green |
| U20 | `build_cache.zig`: `"P0-05 identity version is 8"` and a cache test that an artifact from version 7 is not reused | RED | green |

### 5.5 Compile-fail evidence without zir-test

1. In-process unit tests U5-U10 assert the message and span through the collector and type-checker harnesses (precedent:
   `collectProtocolsFirstForTest`, `collector.zig:4668`).
2. Script fixtures §5.3. They prove the CLI path end to end, including multi-package manifests, and that the build does
   not abort.
3. Zest files that compile and run prove non-rejection of valid programs (§5.1).
4. **TEST-04** (`src/zir_integration_tests.zig`) is written in CP1a and **run only by the user** in Lane C's batched
   zir-test hand-off:
   - (a) CLI rendering of one coherence, one conformance and one instance-mismatch diagnostic;
   - (b) an artifact check that every emitted `dispatch_*` helper compares the header before its slot load, and that no
     generated module name is spellable as a Zap struct;
   - (c) a daemon-incremental cell: adding an overlapping impl in an edit is rejected, and removing it builds.

### 5.6 Leak and memory evidence

- **Tracking manifest, concurrency off:** E3, TEST-02, TEST-03, N5, and the consuming `Enumerable`/`Stage` suites
  (`stream_test`, `stage_test`), with `assert_no_leaks` and `assert_no_memory_faults`. These cover V157's double release
  and leak shapes once S4 proves the mismatch can no longer compile.
- **ARC manifest:** the same suites, plus `leaks --atExit` on the E3 binary (macOS).
- **Corrupted internal box:** it cannot be built from safe Zap (that is the point). U16 proves the predicate, U15 and
  TEST-04b prove the emission, and the dispatcher's unconditional check is visible in ReleaseFast disassembly (§7).

### 5.7 Proposed matrix cells, with omission reasons

- **Optimize:**
  - Debug, ReleaseSafe, ReleaseFast and ReleaseSmall for §5.1, TEST-01..03 and §5.3. The header check must survive
    every mode, and Perceus and contification run only outside Debug.
  - Unit tests run in Debug and ReleaseFast.
- **Targets:**
  - native aarch64-macos: all cells;
  - x86_64-macos under Rosetta 2: §5.1 and S7-S9 in Debug and ReleaseFast. This covers ABI-diverse slot shapes (slices,
    tuples, error unions in registers versus memory). If Rosetta is absent, x86_64-linux build-only, with a reviewed
    reason;
  - wasm32-wasi under wasmtime: §5.1 in Debug and ReleaseFast. This covers the 32-bit header layout and `[2]u64`
    alignment. Concurrency is auto-off there;
  - windows-gnu: compile and link only, §5.1 in Debug;
  - other targets: omitted, because the change is target-independent ZIR plus one runtime struct.
- **Memory manager:** `Memory.ARC` for all cells; `Memory.Tracking` with concurrency off for §5.6.
- **Concurrency gate:** off and on for §5.1 and E3. Boxes cross process boundaries as `.rodata` vtable pointers; the
  relocation domain is P1-PROG-03a's.
- **Cache:**
  - cold_direct for every cell;
  - warm_direct for §5.1 after rebuilding `zap`;
  - snapshot_hit: P2 rebuilt from a populated cache must re-reject;
  - daemon_incremental: TEST-04c and P2 edited incrementally.

  These are required here because P0-05 changes `identity_version` and the coherence verdict must not be served stale.
- **Scheduler shape:** omitted (no scheduler interaction).
- **Sanitizer:** guarded is Tracking plus canaries (§5.6). TSan is omitted, because no concurrent semantics change. The
  production control is ReleaseFast ARC.
- **Fault injection:** deterministic OOM over `registerImpl`, coherence publication and `admitLate` (U2, U6).
  normal_control is every other cell.
- **Interop peer:** path dependencies (§5.3 P1-P6) are the program-defined peer. P4/P5 (legal) and the stdlib impls are
  the negative control.
- **Regression:** the per-suite HEAD-versus-change sweep over all Zap suites at CP4, CP5, CP7 and CP9, in Debug and
  ReleaseFast (memory: "zap suite regression method"), plus the `--test-no-exec` replay.

---

## 6. Checkpoints

The spine (§4.14) is Lane A only, after P0-07 closes or hands the lane over. Lane A order: P0-07 remainder, CD-20,
CD-16/CD-18, P0-01, P0-06, P1-02-A residual, **P0-05**.

| CP | Days | Content | Files | Spine | Lane |
|---|---|---|---|---|---|
| CP0 (prerequisites) | — | P0-07 closed; CD-16 landed (or CP9 absorbs it); P1-02-A RESIDUAL-04 and -06 landed; Q1-Q7 answered; W0-COMPILE-GENERATIONS and W0-MM-CODESIZE captured; rebase from the ledger tip and record base commits (the seeded `c9ce82ac` is stale) | ledger | — | A / C |
| CP1a Reds outside the spine | 2.5 | §5.1 files, §5.2 additions, §5.3 fixtures and driver, TEST-04 written (not run); HEAD outcome recorded per mode for every red and every inferred T-row. **Can start now.** | `test/zap/protocol_witness_namespace_test.zap`, `test/zap/protocol_witness_existential_test.zap`, `test/protocol_test.zap`, `script_fixtures/protocol_coherence/**`, `script_fixtures/protocol_coherence_packages/**`, `script_fixtures/run_protocol_coherence_acceptance.sh`, `src/zir_integration_tests.zig` (tests only) | no | C |
| CP-FORK | 1.5 | §4.11 and U18 on the fork branch. **Can start now.** Landing (archive promotion) waits for the regression sweep against the new archive (§4.11 precondition). | fork `src/zir_api.zig` | no (fork) | C |
| CP2a Identity substrate | 2.5 | `PackageId`, `PackageEntry`, `ImplId`, `registerImpl`, `ProtocolRole`, `NativeTypeKind` extension, `ProtocolId` enum; collector, discovery and desugar changes; lib attributes; U1-U4. Spine callers of `graph.impls` keep reading the same list. **Can start now.** | `src/scope.zig`, `src/collector.zig`, `src/discovery.zig`, `src/desugar.zig`, `lib/callable.zap`, `lib/error.zap`, `lib/arithmetic.zap`, `lib/comparator.zap`, `lib/integer.zap`, `lib/float.zap`, `lib/bool.zap`, `lib/atom.zap`, `lib/function.zap` | no | C |
| CP2b Coherence module | 3 | `src/protocol_coherence.zig`: R1-R5, buckets, registry, `select`, memo, `admitLate`; U5-U7 with hand-built headers; not wired. **Can start now.** | `src/protocol_coherence.zig` (new), `src/root.zig` (export) | no | C |
| CP-LIB Helper qualification | 0.5 | Rule 1 of §4.15 (84 sites), run against the affected suites. Lands now if green; otherwise recorded as the CP6 red. **Can start now.** | `lib/stage/*.zap`, `lib/stream/{transform,unfold,zip}.zap`, six test files (`test/stage_test.zap`, `test/zap/{parametric_adapter,return_position_boxing,parametric_multiparam_protocol_box,stream_step0_probe,multi_instantiation_boxed_adapter}_test.zap`) | no | C |
| CP1b Reds inside the spine | 1 | U8-U15, U19, U20 (test-only edits) | `src/types.zig`, `src/hir.zig`, `src/monomorphize.zig`, `src/ir.zig`, `src/zir_builder.zig`, `src/build_cache.zig` (tests only) | **yes** | A |
| CP3 Wiring, packages, headers, conformance | 4.5 | `SourceUnit.package` and `registerSourceUnits`; source roots to packages; project-level `registerUserTypes`, header resolution, coherence call, conformance (§4.4); delete `validateImplConformance` and `registerImplFunctionsInTargetScopes`; stdlib conformance fixes. Greens: S1-S6, S12, P1-P6, U8. | `src/compiler.zig`, `src/types.zig`, `src/collector.zig`, `src/main.zig` (Lane B share), `lib/**` (fixes) | **yes** | A (+B, C) |
| CP4 Exact type-level identity | 4 | `ProtocolConstraintType {protocol, args}`, display table, wildcard removal, constraint solving, directional checks, existential and `Callable` argument checks, scoped formals, rescue rule, roles, `typeToStructName` via the registry, injective encoder, `identity_version` 8. Greens: S7-S11, U9-U11, U20. FCC sweep gate. | `src/types.zig`, `src/build_cache.zig`, `src/ir.zig` (role and name-table compile fixes only) | **yes** | A |
| CP5 Matcher and witness through HIR and monomorphization | 6 | Side table, `CallTarget.witness`, `impl_witness_tables`, operator roles, `deferred`; delete every §1.2 row in these files; staged refresh by `ImplId`; `admitLate` wiring; reflection and memory-manager selection via the registry. Greens: U12, U13, E4, E6. | `src/types.zig`, `src/hir.zig`, `src/monomorphize.zig`, `src/compiler.zig`, `src/macro_eval.zig`, `src/builder.zig` | **yes** | A (+C share) |
| CP6 Namespace split and witness symbols | 4 | Impl groups unspliced; `__impl_` symbols; reserved vtable module namespace; rewrite rules 2 and 3; doc fixes. Greens: N1-N5, S13, S14, U19. | `src/hir.zig`, `src/ir.zig`, `src/zir_builder.zig`, `src/collector.zig` (reservation), `test/zap/union_tuple_payload_test.zap`, `lib/{integer,float,atom,bool}/stringable.zap`, `lib/socket/stream.zap` | **yes** | A (+C) |
| CP7 Exact existential identity in IR | 6 | `protocol_box {instance}`, op payloads, no pass-through, vtables per (instance, ImplId), TypeStore slot types, walkers, §4.13 IR deletions, rescue lowering. Greens: E1, E2, E5, U14. | `src/ir.zig`, `src/arc_drop_insertion.zig`, `src/arc_liveness.zig`, `src/arc_ownership.zig`, `src/ctfe.zig`, `src/generalized_escape.zig`, `src/interprocedural.zig`, `src/receive_reset.zig`, `src/region_solver.zig`, `src/compiler.zig` (dump) | **yes** | A |
| CP8 Ownership from the witness | 2.5 | §4.8; adapters by group id. Greens: E3, §5.6 Tracking cells. | `src/ir.zig`, `src/zir_builder.zig`, `src/arc_ownership.zig`, `src/arc_param_convention.zig` | **yes** | A |
| CP9 Header v2 and checked dispatch | 2.5 | §4.9 (CD-16 extended or absorbed). Greens: U15, U16, TEST-04b written. | `src/runtime.zig` (Lane B share), `src/zir_builder.zig`, `src/ir.zig` | **yes** | A (+B) |
| CP10 Verifier | 2 | §4.10, its two wiring points, U17; fixes for any pass the verifier catches | `src/protocol_witness_verifier.zig` (new), `src/compiler.zig`, `src/root.zig` | **yes** | A |
| CP11 Matrix, performance, critic | 4 | §5.7 cells; §7 paired measurements; the three-lens critic (security, correctness/ownership/failure atomicity, performance/compile-time); user-owed full suite and zir-test batch recorded | evidence only | no | A / C |
| Defect absorption | 8 | Spread over CP3-CP11 (the scoping's 1-3 defects per checkpoint) | — | — | A |

Total: about 55.5 days. The scoping range is 35-60. About 10 days (CP1a, CP-FORK, CP2a, CP2b, CP-LIB) are outside the
spine and can start now.

Sequencing:
- **Now (Lane C), with no spine edits:** CP1a, CP2a, CP2b, CP-LIB and CP-FORK. They land as integration sets on the
  ledger tip under `parallel_landing_rule`.
  - CP2a is behavior-preserving: the registry is filled, but the spine still reads `graph.impls`.
  - CP2b is unwired.
  - CP-FORK lands only after a clean sweep against its archive, and its archive rebuild forces full re-verification
    for every lane.
- **Within the spine:**
  - CP3 before CP4, because the wildcards cannot go until conformance and constraint solving exist.
  - CP4 before CP5, because the matcher answers through `unify`.
  - CP5 before CP6, because symbols need witnesses.
  - CP6 and CP7 can interleave per file, but are verified as ordered sets.
  - CP8-CP10 follow CP7.
- **P0-15** starts its spine work after CP9 and consumes C1-C4 (§4.16).

---

## 7. Performance and compile-time plan (CD-20 interaction)

Expected costs:
- **Coherence.** O(Σ bucket²) scratch unifications. Buckets are keyed by (protocol, head), so every bucket in lib and
  test today has size 1, and each closure impl has its own head. The expected cost is linear in the number of impls.
- **Matching.** One hash lookup plus one memoized scratch unification per distinct (protocol instance, receiver). This
  replaces about 30 linear `graph.impls` and `program.impls` scans that compare strings, several of them per call per
  specialization. HIR's per-pass `ImplInfo` duplication (one copy per pass) disappears.
- **The type store's linear `addType` deduplication** (`types.zig:574-602`) makes every fresh-variable instantiation
  O(|types|). The memo bounds this to one instantiation per distinct pair, and CP11 measures it. P0-05 does not change
  `addType`; F9 records the scaling question for CD-20.
- **Conformance.** Linear in method clauses (297 in lib and test today).
- **The verifier.** One linear walk at each of its two wiring points.
- **Names.** The injective encoder frames composites with brackets, and lists and maps gain their element types. Symbol
  bytes grow; `artifact_size_bytes` is measured.
- **Runtime.**
  - Static dispatch is unchanged: a direct call to the witness, the same machine code as today's `Target.method`,
    except for symbol names.
  - Existential dispatch adds one null check, two 16-byte compares and two 32-bit compares of comptime constants,
    folded into one branch.
  - Box construction is unchanged.

Measurements:
- Ledger metrics `frontend_phase_ms`, `monomorphize_ms`, `protocol_dispatch_ns` and `artifact_size_bytes` on
  W0-COMPILE-GENERATIONS (cold_direct, warm_direct, snapshot_hit, daemon_incremental) and W0-MM-CODESIZE. The harness is
  `tools/security-remediation-baseline.sh`, and every run uses at least 5 paired, interleaved samples on an identical
  toolchain, target, optimize mode, manager and gate.
- Program metrics under `ZAP_PROFILE`: `protocol_impl_candidates`, `protocol_coherence_buckets_max`,
  `protocol_coherence_unifications`, `protocol_coherence_ms`, `protocol_select_calls`, `protocol_select_memo_hits`,
  `protocol_witness_calls_static`, `protocol_witness_calls_existential`, and `protocol_witness_verify_ms`.
- **Scaling fixtures:**
  - a generated project with 2,000 closure impls (bucket size 1) and 200 impls over 20 heads. Coherence and select time
    must be linear in impls;
  - a dependency adding 50 impls must not change the application's specialization count.
- **CD-20 witnesses.** Re-measure `rescue_literal_arms_test` and `socket_stream_test` in scoped manifest mode (both now
  abort with 134 per CD-20's shape re-record) at the P0-05 base and after CP5. `monomorphize_ms` must not rise, and the
  `isProtocolCall`/`mem.eql` share of the profile must fall to zero. P0-05 adds no budget, timeout or cap.
- **Microbench** `bench/protocol-dispatch/`, committed in CP1a so the base can be measured with the same code:
  - a boxed `Enumerable` consuming loop;
  - a boxed `Callable` call loop;
  - a static `Stringable.to_string` loop, expected identical to the base.
- **Machine-code identity.** ReleaseFast disassembly of a static protocol call and of an operator on `i64`, at the base
  and after CP6, expected identical apart from symbol names. The disassembly of `dispatch_next` must show the header
  compare in every mode.

Budget proposal for the reviewer (ledger policy: no unexplained regression; reviewer acceptance for any regression):
- `frontend_phase_ms` within +1% on the W0 fixture (the matcher is expected to improve it);
- `monomorphize_ms` no worse;
- `artifact_size_bytes` within +0.5%;
- `protocol_dispatch_ns` within +2 ns per call on aarch64-macos ReleaseFast;
- verifier time at most 1% of IR generation;
- linear scaling fixtures.

CP11 cannot claim the performance gate until the W0 baselines are captured (F11).

---

## 8. Open questions for the user

1. **Orphan rule (DEC-P0-05-ORPHAN-RULE).** Where may `impl P for T` be declared? Options:
   - (a) in the package that declares P **or** the package that declares T's head (stdlib owns the native heads `List`,
     `Map`, `String`, `Range`, the integer and float families, `Bool`, `Atom`, `Tuple` and `Function`)
     [recommended: it matches `docs/CORE_LANGUAGE_DESIGN.md` "Coherence Matters", it makes the V147 foreign-for-foreign
     case impossible, and every impl in lib, test and examples already satisfies it];
   - (b) only in P's package;
   - (c) only in T's package;
   - (d) the full Rust covered-type rule, where a local type among P's arguments also licenses the impl (more permissive,
     more machinery);
   - (e) no locality rule, global coherence only (a dependency could still claim a slot the application needs).
2. **`Target.method` access (DEC-P0-05-TARGET-METHOD-ACCESS).** Options:
   - (a) remove it. Protocol methods are reachable only as `P.method`, as operators, or through boxes. Inherent and impl
     methods of the same name coexist as distinct functions [recommended: this is the scoper's end state; only 3 call
     sites change, all `String.concat` in one test];
   - (b) keep `Target.method` as sugar for the unique witness when no inherent method of that name exists, with a
     diagnostic when it is ambiguous.

   Sub-question, impl helper functions:
   - (a) private to the impl and called bare inside it [recommended; 84 qualified call sites become bare];
   - (b) moved into the target struct as private inherent functions.

   And: a `pub fn` in an impl that is not a protocol method becomes a diagnostic (there are none today).
3. **Private impls (DEC-P0-05-PRIVATE-IMPL-VISIBILITY).** Options:
   - (a) remove the form: an `impl` without `pub` is a diagnostic [recommended: there are zero uses; it removes the
     split-dispatch class outright; Rust has no private impls];
   - (b) package-private: the impl still counts for coherence everywhere, but a use, dispatch, box or reflection from
     another package is a diagnostic "impl is private to package X". This needs a rule for generic code instantiated
     across packages;
   - (c) invisible outside the package, with no coherence participation (not recommended: it reopens V147).
4. **Overlap and specialization policy.** Options:
   - (a) no overlap. Two impls of one protocol conflict when their headers, protocol arguments included, unify after
     renaming. There is no specialization [recommended: it matches the design doc's "no overlap" and keeps witness choice
     unique and order-free];
   - (a') like (a), but protocol arguments are ignored (one impl per protocol and head; simpler, but it would reject
     `Convert(i64)` beside `Convert(String)` for one type);
   - (b) allow strictly more specific impls (specialization). This needs a specificity lattice and witness choice at
     monomorphization. Not recommended now.
5. **Package visibility of public impls.** Options:
   - (a) every public impl in the build graph participates (Rust-like). With (1a) and (4a) this is safe and
     order-independent [recommended];
   - (b) a package sees only impls from itself and its transitive dependencies. Witness choice then depends on the
     requester, which multiplies specializations and complicates reflection.
6. **Untyped and `any` positions in protocol signatures** (Arithmetic, Comparator, Concatenable, Membership, Updatable).
   Options:
   - (a) they are impl-determined holes, recorded per witness. A protocol instance with holes is static-dispatch-only, and
     boxing it is a diagnostic [recommended: no stdlib change];
   - (b) require full annotations in every protocol, which means adding type parameters to those 5 protocols and
     migrating their impls and callers.
7. **Self in a non-receiver parameter of a boxed protocol (object safety).** Options:
   - (a) such an instance is not boxable, and boxing it is a diagnostic [recommended];
   - (b) allow it with a runtime same-impl check on the argument (a new runtime failure mode).
8. **Attribute spelling for language roles.** The recommendation is `@protocol_role = "callable" | "error_value" |
   "arithmetic" | "comparator"` on the protocol declaration, mirroring `@native_type`. The alternative is any other
   spelling the user prefers. The mechanism is needed either way, because the compiler must stop naming these protocols.

---

## 9. Findings recorded, not fixed (outside P0-05, or owned elsewhere)

- **F1.** `typeIdMangledName` also names generic monomorphization specializations (`monomorphize.zig:5557-5577`). Its
  list and map element-blindness can make `f__List` collide for `[i64]` and `[String]`. The injective encoder (§4.1)
  fixes that as a side effect, and P0-05 claims no more than the protocol paths. `ir.mangledNameForArgZigType`
  (`ir.zig:590-670`) is a second, ZigType-based mangler "kept aligned" by hand. P0-05 removes its protocol uses. Its
  remaining uses belong to P1-02-A RESIDUAL-01/03.
  *Done with #98 and #155:* the second mangler is gone; `ir.instanceNameForZigTypes` names what an impl's source spells,
  with the same functions.
- **F2.** `structToImportName` and several emitters use 256-byte stack buffers and fall back to the original name on
  overflow (`zir_builder.zig:3238`, `:3332`, `:4223-4226`). This is P1-02-A RESIDUAL-03's long-name fixtures.
  *Done with the module naming (c54cbf62):* these buffers are gone. A name can have any length, and
  `test/type_name_test.zap` has a type whose name is longer than a file's name can be.
- **F3.** The P1-02-A emission barrier reports `DuplicateNativeSymbol` through `std.debug.print`, with no span
  (`zir_builder.zig:6455-6461`). This is P1-02-A RESIDUAL-06.
- **F4.** HIR builds an `ImplInfo` for every graph impl in every per-struct pass, and `compiler.zig:6899` and `:7162` merge
  the copies. P0-05 deletes this with `impl_witness_tables`. It is recorded because monomorphization's first-match scans
  depend on it today.
- **F5.** Desugar hardcodes source-level protocol names: `Membership` (`desugar.zig:1311`), `Updatable` (`:1593`),
  `Stringable` (`:3077`), `Enumerable` (`:3271`), `Error` (`:570`, `:860`, `:4864`) and `Callable` (`:2110`, `:2513`).
  `discovery.zig:1219` and `:1242` hardcode `Error`. They produce ordinary qualified source calls that resolve like user
  text, and P0-05 does not change them. They are CLAUDE.md name hardcodes for a later owner.
- **F6.** `builder.zig:2076` hardcodes `"Memory.Manager"`. It belongs to the memory-manager program; P0-05 only reroutes
  it to the registry.
- **F7.** Private protocols (`priv_protocol`) have no cross-package visibility rule. That is name resolution, not dispatch.
- **F8.** The `parallel_landing_rule` does not list `src/types.zig` in any lane, yet P0-05, P0-06, P0-07, P0-15 and CD-20
  all edit it. This spec treats it as spine, as the P0-06 spec does. The ledger should name it.
- **F9.** `TypeStore.addType` deduplicates by a linear scan of every type (`types.zig:593-597`), O(n) per insertion, which
  makes type creation quadratic overall. This is a CD-20 candidate cause. P0-05 bounds its own use by memoization and
  does not change `addType`.
- **F10.** Inventory commands, run at `20417270`:
  - impls: `grep -rn "^\s*\(pub \)\?impl \|^\s*priv impl " lib/` (52), and the same over `test/` (30 in 15 files);
  - protocols: `grep -rn "^\s*\(pub \)\?protocol [A-Z]" lib/ test/`;
  - clause, helper and qualified-call counts came from a read-only Python pass over `lib/**/*.zap` and `test/**/*.zap`,
    with no files written.

  The scoping's "14 protocols" counted two doc-comment lines. Its "29 impls in 41 files" could not be reproduced; 41 may
  count files that call protocol methods.
- **F11.** W0-COMPILE-GENERATIONS and W0-MM-CODESIZE are still `pending`. CP11's performance claim needs them first, as
  Lane C's first step.
- **F12.** The ledger scope for P0-05 omits files this spec touches. They should be added when the program enters
  `specifying`:
  - `src/main.zig`, `src/desugar.zig`, `src/build_cache.zig`, `src/root.zig` and `src/ctfe.zig`;
  - `src/arc_drop_insertion.zig`, `src/arc_liveness.zig` and `src/arc_param_convention.zig`;
  - `src/generalized_escape.zig`, `src/interprocedural.zig`, `src/receive_reset.zig` and `src/region_solver.zig`;
  - the two new modules;
  - `script_fixtures/**`, `bench/protocol-dispatch/`, and the `lib/` and `test/` files of §4.15.
- **F13.** The doc comments in `lib/integer/stringable.zap`, `lib/bool/stringable.zap` and `lib/socket/stream.zap`
  describe the namespace-flattening workaround as if it were intended behavior. CP6 corrects them (§4.15 rule 3).
