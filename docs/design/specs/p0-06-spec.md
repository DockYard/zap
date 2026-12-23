# P0-06 spec: exact tuple-shape proofs before native extraction

Design only: no code, ledger or test changes were made. No build was run.
Anchors are at Zap HEAD `5cf3ec87` (branch `security/remediation-wave-4-p0-07-pattern-identity`) and fork HEAD
`c412090437` (branch `security/remediation-wave-4-p0-07-zir-inspection`). P0-07 still owns the spine and its CS-55
follow-up and R4-F4 work will move line numbers in `src/ir.zig`/`src/hir.zig`; every anchor below also names its function.

Inputs read:
- ledger record P0-06 in full (audit refs, dependencies, scope, tests, matrix, performance, assigned finding
  RECON-2026-11-27-F09, restart), plus P0-07 (status, R4-F4), P0-15 (scope, edges), `pending_user_decisions`
  (DEC-P0-06-FORK-SEMA), `performance_baselines` (W0-COMPILE-GENERATIONS) and `canonical_commands`;
- audit program P0-06 (`portfolio-p0-p1.jsonl`) and verification V216 (`final-confirmed-candidates.jsonl`: first verdict
  and three panel judgments) in `tmp/analysis/security-audit-2026-07-29/`;
- `docs/security-remediation/roadmap.md` (Wave 4) and `tmp/analysis/campaign-scoping-2026-11-26/report.md` (P0-06, P0-15,
  lane plan);
- `tmp/lane-handoff/lane-b-p1prog03a-spec.md` (structure) and `tmp/lane-handoff/p0-01-spec.md` (matrix conventions);
- the code cited below, in Zap and in the fork.

Terms used below:
- **Native extraction** is an IR `index_get` (lowered to fork `elem_val_imm` today) that reads one element of a tuple.
- A **shape proof** is the fact "this value is a tuple with exactly N elements". It has two parts: **kind** (it is a tuple at
  all) and **exact arity**.
- A **static** proof comes from the Zap type: the scrutinee's HIR type is a tuple type with exactly N elements.
- A **dynamic** proof is a predicate evaluated per Zig instantiation. It folds at comptime for every Zig type except
  `runtime.Term` and optionals, where it runs at runtime.
- An **instantiation** is one Zig Sema specialization of an emitted function. A Zap `Term` parameter lowers to
  `anytype` (`src/zir_builder.zig:764-787`, `.term` hits the `else => none` arm; used at `:6030`), so one Zap function
  has one instantiation per Zig argument type.
- A **represented sum** is a tagged-tuple union that lowers to a synthesized Zig `union(enum)` (`src/ir.zig:22737-22763`).

---

## 1. Current state

### 1.1 How a tuple pattern is lowered today

| Stage | What happens | Where |
|---|---|---|
| Type check | Tuple sub-pattern types come from the parent only when it is a tuple and the index is in range; otherwise the element is silently `UNKNOWN`. There is no arity or kind diagnostic. | `src/types.zig:3287-3296` (assignment), `:3413-3422` (case) |
| HIR matrix | `compileTupleCheck` collects the distinct arities, sorts them **ascending** and chains `check_tuple` nodes (smallest arity outermost). Each node's `failure` is the next arity, ending in the fallback rows. | `src/hir.zig:2855-2989` (sort at `:2881`) |
| HIR node | `CheckTupleNode { scrutinee, expected_arity, element_scrutinee_ids, success, failure }`, shared by case arms and function clauses. | `src/hir.zig:1002-1013` |
| Case lowering | `.check_tuple` emits `index_get` for every element **at once**, with no predicate and no guard, then lowers only `ct.success`. **`ct.failure` is never lowered.** | `src/ir.zig:14980-15042` (`lowerDecisionTreeForCaseNode`) |
| Clause lowering | `.check_tuple` emits `match_type { expected_type = .tuple, expected_arity }`, a `guard_block` on it holding the extractions and the success subtree, then the failure subtree. | `src/ir.zig:15671-15713` (`lowerDecisionTreeForDispatch`) |
| Clause leaf | `tuple_bindings` re-extract each bound element from the parameter with a bare `index_get`. | `src/ir.zig:15462-15480` |
| Single clause | `singleClauseMatchesEveryArgument` asks `patternCanFailToMatch`, which says a tuple of binds "matches every argument" whatever the parameter type. Such a clause takes `emitClauseBindingsAndBody` → `emitTupleBindings`: bare `index_get`, no check, no clause no-match. | `src/ir.zig:11622-11630`, `:22229-22248`, `:11650-11704`, `:12992-13047` |
| Assignment | `{a, b} = expr` emits one `tuple_index_get` per element with no shape check. | `src/hir.zig:12359-12372` → `src/ir.zig:21464-21485` |
| `t.N` | HIR bounds-checks the index against an exact tuple type and reports `tuple index N is out of bounds`. | `src/hir.zig:8751-8777`, `:3986-3996` |
| Backend `match_type` | For `.tuple` **and** `.struct_ref`, emits literal `true`; `expected_arity` is never read. | `src/zir_builder.zig:10450-10483` (arm `:10461-10469`) |
| Backend `index_get` | Always `zir_builder_emit_elem_val_imm(object, index)`, then optionally `coerceFromMaybeTerm`. | `src/zir_builder.zig:9773-9794` |
| Backend guard | `emitDecisionGuard` → `addIfElseWithBodies`, which is a `block` + `condbr`. | `src/zir_builder.zig:11853-11866`; fork `src/zir_builder.zig:4423-4467` |
| CTFE | `match_type` with an expected `.tuple` never matches (`matchesZigType` has no tuple arm). The CTFE memoization hash of `match_type` omits `expected_arity`. | `src/ctfe.zig:3457-3462`, `:5906-5918`, `:2395-2399`; memo key `hashFunctionIdentity` `:2512-2533` |

### 1.2 Every native tuple extraction at HEAD

| Producer | Proof today | Reachable from |
|---|---|---|
| Case arm `check_tuple` (`ir.zig:15020`) | none | any `case`/`receive`/`with` over a tuple pattern (`receive` desugars to `case`, `hir.zig:8209-8213`) |
| Clause `check_tuple` (`ir.zig:15691`) | `match_type`, lowered to `true` | multi-clause functions with tuple parameter patterns |
| Clause leaf `tuple_bindings` (`ir.zig:15474`) | the same fake guard | same |
| `emitTupleBindings` (`ir.zig:13027`) | none (the clause is classified irrefutable) | single-clause functions with a tuple parameter pattern |
| `tuple_index_get` from assignment (`ir.zig:21467`) | none | `{a, b} = expr` |
| `tuple_index_get` from `t.N` (`ir.zig:21467`) | static: HIR bound check against an exact tuple type | field access |
| vtable return glue (`zir_builder.zig:3405`, `:3483`) | static by construction (typed glue plan) | compiler-generated only; not source-shape reachable |

### 1.3 What the fork does with these

- `elem_val_imm` is documented as "No OOB safety check is emitted. A prior instruction must validate this operation"
  (fork `lib/std/zig/Zir.zig:461-464`). Upstream AstGen emits it only after `validate_destructure`
  (fork `lib/std/zig/AstGen.zig:10763-10777`).
- `zirElemValImm` calls `elemVal(..., LazySrcLoc.unneeded, ..., LazySrcLoc.unneeded, oob_safety = false)`
  (fork `src/Sema.zig:9877-9885`). A runtime slice index then has no bounds check. Any Sema failure on this path
  (`checkIndexable` `:33329`, comptime slice OOB, `tupleField` OOB `:27146-27151`) reports at `.unneeded`, which asserts
  or hits `unreachable` (fork `src/Zcu.zig:1281`, `:1340`): the compiler aborts.
- `zirCondbr` analyzes **only the taken body** when the condition is comptime-known (fork `src/Sema.zig:17717-17728`).
- `analyzeBodyInner` stops analyzing a body after any instruction whose result is `noreturn` (fork `src/Sema.zig:2034-2041`).
  This is why today's dispatch (comptime-`true` guard with a `ret` body) never analyzes the later arities.
- `zir_builder_emit_call_ref` uses call modifier `auto` (fork `src/zir_builder.zig:3955-3980`), so Sema inlines calls to
  `inline fn` helpers.

---

## 2. Threat model (safe Zap only)

Assumptions:
- The attacker writes safe Zap, or supplies values (Strings, tuples, decoded payloads, `Term`s) to code that matches them
  with tuple patterns. A malicious dependency or macro is source in the same build.
- Native code (`runtime.zig`, the fork) is trusted.

| # | What happens | Evidence | Severity | Reachability |
|---|---|---|---|---|
| T1 | **Out-of-bounds read.** A `Term` parameter instantiated at a runtime String: the tuple arm (case: no predicate; clause: literal `true`) runs, and `elem_val_imm` reads bytes past an empty or short slice. | **Verified (V216):** `/tmp/v216_tuple_case_runtime.zap` printed byte `105` (Debug) and `00` (ReleaseSafe) from an empty String. Code: `ir.zig:15020`, `zir_builder.zig:10461-10469`, `:9782`, fork `Sema.zig:9884`. | **High** (memory disclosure in safety-enabled builds) | Any function or `case` over a `Term` value with tuple arms that is fed a caller-controlled String |
| T2 | **Wrong kind or arity accepted.** A 2-byte String matches `{a, b}`. A 3-tuple matches `{a, b}` (its prefix is bound). Mixed arities always pick the **smallest** arity. The fallback is bypassed. | **Verified (V216):** `/tmp/v216_tuple_term_clauses.zap` printed `two` for a 2-tuple, a 3-tuple and a String. Code: `hir.zig:2881` + `ir.zig:14980-15042` (no failure edge) / `zir_builder.zig:10461` (`true`). | **High** (a fallback that denies is skipped) | Same as T1, plus 3-tuples through a `Term` |
| T3 | **Compiler abort.** An instantiation that Sema cannot index reaches `elem_val_imm`: a comptime-known empty String, and (inferred) i64, Atom (`u32`), Bool, a struct, a List/Map cell pointer, an optional, a `runtime.Term` union, a represented sum. Sema fails at `.unneeded`. | **Verified (V216):** `/tmp/v216_tuple_string_oob.zap`, exit 134 in InternPool/Sema via `zirElemValImm`. The other shapes are inferred from `checkIndexable` (fork `Sema.zig:33329`). CP1 reds confirm. | **Medium-High** (hostile source stops the build) | Any `Term` value with tuple arms; `case` over a `Term` read from a heterogeneous collection |
| T4 | **Statically wrong arity.** An exact tuple scrutinee wider than the pattern binds a prefix (a silent wrong clause). One narrower than the pattern hits Sema `tupleField` OOB at `.unneeded` (abort). It also happens after monomorphization: a generic `t` instantiated at a 3-tuple against a `{_, _}` arm. Types silently become `UNKNOWN`. | Inferred from `types.zig:3287-3296`, `:3413-3422`, `ir.zig:14980-15042`. CP1 reds confirm. | Medium (wrong clause) / Medium-High (abort) | Ordinary typed code |
| T5 | **Untyped irrefutability.** `patternCanFailToMatch` treats a tuple of binds as irrefutable, so a single-clause `fn f({a, b} :: Term)` extracts unchecked and has no clause no-match. `groupCallCanFailToMatch` (`ir.zig:10795-10812`) then says the call cannot fail, so a `~>` step never uses the `__try` variant and the catch basin is never reached. | Inferred from `ir.zig:22229-22248`, `:11622-11630`, `:12992-13047`. CP1 reds confirm. | **High** (same read as T1) | Single-clause functions over `Term` |
| T6 | **Assignment destructure.** `{a, b} = term_value` extracts with no check. Consequences as T1/T3. | Inferred from `hir.zig:12359-12372` → `ir.zig:21467`. | **High** | Any refutable tuple assignment |
| T7 | **CTFE disagrees and the cache conflates.** A tuple clause never matches at compile time, so valid code fails CTFE with "no matching clause". The memo hash ignores the arity, so two functions differing only in matched arity share a cached result (same class as GAP-P1-06, `ctfe.zig:19882`). | Inferred from `ctfe.zig:3457-3462`, `:5906-5918`, `:2395-2399`. | Medium (correctness, cache integrity) | Comptime-evaluated code with tuple clauses |
| T8 | **Rewrites rebuild extraction fields by hand.** `contification_rewrite` clones `index_get` from three fields and drops `coerce_term_to` (live in release policies). A proof field with a default would be dropped the same way. Perceus estimates tuple arity as `max(index) + 1`. | `contification_rewrite.zig:175`; `perceus.zig:1462-1464`; policy `frontend_policy.zig:15-32` (Debug skips both passes). | Latent; shapes the design | Release builds |
| T9 | **F09.** `match_type` `.struct_ref` also lowers to `true`. It has no producer at HEAD (the only `match_type` producer is `ir.zig:15682`), so it is a dead trap. Struct, list and literal sub-patterns over dynamic values are the "Term leg". | `zir_builder.zig:10461-10469`; RECON-2026-11-27-F09 | Trap / neighbor | See Q4 |

Not threats here:
- **Declaration-identity collisions (V216's other half).** These belong to P1-02-A canonical identity (finding F1).
- **Tuple `.tuple` Terms cannot be built from safe Zap today.** `Term.from` maps a Zig tuple struct to `.nil`
  (`runtime.zig:22980-22983`; V497, P0-15). The positive `runtime.Term` tuple case is therefore exercised at the
  runtime-helper unit level until P0-15 (F3).

---

## 3. Target invariants

- **I1 (exact shape).** A tuple pattern of arity N matches a value iff the value is a tuple with exactly N elements:
  - a Zig tuple struct (`@typeInfo(T).@"struct".is_tuple`) with N fields;
  - a `runtime.Term` whose tag is `.tuple` and whose slice length is N;
  - an optional of either, when non-null.

  Nothing else matches: no String, array, slice, list, struct, union or other `Term` tag.
- **I2 (dominance).** Every IR `index_get` names its proof. The proof is a `tuple_shape_check` on the same object with
  arity greater than the index, and it dominates the extraction (§4.5).
- **I3 (failure preserved).** Every `check_tuple` failure edge is either lowered (dynamic), or statically unreachable
  because the scrutinee's static type is exactly N. A mismatch reaches the later arities, the later rows and clauses, the
  fallback, or the no-match failure, in source order.
- **I4 (Sema never sees an unprovable extraction).** Per instantiation:
  - a dynamic predicate is comptime-known for every non-`Term`, non-optional type, so Sema prunes the guarded body;
  - a static claim is asserted at comptime by a controlled `@compileError`, never at `.unneeded`;
  - a dynamic extraction never uses `elem_val_imm`.
- **I5 (static diagnostics).** A tuple pattern that cannot match an exact, type-variable-free source-level scrutinee type
  is a span-bearing diagnostic (Q1, Q5). Impossibilities that appear only after monomorphization fall through.
- **I6 (no silent `UNKNOWN` under an exact tuple).** Element types under an exact tuple are its element types. An arity
  mismatch is I5's diagnostic, never `UNKNOWN`.
- **I7 (typed irrefutability).** A tuple pattern is irrefutable only against an exact tuple type of the same arity.
- **I8 (generic mechanics, no fallback).** The helpers are generic Zig runtime mechanics with no Zap struct names. The
  compiler names no stdlib type. `match_type` is deleted, not kept beside the new op.
- **I9 (CTFE agreement).** CTFE evaluates the check with I1 semantics. Its memo hash covers the arity, the basis and the
  proof.
- **I10 (Term isolation).** Only the two runtime helpers in §4.4 read `Term.tuple` for pattern matching. P0-15 retargets
  exactly those two.

---

## 4. Design

### 4.1 Proof representation in IR

`match_type` is **replaced** by `tuple_shape_check`. Its only producer is the tuple arm of dispatch lowering, so deleting
it removes F09's literal-`true` arm with no behavior loss. `IndexGet` gains a **required** proof:

```zig
pub const TupleShapeCheck = struct {
    dest: LocalId,       // bool; this local IS the proof
    scrutinee: LocalId,
    arity: u32,
    basis: Basis,
    pub const Basis = enum { static_exact, dynamic };
};
pub const IndexGet = struct {
    dest: LocalId,
    object: LocalId,
    index: u32,
    proof: LocalId,              // no default: every construction site must supply it
    coerce_term_to: ZigType = .any,  // unchanged; P0-15 retargets
};
```

Why rewrites cannot lose the proof:
1. **No default on `proof`.** Every literal construction of `.index_get` fails to compile until it names a proof. About
   32 sites: `ir.zig` 5, `perceus.zig` 12, `arc_drop_insertion.zig` 4, `uniqueness.zig` 3, `uniqueness_fixpoint.zig` 2,
   `arc_liveness.zig` 2, one each in `contification_rewrite.zig`, `ctfe.zig`, `lambda_sets.zig` and
   `arc_param_convention.zig`. The field-dropping clone at `contification_rewrite.zig:175` becomes impossible to write.
2. **The proof is a use.** `arc_liveness.collectUses` adds `index_get.proof`, so no liveness-driven pass treats the check
   as dead.
3. **A verifier runs at the IR boundary and the emission boundary** (§4.5).
4. **A backend tripwire.** `zir_builder` refuses an `index_get` whose proof has not been lowered (§4.4).

Alternative rejected: a nested-stream op (`guard_tuple { …, elements, body }`) that binds the elements at body entry would
make dominance structural. It was rejected because:
- it adds a child-stream kind to `ChildStreamKind`/`forEachChildStream` (`ir.zig:4371`, `:4411`) and to every stream
  rebuilder (arc_drop_insertion, arc_materialize insertion paths, perceus paths);
- static extractions (`t.N`, assignments) have no body;
- the token-plus-verifier form keeps the plain `guard_block` that the ARC passes already handle around dispatch
  extractions today.

### 4.2 Basis selection

The IR builder classifies the scrutinee local's HIR type (`local_hir_types`), after monomorphization:

| Scrutinee HIR type | Pattern arity N | Result |
|---|---|---|
| `.tuple`, exactly N elements (tagged or not) | N | **static_exact**: a check with no guard; today's flat or guarded shape is kept |
| `.tuple`, M ≠ N elements | N | **statically impossible**: no check, no extraction; only `ct.failure` is lowered. At source level I5's diagnostic fires first. |
| represented sum (tagged-tuple union) | atom-headed pattern | already rewritten to a variant switch (`hir.zig:6698-6733`); the payload is an exact tuple, so static |
| represented sum | no atom head | **diagnostic** (Q5); never reaches IR |
| exact non-tuple, non-`Term`, non-union, type-variable-free (i64, String, struct, List …) | any | **diagnostic** (Q1) at source; after monomorphization, statically impossible |
| `TERM`, `UNKNOWN`, general union (`.any`), `T \| nil` | N | **dynamic** |

The rule fails closed: anything not provably exact is dynamic. A dynamic check on an exact Zig tuple costs nothing at
runtime (Sema folds it); it only changes IR shape.

### 4.3 Lowering per producer

**Case arms (`lowerDecisionTreeForCaseNode` `.check_tuple`).**
- static_exact: emit `tuple_shape_check{basis = .static_exact}`, then today's flat extractions (`index_get.proof = check`),
  then the success subtree. Drop `ct.failure`: it is unreachable when the static type is exactly N. This is HEAD's shape
  plus one instruction.
- dynamic: mirror `check_list` (`ir.zig:15043-15082`):

  ```
  p = tuple_shape_check(o, N, .dynamic)
  guard_block(p) {
      index_get(e_i, o, i, proof = p) …
      retain-on-extract, term_tuple_locals coercion, Callable-box metadata (unchanged, now inside)
      <success subtree>
  }
  <ct.failure subtree>
  ```

  The success leaves end in `case_break` and the failure leaves in `match_fail`, so the guard body always transfers
  control.
- statically impossible: lower `ct.failure` only.

**Clause dispatch (`lowerDecisionTreeForDispatch` `.check_tuple`).** HEAD's guard-plus-failure shape is kept for both
bases; `match_type` becomes `tuple_shape_check`. The leaf `tuple_bindings` extraction (`ir.zig:15462-15480`) takes its
proof from a `scrutinee id → (proof, arity)` map that is filled when the dominating `check_tuple` is lowered and scoped
like `scrutinee_map`. A leaf with no recorded proof is `error.MalformedDecisionTree`. The duplicate extraction itself is
left alone (F6): changing it alters ARC classification for no security gain.

**Single clause and dispatch classification.** `patternCanFailToMatch` becomes typed: it takes the parameter TypeId. A
`.tuple` pattern is irrefutable only when the type is an exact tuple of that arity (I7). Then:
- `singleClauseMatchesEveryArgument` sends a `Term`-parameter tuple clause to `.decision_tree`, which brings a dynamic
  check and the clause no-match;
- `groupCallCanFailToMatch` returns true for it, so `~>` uses the `__try` variant.

`emitTupleBindings` emits one static check per tuple parameter. A non-exact parameter there is an internal error,
because the classifier must already have routed it elsewhere.

**`t.N` (`tuple_index_get` on an exact type).** One static check per object local and arity per dominating stream; the
builder reuses an existing proof for repeated `t.0`, `t.1`. This assumes the object's HIR type is exact; the HIR bound
check at `hir.zig:8751-8777` already guarantees that.

**Assignment destructure (`hir.zig:12359-12372`), with Q3(a).**
- HIR emits a new statement `tuple_shape_assert { local, arity, span }` before the element steps of every tuple
  destructure, including nested ones (per element local).
- The IR resolves its basis after monomorphization:
  - static_exact: a static check;
  - statically impossible: an unconditional `match_fail`, with no extraction;
  - dynamic: the form below.

```
p = tuple_shape_check(o, N, .dynamic)
q = unary_op(.bool_not, p)
guard_block(q) { match_fail{ message = "no match of right hand side value", kind = .match_clause } }
index_get(e_i, o, i, proof = p) …            // the following tuple_index_get steps reuse p
```

- The explicit `guard_block` + `match_fail` keeps the failure exit visible to the ARC passes. A check op that aborts
  internally would hide a scope exit (the P0-01 T10 class).
- Per instantiation:
  - for a non-tuple, `q` is comptime-true, the guard is `noreturn`, and Sema stops before the extraction
    (fork `Sema.zig:2034-2041`);
  - for an exact tuple, `q` is comptime-false and only the extraction is analyzed;
  - for a `Term`, everything is runtime.
- The P0-07 precedent `appendAssignmentEqualityEnforcement` (`hir.zig:12237-12284`) cannot be reused: its proof lives
  inside a `case_block`, so it cannot dominate the statements that follow. That is why the new HIR statement is needed.

### 4.4 Backend and runtime helpers

Helpers live in `src/runtime.zig`, beside `coerceFromMaybeTerm` (`:23194`), and are emitted through the existing
`emitRuntimeHelper` (`zir_builder.zig:5323`). They carry no Zap names:

```zig
/// True iff `value` is a tuple of exactly `arity` elements (I1). Comptime-known for every type
/// except `Term` and optionals; `inline` so the result stays comptime-known at the call site.
pub inline fn tupleShapeMatches(value: anytype, comptime arity: usize) bool
/// Comptime proof of a static exact-shape claim; returns comptime `true` or emits a controlled
/// @compileError ("static tuple shape claim does not hold for <type>").
pub inline fn requireTupleShape(value: anytype, comptime arity: usize) bool
/// Element `index` of a value already proven by `tupleShapeMatches(value, arity)`.
pub inline fn tupleShapeElement(value: anytype, comptime index: usize) TupleShapeElement(@TypeOf(value), index)
```

The type test inside is a `comptime` call on `(type, arity)`, which Sema memoizes, so each pair is analyzed once.

| `@TypeOf(value)` per instantiation | `tupleShapeMatches` | `tupleShapeElement` |
|---|---|---|
| Zig tuple struct with N fields | comptime `N == arity` | `value[index]` (tuple field) |
| `runtime.Term` | runtime: `value == .tuple and value.tuple.len == arity` | `value.tuple[index]`, a **borrowed** `Term` view valid while the scrutinee lives |
| `?X`, X one of the above | runtime `value != null`, combined with X's rule | `tupleShapeElement(value.?, index)` |
| anything else (String, array, i64, `u32`, Bool, struct, union, cell pointer …) | comptime `false` | never analyzed |

Lowering:
- `tuple_shape_check{.static_exact}` lowers to `requireTupleShape(scrutinee, N)`; `.dynamic` lowers to
  `tupleShapeMatches(scrutinee, N)`. Either way the result goes to `setLocal(dest)`, and the basis is recorded in a
  per-function `tuple_proof_basis` map.
- `index_get`:
  - look up `tuple_proof_basis[ig.proof]`; if it is missing, `error.EmitFailed` (the tripwire);
  - static: `elem_val_imm`, as today (its claim was just asserted at comptime);
  - dynamic: `tupleShapeElement(object, index)`;
  - in both cases the existing `coerce_term_to` step follows.
- The `match_type` arm (`zir_builder.zig:10450-10483`) is deleted, together with its source-level test text
  (`zir_builder.zig:16076-16097`).
- `emitDecisionGuard` is unchanged.

### 4.5 Verifier

New file `src/tuple_shape_proof_verifier.zig`, the name the ledger plans. It is not part of `arc_verifier`, which owns ARC
ownership; this is a different responsibility. It reuses `ir.forEachChildStream` (`ir.zig:4411`),
`ir.primaryDefinedLocal` (`ir.zig:5784`) and `arc_liveness.isTerminator` (`arc_liveness.zig:4662`). No new
stream-walking or terminator helpers are written.

Rules, per function:
- **V1 (match).** Each `index_get{object = o, index = i, proof = p}` names a `tuple_shape_check{dest = p, scrutinee = o,
  arity = n}` with `i < n`.
- **V2 (single definition).** A proof local is defined exactly once, by a `tuple_shape_check`.
- **V3 (dominance).** At the `index_get`, `p` is **established**:
  - static_exact: from the check onward in its stream and in every stream nested after it;
  - dynamic: inside the body of a `guard_block{condition = p}` that follows the check (at any depth);
  - dynamic, assert form: for the rest of the stream after `guard_block{condition = q, body = B}`, when
    `q = unary_op{.bool_not, p}` is defined after `p` in the same stream and `B` ends in a terminator.
- **V4 (no redefinition).** Nothing between the establishing point and the extraction redefines `o` or `p`.
- **V5 (block locality).** Proofs do not cross top-level `ir.Block` boundaries.

The walk is a scoped stack: push on entering a child stream, truncate on leaving, and invalidate on a definition. It is
linear in instruction count. A violation produces the internal-compiler-error diagnostic "tuple element extraction
without a dominating exact-shape proof", naming the function, the proof, the object, the index and the stream path, then
`error.IrFailed`.

Placement is unconditional, in both pipelines:
1. **IR boundary:** after `runCtfeAttributes` and before `runAnalysisAndOptimization` (`compiler.zig:4880-4882`, `:7261`).
2. **Emission boundary:** at the end of `materializeAnalysisArcOps`, after `runReceiveResetInstrumentation`
   (`compiler.zig:11015`). This is the last IR rewrite in both pipelines (`:4888`, `:7303`).

Each rewriting pass also gets a unit test that runs its output through the verifier, so a failure can be attributed to one
pass.

### 4.6 IR walkers and rewriting passes

| File | What it does with the shape today | Required change |
|---|---|---|
| `ir.zig` | op definitions; clone (`:1497`, `:1786`); tag lists (`:4516`); `primaryDefinedLocal` (`:5811`, `:5839`) | Replace `MatchType` with `TupleShapeCheck`; `IndexGet.proof`; the producers in §4.3; `patternCanFailToMatch` takes the type |
| `hir.zig` | `CheckTupleNode` doc; assignment destructure | Doc states I1; add `tuple_shape_assert` |
| `arc_liveness.zig` | uses `:4879`, `:4948`; defs `:5124`, `:5154`; non-ARC last-use `:1554` | Rename; `index_get` also uses `proof` |
| `arc_ownership.zig` | `:1827`, `:1896` | Rename (the proof is a trivial bool use) |
| `arc_drop_insertion.zig` | `:492`, `:701`; `insertTupleComponentReleases` `:158` | No logic change expected. Dynamic case extractions now sit inside guard bodies, the shape dispatch already produces; red U6b pins component-release placement |
| `arc_materialize.zig` | inserts `reset{source}` at Perceus paths (`:264`) | None; V4 rejects a `reset` placed between a proof and its extraction |
| `generalized_escape.zig`, `interprocedural.zig`, `region_solver.zig`, `receive_reset.zig` | `match_type` arms (`:643`; `:1188`; `:842`/`:1249`/`:1915`; `:509`) | Rename. `receive_reset` rebuilds copy whole instructions (`:1329`) |
| `uniqueness.zig`, `uniqueness_fixpoint.zig`, `lambda_sets.zig`, `arc_param_convention.zig` | `index_get` reads | The proof field only |
| `perceus.zig` | scrutinee/type inference from `match_type` (`:1290-1388`); arity `max(index) + 1` (`:1462-1464`) | Arity comes from `tuple_shape_check.arity` (exact). Delete the `match_type` type-info path; rewrite or remove its tests, which exercise a path with no producer |
| `contification_rewrite.zig` | clones `index_get` (`:175`), max-local (`:349`), bails on unknown ops (`:217`) | Clone every field, remapping `dest`, `object` and `proof` and keeping `coerce_term_to`. `tuple_shape_check` stays unsupported (bail). Bail when a cloned `index_get`'s proof lies outside the cloned suffix |
| `ctfe.zig` | eval `:3135`, `:3457`; hash `:2163`, `:2395` | §4.8 |
| `compiler.zig` | IR dump `:11343`; verifier wiring | Print the proof; the two verifier calls |

There is **no IR-level inliner** (the `analysis_pipeline.zig` phases 1-7 and `compiler.zig` were checked). Inlining
happens in Sema and LLVM, below the point where the proof is already control flow. Any future IR inliner is held to V1-V5.

### 4.7 Front end

`types.zig` gets **one** shared resolver, `resolveTuplePatternShape(parent_type, arity, span)`, which returns `exact`
element types, `dynamic`, or `mismatch`. It replaces the three duplicated `.tuple` arms (`:3287`, `:3413`, and
`recordParamBindingTypes`). On `mismatch` it reports the span-bearing diagnostic once (Q1); the third bullet is Q5's:
- "tuple pattern of arity N cannot match `{T…}` (arity M)";
- "tuple pattern cannot match a value of type `T`";
- "a tuple pattern over the tagged-tuple union `U` must begin with one of its tag atoms".

On `dynamic` the element typing stays as today (`UNKNOWN`). Typing `Term` pattern elements is P0-15's
directional-compatibility decision (C3). Generic, type-variable scrutinees are `dynamic` at source level.

### 4.8 CTFE

- `tuple_shape_check` evaluates I1 over `CtValue`: true for `.tuple` with exactly `arity` elements, false for everything
  else, including `.nil`.
- `index_get` evaluation keeps its bounds check (`:4142-4157`).
- `hashInstruction` hashes `arity`, `basis` and `proof` (and `index_get.proof`).
- `matchesZigType` loses its `match_type` caller and is deleted if nothing else uses it.

### 4.9 Fork decision (DEC-P0-06-FORK-SEMA)

Under this design **no fork change is needed for the definition of done**:
- dynamic extractions never use `elem_val_imm`;
- static ones follow a comptime `requireTupleShape`;
- impossible ones are never emitted;
- Sema therefore never reaches `zirElemValImm`'s `.unneeded` failure paths from a source shape (I4).

The decision is made early, before CP3 and CP4 invest in the design:
- **S0a (CP2, no spine).** `runtime.zig` unit tests compiled by the fork. In plain Zig, `if (tupleShapeMatches(x, 2))`
  over an invalid `x[5]` compiles for String, i64, struct and `?String` instantiations, which shows comptime pruning
  through an `inline fn` result. The `Term` and optional paths decide at runtime.
- **S0b (about 0.5 day, throwaway scratch worktree, as soon as Lane A is free; not landed).**
  - Lower only the dispatch `match_type` tuple arm to `tupleShapeMatches` and run CP1a's Term-clause suite and A1/A2.
  - The clause reds must turn green and the abort files must compile. This proves the real `zir_builder` path
    (`call` modifier auto → inline → `block` + `condbr`).
  - It also checks noreturn-stop pruning (§4.3 assert form).
  - The worktree and its caches are deleted afterwards.
- **Decision rule.**
  - S0b passes: the fork change is defense in depth only (Q2).
  - S0b fails on pruning: the fork change is **mandatory** and CP-FORK runs before CP4. If noreturn-stop pruning alone
    fails, the assignment form moves to Q3(b).
- **What CP-FORK changes.** `zirElemValImm` reports through `block.nodeOffset(.zero)` instead of `.unneeded`, the same
  form as the existing "malformed ZIR" diagnostics (fork `Sema.zig:1143`, `:1175`). It gives a controlled
  "elem_val_imm operand of type T is not indexable / index N out of bounds" error with no ZIR encoding change. Upstream
  output is unchanged, because AstGen pairs `elem_val_imm` with `validate_destructure`. CP-FORK also adds focused fork
  tests and the LLVM-21 `libzap_compiler.a` rebuild.

### 4.10 Interfaces with other programs

- **P0-15** (coordinates_with). P0-06 lands first. P0-15 receives:
  - **C1:** the I1 semantics of `tupleShapeMatches`/`tupleShapeElement` for `Term` (tag `.tuple`, exact length). P0-15
    retargets these two functions to its new tuple representation. The IR op, the verifier and the lowering are
    layout-independent.
  - **C2:** a dynamic `Term` element is a borrowed view. Ownership of dynamic extractions under the new lifecycle is
    P0-15's (F5).
  - **C3:** `Term`-scrutinee pattern element typing stays `UNKNOWN` here.
  - **C4:** the Term leg (struct, list and literal sub-patterns over dynamic values; F09 remainder, F4), per Q4.
  - **C5:** A1's non-tuple-`Term` reds stay green through P0-15. A `.tuple` positive Zest red becomes writable once
    `Term.from` is lossless for tuples (F3).
- **P0-07** (sequenced_after): owns every spine function edited here; see §6.
- **P0-01** (lane-A order puts it before P0-06): the `match_fail` terminus becomes process-local there. P0-06 only emits
  `match_fail`, so the two programs share no code.
- **P1-02-A** (requires, verified): proofs key on LocalIds and HIR TypeIds (structural tuple identity, tag-aware). No names
  are involved.

### 4.11 Non-goals

- Element **literal kind** over dynamic elements (Q4, F4).
- Struct or list patterns over `Term` (Q4).
- The duplicate leaf extraction (F6).
- Member expansion for untagged-head patterns over represented sums (Q5).
- Making `Term` pattern element types `Term` (C3).
- The latent element-drop in HIR tuple pattern compile (F2): there is no current trigger, so changing it would be
  speculative hardening.

---

## 5. Test plan

A "red" compiles against HEAD and fails by assertion, wrong output, or compiler abort. Zest command (the flags must come
before the path):
`zap test -Doptimize=<mode> -Druntime-concurrency=<off|on> <suite>`.
Unit command: the canonical `full_suite` command (ledger `canonical_commands`) plus `-Dtest-filter='P0-06'`. Agents
never run `zig build zir-test`.

### 5.1 Main Zest suite (new): `test/zap/term_tuple_shape_test.zap`, struct `Zap.TermTupleShapeTest` (CP1a)

The helpers are written with `value :: Term`. Each returns an Atom naming the arm taken. The disclosure canaries render
the extracted element into a String.

| id | Test | At HEAD | After |
|---|---|---|---|
| TS1 | `"Term clause: a 2-tuple selects the 2-arity clause"` | GREEN guard | same |
| TS2 | `"Term clause: a 3-tuple selects the 3-arity clause, not the 2-arity clause"` | RED (`:two`; T2) | `:three` |
| TS3 | `"Term clause: declaration order 3-then-2 still selects by exact arity"` | RED | exact arity |
| TS4 | `"Term clause: a runtime empty String takes the fallback clause"` | RED (`:two` after an OOB read; T1) | `:fallback` |
| TS5 | `"Term clause: a runtime one-byte String takes the fallback and discloses no adjacent byte"`. Input `String.slice("ABCDEFGH", 0, 1)`, a zero-copy view (`runtime.zig:16682-16694`), so HEAD deterministically reads `B`/`C` | RED (shows `66`) | `:fallback` |
| TS6 | `"Term clause: a runtime two-byte String does not match a 2-tuple clause"` | RED (`:two`) | `:fallback` |
| TS7 | `"single-clause Term tuple function rejects a String through the ~> catch basin"` (precedent `test/catch_basin_test.zap`) | RED (no `__try`, OOB; T5) | basin receives the String |
| TC1-TC6 | The same six cases through a `case` with arms `{a, b}`, `{a, b, c}`, `_` | TC1 guard; TC2-TC6 RED | as TS |
| TC7 | `"Term case: a nested tuple arm checks the inner shape"` (`{a, {b, c}}` against inner non-tuple and inner wrong arity) | RED | fallback |
| TC8 | `"Term case: a fallback arm between tuple arms keeps source order"` (`{a,b}`, `_`, `{a,b,c}` with a 3-tuple → `_`) | RED (`:two`) | `:other` |
| TA1 | `"assignment: {a, b} = a Term 2-tuple binds both elements"` | GREEN guard | same |
| TL1-TL3 | `assert_no_leaks` + `assert_no_memory_faults` around: a Term clause instantiated at `{[1, 2, 3], "x"}`; a nested dynamic case holding a List; an exact `{[i64], i64}` static case | GREEN guards (they pin ARC through the restructure) | same |

### 5.2 Abort-isolation suites (CP1a)

A compiler abort fails a whole file, so each abort class gets its own file and is attributed separately.

| id | File / struct | Content | At HEAD | After |
|---|---|---|---|---|
| A1 | `test/zap/term_tuple_nonindexable_test.zap` / `Zap.TermTupleNonindexableTest` | A Term clause and a Term case fed i64, Atom, Bool, a struct, a List, `nil` through `T \| nil`, and a `Term`-typed value read from a heterogeneous Map/List (a `runtime.Term` union) | RED: compiler abort (T3) | all `:fallback` |
| A2 | `test/zap/term_tuple_comptime_string_test.zap` / `Zap.TermTupleComptimeStringTest` | Literal `""` and `"x"` passed straight to a Term tuple clause and case | RED: abort, exit 134 (verified class) | `:fallback` |
| A3 | `test/zap/tuple_generic_instantiation_test.zap` / `Zap.TupleGenericInstantiationTest` | Generic `pick(value :: t)` with `{_, _} -> :two; _ -> :other` at `{1}`, `5` and `{1, 2, 3}` | RED: abort (`{1}`, `5`) | all `:other` |

### 5.3 Ledger suites (TEST-01..03)

- **TEST-01** `test/tuple_test.zap`:
  - add `"a generic function instantiated at a 3-tuple skips a 2-tuple arm"`: RED at HEAD (`:two`, a prefix bind; T4);
  - add `"mixed-arity arms over an untagged tuple union select by exact arity"`: RED. If the type checker rejects untagged
    tuple unions, the test records that and moves to A1's file;
  - all existing tests are guards for the static flat shape.
- **TEST-02** `test/zap/tagged_tuple_type_test.zap` and **TEST-03** `test/zap/union_tuple_payload_test.zap`: guards. The
  existing `assert_no_leaks` blocks pin static and payload extraction ownership. Their impossible-arity variants are
  diagnostics, so they live in §5.5.

### 5.4 Unit tests

They use `buildIrProgramFromSourceForTest` (`ir.zig:35597`) and `groupDispatchFactsForTest` (`ir.zig:29725`). CP1b's
reds use a test-local dominance walker; CP5 swaps the walker for the verifier call and keeps the test names.

| id | File: test | At HEAD | After |
|---|---|---|---|
| U1 | `ir.zig`: `"P0-06 Term case tuple extraction is dominated by an exact shape proof"` | RED | green |
| U2 | `ir.zig`: `"P0-06 Term case tuple arm lowers its shape failure edge"` (the 3-arity arm is present in the IR) | RED | green |
| U3 | `zir_builder.zig`: `"P0-06 ZirDriver lowers no tuple or struct shape check to a constant"` (source-level, existing style) | RED (F09 arm present) | green |
| U4 | `ir.zig`: `"P0-06 a single Term clause with a tuple pattern is not irrefutable"` (`.decision_tree`, can fail to match) | RED | green |
| U5 | `ir.zig`: `"P0-06 Term assignment destructure is dominated by an asserted shape proof"` | RED | green |
| U6 | `ir.zig`: `"P0-06 an exact tuple case keeps its flat shape behind a static proof"` (tag sequence = HEAD + one check) | RED (no proof) | green |
| U6b | `arc_drop_insertion.zig`: `"P0-06 tuple component releases stay on the dynamic success path"` | GREEN guard on the dispatch shape; RED-able on the case shape after CP4 if it breaks | green |
| U7 | `ir.zig`: `"P0-06 a monomorphized impossible arity falls through without extraction"` | RED | green |
| U8 | `contification_rewrite.zig`: `"P0-06 contification clones index_get with every field"` | RED (`coerce_term_to` dropped) | green |
| U9 | `ctfe.zig`: `"P0-06 CTFE evaluates a tuple-pattern clause by exact shape"` | RED ("no matching clause") | green |
| U10 | `ctfe.zig`: `"P0-06 CTFE function identity distinguishes tuple shape arity"` | RED (hash collision) | green |
| U11 | `perceus.zig`: `"P0-06 perceus reads exact tuple arity from the shape proof"` (only element 0 of a 3-tuple is read) | RED (infers 1) | 3 |
| U12 | `types.zig`: `"P0-06 tuple pattern arity differs from an exact tuple scrutinee type"` (message + span) | RED | diagnostic |
| U13 | `types.zig`: `"P0-06 tuple pattern over an exact non-tuple type is a diagnostic"` | RED | diagnostic |
| U14 | `types.zig`: `"P0-06 tuple pattern without an atom head over a tagged-tuple union is a diagnostic"` (Q5) | RED | diagnostic |
| U15 | `runtime.zig` (S0a, CP2): `"tupleShapeMatches is comptime-known for non-Term types"`, `"tupleShapeMatches checks a runtime Term tag and exact length"`, `"tupleShapeMatches treats an optional tuple as a tuple only when non-null"`, `"tupleShapeElement reads a Term tuple element as a borrowed view"`, `"requireTupleShape rejects a false static claim"` (via `@compileError` presence in a comptime-evaluated check) | new code | green |
| U16 | `tuple_shape_proof_verifier.zig` (CP5): rejects a missing proof; a dynamic proof outside its guard; a redefined scrutinee; a proof crossing a block; an assert body that falls through. Accepts all three valid forms. Plus one "pass output verifies" test per rewriting pass in §4.6 | new code | green |
| U17 | `zir_builder.zig`: `"P0-06 ZirDriver index_get requires a lowered proof"` | new code | green |

### 5.5 Compile-fail evidence without zir-test

1. **In-process type-checker tests** U12-U14: they assert the message and span, and run under `zig build test`.
2. **Script fixtures** (agents may run these; precedent `script_fixtures/run_literal_adoption_acceptance.sh`):
   `script_fixtures/tuple_shape/*.zap` plus `script_fixtures/run_tuple_shape_acceptance.sh`, using `zap run`.
   - **Diagnostics:** `static_arity_mismatch_case.zap`, `static_arity_mismatch_clause.zap`,
     `static_arity_mismatch_assign.zap`, `static_narrow_tuple_vs_pair.zap` (an abort at HEAD), `static_non_tuple_type.zap`,
     `tagged_union_untagged_head.zap`. Each expects exit 1, the diagnostic text, and `file:line:col` of the pattern. Each
     also asserts the absence of exit 134, `panic`, `reached unreachable` and `InternPool`.
   - **Runtime match failure:** `assign_term_string.zap` (`** (match_error)` + "no match of right hand side value", and
     never `66`), `single_clause_term_string.zap` ("no matching clause"), `case_only_tuple_arms_term_string.zap`
     ("no matching case clause").
   - At HEAD: aborts (134), wrong output, or a disclosed byte. After: as specified.
3. **Zest suites that compile and run** prove non-abort for every fall-through shape (A1-A3). A Sema abort fails the file.
4. **TEST-04** (`src/zir_integration_tests.zig`) is written in CP1a and **run only by the user** in Lane C's batched zir-test
   hand-off:
   - (a) CLI rendering of one tuple-shape diagnostic;
   - (b) an artifact check that the emitted ZIR for a `Term` tuple clause contains no `elem_val_imm`, and that
     `tupleShapeMatches` gates every `tupleShapeElement`.

### 5.6 Leak and memory evidence

- **Tracking manifest, concurrency off:** TL1-TL3 with `assert_no_leaks` and `assert_no_memory_faults`, plus the existing
  `script_fixtures/run_tracking_leak_freedom.sh`, which must stay 942/0.
- **ARC manifest:** the same suites; `leaks --atExit` on the TS/TC binary (macOS), as in earlier Lane A evidence.
- **Disclosure:** TS5/TC5 canaries in every optimize mode, plus the structural evidence (U1, U5, U16, TEST-04b).
- There is no ASan for Zig code and no guard-page heap allocator. Tracking's canaries catch writes, not reads. The
  guarded cell is therefore Tracking plus the deterministic canary, with that limitation recorded.

### 5.7 Proposed matrix cells, with omission reasons

- **Optimize:** Debug, ReleaseSafe, ReleaseFast and ReleaseSmall for TS/TC, A1-A3, TEST-01..03 and the script fixtures.
  This is mandatory because `contification_rewrite` and Perceus run only outside Debug (`frontend_policy.zig:15-32`), and
  the disclosure value differs per mode. Unit tests run in Debug and ReleaseFast.
- **Targets:**
  - native aarch64-macos: all cells;
  - x86_64-macos under Rosetta 2: TS/TC and A1-A3 in Debug and ReleaseFast (second architecture). If Rosetta is absent,
    x86_64-linux build-only, with a reviewed reason;
  - wasm32-wasi under wasmtime: TS/TC and A1-A3 in Debug and ReleaseFast (32-bit `usize` length compare; concurrency is
    auto-off there);
  - windows-gnu: compile and link only, TS/TC in Debug. The change is target-independent ZIR.
  - Other targets: omitted, because no target-specific code is touched.
- **Memory manager:** `Memory.ARC` for all cells; `Memory.Tracking` with concurrency off for TL1-TL3 (§5.6).
- **Concurrency gate:** off and on for TS/TC and A1 (the runtimes differ; receive arms desugar to `case`).
- **Cache:** cold_direct for every cell. warm_direct is TS/TC rerun after rebuilding `zap`, which catches stale-artifact
  reuse. snapshot_hit and daemon_incremental are omitted: P0-06 adds no cache key, compiler identity invalidates the IR
  shape change, and the CTFE memo key is U10's.
- **Scheduler shape:** omitted (no scheduler interaction).
- **Sanitizer:** guarded as in §5.6; TSan omitted (no concurrent semantics change); production control is ReleaseFast ARC.
- **Fault injection:** omitted, because the new paths allocate nothing and the assert path is the existing `match_fail`.
  normal_control is every cell.
- **Interop peer:** the caller-supplied Strings, Terms and heterogeneous-collection values are the program-defined peer.
  Exact-shape guards (TS1, TC1, TA1) are the negative control.
- **Regression:** the per-suite HEAD-against-change sweep over all Zap suites at CP4 and CP5, in Debug and ReleaseFast.

---

## 6. Checkpoints

The spine is `hir.zig`, `ir.zig`, `zir_builder.zig`, `types.zig`, `compiler.zig` and the IR/ARC passes. It is Lane A only,
and only after P0-07 closes or hands the lane over.

| CP | Days | Content | Files | Spine | Lane |
|---|---|---|---|---|---|
| CP0 (prerequisites) | — | P0-07 closed, **including R4-F4 reusable IR joins**: dynamic case lowering emits `check_tuple` failure edges that are never emitted today, and shared continuations behind them would otherwise be emitted once per incoming edge. Also the CS-55 follow-up landed and P0-01 per lane order. Re-base from P0-07's final head (the ledger base `c9ce82ac` is stale) and record the new base commits. W0-COMPILE-GENERATIONS captured. Q1-Q5 answered. | ledger | — | A / C |
| CP1a Reds outside the spine | 1.5 | §5.1, §5.2, §5.3 additions, §5.5 fixtures and runner, TEST-04 written (not run). Records HEAD red counts per mode. **Can start now.** | `test/zap/term_tuple_shape_test.zap`, `test/zap/term_tuple_nonindexable_test.zap`, `test/zap/term_tuple_comptime_string_test.zap`, `test/zap/tuple_generic_instantiation_test.zap`, `test/tuple_test.zap`, `script_fixtures/tuple_shape/**`, `script_fixtures/run_tuple_shape_acceptance.sh`, `src/zir_integration_tests.zig` (tests only) | no | C |
| CP2 Runtime helpers + S0a | 1 | The three helpers with `@doc`-grade comments and U15. They are isolated for P0-15 (I10). **Can start now.** | `src/runtime.zig` | no | B |
| S0b spike | 0.5 | §4.9; throwaway worktree, deleted afterwards; result recorded in the ledger | none landed | (scratch) | A |
| CP-FORK (conditional) | 1-1.5 | Only if S0b fails or Q2(b) is chosen: the `zirElemValImm` source-location hardening, fork tests, archive rebuild | fork `src/Sema.zig` (+ tests) | no (fork) | C |
| CP1b Reds inside the spine | 1 | U1-U14, U17 (test-only edits) | `src/ir.zig`, `src/types.zig`, `src/zir_builder.zig`, `src/ctfe.zig`, `src/perceus.zig`, `src/contification_rewrite.zig`, `src/arc_drop_insertion.zig` (tests only) | **yes** | A |
| CP3 Front-end statics | 1.5 | `resolveTuplePatternShape` and the diagnostics (Q1, Q5). Greens: U12-U14 and the diagnostic fixtures. | `src/types.zig` | **yes** | A |
| CP4 Core proof | 5 | §4.1-§4.4, §4.6, §4.8: `TupleShapeCheck` replaces `MatchType`; `IndexGet.proof` at every site; case, dispatch, leaf, single-clause classifier, `t.N`; HIR `tuple_shape_assert` and its IR lowering; the backend helpers and tripwire; CTFE; Perceus; contification; walker renames. Greens: TS/TC, A1-A3, TEST-01 additions, runtime fixtures, U1-U11, U17. | `src/ir.zig`, `src/hir.zig`, `src/zir_builder.zig`, `src/ctfe.zig`, `src/perceus.zig`, `src/contification_rewrite.zig`, `src/arc_liveness.zig`, `src/arc_ownership.zig`, `src/arc_drop_insertion.zig`, `src/arc_param_convention.zig`, `src/generalized_escape.zig`, `src/interprocedural.zig`, `src/region_solver.zig`, `src/receive_reset.zig`, `src/uniqueness.zig`, `src/uniqueness_fixpoint.zig`, `src/lambda_sets.zig`, `src/compiler.zig` (dump) | **yes** | A |
| CP5 Verifier | 2 | §4.5: the new file, the two wiring points, U16, per-pass tests; fixes for any rewrite the verifier surfaces | `src/tuple_shape_proof_verifier.zig` (new), `src/compiler.zig`, `src/root.zig` (module export), plus whichever pass needs a fix | **yes** | A |
| CP6 Matrix, performance, critic | 2.5 | §5.7 cells; §7 paired measurements; three-lens critic (security, correctness/ownership/failure atomicity, performance/compile-time) | evidence only | no | A / C |
| Defect absorption | 3-4 | Spread over CP4-CP6; expected in the dynamic case ARC shape and in surfaced rewrites | — | — | A |

Total: about 18-19.5 days, plus 1-1.5 if CP-FORK runs. The scoping range is 12 to 26.

Sequencing:
- **P0-07:** CP1a and CP2 do not touch the spine and can land now as P0-07 integration sets. Every spine CP waits for
  P0-07 closure (R4-F4 is a hard prerequisite for CP4), and its base is re-recorded.
- **P0-15:** lands after P0-06 (lane-A order: P0-01 → P0-06 → P1-02-A residual → P0-05 → P0-15). It consumes C1-C5 and
  must keep A1 green.
- **P0-01:** before P0-06 in lane A. P0-01 changes what `match_fail` terminates (process instead of image), which changes
  the observable exit of §5.5's runtime match-failure fixtures but not their pass condition ("match_error reported, no
  disclosed byte").

---

## 7. Performance and compile-time plan

Expected costs:
- **Runtime.**
  - static_exact: zero instructions. `requireTupleShape` is comptime and the extraction is the same `elem_val_imm`.
  - dynamic over Zig tuples (every `Term`-parameter instantiation with a real tuple): zero (folded).
  - dynamic over `runtime.Term`: two compares. Over `?X`: one null check.
- **IR size.**
  - +1 instruction per static check; repeated `t.N` reuses one check per object and arity.
  - +1 check, +1 guard and the now-emitted failure subtree per dynamic case arm. The failure subtree is linear only with
    R4-F4's joins.
  - +3 instructions per dynamic assert.
- **Compile time.**
  - two linear verifier walks;
  - one inline helper call per check in Sema, with the type test memoized per (type, arity) as a comptime call;
  - static paths keep HEAD's IR shape, so the ARC passes see the same streams.

Measurements:
- Ledger metrics `frontend_phase_ms`, `ir_generation_ms` and `artifact_size_bytes` on the W0-COMPILE-GENERATIONS scenarios
  (cold_direct, warm_direct, snapshot_hit, daemon_incremental). The harness is `tools/security-remediation-baseline.sh`
  (Lane C; still pending). Use at least 5 paired, interleaved samples on identical toolchain, target, optimize, manager
  and gate.
- Program metrics, printed under `ZAP_PROFILE`:
  - `tuple_shape_checks_static`, `tuple_shape_checks_dynamic`, `tuple_shape_asserts`, `tuple_extractions`;
  - `tuple_proof_verify_ms` for each verifier run.
- **Scaling fixture** (the P0-06 analogue of the R4-F4 reds): 16 and 18 guarded mixed-arity `Term` rows with fallbacks. IR
  instruction count and `ir_generation_ms` must stay linear in rows, and no decision-tree lowering budget may be raised.
- **Tuple-heavy synthetic fixture:** generated, with about 2,000 static tuple case arms and 200 dynamic arms. It bounds
  the IR growth and the Sema cost of `requireTupleShape`.
- **Machine-code identity:** ReleaseFast disassembly of chosen static-tuple case, clause and `t.N` functions at the base
  commit against CP4. Expected identical apart from symbol names.
- **Microbench** `bench/tuple-shape/`, committed in CP2 so the base can be measured with the same code:
  - a static case loop;
  - a `Term`-parameter loop instantiated at a Zig tuple (expected identical to the base);
  - a `runtime.Term` match loop, measured against the helper unit benchmark, since a `.tuple` Term is not constructible
    from Zap before P0-15.

Budget proposal for the reviewer (ledger policy: no unexplained regression; reviewer acceptance for any regression):
- `frontend_phase_ms` within +1% on the W0 fixture;
- `artifact_size_bytes` within +0.1%;
- verifier time at most 1% of `ir_generation_ms`;
- linear scaling fixture;
- identical static machine code.

CP6 cannot claim the performance gate until W0-COMPILE-GENERATIONS is captured (F11).

---

## 8. Open questions for the user

1. **Statically impossible tuple patterns at source level.** This covers an exact, type-variable-free scrutinee type,
   e.g. a `{i64, i64}` parameter with a `{a, b, c}` clause, or a tuple pattern on an `i64`. Options:
   - (a) a compile error with a span, like Rust and OCaml [recommended: it ends the HEAD aborts and wrong clauses at the
     source];
   - (b) a warning, then fall-through;
   - (c) silent fall-through.

   Impossibilities that appear only after monomorphization fall through under every option.
2. **DEC-P0-06-FORK-SEMA.** Options:
   - (a) fork hardening only if S0b shows comptime pruning failing [recommended: the design keeps every source shape out
     of `zirElemValImm`'s failure paths];
   - (b) always, as defense in depth (CP-FORK, 1-1.5 days plus an archive rebuild).
3. **Refutable tuple assignment.** For `{a, b} = expr` where `expr` is not an exact 2-tuple (for example a `Term`):
   - (a) allowed; a mismatch is a runtime match error ("no match of right hand side value"), as P0-07 already does for
     pinned assignment elements [recommended];
   - (b) a compile error that requires a `case`.
4. **The F09 "Term leg"** (struct, list and literal sub-patterns over dynamic values, F4/F13). Options:
   - (a) P0-06 deletes `match_type` (which closes the literal-`true` arm), characterizes the rest with reds, and transfers
     the fixes to P0-15, whose end state already includes descriptor-respecting patterns [recommended];
   - (b) P0-06 also builds Term-aware struct, list and literal predicates (about +3-5 days, and it pre-empts P0-15's
     descriptor design).
5. **A tuple pattern without an atom head over a tagged-tuple union** (`{_tag, n}` over `{:continue, i64} | {:close, Atom,
   i64}`; likely a compiler abort at HEAD). Options:
   - (a) a span-bearing diagnostic now (match each tag explicitly), with member expansion left as later work
     [recommended];
   - (b) expand to every member of matching arity in P0-06 (HIR row duplication, about +2 days).

---

## 9. Findings recorded, not fixed (outside P0-06, or owned elsewhere)

- **F1.** V216's declaration-identity half (dotted/flat collision and last-wins deduplication) belongs to P1-02-A's
  canonical identity residual, not P0-06.
- **F2.** `compilePatternBudgeted` returns `?*const MatchPattern`, and the tuple arm silently drops null elements
  (`hir.zig:6735-6744`), which would shrink the arity. No branch returns null today, so this is recorded rather than
  hardened.
- **F3.** `Term.from` maps a Zig tuple struct (and any struct) to `.nil` (`runtime.zig:22980-22983`). A tuple stored in a
  heterogeneous collection is silently lost, and a `.tuple` Term cannot be built from Zap. Belongs to P0-15 (V497).
- **F4.** Literal sub-patterns over dynamic elements compare raw representations.
  - In a Zig-tuple instantiation, `{5, x}` matches `{:ok, v}` whenever `atomIntern("ok") == 5` (`zir_builder.zig` `match_atom`).
  - On a `runtime.Term` element, `match_atom`/`match_int`/`match_string` fail to compile with a Zig type error. That is a
    controlled error, not an abort, but it is not a Zap diagnostic.

  Belongs to P0-15 (Q4).
- **F5.** A `Term`-parameter instantiation whose Zig tuple holds ARC cells is extracted with no retain, because the
  element's HIR type is unknown. This predates P0-06, which does not change it. Belongs to P0-15 (ownership-sound `Term`).
- **F6.** Dispatch leaves re-extract elements already extracted by `check_tuple` (`ir.zig:15462-15480` against
  `:15686-15705`). A performance-only cleanup.
- **F7.** `hir.zig:12362` skips `.literal` sub-patterns in assignment destructuring, so `{:ok, v} = expr` binds `v` without
  checking `:ok`. Same family as P0-07's assignment pattern obligations (CD-04). Belongs to P0-07 or CD-04.
- **F8.** The vtable return glue emits `elem_val_imm` from typed glue plans (`zir_builder.zig:3405`, `:3483`). These are
  statically exact by construction, compiler-internal, and outside the IR verifier.
- **F9.** List patterns over `Term` go through `listLength(anytype)`/`listGet` (`zir_builder.zig` `list_len_check`
  `via_helper`). Struct patterns over `Term` use `extract_struct` with no tag check (`hir.zig:886-890`). Both are part of
  the Term leg (Q4).
- **F10.** The ledger scope omits `src/arc_materialize.zig`, `src/root.zig` and `script_fixtures/**`, which this spec
  touches or relies on. Add them to `scope` when the program enters `specifying`.
- **F11.** W0-COMPILE-GENERATIONS is still `pending`. CP6's performance claim needs it captured first (Lane C's first step).
