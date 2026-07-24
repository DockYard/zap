# `Server` — Zap's stateful-server abstraction (design + implementation plan)

Status: APPROVED design; implementation in progress under the phase plan in §9.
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

## 9. Implementation phases (TDD; commit per phase)

- **P0 — tuple-union verdicts (IN PROGRESS, findings below)**: make
  `{:continue, s} | {:close, Atom, s}`-style types work end-to-end.
- **P1 — core without macros**: verdict aliases, `Server.Signal`,
  `Responder`, `Pending`, serve loop as plain functions; hand-written entry
  in Zest suites.
- **P2 — client surface**: `request` (3 clauses)/`notify`/`response`/
  `respond`/`stop` + by-name overloads; failure-semantics suites.
- **P3 — timers**: `remind_in`/`forget` (pure Zap first: helper process
  over `receive … after`).
- **P4 — `use Server` layer**: envelope synthesis from callback clauses,
  entry generation, start functions, defaults.
- **P5 — supervision + polish**: child-spec helper, guide chapter, docs.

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

Gotcha log: `parseTypeTerm`'s error hint already advertises `{:ok, i64}`
types; Stage/Stream deliberately use uniform-arity `{Atom, …}` tuples to
AVOID this gap — do not regress their shape. `zig build zir-test` is NEVER
run by the assistant (user runs it).

## 11. Open questions (settle during P0/P4)

- `Responder` reply-type inference from `respond` clause vs annotation
  (plan assumes clause inference).
- `Server.Signal.Reminder` payload: `Atom` for v1 or parametric.
- Deferred verb stays `respond` (callback/function share the word
  deliberately); `fulfill` is the fallback if it confuses in practice.
