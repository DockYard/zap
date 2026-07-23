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
  CORRECTION: that scrutinee analysis was CONTAMINATED — the instrumented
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
