# Closure Sendability — Design Brief (Wave 4)

Status: DESIGN ONLY — implement on demand, after the `Callable` existential
(docs/first-class-closures-plan.md) is the sole closure representation.

## Problem

`Process.send` serializes messages through the walker into the receiver's
process heap (isolated heaps, BEAM model). A closure is a `Callable`
existential — `ProtocolBox {data_ptr, vtable}` — whose `data_ptr` names an
environment struct on the SENDER's heap, allocated under the SENDER's memory
manager. Today closures are rejected at the spawn/send boundary. Wave 4 makes
`fn(A) -> B` values first-class message payloads, which unlocks
`Process.spawn(fn() { ... })` with captures and worker-pool task shipping.

## Design

**1. Code travels by identity, environment travels by value.** The vtable
pointer is process-invariant (same AOT binary; no dynamic code). Only the
environment struct is serialized. Wire form: `{vtable_id :: u32, env bytes}`,
where `vtable_id` indexes a link-time registry of closure vtables (the ORC
table gives the precedent). The env bytes are the ordinary walker encoding of
the environment struct — closures nest transitively for free.

**2. Per-closure walker glue, emitted at monomorphization.** The walker
cannot traverse an erased `data_ptr`. Each compiler-generated closure struct
already gets `impl Callable` + `__drop__`; Wave 4 adds two more generated
vtable slots: `__send_measure__` (walker size pass) and `__send_write__` /
`__send_read__` (serialize into the envelope / rebuild on the receiver's
heap under the RECEIVER's manager). This is the "Phase-3-scale glue": one
mechanical emission per closure type, zero runtime discovery.

**3. Sendability is a transitive compile-time property.** A closure is
sendable iff every captured value's type is sendable (scalars, String, Blob,
Pid, sendable structs/unions, sendable closures). The check runs where the
closure type is formed, and only ERRORS at a send/spawn boundary whose
message type contains a non-sendable closure — same staging as the existing
walker sendability rules. Diagnostics name the offending capture, not just
the closure: `closure captures `conn :: Tls.Client` which is not sendable`.

**4. Manager coupling.** `__send_read__` allocates via the receiver-context
manager exactly like walker struct rebuild; ARC receivers start rebuilt
captures at refcount 1 (fresh ownership), Arena receivers bulk-own them.
Blob/String captures go through their existing share-on-send path (refcount
bump, no byte copy) — the glue calls the same primitives the walker uses for
fields.

**5. Typed handles compose unchanged.** `Pid(fn(i64) -> i64)` and
`@receives(fn(i64) -> i64)` need no new machinery: the message type is the
`Callable` instantiation, and `receive` binds a callable value directly.

## Non-goals

- No cross-BINARY sends (vtable ids are link-local; distribution is its own
  campaign and would ship named-function references, not closures).
- No mutable shared captures: the copy semantics are BEAM's (value copy),
  never shared mutable state.

## Cost & trigger

Roughly: registry + two vtable slots in the closure emitter, walker
integration, sendability predicate + diagnostics, tests (send closure /
nested closure / each manager pairing / negative diagnostics). Implement when
first needed — the trigger is spawn-with-captures or task shipping appearing
in a real workload; nothing else in the concurrency plan depends on it.
