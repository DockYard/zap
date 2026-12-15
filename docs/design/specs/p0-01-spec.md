# P0-01 spec: recoverable raises as immediate, process-owned control flow

Design only: no code, ledger or test changes were made.
Anchors are at Zap HEAD `5cf3ec87` (branch `security/remediation-wave-4-p0-07-pattern-identity`) and fork HEAD
`c4120904` (branch `security/remediation-wave-4-p0-07-zir-inspection`).

Inputs read:
- ledger records P0-01, CD-05, CD-16, P0-10, P1-02-A (claim scope and residual work), P1-05-F, the performance
  baselines, `parallel_landing_rule` and `canonical_commands`;
- audit program P0-01, roadmap items RM01-001 and RM08-01, and verification packets V026, V199 and V361
  (`tmp/analysis/security-audit-2026-07-29/`);
- `docs/security-remediation/roadmap.md` (Wave 4, parallelism rules) and `README.md`;
- `tmp/analysis/campaign-scoping-2026-11-26/report.md` (P0-01, CD-05, P0-10 and P0-04 sections; lane plan);
- `docs/memory-manager-abi.md` §10.7 (the "Duty for P0-01" paragraph);
- `docs/error-system-research-brief.md`, the error-system and Phase-B memory notes, and
  `tmp/scratch/briefs/lane-a-queue.md` items 1 and 7;
- the code cited below.

Terms used below:
- A **region** is the protected body of one `try` expression. Its **landing pad** is the rescue dispatch that follows it.
- An **error edge** is the control transfer a raise takes. Every error edge has exactly one target: a region's pad in
  the same function, the function's own abnormal return (**propagate**), or the **process terminus**.
- The **raise record** is the runtime state that carries the raised `Error` box (and its origin trace) across an
  abnormal return, from the raising frame to the frame that catches it.
- The **process terminus** ends the current process because an error or fault reached its entry unhandled.
- **Transport** means the three compiler-only operations on the raise record: stash, take and terminate.

---

## 1. Current state

### 1.1 How a raise runs today

| Step | What happens | Where |
|---|---|---|
| Surface | `raise v` desugars to `raise_expr{ Kernel.do_raise(v) }`, with a String wrapped in `%RuntimeError{}`. | `src/desugar.zig:1844-1911`, `3511`, `3551-3552` |
| Lexical raise in `try` | HIR rebuilds the call as `Kernel.recoverable_raise(box)` and stamps it `Never`. The call **returns**. | `src/hir.zig:8376-8380`, `9609-9658` (comment at `9652-9655`: "The runtime fn still returns normally") |
| Raise outside `try` in a raising fn | `ret_raise`: stash, then `return error.ZapRaise`. | `src/hir.zig:8390-8394`, `9594-9601`; `src/zir_builder.zig:10528-10542` |
| Raise outside `try` in a non-raising fn | `Kernel.do_raise` → `:zig.Kernel.raise_with_kind` → `crashReport` → `RuntimeOs.abortProcess(1)`. The whole image ends. | `lib/kernel.zap:406-410`; `src/runtime.zig:20313`, `18977`, `18960` |
| `try` lowering | Lowers **every** body statement, then polls `Kernel.raise_occurred()` and branches. | `src/ir.zig:13558-13575` (loop at `13572`), poll at `13648` |
| Raising callee inside `try` | `unwrap_error_union(.route_to_handler)`: `callee() catch <sentinel>`. The rest of the body runs on the sentinel. | `src/ir.zig:2792-2806`, `18038-18043`, `20708-20713`, `20943-20948`; `src/zir_builder.zig:8576-8592` |
| Sentinel values | Empty List/Map, `null`, zeroed `ProtocolBox`, otherwise `@as(T, undefined)` (scalars and ordinary structs). | `src/zir_builder.zig:1868-1900` |
| Raising callee in `main` | `.abort_unhandled`: `catch Kernel.abort_recoverable_raise()`, emitted by name. | `src/zir_builder.zig:8594-8634`, `1938-1945` |
| Side channel | Four `threadlocal` slots: box, pending flag, error-return trace, trace flag. | `src/runtime.zig:1787`, `1795`, `1818`, `1823` |
| Stash | Overwrites the slot. No emptiness check, no release of a prior box. | `src/runtime.zig:20334-20355` |
| Take / peek | Take returns `ProtocolBox.none` when empty. Peek returns an unretained alias. | `src/runtime.zig:20371-20393` |
| Public surface | `recoverable_raise`, `raise_occurred`, `take_recoverable_raise`, `peek_recoverable_raise`, `abort_recoverable_raise`, `do_raise` and `raise/1` are ordinary `pub fn`s. | `lib/kernel.zap:385-495` |
| Raise facts | Keyed by the string `"<Struct>.<method>/<arity>"`. The struct prefix is normalized `.`→`_`. Any `main/1`, in any struct, is forced non-raising by name. | `src/types.zig:824-848`, `875` |
| Generic → specialization | The raise row is copied under two name prefixes. | `src/monomorphize.zig:754` (`copySpecializationRaisesRow`) |
| Protocol dispatch | Per-method raise joins exist only for parametric protocols (`Callable`). | `src/ir.zig:16870-16930` |

### 1.2 Processes and faults today

- `runQuantum` publishes only the process's manager context and its reduction counters
  (`src/runtime/concurrency/scheduler.zig:3824-3870`). The raise slots are never saved, cleared or restored.
- A self-exit records the reason, arms `pending_kill` and yields. The scheduler then tears down the suspended fiber
  without unwinding it (`scheduler.zig:2123-2127`; `abi.zig:5053`, `5233`). This is the existing mechanism a
  process-local terminus can reuse.
- Teardown (`scheduler.zig:4852-5040`) reclaims these resources: timers (0), the registered name (1b), the pid (2),
  drop-list destructors including sockets (4), blob and snapshot ledgers (4b), the receive arena (4c), the stashed
  correlated reply (5c, `pending_correlated_envelope`, field at `scheduler.zig:931`), the mailbox (6), envelope pages
  (7), the stack (8) and the whole private heap (9). It sends exit signals and DOWN messages (5b). It does **not**
  reclaim an envelope that a running receive popped and still holds in a Zig local.
- Spawn trampolines discard the entry's result: `_ = entry_function();` (`src/runtime.zig:9495`, `9574`).
- The root process's exit status is written only when `main` returns (`src/runtime.zig:9711-9740`). A root torn down
  by a signal reports status 0.
- Every unrecoverable sink ends the image: `match_fail` (`runtime.zig:20145`), `panic` (`20134`), `nil_access`
  (`20154`), and the receive kind and domain faults (`regionReceiveFault` at `7448`, `movedPayloadKindFault`;
  `@panic`).

---

## 2. Threat model (safe Zap only)

Assumptions:
- The attacker writes safe Zap (application code, a dependency or a macro expansion) or controls runtime input that
  selects a raising path in trusted code.
- Native code, the fork, the linker and libc are trusted.
- Concurrency is on by default on aarch64/x86_64 macOS and Linux. Same-address-space process isolation is the claim
  at stake.

| # | Defect and reachable shape | Evidence | Severity |
|---|---|---|---|
| T1 | **Continuation after a direct raise.** `try { if denied { raise E }; grant() }` runs `grant()` before the rescue. | `hir.zig:9652-9655`; `ir.zig:13572` then `13648`. V199: Debug and ReleaseSafe printed `SIDE_EFFECT_AFTER_RAISE` before `rescued`. | Critical (authorization bypass) |
| T2 | **Continuation on a fabricated value.** `try { d = Policy.authorize(req); if d.allowed { grant() } }`: the callee raises, `d` is `@as(Decision, undefined)`, and `allowed` depends on the optimize mode. | `ir.zig:18038-18043`; `zir_builder.zig:8589`, `1899`. V199: Debug `false`, ReleaseSafe/ReleaseFast `true`. | Critical |
| T3 | **Overwrite and leak.** Two raises in one body (reachable through T1): the second overwrites the first, the rescue sees the second, and the first box leaks. | `runtime.zig:20334-20336`. V199: `caught-second`, Tracking `LEAK size=40`. | High |
| T4 | **Forgeable public transport.** `Kernel.recoverable_raise(e)` called directly adds no raise effect but arms a landing pad. `Error.kind(Kernel.take_recoverable_raise())` on an empty slot dispatches through `box.vtable.?` and traps the image. Peek, then drop, then take is a use-after-free. `Kernel.do_raise(e)` and `Kernel.raise("m")` called directly are uncatchable whole-image aborts. | `lib/kernel.zap:385-495`; `runtime.zig:20371-20393`. V026 confirmed-current. | High |
| T5 | **Cross-process exposure (UAF).** The slots are per OS thread, while fibers multiplex on threads. Process A's unhandled terminus peeks, then calls a user `Error.kind` that yields (`receive_raw`). Process B on the same core runs `try { nil } rescue { s -> … }`: its poll sees A's flag, takes A's box (owned by A's private manager) and releases it in the arm. A resumes and `Error.message` dereferences the freed inner. Variant: a stash left in thread state by a process that exits is visible to the next process on that worker. | `runtime.zig:1787-1823`; `scheduler.zig:3824-3870`; `lib/kernel.zap:426-428`, `494-496`. V361 and V026 confirmed-current. | Critical |
| T6 | **One process's error ends the program.** Every unhandled raise, unmatched `case`, `panic`, nil access and receive kind fault in any process calls `abortProcess(1)`. Supervision cannot contain it; it is a denial of service against every other process. | `runtime.zig:18960`, `20145`, `20134`, `20154`, `7448`; CD-05 (observed earlier through `spawn_monitor`, not re-executed). | High |
| T7 | **No defined terminus for a raising spawn entry.** A raising entry returns `anyerror!T` into `_ = entry_function()`. Zig rejects a discarded error union, so such a spawn fails to compile inside the runtime with a Zig error. | `runtime.zig:9495`, `9574`. Unverified; CP1 records the observed failure. | Medium (fails closed today; becomes high once T6 is fixed without this) |
| T8 | **An abnormal root exit reports success.** A root killed by a linked child's abnormal exit, by `Process.exit_with` or by a kill leaves `exit_status = 0`. After T6 is fixed, a child's raise that cascades to the root would exit 0. | `runtime.zig:9711-9740`; `scheduler_pool.zig:869-875` (no status). | Medium (CI false-green) |
| T9 | **Held envelope leaks when a decode is abandoned.** `receiveMessage` frees the envelope in a `defer` (`runtime.zig:7254-7262`; scalar receive at `9644-9650`). A process-local fault skips the `defer`. So does a kill observed at an allocation safepoint inside the decode walker (`procReductionTick`, `runtime.zig:19783-19790`). The envelope has left the mailbox, so teardown never sees it: a region witness or a flight hook (a Socket fd) is lost. | ABI §10.7 duty; `scheduler.zig` teardown steps 5c and 6. | Medium |
| T10 | **Leak when a raise propagates through a frame holding owned values.** `.propagate` lowers to Zig `try`, which returns at once. `arc_liveness` models the unwrap as an ordinary use/def with no exit edge (`arc_liveness.zig:4919`, `5143`), so releases of owned locals live across the call sit only on the normal path. | Expected red, unverified: no fixture holds an owned local across a propagating call (`test/fixtures/raise_cross_fn/three_deep.zap`). | Medium (unbounded in long-lived rescuing processes) |
| T11 | **Name-keyed facts and stale hardcoded names.** `Foo.Bar.f/1` and `Foo_Bar.f/1` share one raise key. A raising `Foo.main/1` loses its error-union ABI. The F04 sites are live defects: `zir_builder.zig:1944` names `abort_recoverable_raise__0`, but the injective encoding emits `abort__recoverable__raise__0` (this is REPRO-RAISE-TERMINUS-01). `ir.zig:22147` never matches `Kernel__recoverable__raise__1`, so `finishDivergentArm` (`ir.zig:14509`) classifies a recoverable re-raise arm as noreturn (Lane A queue item 7). | `types.zig:824-848`, `875`; `arc_param_convention.zig:5953`; `arc_liveness.zig:3622`; `hir.zig:9323`, `9344`, `9620`; `desugar.zig:3551-3552`; `runtime.zig:17623-17637`. | Medium (mostly fails closed; mis-classification is a miscompile risk) |
| T12 | **The error-matrix harness cannot see T11.** `run_error_matrix.sh` accepts any non-zero exit as `EXPECTED-ABORT(ok)` (`classify()`, lines 44-70). A compile failure on the missing terminus therefore passes as an intended abort. | `script_fixtures/run_error_matrix.sh:29`, `61-62`. | Low (test integrity) |

---

## 3. Target semantics

**S1. A raise is an abortive effect.** Evaluating `raise e` evaluates `e` to an `Error` value and then transfers
control immediately to exactly one handler:
- the landing pad of the innermost lexically enclosing `try` in the same function; otherwise
- the function's abnormal return, where the caller treats the call as raising at that call site (S2), recursively; otherwise
- the process terminus. After P0-01, termini exist only at process entries: the root `main`, spawn entries, and the
  image entry when concurrency is off.

No later expression, argument, condition, loop iteration, send, I/O or protocol call runs on the error edge.

**S2. A may-raise call has two successors.** The normal successor binds the payload. The abnormal successor has no
payload: no undefined, zero, empty, null or sentinel value exists on it. Later subexpressions belong to the normal
successor only.

**S3. Landing pad.** The rescue arms receive the exact `Error` that was raised, and it is the only one. Arms are
tested in order with the existing runtime type discrimination (#185). An unmatched error is re-raised to the next
handler after `after` runs.

**S4. `after`.** It runs exactly once on each of these exits:
- normal completion;
- completion of a rescuing arm;
- before a re-raise leaves the `try` (including the synthesized catch-all re-raise);
- therefore once in every frame an unhandled error propagates through.

It does not run when the process is terminated (kill, `Process.exit_with`, or a terminus reached by a classified
fault); Q5 asks the user to confirm. A raise inside `after` replaces the in-flight error, as in Elixir and Java; the
replaced box is released exactly once on the new error edge.

**S5. Process terminus.** When an error reaches a process entry:
1. The raise record is detached into the terminus frame **before** any user code runs. This is the V361 fix.
2. The reporting policy, written in Zap, renders `** (kind) message` plus the origin trace. The reporter is total: a
   raise or fault inside `Error.kind` or `Error.message` falls back to fixed text and does not recurse.
3. The process exits abnormally with the reason chosen in Q2. Links, monitors and supervisors are notified through
   the existing teardown (`scheduler.zig` step 5b).
4. Teardown reclaims every resource: the private heap, the mailbox, the held envelope (new), the blob and snapshot
   ledgers, sockets, the receive arena, the registered name and timers.
5. No other process observes any of this except through the exit signal or DOWN message.

The root process (and the image when concurrency is off) keeps today's observable behavior: the report, then image
exit with status 1 (Q6; Erlang halt model). A root that is ended by a signal also exits non-zero (fixes T8).

**S6. Classified faults use the same terminus.** `match_error`, `panic`, `nil_error`, `unreachable` and the receive
kind and domain faults end only the faulting process, with a runtime-classified kind. They are not rescuable (Q1).
Kernel invariant faults (heap corruption, Zig safety traps raised inside runtime code, signal faults, stack overflow)
remain whole-image; Wave 6 owns classifying those.

**S7. Transport.** The record is pending only between the stash in the raising frame's abnormal return and the take
in the catching frame (or the terminus). That window contains no user code, no allocation and no yield. A stash
requires an empty record; a take requires a present record with the same origin. The record lives in process state
(the PCB), never in thread state.

**S8. The `raise` keyword is the only source construct.** No Zap declaration and no `:zig.` path reaches stash, take
or terminate.

**S9. Concurrency off.** The image is the process. The semantics are the same; the record lives in image state.

### 3.1 Comparison with Elixir and BEAM

| Topic | Elixir / BEAM | Zap after P0-01 |
|---|---|---|
| Raise | Non-local transfer to the nearest `rescue`; nothing after it runs. | Same (S1, S2). |
| Uncaught in a process | The process dies with `{exception, stacktrace}`; the VM logs it; links and monitors are notified. | The process dies; the Zap reporter prints; reason per Q2 (atom-only reasons today). |
| Init process dies | The VM halts. | The root dies and the image exits 1 (Q6). |
| `after` on an exit signal | Not run (asynchronous kill). | Not run (Q5). |
| Self `exit/1` | An exit-class exception: `catch` can intercept it and `after` runs. | `Process.exit_with` stays non-catchable; not changed here. |
| MatchError / CaseClauseError | Rescuable exceptions. | Process-local faults, not rescuable (Q1). |
| Heap on death | Freed wholesale. | Freed wholesale (manager teardown). |
| Exception during the crash report | Logger isolation. | The reporter is total and the terminus is not re-entrant (S5.2). |

---

## 4. Design

The program has four pieces:
1. **explicit error edges and landing pads** (SPINE);
2. **a process-owned raise record** (RUNTIME);
3. **a process terminus shared with the classified faults** (RUNTIME; CD-05 folded in);
4. **a compiler-only transport** with no stdlib names in the compiler (SPINE plus front end).

### 4.1 SPINE half (Lane A)

**HIR (`src/hir.zig`).**
- `TryRescueHir` gains `region: RegionId`, a function-local id minted by `buildTryRescue`.
- `raise_occurred_call` and `take_raise_call` are deleted, along with `buildKernelZeroArgCall`
  (`hir.zig:9341-9360`) and `buildDoRaiseCallForReraise` (`9321-9338`).
- `raise_expr` lowers to a new `raise: RaiseHir { value: *Expr }` node, typed `NEVER`, whose value is the
  `Error`-typed expression. Boxing uses the existing `box_as_protocol` path.
- `buildRecoverableRaise` and `buildRetRaise` are deleted. The decision between a region, propagation or an error is
  made in IR (next item), not by rebuilding a Kernel call.
- The synthesized re-raise arm becomes a `RaiseHir` over `error_local`.
- `current_function_emits_error_union` stays; it is now computed from identity (§4.4).

**IR (`src/ir.zig`).** The IR stays structured (nested instruction lists). Error edges become explicit successors.
- `ErrorUnionUnwrapMode {propagate, route_to_handler, abort_unhandled}` is replaced by
  `ErrorEdge = union(enum) { propagate: EdgeDrops, to_region: struct { region: RegionId, drops: EdgeDrops } }`.
  There is no `terminate` edge in IR: termini exist only at process entries (§4.2).
- `unwrap_error_union` keeps its name and takes `edge: ErrorEdge`. `dest` is defined only on the normal successor.
- New instructions:
  - `raise_to_region { region, box, drops }`: a noreturn terminator, used for a lexical raise inside a region;
  - `raise_take { dest }`: the first instruction of a `to_region` edge body; produces the owned box;
  - `raise_stash { box }`: only immediately before `ret_raise`.

  `ret_raise` keeps its role but carries `drops`.
- `lowerTryRescue` is rewritten as: region body; pad receiving the box; rescue dispatch; `after` on the fall-through
  exit and spliced before each re-raise (the existing splice model, `spliceAfterBeforeTail`, `ir.zig:14559`).

  This deletes:
  - the NEVER fast path (`13576-13645`);
  - the `typed_undef` dead-edge machinery (`13720-13826`);
  - `finishDivergentArm`'s recoverable-sink branch (`14509-14544`);
  - `instructionsEndInRecoverableRaise` (`14073`);
  - `recoverable_raise_sink_call_name` (`22147`).
- `in_try_body` (`ir.zig:5969`) becomes a region stack. The three unwrap-mode selection sites (`18038`, `20708`,
  `20943`) choose `to_region(top)` or `propagate`.
- A may-raise call in a function that has neither an enclosing region nor a raise-carrying ABI can no longer occur:
  `main` and entries now carry the ABI (§4.2), and a callback whose ABI cannot carry the error is a compile error
  (Q7).

**ZIR (`src/zir_builder.zig`).** The fork primitives already exist at `5122bbb4cf`:
`zir_builder_reserve_block`, `zir_builder_emit_break`, `zir_builder_finish_block` and
`zir_builder_emit_catch_with_body`, the last with `else_is_noreturn` (fork `src/zir_api.zig:4998-5025`, `5191-5215`).

```
try_blk: {                                  // reserve_block; result = joined type
    const box = pad_blk: {                  // reserve_block; result = ProtocolBox
        // body
        x = callee() catch { <drops>; break :pad_blk raise_take(); }   // catch_with_body, noreturn else
        if c { <drops>; break :pad_blk e_box; }                          // raise_to_region (no stash)
        break :try_blk body_value;                                       // normal completion
    };
    // landing pad: rescue dispatch over `box`; arms `break :try_blk v` or re-raise
};
```

- A propagate edge with an **empty** drop list lowers exactly as today (`emit_try`). Tail-call and loopify
  recognition (`ir.zig:9635`, `9924`) are unchanged: a tail call has no owned locals live across it (verifier rule V17).
- A non-empty propagate edge lowers to `catch_with_body { <drops>; ret_error }`.
- `ret_raise` lowers to `<drops>; RaiseTransport.stash(box); ret_error`. The drops run before the stash, so the
  pending window covers only stash-to-return.
- These are deleted: `emitReleaseSafeCatchValue` and its helpers (`1838-1932`), `emitAbortRecoverableRaise`
  (`1930-1945`), the `.route_to_handler` and `.abort_unhandled` arms (`8576-8634`), and the `recoverable_raise`
  stash comments.
- A fork change is **expected not to be needed**. It is needed only if Sema rejects a `break` to an outer reserved
  block from a captured `catch_with_body` else-body. In that case Lane C lands a generic fork primitive first, per
  `fork_change_policy`.

**Transport lowering.** `raise_stash`, `raise_take` and the entry-terminus call lower to runtime-namespace functions
(`zap_runtime.RaiseTransport.*`). This follows the precedent of `match_fail` lowering to `zap_runtime.Kernel.*`
(`zir_builder.zig:10486-10520`). These are runtime (Zig) names; no Zap stdlib name is involved. Sealing them against
source is Q4.

**Raise facts keyed by identity (`src/types.zig`, `src/monomorphize.zig`, `src/hir.zig`, `src/ir.zig`).**
- `inferred_raises` and `raises_call_edges` are re-keyed from the string key to the canonical function identity
  (scope `FunctionFamilyId`; specializations map through monomorphize's `source_group_id`).
- `raisesRowKeyString`'s `.`→`_` normalizer (`types.zig:824-848`) is deleted, together with the
  `functionEmitsErrorUnion` and `calleeRaises` prefix re-derivations (`hir.zig:9365-9410`, `ir.zig:6837-6870`).
- `copySpecializationRaisesRow`'s two-prefix seeding is replaced by identity inheritance.
- The `main/1` name exception (`types.zig:875`) is deleted. The root entry is identified by the entry identity the
  driver already selects (`main.zig` `rootEntryIrSymbol`), and it now carries the raise ABI like any other function.

**Raising protocol dispatch.**
- `computeCallableInstantiationRaises` (`ir.zig:16870`) extends from parametric protocols to every protocol. A
  method slot is raising when any impl's method raises; the existing Callable join, applied generally.
- Vtable rendering and dispatch sites read that join, so a raising `Error.message` override becomes a may-raise
  dispatch.
- CP1 records today's behavior for a raising non-parametric impl, which is unverified (expected: a vtable type
  mismatch).

**ARC re-derivation.**
- `arc_liveness.zig` gains abnormal successors:
  - `to_region`: successor = the region's pad (live-in = the pad's live set);
  - `propagate` and `ret_raise`: successor = function exit.
- `arc_drop_insertion.zig` fills each edge's `drops` with the owned locals that are live at the edge and not live at
  its successor. The box is excluded: it is moved by `raise_to_region` and `raise_stash`.
- Side-channel special cases are retired:
  - `sideChannelStashBuiltinArg`'s `Kernel.recoverable_raise` arm (`arc_liveness.zig:3622`) and its tests
    (`4206-4370`);
  - the stash-promotion block in `arc_param_convention.zig` (`987-1010`, test `5938-5995`);
  - the `.ret_raise` and `.unwrap_error_union` arms in `arc_ownership.zig` (`1877`, `1955`) and
    `generalized_escape.zig` (`661`, `720`), which are rewritten for the new instructions.
- The box keeps the per-arm release model (`ir.zig:13694-13718`, `emitRescueBoxRelease` at `14475`). `raise_take` is its owned producer. Catching arms
  release it; re-raise arms move it.

**Pass ripple.** The new instructions and the `ErrorEdge` payload must be handled by:
- the ARC passes: `arc_liveness`, `arc_drop_insertion`, `arc_ownership`, `arc_param_convention`, `arc_verifier`,
  `generalized_escape`;
- the analyses: `region_solver`, `uniqueness`, `ctfe` (a raise during CTFE stays a compile-time diagnostic),
  `concurrency_verifier`, `lambda_sets`, `interprocedural`, `analysis_pipeline`;
- `contification_rewrite`: a contified callee's abnormal exits map onto the call site's `ErrorEdge`. A red covers a
  raise inside a contified local function inside `try`;
- `monomorphize`: `RegionId`s are function-local and are cloned with the body;
- `compiler.zig`: verifier wiring.

**Verifier (`src/arc_verifier.zig`).** New rules, numbered V13 to V20. V12 is reserved by Lane A's parked B1(b)
work; the final numbers are assigned at implementation.
- **V13.** Every may-raise instruction carries exactly one `ErrorEdge`. No raising call result is used without one.
- **V14.** A `to_region(R)` or `raise_to_region(R)` targets a region that encloses it in the same function.
- **V15.** No instruction follows a noreturn terminator in its list. This rejects a returning `Never` edge.
- **V16.** `raise_take` appears only as the first instruction of a `to_region` edge body. `raise_stash` appears only
  immediately before `ret_raise`. This is the phase-consistent provenance check: no other position can mint transport.
- **V17.** Every owned local live at an abnormal edge is released or moved exactly once on that edge. A propagate
  edge in tail position has an empty drop list.
- **V18.** The raised box is consumed exactly once on every path.
- **V19.** No `typed_undef` value flows from a may-raise call's result. (The backend has no sentinel emitter left;
  this rule guards against a re-introduction.)
- **V20.** A HIR expression typed `NEVER` lowers to a noreturn terminator or to a call whose ZIR return type is
  `noreturn`.

**Spine files:** `src/hir.zig`, `src/ir.zig`, `src/zir_builder.zig`, `src/monomorphize.zig`, `src/types.zig`,
`src/arc_liveness.zig`, `src/arc_drop_insertion.zig`, `src/arc_ownership.zig`, `src/arc_param_convention.zig`,
`src/arc_verifier.zig`, `src/generalized_escape.zig`, `src/region_solver.zig`, `src/uniqueness.zig`, `src/ctfe.zig`,
`src/contification_rewrite.zig`, `src/concurrency_verifier.zig`, `src/lambda_sets.zig`, `src/interprocedural.zig`,
`src/analysis_pipeline.zig`, `src/compiler.zig`.

### 4.2 RUNTIME half (Lane B)

**Raise record.** `src/runtime/concurrency/process.zig` (PCB at `418`):

```zig
pub const RaiseRecord = struct {
    box: ProtocolBox = .none,
    pending: bool = false,
    origin_pid_bits: u64 = 0,          // pid incl. generation
    origin_manager: ?*anyopaque = null, // the binding's manager context
    trace: ?*TraceBuffer = null,        // origin error-return trace (kernel-pooled, see below)
    terminating: bool = false,          // terminus re-entry guard (S5.2)
};
```

- The record lives in `ProcessControlBlock` and is cleared at `ProcessControlBlock.init` and at recycle.
- When concurrency is off, a single image-state `RaiseRecord` owned by the driver thread replaces it.
- The four threadlocals (`runtime.zig:1787-1823`) are deleted.
- The 64-frame trace (`BACKTRACE_MAX_FRAMES`, `runtime.zig:17134`) is about 520 bytes. To keep it out of every PCB it
  is taken from a kernel-pooled buffer at stash. That pool is backed by the page allocator, like the envelope pool, so
  taking from it is not a process-heap allocation, does not tick a reduction, and keeps S7's no-yield window. The
  buffer is returned at take, at the terminus and at teardown.
- When the pool is exhausted the record carries no trace and the report says so. This degrades diagnostics only;
  semantics are unchanged.
- The alternative (an inline trace, which grows every PCB) is measured in §10.

**`RaiseTransport`** (a runtime namespace in `src/runtime.zig`; compiler-only, see Q4):
- `stash(box)`: requires `!pending`, otherwise a kernel invariant fault. It records the box, origin pid, manager and
  trace.
- `take() ProtocolBox`: requires `pending` and a matching origin, otherwise a kernel invariant fault. It clears the
  record and returns the box.
- `terminateFromEntry() noreturn`: the entry terminus (below).

The current record is resolved by one function, `currentRaiseRecord()`:
- on a core, the running process's PCB (through the existing current-context lookup, `abi.zig` `zap_proc_current`);
- on a blocking-pool worker, the record whose blocking op is running. `runBlockingPhase` (`scheduler.zig:4027`)
  publishes it next to the manager context it already publishes. P0-09 later re-bases this on its shared
  execution-context publication;
- with concurrency off, the image record;
- anywhere else, a kernel invariant fault.

Delete `Kernel.recoverable_raise`, `raise_occurred`, `take_recoverable_raise`, `peek_recoverable_raise`, `raise` and
`raise_with_kind` (`runtime.zig:20294-20393`), and the raise entries of `isRaisePlumbingSymbol` (`17623-17637`). The
transport captures its trace with a fixed skip, so no Zap plumbing frame exists to suppress by name.

**Process terminus** (`src/runtime.zig` plus `src/runtime/concurrency/{scheduler,abi,crash_report,signal}.zig`):
- **Raise terminus** (`terminateFromEntry`):
  1. Take the record into the frame, so the box becomes a local owner, and set `terminating`.
  2. Call the Zap reporter through the compiler-published root declaration (Q3). It renders the report and returns
     the reason atom.
  3. On a non-root process, call `exit_with_reason(abnormal, reason)` through the existing yield-then-teardown path
     (`zap_proc_exit_reason`, `abi.zig:5233`). On the root process, or with concurrency off, write the report and
     exit the image with status 1 (Q6).
  4. If the terminus is re-entered while `terminating` is set (a fault inside the reporter), print one fixed line and
     exit with the fault's reason.
- **Fault terminus** (CD-05): `match_fail`, `panic`, `nil_access`, `regionReceiveFault` and `movedPayloadKindFault`
  render through today's renderer and then take the same exit path, with the reason interned from the runtime's
  existing kind string (see the P0-10 interface).
  - `crashReport` splits into render-only and image-exit halves, so a non-root process does not call `_exit`.
  - `ExitReason` (`scheduler.zig:344`) gains `faulted`, used for counters, trace events and the kernel crash-report
    sink.
- **Spawn and root trampolines** (`runtime.zig:9490`, `9569`, `9725-9740`; `RootProcessMainResult` at `9669`) accept
  `anyerror!T` and call `entry() catch RaiseTransport.terminateFromEntry()`. When concurrency is off, the generated
  `main` does the same (§4.3).
- **Root status (T8).** The root's `ExitStatus` reaches the driver: `onProcessExitHook` (`scheduler_pool.zig:869`)
  and the simulator's `runUntilRootExits` record it. `runRootProcessMain` returns 1 for an abnormal category.

**Envelope custody (T9; ABI §10.7 duty).** `ProcessRecord.pending_correlated_envelope` (`scheduler.zig:931`) is
generalized into one slot: an envelope that this process holds outside its mailbox.
- `receiveMessage`, `takeCorrelatedMessage` and `receiveScalarMessage` register the envelope immediately after the
  pop and clear the slot when they free it.
- Teardown step 5c reclaims whatever the slot holds: a region through its witness, a flight through its hook, a
  signal payload through the seam.
- This covers faults and kills during a decode. It is the "park on the PCB" option the duty allows, chosen over "free
  on the fault path" because a kill at a walker safepoint has no fault path.

**Runtime files:** `src/runtime.zig`, `src/runtime/concurrency/process.zig`, `scheduler.zig`, `abi.zig`,
`scheduler_pool.zig`, `deterministic_mn.zig`, `crash_report.zig`, `signal.zig`, `docs/memory-manager-abi.md` (§10.7:
the duty discharged; the interim text replaced).

### 4.3 Front end, entry glue and Zap source

- **Reporter binding (Q3a recommended).**
  - `lib/kernel.zap` declares one `pub fn report_unhandled_raise(error :: Error) -> Atom`, carrying `@doc` and a
    language-role attribute (spelling decided at CP6).
    - It calls `Error.kind` and `Error.message` under `try`/`rescue` (falling back to `:raised` or `"<message raised>"`).
    - It renders through a runtime renderer primitive that takes the kind and message strings plus the record's trace.
    - It returns the reason (Q2).
  - The collector (`src/collector.zig`, Lane C):
    - admits the role only from the trusted stdlib package (P1-02-A trusted module identity);
    - rejects a duplicate claim or a missing role with a located diagnostic;
    - resolves the role by declaration identity.
  - `zir_builder` publishes the resolved function to the runtime through one root declaration. This follows the
    `zap_runtime_instrument_map_override` precedent (`runtime.zig:956-966`) and the injected `panic` decl
    (`zir_builder.zig:1649`). It is a runtime ABI constant, not a Zap name.
- **Entries.** `emitRootProcessMainWrapper` (`zir_builder.zig:1619-1645`) and the concurrency-off `main` accept a
  raising user entry: an error-union `zap_root_process_main` caught by the runtime trampoline or by the generated
  wrapper's `catch_with_body`.
- **Deletions in Zap.** `lib/kernel.zap` deletes `recoverable_raise`, `raise_occurred`, `take_recoverable_raise`,
  `peek_recoverable_raise`, `abort_recoverable_raise`, `do_raise` and `raise/1`. The `raise` keyword is the only
  surface. Docs are updated in `lib/error.zap` (`RuntimeError` doc at `90-120`) and in `lib/process.zap` (exit
  reasons for raised and faulted processes on `spawn`, `spawn_link`, `spawn_monitor` and `monitor`).
- **Desugar** (`src/desugar.zig`, Lane C): `raise v` becomes `raise_expr{ value = v }`, with no `Kernel.do_raise`
  wrapper (`buildDoRaiseCall` and its do_raise matcher, `3530-3570`, deleted). The String→`RuntimeError` wrapper stays unless Q3a+ is chosen.
- **Sealing (Q4).** A source call `:zig.RaiseTransport.*` fails with a generic compiler-only-intrinsic diagnostic.
- **Fork.** Promote `5122bbb4cf` onto a fork base branch (Lane C prerequisite). No other fork change is expected
  (§4.1).

### 4.4 What the CFG migration needs from P1-02-A identities

1. **May-raise facts keyed by canonical function identity.** Today's string key re-introduces exactly the
   dotted/underscore collision P1-02-A removed from symbols (`Foo.Bar` versus `Foo_Bar`). The new key is
   `FunctionFamilyId` plus a specialization id.
2. **The entry identified by identity, not by the name `main/1`.**
3. **Raise decisions at call sites follow the identity the call resolved to.** HIR `.direct` targets already carry a
   group id. `.named` targets resolve through the injective name path, which P1-02-A made safe by construction.
   P0-01 does **not** need RESIDUAL-01 (direct-ID generated calls), but it must not add a new name-keyed lookup:
   `resolveNamedHirGroup` and `findNamedHirGroupIn` are reused as they are.
4. **Region ids are compiler-minted and function-local.** They are not derived from names and are remapped when
   monomorphize clones a body.
5. **Rescue bindings and `error_local` use compiler-minted BindingIds** through the existing `synthetic_references`
   path (`hir.zig:3856`), so a macro cannot capture the landing-pad box.
6. **The reporter role resolves by declaration identity** from the trusted stdlib (Q3a), never by a name string.
7. **Any new compiler-generated declaration** (none is planned) would go in the reserved generated namespace with a
   `DeclOrigin`.

### 4.5 Interfaces with other programs

- **P0-10** (coordinates; P0-10 requires P0-01):
  - P0-01 delivers the `ErrorEdge` and drop-list representation that P0-10's receive-reset proof consumes. V13-V20
    are structured so that P0-10 can add its "privileged op after early exits" rule over the same edge set.
  - The fault reason atoms (`:match_error` and the others) are interned by the runtime from its existing kind
    strings. If P0-10's trusted-startup reason-atom install lands first, the terminus reads atoms from it instead.
    Both programs must agree on one source.
- **P1-05-F.** The compiler-only primitive class is used for the transport (Q4).
- **P0-09.** The record's box and trace are GC roots. The pending window has no allocation, so no collection can run
  inside it. During the terminus the box is a stack local (P0-09's stack provider). The `currentRaiseRecord()`
  blocking-worker publication folds into P0-09's execution-context publication.
- **P0-04.** Blocking ops may rescue internally (record resolution on the pool thread). A raise escaping a blocking
  entry is a compile error (Q7a). A fault terminus reached off-core is a kernel invariant fault until P0-04 makes it
  process-local after re-attach.
- **P0-15.** A failed checked unwrap is a raise through this edge model (P0-15 depends on P0-01).
- **P0-02.** Its kind-specific flight takes reuse the fault terminus and envelope custody.
- **CD-16.** It lands first; the three repro suites cannot compile without it.
- **Lane A queue item 1.** It respells the two stale literals through the encoder. Land it before P0-01 starts, so
  that the repro suites and `unhandled_cross_fn.zap` reach runtime and P0-01's reds fail for the right reason. P0-01
  then deletes those call sites (CP3/CP6).

---

## 5. CD-05 decision: fold into P0-01

Recommendation: **fold CD-05 into P0-01** as repro case `P0-01-REPRO-MATCH-ERROR-CONTAINMENT-05`, merge its scope
paths (`crash_report.zig`, `signal.zig`, `lib/process.zap`, and the new `test/concurrency/process_raise_test.zap`
standing in for `process_match_error_test.zap`), and retire CD-05 with a `folded_into: P0-01` note.

Reasons:
1. **Same mechanism.** CD-05 needs "end the current process, from an arbitrary point inside a quantum, with a report,
   reclaiming everything". That is exactly the process terminus P0-01 must build for unhandled raises (S5). Building
   it twice is forbidden duplication.
2. **Same risk.** The scoper's main CD-05 risk ("a fault mid-quantum is not at a suspend point") is the same problem
   P0-01 solves with the yield-then-teardown exit plus envelope custody.
3. **Same files** (`runtime.zig`, `scheduler.zig`, `crash_report.zig`, `signal.zig`), and Lane B already schedules
   them together ("P0-01 runtime half + CD-05").
4. **Same duty.** ABI §10.7 assigns the receive-fault custody duty to P0-01. That fault is a CD-05-class sink.

What stays out: whether `try`/`rescue` should catch `match_error` (Q1). Recommendation: not in P0-01.

Cost: about 1.5 days inside CP2, against CD-05's standalone 3-7 days.

---

## 6. Invariants

| # | Invariant | Enforced by |
|---|---|---|
| I1 | A `Never`-typed expression lowers to a noreturn instruction and nothing follows it. | V15, V20 |
| I2 | Every may-raise instruction has one explicit edge: `to_region(R)` with R enclosing, or `propagate` in a raise-carrying function. Termini exist only at entries. | V13, V14 |
| I3 | No synthetic success data: on the abnormal successor the call's result is never defined or read. | V19; construction |
| I4 | Single pending record: pending only inside the window; stash-on-occupied and take-on-empty are unreachable kernel faults. | runtime asserts; K1, K2 |
| I5 | The record is reachable only from its PCB (or the image when concurrency is off), migrates with it, and is cleared at recycle. | K3-K5 |
| I6 | The box is detached before any user `Error` method runs. | terminus code; P7 |
| I7 | Every owned local is released or moved exactly once on every path, including abnormal edges. The box is consumed exactly once. | V17, V18; Tracking cells |
| I8 | `after` runs exactly once on normal, rescued, re-raised and propagated exits, and never on terminated exits. | Z-AFTER cells |
| I9 | A raise or classified fault in a non-root process ends only that process; every resource is reclaimed exactly once; exactly one exit signal or DOWN per link or monitor. | K6, K7; P-cells |
| I10 | An abnormal root exit gives a non-zero image status. | K8; S-ROOT cells |
| I11 | No source path names transport; no compiler source names a Zap raise declaration. | Q4 diagnostic; guard test C6 |
| I12 | Raise facts are keyed by function identity; entry status by entry identity. | C4, C5 |
| I13 | Every envelope off the mailbox is owned by exactly one of: the PCB custody slot, or freed. | K6 |
| I14 | The pending window contains no user code, allocation or yield: drops before the stash, release paths free of safepoints. | review plus a source-audit unit test over `procReductionTick` callers |

---

## 7. Test plan

A "red" compiles against the P0-01 base and fails by assertion, wrong output or abort. A red that cannot compile at
the base is recorded as such. Test names stay fixed when a later checkpoint renames an API.

### 7.1 How each claim is proven

| Claim | Configuration | Evidence |
|---|---|---|
| No continuation, no synthetic payload, first error wins (T1-T3) | Concurrency on: Zest uses the root mailbox as the effect log. Concurrency off: script fixtures compare stdout. | The effect never recorded; the rescue sees the first kind. |
| Exactly-once cleanup on normal, caught, propagated, re-raised and `after` paths (T10, I7, I8) | **Concurrency off, `Memory.Tracking` manifest.** Tracking leak evidence needs concurrency off: Process operations are compiled out, and Tracking's teardown counts a faulted process's abandoned frames as survivors. | Zest `assert_no_leaks` and `assert_no_memory_faults` per scenario, plus an empty deinit report under `ZAP_LEAKS_FATAL`. The same suites run under ARC with concurrency on for behavioral parity. |
| Rescue-and-continue inside a process | Concurrency on, ARC manifest, a child spawned with `Memory.Tracking` that loops 1000 raise/rescue/propagate iterations and then exits **normally** | At a normal exit, survivors are real leaks. CP1 confirms that per-spawn Tracking teardown reports through the leak sink; if it does not, the child sends `live_allocation_count` deltas to the parent. |
| Process-local termination and reclamation (T6-T9, I9) | **Concurrency on** (process faults need processes), ARC manifest plus per-spawn ORC, Arena, Tracking and GC children | Kernel and runtime accounting, not Tracking's report (a faulted heap is reclaimed wholesale by design): live process count back to baseline, envelope pool outstanding 0, custody reclaim count, blob live refs 0, socket peer sees EOF, monitor sees one DOWN with the reason, a sibling keeps working. Plus `leaks --atExit` on the ARC image (macOS), as in prior Lane A evidence. |
| No cross-process observation while Error methods yield (T5) | Concurrency on, seeded scheduler `ZAP_SCHED_SEED=<s> ZAP_SCHED_CORES=1`; then 2 cores for migration; a 64-seed sweep | B's try takes its normal edge; A finishes its own report; DOWN reason; no fault under Tracking children. |
| Root and concurrency-off termini (T8, Q6) | Both gates | Exit status, golden report text. |

### 7.2 Compiler unit reds (spine files; `zig build test -Dtest-filter='P0-01'`)

| id | Test | At base | After |
|---|---|---|---|
| C1 | `P0-01: a raise inside a try body ends the region with a branch to its pad` (IR of `try { raise E; f() }`) | RED: straight-line body, then the poll | The body list ends in `raise_to_region`; `f` is not emitted |
| C2 | `P0-01: a raising call inside try has a region error edge and no sentinel` | RED: `.route_to_handler` | `to_region(R)`; no `typed_undef` |
| C3 | `P0-01: a try landing pad polls no pending flag` | RED: `raise_occurred` call | No call |
| C4 | `P0-01: Foo.Bar.f/1 raising and Foo_Bar.f/1 pure keep separate raise facts` | RED: one key | Distinct |
| C5 | `P0-01: a non-entry main/1 carries its raises effect` | RED (`types.zig:875`) | Error-union ABI |
| C6 | `tools/raise_transport_name_guard_test.zig`: no `src/*.zig` names `recoverable_raise`, `abort_recoverable_raise`, `take_recoverable_raise`, `peek_recoverable_raise`, `raise_occurred`, `do_raise` (run with `zig test`, precedent `tools/synthetic_source_guard_test.zig`) | RED: 9 sites | Green |
| C7 | `arc_verifier: P0-01 rejects` five cases: an instruction after a raise edge; a may-raise call without an edge; an owned local unreleased on an abnormal edge; a double release across normal and abnormal edges; a region edge to a non-enclosing region | RED: rules absent | Each rejected |
| C8 | `P0-01: a raising protocol impl makes its dispatch slot an error union` (non-parametric protocol) | RED or compile error (recorded) | A joined, unwrapped dispatch |

### 7.3 Kernel and runtime unit reds

Kernel cells use `zig build test-kernel -Dtest-filter='raise state'`. Invariant faults are pinned through the
child-process harness in `panic_guards.zig`.

| id | Test | At base | After |
|---|---|---|---|
| K1 | `raise state: a stash into an occupied record is a kernel invariant fault` | RED: overwrites | Child dies with the exact diagnostic |
| K2 | `raise state: a take from an empty record is a kernel invariant fault` | RED: returns `none` | Diagnostic |
| K3 | `raise state: two processes on one core keep independent records across a yield` | RED: thread state shared | Independent |
| K4 | `raise state: a record follows its process across a core migration` (seeded, 2 cores) | RED | Follows |
| K5 | `raise state: a recycled PCB starts with an empty record` | RED or guard | Empty |
| K6 | `teardown: an envelope held mid-decode is reclaimed when the process ends` (fault and kill variants; region witness counter; flight hook counter) | RED: leak | Reclaimed exactly once |
| K7 | `teardown: a faulted process exits abnormally; links and monitors fire once; siblings run` | RED: no fault exit | Green |
| K8 | `root: an abnormally ended root yields a non-zero image status` | RED: 0 | 1 |
| R1 | `raise transport: take refuses a record whose origin pid or manager differs` (`runtime.zig` tests) | RED | Fault |
| R2 | `raise transport: the origin trace is released at take and at teardown` (adapts the existing ERT tests at `runtime.zig:34908-34963`) | Adapted | Green |
| R3 | `terminus: the reporter runs after the record is detached and a reporter fault does not recurse` | RED | Green |

### 7.4 Zest suites (new)

**`test/raise_cleanup_test.zap`.** Gate-agnostic, with no Process operations. Runs under Tracking with concurrency
off, and under ARC.

| id | Case | At base |
|---|---|---|
| Z-CL1 | Propagation through a frame holding an owned String, List, Map, struct and box | RED expected: leak (T10) |
| Z-CL2 | 1000 rescue-and-continue iterations keep the live count bounded | RED or guard |
| Z-CL3 | Nested `try`: re-raise to the outer region | Guard |
| Z-CL4 | Re-raise through `after` | Guard |
| Z-CL5 | A raise in `after` while propagating releases the first error once | Expected RED |
| Z-CL6 | Double raise in one body | RED: 40-byte leak (V199) |
| Z-CL7 | Raises caught from closure, Callable, protocol, generic, case/if arm, argument, `~>` step and contified local-function positions | Mixed |

**`test/concurrency/raise_control_flow_test.zap`.** Concurrency on. The effect log is
`Process.send(Process.self(), tag)`, then a zero-timeout receive after the `try`. The callee lives in
`test/concurrency/raise_policy_helper.zap` (a separate struct and file: "separately compiled").

| id | Case | At base |
|---|---|---|
| Z-CF1 | A direct raise, then a send: no send | RED |
| Z-CF2 | A raising callee, then a send | RED |
| Z-CF3 | The struct result of a raising callee is not read (V199 `Decision`) | RED, mode-dependent |
| Z-CF4 | Double raise: the rescue sees the first kind | RED: sees the second |
| Z-CF5 | A raise in the first argument: the second argument's send does not run | RED |
| Z-CF6 | A raise in an `if` condition | RED |
| Z-CF7 | A raise in a recursion or `for` body stops further iterations | RED or guard |
| Z-CF8 | Raises from closure, Callable, generic and protocol positions | RED |
| Z-CF9 | `after` runs exactly once on normal, rescued, re-raised and propagated exits (each `after` sends) | Guard |

Z-CF8's protocol case lives in its own file, `raise_protocol_dispatch_test.zap`, so that a compile failure at base
cannot hide the other cases.

**`test/concurrency/process_raise_test.zap`.** Concurrency on.

| id | Case | At base |
|---|---|---|
| P1 | A child's unhandled raise: DOWN with reason (Q2), parent survives | RED: compile failure (T7) or image abort |
| P2 | A trapping parent receives `{'EXIT', child, reason}` | RED |
| P3 | A non-trapping linked pair under a monitoring grandparent: both die, the grandparent sees both | RED |
| P4 | A supervisor restarts a raising child | RED |
| P5 | `match_error` in a child gives DOWN `:match_error` (CD-05) | RED: image abort |
| P6 | `panic` in a child | RED |
| P7 | **raise → yield → cleanup → survival** (F05 and V361): one seeded core; A's `Error.message` yields while B runs `try { nil } rescue { _ -> :stolen }` and then `try { raise B.E } rescue { e -> kind }`. B takes its normal edge, then rescues its own kind. A resumes, reports and exits; the monitor sees DOWN; the 64-seed sweep is clean. | RED |
| P8 | A child that holds a socket and a blob dies; the peer sees EOF; blob live count 0 | RED |
| P9 | A child whose `Error.message` raises during its terminus still exits process-locally with fallback text | RED |
| P10 | A receive kind fault in a child (a `Pid.of`-retyped Blob into `receive [i64]`) ends only the child; the flight is reclaimed once | RED: image panic |
| P11 | A callee raise rescued inside a `Process.blocking` entry | RED: no current process on the pool thread |

### 7.5 Script fixtures (new)

The runner is `script_fixtures/process_raise/` with `script_fixtures/run_process_raise_proof.sh`. It asserts exit
code and stdout/stderr; agents run it, and it never goes through `zig build zir-test`. The cases:
- **S-ROOT1.** An unhandled raise in `main` (both gates) gives exit 1 and the golden report text. At base: compile
  failure on the missing terminus, unless Lane A item 1 has landed.
- **S-ROOT2.** A root killed by a linked child's raise exits non-zero. RED: 0.
- **S-OFF1.** With concurrency off, an unhandled raise and a `match_error` each give exit 1 and the same text.
- **S-SEAL1.** A source call to `Kernel.recoverable_raise(e)`, a source call to `:zig.RaiseTransport.take()`, and a
  user declaration claiming the reporter role each give the generic diagnostic. RED: compiles.
- **S-BLK1.** A raise escaping a `Process.blocking` entry gives the Q7a located diagnostic. RED: a Zig
  `@compileError` text from the runtime.
- **S-INC1.** Daemon-incremental: editing a callee so that it starts raising re-lowers its unchanged callers, which
  then propagate. Guard; possibly RED.
- **S-SEED.** P7 under `ZAP_SCHED_SEED` with 1, 2 and 4 cores.

Existing fixture directories (ledger TEST-02..04) gain stdout-checked fixtures beside them:
- `try_rescue/effect_after_direct_raise.zap`, `try_rescue/double_raise_first_wins.zap`;
- `raise_cross_fn/effect_after_callee_raise.zap`, `raise_cross_fn/undefined_struct_decision.zap`;
- `raise_closure/effect_after_closure_raise.zap`.

`run_error_matrix.sh` is tightened (T12):
- an `EXPECT_ABORT` fixture must print the `** (` header and no compile `error:`;
- a fixture with a sibling `.expected` file must match its stdout.

### 7.6 Existing gates that must stay green

- Ledger TEST-01 `test/pub_error_test.zap`. TEST-01 and the other repro suites (`case_literal_raise_arms_test`,
  `tls_test`) go green only after CD-16 has landed.
- `rescue_literal_arms_test`, the 61 raise/rescue suites, and the 166-suite regression, using the per-suite
  base-versus-change recipe.
- `zig build golden-corpus`. The `phase_2a_*`, `phase_4a_ert_chain_display`, `phase_2f_gp1_match_fail` and
  `phase_d_wasi_recoverable_raise` texts are unchanged for root termini.
- `abort-json-acceptance`, `crash-portability-acceptance`, `tracking-leak-freedom` (942/0), `test-kernel`.
- The full sequential `zig build test`, which only the user runs as the closure gate. Agents record it as owed.

### 7.7 zir-test (ledger TEST-05; written by Lane C, run only by the user in a batched hand-off)

Only what a script fixture cannot express: an artifact-level check that the emitted ZIR for a `try` contains no
`raise_occurred` reference and no sentinel `@as(T, undefined)` at a catch site. Everything else above runs without
zir-test.

### 7.8 Proposed matrix cells, with omission reasons

- **Optimize modes:** Debug, ReleaseSafe, ReleaseFast and ReleaseSmall for §7.4, §7.5 and the fixture directories.
  Debug and ReleaseFast for the unit tests (`test-kernel` runs both). Debug covers the self-hosted backend, where the
  AIR-liveness noreturn hazards documented at `ir.zig:13584-13592` lived; ReleaseFast covers LLVM.
- **Targets:**
  - native aarch64-macos: all cells;
  - x86_64-macos under Rosetta 2: §7.4 and §7.5 (second architecture). If Rosetta is absent, x86_64-linux build-only,
    with a reviewed reason;
  - wasm32-wasi under wasmtime: S-OFF1 and Z-CL (concurrency is auto-off there);
  - windows-gnu: link-only. Process cells are omitted because truthful Windows admission is Wave 6.
- **Managers:**
  - `Memory.ARC` manifest: all cells;
  - `Memory.Tracking` manifest with concurrency off: the Z-CL and fixture cells;
  - heterogeneous: an ARC manifest with ORC, Arena, Tracking and GC children for P1, P5, P7 and P8.
  - Omitted: a Tracking manifest with concurrency on, because faulted heaps are reclaimed wholesale, so Tracking's
    survivor report is not leak evidence there (§7.1).
- **Concurrency gate:** off (Z-CL, S-OFF1, fixtures); on (everything else).
- **Cache states:**
  - cold_direct and warm_direct for §7.5: a stale runtime source or compiler identity serves stale termini;
  - daemon_incremental and snapshot_hit for S-INC1 and S-ROOT1 only. Elsewhere they are omitted, because P0-01 adds
    no new cache key; it changes IR shape, which identity invalidation already covers.
- **Scheduler shapes:** single core (seeded, 1 core) and multi-core (seeded 2/4 cores and the production pool).
- **Sanitizers:**
  - guarded allocation: Tracking's canary/fault checks (`assert_no_memory_faults`);
  - TSan: P7 and P8 multi-core where the toolchain supports it on the host; otherwise a reviewed omission;
  - production control: ARC ReleaseFast.
- **Fault injection:**
  - OOM while allocating the Error box: a whole-image OOM trap with no half-written record;
  - an exhausted trace pool: the report says the trace is unavailable;
  - envelope-pool OOM on DOWN delivery: the existing guarantee-or-panic posture.
- **Interop peer:** the P8 socket peer (program-defined); a cleanly exiting child as the negative control, with the
  same accounting.

---

## 8. Checkpoints

| CP | Days | Content | Files | Spine | Lane |
|---|---|---|---|---|---|
| CP0 (prerequisites, not P0-01 days) | — | CD-16 landed. Lane A item 1 landed. Fork `5122bbb4cf` on a fork base branch. W0-COMPILE-GENERATIONS and W0-RUNTIME-CONCURRENCY captured (their harness `tools/security-remediation-baseline.sh` does not exist yet). User answers to Q1-Q7. P0-07 closed or handed over (needed before CP1b and CP3). | — | — | A / C |
| CP1a Reds outside the spine | 2.5 | §7.3 K1-K8 and R1-R3; §7.4 all suites; §7.5 fixtures and runner; matrix tightening; C6 guard test; raise-latency harness (§10). Records base red counts. | `src/runtime/concurrency/{abi,scheduler,panic_guards}.zig` (tests), `src/runtime.zig` (tests), `test/raise_cleanup_test.zap`, `test/concurrency/{raise_control_flow,raise_protocol_dispatch,process_raise}_test.zap`, `test/concurrency/raise_policy_helper.zap`, `script_fixtures/process_raise/**`, `script_fixtures/run_process_raise_proof.sh`, `script_fixtures/run_error_matrix.sh`, new fixtures under `test/fixtures/{try_rescue,raise_cross_fn,raise_closure}/`, `tools/raise_transport_name_guard_test.zig`, `bench/raise-latency/**` | no | B (kernel, runtime, process suites), C (language suites, fixtures, guard, bench) |
| CP1b Reds inside the spine | 1 | C1-C5, C7, C8 | `src/ir.zig`, `src/hir.zig`, `src/types.zig`, `src/arc_verifier.zig` (tests only) | **yes** | A |
| CP2 Runtime record and process terminus | 5 | `RaiseRecord` in the PCB and image state; thread state deleted; the existing runtime raise functions re-pointed to the record (the old compiler surface keeps working until CP3; a double raise becomes the K1 fault instead of a silent overwrite); fault terminus for `match_fail`, `panic`, `nil_access` and receive faults (CD-05); envelope custody; root status; `ExitReason.faulted`; `currentRaiseRecord()` including the blocking publication. Greens: K1-K8, R1, P5, P6, P10, S-ROOT2. | `src/runtime.zig`, `src/runtime/concurrency/{process,scheduler,abi,scheduler_pool,deterministic_mn,crash_report,signal}.zig`, `lib/process.zap` (docs) | no | B |
| CP3 Explicit edges, pads and compiler-only transport | 15-18 | Identity-keyed raise facts; HIR `RaiseHir` and `RegionId`; IR `ErrorEdge`, `raise_to_region`, `raise_take`, `raise_stash`; `lowerTryRescue` rewrite; ZIR blocks and `catch_with_body` lowering; deletions listed in §4.1; ARC edge drops with side-channel special cases retired; pass ripple; Zap transport functions deleted from `lib/kernel.zap`; desugar without `do_raise`. Runtime commit (Lane B request inside the set): rename the re-pointed functions into `RaiseTransport` with the K1/K2 contracts and delete the old Kernel ones. Greens: C1-C4, Z-CL1-6, Z-CF1-7 and Z-CF9, the new effect fixtures. | §4.1 spine files, `src/desugar.zig`, `lib/kernel.zap`, `lib/error.zap`, `src/runtime.zig` (B commit) | **yes** | A (+B commit, +C desugar commit) |
| CP4 Remaining call positions | 3-4 | Protocol-slot raise join for every protocol; Error-method raising; contification abnormal exits; closure and generic positions. Greens: C8, Z-CF8, Z-CL7. | `src/ir.zig`, `src/zir_builder.zig`, `src/contification_rewrite.zig`, `src/lambda_sets.zig`, `src/monomorphize.zig` | **yes** | A |
| CP5 Verifier | 3.5 | V13-V20 wired into the mandatory verifier run; I14 audit test. Greens: C7. | `src/arc_verifier.zig`, `src/compiler.zig` | **yes** | A |
| CP6 Entry termini and sealing | 5 | Reporter role (Q3) in the collector and in `lib/kernel.zap`; root-decl publication; `main` and entries carry the raise ABI; `abort_unhandled` and `main/1` exception deleted; trampolines catch `anyerror!T`; concurrency-off `main` wrapper; Q4 sealing and its diagnostic; Q7 callback diagnostic. Greens: P1-P4, P7-P9, P11, S-ROOT1, S-OFF1, S-SEAL1, S-BLK1, C5, C6. | `src/collector.zig`, `src/types.zig`, `src/zir_builder.zig`, `src/ir.zig`, `lib/kernel.zap`, `src/runtime.zig`, plus P1-05-F registry files if Q4a | **yes** | A + B + C |
| CP7 Docs, matrix, performance, critic | 6-8 | ABI §10.7 duty discharged; `docs/error-system-research-brief.md` raise and process semantics; §7.8 cells; §7.6 gates; paired performance (§10); three-lens critic (security, correctness/ownership/failure-atomicity, performance/compile-time). | `docs/memory-manager-abi.md`, `docs/error-system-research-brief.md`, evidence and ledger | no | C (+all for fixes) |

- **Total:** CP1a-CP7 is about 41-47 days, plus about 6 days absorbing checkpoint defects, so 47-53 days. The
  scoping estimate is 30-55.
- **Parallelism:** CP1a and CP2 do not touch spine files. They can land in Lane B's and Lane C's turns while Lane A
  finishes P0-07 → CD-20 → CD-16/CD-18.
- **Rebase rule:** every set from CP3 on touches spine files, so each rebase needs full re-verification
  (`parallel_landing_rule`).
- **Lane collisions:**
  - `runtime.zig` receive paths are shared with P0-10 and P0-02;
  - `scheduler.zig` `runBlockingPhase` is shared with P0-09 and P0-04;
  - land CP2 before those programs start their runtime halves (this matches the Lane B order).

---

## 9. Open questions for the user

1. **Are `match_error`, `panic` and `nil_error` rescuable?**
   - (a) No: they end only the faulting process but `try`/`rescue` does not catch them **[recommended]**. Making them
     rescuable turns every non-exhaustive match site into a may-raise edge and widens most functions' ABI.
   - (b) Yes, Elixir parity (`raise %MatchError{}`), as its own later program.
2. **What exit reason does a process ended by an unhandled raise carry?**
   - (a) The error's `kind` atom, category abnormal. A kind that equals a kernel-reserved reason (`:normal`,
     `:killed`, `:kill`, `:noproc`, `:shutdown`) is reported as `:raised` by the Zap reporter, so a raise can never
     look like a normal exit **[recommended]**.
   - (b) Always `:raised`.
   - (c) A structured reason carrying the Error. That needs non-atom exit reasons, which is later transport work.
3. **How does the compiler reach the Zap reporting policy without naming a Kernel function?**
   - (a) A language-role attribute on one stdlib function, admitted only from the trusted stdlib and resolved by
     declaration identity **[recommended]**.
   - (a+) As (a), and also move the two existing raise-surface bindings in `desugar.zig` (the `RuntimeError` wrapper
     and the `Error` protocol) onto the role. Adds about 1.5 days.
   - (b) Zap passes the reporter explicitly at every spawn site, and the root entry configuration names it. This needs
     no new compiler mechanism, but script mode has no configuration, so `zap run` would have no reporter.
   - (c) Keep calling it by name. This breaks the project rule and is listed only for completeness.
4. **How is transport sealed against source access?**
   - (a) Pull P1-05-F's compiler-only primitive class (schema, `:zig.` resolver gate and diagnostic) forward as a small
     Lane C item before CP6; P0-01 registers its three entries **[recommended]**.
   - (b) P0-01 builds a namespace-level compiler-only marker that P1-05-F later absorbs. This risks two mechanisms.
   - (c) P0-01 closes without that DoD item, recorded as a residual owned by P1-05-F. P0-01 then cannot reach
     `verified`.
5. **Does `after` run when its process is terminated** (a kill, `Process.exit_with`, or a fault terminus)?
   - (a) No: frames are abandoned and the heap is reclaimed wholesale. This matches BEAM for exit signals
     **[recommended]**.
   - (b) Yes for self-initiated termination, by unwinding frames before teardown.
6. **What does the root process's terminus look like?**
   - (a) Unchanged: the report, then an immediate image exit with status 1, with no teardown or atexit. The golden
     corpus stays byte-stable **[recommended]**.
   - (b) A BEAM-like halt: tear the root down, run atexit (leak reports, straggler teardown), then exit 1.
7. **What happens to a raise that cannot reach any landing pad because a runtime-invoked callback's ABI cannot carry
   it** (a `Process.blocking` entry, or a runtime-called comparator)?
   - (a) A located compile error at the callback boundary **[recommended]**.
   - (b) The callback boundary becomes a process terminus.

---

## 10. Performance plan

Both W0 baselines are `pending`, and their capture is Lane C's first step. CP7 cannot pass the performance gate until
they are captured. Every comparison is paired and interleaved, with at least 5 samples per side, the same host and
load class, and the same toolchain digests (ledger budget policy).

| Metric (ledger id) | Measured on | Baseline | Expectation |
|---|---|---|---|
| `frontend_phase_ms` | `ZAP_PROFILE` per phase (HIR, IR, ARC passes, the new verifier rules, ZIR) on: (i) a raise-heavy manifest (`rescue_literal_arms_test`, `pub_error_test`, the three fixture directories); (ii) a raise-free control (`hello_world_test`); (iii) a proxy manifest of the 61 raise/rescue suites. Plus one full-corpus `zap test` compile as a reference: at about 36 minutes per run it is one sample per side, with reviewer acceptance. | W0-COMPILE-GENERATIONS, all four scenarios (cold_direct, warm_direct, snapshot_hit, daemon_incremental) | Small increase from V13-V20 and the edge drops; no unexplained regression. |
| `runtime_raise_latency_ns` | A new harness `bench/raise-latency/` committed in CP1a so the base commit can be measured with the same code. Scenarios: (a) a `try` body that does not raise; (b) a lexical raise and rescue; (c) propagation through 1, 3 and 10 frames, each with and without owned locals; (d) a re-raise through `after`; (e) the happy-path call to a raising callee inside `try`; (f) a child raise until the parent receives DOWN, against kill until DOWN. | Base-commit capture with the same harness. No W0 harness measures raises. Scenario (f) is compared with the W0-RUNTIME-CONCURRENCY spawn/exit series (`bench/concurrency-kernel`). | (a) and (b) get faster: no thread-local poll, no stash for a lexical raise. (c) with owned locals gets slower, because releases that were leaks now run; this is a correctness tradeoff that needs reviewer acceptance. (e) is unchanged. (f) costs about the kill path plus the reporter. |
| `cleanup_balance` | The Tracking live-allocation delta per Z-CL and fixture scenario (must be 0), and ARC retain/release totals from a stats-instrumented build (`collect_arc_stats`) on normal versus abnormal paths. | Base-commit values (non-zero where T3/T10 leak) | 0 everywhere. |
| `artifact_size_bytes` | Binary size for the fixture directories and two mid-size suites in Debug, ReleaseFast and ReleaseSmall. | W0-COMPILE-GENERATIONS `artifact_size_bytes` for the shared fixtures; the base commit for the rest | Roughly neutral: catch bodies and edge drops add bytes; deleting the polls and sentinels and the Kernel wrappers removes bytes. |
| Per-process memory (supporting) | Process RSS and spawn latency from `bench/concurrency-kernel` | W0-RUNTIME-CONCURRENCY | Within noise when the trace is pooled. If the inline-trace alternative is chosen, its about 520 bytes per PCB must be accepted explicitly. |

---

## 11. Findings recorded, not fixed here (or owned elsewhere)

- **F1.** `desugar.zig` hardcodes `RuntimeError` (`3512`) and the `Error` protocol (`556`, `846`), and `discovery.zig`
  single-sources `Kernel` as the auto-import prelude (`381`). The prelude binding is a deliberate language binding.
  The two raise-surface bindings stay unless Q3a+ is chosen.
- **F2.** Zig safety traps inside runtime code, signal faults and stack overflow stay whole-image (S6). Owner: Wave 6
  "process-local classified faults/OOM".
- **F3.** `isRaisePlumbingSymbol` also lists `Kernel.match_fail__1`, `Kernel.nil_access__1` and `Kernel.panic__1`
  (`runtime.zig:17623-17630`). These are stale under the injective encoding and name no emitted Zap function.
  P0-01 deletes the raise entries; CP2 verifies whether the other three can match anything and deletes them if not.
- **F4.** `run_error_matrix.sh` blindness (T12) is fixed in CP1a. Other drivers that accept "any non-zero" as an
  intended abort should be audited by Lane C.
- **F5.** A kill observed at a walker allocation safepoint during a receive decode leaks the held envelope today,
  independently of faults (T9). It is fixed by CP2 custody, but it predates P0-01 and affects every program since
  P5-J4.
- **F6.** `Process.blocking` entry validation rejects error-union entries only through the signature check's
  `@compileError` (`runtime.zig:9502-9525`). Q7a turns this into a located Zap diagnostic. Static blocking effects
  remain P0-04's.
- **F7.** Overlap: Lane A queue items 1 and 7 (stale raise symbols, the never-firing sink classifier, the plumbing
  names) are subsumed by P0-01 CP3/CP6 except the respelling that lets the repro suites compile. That respelling
  should land first (§4.5).
- **F8.** The raises row key's `.`→`_` normalizer is a non-injective identity outside P1-02-A's eight recorded
  classes. P0-01 removes it (C4); P1-02-A's claim scope need not change.
