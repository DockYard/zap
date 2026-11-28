# `Server` — Zap's stateful-server abstraction (design + implementation plan)

Status: APPROVED design; IMPLEMENTED — all phases of the §9 plan are done
(v1 `use Server` scope; the `<Mod>.Mail` envelope synthesis remains the one
deferred item, §10). User guide: `docs/guides/server.md`.
Naming decisions in this document are FINAL (user-ratified 2026-07-23):
`Server`, HTTP/RPC vocabulary, tuple verdicts, `:abort`.

## 1. Name and stance

**`Server`**, at `lib/server.zap`. The API speaks HTTP/RPC vocabulary
(request/response with a sync/async indicator), so the abstraction is a
generic server in the plainest sense. `Socket.Server` coexists (distinct
dotted name; rename to `Socket.Acceptor` later only if ambiguity bites).

Design stance: name operations by intent; kill the three documented
gen_server sins (the `cast` name, the `handle_info` grab-bag, positional
return tuples with optional trailing slots); keep the semantics OTP got
right (monitor-backed calls, staged init, deferred replies, supervision).

## 2. Vocabulary map

| Zap | Replaces | Source |
|---|---|---|
| `Server.request` (sync / `:async`) | `call` + `send_request` | HTTP |
| `Server.notify` | `cast` | JSON-RPC ("Request without an id") |
| `Server.response(pending)` | `receive_response` | HTTP |
| `Server.respond(responder, v)` | `GenServer.reply` | HTTP |
| `respond/3` callback | `handle_call` | HTTP |
| `perform/2` callback | `handle_cast` | web background jobs (Sidekiq/Oban) |
| `signal/2` callback | `handle_info` | typed, source-split intake |
| `warm/2` callback | `handle_continue` | server ops ("warm start") |
| `shutdown/2` callback | `terminate` | server ops |
| — | `code_change` | deliberately omitted (AOT) |

## 3. Client API

```zap
cache = Cache.start_link(config)        # generated; ack'd spawn+link -> Pid(Cache.Mail)
cache = Cache.start(config)             # generated; unlinked
{cache, ref} = Cache.start_monitor(config)

reply   = (Server.request(server, req) :: R)         # sync, default timeout
reply   = (Server.request(server, req, 5000) :: R)   # sync, bounded
pending = Server.request(server, req, :async)        # -> Server.Pending(R)
reply   = (Server.response(pending) :: R)            # collect later (+ timeout arity)
_sent   = Server.notify(server, message)             # no id, no response, ever
_done   = Server.respond(responder, value)           # complete a held :accepted
_ok     = Server.stop(server)                        # orderly; stop(server, reason)
rem     = Server.remind_in(30_000, :sweep)           # -> Server.Reminder (cancelable)
_gone   = Server.forget(rem)
```

- `request`/`notify`/`stop` also take a registered `Atom` name.
- `request` failure semantics = today's `Process.call` (caller exits on
  `:noproc`, server death mid-call, `:timeout`; O(1) ref-trick correlation;
  late replies impossible).
- `notify` docs are honest: no delivery/processing guarantee, no
  backpressure; prefer `request`.
- `:async` is the OTP send_request layer; many pendings may be outstanding.

## 4. Callbacks

| Callback | Signature | Required |
|---|---|---|
| `init` | `init(config) -> Server.Boot(state)` | yes |
| `warm` | `warm(step :: Atom, state) -> Server.Next(state)` | if `:warming` used |
| `respond` | `respond(request, responder :: Server.Responder(r), state) -> Server.Response(r, state)` | if requested |
| `perform` | `perform(message, state) -> Server.Next(state)` | if notified |
| `signal` | `signal(event :: Server.Signal, state) -> Server.Next(state)` | optional (default: dead-letter log + continue) |
| `shutdown` | `shutdown(reason :: Atom, state) -> Nil` | optional (default no-op) |

Dispatch is by message type across multi-clause callbacks. `warm` runs with
the mailbox locked out. `shutdown` runs on `:close`/`:closing`/`:abort`,
`Server.stop`, and trapped exits — NOT guaranteed on brutal kill (docs say
so; real cleanup belongs in a monitor).

## 5. Verdict types (tuple aliases — user-ratified surface)

Uniform rule: tag first, state last, payloads between, NO optional trailing
slots (no positional timeouts, ever — time is `remind_in`).

```zap
pub type Server.Boot(state) = {:up, state}
                            | {:warming, step :: Atom, state}
                            | {:down, reason :: Atom}

pub type Server.Next(state) = {:continue, state}
                            | {:idle, state}                       # hibernate
                            | {:close, reason :: Atom, state}

pub type Server.Response(reply, state) = {:reply, reply, state}    # respond now
                                       | {:accepted, state}        # 202; respond later
                                       | {:closing, reply, reason :: Atom, state}
                                       | {:abort, reason :: Atom, state}  # no response;
                                                                          # caller exits
```

Naming decisions locked: `:reply` (not `:ok`), `:abort` (not
`:refuse`/`:reject`/`:deny` — fetch AbortController / RST_STREAM semantics;
`deny` implies a delivered 403; a typed "no" answer is just `{:reply, error_value, state}`).

## 6. Supporting types

```zap
pub struct Server.Responder(reply_type)   # reified `from`: typed, transferable,
                                          # completed by Server.respond from ANY process;
                                          # dropped responder => caller exits
pub struct Server.Pending(reply_type)     # in-flight async request (Task-style ref+owner)
pub struct Server.Reminder                # named cancelable timer handle

pub union Server.Signal {
  Down :: Process.DownSignal
  Exit :: Process.ExitSignal
  Reminder :: Atom
}

# Synthesized per server struct by `use Server` (never user-written):
# union <Mod>.Mail — ask-arm wrapping Call(R) per respond clause, tell-arm per
# perform clause, reminder arm — gives typed Pid(<Mod>.Mail) via @receives.
```

## 7. Worked example

See the `Cache` mock in this design's review thread; canonical version to be
added as `test/server/*` suites during implementation. Shape: `Cache.State`,
requests `Cache.Fetch`/`Cache.Persist` (deferred via `:accepted` +
`Cache.Flushed` completion), notifications `Cache.Write`/`Cache.Flushed`,
sweep reminder, `signal` case over `Server.Signal`, `shutdown` unblocking
held responders with `:aborted`.

## 8. Mechanisms (all proven in-tree)

- `use Server` codegen: Zest `__using__`/`__before_compile__` pattern +
  clause-signature reflection (macro_eval) to synthesize `Mail`, entry,
  start functions.
- Typed handle: generated zero-arg entry carries `@receives(<Mod>.Mail)`;
  typed-spawn macro returns `Pid(<Mod>.Mail)`.
- Ack'd start + init args: Supervisor parent-handshake pattern.
- Serve loop: tail-recursive stdlib fn threading state (TCO proven),
  dispatching `Process.next_event_kind` → mail/exit/down.
- request/reply: existing `Call(R)` + `Process.reply` + receive-mark
  correlation, wrapped as `Responder`/`Pending`.
- No closures anywhere (the reason the callback shape was chosen over
  Akka's behavior-as-value).

## 9. Implementation phases (TDD; commit per phase) — ALL DONE

- **P0 — tuple-union verdicts (DONE: dc09814, d984629, 49aa4d8)**: make
  `{:continue, s} | {:close, Atom, s}`-style types work end-to-end —
  atom-literal tag types, `TupleType.tag` discrimination, structural
  tagged-tuple-union construction and dispatch (findings in §10).
- **P1 — core without macros (DONE: 52eafd0, 354e592)**: verdict aliases,
  `Server.Signal`, `Responder`, `Pending`, serve loop as plain functions;
  hand-written entry in Zest suites (`test/server/core_test.zap`).
- **P2 — client surface (DONE: 33f764a)**: `request` (sync/timeout/
  `:async`)/`notify`/`response`/`respond`/`stop` + by-name overloads;
  failure-semantics suites (`test/server/failure_test.zap`).
- **P3 — timers (DONE: 42c75d1)**: `remind_in`/`forget` (pure Zap: sleeper
  process over `receive … after`; `test/server/reminder_test.zap`).
- **P4 — `use Server` layer (DONE: 9edd965, v1 scope — findings in §10)**:
  callback-signature reflection, entry/boot/loop/close generation, start
  functions, defaults. Envelope (`<Mod>.Mail`) synthesis deferred (§10).
- **P5 — supervision + polish (DONE)**: supervised-server acceptance
  (`test/server/supervised_test.zap` — a `use Server` child crashed via an
  `{:abort, …}` verdict and RESTARTED by a one_for_one supervisor; the
  supervisor's `dispatch` mirrors the generated `start_link` body:
  `spawn_link(&Mod.zap_server_entry/0)` + config handshake — NO new lib
  API was needed, so no child-spec helper was added) + the guide chapter
  (`docs/guides/server.md`).

## 10. P0 findings (2026-07-23) — status and remaining work

Probe harness: `.zig-cache/iso-server` (test/verdict/probe_test.zap).

**DONE (committed with this doc):** atom literals in TYPE position
(`:continue` in `{:continue, i64}`) parsed as STRING literal types and
resolved as `String` — fixed by adding `.atom` to
`ast.TypeLiteralExpr.LiteralValue`, parsing into it (`parseAtomType`), and
resolving to `ATOM` in both resolvers (types.zig + hir.zig) plus the
round-trip/remap/reflection sites (ast_data encode, compiler remap, macro
getTypeName, macro_eval reflection). Single tagged-tuple returns
(`-> {:continue, i64}`) now construct, check, and dispatch (probe green).

**REMAINING (the real P0 work):** mixed-arity unions
(`{:continue, s} | {:close, Atom, s}`) pass the checker (union membership
exists in typeEquals/isSubtype) but CRASH in Sema (`elemVal` assert) — no
runtime representation. Chosen strategy — **lower structural tagged-tuple
unions onto the existing nominal payload-union machinery** (discriminant +
payload, ARC/walker/exhaustiveness all proven):

1. TypeStore: a `.tagged_tuple { tag, elements }` type kind (or equivalent
   member records) so union members keep their literal tags through
   resolution — required for member selection AND because same-arity
   members (`{:reply, r, s}` vs `{:abort, Atom, s}` when r = Atom) are only
   distinguishable by tag. Enforce distinct tags per union (diagnostic).
2. Resolution (types.zig + hir.zig, three-paths invariant): tuple TypeExpr
   with atom-literal head → tagged_tuple; union of them → synthesized
   anonymous nominal union keyed STRUCTURALLY (dedup across alias
   instantiations), variants named from tags, payload = remaining elements.
3. Expected-type-driven construction: tuple literal with atom-literal head
   in a union-typed context (return/ascription/arg) selects the member by
   tag+arity and lowers to union construction (hir already flows expected
   types from 2.2a/Wave-0 work).
4. Pattern side: case arms `{:tag, binds...}` over a synthesized-union
   scrutinee lower to union_switch with payload destructure; tag-distinct
   exhaustiveness.
5. Alias substitution already works (findTypeAliasEntry substitutes bodies
   with parameter substitution + cycle detection) — the structural dedup in
   (2) makes every instantiation converge on one synthesized union.

**MERGED-GATE REGRESSION (session 3, RESOLVED session 3b): NOT atom-id skew —
cross-test-case pollution of the shared root-process mailbox.**
Root cause (proven by env-gated kernel trace + per-seed determinism): the
seeded shuffle made pass/fail 100% DETERMINISTIC PER SEED (never a timing
race). Atom interning unifies by name correctly end-to-end (trace showed the
helper exiting with the RIGHT term). The failing parent's `await_signal`
consumed a STALE monitor `DOWN` (reason `:normal`) that Server.CoreTest's
"closing" case fodder (`spawn_monitor(&noop_entry/0)`, never awaited) left
queued in the ONE root process all Zest cases share — `:not_owner` was then
NEWLY interned by the assert (hence the "skewed" ids; the debug print
"fixing" it was seed luck; the ast_data `:`-prefix codec change was
unrelated). Two variants, both fixed at the Zest per-case boundary
(`lib/zest/case.zap` → `:zig.Zest.isolate_case()`):
(1) stale mail already queued at case start → `zap_proc_mailbox_flush`
(consumer-side drain, freed via the ordinary `zap_proc_envelope_free`,
leak-exact immediately, resets the receive-mark);
(2) straggler processes from a finished case delivering MID-case (fodder
DOWN landing at the next case's first park — deterministic!) →
`zap_proc_reap_other_processes` (sever root links, untrappable-kill every
other live process, yield until sole survivor, THEN flush discards the
wave's own DOWNs). Kernel unit test: abi.zig "per-case isolation …".
Iso harness: 51/51 green across all previously-failing seeds + randoms.

**(historical, superseded) MERGED-GATE REGRESSION (session 3, OPEN): task_test non-owner failure = ATOM-ID SKEW heisenbug.**
Merged 1775/1: Concurrency.TaskTest 'await by a non-owner exits with
:not_owner' got reason=10 vs :not_owner=250 (iso repro: 11 vs 15).
Systematically ruled out: Task wire round-trip clean (fields survive);
helper-side inputs correct (owner.raw/self().raw/exit_with all verified by
probe); await/2 clone IR CORRECT (u64 compare clause_8 — new cost model
picks the RIGHT width; old clause_3/i64 was a tie-win coincidence; branch
shape correct). HEISENBUG: adding one `IO.puts("...#{Atom.to_string(reason)}")`
to the test makes it PASS and prints not_owner — i.e. the exit-reason
atom id and the test's `:not_owner` literal id UNIFY once an extra
string/atom exists. Hypothesis: compile-time const_atom ids vs the
runtime reason-atom registration table skew by N; the codec `:`-prefix
change (atom-literal PATTERNS now encode as ':name') plausibly altered
interner registration ORDER/content, exposing a latent id-unification
fragility in the exit-reason path (reasons should unify BY NAME across
the kernel boundary — check zap_register_reason_atom / last_signal_reason
mapping in src/runtime/concurrency + where const_atom ids are assigned
vs registered). NEXT PROBE (doesn't perturb the failing unit): keep
task_owner_test byte-identical, add the Atom.to_string print in a NEW
separate test file — if it still fixes the failure, the skew is global
registration-order; then diff the atom-table construction with/without.
Repro harness: .zig-cache/iso-server test/concurrency/task_owner_test.zap
(currently has the print — REMOVE it to restore the failure).

**P1 RESOLVED (2026-07-23, session 3): three stacked compiler defects fixed
(delegated agent; all verified — harness 10/0 clean-cache, Gate 1 exit 0
twice):**
1. Type-discriminated atom-literal clause groups (`request/3`'s `:async`)
   fell to the pattern-dispatch path where the UNTYPED matrix made the
   `timeout :: i64` clause an all-wildcard row — first-match resolved BOTH
   decision leaves to clause 0 (shared i64 signature vs Pending_i64 call
   sites = the observed Sema error). Fix: isTypeOnlyOverloadGroup admits
   atom-literal patterns when the position is type-discriminated
   (atomLiteralParamIsTypeDiscriminated; tight scalar whitelist), and
   buildTypedClauseEntrypoint enforces the literal at runtime via hoisted
   match_atom + guard_block/match_fail. Regression test added in ir.zig.
   (fn "1243" was the Process.call group id — clause entrypoints emit as
   __clause_N fns via findFunctionBySourceClause; nothing dangles.)
2. Overload-cost tie mis-selection: type-var unification cost 0 tied with
   exact concrete matches; first-declared generic clause won. In
   Server.notify's body, `Process.send(Pid(t), t)` beat the erased
   `(Pid, t)` clause → t := Pid.Any → 'expected Pid_Any, found i64'. Fix:
   unification match now costs 1 (exact 0 < generic 1 < widening ≥18) in
   callMatchCostWithSubs. GLOBAL behavior change: exact-beats-generic on
   ties — merged suite is the gate.
3. Verdict payload empty-container slots: wrapTaggedTupleUnionTail now
   threads member tuple slot types into payload elements via the existing
   patchEmptyContainerTypesExpr, so `[]` in `{:reply, v, s, []}` lowers as
   List(Server.Responder(i64)) not List(i64).
   Plus: buildClause stamps literal-pattern params with their implicit
   type (literalPatternType made pub — checker/hir agreement).
   Deliberately not fixed (agent-flagged): pattern matrix still wildcards
   typed params (fine for same-type groups); broader empty-`[]` composite
   defects elsewhere; Pid_of__Pid_Pid_Any shape worth an eyeball later.

**P1 progress log (2026-07-23, session 3 — LIVE INVESTIGATION STATE):**
- FIXED + validated this session: (a) ARC V11 on verdict-union payload
  extraction — `unionVariantPayloadHirType` gained a `.union_type` arm
  (tagged member tuple = the variant payload); (b) same-named aliases in
  different structs collided (bare `Next` in a test resolved to
  `Server.Next` — first-name-match wins) — both `findTypeAliasEntry`s now
  prefer the CURRENT struct scope before the global scan.
- P1 test updated to idiomatic ascriptions: `(Server.request(c, -1) :: i64)`
  and `(Server.request(c, 7, :async) :: Server.Pending(i64))` — an
  UNASCRIBED return-only-generic call leaves the clone unresolvable
  (pre-existing gap, deserves a diagnostic; matches Process.call corpus
  idiom).
- CURRENT WALL: `expected type 'Server_Pending_i64', found 'i64'` in
  Server_CoreTest. Facts: mono clone `Server_CoreTest__Server_request__i64_i64__3`
  (fn id 1179) is a match_atom dispatch wrapper whose BOTH arms (the
  `:async` guard AND the timeout fallthrough) forward all 3 params to the
  SAME fn id 1243 — wrong: the timeout clause forwards to Process.call/3
  (returns i64), the :async clause is a multi-statement body returning
  Pending(i64); both-arms-same-target means the mono clone's clause
  bodies were unified/mis-substituted. fn ids 1241/1242/1243/1245 do NOT
  appear in ZAP_DUMP_IR_FN sweeps (neighborhood 1240=Server__Pid_of,
  1244=Process_monitor__Call_i64) yet 1243 resolves at ZIR (current error
  is type mismatch, not a dangle) — suggesting they're built via
  buildTypedClauseEntrypoint (type-only per-clause path, which may not
  hit the pre-drop-verify dump) — i.e. request/3 may be classified
  TYPE-ONLY (isTypeOnlyOverloadGroup at ir.zig:7726 sees the `:async`
  param as type Atom + pattern null/bind?) AND ALSO built as a pattern
  wrapper — two overlapping lowerings; the wrapper picked clause-entry
  ids by (type-key) without clause discrimination. NEXT: (1) check what
  hir Clause.params holds for the `:async` literal param (pattern kind at
  ir level) and whether isTypeOnlyOverloadGroup returns true for
  request/3's mono clone; (2) find where the wrapper's per-arm forward
  target ids are chosen (likely monomorphize rewriting clause bodies to
  call typed-clause entrypoints, keyed WITHOUT clause_index) and add the
  clause discriminator; (3) probable same fix covers Process.call/3
  (its 2 clauses differ by param TYPE so per-clause keying works there —
  request/3's clauses share i64_i64 key, hence the collapse).
  CONFIRMED since: TypedParam.pattern for `:async` is a `.literal`
  MatchPattern → isTypeOnlyOverloadGroup correctly returns FALSE (its
  else=>false arm) → request/3 lowers as a PATTERN group (hence the
  match_atom wrapper). Therefore the defect is in MONOMORPHIZE's clone
  construction for pattern groups: the i64_i64 clone (triggered from the
  `:async` call site) carries a single-call body in BOTH clause slots —
  one clause's rewritten body was substituted into every slot. fn 1243
  never appears in ir-builder dumps (likely an id monomorphize assigned
  to a nested/lifted body clone that was never built, with the Sema
  type-mismatch firing before any dangle could). Start in
  monomorphize.zig's group-clone construction (where a specialization
  clones a MULTI-CLAUSE pattern group): verify each clause's body is
  cloned from ITS OWN clause, and that nested per-body helper ids are
  registered per clause.
- Wrapped-up task refs: task #81 (V11) is DONE pending commit; #82 tracks
  the gated double-commit.

**P1 progress log (2026-07-23, session 2):**
- Landed uncommitted: lib/server.zap (Boot/Next/Response tuple aliases as
  in-struct `type` decls; request sync/timeout/:async clauses; response/1,2
  mirroring Process.call/3's outcome tail; notify; respond;
  responder_for; stop/1,2) + lib/server/{responder,pending,signal}.zap;
  qualified cross-struct alias lookup in BOTH findTypeAliasEntry
  (types.zig+hir.zig: dotted split at last dot, scope-matched entry);
  collector fix: `.type_decl`/`.opaque_decl` arms now CONSUME pending
  attributes onto the TYPE entry (alias @docs previously leaked onto the
  next function as "duplicate @doc"). NOTE: @doc family attribution is by
  NAME (not name+arity) — one doc per function name, all arities share.
- P1 acceptance test drafted at iso-server test/server/core_test.zap
  (hand-wired counter loop: sync request, :async+response, deferred
  202 via held responders + Server.respond, closing, notify). BLOCKED on
  an ARC verifier V11: `Server_CoreTest__loop__2` local %5 (the
  `responder = (Server.responder_for(envelope) :: Server.Responder(i64))`
  ascribed-generic-call local, used twice → copy_value) classified
  .trivial — same V11 class as the campaign's case-abstract/union-payload
  fixes (precedent: ir.zig effectiveTrackedHirType recovery). Fix the
  classification source for ascribed generic-call locals, NOT the test.

**P0 progress log (2026-07-23, session 2):**
- CONSTRUCTION WORKS end-to-end: mixed-arity tagged-tuple-union values
  construct through case joins, return, and discard (probe green). Landed:
  (a) `TupleType.tag`; (b) hir `wrapTaggedTupleUnionTail` — expected-tail
  patcher rewriting tagged tuple literals into `union_init` of the union
  (recurses case/branch/block tails; helpers `taggedUnionMemberForTag`,
  `taggedTupleUnionHirName`); (c) ir `taggedTupleUnionDefName`
  ("ZapTaggedUnion_<TypeId>", structurally deduped) + synthesized
  `union_def` TypeDefs in buildProgram's type walk + `resolveTypeName` and
  ZigType `.tagged_union` mapping for structural unions; (d) zir
  `appendZigIdentifier` now quotes Zig KEYWORDS (`continue` tags) and is
  used for union/enum variant renders; (e) zir function-return arm for
  `.tagged_union` declares the return EXPLICITLY via
  `set_imported_return_type` when a union_def exists (generic inference
  resolved to void at switch joins — the documented Gap-E failure).
- DISPATCH BLOCKED at a precise seam: hir `compilePatternBudgeted`'s
  `.tuple` arm now reroutes `{:tag, ...}` patterns to
  `tagged_variant_match` when `current_case_scrutinee_type` (new builder
  latch, set around case-arm compilation) is a tagged-tuple union — but
  the scrutinee's hir type is NOT the union: `case step(1)` scrutinees
  arrive as a fresh 3-tuple `{Atom, typevar, typevar}` (tag=null), i.e.
  the call's return type reaches hir through a signature path that
  GENERALIZED/inferred instead of the declared union. RULED OUT by
  instrumentation: the hir resolver's `.union_type` arm NEVER fires for
  the call (neither found-in-store nor UNKNOWN printed), and
  `substituteReturnTypeFromArgs` resolves through that same arm — so the
  call's return reaches hir through a path that never resolves the return
  TypeExpr (checker-recorded node/function type, or a shape-derived
  scrutinee inference: the fresh 3-tuple {Atom, tv, tv} matches the
  3-arity ARM PATTERN's shape, suggesting scrutinee-from-arms inference).
  RESOLVED (session 2, later): dispatch WORKS end-to-end — 5/7 probe
  green (both arms, mid-Atom payload bind, parametric alias). TWO final
  defects fixed: (1) the AST pattern codec was LOSSY — `patternToCtValue`
  encoded atom-literal patterns and binds identically (bare atom), and
  the decoder's lowercase heuristic turned `{:continue, n}` arm patterns
  into a bind named `continue` after any macro round-trip (Zest test
  bodies!); fixed with the `:`-prefix convention exactly like atom
  EXPRS (`prefixedAtomLiteralName`), keeping the legacy case heuristic
  for old encodes. (2) The rerouted variant payload re-checked its own
  tag (`match_atom` on payload slot 0) and failed at runtime; the
  correct lowering wildcards the payload pattern's tag slot — the
  variant dispatch already proves it (declared-union payloads never
  re-check their discriminant either).
  REMAINING for P1: QUALIFIED alias references (`Server.Next(state)`
  from a DIFFERENT struct) don't resolve ("cannot find type named
  `Verdict.AliasProbeTest.Next`") — bare in-struct alias refs work; the
  Server stdlib aliases need cross-struct qualified lookup in the alias
  resolution (types.zig findTypeAliasEntry + hir mirror). Also: the
  exhaustive-union else-prong drop (fixed for declared unions) needs the
  same coverage check for synthesized ZapTaggedUnion defs when a
  catch-all `_` arm coexists with full tag coverage.
  Historical note (superseded): that scrutinee analysis was CONTAMINATED — the instrumented
  run's probe was the construction-only variant; the {Atom, tv, tv}
  tuples were stdlib Stage `{:cont, …}` case patterns, and the silent
  union arm is likely a TypeExpr→TypeId MEMO hit (checker pre-populated a
  shared cache, so hir never re-enters the arm). With the full dispatch
  probe restored, the failing IR shape is: `case_block.pre_instrs` doing
  UNCONDITIONAL `index_get idx=0/1` + straight `case_break` — the
  decision degenerated to row-0 success with NO variant switch and NO
  atom test at all. NEXT (needs a rebuild — wait for any running merged
  suite first): instrument (a) whether hir's tuple→tagged_variant_match
  reroute fires for the dispatch case (print in the reroute branch), and
  (b) what pattern kinds reach ir `lowerCaseExprBody`'s matrix for
  both_arms; suspects: the reroute's latch never sees the union (memo'd
  call type still ≠ union), or `compilePatternMatrixForIr` /
  `compileTaggedVariantSwitch` treats the rerouted rows as irrefutable /
  unknown and collapses to row-0 success. Fix accordingly; then the reroute + existing switch_variant machinery should
  carry dispatch (IR consumes tagged_variant_match via
  `compileTaggedVariantSwitch` → `Decision.switch_variant` →
  `lowerDecisionTreeForCase` activeTag + `scrutinee.VariantName`
  extraction; variant-name keyword quoting may be needed there too).

**P4 findings (2026-07-24) — `use Server` SHIPPED at v1 scope
(test/server/use_test.zap + test/server/use_test/ fixtures; harness
30/0).**

What `use Server` generates (single-request-type v1): `__using__`
registers the `Server` before-compile hook; `__before_compile__` reads
the using struct's callbacks via reflection — presence from
`struct_functions(env)`, types from the NEW general intrinsic
`function_clause_param_types(capture, param_index)` (R = respond/3
param 0, responder type = param 1, state S = param 2, config C = init/1
param 0) — and splices, for a struct `Mod`:

- `@receives(Call(R))` + `pub fn zap_server_entry() -> Nil` (the spawn
  target; delegates to boot).
- `@receives(C)` + `pub fn zap_server_boot() -> Nil` — token-less
  `receive { … }` decodes the config handshake as C through the
  annotation (the generated `@receives` is LOAD-BEARING, proving
  macro-generated attributes attach), then `case Mod.init(config)`:
  `{:up, s}` → loop; `{:warming, step, s}` → `zap_server_warm` (only
  when `warm/2` is declared — see defaults below); `{:down, reason}` →
  `Process.exit_with(reason)`.
- `pub fn zap_server_warm(step :: Atom, state :: S) -> Nil` (only when
  `warm/2` exists): enacts the `Server.Next` verdict BEFORE any mail;
  `{:idle, s}` currently = `{:continue, s}` (hibernation deferred).
- `@receives(Call(R))` + `pub fn zap_server_loop(state :: S) -> Nil`:
  token-less receive of the `Call(R)` envelope,
  `(Server.responder_for(envelope) :: Server.Responder(REPLY))`, `case
  Mod.respond(envelope.request, responder, state)` enacting all four
  `Server.Response` verdicts, tail-recursing (TCO holds).
- `pub fn zap_server_close(reason :: Atom, state :: S) -> Nil`: runs
  `shutdown/2` when declared, then `:normal` RETURNS (clean exit —
  `Process.exit_with` is abnormal-by-design and would kill a linked,
  non-trapping caller; cost one debugging round) while any other
  reason `Process.exit_with(reason)`s.
- `start_link/1`, `start/1`, `start_monitor/1`: spawn the entry
  (`Process.spawn_link` / `Process.spawn` / `Process.spawn_monitor`
  with a macro-built qualified capture), send `config` as the
  handshake (Supervisor.start_link precedent), and return
  `(Pid.of(raw) :: Pid(Call(R)))` (+ the monitor ref). Wire stays
  untagged: the config phase strictly precedes anyone else knowing the
  pid; the loop phase carries only `Call(R)`.

Generated names are `zap_server_*` (the Zest `zest_*` precedent):
dunder names (`__server_entry__`) are UNCALLABLE by language policy
("cannot call underscore-prefixed function").

**v1 scope decisions (honest limits, all enforced LOUDLY via the new
`macro_error` primitive rather than silently):**
1. SINGLE request type: all `respond/3` clauses must agree on R
   (macro_error otherwise). Full `<Mod>.Mail` envelope synthesis
   (multi-request ask-arms + tell-arms + reminder arm) is deferred —
   it needs per-clause envelope variants and a tagged wire.
2. `perform/2` and `signal/2` are REJECTED at expansion when declared
   (macro_error): serving them needs the Mail union / a trapping loop.
   `Server.notify` remains available against hand-wired consumers.
3. `respond/3` and `init/1` are REQUIRED (pub); missing ⇒ macro_error.
4. No `warm/2` + a `{:warming, …}` verdict: since `Server.Boot` always
   contains the warming member, the generated case must cover it, so
   the no-warm arm exits loudly with `:missing_warm_callback` at
   runtime (a compile-visible error is impossible without verdict-flow
   analysis; a silent stub would mask the missing callback).
5. Typed `Process.spawn(&Mod.zap_server_entry/0)` by USER code returns
   an UNTYPED Pid this compile: hook-generated families enter the
   scope graph only after expansion (runReCollectFunctions), so
   call-site `function_get_attribute` reflection cannot see the
   generated `@receives` during the same fixed-point run. The
   generated starters are the supported (typed) entry points; the
   annotation is still generated and load-bearing for the token-less
   receives.
6. Ack-less start: `start_link` returns after the handshake send (the
   §3 "ack'd" refinement — parent blocking until init completes — is
   P5 material alongside supervision).

**Compiler primitives added for P4 (all general, no Zap names in
Zig):**
- `function_clause_param_types(capture, param_index)` intrinsic
  (macro_eval.zig, reflect_source-gated; capability_inference entry):
  per-clause declared param types as spliceable type AST; the
  capture-resolution logic is shared with `function_get_attribute`
  (`resolveCaptureFunctionFamily`).
- `macro_error(message)` intrinsic: author-facing comptime failure
  with an actionable message at the macro call site.
- Type-position `unquote(expr)` (parser.zig `parseUnquoteType`,
  `ast.TypeExpr.unquote_expr`, codec + resolver arms): quoted
  declarations can splice COMPUTED types into any type position —
  param annotations, return types, ascriptions, `Pid(Call(unquote(r)))`
  nestings. Encodes as the SAME `{:unquote, …}` node as expression
  unquotes, so quote substitution is shape-generic; both resolvers
  reject an escaped instance; the type decoder rejects an
  unsubstituted node (`InvalidCtValueShape`).
- Attribute `type_expr` codec round-trip (ast_data.zig): `{:@, [],
  [name, value|nil, type]}` third slot on encode + BOTH decoders —
  `@receives(M)`-class attributes previously LOST their type through
  any quote/decl round-trip.
- Macro-built node tolerance in decoders: capture arity slots may be
  evaluated-literal wrappers (`{0, [], nil}`), attr/capture name atoms
  may carry the `:` literal prefix (`intern_atom`), and empty slots
  arrive as the WRAPPED nil literal (`isNilCtSlot`). Unit tests for
  all of the above live in ast_data.zig.

**Defects found en route (root causes):**
- `@receives(...)` written INSIDE a `quote` block parses as an
  `__intrinsic__` EXPRESSION (the `@target(...)` statement form), not
  an attribute — generated attributes must be make_call-built
  (`Server.receives_attribute/1`) and spliced adjacent to their fn.
- `Process.exit_with` always self-terminates ABNORMALLY (runtime.zig
  `exit_with_reason` passes reason_kind=1): a generated close path
  exiting `exit_with(:normal)` killed linked callers; `:normal` must
  terminate by RETURNING.
- Test-fixture placement: multi-struct test files violate
  one-struct-per-file; the suite manifests gained the
  `test/**/*_test/*.zap` fixture-directory glob (`<name>_test/`
  directories hold the fixtures of `<name>_test.zap`; Zest.Runner
  ignores them — no generated Zest cases).

**P5 findings (2026-07-24) — supervision + polish COMPLETE (harness
32/0).**

- Supervised servers need NO new API surface: a supervisor's `dispatch`
  starts a `use Server` child exactly as the generated `start_link` does —
  `Process.spawn_link(&Mod.zap_server_entry/0)` + the config handshake
  (the wire discipline holds because the config send strictly precedes
  anyone else learning the pid, same as the starter).
  `test/server/supervised_test.zap` (+ fixture
  `test/server/supervised_test/counter.zap`) proves the loop: crash via a
  poison request whose verdict is `{:abort, :boom, total}` → the linked
  one_for_one supervisor observes `:boom` → restart → a FRESH pid serves a
  fresh round-trip against freshly-booted state (7, not pre-crash 5+7).
  Test-design note: the abort verdict exits the REQUESTING process with
  the abort reason (mid-death semantics), so the crash is induced through
  a sacrificial `spawn_monitor`'d client — the test process must never be
  the poison requester.
- `Server.stop` gained its first coverage (use_test "stopping"): `stop/2`
  with `:shutdown` on a non-trapping generated server, observed via
  `start_monitor`. Documented honestly: `stop/1` sends `:normal`, which a
  NON-trapping server IGNORES (Erlang `exit/2` semantics) — v1 generated
  loops (no trap) stop via `stop/2` or a `{:closing, …}` verdict.
- Guide chapter shipped: `docs/guides/server.md` (concurrency.md's
  voice/format; every code block lifted verbatim from the `test/server/`
  suites and mechanically verified against them).

Gotcha log: `parseTypeTerm`'s error hint already advertises `{:ok, i64}`
types; Stage/Stream deliberately use uniform-arity `{Atom, …}` tuples to
AVOID this gap — do not regress their shape. `zig build zir-test` is NEVER
run by the assistant (user runs it).

**(historical, superseded by the "true instance" block below)
Socket.Server on Server (2026-07-24) — the first production consumer
of `use Server`; harness 45/0 twice (all socket suites + the new
manager suite), http_server example compiled AND live-served.**

`Socket.Server` was rearchitected from a pure data-policy module (pool
state threaded through the acceptor's loop as plain `Socket.ServerState`
values) into the classic OTP split built ON the `Server` abstraction:

- **The acceptor keeps the blocking loop; the pool moves into a
  server.** Two constraints pin the acceptor process: only it can block
  in `Socket.accept` (it owns the listener fd), and only it receives
  the pattern's SIGNALS (handlers are `spawn_link`ed to it, and the
  supervisor's shutdown order is addressed to it — the tests and the
  example spawn handlers in the acceptor, so link topology is public
  contract). Everything else — live handler pids, draining flag,
  capacity verdict — is now the state of `Socket.Server.Manager`
  (`lib/socket/server/manager.zap`), a **`use Server` v1 struct**
  started per-acceptor by `Socket.Server.init` via the generated
  `start_link`. Every policy function in `Socket.Server` became an
  acceptor-side translation: observe a signal / a loop event, issue a
  typed `Server.request`, read the snapshot reply.
- **v1 codegen FIT — no hand-wired loop needed.** The pre-design
  expectation was a hand-wired P1 loop (notification-shaped
  acceptor→manager traffic would need `perform/2`, deferred in v1).
  Instead the protocol was designed all-request-shaped: ONE request
  union `Socket.Server.Command` (`Admit`/`Reaped`/`Probe`/`ForceClose`/
  `Close`) and ONE reply, the post-command `Socket.Server.Report`
  snapshot (`live`/`draining`/`at_capacity`). That satisfies v1's
  single-request-type scope, keeps the manager's mailbox a single
  deterministic `Call(Socket.Server.Command)` shape (untagged-wire
  discipline), makes admissions synchronous (natural backpressure and
  read-your-write ordering for the capacity gate), and needs no
  `perform`/`signal` at all — signals land at the ACCEPTOR by link
  topology, never at the manager. The uniform snapshot reply also
  avoids per-command reply unions and the impossible-variant unwrap
  arms they would force at call sites.
- **First non-scalar `use Server` customer.** `use_test` proved i64s;
  the Manager runs the generated machinery with a nominal-union request
  type, struct reply, struct state, and struct config
  (`Socket.ServerOptions` handshake) — reflection, `Call(union)`
  envelopes, verdict tuples carrying struct/union payloads
  (`{:reply, Report, Pool}`), and the `{:closing, …}` clean-exit path
  all worked UNMODIFIED. No compiler changes were needed.
- **Retirement stays single-sourced on the signal path.** `ForceClose`
  has the MANAGER kill every straggler (kill-all-before-reap-any
  preserved), but the pool is NOT emptied there: each victim's EXIT
  lands at the acceptor and is reaped back through `Reaped` until
  `live` reaches zero (`reap_victims`). No pid list ever crosses the
  wire, and a stray non-handler signal mid-reap never decrements the
  count — the old `reap_all` soundness argument carries over intact.
- **Manager lifetime.** `init` traps exits BEFORE `start_link`ing the
  manager: acceptor crash → link kills the manager; manager crash
  (pure bookkeeping) → reapable signal + the next request exits
  `:noproc` (loud, supervisor-restartable — the request path
  deliberately carries the death diagnosis instead of a special case).
  The graceful path closes the manager explicitly: `drain`'s tail sends
  `Close`, whose `{:closing, …}` verdict replies the final snapshot and
  RETURNS `:normal` (never kills the linked trapping acceptor). A
  drained handle is therefore TERMINAL — matching every in-tree caller,
  whose next act after `drain` is to exit.
- **Public API delta:** every `Socket.Server` function name, arity, and
  return type is unchanged, and the acceptor loops in the tests and the
  `http_server` example compile verbatim. Three surface notes:
  (1) `Socket.ServerState` is now a HANDLE — fields `{manager, options}`
  replacing `{live_pids, draining, options}`; every copy observes the
  same pool (the new `socket_manager_test` pins exactly this aliasing:
  it is red under the old value-threaded semantics). No test or example
  touched the removed fields (`.options` was the only field read).
  (2) `drain` is now terminal (closes the manager).
  (3) `Socket.ServerOptions` moved to its own file
  (`lib/socket/server_options.zap`) — see the defect below.
- **Defect found (manifest discovery):** co-locating
  `Socket.ServerOptions` with `Socket.Server` created a FILE-level
  cycle — `socket/server.zap` → `Socket.Server.Manager` (init starts
  it) while `manager.zap` → `Socket.ServerOptions` (its config) →
  "circular struct dependency detected" at manifest discovery, even
  though the STRUCT graph is acyclic. Resolved with the
  `Socket.RecvDecoder` neutral-home precedent: the shared data type
  moves to its own file. Rule of thumb: a `use Server` server's config
  type must not live in a file that references the server.
- New suite: `test/concurrency/socket_manager_test.zap` — drives the
  manager protocol without sockets (the pool tracks PIDS, not fds):
  admissions/retirements/capacity/draining classification through
  `init`/`admitted`/`wait_for_slot`/`reap_signals`/`Probe` stats, the
  full-grace straggler drain, and the empty-pool fast drain.

**(historical, superseded by the manager-dissolution block below)
Socket.Server as a true instance (2026-07-24) — the
ThousandIsland/Ranch consumer shape; harness 46/0 twice (all socket
suites re-expressed through the instance API + the manager-protocol
suite), http_server example compiled AND live-served (/, /crash,
fresh-pid /), Gate 1 exit 0.**

The previous rearchitecture (61a4b65) moved pool STATE behind a
`use Server` manager but left consumers writing their own accept loop
against `Socket.Server`'s policy functions. That inversion is gone:
`Socket.Server.start_link(&handler/0, options)` starts an INSTANCE that
owns its listener(s), acceptor process(es), and handler spawning; the
consumer surface is `probe`/`port`/`drain`/`stop` (thin wrappers over
`Server.request`/monitor) against the returned handle.

- **The handler-entry seam is the `Task.async` macro route.**
  `start_link`/`start` are MACROS taking the per-connection handler as
  a comptime capture; the expansion bakes it into a capture-less
  closure — `fn() -> Nil { Socket.Server.acceptor_main(unquote(handler)) }`
  — passed as a plain `fn() -> Nil` VALUE through `launch_linked` into
  each spawned acceptor, which threads it through its loop params and
  `Process.spawn_link(handler)`s it per accepted connection. No
  closure ever crosses a process; the accepted socket still reaches
  the handler by `send_move` + `receive Socket` adoption (the handoff
  mechanism unchanged). Two expansion gotchas (re-)proven: a macro
  CANNOT `@available_on`-gate itself (gate the expansion targets), and
  a quote-introduced BINDING is not referenceable by later statements
  of an expression-position expansion — single-evaluation of the
  options expr therefore lives inside the concrete `launch_linked`/
  `launch_unlinked` targets, not in a quote-bound local.
- **Handle identity + link topology.** The handle IS the pool
  manager's `Pid(Call(Socket.Server.Command))`; the manager is the
  LINK HUB: `start_link` links it to the caller, and every acceptor
  (spawned unlinked by `launch`) traps exits, handshakes
  (manager-bits u64, then `Socket.ServerOptions`, then index i64 —
  three untagged phases into a fresh mailbox), and links ITSELF to the
  manager. Cascades: handler crash → reaped, isolated; acceptor crash
  → manager dies → caller notified by link, siblings die `:noproc` on
  their next request; manager crash → every acceptor's next request
  exits `:noproc`; owner crash → instance collapses. Bind failure
  kills the instance and the linked caller — a refused start is LOUD.
- **Drain/stop semantics.** ONE shared pool per instance (not one per
  acceptor): `Drain` marks draining with the configured grace, `Stop`
  with grace 0; every acceptor observes the flag within one accept
  poll via its per-turn `Probe`, closes its listener, waits out
  `Report.sender_live` (its OWN handlers — the manager attributes
  handlers to acceptors via `Server.Responder.reply_to`, the reified
  caller identity, so no pid list ever crosses the wire), has the
  manager `ForceClose` only ITS stragglers, reaps the victims, and
  retires with `Drained`. The LAST `Drained` draws the `{:closing,…}`
  verdict; the manager returns `:normal`. `drain(server)`/`stop(server)`
  BLOCK on that exit via an internal monitor + correlated receive
  (`receive_mark_prepare`/`bind` + `await_correlated` — the caller's
  signal queue is never touched). Acceptors terminate the drain arm by
  RETURNING (never `exit_with(:normal)` — abnormal-by-design, it would
  kill the linked manager mid-close). `Server.stop(server)` (`:normal`
  signal) is a no-op on the non-trapping manager — documented; the
  instance stops are `Socket.Server.drain`/`stop`.
- **Pool + capacity became BETTER under the shared manager.** ONE
  manager serves the whole `pool_size` acceptor pool, so
  `max_connections` is now an EXACT pool-wide budget (the "shared
  counter process" refinement the old per-acceptor split deferred) —
  `per_acceptor_cap` is DELETED (transient overshoot ≤ pool_size-1 in
  the accept-vs-admit race window is documented). Port coordination
  is protocol-internal: acceptor 0 binds (reuse_port when pool > 1)
  and reports `Bound(port)`; siblings with an ephemeral configured
  port poll `Probe` until it lands (each poll a parked request — no
  signal-queue naps in the caller path, which could swallow a
  trapping supervisor's signals); consumers read it via
  `Socket.Server.port` (bounded request-poll). TLS rides an options
  transport union (`Socket.Server.Transport.Tcp | Tls(Tls.ServerConfig)`,
  a UNION-CONSTRUCTION field DEFAULT — works) dispatching the
  bind/accept pair to `Tls.listen`/`Tls.transport_accept` (each
  connection's own process then completes the handshake with
  `Tls.handshake`, under `handshake_timeout_ms`); TLS + pool > 1 exits
  `:tls_pool_unsupported` (the tls_listen ABI carries no reuse_port).
- **API delta.** Deleted: `Socket.ServerState` (the handle is the
  typed manager pid), `init`, `admitted`, `reap_signals`, `draining?`,
  `live_count`, `at_capacity?`, `wait_for_slot` (pub forms — all now
  non-pub acceptor internals), `drain(state)` → `drain(server)`
  (blocking, terminal), `wait_for_handlers`/`force_close_stragglers`/
  `reap_victims` (internal), `options/3`, `default_options`,
  `per_acceptor_cap`. Added: `start_link`/`start` macros,
  `probe`, `port`, `stop`, `launch_linked`/`launch_unlinked`/
  `acceptor_main` (pub expansion targets, doc-marked INTERNAL — the
  `Task.async_start` precedent). `Socket.ServerOptions` rebuilt
  around struct-field DEFAULTS (`%Socket.ServerOptions{address: …}`
  is a complete literal): address (required), transport, pool_size,
  backlog, accept_poll_ms, max_connections, shutdown_timeout_ms.
  New types: `Socket.Server.Transport`, `Socket.Server.Handler`
  (owner+pid pair in the pool); `Report` gained `sender_live`,
  `grace_ms`, `port`; `Command` is now Bound/Admit/Reaped/Probe/
  Drain/Stop/ForceClose/Drained. `Socket.Address.with_port` added
  (sibling rebind at the discovered port).
- **COMPILER DEFECT found + fixed (general gap, monomorphize.zig):**
  a generic call whose argument is a DIRECT struct-field access
  (`Process.kill(tracked.pid)` where `tracked = List.at(handlers, i)`)
  bound NO type arguments: the field read was stamped UNKNOWN at HIR
  time (its object's type was still a type var until List.at was
  specialized), and `resolveCallArgumentType`/`effectiveExprType` had
  local/param/call recoveries but NO `.field_get` recovery — the call
  site stayed unrewritten, the un-instantiated generic was dropped,
  and the dangling `call_named` misrouted through the ZIR builtin
  fallback as `zap_runtime.Process.kill` (Sema: "zap_runtime has no
  member named 'Process'", reported at the MODULE, 1:1 — a misleading
  location that cost the bisection). Fix: `effectiveExprType` gained a
  `.field_get` arm resolving the object's effective type and reading
  the field's declared type off the store (`structFieldDeclaredType`,
  handling both plain and `applied` struct types with parameter
  substitution), and `resolveCallArgumentType` routes non-concrete
  field_get args through it. Hoisting the field read to a local was
  the diagnostic workaround — NOT kept; the stdlib uses the direct
  field access.
- Follow-up noted: a supervised-INSTANCE acceptance (supervisor child
  = `Socket.Server.start_link`, restart on instance crash) is not yet
  in the suites; the old suites' Supervisor wrapper only pinned
  handler-crash isolation, which the instance tests cover without it.

**Socket.Server.Manager dissolved into Socket.Server (2026-07-24) —
`Socket.Server` IS the server: `use Server` on the facade struct
itself, the separate manager struct deleted; harness green, http_server
example compiled AND live-served, Gate 1 exit 0.**

The two blocks above stood the instance up with its pool state behind a
SEPARATE `use Server` struct (`Socket.Server.Manager`). That split is
gone: `Socket.Server` now carries `use Server` directly — its own
`init/1`/`respond/3` hold the `Socket.Server.Pool` state and serve the
`Socket.Server.Command` protocol, and the handle `start_link` returns
is `Socket.Server`'s OWN typed `Pid(Call(Socket.Server.Command))`. The
acceptor machinery stays as internal functions in the same struct (a
struct is a namespace; the acceptor entries still run as separate
worker processes spawned by the instance).

- **Starter-coexistence seam (the merge's one open question) — proven
  COEXISTENT; no codegen change needed.** `use Server` generates
  `start_link/1(config)`, `start/1`, `start_monitor/1` into the host;
  `Socket.Server` keeps its public MACROS `start_link/2(handler,
  options)` and `start/2`. An isolated probe (a `use Server` host
  declaring same-name macros/2, a local `stop/1` beside the imported
  `Server.stop/1`, and an in-struct call into the spliced starter)
  pinned the language behavior: a macro and a generated fn under one
  name form a single family dispatched by ARITY; both declarations'
  `@doc`s coexist (docs attach per name+arity, not per name); and a
  host function body resolves a `__before_compile__`-spliced member
  (`launch_linked` calls `Socket.Server.start_link(options)`
  in-struct). The P4 fallback considered for this seam — reflection-
  driven skip-starter-generation-if-declared in `lib/server.zap`'s
  `__before_compile__` — was therefore NOT needed: the generated
  arity-1 starters are exactly what `launch_linked`/`launch_unlinked`
  spawn the instance process through (they replaced
  `Socket.Server.Manager.start_link`/`start`).
  **(Updated 2026-07-25 by the "Elixir alignment" block below: the
  arity-2 declarations are now plain FNs, so the family is fn+fn
  dispatched by arity — still coexistent, both `@doc`s still attach
  per name+arity. `launch_linked`/`launch_unlinked` are DELETED;
  `start_link/2`/`start/2` now call the generated arity-1 starter
  in-struct directly, which is the same spliced-member resolution this
  seam proved.)**
- **The merge itself.** `init/1` + `respond/3` and the pool arithmetic
  behind them (`report_of`, `capacity_reached`, `contains_handler`,
  `without_handler`, `owned_count`, `kill_owned`) moved onto
  `Socket.Server`; `lib/socket/server/manager.zap` DELETED. The
  acceptor handshake targets the instance pid — semantics identical
  (same three untagged phases into a fresh mailbox, same link-hub
  topology, the hub now being the instance process itself). Config
  handshake unchanged: the generated boot receives the ONE
  `Socket.ServerOptions` value (the drain grace rides in
  `shutdown_timeout_ms` — no second config type ever existed).
  Manager's `normalized_pool_size` — duplicated only because the old
  split made `Socket.Server.acceptor_count` unreachable without a
  file cycle — is DEDUPED: `init` and the spawn path now share
  `acceptor_count`.
- **File graph verified acyclic under the new shape.**
  `socket/server.zap` → `command`/`report`/`pool`/`handler`/
  `server_options` (→ `transport` → `tls`); none of those files
  reference `Socket.Server` back. `Socket.ServerOptions` stays in its
  own file — one-struct-per-file requires it regardless, and the
  standing rule holds: a `use Server` host's config type must not
  live in (or depend on) a file that references the host.
- **Suite rename:** `test/concurrency/socket_manager_test.zap` →
  `test/concurrency/socket_server_protocol_test.zap`
  (`Concurrency.SocketServerProtocolTest`) — the instance-protocol
  suite, coverage kept 1:1 (admissions/retirements/capacity/sender
  identity/drained close + the fast empty drain), now starting the
  instance process through the generated `start_link/1` directly —
  which ALSO pins the macro/2-vs-fn/1 arity dispatch from a consumer
  file.
- Naming/identity: nothing called Manager survives in code, tests,
  examples, or guides; the two Socket.Server blocks above are
  historical records of the superseded shape.

**`use Socket.Server` (2026-07-24) — the using-macro consumer seat;
harness 52/0 (all socket + server + verdict suites + the new
`socket_use_test`), http_server example live-served in the use-form
(/, /crash, fresh-pid /), Gate 1 exit 0.**

- **DECISION: NO protocol/behaviour type for the handler contract.**
  The callback contract is enforced by reflection + `macro_error` in
  the using-macro, exactly like `use Server` enforces
  `init`/`respond`. Future trigger for revisiting: a
  connection-LIFECYCLE callback set (e.g. `handle_connection` /
  `handle_error` / `handle_close` dispatched over connection state)
  would justify a protocol; a single required function does not.
- **What `use Socket.Server` injects** (host-side, the
  `__using__`/`__before_compile__` mechanics of `lib/server.zap`
  mirrored; hook name `"Socket.Server"`): the contract check —
  `handle_connection/1` present (`struct_functions`) AND every
  clause's param 0 typed `Socket`
  (`function_clause_param_types` + `type_name`) — then three decls:
  `pub fn zap_socket_entry() -> Nil` (the per-connection spawn
  target: the `receive Socket { c -> c }` adoption preamble consumers
  of the two-arg primitive write by hand, then
  `Host.handle_connection(conn)`); thin starters
  `pub fn start_link(options :: Socket.ServerOptions)` /
  `pub fn start(options)`, each
  `Socket.Server.start_link(&Host.zap_socket_entry/0, options)` (its
  unlinked twin for `start`) returning the ordinary typed
  `Pid(Call(Socket.Server.Command))` handle. NOTHING else moves onto
  the host — `port`/`probe`/`drain`/`stop` stay on `Socket.Server`
  (they take the handle; no duplication). The entry carries NO
  `@receives`: handlers are spawned as plain
  `Process.spawn_link(fn_value)` and adopt via the explicit typed
  `receive Socket`, mirroring the hand-written handler path exactly.
  The two-arg `Socket.Server.start_link(handler, options)` macro
  stays public as the PRIMITIVE (Elixir keeps both the
  handler-module option and `use Handler`); the guide documents the
  use-form as the idiomatic path. **(Superseded 2026-07-25 by the
  "Elixir alignment" block below: the two-arg primitive is now a
  plain FUNCTION, not a macro — the generated arity-1 starters call
  it as an ordinary function. Everything else here still holds, and
  seam (1) below is simply no longer exercised by these starters.)**
- **Rendered contract errors** (all three manually verified in the
  iso harness; a compile-fail fixture cannot live in a positive
  suite): missing callback — ``error: `use Socket.Server` requires a
  `pub fn handle_connection(connection :: Socket) -> Nil` callback —
  the per-connection entry the instance runs in a fresh process for
  every accepted connection``; unannotated param — ``error: `use
  Socket.Server` requires `handle_connection/1` to annotate its
  connection parameter as `Socket` (`pub fn
  handle_connection(connection :: Socket) -> Nil`) — the generated
  adoption entry hands the callback the accepted `Socket` ``;
  mistyped param (probe used `String`) — ``error: `use Socket.Server`
  requires `handle_connection/1` to take the accepted connection as
  `Socket` (`pub fn handle_connection(connection :: Socket) -> Nil`)
  — found `String`; the instance moves each accepted `Socket` to the
  fresh handler process and the generated `zap_socket_entry/0` adopts
  it before calling the callback``. Each points at the host struct
  declaration.
- **Seams proven en route** (none needed compiler changes): (1) a
  MACRO CALL inside a hook-generated function body IS expanded — the
  before-compile hook appends items and the fixed-point loop
  re-enters, so the generated `start_link/1` body's two-arg
  `Socket.Server.start_link(...)` call expands normally; (2) a typed
  `receive Socket { … }` round-trips through `quote` (the codec's
  `{:receive, meta, [type, clauses, after]}` first slot carries the
  type token — token-less receives + `@receives` are NOT the only
  quotable shape); (3) an in-struct call of the spliced starter from
  the host's own `main` works (http_server — the starter-probe
  finding extended to the bin pipeline).
- **Defect found (stale installed stdlib, root-caused):** the example
  initially failed `error: use of undeclared identifier
  'HttpServer__start_link__1'`. Root cause: `zig-out/lib` is an
  INSTALLED stdlib snapshot, and the example's project root
  (`examples/http_server`) has no stdlib tier, so `resolveZapLibDir`
  fell through to the exe-relative walk-up and served a
  PRE-DISSOLUTION copy (it still contained
  `socket/server/manager.zap`, visible as
  `Socket_Server_Manager__start_link__1` in the IR dump) whose
  `Socket.Server` had no `__using__` — and `use X` with no
  `__using__/1` SILENTLY injects nothing (macro.zig
  `expandUseDirective` returns null), so the failure surfaced only as
  the downstream ZIR dangle. Fixed by syncing `zig-out/lib` to the
  source tree (exactly what the install step produces); examples are
  compiled against the installed copy, so lib edits require a
  refreshed install even though `zap test` under a project-root
  stdlib does not. Follow-up worth considering (pre-existing,
  unchanged here): a LOUD diagnostic when `use X` finds no
  `__using__/1`.

**Socket.Stream protocol (2026-07-24) — handlers are transport-generic;
the connection VALUE has a protocol. Harness 55/0 (52 prior + 3 new
stream-protocol cases; 7 consecutive green runs — see the verification
record below for the two load-flake runs), http_server example
live-served with the protocol-typed handler (/, /crash → connection
dropped + server survives, / → fresh handler pid).**

- **Supersede note.** The earlier "NO protocol/behaviour type" decision
  (the `use Socket.Server` block above) was about the HANDLER-MODULE
  contract — which callbacks a host must declare — and STANDS: that
  contract remains reflection + `macro_error`, exactly like
  `use Server`. THIS protocol is over the CONNECTION VALUE:
  `pub protocol Socket.Stream` (`lib/socket/stream.zap`) is the minimal
  I/O contract a per-connection handler needs, so a handler typed
  against it is transport-generic and unit-testable off-socket.
- **Surface: `recv/3` → `Socket.Recv`, `send/3` →
  `Result(i64, Socket.Error)`, `close/1` → `Bool`** — the EXACT
  fullest forms of the `Socket` surface (`Socket.recv/3`,
  `Socket.send/3`, `Socket.close/1`), so the `Socket` impl is a
  three-line delegation. The contract is the intersection the in-tree
  handler path actually calls (echo fixtures + http_server:
  recv/3, send/2→send/3(…,0), send_all/3≡send/3, close/1), kept
  deadline-carrying (a server handler must bound its I/O). ONE arity
  per method name — the impl-conformance validator matches by name
  with a single arity slot (collector.zig `validateImplConformance`),
  so convenience arities stay on the concrete types. Excluded by
  design: `recv_exact`/`recv_blob`/`send_some`/`shutdown`/`chunks`/
  `fold`/address accessors (concrete-`Socket` concerns; the two-arg
  primitive remains the escape hatch) and `Socket.Datagram`
  (message-oriented, no byte stream/EOF — never a `Socket.Stream`).
  WebSocket trigger recorded: once an HTTP layer exists, a framed
  protocol (WebSocket) layers on ANY `Socket.Stream` as a new
  implementor — that is the moment a second production impl appears.
- **One impl covers TCP + Unix-domain + TLS:** a TLS connection IS a
  `Socket` (`Tls.accept`/`connect` return the same `%Socket{}` handle;
  lib/tls.zap struct doc), so `impl Socket.Stream for Socket` (in
  `lib/socket/stream.zap`, beside the protocol — the
  `lib/<type>/<protocol>.zap` placement precedent) serves every
  transport the runtime hands out. There is NO separate TLS connection
  type; no per-transport receive typing was needed anywhere.
- **Handoff stays concretely typed; boxing is in-process, at the
  call.** The acceptor still `send_move`s the concrete `Socket`; the
  generated `zap_socket_entry/0` still opens with `receive Socket`;
  the ONLY change is the callback call now boxes (`box_as_protocol`)
  the adopted `Socket` into the `Socket.Stream` existential because
  `handle_connection/1` is protocol-typed. Boxed existentials are
  never wire-sent.
- **Contract check now demands the protocol type:**
  `use Socket.Server`'s `__before_compile__` requires every
  `handle_connection/1` clause param 0 to `type_name` ==
  "Socket.Stream" (`type_name` renders the dotted annotation
  verbatim); all three macro_error texts updated to name
  `(connection :: Socket.Stream)` and explain the box-at-call.
  Decision: the check is STRICT (a concrete `Socket` annotation is
  rejected — verified: probe rendered ``found `Socket` `` through the
  same mistyped-param error) — one user-facing contract, one
  documented shape; a handler needing the wider concrete surface
  uses the two-argument primitive, which is exactly the documented
  split. All three rendered errors verified in the iso harness,
  each pointing at the host struct declaration: missing callback —
  ``error: `use Socket.Server` requires a `pub fn
  handle_connection(connection :: Socket.Stream) -> Nil` callback —
  the per-connection entry the instance runs in a fresh process for
  every accepted connection``; mistyped param (probes used `String`
  and `Socket`) — ``error: `use Socket.Server` requires
  `handle_connection/1` to take the connection as the
  `Socket.Stream` protocol (`pub fn handle_connection(connection ::
  Socket.Stream) -> Nil`) — found `<T>`; the instance moves each
  accepted `Socket` to the fresh handler process and the generated
  `zap_socket_entry/0` adopts it and boxes it as a `Socket.Stream`
  at the callback call (write your handler against the protocol; it
  stays testable with any in-memory `Socket.Stream` implementor)``;
  the unannotated-param arm names the same expectation.
- **The non-TCP proof** (`test/concurrency/socket_stream_protocol_test.zap`
  + fixtures): (1) static dispatch — `Socket.Stream.recv/send/close`
  on CONCRETE `Socket`s drive a real loopback pair (the checker's
  `resolveProtocolDispatch` concrete path); (2) an in-memory
  `Scripted` stream (process-backed transcript fixture; its `recv`
  replies route through `Socket.RecvDecoder.decode`, the same status
  vocabulary the real receive path uses, so the fixture cannot drift
  from `Socket.Recv` semantics) is served DIRECTLY by the `use
  Socket.Server` host's `handle_connection` — the Scripted value
  boxes at the call exactly like the adopted `Socket` does — and the
  transcript pins all three methods dispatching through the box
  vtable; (3) the SAME host serves real TCP through the generated
  starters. Honest scope: the ACCEPTOR path stays concrete — accept
  is OS-level, so a fake transport cannot ride through the instance;
  new transports plug in at the `Socket.Server.Transport` union with
  an accept path yielding a `Socket.Stream`-implementing connection
  value. The protocol makes the HANDLER transport-generic.
- **COMPILER DEFECTS found + fixed (all general dotted-protocol name
  seams — `Socket.Stream` is the first NAMESPACED protocol with
  methods; `Memory.Manager` is dotted but zero-method, so none of
  these paths had ever run for a dotted name):**
  1. `ir.zig maybeBoxAsProtocol` built the impl-lookup protocol
     `StructName` as a SINGLE part (`&.{protocol_id}`) — can never
     match a registered 2-part protocol (`structNamesMatch` compares
     part counts first) → call-site auto-boxing silently skipped →
     Sema "expected ProtocolBox, found Socket". Fix: split the base
     protocol name on '.' exactly like the target-type split beside
     it.
  2. `ir.zig` protocol-dispatch detection compared the box's ZigType
     name (ORIGINAL dotted "Socket.Stream", from the interned
     `protocol_constraint`) against the HIR call qualifier
     (dot-SANITIZED "Socket_Stream") with `mem.eql` → the protocol
     call fell through to the mangled `call_named` fallthrough and
     misrouted into the `zap_runtime.Socket_Stream` builtin fallback.
     Fix: compare via `namesEqlDotSanitized` (the established
     bridging comparator); same fix in
     `findProtocolMethodSlotForReceiver` and `findProtocolMethodSlot`
     (vtable-def lookup), and `protocolNamePrefixLengthInText` now
     accepts '.' as a segment separator alongside '_'.
  3. `zir_builder.zig` composed `@import("<protocol>VTable")` module
     names from IR-carried (dotted) protocol names at FOUR sites —
     `protocol_dispatch`, `protocol_box_retain`, `protocol_box_share`,
     `protocol_box_drop`/`aggregate_component` — while the synthetic
     vtable modules are registered dot-sanitized
     (`Socket_StreamVTable`); `protocol_box_unbox`/`vtable_eq`
     already sanitized in place. Fix: shared
     `dotSanitizeModuleNameInPlace` helper, applied at all six sites.
  Latent, NOT needed here, recorded: the TypeExpr→ZigType protocol
  match at ir.zig ~16326 compares only the LAST name part, so a
  dotted protocol referenced inside a protocol METHOD SIGNATURE
  (self-referential positions like `Option(Error)`-style) would not
  resolve to a protocol box; `Socket.Stream`'s signatures don't
  self-reference.
- **Verification record (iso harness, 55 cases = 52 prior + the 3 new
  stream-protocol cases):** two initial full runs failed ONLY
  `tls_server_test`'s 4-concurrent-client case (3/4 round-trips, two
  different seeds) — root-caused as a LOAD FLAKE, not a regression:
  both failing runs had a stray `__manifest-incremental-daemon`
  spinning a full core through the test phase; the SAME seed rerun
  green on the same binary, the case is green in isolation, and 5
  further fresh-seed runs were 55/0 (7 consecutive green). A control
  harness at HEAD lib/tests under the same compiler binary was 52/0.
  The 4-way concurrent TLS handshake case is load-sensitive (serial
  handshakes in one acceptor under a 5 s client deadline) — same
  character as the E7-under-load note.
- **Gate-1 verdict for this change: NO regression attributable to the
  diff; the gate could not complete cleanly in this session's
  environment AT HEAD EITHER.** Evidence, in full: (1) under `zig
  build test` (fork flags; sandboxed and unsandboxed) the same steps
  reported `failed command` at the DIFF and at a stashed-HEAD control
  — aggregation guard + E7 kernel (bit-identical cached binaries in
  both runs) and the `main.zig` staging suite; (2) every one of those
  binaries, BUILT FROM THE DIFF, passes standalone — guard 8/8 (also
  with the gate's exact `--seed`), E7 380 passed/1 skipped, staging
  227/227, addr2line E2E 3/3 (which drives full `zap run`
  Debug + ReleaseFast script compiles of the changed stdlib
  end-to-end); (3) both gates eventually WEDGE in the E2E phase with
  idle test binaries — the `zap` CLI children spawn
  `__manifest-incremental-daemon` processes that outlive the step
  holding the runner's `--listen` pipes (orphaned daemons also burn a
  core and load-flake the TLS/E7 cases — verification record above;
  `pkill` them between runs). Setting `ZAP_NO_MANIFEST_DAEMON=1`
  globally for the gate is NOT the fix: the `P4J2: manifest daemon
  build propagates path allocation failure` test then fails by
  design (`.fallback = .daemon_unavailable` instead of exercising
  the daemon path). The runner-level `failed command`-despite-
  standalone-green behavior is an open ENVIRONMENT issue (zig 0.16
  build-runner protocol vs this session's process handling), not a
  code defect on either side of the diff.
- **DEFECT 4 (language footgun, resolved by the documented in-tree
  convention — NOT a compiler change): the same-name impl-method
  loop.** `impl Socket.Stream for Socket` declares
  `recv/3`/`send/3`/`close/1` — the SAME names + arities as `Socket`'s
  own fns. Impl function groups are spliced onto the target struct's
  HIR function list and EMIT under the target-member symbol
  (`Socket__recv__3`), so an impl body that calls the same-named
  target fn resolves back to the IMPL METHOD ITSELF —
  `tail_call Socket__recv__3` inside `Socket__recv__3` (loopified
  infinite spin; first surfaced as 14/55 harness cases dying on the
  60s SIGALRM reaper, including untouched socket suites, because
  EVERY `Socket.recv/send/close` call site can route into the spliced
  clone). This is the ALREADY-DOCUMENTED `impl Stringable for Atom`
  rule ("`Atom.to_string` resolves back to this impl method — using
  the Zap-level dispatch would loop forever"): a colliding impl
  method must call the shared handle core / runtime primitive, never
  the same-named target fn. Resolution: `recv` →
  `Socket.recv_from_handle` (the existing ONE decode core); `send` →
  NEW `Socket.send_to_handle` (the send-side core, extracted so
  `Socket.send/3` and the impl share ONE all-or-error body — the
  `recv_from_handle` pattern); `close` → `:zig.SocketRuntime.close`
  (one-line primitive, the Atom precedent). The residual symbol
  ambiguity (struct fn vs impl clone under one member name) is benign
  ONLY because both bodies are now the same core — the deeper fix
  (impl groups emitting under a protocol-qualified symbol, with the
  vtable-adapter and concrete-dispatch naming made impl-aware) is
  recorded here as the long-term language work.

**Elixir alignment — fn-pointer sendability and plain-function
starters (2026-07-25). `Socket.Server.start_link/2` and `start/2` are
now ORDINARY FUNCTIONS, not macros; harness 64/0 (socket, server, TLS,
task, concurrency suites + a new fn-send suite), http_server example
live-served, Gate 1 exit 0.**

The user's complaint was exact: "start_link and friends are macros;
Elixir doesn't need macros for these." They were macros for ONE
reason — the per-connection handler had to be baked into a
capture-LESS acceptor entry at COMPILE TIME, because a handler could
not reach a spawned acceptor any other way. That reason is gone.

- **A bare function value is now walker-sendable — the enabler.**
  `runtime.zig` gained `isWalkerFunctionPointer` (only a `.pointer`
  of `size == .one` whose child is `.@"fn"` — precisely the lowering
  of a Zap `fn(..) -> R`), folded into `isWalkerScalar` so ONE
  predicate change flows through every scalar consumer:
  `measureValue`/`writeValue`/`deserializeValue`, the
  `releaseWalkerValue` no-op arm, `isScalarShapedStruct` +
  `scalarShapedByteSize`/`writeScalarShapedBytes` (so a struct of
  scalars-plus-functions still takes the stack-buffer send fast
  path), and the flat-container region-move predicates. The type
  layer mirrors it: `TypeChecker.typeIsWalkerSendableBudgeted` gained
  a `.function => true` arm (the N10 send/receive mirror must keep
  agreeing, three-paths style). The ZIR layer needed two arms:
  `emitContainerElementTypeRef` gained `.function` (so
  `receiveMessage(T)` monomorphizes on a function message type), and
  `emitClosureSignatureTypeRef` gained `.nil` alongside `.void` (Zap's
  `Nil` IS `void`; without it every concrete `fn(..) -> Nil` type
  position failed to emit).
  RATIONALE, recorded in the code: Zap processes are FIBERS sharing
  ONE address space but owning SEPARATE HEAPS. A DATA pointer names a
  cell in the sender's private heap, so it must be deep-copied (or
  rejected). A FUNCTION pointer names the process-invariant CODE
  SEGMENT of the one binary — neither allocated nor owned nor
  reclaimed by any heap, and the SAME address in every process — so
  copying the address IS the correct copy semantic. BEAM's "code
  travels by identity", specialized to the named, capture-less
  functions Zap already supports.
  DISTRIBUTION CAVEAT (stated in the code comment too): this is sound
  WITHIN ONE BINARY. A cross-node send would carry a meaningless
  address; distribution must ship the link-time function-id/vtable
  registry designed in `docs/closure-sendability-brief.md` §1 and
  resolve the id on the receiving node. Nothing here moves CAPTURING
  closures: their `{call_fn, env}` lowering has a heap `env` field, so
  `isWalkerSendable` still rejects them field-by-field — the
  deliberate v1 posture of that brief.
- **POSITION RULE (the design constraint that shaped the handshake).**
  A `fn(..) -> R` is a bare function pointer only in TOP-LEVEL MESSAGE
  or PARAMETER position. As a struct FIELD or container ELEMENT it
  resolves to the boxed `Callable` existential
  (`TypeChecker.resolveFieldTypeExpr` /
  `callableConstraintFromFunctionTypeId` — the first-class-closure
  unified model), whose `data_ptr` names the sender's heap and is
  therefore correctly unsendable. So the handler CANNOT be a field of
  the handshake struct; it rides its OWN receive phase. The acceptor
  handshake accordingly went from THREE untagged phases
  (`u64`, `Socket.ServerOptions`, `i64`) to TWO: one
  `Socket.Server.Handshake` struct (`lib/socket/server/handshake.zap`
  — instance bits, options, index) then the `fn() -> Nil` handler.
  One receive phase, one shape, still strictly before anyone else
  knows the acceptor's pid.
- **What changed in `lib/socket/server.zap`.** `start_link/2` and
  `start/2` are `pub fn`s taking `connection_handler :: fn() -> Nil`;
  they call the shared `launch` directly. `launch_linked` and
  `launch_unlinked` are DELETED (they existed only as macro expansion
  targets). `acceptor_main` is now a PRIVATE, STATIC, ZERO-ARGUMENT
  entry — the same `&Socket.Server.acceptor_main/0` for every
  instance — spawned by `spawn_acceptors` and handed its handshake and
  handler by message. Everything else is untouched: topology, link
  hub, drain/stop choreography, capacity, pool port coordination,
  `probe`/`port`/`drain`/`stop`, and the `use Socket.Server` codegen
  (its generated `start_link/1`/`start/1` now call a plain fn instead
  of expanding a macro — simpler, and the arity-1/arity-2 family still
  dispatches by arity with both `@doc`s coexisting).
- **`Task.async/1` stays a MACRO — blocker recorded, not papered
  over.** The same conversion was attempted and reverted. `Task`'s
  worker must be instantiated at `result_type`: it decides the
  `receive` decode of the entry and the `send_correlated` encode of
  the reply. Zap monomorphizes only through ARGUMENT/receiver types
  (a generic Zap function is emitted once with Zig `anytype` params),
  so a ZERO-ARGUMENT generic spawn entry has nothing to instantiate
  from — the probe emitted a single un-instantiated
  `Task__serve_entry__0` and failed ZIR emit on the
  `receive fn() -> result_type` whose type var never resolved. Two
  secondary findings from the same probe: a receive-bound `fn`-typed
  local is not directly callable ("dynamic Function dispatch is not
  supported" — `recordCasePatternBindingTypesWithOwnership` bails on
  a scrutinee type containing type vars, so the binding type is never
  recorded); pass it to a `fn`-typed PARAMETER instead, which is the
  established stdlib idiom. The enabling language capability, when it
  is wanted: monomorphize a generic function referenced by CAPTURE
  through the ENCLOSING instantiation's substitution (and make
  `extractSpawnEntryGroup` + the ZIR `decl_ref` path agree on the
  instantiated symbol). Until then `Task.async` is a compile-time
  capability with no Elixir analogue, like `Process.spawn/1` reading
  `@receives(M)`.
- **`Process.spawn(entry, argument)` (BEAM's `spawn(M,F,A)`) — SCOPED
  OUT, with the reasons.** (1) NAME: `Process.spawn/2` is already the
  Decision-Gate-0 memory-manager macro, which MUST stay comptime;
  adding a same-arity fn family under that name is ambiguous, and
  shipping the argument form on only `spawn_link/2`/`spawn_monitor/2`
  would be a deliberately asymmetric API. (2) REACH: the argument form
  would serve only CONCRETE arity-1 entries — the capture
  `&Struct.entry/1` must name a concrete function, so a generic entry
  hits exactly the `Task.async` blocker above, which is the one caller
  that wanted it. The runtime half is designed and cheap if it is ever
  wanted: a Zig-side `PointerEntryTrampolineWithArgument(EntryPtr,
  ArgType)` reading a malloc'd `{entry, blob_ptr, blob_len}` from the
  kernel's opaque argument slot and `deserializeMessage`-ing the
  argument into the CHILD's heap (Erlang's copied-args semantics, the
  same walker a message uses). Nothing in-tree needs it today: the
  handler now travels as an ordinary message.

## 11. Open questions (settle during P0/P4)

- `Responder` reply-type inference from `respond` clause vs annotation
  (plan assumes clause inference).
- `Server.Signal.Reminder` payload: `Atom` for v1 or parametric.
- Deferred verb stays `respond` (callback/function share the word
  deliberately); `fulfill` is the fallback if it confuses in practice.
