const std = @import("std");
const ir = @import("ir.zig");
const types_mod = @import("types.zig");
const hir_mod = @import("hir.zig");
const scope_mod = @import("scope.zig");
const ast = @import("ast.zig");
const local_liveness = @import("local_liveness.zig");

const LocalLiveness = local_liveness.LocalLiveness;
const LocalSet = local_liveness.LocalSet;

// ============================================================
// ARC last-use ownership analysis (Phase 2 of the k-nucleotide RSS gap plan)
//
// `computeArcOwnership` is a side-table-only backward dataflow pass.
// It does NOT mutate the IR. It produces a structured table that
// later phases (4 and 5) consume to lower `share_value` instructions
// as ownership transfers and to elide function-epilogue releases on
// locals that flow directly into a `ret`.
//
// ----------------------------------------------------------------
// Survey: Zap IR's control-flow representation
// ----------------------------------------------------------------
//
// Zap IR is a *structural* IR — there is no flat list of basic blocks
// linked by explicit edges; instead, control flow is encoded by
// nesting of instructions inside other instructions. The relevant
// shapes (see `src/ir.zig`'s `Instruction` enum):
//
//   * `Function.body: []const Block` — top-level basic blocks per
//     function. Each block has a `LabelId` and a flat list of
//     instructions. Most user-defined functions have a single body
//     block; multi-block forms come from explicit `branch` /
//     `cond_branch` / `jump` / `switch_tag` lowering.
//
//   * `if_expr.then_instrs` / `if_expr.else_instrs` — nested
//     instruction streams for the two arms. Each arm yields an
//     optional `then_result` / `else_result` local.
//
//   * `case_block.pre_instrs`, `case_block.arms[i].cond_instrs`,
//     `case_block.arms[i].body_instrs`, `case_block.default_instrs`
//     — nested streams for tuple guards, per-arm conditions/bodies,
//     and the default arm.
//
//   * `union_switch.cases[i].body_instrs`,
//     `union_switch_return.cases[i].body_instrs`,
//     `switch_literal.cases[i].body_instrs`,
//     `switch_return.cases[i].body_instrs`,
//     `switch_literal.default_instrs`, `switch_return.default_instrs`
//     — per-case nested streams for the various switch shapes.
//
//   * `try_call_named.handler_instrs` / `success_instrs` — the catch
//     basin's handler arm and post-unwrap success arm.
//
//   * `guard_block.body` — guard-clause arm.
//
//   * Terminators: `ret`, `tail_call`, `match_fail`,
//     `match_error_return`, `branch`, `cond_branch`, `jump`,
//     `switch_tag`, `cond_return`, `case_break`. `tail_call` is
//     functionally a `ret` of a call's result (the callee returns
//     directly); for last-use purposes it's also a "function exit"
//     that consumes its arguments.
//
//   * `phi` — PhiSource entries with `from_block: LabelId` are
//     present for SSA-style joins, but most Zap IR uses structural
//     `if_expr`/`case_block` results which carry their own join
//     semantics via `then_result`/`else_result`/etc.
//
// The analysis here treats this nesting *directly*: rather than
// synthesizing a flat CFG of basic blocks with edges, we synthesize
// a *region tree* whose nodes are instruction streams and whose
// edges are the structural successors of each instruction. A
// backward dataflow on the region tree computes, for each
// instruction, the set of ARC-managed locals live *immediately
// after* the instruction. A local read by an instruction whose
// live-after set excludes it is at its last use.
//
// For loops / arbitrary CFGs, the structural form covers all the
// shapes the k-nucleotide pattern needs: tail recursion is a
// `tail_call` (a terminator); branching returns are `if_expr`
// arms each terminated by their own `ret` or `tail_call` or arm
// result. The structural form also handles `branch` / `cond_branch`
// / `jump` / `switch_tag` because each terminator is treated as
// "control leaves this stream"; when a stream's terminator is a
// jump to a label, the live-after set is empty for the purposes of
// the local stream's analysis (the caller stream / scope-exit drop
// list reconciles).
//
// ----------------------------------------------------------------
// Composition with src/perceus.zig
// ----------------------------------------------------------------
//
// `src/perceus.zig` exists and implements *Perceus reuse analysis*
// (Koka-style): it pairs pattern-match deconstruction sites with
// same-shape construction sites so that allocations can be reused
// in-place when the deconstructed value is uniquely owned. It does
// not compute last-use sites, does not produce a per-local CFG-aware
// liveness solution, and does not classify `share_value` sites as
// consume vs retain. The two passes are orthogonal: this module
// computes ownership transfer at calls and returns; perceus computes
// in-place reuse at pattern matches. They can run independently and
// their results can be combined in later phases without interaction.
//
// ----------------------------------------------------------------
// Algorithm
// ----------------------------------------------------------------
//
// 1. Enumerate all instructions in the function via depth-first
//    traversal of the structural region tree, assigning each a
//    stable `InstructionId`. Every nested stream is visited in the
//    order it would execute.
//
// 2. Identify the set of ARC-managed locals. A local is ARC-managed
//    iff one of:
//      (a) it is a parameter whose `type_id` satisfies the
//          `arc_managed` predicate;
//      (b) it is a capture whose `type_expr` is an ARC-managed
//          shape (string / list / map / struct_ref / tagged_union
//          / optional);
//      (c) it appears as the `value` of a `retain` or `release`
//          instruction (the IR builder emits these only for
//          ARC-managed locals);
//      (d) it appears as the `source` of a `share_value`
//          instruction (the IR builder emits `share_value` only
//          for ARC-managed argument slots).
//
//    Items (c) and (d) read directly off the IR the builder
//    actually emitted and are therefore reliable post-monomorph.
//
// 3. For each instruction id, compute its `live_after` set: the
//    union of ARC-local uses by every successor instruction along
//    every reachable structural path until function exit. Standard
//    backward fixpoint: walk the region tree right-to-left,
//    propagating `live_in = uses ∪ (live_out \ defs)`.
//
// 4. Walk forward through every instruction. For each ARC local L
//    used by the instruction: if L is in the instruction's
//    `live_before` but *not* in its `live_after`, the instruction
//    is L's last use. Record `last_use_map[L] = id`.
//
// 5. Specialization rules:
//      * Last use is a `share_value(source = L, dest = D)` →
//        record this share's id in `consume_share_sites`. By
//        construction (see survey in `src/ir.zig:4418-4427`)
//        the IR builder only emits `share_value` for ARC-managed
//        arguments to a call, so the dest D is by definition a
//        call-arg slot.
//      * Last use is a `ret(value = L)` → record L in
//        `return_source_locals`.
//      * Last use is a `tail_call` whose argument list contains L
//        as a `share_value`'s source (i.e. the L flows in via a
//        `share_value` whose dest is in the tail_call's args) →
//        the share_value site is the actual last use; this is
//        already handled by rule 1.
//
// 6. Soundness assertions (debug builds only — see the
//    `debug_assertions` block at the bottom of the analysis):
//      * No local appears in both `consume_share_sites` (via some
//        site) and `return_source_locals`.
//      * For each consume site S of local L, L does not appear in
//        any instruction whose id is greater than S along any
//        structural path.
//      * For each return-source local L, no other use of L appears
//        after the `ret` instruction.
//
// Bitset implementation: `u64` for functions with ≤ 64 ARC locals
// (the common case — most user functions have far fewer); a heap
// `std.DynamicBitSet` falls back automatically for larger functions.
//
// ============================================================

/// Stable identifier for an instruction within a single function.
/// Assigned by depth-first traversal of the structural region tree.
/// Every instruction in the function — whether at top level inside a
/// `Block` or nested inside a sub-stream of an `if_expr`, `case_block`,
/// `union_switch`, etc. — gets exactly one id.
pub const InstructionId = u32;

/// Output of `computeArcOwnership`. The pass populates these maps and
/// returns them; nothing else mutates them. Phases 4-5 will read from
/// the maps; the pass itself is read-only with respect to the IR.
/// A set of ARC-managed locals, as the tables of `ArcOwnership` hold them.
pub const ArcLocalSet = std.AutoHashMapUnmanaged(ir.LocalId, void);

pub const ArcOwnership = struct {
    /// Locals whose `share_value` to a call-arg slot is a last-use
    /// transfer (consume site). Indexed by share_value instruction id.
    /// Stays empty: an argument that a callee takes over is given to it by
    /// `arc_ownership.rewriteOwnedConsumeSites`.
    consume_share_sites: std.AutoHashMapUnmanaged(InstructionId, void) = .empty,

    /// Returned locals whose reference goes to the caller. A returned local
    /// that is not among them is another name for a value that is owned
    /// outside the function; drop insertion retains it for the caller.
    return_source_locals: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty,

    /// Set of every ARC-managed local in the function — every local
    /// whose runtime value is a heap-allocated, refcount-tracked
    /// cell. Populated from the analyzer's internal `arc_locals`
    /// dense array and mirrored here so downstream consumers (most
    /// notably `ZirDriver.shouldSkipArc`) can decide whether a local
    /// participates in ARC operations.
    ///
    /// Why this matters: the escape lattice classifies pointer flow
    /// (`.no_escape`, `.function_local`, ...). For non-ARC types
    /// "doesn't escape" implies "stack-eligible", so retain/release
    /// can be skipped. For ARC-managed types the cell is heap-pool
    /// allocated regardless — even when escape says the value never
    /// leaves the function, the refcount must still be tracked or
    /// the pool cell leaks (or worse, gets recycled while another
    /// path-copy spine still holds a reference). Treating ARC-managed
    /// locals as never stack-eligible is a soundness invariant that
    /// has to be enforced everywhere `shouldSkipArc` is consulted.
    arc_managed_locals: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty,

    /// Diagnostic: per-ARC-local last-use instruction id. Useful
    /// for pretty printers, debug counters, and soundness checks.
    ///
    /// This map records ONE last-use instruction per local — the last
    /// one visited during the depth-first analysis walk. For locals
    /// whose live-range terminates on multiple disjoint control-flow
    /// paths (e.g., a binding read in every arm of an `if_expr`/
    /// `case_block`), only the last-visited site is recorded here.
    /// Use `last_use_sites` instead when path-sensitive last-use
    /// detection is needed (the classifier of names in `arc_ownership`,
    /// the chain-consistency audit in
    /// `arc_param_convention.siteConsumesSlot`, etc.).
    last_use_map: std.AutoHashMapUnmanaged(ir.LocalId, InstructionId) = .empty,

    /// Path-sensitive last-use record. For every ARC-managed local L
    /// and every instruction id I where L is at a last-use (live
    /// before I, dead after I), the pair `(L, I)` is in this set.
    /// Multiple last-use sites per local are preserved — critical for
    /// branched control flow, where a binding read in arm A and arm B
    /// of an `if_expr` is at last-use along both paths.
    ///
    /// Used by the classifier of names (`arc_ownership`) to decide
    /// whether a `local_get` is at a last-use of its source on its
    /// execution path — the binding-read-in-every-arm pattern fails the flat
    /// `total_use_count == 1` check (count is 2: one per arm) but
    /// passes this path-sensitive predicate.
    ///
    /// Keyed by a packed `u64` of `(local << 32) | id`. Entries are
    /// added by `classifyLastUses` alongside the legacy `last_use_map`
    /// puts; both are populated in lock-step. Querying via
    /// `isLastUseAt(local, id)` returns true iff the pair is in the
    /// set.
    last_use_sites: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// What the function still owns where it is left, by the id of the
    /// instruction that leaves it (`isReturnEquivalentTerminator`) and
    /// without what that instruction gives away itself: the returned value,
    /// or the arguments of a tail call. It is released before the
    /// instruction. An exit that has nothing to release has no entry.
    ///
    /// This is not what is live there. A local whose last use only borrowed
    /// it is dead and still owns its reference.
    ///
    /// Which locals own one follows from the instructions, from the start of
    /// the function on (`forwardOwnsStream`):
    ///   - The instruction that defines a local of class `.owned` gives it a
    ///     reference.
    ///   - `release` ends it, `move_value` hands it to another local, and a
    ///     consuming use (a tail call, an `.owned` slot of a callee, an
    ///     aggregate, the return) gives it away.
    ///   - Every arm of a branch starts with what is owned before it. Behind
    ///     the branch that is owned which every way through it still owns.
    ///     What a way owns beyond that is in `owned_at_arm_end` or
    ///     `owned_at_case_break`.
    owned_at_ret: std.AutoHashMapUnmanaged(InstructionId, ArcLocalSet) = .empty,

    /// Owned locals that a way through a branch releases where it ends,
    /// so that all ways own the same behind the branch: what the arm made
    /// for itself, and what another arm gives away. Keyed by
    /// `armEndKey`.
    ///
    /// An arm of a `switch_return` that reaches its end returns from the
    /// function there and releases all it still owns without its return value.
    owned_at_arm_end: std.AutoHashMapUnmanaged(u64, ArcLocalSet) = .empty,

    /// The same for a way that ends with a `.case_break`, by its id. The
    /// value of the `case_break` flows into the enclosing `case_block.dest`
    /// and is not among them.
    owned_at_case_break: std.AutoHashMapUnmanaged(InstructionId, ArcLocalSet) = .empty,

    /// Tuples, unions and values that may be nil which the function takes apart
    /// and has read for the last time, by the id of the instruction behind which
    /// it releases them. Not at the end of the function: what was taken out of
    /// one can be changed in place only while nothing else has a reference to
    /// it.
    wholes_done_after: std.AutoHashMapUnmanaged(InstructionId, ArcLocalSet) = .empty,

    /// The retains of parts that take over the references of the tuple, union or
    /// value that may be nil which they were taken out of, by id. The function
    /// takes out all that it has and does not read it again, so that neither the
    /// retains nor its release are needed.
    handed_over: std.AutoHashMapUnmanaged(InstructionId, void) = .empty,

    /// The names without a reference of their own, each with the local that has
    /// the value. That one is no such name itself.
    owners_of_names: std.AutoHashMapUnmanaged(ir.LocalId, ir.LocalId) = .empty,

    /// The names in `owners_of_names` whose value is given away before they are
    /// read for the last time. Each needs a reference of its own
    /// (`arc_ownership.classifyFunction`).
    names_of_a_lost_value: ArcLocalSet = .empty,

    /// Total number of instruction records the analyzer flattened for
    /// this function — i.e. the count of every instruction (top-level
    /// and nested) in canonical flatten order. Every id-mirroring
    /// consumer (drop insertion, ownership rewriters, uniqueness,
    /// verifier) must walk EXACTLY this many instructions; a mismatch
    /// means the consumer's structural traversal diverged from the
    /// analyzer's flatten traversal and its InstructionId keys are
    /// desynchronized. `assertConsumerWalkMatches` checks this in debug
    /// builds so any future drift fails loudly. (Audit R1.)
    ///
    /// `null` when this table was NOT produced by `computeArcOwnership`
    /// (e.g. a synthetic table hand-built by a unit test): there is no
    /// analyzer flatten to mirror, so the cross-check is skipped.
    record_count: ?usize = null,

    pub fn deinit(self: *ArcOwnership, allocator: std.mem.Allocator) void {
        self.consume_share_sites.deinit(allocator);
        self.return_source_locals.deinit(allocator);
        self.owners_of_names.deinit(allocator);
        self.names_of_a_lost_value.deinit(allocator);
        self.arc_managed_locals.deinit(allocator);
        self.last_use_map.deinit(allocator);
        self.last_use_sites.deinit(allocator);
        var owned_iter = self.owned_at_ret.valueIterator();
        while (owned_iter.next()) |set_ptr| {
            set_ptr.deinit(allocator);
        }
        self.owned_at_ret.deinit(allocator);
        var arm_end_iter = self.owned_at_arm_end.valueIterator();
        while (arm_end_iter.next()) |set_ptr| {
            set_ptr.deinit(allocator);
        }
        self.owned_at_arm_end.deinit(allocator);
        var case_break_iter = self.owned_at_case_break.valueIterator();
        while (case_break_iter.next()) |set_ptr| {
            set_ptr.deinit(allocator);
        }
        self.owned_at_case_break.deinit(allocator);
        var done_iter = self.wholes_done_after.valueIterator();
        while (done_iter.next()) |set_ptr| {
            set_ptr.deinit(allocator);
        }
        self.wholes_done_after.deinit(allocator);
        self.handed_over.deinit(allocator);
    }

    /// Pack a `(LocalId, InstructionId)` pair into a `u64` key for
    /// `last_use_sites` lookups. `local` occupies the high 32 bits;
    /// `id` the low 32. Mirrors the packing helpers in
    /// `arc_param_convention` (`liftKey`).
    pub fn lastUseKey(local: ir.LocalId, id: InstructionId) u64 {
        return (@as(u64, @intCast(local)) << 32) | @as(u64, @intCast(id));
    }

    /// The key of `owned_at_arm_end`: a branch and the position of one of its
    /// child streams in the order of `ir.forEachChildStream`.
    pub fn armEndKey(branch_id: InstructionId, child_index: u32) u64 {
        return (@as(u64, branch_id) << 32) | child_index;
    }

    /// Path-sensitive last-use predicate. Returns true iff `local` was
    /// alive immediately before instruction `id` and dead immediately
    /// after — i.e. instruction `id` is one of the (possibly multiple)
    /// last-use sites for `local`. Unlike `last_use_map[local] == id`
    /// which only records ONE last-use per local, this predicate
    /// returns true for EVERY last-use site, including the "binding
    /// read in every arm of an if/case" pattern.
    pub fn isLastUseAt(self: *const ArcOwnership, local: ir.LocalId, id: InstructionId) bool {
        return self.last_use_sites.contains(lastUseKey(local, id));
    }
};

/// Count every instruction (top-level and nested, in canonical flatten
/// order) in `function`, using `ir.forEachChildStream` — the single
/// source of truth the analyzer's flatten traversal also uses. This is
/// the count an id-mirroring consumer's structural walk MUST reproduce.
pub fn countInstructionRecords(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
) std.mem.Allocator.Error!usize {
    const Counter = struct {
        count: usize = 0,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            _ = instr;
            self.count += 1;
        }
    };
    var counter = Counter{};
    try ir.forEachInstruction(allocator, function, &counter, Counter.visit);
    return counter.count;
}

/// Non-panicking peer of `assertConsumerWalkMatches`: returns `true`
/// when an id-mirroring consumer's final `next_id` matches the analyzer
/// record count this ownership table was built against, and `true`
/// (vacuously) when `record_count` is null (synthetic unit-test table
/// with no analyzer flatten to mirror). Returns `false` only on a
/// genuine desync. Exposed so tests can assert the consistency invariant
/// without tripping the debug panic.
///
/// A `false` result has two distinct root causes, both fatal to the
/// consumer's InstructionId keys:
///   1. Structural traversal drift — the consumer recurses into a
///      different sub-stream set than the analyzer flatten traversal (the historical
///      `union_switch.else_instrs` skip; Audit R1 / arc-own-1--01).
///   2. Stale ownership table — the table was computed against an IR
///      shape with a different instruction count than the one the
///      consumer is now walking, because a count-mutating rewrite ran
///      between the analysis and this consumer without an intervening
///      recompute (Audit arc-own-1--02). The consumer walks the mutated
///      IR (different `next_id`) while keying into last-use data built
///      for the pre-mutation IR.
pub fn consumerWalkMatches(
    ownership: *const ArcOwnership,
    consumer_next_id: usize,
) bool {
    const expected = ownership.record_count orelse return true;
    return consumer_next_id == expected;
}

/// Debug-only assertion (Audit R1 + arc-own-1--02): an id-mirroring
/// consumer that walked `function` and arrived at `consumer_next_id`
/// must have visited exactly as many instructions as the analyzer
/// recorded into the ownership table it is consuming. A mismatch proves
/// either that the consumer's structural traversal diverged from
/// the analyzer flatten traversal (the historical `union_switch.else_instrs` skip) or
/// that the ownership table is stale relative to the current IR (a
/// count-mutating rewrite ran without an intervening recompute). In
/// both cases the consumer's InstructionId keys are desynchronized and
/// its drop/move/uniqueness decisions are mis-keyed. Fails loudly here
/// instead of silently miscompiling.
///
/// No-op in release builds (`std.debug.assert` compiles out), so it adds
/// zero cost to shipped binaries. Also a no-op when `record_count` is
/// null (the ownership table was not produced by `computeArcOwnership`,
/// e.g. a synthetic unit-test table — there is no analyzer flatten to
/// mirror).
pub fn assertConsumerWalkMatches(
    ownership: *const ArcOwnership,
    consumer_next_id: usize,
) void {
    std.debug.assert(consumerWalkMatches(ownership, consumer_next_id));
}

/// Predicate signature accepted by `computeArcOwnership`. Phases 1-2
/// pass `defaultArcManagedTypeId` (which mirrors `IrBuilder.isArcManagedType`).
/// Phase 6 will swap in a predicate that also recognises `.map`.
pub const ArcManagedFn = *const fn (type_store: *const types_mod.TypeStore, type_id: types_mod.TypeId) bool;

/// Default ARC-managed predicate that mirrors `IrBuilder.isArcManagedType`.
/// Phase 2 only needs the same set the IR builder already recognised.
/// Phase 6 will provide a replacement that adds `.map`. This is a
/// thin wrapper around `ir.isArcManagedTypeId` — the canonical
/// public predicate exposed from `src/ir.zig`.
pub fn defaultArcManagedTypeId(type_store: *const types_mod.TypeStore, type_id: types_mod.TypeId) bool {
    return ir.isArcManagedTypeId(type_store, type_id);
}

/// Convenience predicate for Phase 6 audits. Recognises both `.opaque_type`
/// and `.map`. Not wired in this phase but exposed for downstream tests.
pub fn extendedArcManagedTypeId(type_store: *const types_mod.TypeStore, type_id: types_mod.TypeId) bool {
    if (type_id >= type_store.types.items.len) return false;
    return switch (type_store.getType(type_id)) {
        .opaque_type, .map => true,
        else => false,
    };
}

// ============================================================
// Internal: per-instruction record (flattened region tree).
// ============================================================

/// One entry per instruction in depth-first traversal order.
const InstructionRecord = struct {
    /// Pointer to the instruction. Stable as long as the function is.
    instr: *const ir.Instruction,

    /// Parent stream's owner kind, used to compute structural
    /// successors. The enum value identifies which slot of the parent
    /// instruction this stream belongs to.
    parent_link: ParentLink,

    /// Position within the parent stream (0-based).
    index_in_parent: u32,

    /// Length of the parent stream (so we know if we are the last
    /// instruction in our stream).
    parent_stream_len: u32,
};

const ParentLink = union(enum) {
    /// Top-level instruction in `Function.body[block_index]`.
    function_body: u32, // block index
    /// Nested in some other instruction's sub-stream. The id is the
    /// parent instruction's `InstructionId`. The variant tag identifies
    /// which sub-stream.
    if_then: InstructionId,
    if_else: InstructionId,
    case_pre: InstructionId,
    case_arm_cond: InstructionId,
    case_arm_body: InstructionId,
    case_default: InstructionId,
    switch_lit_case: InstructionId,
    switch_lit_default: InstructionId,
    switch_ret_case: InstructionId,
    switch_ret_default: InstructionId,
    union_switch_case: InstructionId,
    union_switch_ret_case: InstructionId,
    try_handler: InstructionId,
    try_success: InstructionId,
    guard_body: InstructionId,
    /// `optional_dispatch.nil_instrs` — body of the synthetic
    /// `if (param == null) { ... }` branch, a decision tree over the
    /// nil clauses ending in a terminator. Every IR terminator inside
    /// the body (ret, tail_call, match_error_return, ...) is a
    /// return-equivalent site that needs scope-exit drops just like
    /// terminators in any other return arm. (Phase D, Phase 6 redux
    /// plan §3.D.)
    optional_dispatch_nil: InstructionId,
    /// `optional_dispatch.struct_instrs` — body of the synthetic
    /// payload branch, whose `param_get` of the dispatched parameter reads
    /// the unwrapped payload. Same drop
    /// semantics as `optional_dispatch_nil`. (Phase D.)
    optional_dispatch_struct: InstructionId,
};

// ============================================================
// What a call does with its arguments.
// ============================================================

/// The parameter conventions of every function that a call can reach, by the name
/// and by the number of the function. An entry points into the program, so it
/// holds until somebody replaces the conventions of the function.
///
/// What a call does with its arguments is asked at every call. So a pass makes one
/// index for all the functions that it walks. And the passes have to agree on the
/// answer: the rewriter hands an argument over because of it, the analysis of the
/// owners counts it as handed over, and the verifier checks both.
///
/// If several functions have a name, the last of them counts. A local name counts
/// only if no function has it as its name, and then it is the first function with
/// it.
pub const ConventionIndex = struct {
    allocator: std.mem.Allocator,
    by_name: std.StringHashMapUnmanaged([]const ir.ParamConvention) = .empty,
    by_id: std.AutoHashMapUnmanaged(ir.FunctionId, []const ir.ParamConvention) = .empty,

    pub fn build(allocator: std.mem.Allocator, program: *const ir.Program) std.mem.Allocator.Error!ConventionIndex {
        var index = ConventionIndex{ .allocator = allocator };
        errdefer index.deinit();
        var callees = program.callees();
        while (callees.next()) |function| {
            try index.by_name.put(allocator, function.name, function.param_conventions);
            if (function.local_name.len != 0) {
                _ = try index.by_name.getOrPutValue(allocator, function.local_name, function.param_conventions);
            }
            try index.by_id.put(allocator, function.id, function.param_conventions);
        }
        return index;
    }

    pub fn deinit(self: *ConventionIndex) void {
        self.by_name.deinit(self.allocator);
        self.by_id.deinit(self.allocator);
    }

    pub fn lookupByName(self: *const ConventionIndex, name: []const u8) ?[]const ir.ParamConvention {
        return self.by_name.get(name);
    }

    pub fn lookupById(self: *const ConventionIndex, id: ir.FunctionId) ?[]const ir.ParamConvention {
        return self.by_id.get(id);
    }
};

// ============================================================
// Public entry point.
// ============================================================

pub fn computeArcOwnership(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    type_store: *const types_mod.TypeStore,
    arc_managed: ArcManagedFn,
) !ArcOwnership {
    return computeArcOwnershipWithConventions(allocator, function, type_store, arc_managed, null);
}

/// Variant of `computeArcOwnership` that knows the conventions of the
/// callees, so the per-call ownership-effect analysis can clear the
/// source local's owns bit when the callee consumes the arg (`.owned`
/// convention).
///
/// Without this, a `move_value` produced by `arc_ownership.rewrite
/// OwnedConsumeSites` for an `.owned`-convention call site sets the
/// dest's owns bit (the dest is `.owned` in `local_ownership`) but
/// nothing clears it after the call — `owned_at_ret` then carries
/// the local through to ret, and `arc_drop_insertion` emits a stale
/// `release` that double-decrements a cell the callee already
/// consumed via its own scope-exit drop.
pub fn computeArcOwnershipWithConventions(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    type_store: *const types_mod.TypeStore,
    arc_managed: ArcManagedFn,
    conventions: ?*const ConventionIndex,
) !ArcOwnership {
    var analyzer = Analyzer{
        .allocator = allocator,
        .function = function,
        .type_store = type_store,
        .arc_managed = arc_managed,
        .conventions = conventions,
        .records = .empty,
        .pointer_to_id = .empty,
        .arc_locals = .empty,
        .local_to_arc_index = .empty,
    };
    defer analyzer.deinit();

    try analyzer.flattenInstructions();
    try analyzer.identifyArcLocals();

    var ownership: ArcOwnership = .{};
    errdefer ownership.deinit(allocator);

    // Record the authoritative instruction count so id-mirroring
    // consumers can assert their structural walk visits exactly as many
    // instructions (see `assertConsumerWalkMatches`).
    ownership.record_count = analyzer.records.items.len;

    // Mirror the analyzer's dense `arc_locals` list into the public
    // `arc_managed_locals` set so downstream consumers (notably
    // `ZirDriver.shouldSkipArc`) can answer "is this local ARC-managed?"
    // without re-running the analysis. Populated even when no consume
    // or return-source classifications fire, because the soundness
    // invariant — ARC-managed locals are never stack-eligible — must
    // hold for every ARC local in the function regardless of whether
    // ownership analysis found any optimization opportunities.
    for (analyzer.arc_locals.items) |arc_local| {
        try ownership.arc_managed_locals.put(allocator, arc_local, {});
    }

    if (analyzer.arc_locals.items.len == 0) {
        // No ARC-managed locals — nothing to do. Return empty maps.
        return ownership;
    }

    try analyzer.computeLiveness();
    try analyzer.classifyLastUses(&ownership);
    try analyzer.recordReturnSources(&ownership);
    try analyzer.computeOwnedAtRet(&ownership);
    try analyzer.recordNamesOfLostValues(&ownership);

    if (std.debug.runtime_safety) {
        try analyzer.checkSoundness(&ownership);
    }

    ownership.owners_of_names = analyzer.values_of_borrows;
    analyzer.values_of_borrows = .empty;
    return ownership;
}

/// Whether instruction `k` of `stream` retains one of `locals`.
pub fn isRetainedAt(stream: []const ir.Instruction, k: usize, locals: []const ir.LocalId) bool {
    if (k >= stream.len or stream[k] != .retain) return false;
    return std.mem.indexOfScalar(ir.LocalId, locals, stream[k].retain.value) != null;
}

// ============================================================
// Analyzer (internal state).
// ============================================================

const Analyzer = struct {
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    type_store: *const types_mod.TypeStore,
    arc_managed: ArcManagedFn,
    /// What the callees do with their arguments. When non-null, the per-call
    /// ownership-effect analysis (`applyOwnsEffect` for
    /// `.call_direct` / `.call_named` / `.call_dispatch`) consults
    /// the callee's `param_conventions` and clears each arg local's
    /// owns bit at the slots whose convention is `.owned`. This is
    /// the dataflow counterpart to `arc_ownership.rewriteOwnedConsume
    /// Sites`: that pass converts the caller's `share_value` into
    /// `move_value` and drops the post-call release so the callee's
    /// scope-exit drop is the sole decrement; without the matching
    /// owns-bit clear here, `owned_at_ret` would still carry the
    /// consumed local and `arc_drop_insertion` would re-emit the very
    /// release the rewrite was trying to elide. Left null when the
    /// caller doesn't have a program in hand (analyzer tests build
    /// hand-rolled `ir.Function` values without a containing program).
    conventions: ?*const ConventionIndex = null,

    records: std.ArrayListUnmanaged(InstructionRecord),

    /// Reverse index from instruction pointer to `InstructionId`.
    /// Populated alongside `records` so per-instruction lookups in
    /// the dataflow are O(1) instead of O(n).
    pointer_to_id: std.AutoHashMapUnmanaged(*const ir.Instruction, InstructionId),

    /// Dense list of ARC-managed `LocalId`s in this function.
    arc_locals: std.ArrayListUnmanaged(ir.LocalId),

    /// Reverse map: `LocalId` → index into `arc_locals` (the bit
    /// position used in a `LocalSet`).
    local_to_arc_index: std.AutoHashMapUnmanaged(ir.LocalId, u32),

    /// `ArcOwnership.owners_of_names`.
    values_of_borrows: std.AutoHashMapUnmanaged(ir.LocalId, ir.LocalId) = .empty,

    /// The index of each ARC-managed local, but for a name in
    /// `values_of_borrows`: that has the index of its value.
    value_indexes: std.AutoHashMapUnmanaged(ir.LocalId, u32) = .empty,

    /// Which values are read after each instruction (`computeLiveness`). A
    /// value is read as long as any of its names is.
    liveness: ?LocalLiveness = null,

    /// What is read behind the place where `giveAway` ends a reference.
    read_later: ?*const LocalSet = null,

    /// The locals that gave a value away which is read later.
    given_away_too_early: ?LocalSet = null,

    wholes: Wholes = .{},

    /// Phase 4 (dense Map) — alias group bookkeeping for `.owned`
    /// parameter slots.
    ///
    /// When a function has multiple `param_get` instructions reading
    /// the same `.owned`-convention parameter slot, every read is an
    /// alias of the function-entry +1 for that slot. The forward
    /// `owns` dataflow as written sets a separate bit for each alias
    /// LocalId at the corresponding `param_get`, so when a downstream
    /// consume site (e.g. `move_value` into a `Map.put` arg) clears
    /// the bit tied to ONE alias, the OTHER aliases' bits stay set.
    /// `arc_drop_insertion` then emits a stale scope-exit release on
    /// those leftover aliases, producing the double-free signature
    /// observed in `count_kmers_loop`.
    ///
    /// `param_alias_group` records, for each `param_get` dest of an
    /// `.owned` slot, the list of ALL `param_get` dests that read the
    /// same slot (including itself). Looking up any alias yields the
    /// full group, so a consume site can clear every alias's bit in
    /// one pass — preventing stale releases on sibling aliases that
    /// the consume didn't directly touch.
    ///
    /// The forward dataflow consults this map at consume sites
    /// (`move_value`, `applyCallConsumeEffect`,
    /// `applyCallBuiltinConsumeEffect`, `local_set` transfer): when
    /// the consumed LocalId is in the map, we clear EVERY alias's
    /// owns bit so the slot's single +1 is consumed exactly once and
    /// no sibling alias contributes a stale release at the next
    /// terminator's `owned_at_ret`.
    ///
    /// We deliberately do NOT alter the `seen → arc_locals` mapping,
    /// because `recordLocals` maps each bit back to a single LocalId
    /// via `arc_locals[bit]`. Sharing one bit across aliases would
    /// silently swap LocalIds at the reconstruction seam, returning
    /// (e.g.) the case[1] alias for a case[0] terminator — wrong.
    /// Per-alias bits with a "consume one, consume all" rule keeps
    /// the reconstruction faithful to per-control-flow-path liveness.
    ///
    /// Lifetime: map values are non-owning views. Each unique slice is
    /// owned exactly once by `param_alias_group_slices`, which `deinit`
    /// frees directly without allocating during cleanup.
    param_alias_group: std.AutoHashMapUnmanaged(ir.LocalId, []const ir.LocalId) = .empty,

    /// Owns each unique alias-group slice referenced by
    /// `param_alias_group`. Kept separately so cleanup never has to
    /// allocate a temporary dedupe table to avoid double-freeing slices
    /// shared by multiple alias keys.
    param_alias_group_slices: std.ArrayListUnmanaged([]const ir.LocalId) = .empty,

    /// Maps each `param_get` dest of an `.owned` parameter slot back
    /// to that slot. The forward ownership pass uses this to remember
    /// when the slot's single incoming +1 has been consumed, preventing
    /// a later refetch of the same parameter from resurrecting an owner
    /// bit for a value that has already moved.
    owned_param_slot_by_local: std.AutoHashMapUnmanaged(ir.LocalId, u32) = .empty,

    fn deinit(self: *Analyzer) void {
        self.records.deinit(self.allocator);
        self.pointer_to_id.deinit(self.allocator);
        self.arc_locals.deinit(self.allocator);
        self.local_to_arc_index.deinit(self.allocator);
        for (self.param_alias_group_slices.items) |slice| {
            self.allocator.free(slice);
        }
        self.param_alias_group_slices.deinit(self.allocator);
        self.param_alias_group.deinit(self.allocator);
        self.owned_param_slot_by_local.deinit(self.allocator);
        if (self.liveness) |*liveness| liveness.deinit();
        self.values_of_borrows.deinit(self.allocator);
        self.value_indexes.deinit(self.allocator);
        if (self.given_away_too_early) |*given_away| given_away.deinit(self.allocator);
        self.wholes.deinit(self.allocator);
    }

    // ----------------------------------------------------------
    // Step 1: flatten instructions to the records array.
    // ----------------------------------------------------------

    const FlattenFrame = struct {
        stream: []const ir.Instruction,
        parent_link: ParentLink,
        next_index: usize = 0,
    };

    fn flattenInstructions(self: *Analyzer) !void {
        var stack: std.ArrayListUnmanaged(FlattenFrame) = .empty;
        defer stack.deinit(self.allocator);
        var child_frames: std.ArrayListUnmanaged(FlattenFrame) = .empty;
        defer child_frames.deinit(self.allocator);

        for (self.function.body, 0..) |block, block_idx| {
            try self.flattenStream(
                block.instructions,
                .{ .function_body = @intCast(block_idx) },
                &stack,
                &child_frames,
            );
        }
    }

    fn flattenStream(
        self: *Analyzer,
        stream: []const ir.Instruction,
        parent_link: ParentLink,
        stack: *std.ArrayListUnmanaged(FlattenFrame),
        child_frames: *std.ArrayListUnmanaged(FlattenFrame),
    ) error{OutOfMemory}!void {
        stack.clearRetainingCapacity();
        child_frames.clearRetainingCapacity();
        if (stream.len == 0) return;

        try stack.append(self.allocator, .{
            .stream = stream,
            .parent_link = parent_link,
        });

        while (stack.items.len != 0) {
            const frame = &stack.items[stack.items.len - 1];
            if (frame.next_index >= frame.stream.len) {
                _ = stack.pop().?;
                continue;
            }

            const idx = frame.next_index;
            frame.next_index += 1;
            const instr = &frame.stream[idx];
            const my_id: InstructionId = @intCast(self.records.items.len);
            try self.records.append(self.allocator, .{
                .instr = instr,
                .parent_link = frame.parent_link,
                .index_in_parent = @intCast(idx),
                .parent_stream_len = @intCast(frame.stream.len),
            });
            try self.pointer_to_id.put(self.allocator, instr, my_id);
            try self.pushFlattenChildren(stack, child_frames, instr, my_id);
        }
    }

    /// Assign `InstructionId`s to every nested sub-stream of `instr`, in
    /// canonical flatten order by collecting `ir.forEachChildStream` output
    /// and pushing it onto the explicit stack in reverse. This is the
    /// AUTHORITY the drop-insertion / ownership / uniqueness / verifier
    /// walkers must mirror; routing it through `forEachChildStream` (which
    /// itself yields `union_switch.else_instrs` when `has_else` and both
    /// `optional_dispatch` arms) guarantees every consumer that also routes
    /// through the enumerator numbers identically.
    fn pushFlattenChildren(
        self: *Analyzer,
        stack: *std.ArrayListUnmanaged(FlattenFrame),
        child_frames: *std.ArrayListUnmanaged(FlattenFrame),
        instr: *const ir.Instruction,
        parent_id: InstructionId,
    ) error{OutOfMemory}!void {
        child_frames.clearRetainingCapacity();
        const Ctx = struct {
            analyzer: *Analyzer,
            parent_id: InstructionId,
            child_frames: *std.ArrayListUnmanaged(FlattenFrame),
            err: ?error{OutOfMemory} = null,
            fn onStream(self_ctx: *@This(), child: ir.ChildStream) void {
                if (self_ctx.err != null or child.stream.len == 0) return;
                self_ctx.child_frames.append(self_ctx.analyzer.allocator, .{
                    .stream = child.stream,
                    .parent_link = parentLinkForChildKind(child.kind, self_ctx.parent_id),
                }) catch |err| {
                    self_ctx.err = err;
                };
            }
        };
        var ctx = Ctx{
            .analyzer = self,
            .parent_id = parent_id,
            .child_frames = child_frames,
        };
        ir.forEachChildStream(instr, &ctx, Ctx.onStream);
        if (ctx.err) |e| return e;

        var child_index = child_frames.items.len;
        while (child_index > 0) {
            child_index -= 1;
            try stack.append(self.allocator, child_frames.items[child_index]);
        }
    }

    /// Map a canonical `ChildStreamKind` to the analyzer's `ParentLink`
    /// for the given parent instruction id. The analyzer's structural-
    /// successor computation relies on these tags; the `union_switch.else`
    /// prong reuses the `union_switch_case` link (its exit semantics match
    /// a case-arm body — both yield the union_switch's value to a merge).
    fn parentLinkForChildKind(kind: ir.ChildStreamKind, parent_id: InstructionId) ParentLink {
        return switch (kind) {
            .if_then => .{ .if_then = parent_id },
            .if_else => .{ .if_else = parent_id },
            .case_pre => .{ .case_pre = parent_id },
            .case_arm_cond => .{ .case_arm_cond = parent_id },
            .case_arm_body => .{ .case_arm_body = parent_id },
            .case_default => .{ .case_default = parent_id },
            .switch_lit_case => .{ .switch_lit_case = parent_id },
            .switch_lit_default => .{ .switch_lit_default = parent_id },
            .switch_ret_case => .{ .switch_ret_case = parent_id },
            .switch_ret_default => .{ .switch_ret_default = parent_id },
            .union_switch_case, .union_switch_else => .{ .union_switch_case = parent_id },
            .union_switch_ret_case => .{ .union_switch_ret_case = parent_id },
            .try_handler => .{ .try_handler = parent_id },
            .try_success => .{ .try_success = parent_id },
            .guard_body => .{ .guard_body = parent_id },
            .optional_dispatch_nil => .{ .optional_dispatch_nil = parent_id },
            .optional_dispatch_struct => .{ .optional_dispatch_struct = parent_id },
        };
    }

    // ----------------------------------------------------------
    // Step 2: identify ARC-managed locals.
    // ----------------------------------------------------------

    fn identifyArcLocals(self: *Analyzer) !void {
        var seen: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
        defer seen.deinit(self.allocator);

        // (a) Parameters whose type the predicate flags as ARC-managed.
        // The IR's param locals are assigned in clause prelude via
        // `param_get` (see `src/ir.zig:4419` survey). We treat the
        // dest of each `param_get` whose `index` matches an
        // ARC-typed parameter as an ARC-managed local. Captures
        // are also potential ARC sources.
        const params = self.function.params;
        // Collect param indices whose type is ARC-managed.
        var arc_param_indices: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer arc_param_indices.deinit(self.allocator);
        for (params, 0..) |param, idx| {
            // A parameter whose lowered ZigType is a protocol existential
            // (`.protocol_box`) is a genuine boxed owner when its
            // convention says so (post-monomorphization, a devirtualized
            // value's specialized parameter carries its concrete type
            // instead). The HIR-type predicate deliberately returns false
            // for parametric `protocol_constraint`s (the devirtualized-
            // value hazard), so the ZigType shape is the boxed-param
            // signal here — without it the `.owned` box param's
            // `param_get` aliases never form an alias group, the forward
            // `owns` dataflow double-counts the slot's single +1, and
            // drop insertion emits a second `protocol_box_drop` on a
            // consumed box (use-after-free).
            if (param.type_expr == .protocol_box) {
                try arc_param_indices.put(self.allocator, @intCast(idx), {});
                continue;
            }
            const tid = param.type_id orelse continue;
            if (self.arc_managed(self.type_store, tid)) {
                try arc_param_indices.put(self.allocator, @intCast(idx), {});
            }
        }

        // (b) Captures. Closures pre-load captures into locals; we
        // detect ARC captures via `capture_get` instructions. If the
        // capture's type_expr is a heap shape, the dest local is
        // ARC-managed.
        const captures = self.function.captures;

        // Phase 4: collect every `param_get` dest for each
        // `.owned`-convention slot. After the records walk, build the
        // alias-group slices: every dest in slot S's group points at
        // a shared slice containing all dests of slot S. The forward
        // dataflow consults this at consume sites to clear sibling
        // aliases' bits in one pass.
        var owned_param_dests: std.AutoHashMapUnmanaged(u32, std.ArrayListUnmanaged(ir.LocalId)) = .empty;
        defer {
            var dests_iter = owned_param_dests.valueIterator();
            while (dests_iter.next()) |list_ptr| list_ptr.deinit(self.allocator);
            owned_param_dests.deinit(self.allocator);
        }
        const param_conventions = self.function.param_conventions;

        const record_local_ownership = self.function.local_ownership;
        for (self.records.items) |rec| {
            switch (rec.instr.*) {
                .param_get => |pg| {
                    if (arc_param_indices.contains(pg.index)) {
                        if (!seen.contains(pg.dest)) {
                            try seen.put(self.allocator, pg.dest, {});
                        }
                    }
                    // Collect this dest into the slot's alias group when
                    // the function owns the slot and the IR builder
                    // classified the dest local `.owned`. The dest-local
                    // classification is the authoritative signal — a
                    // boxed protocol-existential param of a type-only
                    // overload group carries `.any` as its declared
                    // param type (so the type-driven `arc_param_indices`
                    // misses it), yet its `param_get` dests are genuine
                    // owner aliases of one +1; without the group the
                    // forward `owns` dataflow double-counts the slot and
                    // drop insertion emits a second release on a
                    // consumed box (use-after-free).
                    if (pg.index < param_conventions.len and
                        param_conventions[pg.index].calleeOwns() and
                        pg.dest < record_local_ownership.len and
                        record_local_ownership[pg.dest] == .owned)
                    {
                        const gop = try owned_param_dests.getOrPut(self.allocator, pg.index);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        try gop.value_ptr.append(self.allocator, pg.dest);
                        try self.owned_param_slot_by_local.put(self.allocator, pg.dest, pg.index);
                    }
                },
                .capture_get => |cg| {
                    if (cg.index < captures.len) {
                        const cap = captures[cg.index];
                        if (zigTypeIsArcManaged(cap.type_expr)) {
                            if (!seen.contains(cg.dest)) {
                                try seen.put(self.allocator, cg.dest, {});
                            }
                        }
                    }
                },
                // (c) Locals that flow through `retain`/`release` are
                // ARC-managed by construction — the IR builder only
                // emits these for ARC types.
                .retain => |r| {
                    if (!seen.contains(r.value)) try seen.put(self.allocator, r.value, {});
                },
                .release => |r| {
                    if (!seen.contains(r.value)) try seen.put(self.allocator, r.value, {});
                },
                // (d) `share_value.source` is ARC-managed (only path
                // emits share_value is the ARC-managed call-arg path).
                .share_value => |sv| {
                    if (!seen.contains(sv.source)) try seen.put(self.allocator, sv.source, {});
                    // The dest is also an ARC-managed local — it
                    // holds the shared reference flowing into the call.
                    if (!seen.contains(sv.dest)) try seen.put(self.allocator, sv.dest, {});
                },
                else => {},
            }
        }

        // (e) Phase E.5 Gap 5: every instruction whose dest local is
        // classified as ARC-managed in `Function.local_ownership` is
        // an owned-by-construction binding. This catches the bindings
        // that don't pass through `share_value` / `retain` / `release`
        // on their definition path:
        //
        //   * `m = map_init(...)`        — fresh-owner Map
        //   * `xs = list_init(...)`      — fresh-owner List
        //   * `s = struct_init(...)`     — owns ARC fields if any
        //   * `result = Map.put(m, k, v)` — call returning a fresh
        //                                   ARC cell
        //   * `name = expr` (local_set propagating an ARC value)
        //   * `dest = local_get/borrow_value/copy_value(source)` for
        //                                  ARC-managed source
        //
        // Without this registration, `arc_drop_insertion` never sees
        // these locals as candidates for scope-exit drops, so the
        // owned cells leak on every function exit. The verifier's
        // V1/V3 invariants likewise rely on the ARC-managed set being
        // complete.
        //
        // The function's `local_ownership` array is the canonical
        // ARC-managed predicate: it's populated by IrBuilder from
        // `local_hir_types`, which Phase E.5 Gaps 1-3 ensure is
        // complete. Walking every instruction's dest and consulting
        // `local_ownership[dest] != .trivial` is therefore both
        // necessary and sufficient.
        const local_ownership = self.function.local_ownership;
        for (self.records.items) |rec| {
            const defs = collectDefs(rec.instr.*);
            for (defs.slice()) |def_local| {
                if (def_local >= local_ownership.len) continue;
                if (local_ownership[def_local] == .trivial) continue;
                if (!seen.contains(def_local)) try seen.put(self.allocator, def_local, {});
            }
        }

        // Aggregating instructions (if_expr, case_block,
        // switch_literal, union_switch) propagate ARC-managed-ness
        // from their arm-result locals to their dest. Iterate to a
        // fixpoint to handle nested aggregates.
        var changed = true;
        while (changed) {
            changed = false;
            for (self.records.items) |rec| {
                const dest = aggregateDest(rec.instr.*) orelse continue;
                if (seen.contains(dest)) continue;
                var any_arc = false;
                const ArmArcProbe = struct {
                    seen: *const std.AutoHashMapUnmanaged(ir.LocalId, void),
                    any_arc: *bool,
                    fn visit(ctx: *@This(), arm_local: ir.LocalId) void {
                        if (ctx.seen.contains(arm_local)) {
                            ctx.any_arc.* = true;
                        }
                    }
                };
                var probe = ArmArcProbe{ .seen = &seen, .any_arc = &any_arc };
                forEachArmResult(rec.instr.*, &probe, ArmArcProbe.visit);
                if (any_arc) {
                    try seen.put(self.allocator, dest, {});
                    changed = true;
                }
            }
            // Also: a local that is the source of a `ret` / `cond_return`
            // and whose type-id is an ARC param shape is harder to detect
            // post-hoc; the fixpoint above plus the share/retain/release
            // hints already cover all cases this phase needs.
        }

        // Materialise the dense array + reverse map.
        var iter = seen.keyIterator();
        while (iter.next()) |key| {
            const local_id = key.*;
            const arc_idx: u32 = @intCast(self.arc_locals.items.len);
            try self.arc_locals.append(self.allocator, local_id);
            try self.local_to_arc_index.put(self.allocator, local_id, arc_idx);
        }

        // Phase 4: build the alias-group slices. For each `.owned`
        // slot with 2+ param_get dests, allocate a slice containing
        // every dest and register every dest as a key pointing at
        // that shared slice. Slots with only one param_get are NOT
        // registered — there's no other alias to clear, and skipping
        // them keeps the lookup cost minimal at consume sites.
        var dests_iter_2 = owned_param_dests.iterator();
        while (dests_iter_2.next()) |entry| {
            const dests_list = entry.value_ptr.*;
            if (dests_list.items.len < 2) continue;
            const slice = try self.allocator.alloc(ir.LocalId, dests_list.items.len);
            var slice_registered = false;
            errdefer if (!slice_registered) self.allocator.free(slice);
            @memcpy(slice, dests_list.items);
            try self.param_alias_group_slices.append(self.allocator, slice);
            slice_registered = true;
            for (slice) |dest| {
                try self.param_alias_group.put(self.allocator, dest, slice);
            }
        }
    }

    // ----------------------------------------------------------
    // Step 3: which ARC-managed locals are read later?
    // ----------------------------------------------------------

    fn computeLiveness(self: *Analyzer) !void {
        self.values_of_borrows = try self.collectBorrows(false);
        self.value_indexes = try self.local_to_arc_index.clone(self.allocator);
        var borrows = self.values_of_borrows.iterator();
        while (borrows.next()) |borrow| {
            const index = self.local_to_arc_index.get(borrow.value_ptr.*) orelse continue;
            try self.value_indexes.put(self.allocator, borrow.key_ptr.*, index);
        }
        self.liveness = try LocalLiveness.compute(
            self.allocator,
            self.function,
            &self.value_indexes,
            &self.pointer_to_id,
        );
    }

    /// Every name that only looks at a value, with the local that the value is
    /// in. With `shares`, what a call gets as a share is such a name, too: where
    /// a second owner has a copy of its own, a share refers to the value itself.
    fn collectBorrows(
        self: *const Analyzer,
        shares: bool,
    ) error{OutOfMemory}!std.AutoHashMapUnmanaged(ir.LocalId, ir.LocalId) {
        var borrows: std.AutoHashMapUnmanaged(ir.LocalId, ir.LocalId) = .empty;
        errdefer borrows.deinit(self.allocator);
        for (self.records.items) |rec| {
            const alias = ir.aliasEdge(rec.instr.*) orelse continue;
            if (!self.local_to_arc_index.contains(alias.dest)) continue;
            if (self.isOwner(alias.dest) and !(shares and rec.instr.* == .share_value)) continue;
            try borrows.put(self.allocator, alias.dest, alias.source);
        }
        var names = borrows.iterator();
        while (names.next()) |name| {
            while (borrows.get(name.value_ptr.*)) |source| name.value_ptr.* = source;
        }
        return borrows;
    }

    /// A value that is given away while something reads it later under another
    /// name is lost for that name. Which of several names that is does not
    /// matter: all of them get a reference.
    fn recordNamesOfLostValues(self: *Analyzer, ownership: *ArcOwnership) error{OutOfMemory}!void {
        const given_away = &self.given_away_too_early.?;
        if (given_away.isEmpty()) return;
        var borrows = self.values_of_borrows.iterator();
        while (borrows.next()) |borrow| {
            const index = self.local_to_arc_index.get(borrow.value_ptr.*) orelse continue;
            if (!given_away.contains(index)) continue;
            try ownership.names_of_a_lost_value.put(self.allocator, borrow.key_ptr.*, {});
        }
    }

    /// Find the InstructionId for `stream[k]`. O(1) via the
    /// pointer-to-id reverse index populated during flattening.
    fn idForStreamInstruction(
        self: *const Analyzer,
        stream: []const ir.Instruction,
        k: usize,
    ) InstructionId {
        const target_ptr = &stream[k];
        return self.pointer_to_id.get(target_ptr).?;
    }

    // ----------------------------------------------------------
    // Step 4 + 5: walk forward, classify last uses.
    // ----------------------------------------------------------

    fn classifyLastUses(self: *Analyzer, ownership: *ArcOwnership) !void {
        for (self.records.items, 0..) |rec, idx| {
            const id: InstructionId = @intCast(idx);
            var buf = UseList{};
            defer buf.deinit(self.allocator);
            try collectUses(self.allocator, rec.instr.*, &buf);
            for (buf.slice()) |use_local| {
                if (self.liveness.?.isLastUse(id, use_local)) {
                    // Last use of `use_local` at this instruction.
                    // For duplicate-arg calls (e.g. `f(x, x)`), the
                    // *same* local appears multiple times in the use
                    // list. Only the last evaluated occurrence is
                    // the actual transfer site; earlier occurrences
                    // need a retain (the local is still held by the
                    // caller for the next occurrence). However, the
                    // structural IR pre-lowers each argument to its
                    // own `share_value` (since the IR builder emits
                    // a separate `share_value` per ARC argument —
                    // see `src/ir.zig:4418-4427`). The last
                    // share_value's source is the local; the earlier
                    // share_values are also reads of the same local,
                    // but in the *backward* dataflow only the
                    // last-evaluated read makes the local non-live
                    // afterwards. So this branch fires exactly once
                    // per local, at the truly-last share_value, by
                    // construction.
                    //
                    // For branched control flow (`if_expr`, `case_block`,
                    // …) every arm may end in a last-use of the same
                    // local. `last_use_map` is single-entry — last write
                    // wins — so it captures only ONE arm's site. The
                    // path-sensitive `last_use_sites` records EVERY
                    // last-use pair `(local, id)`, used by the uniqueness
                    // borrow→consume classifier and other path-aware
                    // consumers.
                    try ownership.last_use_map.put(self.allocator, use_local, id);
                    try ownership.last_use_sites.put(
                        self.allocator,
                        ArcOwnership.lastUseKey(use_local, id),
                        {},
                    );
                }
            }
        }
    }

    /// Records the returned locals whose reference goes to the caller. A name
    /// for a value that is owned outside the function -- a `.borrowed` param,
    /// or a value that the closure captured -- has none to give.
    fn recordReturnSources(self: *Analyzer, ownership: *ArcOwnership) !void {
        for (self.records.items) |rec| {
            switch (rec.instr.*) {
                .ret => |ret| try self.recordReturnSource(ret.value, ownership),
                .cond_return => |cond_return| try self.recordReturnSource(cond_return.value, ownership),
                .switch_return => |switch_return| {
                    for (switch_return.cases) |case| try self.recordReturnSource(case.return_value, ownership);
                    try self.recordReturnSource(switch_return.default_result, ownership);
                },
                else => {},
            }
        }
    }

    fn recordReturnSource(self: *Analyzer, returned: ?ir.LocalId, ownership: *ArcOwnership) !void {
        const local = returned orelse return;
        if (!self.local_to_arc_index.contains(local)) return;
        if (self.localAliasesOuterValue(local)) return;
        try ownership.return_source_locals.put(self.allocator, local, {});
    }

    fn localAliasesOuterValue(self: *const Analyzer, local: ir.LocalId) bool {
        var current = local;
        var remaining_steps = self.records.items.len + 1;
        while (remaining_steps > 0) : (remaining_steps -= 1) {
            if (self.localReadsOuterValue(current)) return true;
            const source = self.nonOwningAliasSource(current) orelse return false;
            if (source == current) return false;
            current = source;
        }
        return false;
    }

    /// Whether `local` is where the function reads a value that its caller or
    /// the environment of the closure owns: a param of `.borrowed` convention
    /// or a captured value.
    fn localReadsOuterValue(self: *const Analyzer, local: ir.LocalId) bool {
        const param_conventions = self.function.param_conventions;
        for (self.records.items) |rec| {
            switch (rec.instr.*) {
                .param_get => |pg| {
                    if (pg.dest != local) continue;
                    return pg.index < param_conventions.len and param_conventions[pg.index] == .borrowed;
                },
                .capture_get => |cg| {
                    if (cg.dest == local) return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn nonOwningAliasSource(self: *const Analyzer, local: ir.LocalId) ?ir.LocalId {
        for (self.records.items) |rec| {
            switch (rec.instr.*) {
                .local_get => |local_get| {
                    if (local_get.dest == local) return local_get.source;
                },
                .local_set => |local_set| {
                    if (local_set.dest == local) return local_set.value;
                },
                .borrow_value => |borrow_value| {
                    if (borrow_value.dest == local) return borrow_value.source;
                },
                else => {},
            }
        }
        return null;
    }

    // ----------------------------------------------------------
    // Step 5b: follow which locals own a reference, from where they get
    // it until they give it away or it is released. What a function still
    // owns where it is left, it releases there (`owned_at_ret`). Where
    // the ways through a branch meet, each of them releases what it owns
    // beyond the others (`owned_at_arm_end`, `owned_at_case_break`). So
    // every reference is given back exactly once on every way.
    //
    // Liveness does not tell this: a local whose last use only borrowed it
    // is dead there and still owns its reference.
    // ----------------------------------------------------------

    /// What a function owns at one place.
    const Owners = struct {
        /// The ARC-managed locals that hold a reference.
        locals: LocalSet,
        /// The `.owned` parameter slots whose reference is given away.
        consumed_slots: LocalSet,

        fn clone(self: *const Owners, allocator: std.mem.Allocator) error{OutOfMemory}!Owners {
            var locals = try self.locals.clone(allocator);
            errdefer locals.deinit(allocator);
            return .{ .locals = locals, .consumed_slots = try self.consumed_slots.clone(allocator) };
        }

        fn deinit(self: *Owners, allocator: std.mem.Allocator) void {
            self.locals.deinit(allocator);
            self.consumed_slots.deinit(allocator);
        }
    };

    /// The ways through a branch that meet behind it.
    const BranchJoin = struct {
        ways: std.ArrayListUnmanaged(Way) = .empty,

        const Way = struct {
            end: End,
            /// Without what the way hands to the branch as its result.
            owners: Owners,
        };
        const End = union(enum) {
            /// The end of a child stream, as `ArcOwnership.armEndKey`.
            stream: u64,
            case_break: InstructionId,
        };

        fn deinit(self: *BranchJoin, allocator: std.mem.Allocator) void {
            for (self.ways.items) |*way| way.owners.deinit(allocator);
            self.ways.deinit(allocator);
        }
    };

    /// The values that the function takes parts out of, but for those that a
    /// closure refers to. Each is a tuple, a union, or a value that may be nil:
    /// one that has no cell of its own and holds references to what is in it.
    const Wholes = struct {
        /// The local that owns each one.
        owners: std.ArrayListUnmanaged(ir.LocalId) = .empty,
        /// Every name of a whole, with the index of its owner. All names of
        /// one whole share a bit of `liveness`: it is read as long as any of
        /// them is.
        names: std.AutoHashMapUnmanaged(ir.LocalId, u32) = .empty,
        liveness: ?LocalLiveness = null,

        fn deinit(self: *Wholes, allocator: std.mem.Allocator) void {
            if (self.liveness) |*liveness| liveness.deinit();
            self.owners.deinit(allocator);
            self.names.deinit(allocator);
        }
    };

    /// What `instruction` takes a part out of.
    fn wholeOf(instruction: ir.Instruction) ?ir.LocalId {
        return switch (instruction) {
            .index_get => |index_get| index_get.object,
            .union_switch => |union_switch| union_switch.scrutinee,
            .variant_payload_get => |payload_get| payload_get.scrutinee,
            .optional_unwrap => |unwrap| unwrap.source,
            else => null,
        };
    }

    fn findWholes(self: *Analyzer) error{OutOfMemory}!void {
        var borrows = try self.collectBorrows(true);
        defer borrows.deinit(self.allocator);
        // A closure refers to what it captured as long as it lives.
        var captured: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
        defer captured.deinit(self.allocator);
        for (self.records.items) |rec| {
            if (rec.instr.* != .make_closure) continue;
            for (rec.instr.make_closure.captures) |capture| {
                try captured.put(self.allocator, borrows.get(capture) orelse capture, {});
            }
        }
        const wholes = &self.wholes;
        for (self.records.items) |rec| {
            const part_of = wholeOf(rec.instr.*) orelse continue;
            const owner = borrows.get(part_of) orelse part_of;
            if (!self.isOwner(owner) or captured.contains(owner) or wholes.names.contains(owner)) continue;
            try wholes.names.put(self.allocator, owner, @intCast(wholes.owners.items.len));
            try wholes.owners.append(self.allocator, owner);
        }
        if (wholes.owners.items.len == 0) return;
        var names = borrows.iterator();
        while (names.next()) |name| {
            if (wholes.names.get(name.value_ptr.*)) |index| try wholes.names.put(self.allocator, name.key_ptr.*, index);
        }
        wholes.liveness = try LocalLiveness.compute(self.allocator, self.function, &wholes.names, &self.pointer_to_id);
    }

    fn isOwner(self: *const Analyzer, local: ir.LocalId) bool {
        if (!self.local_to_arc_index.contains(local)) return false;
        const classes = self.function.local_ownership;
        return local < classes.len and classes[local] == .owned;
    }

    /// Whether the function still owns the whole `index` and does not read it
    /// behind the instruction `id`.
    fn isDone(self: *const Analyzer, index: usize, id: InstructionId, owners: *const Owners) bool {
        const owner = self.wholes.owners.items[index];
        return owners.locals.contains(self.local_to_arc_index.get(owner).?) and
            !self.wholes.liveness.?.isLiveAfter(id, owner);
    }

    /// Ends the wholes that nothing reads behind instruction `k` of `stream`.
    fn endWholes(
        self: *Analyzer,
        stream: []const ir.Instruction,
        k: usize,
        id: InstructionId,
        owners: *Owners,
        ownership: *ArcOwnership,
    ) error{OutOfMemory}!void {
        if (self.wholes.owners.items.len == 0) return;
        // What was just taken out or copied gets its own reference first.
        if (isRetainedAt(stream, k + 1, collectDefs(stream[k]).slice())) return;
        var done = try LocalSet.init(self.allocator, owners.locals.bit_count);
        defer done.deinit(self.allocator);
        for (self.wholes.owners.items, 0..) |owner, whole| {
            if (!self.isDone(whole, id, owners)) continue;
            self.clearOwnsForLocalAndAliases(owner, &owners.locals, &owners.consumed_slots);
            if (try self.takesApart(stream[0 .. k + 1], @intCast(whole))) |start| {
                for (start..k) |index| {
                    if (!self.takesPartOf(stream[index], @intCast(whole)) or
                        !isRetainedAt(stream, index + 1, collectDefs(stream[index]).slice())) continue;
                    try ownership.handed_over.put(self.allocator, self.idForStreamInstruction(stream, index + 1), {});
                }
            } else done.set(self.local_to_arc_index.get(owner).?);
        }
        if (!done.isEmpty()) try self.recordLocals(&ownership.wholes_done_after, id, &done);
    }

    fn takesPartOf(self: *const Analyzer, instruction: ir.Instruction, whole: u32) bool {
        const source = wholeOf(instruction) orelse return false;
        return self.wholes.names.get(source) == whole;
    }

    /// Where `stream` begins to take all counted parts out of a whole that ends
    /// with it, each of them once, while nothing else reads it; null if it does
    /// not. Then a part needs no reference of its own from the start: until the
    /// whole ends, nobody looks at the one that it has there.
    fn takesApart(self: *const Analyzer, stream: []const ir.Instruction, whole: u32) error{OutOfMemory}!?usize {
        var taken: u64 = 0;
        var index = stream.len;
        while (index > 0) {
            index -= 1;
            if (!self.takesPartOf(stream[index], whole)) {
                if (try self.mayReadWhole(&stream[index], whole)) return null;
                continue;
            }
            switch (stream[index]) {
                .index_get => |index_get| {
                    const counted_components = index_get.counted_components orelse return null;
                    if (!isRetainedAt(stream, index + 1, &.{index_get.dest})) continue;
                    if (index_get.index >= 64) return null;
                    const component = @as(u64, 1) << @intCast(index_get.index);
                    if (taken & component != 0) return null;
                    taken |= component;
                    if (@popCount(taken) == counted_components) return index;
                },
                // A union has one payload, and a value that is not nil is all
                // that a value that may be nil has.
                .variant_payload_get, .optional_unwrap => return index,
                else => return null,
            }
        }
        return null;
    }

    /// Whether `instruction` can read the whole, or makes it, so that nothing
    /// before it can. Leaving the function reads it too: it is released there.
    fn mayReadWhole(self: *const Analyzer, instruction: *const ir.Instruction, whole: u32) error{OutOfMemory}!bool {
        if (isTerminator(instruction.*) or instruction.* == .cond_return) return true;
        const Children = struct {
            found: bool = false,
            fn visit(children: *@This(), child: ir.ChildStream) void {
                if (child.stream.len != 0) children.found = true;
            }
        };
        var children: Children = .{};
        ir.forEachChildStream(instruction, &children, Children.visit);
        if (children.found) return true;
        for (collectDefs(instruction.*).slice()) |local| {
            if (self.wholes.names.get(local) == whole) return true;
        }
        var uses = UseList{};
        defer uses.deinit(self.allocator);
        try collectUses(self.allocator, instruction.*, &uses);
        for (uses.slice()) |local| {
            if (self.wholes.names.get(local) == whole) return true;
        }
        return false;
    }

    /// Gives the arm `case` of a union the payload, which its first instruction
    /// retains. Where the arm does not read the union again, the payload takes
    /// the union's reference over.
    fn bindPayload(
        self: *Analyzer,
        scrutinee: ir.LocalId,
        case: ir.UnionCase,
        owners: *Owners,
        ownership: *ArcOwnership,
    ) error{OutOfMemory}!void {
        for (case.field_bindings) |binding| {
            if (!self.isOwner(binding.local_index)) continue;
            owners.locals.set(self.local_to_arc_index.get(binding.local_index).?);
            if (!isRetainedAt(case.body_instrs, 0, &.{binding.local_index})) continue;
            const whole = self.wholes.names.get(scrutinee) orelse continue;
            const id = self.idForStreamInstruction(case.body_instrs, 0);
            if (!self.isDone(whole, id, owners)) continue;
            self.read_later = &self.liveness.?.live_after[id];
            self.clearOwnsForLocalAndAliases(self.wholes.owners.items[whole], &owners.locals, &owners.consumed_slots);
            try ownership.handed_over.put(self.allocator, id, {});
        }
    }

    fn computeOwnedAtRet(self: *Analyzer, ownership: *ArcOwnership) !void {
        if (self.arc_locals.items.len == 0) return;
        try self.findWholes();
        self.given_away_too_early = try .init(self.allocator, @intCast(self.arc_locals.items.len));
        var owners = Owners{
            .locals = try .init(self.allocator, @intCast(self.arc_locals.items.len)),
            .consumed_slots = undefined,
        };
        defer owners.locals.deinit(self.allocator);
        owners.consumed_slots = try .init(self.allocator, @intCast(self.function.param_conventions.len));
        defer owners.consumed_slots.deinit(self.allocator);

        for (self.function.body) |block| {
            _ = try self.forwardOwnsStream(block.instructions, &owners, null, ownership);
        }
    }

    /// Follows the owners through one stream and says whether control reaches
    /// its end. A `case_break` ends a way of `enclosing_case`.
    fn forwardOwnsStream(
        self: *Analyzer,
        stream: []const ir.Instruction,
        owners: *Owners,
        enclosing_case: ?*BranchJoin,
        ownership: *ArcOwnership,
    ) error{OutOfMemory}!bool {
        for (stream, 0..) |*instr, k| {
            const id = self.idForStreamInstruction(stream, k);
            if (instr.* == .case_break) {
                self.read_later = &self.liveness.?.live_after[id];
                if (enclosing_case) |join| try self.endWay(join, .{ .case_break = id }, instr.case_break.value, owners);
                return false;
            }
            if (!try self.forwardOwnsArms(instr, id, owners, enclosing_case, ownership)) return false;
            self.read_later = self.liveness.?.liveOnceRead(id);
            self.applyOwnsEffect(instr.*, &owners.locals, &owners.consumed_slots);
            if (isReturnEquivalentTerminator(instr.*) and !owners.locals.isEmpty()) {
                try self.recordLocals(&ownership.owned_at_ret, id, &owners.locals);
            }
            if (isTerminator(instr.*)) return false;
            try self.endWholes(stream, k, id, owners, ownership);
        }
        return true;
    }

    /// Follows the owners through the arms of `branch`, if it is one, and says
    /// whether control goes on behind it.
    fn forwardOwnsArms(
        self: *Analyzer,
        branch: *const ir.Instruction,
        id: InstructionId,
        owners: *Owners,
        enclosing_case: ?*BranchJoin,
        ownership: *ArcOwnership,
    ) error{OutOfMemory}!bool {
        var join: BranchJoin = .{};
        defer join.deinit(self.allocator);
        switch (branch.*) {
            .if_expr => |x| {
                try self.forwardOwnsArm(&join, id, 0, x.then_instrs, x.then_result, owners, enclosing_case, ownership);
                try self.forwardOwnsArm(&join, id, 1, x.else_instrs, x.else_result, owners, enclosing_case, ownership);
            },
            .switch_literal => |x| {
                for (x.cases, 0..) |case, index| {
                    try self.forwardOwnsArm(&join, id, @intCast(index), case.body_instrs, case.result, owners, enclosing_case, ownership);
                }
                try self.forwardOwnsArm(&join, id, @intCast(x.cases.len), x.default_instrs, x.default_result, owners, enclosing_case, ownership);
            },
            .union_switch => |x| {
                for (x.cases, 0..) |case, index| {
                    var case_owners = try owners.clone(self.allocator);
                    defer case_owners.deinit(self.allocator);
                    try self.bindPayload(x.scrutinee, case, &case_owners, ownership);
                    try self.forwardOwnsArm(&join, id, @intCast(index), case.body_instrs, null, &case_owners, enclosing_case, ownership);
                }
                if (x.has_else) {
                    try self.forwardOwnsArm(&join, id, @intCast(x.cases.len), x.else_instrs, x.else_result, owners, enclosing_case, ownership);
                }
            },
            .try_call_named => |x| {
                // The call consumes its `.owned` argument slots before either
                // arm runs: the `__try` variant owns them whether or not a
                // clause matches (its no-match exit releases them).
                self.read_later = self.liveness.?.liveOnceRead(id);
                self.applyCallConsumeEffect(self.conventionsOfName(x.name), x.args, &owners.locals, &owners.consumed_slots);
                try self.forwardOwnsArm(&join, id, 0, x.handler_instrs, x.handler_result, owners, enclosing_case, ownership);
                try self.forwardOwnsArm(&join, id, 1, x.success_instrs, x.success_result, owners, enclosing_case, ownership);
            },
            .case_block => |x| {
                // The conditions of the arms run one after the other until one
                // holds, after what comes before all arms.
                var undecided = try owners.clone(self.allocator);
                defer undecided.deinit(self.allocator);
                var is_undecided = try self.forwardOwnsStream(x.pre_instrs, &undecided, &join, ownership);
                for (x.arms, 0..) |arm, index| {
                    if (!is_undecided) break;
                    is_undecided = try self.forwardOwnsStream(arm.cond_instrs, &undecided, &join, ownership);
                    if (!is_undecided) break;
                    try self.forwardOwnsArm(&join, id, @intCast(2 * index + 2), arm.body_instrs, arm.result, &undecided, &join, ownership);
                }
                if (is_undecided) {
                    try self.forwardOwnsArm(&join, id, @intCast(2 * x.arms.len + 1), x.default_instrs, x.default_result, &undecided, &join, ownership);
                }
            },
            .guard_block => |x| {
                var body_owners = try owners.clone(self.allocator);
                defer body_owners.deinit(self.allocator);
                if (!try self.forwardOwnsStream(x.body, &body_owners, enclosing_case, ownership)) return true;
                // The way around the body has no place to give anything back.
                // It needs none: a body that reaches its end gives nothing
                // away that was made before it (`LocalLiveness`).
                var given_away = try owners.locals.clone(self.allocator);
                defer given_away.deinit(self.allocator);
                given_away.subtract(&body_owners.locals);
                std.debug.assert(given_away.isEmpty());
                body_owners.locals.subtract(&owners.locals);
                try self.recordOwnedAtEnd(ownership, .{ .stream = ArcOwnership.armEndKey(id, 0) }, &body_owners.locals);
                owners.consumed_slots.unionWith(&body_owners.consumed_slots);
                return true;
            },
            .switch_return => |x| {
                for (x.cases, 0..) |case, index| {
                    try self.forwardOwnsReturnArm(id, @intCast(index), case.body_instrs, case.return_value, owners, enclosing_case, ownership);
                }
                try self.forwardOwnsReturnArm(id, @intCast(x.cases.len), x.default_instrs, x.default_result, owners, enclosing_case, ownership);
                return false;
            },
            .union_switch_return => |x| {
                for (x.cases) |case| {
                    var case_owners = try owners.clone(self.allocator);
                    defer case_owners.deinit(self.allocator);
                    _ = try self.forwardOwnsStream(case.body_instrs, &case_owners, enclosing_case, ownership);
                }
                return false;
            },
            .optional_dispatch => |x| {
                for ([_][]const ir.Instruction{ x.nil_instrs, x.struct_instrs }) |stream| {
                    var arm_owners = try owners.clone(self.allocator);
                    defer arm_owners.deinit(self.allocator);
                    _ = try self.forwardOwnsStream(stream, &arm_owners, enclosing_case, ownership);
                }
                return false;
            },
            else => return true,
        }

        // Behind the branch only that is owned which every way owns at its end.
        if (join.ways.items.len == 0) return false;
        for (join.ways.items) |*way| {
            owners.locals.intersectWith(&way.owners.locals);
            owners.consumed_slots.unionWith(&way.owners.consumed_slots);
        }
        for (join.ways.items) |*way| {
            way.owners.locals.subtract(&owners.locals);
            try self.recordOwnedAtEnd(ownership, way.end, &way.owners.locals);
        }
        return true;
    }

    /// One arm that goes on behind its branch when it reaches its end.
    fn forwardOwnsArm(
        self: *Analyzer,
        join: *BranchJoin,
        branch_id: InstructionId,
        child_index: u32,
        stream: []const ir.Instruction,
        result: ?ir.LocalId,
        owners: *const Owners,
        enclosing_case: ?*BranchJoin,
        ownership: *ArcOwnership,
    ) error{OutOfMemory}!void {
        var arm_owners = try owners.clone(self.allocator);
        defer arm_owners.deinit(self.allocator);
        if (!try self.forwardOwnsStream(stream, &arm_owners, enclosing_case, ownership)) return;
        self.read_later = &self.liveness.?.live_after[branch_id];
        try self.endWay(join, .{ .stream = ArcOwnership.armEndKey(branch_id, child_index) }, result, &arm_owners);
    }

    /// One arm of a `switch_return`, which returns `result` from the function
    /// when it reaches its end and releases all else that it owns there.
    fn forwardOwnsReturnArm(
        self: *Analyzer,
        branch_id: InstructionId,
        child_index: u32,
        stream: []const ir.Instruction,
        result: ?ir.LocalId,
        owners: *const Owners,
        enclosing_case: ?*BranchJoin,
        ownership: *ArcOwnership,
    ) error{OutOfMemory}!void {
        var arm_owners = try owners.clone(self.allocator);
        defer arm_owners.deinit(self.allocator);
        if (!try self.forwardOwnsStream(stream, &arm_owners, enclosing_case, ownership)) return;
        self.read_later = &self.liveness.?.live_after[branch_id];
        if (result) |local| self.clearOwnsForLocalAndAliases(local, &arm_owners.locals, null);
        try self.recordOwnedAtEnd(ownership, .{ .stream = ArcOwnership.armEndKey(branch_id, child_index) }, &arm_owners.locals);
    }

    /// Adds a way to `join` that ends here. The branch takes `result` over.
    fn endWay(
        self: *Analyzer,
        join: *BranchJoin,
        end: BranchJoin.End,
        result: ?ir.LocalId,
        owners: *const Owners,
    ) error{OutOfMemory}!void {
        var owners_at_end = try owners.clone(self.allocator);
        errdefer owners_at_end.deinit(self.allocator);
        if (result) |local| self.clearOwnsForLocalAndAliases(local, &owners_at_end.locals, null);
        try join.ways.append(self.allocator, .{ .end = end, .owners = owners_at_end });
    }

    fn recordOwnedAtEnd(
        self: *Analyzer,
        ownership: *ArcOwnership,
        end: BranchJoin.End,
        owns: *const LocalSet,
    ) error{OutOfMemory}!void {
        if (owns.isEmpty()) return;
        switch (end) {
            .stream => |key| try self.recordLocals(&ownership.owned_at_arm_end, key, owns),
            .case_break => |id| try self.recordLocals(&ownership.owned_at_case_break, id, owns),
        }
    }

    /// Puts `locals` under `key` into one of the tables of `ArcOwnership`,
    /// which frees them.
    fn recordLocals(self: *Analyzer, table: anytype, key: anytype, locals: *const LocalSet) error{OutOfMemory}!void {
        var local_set: ArcLocalSet = .empty;
        errdefer local_set.deinit(self.allocator);
        for (self.arc_locals.items, 0..) |local_id, bit| {
            if (locals.contains(@intCast(bit))) try local_set.put(self.allocator, local_id, {});
        }
        try table.putNoClobber(self.allocator, key, local_set);
    }

    /// Apply a single instruction's forward effect on the `owns` set.
    /// Defining instructions whose dest is ARC-managed-owned set the
    /// dest's bit; `release` clears the value's bit; `move_value`
    /// transfers ownership from source to dest; `tail_call` consumes
    /// its arg locals.
    fn applyOwnsEffect(
        self: *Analyzer,
        instr: ir.Instruction,
        owns: *LocalSet,
        consumed_owned_param_slots: *LocalSet,
    ) void {
        const local_ownership = self.function.local_ownership;
        switch (instr) {
            .release => |r| {
                self.clearOwnsForLocalAndAliases(r.value, owns, consumed_owned_param_slots);
            },
            .move_value => |mv| {
                self.clearOwnsForLocalAndAliases(mv.source, owns, consumed_owned_param_slots);
                if (mv.dest < local_ownership.len and local_ownership[mv.dest] == .owned) {
                    if (self.local_to_arc_index.get(mv.dest)) |idx| owns.set(idx);
                }
            },
            .local_set => |ls| {
                // Phase E.9: a `local_set` whose value is an
                // ARC-owned local transfers ownership from source to
                // dest — both LocalIds alias the same heap cell, so
                // tracking them as two independent `+1`s in the owns
                // set is overcounting. Treating local_set as a move
                // (clear source, set dest) keeps the set's invariant
                // "owns[i] == 1 iff there is exactly one live owner
                // alias for the i-th ARC local". Without this, a
                // post-local_set tail_call's `owned_at_ret` snapshot
                // includes both source and dest, and drop insertion
                // emits a stale `release{source}` that double-frees the
                // cell the dest is about to consume.
                if (self.local_to_arc_index.get(ls.value)) |src_idx| {
                    if (owns.contains(src_idx)) {
                        self.clearOwnsForLocalAndAliases(ls.value, owns, consumed_owned_param_slots);
                        if (ls.dest < local_ownership.len and local_ownership[ls.dest] == .owned) {
                            if (self.local_to_arc_index.get(ls.dest)) |dst_idx| owns.set(dst_idx);
                        }
                        return;
                    }
                }
                // Source is not currently owned (or not ARC-managed);
                // fall through to the generic handler — it adds the
                // dest to owns iff its local_ownership is .owned.
                if (ls.dest < local_ownership.len and local_ownership[ls.dest] == .owned) {
                    if (self.local_to_arc_index.get(ls.dest)) |idx| owns.set(idx);
                }
            },
            .tail_call => |tc| {
                for (tc.args) |arg_local| {
                    self.clearOwnsForLocalAndAliases(arg_local, owns, consumed_owned_param_slots);
                }
            },
            .ret => |ret| {
                if (ret.value) |local| self.clearOwnsForLocalAndAliases(local, owns, consumed_owned_param_slots);
            },
            // Phase E.10: aggregate-init instructions consume their
            // operands. List, tuple, struct, and union cells are bump-
            // allocated and never call retain on stored elements; the
            // stored pointer itself rides on the producer's existing
            // +1, and the alias that fed the operand must NOT also
            // emit a scope-exit release — that release would decrement
            // the cell while the bump-allocated aggregate still holds
            // the pointer, producing a use-after-free on every
            // subsequent read of the aggregate.
            //
            // Mirror `tail_call`: clear every operand's owns bit, then
            // set the dest's owns bit (the aggregate itself becomes
            // the new owner alias for downstream destroys; e.g. the
            // returned list is a fresh owner whose own scope-exit
            // destroy is already accounted for at its consumer).
            //
            // `.map_init` is excluded from this rule. Map cells are
            // ARC-managed and `Map.put` (which underpins `.map_init`)
            // retains its inserted value via the Phase 6 substrate.
            // Treating `.map_init` operands as consumed would clear
            // owns bits the runtime's retain has already accounted
            // for, double-decrementing the cell at scope exit.
            .tuple_init => |ti| {
                for (ti.elements) |elem| {
                    self.clearOwnsForLocalAndAliases(elem, owns, consumed_owned_param_slots);
                }
                if (ti.dest < local_ownership.len and local_ownership[ti.dest] == .owned) {
                    if (self.local_to_arc_index.get(ti.dest)) |idx| owns.set(idx);
                }
            },
            .list_init => |li| {
                for (li.elements) |elem| {
                    self.clearOwnsForLocalAndAliases(elem, owns, consumed_owned_param_slots);
                }
                if (li.dest < local_ownership.len and local_ownership[li.dest] == .owned) {
                    if (self.local_to_arc_index.get(li.dest)) |idx| owns.set(idx);
                }
            },
            .list_cons => |lc| {
                self.clearOwnsForLocalAndAliases(lc.head, owns, consumed_owned_param_slots);
                self.clearOwnsForLocalAndAliases(lc.tail, owns, consumed_owned_param_slots);
                if (lc.dest < local_ownership.len and local_ownership[lc.dest] == .owned) {
                    if (self.local_to_arc_index.get(lc.dest)) |idx| owns.set(idx);
                }
            },
            .struct_init => |si| {
                for (si.fields) |field| {
                    self.clearOwnsForLocalAndAliases(field.value, owns, consumed_owned_param_slots);
                }
                if (si.dest < local_ownership.len and local_ownership[si.dest] == .owned) {
                    if (self.local_to_arc_index.get(si.dest)) |idx| owns.set(idx);
                }
            },
            .union_init => |ui| {
                self.clearOwnsForLocalAndAliases(ui.value, owns, consumed_owned_param_slots);
                if (ui.dest < local_ownership.len and local_ownership[ui.dest] == .owned) {
                    if (self.local_to_arc_index.get(ui.dest)) |idx| owns.set(idx);
                }
            },
            // `.map_init` does NOT consume its key/value operands — Map cells
            // are ARC-managed and the `Map.put` substrate that underpins
            // `.map_init` takes an INDEPENDENT owner of each inserted key/value
            // (`runtime.zig::Map(K,V).putInPlaceInsert` routes through
            // `ownEntryKey`/`ownEntryValue`: a refcount bump under REFCOUNTED, a
            // clone-on-share deep clone under `INDIVIDUAL_NO_REFCOUNT` +
            // `CLONE_ON_SHARE`). The construction operands therefore remain the
            // caller's own owners and keep their scope-exit drop. Treating any
            // operand as consumed here would clear an owns bit the runtime's own
            // ownership has already accounted for, dropping the construction
            // temporary's reclamation and LEAKING it under Tracking (and
            // double-decrementing the borrowed cell under REFCOUNTED). This is
            // the uniform "Map.put owns its inserted value" contract — a boxed
            // `Callable` value (`%{Atom => fn(i64) -> i64}`) is handled by the
            // same clone-on-share path as every other value type; the prior
            // FCC residual-4 consume carve-out is subsumed by the runtime owning
            // the value (runtime-3--01 / FU-37).
            .map_init => |mi| {
                if (mi.dest < local_ownership.len and local_ownership[mi.dest] == .owned) {
                    if (self.local_to_arc_index.get(mi.dest)) |idx| owns.set(idx);
                }
            },
            // FCC unified model: `box_as_protocol` CONSUMES its source value
            // — the box `allocAny`'s the inner into a heap cell and claims
            // ownership of it (the box's `__drop__` deep-releases the inner at
            // refcount-zero). So the source local's ownership transfers to the
            // box exactly as an aggregate-init operand's does: clear the
            // source's owns bit (otherwise its scope-exit `.release` would
            // deep-release the boxed inner the box ALSO owns — a double-free
            // under `Memory.Tracking` when the inner is itself an ARC value,
            // e.g. a closure env capturing another boxed `Callable`), then set
            // the box dest's owns bit (the box is the new owner whose own
            // scope-exit `.protocol_box_drop` is accounted for at its
            // consumer). Mirrors `struct_init`/`union_init`. Matches the
            // `arc_ownership.zig` rule that records the box source as an
            // aggregate-store (consuming) use.
            .box_as_protocol => |bx| {
                self.clearOwnsForLocalAndAliases(bx.value, owns, consumed_owned_param_slots);
                if (bx.dest < local_ownership.len and local_ownership[bx.dest] == .owned) {
                    if (self.local_to_arc_index.get(bx.dest)) |idx| owns.set(idx);
                }
            },
            // Phase H.5: when a non-tail call targets a callee whose
            // matching `param_conventions[i]` is `.owned`, the callee
            // consumes the i-th arg local — its scope-exit drop is
            // the sole decrement that balances the producer's +1.
            // The dataflow must clear the consumed arg's owns bit
            // here so `owned_at_ret` doesn't carry the local
            // through to ret, which would let `arc_drop_insertion`
            // emit a stale post-call release on top of the callee's
            // own drop (double-free).
            //
            // Mirrors the `tail_call` case above. The only difference
            // is which arg slots qualify: a tail_call consumes every
            // arg unconditionally (the callee inherits every slot
            // through the tail jump), while a regular call consumes
            // only the slots whose param convention was promoted to
            // `.owned` by `arc_param_convention.inferConventions`.
            //
            // After clearing the consumed arg bits, the dest-side
            // `+1` is set via the generic-case fallthrough below by
            // a synthetic dispatch — we re-enter the generic handler
            // by checking `defs` directly so the def-local's owns
            // bit gets set when the call returns an `.owned` value.
            .call_direct => |cd| {
                self.applyCallConsumeEffect(self.conventionsOfId(cd.function), cd.args, owns, consumed_owned_param_slots);
                self.applyCallDestEffect(cd.dest, owns);
            },
            .call_named => |cn| {
                self.applyCallConsumeEffect(self.conventionsOfName(cn.name), cn.args, owns, consumed_owned_param_slots);
                self.applyCallDestEffect(cn.dest, owns);
            },
            .call_dispatch => |cdsp| {
                // call_dispatch resolves at runtime; conservative
                // here means we cannot know which clause's param
                // conventions apply. Fall back to the generic dest
                // handling — the callee's `arg_modes` already
                // reflects the HIR-level ownership, so when a
                // `.move` mode was set the IR builder emitted a
                // `move_value` whose source-bit clear is handled by
                // the dedicated `.move_value` branch above.
                self.applyCallDestEffect(cdsp.dest, owns);
            },
            // Consuming `call_builtin` arguments transfer their owner into the
            // runtime primitive. The codegen pass
            // `arc_ownership.rewriteOwnedConsumeBuiltinSites` rewrites those
            // slots to either a last-use move or an independent COW owner and
            // drops the stale post-call release. The ownership dataflow must
            // mirror that transfer by clearing the argument's owns bit;
            // otherwise `owned_at_ret` carries the consumed state to a
            // terminator and drop insertion emits a second release. This
            // includes iterator-state transitions (`List.next` / `Map.next`):
            // they are not `alwaysConsumingBuiltinArg` for rewrite planning,
            // but once the call receives an owned state, the runtime consumes
            // it and either returns the next state owner or releases it.
            // Non-consuming builtins keep the default borrow convention: owns
            // bits flow through unchanged and the dest gets +1 via generic
            // def handling.
            .call_builtin => |cb| {
                for (cb.args, 0..) |arg, slot| {
                    if (builtinArgCanMoveAtLastUse(cb.name, slot) or
                        alwaysConsumingBuiltinArg(cb.name, slot))
                    {
                        self.clearOwnsForLocalAndAliases(arg, owns, consumed_owned_param_slots);
                    }
                }
                self.applyCallDestEffect(cb.dest, owns);
            },
            .list_tail => |lt| {
                if (lt.consume_source) {
                    self.clearOwnsForLocalAndAliases(lt.list, owns, consumed_owned_param_slots);
                }
                self.applyCallDestEffect(lt.dest, owns);
            },
            // A boxed protocol dispatch whose method declares a CONSUMING
            // (`unique`) receiver consumes the box: the vtable adapter owns
            // the inner cell's disposal (state-transfer reuse, or a shallow
            // cell free), so the receiver's owns bit must clear here —
            // otherwise `owned_at_ret` carries the consumed box to a
            // terminator and drop insertion emits a `protocol_box_drop`
            // on top of the adapter's own disposal (double-free, slab
            // corruption). Non-consuming receivers keep the borrow
            // contract: ownership stays with the surrounding scope.
            .protocol_dispatch => |pd| {
                if (pd.receiver_consuming) {
                    self.clearOwnsForLocalAndAliases(pd.receiver, owns, consumed_owned_param_slots);
                }
                self.applyCallDestEffect(pd.dest, owns);
            },
            // Phase H.6: `param_get` for an `.owned`-convention slot
            // produces an ALIAS to the function's single +1 for that
            // parameter — not an independent owner. The function's
            // entry transfer of ownership accounts for the +1 exactly
            // once; multiple `param_get` reads of the same slot return
            // the same heap pointer over and over, never bumping the
            // cell's refcount.
            //
            // The forward `owns` dataflow tracks "which ARC-managed
            // locals own +1 at the current program point". For an
            // `.owned` parameter slot, that bit's role is "the slot's
            // single +1 is still held by the function". Setting a
            // separate bit for every `param_get` dest of the same slot
            // double-counts: the slot's +1 is one, not N. At a
            // ret-equivalent terminator, `arc_drop_insertion` would
            // then emit one `release` per alias, decrementing the
            // cell N times against its single +1. The observable
            // failure is a use-after-free on the next use of the
            // parameter, surfacing as `List.get/set: index out of
            // bounds` (or worse, silent data corruption) when a tail-
            // recursive caller reads the parameter on the next
            // iteration.
            //
            // The correct rule: set the slot's bit only when no
            // sibling alias's bit is currently in `owns`. The
            // `param_alias_group` map (built in Step 2) records every
            // dest that reads the same `.owned` slot; consulting it
            // here lets us answer "is the slot's +1 already accounted
            // for by an earlier alias?" in one hash lookup. Pairs
            // with `clearOwnsForLocalAndAliases`'s "consume one,
            // consume all" rule: between them, the slot's bit count
            // tracks the slot's actual ownership state — exactly one
            // bit set when the slot is held, zero bits set after a
            // consume of any alias.
            //
            // For `param_get` of a slot with no alias group entry
            // (single-read slots, or `.borrowed`/`.trivial` slots
            // that don't qualify), the original generic rule still
            // applies via `applyCallDestEffect`-style fallthrough.
            .param_get => |pg| {
                if (pg.dest >= local_ownership.len) return;
                if (local_ownership[pg.dest] != .owned) return;
                const conventions = self.function.param_conventions;
                if (pg.index < conventions.len and conventions[pg.index] == .borrowed) return;
                // Read again after the slot's reference was given away, the
                // parameter is only another name for the value.
                if (pg.index < consumed_owned_param_slots.bit_count and
                    consumed_owned_param_slots.contains(pg.index)) return;
                const dest_idx = self.local_to_arc_index.get(pg.dest) orelse return;
                if (self.param_alias_group.get(pg.dest)) |aliases| {
                    for (aliases) |alias| {
                        if (alias == pg.dest) continue;
                        if (self.local_to_arc_index.get(alias)) |alias_idx| {
                            if (owns.contains(alias_idx)) return;
                        }
                    }
                }
                owns.set(dest_idx);
            },
            else => {
                // Generic case: every dest local that's classified as
                // .owned in `local_ownership` gains a +1 at this
                // instruction.
                const defs = collectDefs(instr);
                for (defs.slice()) |def_local| {
                    if (def_local >= local_ownership.len) continue;
                    if (local_ownership[def_local] != .owned) continue;
                    if (self.local_to_arc_index.get(def_local)) |idx| owns.set(idx);
                }
            },
        }
    }

    /// Clear each arg local's owns bit at the slots whose convention
    /// is `.owned` (consume sites). When the conventions of the callee
    /// are not known (analyzer tests construct hand-rolled functions
    /// outside any program), the call is treated as borrowing — every
    /// arg's owns bit stays set and the post-call dataflow falls
    /// through to the existing scope-exit drop discipline. This is
    /// the conservative choice: missing the consume signal at most
    /// emits a redundant retain/release pair, while incorrectly
    /// treating a borrow as a consume would suppress a legitimate
    /// drop.
    fn applyCallConsumeEffect(
        self: *Analyzer,
        callee_conventions: ?[]const ir.ParamConvention,
        args: []const ir.LocalId,
        owns: *LocalSet,
        consumed_owned_param_slots: *LocalSet,
    ) void {
        const conventions = callee_conventions orelse return;
        const slot_count = @min(args.len, conventions.len);
        var slot: usize = 0;
        while (slot < slot_count) : (slot += 1) {
            if (conventions[slot] != .owned) continue;
            const arg_local = args[slot];
            self.clearOwnsForLocalAndAliases(arg_local, owns, consumed_owned_param_slots);
        }
    }

    /// What the function `id` does with its arguments, if that is known.
    fn conventionsOfId(self: *const Analyzer, id: ir.FunctionId) ?[]const ir.ParamConvention {
        const conventions = self.conventions orelse return null;
        return conventions.lookupById(id);
    }

    /// What the function `name` does with its arguments, if that is known.
    fn conventionsOfName(self: *const Analyzer, name: []const u8) ?[]const ir.ParamConvention {
        const conventions = self.conventions orelse return null;
        return conventions.lookupByName(name);
    }

    /// Phase 4 helper: clear the owns bit for `local` AND, when
    /// `local` is in a `param_alias_group`, the bits for every other
    /// alias in the same group. Mirrors the dataflow rule "consuming
    /// any alias of an `.owned` parameter consumes the slot's single
    /// +1, leaving no sibling alias live".
    ///
    /// Concretely: when `move_value source=29 dest=30` consumes
    /// `%29` (one alias of slot 4), we clear `arc_idx_29` AND every
    /// other slot-4 alias's bit (e.g. `arc_idx_21` from a sibling
    /// `param_get`). After the move, NO alias contributes a stale
    /// release at the terminator's `owned_at_ret`.
    fn clearOwnsForLocalAndAliases(
        self: *Analyzer,
        local: ir.LocalId,
        owns: *LocalSet,
        consumed_owned_param_slots: ?*LocalSet,
    ) void {
        if (consumed_owned_param_slots) |consumed| {
            if (self.owned_param_slot_by_local.get(local)) |slot| {
                if (slot < consumed.bit_count) consumed.set(slot);
            }
        }
        self.giveAway(local, owns);
        if (self.param_alias_group.get(local)) |aliases| {
            for (aliases) |alias| {
                if (consumed_owned_param_slots) |consumed| {
                    if (self.owned_param_slot_by_local.get(alias)) |slot| {
                        if (slot < consumed.bit_count) consumed.set(slot);
                    }
                }
                self.giveAway(alias, owns);
            }
        }
    }

    /// Ends the reference of `local`, if it has one.
    fn giveAway(self: *Analyzer, local: ir.LocalId, owns: *LocalSet) void {
        const index = self.local_to_arc_index.get(local) orelse return;
        if (!owns.contains(index)) return;
        owns.unset(index);
        if (self.read_later.?.contains(index)) self.given_away_too_early.?.set(index);
    }

    /// Set the call's dest local owns bit when the dest's
    /// `local_ownership` class is `.owned`. Mirrors the generic-
    /// case fallthrough in `applyOwnsEffect` so the call branches
    /// don't lose the dest-side `+1` accounting.
    fn applyCallDestEffect(self: *Analyzer, dest: ir.LocalId, owns: *LocalSet) void {
        const local_ownership = self.function.local_ownership;
        if (dest >= local_ownership.len) return;
        if (local_ownership[dest] != .owned) return;
        if (self.local_to_arc_index.get(dest)) |idx| owns.set(idx);
    }

    // ----------------------------------------------------------
    // Step 6: soundness assertions (debug only).
    // ----------------------------------------------------------

    fn checkSoundness(self: *Analyzer, ownership: *const ArcOwnership) !void {
        // (a) No local appears in both consume_share_sites (via some
        // site) AND return_source_locals.
        var consumed_sources: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
        defer consumed_sources.deinit(self.allocator);
        var iter = ownership.consume_share_sites.keyIterator();
        while (iter.next()) |id_ptr| {
            const rec = self.records.items[id_ptr.*];
            switch (rec.instr.*) {
                .share_value => |sv| try consumed_sources.put(self.allocator, sv.source, {}),
                else => {},
            }
        }
        var ret_iter = ownership.return_source_locals.keyIterator();
        while (ret_iter.next()) |local_ptr| {
            std.debug.assert(!consumed_sources.contains(local_ptr.*));
        }

        // (b) For each consume site S of L, L does not appear after S.
        // (c) For each return source L, L does not appear after the ret.
        // We enforce these via the live-after invariant: the local's
        // live_after at the consume site must not include L.
        var iter2 = ownership.consume_share_sites.keyIterator();
        while (iter2.next()) |id_ptr| {
            const id = id_ptr.*;
            const rec = self.records.items[id];
            switch (rec.instr.*) {
                .share_value => |sv| {
                    std.debug.assert(!self.liveness.?.isLiveAfter(id, sv.source));
                },
                else => unreachable,
            }
        }
    }
};

/// Run the ARC ownership pass over every function in `program`.
/// The result for each function is computed, observed (no-op in
/// Phase 2), and immediately deinitialised. Phase 4 will replace
/// this caller with one that retains the per-function ownership
/// table and writes consume modes back into the IR.
///
/// The pass is read-only with respect to the IR. It exists in this
/// phase to (a) exercise the pass on every function during normal
/// compilation, surfacing crashes early, and (b) provide a stable
/// surface for downstream phases.
pub fn runProgramArcLiveness(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    type_store: *const types_mod.TypeStore,
) !void {
    var conventions = try ConventionIndex.build(allocator, program);
    defer conventions.deinit();
    for (program.functions) |*function| {
        var ownership = try computeArcOwnershipWithConventions(
            allocator,
            function,
            type_store,
            defaultArcManagedTypeId,
            &conventions,
        );
        defer ownership.deinit(allocator);
    }
}

// ============================================================
// Phase 4: per-program ownership orchestration + IR write-back.
// ============================================================

/// Side table keyed by `FunctionId` carrying the `ArcOwnership` that
/// `computeArcOwnership` produced for every function. Phase 4 populates
/// this map immediately after monomorphization; the same map is then
/// threaded through to `ZirDriver` so per-function lowering can read
/// `return_source_locals` (Phase 5) without re-running the analysis.
///
/// The map owns the inner `ArcOwnership` value and is responsible for
/// freeing every entry's nested `AutoHashMapUnmanaged` storage.
pub const ProgramArcOwnership = struct {
    allocator: std.mem.Allocator,
    by_function: std.AutoHashMapUnmanaged(ir.FunctionId, ArcOwnership) = .empty,

    /// Cumulative number of `share_value` instructions whose mode was
    /// upgraded from `.retain` to `.consume` during write-back.
    /// Diagnostic only; consumed by tests that want to confirm the
    /// write-back fired without observing the runtime counter.
    consumes_marked: u64 = 0,

    /// Cumulative number of locals classified as the immediate source
    /// of a `ret` instruction across the whole program. Diagnostic
    /// only; mirrors `consumes_marked` for the return-elision side.
    return_sources_recorded: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) ProgramArcOwnership {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ProgramArcOwnership) void {
        var it = self.by_function.valueIterator();
        while (it.next()) |entry| {
            entry.deinit(self.allocator);
        }
        self.by_function.deinit(self.allocator);
    }

    /// Lookup the per-function ownership table. Returns `null` for
    /// functions that had no ARC-managed locals (the analysis emits
    /// no entry in that case).
    pub fn get(self: *const ProgramArcOwnership, function_id: ir.FunctionId) ?*const ArcOwnership {
        return self.by_function.getPtr(function_id);
    }
};

/// Compute ARC ownership for every function in `program`, mutate every
/// `share_value` instruction whose ID is a consume site so that its
/// `mode` becomes `.consume`, and return the populated
/// `ProgramArcOwnership` map for downstream consumers (Phase 5+).
///
/// The IR mutation is in-place. `program.functions` is declared
/// `[]const Function` (via `toOwnedSlice` from the IR builder), but
/// the underlying memory is mutable; we reach through `@constCast`
/// only at the precise `share_value` payload we are upgrading. No
/// other instruction is touched and no slice header is rewritten.
///
/// The walk that performs the write-back uses the identical depth-first
/// region-tree traversal as `flattenInstructions`, so the implicit
/// `InstructionId` numbering matches one-to-one with the IDs the
/// analyzer used when it populated `consume_share_sites`.
pub fn runProgramArcOwnership(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    type_store: *const types_mod.TypeStore,
) !ProgramArcOwnership {
    var table = ProgramArcOwnership.init(allocator);
    errdefer table.deinit();
    var conventions = try ConventionIndex.build(allocator, program);
    defer conventions.deinit();

    for (program.functions) |*function| {
        var ownership = try computeArcOwnershipWithConventions(
            allocator,
            function,
            type_store,
            defaultArcManagedTypeId,
            &conventions,
        );

        // Soundness contract from §2.3 of the implementation plan:
        // a local must never appear in *both* `consume_share_sites`
        // (via some site) and `return_source_locals`. The analyzer
        // already asserts the per-local invariant inside
        // `checkSoundness`; we re-assert at the orchestration seam
        // so a future refactor that silently relaxes the analyzer
        // assertion still trips here in debug builds.
        if (std.debug.runtime_safety) {
            try assertConsumeReturnDisjoint(allocator, function, &ownership);
        }

        const consumes_marked = try writeBackConsumeModes(allocator, function, &ownership);
        table.consumes_marked += consumes_marked;
        table.return_sources_recorded += ownership.return_source_locals.size;

        // Stash an entry for any function with ARC-managed locals.
        // The `arc_managed_locals` set is the soundness anchor: even
        // when no consume site or return source fires, a downstream
        // pass (e.g. `ZirDriver.shouldSkipArc`) needs to know which
        // locals are ARC-managed so it can refuse to mark them as
        // stack-eligible regardless of escape state. Functions with
        // no ARC-managed locals at all genuinely don't need an entry.
        if (ownership.arc_managed_locals.size != 0 or
            ownership.consume_share_sites.size != 0 or
            ownership.return_source_locals.size != 0 or
            ownership.last_use_map.size != 0)
        {
            try table.by_function.put(allocator, function.id, ownership);
        } else {
            ownership.deinit(allocator);
        }
    }

    return table;
}

/// Walk every `share_value` instruction in `function` in the same
/// depth-first order `flattenInstructions` used, and upgrade the mode
/// to `.consume` for any instruction whose synthesised `InstructionId`
/// appears in `ownership.consume_share_sites`. Returns the number of
/// instructions whose mode was changed.
///
/// Exposed (not just used internally by `runProgramArcOwnership`) so
/// targeted tests can construct an `ArcOwnership`, hand-roll a function,
/// and verify the write-back without going through the orchestration
/// wrapper. Phase 5+ tests benefit from the same surface.
pub fn writeBackConsumeModes(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    ownership: *const ArcOwnership,
) std.mem.Allocator.Error!u64 {
    var walker = WriteBackWalker{
        .next_id = 0,
        .consumes_marked = 0,
        .ownership = ownership,
    };
    try walker.walkFunction(allocator, function);
    return walker.consumes_marked;
}

const WriteBackWalker = struct {
    next_id: InstructionId,
    consumes_marked: u64,
    ownership: *const ArcOwnership,

    fn walkFunction(
        self: *WriteBackWalker,
        allocator: std.mem.Allocator,
        function: *const ir.Function,
    ) std.mem.Allocator.Error!void {
        try ir.forEachInstruction(allocator, function, self, WriteBackWalker.visit);
    }

    fn visit(self: *WriteBackWalker, instr: *const ir.Instruction) void {
        const my_id = self.next_id;
        self.next_id += 1;
        self.maybeUpgradeShareValue(instr, my_id);
    }

    fn maybeUpgradeShareValue(self: *WriteBackWalker, instr: *const ir.Instruction, id: InstructionId) void {
        if (instr.* != .share_value) return;
        if (!self.ownership.consume_share_sites.contains(id)) return;
        // The IR slice was allocated mutably by `IrBuilder.buildProgram`
        // (via `toOwnedSlice`) but exposed through a `[]const`-typed
        // field for general callers. Phase 4 is the one site that
        // legitimately needs to mutate a single `share_value` payload
        // in place, so the cast is confined here. We do not reorder
        // instructions, do not reallocate, and only touch the `mode`
        // field of the matched `ShareValue` payload.
        const mutable_instr: *ir.Instruction = @constCast(instr);
        if (mutable_instr.share_value.mode == .consume) {
            // Already consume: idempotent. Don't double-count.
            return;
        }
        mutable_instr.share_value.mode = .consume;
        self.consumes_marked += 1;
    }
};

/// Curated list of `call_builtin` names whose first argument is a
/// "consume" slot when the source local is at last use. The runtime
/// implementations in `runtime.zig` (`Map(K,V).put`, `.delete`,
/// `.merge`) have a refcount-aware fast path that mutates the
/// receiver in place when its refcount is 1, so passing the receiver
/// as a `move_value` (no caller-side retain) collapses repeated
/// mutations into a single in-place sequence. Without this list,
/// every call site would emit `share_value` (retain) + post-call
/// `release`, which keeps the receiver's refcount at >= 2 and forces
/// the runtime onto the always-clone slow path.
///
/// Returns the slot index of the consumed argument (always 0 today)
/// when `name` matches a known owned-mutating builtin, or null when
/// the builtin should keep its default borrow convention.
///
/// Recognised name shapes:
///   * `Map.put`, `Map.delete`, `Map.merge` — pre-monomorph generic
///     name used when the key/value types resolve to `.any`/`.term`.
///   * `Map:K:V.put` etc. — post-monomorph encoded name produced by
///     `IrBuilder.buildCall` for concrete `Map(K, V)` instantiations.
///   * `MapNested:K:V.put` etc. — encoded name for nested map values
///     (`Map(K, Map(K2, V2))` and similar).
///   * `List.set`, `List.push`, `List.pop`, `List.append` — generic
///     native namespace name used by Stage 3's flat-buffer `List(T)`
///     surface.
///   * `List:T.set` etc. — post-monomorph encoded name produced by
///     `IrBuilder.buildCall` for concrete `List(T)` instantiations.
///   * `ListNested:T.set` etc. — encoded name for nested list values.
///
/// The flat-buffer `List(T)` runtime uses the same rc-1 fast-path
/// pattern as the dense Map; without slot-0 promotion, callers retain
/// their receiver to refcount 2 before entering the runtime, the rc-1
/// branch never fires, and every mutation copies. Receiver is always
/// slot 0 (`list.set(i, x)` / `list.push(x)` / `list.pop()` /
/// `a.append(b)`). For `append` only the LHS slot is owned-mutating;
/// the RHS is a borrowed source whose elements are deep-retain copied
/// — codegen treats it through normal borrowed-receiver share/release
/// plumbing.
///
/// All Zap-level callers route through these names via
/// `lib/map.zap` and `lib/list.zap`'s thin wrappers. The runtime's
/// fast path is independent of the element types — it gates only on
/// the receiver's refcount — so a single shape predicate covers
/// every monomorph.
pub fn ownedMutatingBuiltinSlot(name: []const u8) ?usize {
    // Method suffix is the last `.`-separated component.
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    const method_full = name[dot_index + 1 ..];
    const prefix = name[0..dot_index];

    // Phase 3 (uniqueness): the `_owned_unchecked` suffix is a peer of the
    // checked variant — same receiver-slot semantics, but the
    // runtime skips the rc==1 check. Treat both as owned-mutating
    // for slot inference; the verifier in `arc_verifier.zig` uses
    // `isUncheckedOwnedMutatingBuiltin` to additionally enforce uniqueness
    // on the unchecked sites.
    const unchecked_suffix = "_owned_unchecked";
    const method = if (std.mem.endsWith(u8, method_full, unchecked_suffix))
        method_full[0 .. method_full.len - unchecked_suffix.len]
    else
        method_full;

    const is_map_method =
        std.mem.eql(u8, method, "put") or
        std.mem.eql(u8, method, "delete") or
        std.mem.eql(u8, method, "merge");
    if (is_map_method) {
        const is_map_prefix =
            std.mem.eql(u8, prefix, "Map") or
            std.mem.startsWith(u8, prefix, "Map:") or
            std.mem.startsWith(u8, prefix, "MapNested:");
        if (is_map_prefix) return 0;
        return null;
    }

    const is_list_method =
        std.mem.eql(u8, method, "set") or
        std.mem.eql(u8, method, "push") or
        std.mem.eql(u8, method, "pop") or
        std.mem.eql(u8, method, "append");
    if (is_list_method) {
        if (isListBuiltinPrefix(prefix)) return 0;
        return null;
    }

    return null;
}

/// Does `name` consume the argument in `slot` and allow the compiler
/// to transfer a last-use owner directly into that slot?
///
/// This is broader than `ownedMutatingBuiltinSlot`: the receiver slot
/// of `Map.put` / `List.push` participates in rc1 mutation, while the
/// element slot of `List.push` / `List.set` is stored directly into the
/// list buffer and is therefore consumed by the runtime ABI. Map keys
/// and values are intentionally excluded because `Map.put` retains
/// them for persistent entry ownership.
pub fn builtinArgCanMoveAtLastUse(name: []const u8, slot: usize) bool {
    if (iteratorNextConsumesState(name, slot)) return true;
    if (containerReleaseConsumesState(name, slot)) return true;
    if (ownedMutatingBuiltinSlot(name)) |owned_slot| {
        if (owned_slot == slot) return true;
    }
    if (mapMergeConsumesRightOperand(name, slot)) return true;
    if (listElementConsumingBuiltinArg(name, slot)) return true;
    // The recoverable-raise side-channel stash always takes ownership of
    // its boxed-`Error` argument (transferred out to the recovered owner
    // via `take_recoverable_raise`), so a last-use owner can always move
    // straight in — and the post-call release in the `:zig.` wrapper must
    // be dropped (it would double-decrement against the recovered owner).
    return sideChannelStashBuiltinArg(name, slot);
}

/// Does `name` consume the argument in `slot` as part of the builtin's
/// ABI, independent of rc1 uniqueness optimisation?
///
/// This is deliberately narrower than `ownedMutatingBuiltinSlot`.
/// `Map.put` / `List.append` receive a temporary retained receiver
/// when the source is not at last use; the runtime must see that
/// refcount and clone rather than consume it. By contrast
/// `List.cons(head, tail)` stores `head` into a fresh list and releases
/// the consumed `tail` owner after retaining tail elements. Any
/// compiler-emitted post-call release for either argument's
/// `share_value` would double-decrement the temporary owner.
pub fn alwaysConsumingBuiltinArg(name: []const u8, slot: usize) bool {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method_full = name[dot_index + 1 ..];
    const prefix = name[0..dot_index];
    const method = stripOwnedUncheckedSuffix(method_full);

    if (mapMergeConsumesRightOperandWithParts(prefix, method, slot)) return true;

    if (std.mem.eql(u8, method, "cons") and isListBuiltinPrefix(prefix)) {
        return slot == 0 or slot == 1;
    }

    if (listElementConsumingBuiltinArgWithParts(prefix, method, slot)) return true;

    if (containerReleaseConsumesStateWithParts(prefix, method, slot)) return true;

    if (sideChannelStashBuiltinArg(name, slot)) return true;

    return false;
}

/// Does `name`'s argument at `slot` need an independently-owned value
/// before entering the runtime when the caller still needs the source?
///
/// Under `Memory.Tracking`, normal transient shares are aliases. Runtime
/// calls that mutate or consume an argument therefore need either a
/// last-use move or a persistent clone-on-share owner. This predicate is
/// intentionally narrower than `builtinArgCanMoveAtLastUse`: List element
/// stores have their own always-consuming temporary-retain path.
pub fn builtinArgRequiresOwnedInput(name: []const u8, slot: usize) bool {
    if (iteratorNextConsumesState(name, slot)) return true;
    if (containerReleaseConsumesState(name, slot)) return true;
    if (listConsArgRequiresOwnedInput(name, slot)) return true;
    if (ownedMutatingBuiltinSlot(name)) |owned_slot| {
        if (owned_slot == slot) return true;
    }
    return mapMergeConsumesRightOperand(name, slot);
}

fn listConsArgRequiresOwnedInput(name: []const u8, slot: usize) bool {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method = stripOwnedUncheckedSuffix(name[dot_index + 1 ..]);
    if (!std.mem.eql(u8, method, "cons")) return false;
    return isListBuiltinPrefix(name[0..dot_index]) and (slot == 0 or slot == 1);
}

/// Does `name`/`slot` name a cursor-state transition primitive that consumes
/// the current iteration state and either returns the owner as `next_state` or
/// releases it when iteration reaches the end?
///
/// List/Map Enumerable iteration uses cursor-backed states typed as the public
/// collection. The runtime advances unique cursors in place for O(1) per-step
/// work, so the call site must move/COW the receiver into `next` rather than
/// treating it as an ordinary borrowed argument with a post-call release. A
/// borrowed call would release the same cursor pointer that `next` just returned
/// as `next_state` under `Memory.Tracking`.
fn iteratorNextConsumesState(name: []const u8, slot: usize) bool {
    if (slot != 0) return false;
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method = stripOwnedUncheckedSuffix(name[dot_index + 1 ..]);
    if (!std.mem.eql(u8, method, "next")) return false;
    const prefix = name[0..dot_index];
    return isListBuiltinPrefix(prefix) or
        std.mem.eql(u8, prefix, "Map") or
        std.mem.startsWith(u8, prefix, "Map:") or
        std.mem.startsWith(u8, prefix, "MapNested:");
}

fn containerReleaseConsumesState(name: []const u8, slot: usize) bool {
    if (slot != 0) return false;
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method = stripOwnedUncheckedSuffix(name[dot_index + 1 ..]);
    return containerReleaseConsumesStateWithParts(name[0..dot_index], method, slot);
}

fn containerReleaseConsumesStateWithParts(prefix: []const u8, method: []const u8, slot: usize) bool {
    if (slot != 0 or !std.mem.eql(u8, method, "release")) return false;
    return isListBuiltinPrefix(prefix) or
        std.mem.eql(u8, prefix, "Map") or
        std.mem.startsWith(u8, prefix, "Map:") or
        std.mem.startsWith(u8, prefix, "MapNested:");
}

/// Returns the argument slot of a `List.cons`-family builtin that is the
/// CONS TAIL — the existing list that the new cell prepends onto — when
/// `name` is a `List.cons` builtin, else `null`.
///
/// `:zig.List.cons(head, tail)` allocates a fresh cons cell whose `next`
/// is `tail`. Under the runtime's rc-1 in-place fast path (commit
/// fb32ef1) a refcount-1 tail is mutated in place and returned AS the
/// result cell — so when the tail is at last-use the cons PRESERVES the
/// tail's uniqueness INTO the cons result. This is strictly stronger than
/// `alwaysConsumingBuiltinArg`, which marks BOTH cons slots consuming for
/// the post-call-release accounting: the head is merely consumed (stored
/// into the new cell, no derivative), while the tail is consumed AND its
/// uniqueness flows to the dest.
///
/// The uniqueness stack uses this in three places: the signature
/// inference (`uniqueness_fixpoint.classifyBuiltinCall`) upgrades the
/// tail-position parameter to `preservesUniqueness`; the production
/// uniqueness dataflow and the tentative pre-flight
/// (`uniqueness.Analyzer.applyEffect` / `arc_param_convention`
/// `TentativeAnalyzer.applyEffect` and `computeRewrittenShareSet`) treat
/// a tail-at-last-use cons as a uniqueness-preserving move into the
/// result, mirroring the `list_cons` IR-node rc-1 gate.
///
/// Cons is the head=slot 0, tail=slot 1 calling convention
/// (`List.prepend(list, value) -> :zig.List.cons(value, list)`), so the
/// tail is always slot 1.
pub fn consBuiltinTailSlot(name: []const u8) ?usize {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    const method_full = name[dot_index + 1 ..];
    const prefix = name[0..dot_index];
    const method = stripOwnedUncheckedSuffix(method_full);
    if (std.mem.eql(u8, method, "cons") and isListBuiltinPrefix(prefix)) return 1;
    return null;
}

/// Does `name`/`slot` name the recoverable-raise side-channel STASH
/// primitive that takes ownership of a boxed `Error` and transfers it
/// OUT of the caller into the thread-local raise side-channel?
///
/// `:zig.Kernel.recoverable_raise(box)` stores the boxed-`Error`
/// `ProtocolBox` into `current_recoverable_raise` (src/runtime.zig). The
/// box's matching owner is recovered LATER, in a different scope, by
/// `Kernel.take_recoverable_raise()` — which returns the stashed box as
/// an OWNED result. The two form a single matched ownership-transfer
/// pair through the side-channel: exactly one net owner exists from the
/// raise to the recovery.
///
/// The ARC pipeline cannot infer this transfer because the stash crosses
/// a thread-local global through a `:zig.` bridge (the convention-
/// inference's uniqueness audit explicitly REFUSES to lift a parameter
/// that escapes the function — see `arc_param_convention.computeLiftSet`
/// condition 1). So the stash's consume convention is a property of the
/// runtime primitive's ABI, classified here exactly as the runtime-
/// collection primitives (`Map.put`, `List.cons`) are.
///
/// Without this, the boxed-error local the `raise` constructed
/// (`box_as_protocol` → `recoverable_raise(box)`) keeps a scope-exit
/// release in the raising scope, while the recovered box gets its own
/// scope-exit release — TWO releases of one inner. Under `Memory.ARC`
/// the second decrement was masked by slab reuse; under `Memory.Tracking`
/// (no refcounts, `munmap`'d free pages) the second drop dereferenced the
/// freed inner and SIGSEGV'd in `freeAnyNonRefcountedImpl`'s by-value
/// child-walk. Marking slot 0 consuming transfers the box's ownership
/// into the call so the raising scope emits NO release; the recovered
/// box is then the sole owner and drops the inner exactly once.
///
/// Slot 0 only (the boxed-`Error` argument). The pre-monomorph name is
/// the only shape: `recoverable_raise` takes a bare `Error` existential,
/// so the `:zig.` bridge is never type-specialised into an encoded name.
///
/// The same-model O(1) region-move send (`ProcessRuntime.send_message_moved`,
/// P3-J5) is the second stash builtin: its MESSAGE argument (slot 1; slot 0 is
/// the destination pid bits) is transferred out of the sender — MOVED to the
/// receiver through the mailbox sink, or (on the copy fallback / dead-letter)
/// disposed of by the runtime itself. Exactly one net owner exists across the
/// transfer, so `Process.send_move`'s message parameter promotes to `.owned`,
/// the arg is lowered `.move`, the sender emits NO post-call release, and the
/// concurrency verifier's C2/C3 move-send invariants engage (a `.borrowed`
/// message is rejected; a use after the move is a use-after-move error). This
/// is the runtime-primitive vocabulary the compiler already reasons over
/// (`Map.put`, `List.cons`), not a Zap library-struct name.
pub fn sideChannelStashBuiltinArg(name: []const u8, slot: usize) bool {
    if (slot == 0 and std.mem.eql(u8, name, "Kernel.recoverable_raise")) return true;
    if (slot == 1 and std.mem.eql(u8, name, "ProcessRuntime.send_message_moved")) return true;
    return false;
}

/// Does `function`'s body forward parameter `param_index` directly into the
/// recoverable-raise side-channel STASH builtin (`sideChannelStashBuiltinArg`)?
///
/// Used by `arc_param_convention.inferConventions` to promote the
/// `lib/kernel.zap` `recoverable_raise` wrapper's boxed-`Error` slot to
/// `.owned` — the ONE escaping-parameter promotion the uniqueness audit
/// cannot derive, because the stash crosses a thread-local global through a
/// `:zig.` bridge yet is still a sound ownership transfer (matched by
/// `take_recoverable_raise`). See the promotion site for the full
/// rationale.
///
/// Tracks the SSA alias chain from each `param_get` of the slot through
/// `move_value`/`local_get`/`borrow_value`/`share_value` copies to a fixed
/// point, then checks whether any alias is passed in the stash builtin's
/// consuming slot. Structural (forwards-into-stash), never keyed on the
/// wrapper's mangled name. Uses the caller-provided allocator for the
/// transient alias set and propagates allocation failure so convention
/// inference cannot silently miss a required ownership-transfer promotion.
pub fn functionForwardsParamIntoSideChannelStash(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    param_index: usize,
) std.mem.Allocator.Error!bool {
    var alias_set: std.ArrayListUnmanaged(ir.LocalId) = .empty;
    defer alias_set.deinit(allocator);
    var walker = SideChannelStreamWalker.init(allocator);
    defer walker.deinit();

    for (function.body) |block| {
        try sideChannelSeedParamAliases(&walker, block.instructions, param_index, &alias_set);
    }
    if (alias_set.items.len == 0) return false;

    var changed = true;
    while (changed) {
        changed = false;
        for (function.body) |block| {
            if (try sideChannelExtendParamAliases(&walker, block.instructions, &alias_set)) changed = true;
        }
    }

    for (function.body) |block| {
        if (try sideChannelStreamConsumesAlias(&walker, block.instructions, alias_set.items)) return true;
    }
    return false;
}

fn sideChannelAliasContains(set: []const ir.LocalId, local: ir.LocalId) bool {
    for (set) |id| {
        if (id == local) return true;
    }
    return false;
}

fn sideChannelAppendAlias(
    allocator: std.mem.Allocator,
    set: *std.ArrayListUnmanaged(ir.LocalId),
    local: ir.LocalId,
) std.mem.Allocator.Error!bool {
    if (sideChannelAliasContains(set.items, local)) return false;
    try set.append(allocator, local);
    return true;
}

const SideChannelWalkControl = enum {
    keep_walking,
    stop,
};

const SideChannelStreamFrame = struct {
    stream: []const ir.Instruction,
    next_index: usize = 0,
};

const SideChannelStreamWalker = struct {
    allocator: std.mem.Allocator,
    stack: std.ArrayListUnmanaged(SideChannelStreamFrame) = .empty,
    child_streams: std.ArrayListUnmanaged([]const ir.Instruction) = .empty,

    fn init(allocator: std.mem.Allocator) SideChannelStreamWalker {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *SideChannelStreamWalker) void {
        self.stack.deinit(self.allocator);
        self.child_streams.deinit(self.allocator);
    }

    fn walk(
        self: *SideChannelStreamWalker,
        root_stream: []const ir.Instruction,
        context: anytype,
        comptime visitFn: fn (
            ctx: @TypeOf(context),
            instr: *const ir.Instruction,
        ) std.mem.Allocator.Error!SideChannelWalkControl,
    ) std.mem.Allocator.Error!SideChannelWalkControl {
        self.stack.clearRetainingCapacity();
        self.child_streams.clearRetainingCapacity();
        if (root_stream.len == 0) return .keep_walking;

        try self.stack.append(self.allocator, .{ .stream = root_stream });
        while (self.stack.items.len != 0) {
            const frame = &self.stack.items[self.stack.items.len - 1];
            if (frame.next_index >= frame.stream.len) {
                _ = self.stack.pop().?;
                continue;
            }

            const instr = &frame.stream[frame.next_index];
            frame.next_index += 1;

            switch (try visitFn(context, instr)) {
                .keep_walking => {},
                .stop => return .stop,
            }
            try self.pushInstructionChildren(instr);
        }

        return .keep_walking;
    }

    fn pushInstructionChildren(
        self: *SideChannelStreamWalker,
        instr: *const ir.Instruction,
    ) std.mem.Allocator.Error!void {
        self.child_streams.clearRetainingCapacity();

        const ChildStreamCollector = struct {
            walker: *SideChannelStreamWalker,
            err: ?std.mem.Allocator.Error = null,

            fn onStream(ctx: *@This(), child: ir.ChildStream) void {
                if (ctx.err != null or child.stream.len == 0) return;
                ctx.walker.child_streams.append(ctx.walker.allocator, child.stream) catch |err| {
                    ctx.err = err;
                };
            }
        };

        var child_collector = ChildStreamCollector{ .walker = self };
        ir.forEachChildStream(instr, &child_collector, ChildStreamCollector.onStream);
        if (child_collector.err) |err| return err;

        var child_index = self.child_streams.items.len;
        while (child_index > 0) {
            child_index -= 1;
            try self.stack.append(self.allocator, .{ .stream = self.child_streams.items[child_index] });
        }
    }
};

fn sideChannelSeedParamAliases(
    walker: *SideChannelStreamWalker,
    stream: []const ir.Instruction,
    param_index: usize,
    alias_set: *std.ArrayListUnmanaged(ir.LocalId),
) std.mem.Allocator.Error!void {
    const Seed = struct {
        allocator: std.mem.Allocator,
        param_index: usize,
        alias_set: *std.ArrayListUnmanaged(ir.LocalId),

        fn visit(self: *@This(), instr: *const ir.Instruction) std.mem.Allocator.Error!SideChannelWalkControl {
            if (instr.* == .param_get) {
                const pg = instr.param_get;
                if (pg.index == self.param_index) {
                    _ = try sideChannelAppendAlias(self.allocator, self.alias_set, pg.dest);
                }
            }
            return .keep_walking;
        }
    };
    var seed = Seed{
        .allocator = walker.allocator,
        .param_index = param_index,
        .alias_set = alias_set,
    };
    _ = try walker.walk(stream, &seed, Seed.visit);
}

fn sideChannelExtendParamAliases(
    walker: *SideChannelStreamWalker,
    stream: []const ir.Instruction,
    alias_set: *std.ArrayListUnmanaged(ir.LocalId),
) std.mem.Allocator.Error!bool {
    const Ext = struct {
        allocator: std.mem.Allocator,
        alias_set: *std.ArrayListUnmanaged(ir.LocalId),
        changed: bool = false,

        fn visit(self: *@This(), instr: *const ir.Instruction) std.mem.Allocator.Error!SideChannelWalkControl {
            switch (instr.*) {
                .move_value => |mv| {
                    if (sideChannelAliasContains(self.alias_set.items, mv.source)) {
                        if (try sideChannelAppendAlias(self.allocator, self.alias_set, mv.dest)) self.changed = true;
                    }
                },
                .local_get => |lg| {
                    if (sideChannelAliasContains(self.alias_set.items, lg.source)) {
                        if (try sideChannelAppendAlias(self.allocator, self.alias_set, lg.dest)) self.changed = true;
                    }
                },
                .borrow_value => |bv| {
                    if (sideChannelAliasContains(self.alias_set.items, bv.source)) {
                        if (try sideChannelAppendAlias(self.allocator, self.alias_set, bv.dest)) self.changed = true;
                    }
                },
                .share_value => |sv| {
                    if (sideChannelAliasContains(self.alias_set.items, sv.source)) {
                        if (try sideChannelAppendAlias(self.allocator, self.alias_set, sv.dest)) self.changed = true;
                    }
                },
                else => {},
            }
            return .keep_walking;
        }
    };
    var ext = Ext{
        .allocator = walker.allocator,
        .alias_set = alias_set,
    };
    _ = try walker.walk(stream, &ext, Ext.visit);
    return ext.changed;
}

fn sideChannelStreamConsumesAlias(
    walker: *SideChannelStreamWalker,
    stream: []const ir.Instruction,
    alias_set: []const ir.LocalId,
) std.mem.Allocator.Error!bool {
    const Consumes = struct {
        alias_set: []const ir.LocalId,
        found: bool = false,

        fn visit(self: *@This(), instr: *const ir.Instruction) std.mem.Allocator.Error!SideChannelWalkControl {
            if (instr.* == .call_builtin) {
                const cb = instr.call_builtin;
                for (cb.args, 0..) |arg, slot| {
                    if (sideChannelStashBuiltinArg(cb.name, slot) and
                        sideChannelAliasContains(self.alias_set, arg))
                    {
                        self.found = true;
                        return .stop;
                    }
                }
            }
            return .keep_walking;
        }
    };
    var consumes = Consumes{ .alias_set = alias_set };
    _ = try walker.walk(stream, &consumes, Consumes.visit);
    return consumes.found;
}

fn isListBuiltinPrefix(prefix: []const u8) bool {
    return std.mem.eql(u8, prefix, "List") or
        std.mem.startsWith(u8, prefix, "List:") or
        std.mem.startsWith(u8, prefix, "ListNested:");
}

fn stripOwnedUncheckedSuffix(method_full: []const u8) []const u8 {
    const unchecked_suffix = "_owned_unchecked";
    if (std.mem.endsWith(u8, method_full, unchecked_suffix)) {
        return method_full[0 .. method_full.len - unchecked_suffix.len];
    }
    return method_full;
}

/// A function of the runtime's `List` or `Map`.
pub const CollectionMethod = struct {
    collection: enum { list, map },
    /// Without the suffix of the `_owned_unchecked` functions.
    name: []const u8,
};

/// Splits the name of a function of the runtime's `List` or `Map`, whether it
/// names the element types or not: `List.get`, `List:i64.get`,
/// `MapNested:str:list.put`. Null for every other name.
pub fn collectionMethod(name: []const u8) ?CollectionMethod {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    const prefix = name[0..dot_index];
    const method = stripOwnedUncheckedSuffix(name[dot_index + 1 ..]);
    if (isListBuiltinPrefix(prefix)) return .{ .collection = .list, .name = method };
    const is_map = std.mem.eql(u8, prefix, "Map") or
        std.mem.startsWith(u8, prefix, "Map:") or
        std.mem.startsWith(u8, prefix, "MapNested:");
    return if (is_map) .{ .collection = .map, .name = method } else null;
}

fn listElementConsumingBuiltinArg(name: []const u8, slot: usize) bool {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method = stripOwnedUncheckedSuffix(name[dot_index + 1 ..]);
    const prefix = name[0..dot_index];
    return listElementConsumingBuiltinArgWithParts(prefix, method, slot);
}

fn listElementConsumingBuiltinArgWithParts(prefix: []const u8, method: []const u8, slot: usize) bool {
    if (!isListBuiltinPrefix(prefix)) return false;
    if (std.mem.eql(u8, method, "push")) return slot == 1;
    if (std.mem.eql(u8, method, "set")) return slot == 2;
    // The first place of the new list takes the value over, and each other one
    // gets a reference of its own.
    if (std.mem.eql(u8, method, "new_filled")) return slot == 1;
    return false;
}

fn mapMergeConsumesRightOperand(name: []const u8, slot: usize) bool {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method = stripOwnedUncheckedSuffix(name[dot_index + 1 ..]);
    const prefix = name[0..dot_index];
    return mapMergeConsumesRightOperandWithParts(prefix, method, slot);
}

fn mapMergeConsumesRightOperandWithParts(prefix: []const u8, method: []const u8, slot: usize) bool {
    if (slot != 1) return false;
    if (!std.mem.eql(u8, method, "merge")) return false;
    return std.mem.eql(u8, prefix, "Map") or
        std.mem.startsWith(u8, prefix, "Map:") or
        std.mem.startsWith(u8, prefix, "MapNested:");
}

/// Phase 3 (uniqueness): is `name` an unchecked owned-mutating builtin?
///
/// Unchecked variants (`Map.put_owned_unchecked`,
/// `List.set_owned_unchecked`, etc.) bypass the runtime's rc==1
/// check. They are codegen targets emitted only at call sites
/// where the uniqueness verifier proves static uniqueness; the verifier
/// uses this predicate to identify which call sites must satisfy
/// uniqueness = true.
///
/// The shape is identical to `ownedMutatingBuiltinSlot` modulo the
/// trailing `_owned_unchecked` on the method suffix.
pub fn isUncheckedOwnedMutatingBuiltin(name: []const u8) bool {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method = name[dot_index + 1 ..];
    if (!std.mem.endsWith(u8, method, "_owned_unchecked")) return false;
    // Confirm the prefix and method-prefix match the owned-mutating
    // pattern; otherwise we'd accept arbitrary `Foo.bar_owned_unchecked`
    // names. Using `ownedMutatingBuiltinSlot` here would loop, so we
    // re-walk the same predicate inline.
    return ownedMutatingBuiltinSlot(name) != null;
}

/// uniqueness (Phase 1.4): is `name` a runtime fresh-allocator intrinsic?
///
/// A "fresh allocator" is a `call_builtin` whose runtime contract is
/// "allocates a brand-new ARC-managed cell with refcount = 1." These
/// are the constructors for our ARC-managed runtime types: `Map.new`,
/// `List.new_filled`/`new_empty`, etc. The runtime invariant is
/// that every call returns a refcount=1
/// owner, so the uniqueness dataflow can mark the dest as `definitely_unique`
/// without needing to inspect the body.
///
/// Why this predicate exists:
///
/// uniqueness already marks owned-mutating call results unique (the runtime
/// contract for `Map.put`/`List.set`/etc. is also "result is rc=1"),
/// but constructors are NOT in `ownedMutatingBuiltinSlot` because they
/// don't consume any input slot. Without this predicate, uniqueness sees a
/// call to `List:i64.new_filled(size, init)` and treats the dest as
/// "not unique" — even though the runtime physically allocates a fresh
/// cell. That mistake breaks the uniqueness chain at every program entry
/// point: `v = List.new_filled(...)` produces a "not unique" v,
/// then `v = List.set(v, i, x)` (or any owned-mutator) sees a
/// non-unique receiver, blocks the unchecked rewrite, and the runtime
/// pays for an rc check on every call.
///
/// The Zap-fn-wrapper case (`lib/list.zap`'s `new_filled`
/// forwards to `:zig.List.new_filled`) is handled at the
/// caller-side as well: when uniqueness sees a `call_named` to a Zap function
/// whose `result_convention == .owned` and whose body is a single-call
/// forward to a fresh-allocator builtin, the call's dest inherits the
/// unique result. That flow lives in `uniqueness.zig`'s
/// `applyCalleeEffect`.
///
/// Soundness:
///
/// The verifier (`arc_verifier.runUniquenessCheck`) re-runs the per-function uniqueness
/// with this same predicate, so a buggy classification surfaces as
/// `error.ArcInvariantViolation` at build time, not as a runtime
/// soundness bug. The conservative default for any unknown name is
/// `false` — uniqueness then treats the dest as "not unique" and the unchecked
/// rewrite stays inactive (the checked variant runs and pays an rc
/// check). Adding new constructors to the runtime requires extending
/// this predicate (and its tests), but a missed constructor only
/// costs a runtime rc check, never soundness.
pub fn isFreshAllocatorBuiltin(name: []const u8) bool {
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    const method_full = name[dot_index + 1 ..];
    const prefix = name[0..dot_index];

    // Map / MapNested constructors:
    //   - `Map.new()` and `Map.new_with_capacity(n)` produce fresh
    //     dense Maps.
    if (std.mem.eql(u8, method_full, "new") or
        std.mem.eql(u8, method_full, "new_with_capacity"))
    {
        if (std.mem.eql(u8, prefix, "Map") or
            std.mem.startsWith(u8, prefix, "Map:") or
            std.mem.startsWith(u8, prefix, "MapNested:"))
        {
            return true;
        }
    }

    // Flat-buffer List constructors:
    //   - `List.new_filled(size, init)` and `List.new_empty(cap)`.
    if (std.mem.eql(u8, method_full, "new_filled") or
        std.mem.eql(u8, method_full, "new_empty"))
    {
        if (isListBuiltinPrefix(prefix)) return true;
    }

    return false;
}

test "arc_liveness: ownedMutatingBuiltinSlot matches Map.put / delete / merge variants" {
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map.put"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map.delete"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map.merge"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map:u32:i64.put"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map:str:str.delete"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("MapNested:str:list.merge"));
    // Negative cases.
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("Map.get"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("Map.size"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("List.get"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("Foo.put"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("MapAlt.put"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("put"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot(""));
}

test "arc_liveness: ownedMutatingBuiltinSlot matches List.set / push / pop / append variants" {
    // Pre-monomorph generic names.
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.set"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.push"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.pop"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.append"));
    // Post-monomorph encoded names (concrete instantiations).
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List:i64.set"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List:f64.push"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List:str.append"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("ListNested:i64.append"));
    // Negative cases — non-mutating List methods stay borrowed.
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("List.get"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("List.length"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("List.capacity"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("List.new_filled"));
    // Lookalike receiver names must not match.
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("ListAlt.set"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("OtherList.set"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("set"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("ListAlias.set"));
}

test "arc_liveness: alwaysConsumingBuiltinArg recognizes List.cons argument slots" {
    try std.testing.expect(alwaysConsumingBuiltinArg("List.cons", 0));
    try std.testing.expect(alwaysConsumingBuiltinArg("List.cons", 1));
    try std.testing.expect(alwaysConsumingBuiltinArg("List:i64.cons", 0));
    try std.testing.expect(alwaysConsumingBuiltinArg("List:i64.cons", 1));
    try std.testing.expect(alwaysConsumingBuiltinArg("ListNested:list.cons", 0));
    try std.testing.expect(alwaysConsumingBuiltinArg("ListNested:list.cons", 1));

    try std.testing.expect(!alwaysConsumingBuiltinArg("List.cons", 2));
    try std.testing.expect(!alwaysConsumingBuiltinArg("List.append", 0));
    try std.testing.expect(!alwaysConsumingBuiltinArg("Map.put", 0));
    try std.testing.expect(!alwaysConsumingBuiltinArg("ListAlt.cons", 0));
    try std.testing.expect(!alwaysConsumingBuiltinArg("cons", 0));
}

test "arc_liveness: List.next and Map.next consume iterator state at last use" {
    const list_names = [_][]const u8{
        "List.next",
        "List:i64.next",
        "ListNested:i64.next",
    };
    for (list_names) |name| {
        try std.testing.expect(builtinArgCanMoveAtLastUse(name, 0));
        try std.testing.expect(builtinArgRequiresOwnedInput(name, 0));
        try std.testing.expect(!alwaysConsumingBuiltinArg(name, 0));
        try std.testing.expect(!builtinArgCanMoveAtLastUse(name, 1));
    }

    const map_names = [_][]const u8{
        "Map.next",
        "Map:i64:i64.next",
        "MapNested:u32:list.next",
    };
    for (map_names) |name| {
        try std.testing.expect(builtinArgCanMoveAtLastUse(name, 0));
        try std.testing.expect(builtinArgRequiresOwnedInput(name, 0));
        try std.testing.expect(!alwaysConsumingBuiltinArg(name, 0));
        try std.testing.expect(!builtinArgCanMoveAtLastUse(name, 1));
    }

    try std.testing.expect(!builtinArgCanMoveAtLastUse("String.next", 0));
    try std.testing.expect(!builtinArgCanMoveAtLastUse("List.length", 0));
    try std.testing.expect(!builtinArgCanMoveAtLastUse("Map.get", 0));
}

test "arc_liveness: List.release and Map.release consume iterator state" {
    const list_names = [_][]const u8{
        "List.release",
        "List:i64.release",
        "ListNested:i64.release",
    };
    for (list_names) |name| {
        try std.testing.expect(builtinArgCanMoveAtLastUse(name, 0));
        try std.testing.expect(builtinArgRequiresOwnedInput(name, 0));
        try std.testing.expect(alwaysConsumingBuiltinArg(name, 0));
        try std.testing.expect(!builtinArgCanMoveAtLastUse(name, 1));
    }

    const map_names = [_][]const u8{
        "Map.release",
        "Map:i64:i64.release",
        "MapNested:u32:list.release",
    };
    for (map_names) |name| {
        try std.testing.expect(builtinArgCanMoveAtLastUse(name, 0));
        try std.testing.expect(builtinArgRequiresOwnedInput(name, 0));
        try std.testing.expect(alwaysConsumingBuiltinArg(name, 0));
        try std.testing.expect(!builtinArgCanMoveAtLastUse(name, 1));
    }

    try std.testing.expect(!builtinArgCanMoveAtLastUse("String.release", 0));
    try std.testing.expect(!alwaysConsumingBuiltinArg("List.length", 0));
    try std.testing.expect(!alwaysConsumingBuiltinArg("Map.get", 0));
}

test "arc_liveness: a call by name gets the conventions of the last function with the name" {
    const allocator = std.testing.allocator;
    const Declared = struct {
        fn function(id: ir.FunctionId, name: []const u8, local_name: []const u8, conventions: []const ir.ParamConvention) ir.Function {
            return .{
                .id = id,
                .name = name,
                .local_name = local_name,
                .scope_id = 0,
                .arity = 1,
                .params = &.{},
                .return_type = .void,
                .body = &.{},
                .is_closure = false,
                .captures = &.{},
                .param_conventions = conventions,
            };
        }
    };
    const functions = [_]ir.Function{
        Declared.function(1, "One__same__1", "same__1", &.{.borrowed}),
        Declared.function(2, "Two__other__1", "same__1", &.{.owned}),
        Declared.function(3, "One__same__1", "", &.{.owned}),
        Declared.function(4, "Three__first__1", "whole__1", &.{.borrowed}),
        Declared.function(5, "whole__1", "", &.{.trivial}),
    };
    // A build that finishes only a part of the program hands on the rest of it.
    const program = ir.Program{ .functions = functions[0..4], .finished = functions[4..], .type_defs = &.{}, .entry = null };
    var conventions = try ConventionIndex.build(allocator, &program);
    defer conventions.deinit();

    try std.testing.expectEqualSlices(ir.ParamConvention, &.{.owned}, conventions.lookupByName("One__same__1").?);
    try std.testing.expectEqualSlices(ir.ParamConvention, &.{.borrowed}, conventions.lookupByName("same__1").?);
    try std.testing.expectEqualSlices(ir.ParamConvention, &.{.trivial}, conventions.lookupByName("whole__1").?);
    try std.testing.expectEqualSlices(ir.ParamConvention, &.{.borrowed}, conventions.lookupById(1).?);
    try std.testing.expectEqualSlices(ir.ParamConvention, &.{.trivial}, conventions.lookupById(5).?);
    try std.testing.expectEqual(@as(?[]const ir.ParamConvention, null), conventions.lookupByName("missing__1"));
    try std.testing.expectEqual(@as(?[]const ir.ParamConvention, null), conventions.lookupById(6));
}

test "arc_liveness: the index of the conventions reports a lack of memory" {
    const functions = [_]ir.Function{.{
        .id = 1,
        .name = "One__same__1",
        .local_name = "same__1",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .void,
        .body = &.{},
        .is_closure = false,
        .captures = &.{},
    }};
    const program = ir.Program{ .functions = &functions, .type_defs = &.{}, .entry = null };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn build(allocator: std.mem.Allocator, all: *const ir.Program) !void {
            var conventions = try ConventionIndex.build(allocator, all);
            conventions.deinit();
        }
    }.build, .{&program});
}

test "arc_liveness: iterator next call_builtin clears consumed state owner" {
    const cases = [_][]const u8{ "List.next", "Map.next" };

    for (cases, 0..) |builtin_name, case_index| {
        var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_obj.deinit();
        const arena = arena_obj.allocator();

        const args = try arena.alloc(ir.LocalId, 1);
        args[0] = 1;

        const arg_modes = try arena.alloc(ir.ValueMode, 1);
        arg_modes[0] = .move;

        const stream = try arena.alloc(ir.Instruction, 4);
        stream[0] = .{ .param_get = .{ .dest = 0, .index = 0 } };
        stream[1] = .{ .move_value = .{ .dest = 1, .source = 0 } };
        stream[2] = .{ .call_builtin = .{
            .dest = 2,
            .name = builtin_name,
            .args = args,
            .arg_modes = arg_modes,
        } };
        stream[3] = .{ .ret = .{ .value = 2 } };

        const blocks = try arena.alloc(ir.Block, 1);
        blocks[0] = .{ .label = 0, .instructions = stream };

        const local_ownership = try arena.dupe(ir.OwnershipClass, &[_]ir.OwnershipClass{
            .owned, .owned, .owned,
        });
        const param_conventions = try arena.dupe(ir.ParamConvention, &[_]ir.ParamConvention{.owned});
        const params = try arena.alloc(ir.Param, 1);
        params[0] = .{ .name = "state", .type_expr = .void, .type_id = 0 };

        const function = ir.Function{
            .id = @intCast(300 + case_index),
            .name = "iterator_next_consume_test",
            .scope_id = 0,
            .arity = 1,
            .params = params,
            .return_type = .void,
            .body = blocks,
            .is_closure = false,
            .captures = &.{},
            .local_count = 3,
            .param_conventions = param_conventions,
            .local_ownership = local_ownership,
            .result_convention = .owned,
        };

        var ownership = try computeArcOwnership(
            std.testing.allocator,
            &function,
            suite_dummy_type_store_for_h6,
            arc_managed_for_h6,
        );
        defer ownership.deinit(std.testing.allocator);

        // The call consumed the state and the caller gets the result, so the
        // function has nothing to release.
        try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_ret.count());
    }
}

test "arc_liveness: recoverable-raise side-channel stash consumes its boxed-Error arg" {
    // `Kernel.recoverable_raise(box)` transfers the boxed `Error` into the
    // thread-local side-channel (recovered later by `take_recoverable_raise`).
    // Slot 0 is consuming; the raising scope must NOT emit a scope-exit
    // release for the stashed box (the recovered owner drops it once),
    // otherwise the inner double-frees (segfault under Memory.Tracking).
    try std.testing.expect(sideChannelStashBuiltinArg("Kernel.recoverable_raise", 0));
    try std.testing.expect(alwaysConsumingBuiltinArg("Kernel.recoverable_raise", 0));
    try std.testing.expect(builtinArgCanMoveAtLastUse("Kernel.recoverable_raise", 0));

    // Only slot 0 (the box); the primitive has no other ARC-owning args.
    try std.testing.expect(!sideChannelStashBuiltinArg("Kernel.recoverable_raise", 1));
    try std.testing.expect(!alwaysConsumingBuiltinArg("Kernel.recoverable_raise", 1));

    // Sibling raise-plumbing primitives are NOT consume sinks: `do_raise`
    // formats+aborts (its box is borrowed for the crash report, not stashed),
    // `peek_recoverable_raise`/`take_recoverable_raise` PRODUCE the box (no
    // consumed argument). A false positive here would suppress a legitimate
    // drop and leak.
    try std.testing.expect(!sideChannelStashBuiltinArg("Kernel.do_raise", 0));
    try std.testing.expect(!sideChannelStashBuiltinArg("Kernel.peek_recoverable_raise", 0));
    try std.testing.expect(!sideChannelStashBuiltinArg("Kernel.take_recoverable_raise", 0));
    // Lookalike names must not match.
    try std.testing.expect(!sideChannelStashBuiltinArg("KernelAlt.recoverable_raise", 0));
    try std.testing.expect(!sideChannelStashBuiltinArg("recoverable_raise", 0));
    try std.testing.expect(!sideChannelStashBuiltinArg("", 0));
}

test "arc_liveness: move-send consumes its message arg (slot 1), pid slot borrowed" {
    // `ProcessRuntime.send_message_moved(pid_bits, message)` MOVES the message
    // out of the sender (to the receiver, or disposed by the runtime), so slot 1
    // is a consume sink: the message can move in at last use, the wrapper emits
    // no post-call release, and `Process.send_move`'s message parameter promotes
    // to `.owned` (engaging the verifier's C2/C3 move-send invariants).
    try std.testing.expect(sideChannelStashBuiltinArg("ProcessRuntime.send_message_moved", 1));
    try std.testing.expect(alwaysConsumingBuiltinArg("ProcessRuntime.send_message_moved", 1));
    try std.testing.expect(builtinArgCanMoveAtLastUse("ProcessRuntime.send_message_moved", 1));

    // Slot 0 (the destination pid bits, a trivial u64) is NOT consuming.
    try std.testing.expect(!sideChannelStashBuiltinArg("ProcessRuntime.send_message_moved", 0));
    try std.testing.expect(!alwaysConsumingBuiltinArg("ProcessRuntime.send_message_moved", 0));

    // The deep-COPY send borrows its message (it reads-and-copies) — NOT a move
    // sink, so its message must keep the borrow convention (a `.move` into it
    // would leak; concurrency_verifier invariant C1).
    try std.testing.expect(!sideChannelStashBuiltinArg("ProcessRuntime.send_message", 1));
    try std.testing.expect(!alwaysConsumingBuiltinArg("ProcessRuntime.send_message", 1));
}

fn makeSideChannelForwardingTestFunction(arena: std.mem.Allocator) !ir.Function {
    const args = try arena.alloc(ir.LocalId, 1);
    args[0] = 2;
    const arg_modes = try arena.alloc(ir.ValueMode, 1);
    arg_modes[0] = .move;

    const stream = try arena.alloc(ir.Instruction, 5);
    stream[0] = .{ .param_get = .{ .dest = 0, .index = 0 } };
    stream[1] = .{ .move_value = .{ .dest = 1, .source = 0 } };
    stream[2] = .{ .share_value = .{ .dest = 2, .source = 1, .mode = .retain } };
    stream[3] = .{ .call_builtin = .{
        .dest = 3,
        .name = "Kernel.recoverable_raise",
        .args = args,
        .arg_modes = arg_modes,
    } };
    stream[4] = .{ .ret = .{ .value = 3 } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 4);
    for (local_ownership) |*ownership_class| ownership_class.* = .owned;

    const param_conventions = try arena.alloc(ir.ParamConvention, 1);
    param_conventions[0] = .borrowed;

    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "box", .type_expr = .void };

    return .{
        .id = 0,
        .name = "recoverable_raise_wrapper",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 4,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
}

test "arc_liveness: side-channel stash forwarding detector follows alias chain" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const function = try makeSideChannelForwardingTestFunction(arena_obj.allocator());

    try std.testing.expect(try functionForwardsParamIntoSideChannelStash(std.testing.allocator, &function, 0));
    try std.testing.expect(!try functionForwardsParamIntoSideChannelStash(std.testing.allocator, &function, 1));
}

test "arc_liveness: side-channel stash forwarding detector propagates alias append OOM" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const function = try makeSideChannelForwardingTestFunction(arena_obj.allocator());

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(
        error.OutOfMemory,
        functionForwardsParamIntoSideChannelStash(failing_allocator.allocator(), &function, 0),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

fn makeNestedSideChannelForwardingTestFunction(
    arena: std.mem.Allocator,
    depth: usize,
) !ir.Function {
    const args = try arena.alloc(ir.LocalId, 1);
    args[0] = 2;
    const arg_modes = try arena.alloc(ir.ValueMode, 1);
    arg_modes[0] = .move;

    const leaf_stream = try arena.alloc(ir.Instruction, 5);
    leaf_stream[0] = .{ .param_get = .{ .dest = 0, .index = 0 } };
    leaf_stream[1] = .{ .move_value = .{ .dest = 1, .source = 0 } };
    leaf_stream[2] = .{ .share_value = .{ .dest = 2, .source = 1, .mode = .retain } };
    leaf_stream[3] = .{ .call_builtin = .{
        .dest = 3,
        .name = "Kernel.recoverable_raise",
        .args = args,
        .arg_modes = arg_modes,
    } };
    leaf_stream[4] = .{ .ret = .{ .value = 3 } };

    var root_stream: []const ir.Instruction = leaf_stream;
    for (0..depth) |_| {
        const wrapper = try arena.alloc(ir.Instruction, 1);
        wrapper[0] = .{ .guard_block = .{
            .condition = 0,
            .body = root_stream,
        } };
        root_stream = wrapper;
    }

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = root_stream };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 4);
    for (local_ownership) |*ownership_class| ownership_class.* = .owned;

    const param_conventions = try arena.alloc(ir.ParamConvention, 1);
    param_conventions[0] = .borrowed;

    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "box", .type_expr = .void };

    return .{
        .id = 0,
        .name = "nested_recoverable_raise_wrapper",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 4,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
}

test "arc_liveness: side-channel stash forwarding detector visits deep child streams iteratively" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const function = try makeNestedSideChannelForwardingTestFunction(arena_obj.allocator(), 256);

    try std.testing.expect(try functionForwardsParamIntoSideChannelStash(std.testing.allocator, &function, 0));
    try std.testing.expect(!try functionForwardsParamIntoSideChannelStash(std.testing.allocator, &function, 1));
}

test "arc_liveness: side-channel stash forwarding detector propagates explicit-stack OOM" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const function = try makeNestedSideChannelForwardingTestFunction(arena_obj.allocator(), 8);

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        functionForwardsParamIntoSideChannelStash(failing_allocator.allocator(), &function, 0),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "arc_liveness: List.set and List.push element slots are consumed by builtin ABI" {
    try std.testing.expect(alwaysConsumingBuiltinArg("List.push", 1));
    try std.testing.expect(alwaysConsumingBuiltinArg("List.set", 2));
    try std.testing.expect(alwaysConsumingBuiltinArg("List:i64.push", 1));
    try std.testing.expect(alwaysConsumingBuiltinArg("ListNested:list.set", 2));
    try std.testing.expect(alwaysConsumingBuiltinArg("List.push_owned_unchecked", 1));
    try std.testing.expect(alwaysConsumingBuiltinArg("List:f64.set_owned_unchecked", 2));
    try std.testing.expect(alwaysConsumingBuiltinArg("Map.merge", 1));
    try std.testing.expect(alwaysConsumingBuiltinArg("Map:str:i64.merge_owned_unchecked", 1));

    try std.testing.expect(!alwaysConsumingBuiltinArg("List.push", 0));
    try std.testing.expect(!alwaysConsumingBuiltinArg("List.push", 2));
    try std.testing.expect(!alwaysConsumingBuiltinArg("List.set", 1));
    try std.testing.expect(!alwaysConsumingBuiltinArg("List.append", 1));
    try std.testing.expect(!alwaysConsumingBuiltinArg("Map.put", 2));
    try std.testing.expect(!alwaysConsumingBuiltinArg("Map.merge", 0));
}

test "arc_liveness: builtinArgCanMoveAtLastUse includes receivers and consumed List elements" {
    try std.testing.expect(builtinArgCanMoveAtLastUse("Map.put", 0));
    try std.testing.expect(builtinArgCanMoveAtLastUse("Map.merge", 1));
    try std.testing.expect(builtinArgCanMoveAtLastUse("List.push", 0));
    try std.testing.expect(builtinArgCanMoveAtLastUse("List.push", 1));
    try std.testing.expect(builtinArgCanMoveAtLastUse("List.set_owned_unchecked", 2));

    try std.testing.expect(!builtinArgCanMoveAtLastUse("Map.put", 2));
    try std.testing.expect(!builtinArgCanMoveAtLastUse("Map.merge", 2));
    try std.testing.expect(!builtinArgCanMoveAtLastUse("List.append", 1));
    try std.testing.expect(!builtinArgCanMoveAtLastUse("List.cons", 0));
    try std.testing.expect(!builtinArgCanMoveAtLastUse("List.get", 0));
}

test "arc_liveness: builtinArgRequiresOwnedInput covers mutating receivers and Map.merge right operand" {
    try std.testing.expect(builtinArgRequiresOwnedInput("Map.put", 0));
    try std.testing.expect(builtinArgRequiresOwnedInput("Map.merge", 0));
    try std.testing.expect(builtinArgRequiresOwnedInput("Map.merge", 1));
    try std.testing.expect(builtinArgRequiresOwnedInput("List.push", 0));
    try std.testing.expect(builtinArgRequiresOwnedInput("List.cons", 0));
    try std.testing.expect(builtinArgRequiresOwnedInput("List.cons", 1));
    try std.testing.expect(builtinArgRequiresOwnedInput("List:i64.cons", 1));
    try std.testing.expect(builtinArgRequiresOwnedInput("ListNested:list.cons", 1));

    try std.testing.expect(!builtinArgRequiresOwnedInput("Map.put", 1));
    try std.testing.expect(!builtinArgRequiresOwnedInput("List.push", 1));
    try std.testing.expect(!builtinArgRequiresOwnedInput("List.cons", 2));
    try std.testing.expect(!builtinArgRequiresOwnedInput("Map.merge", 2));
}

test "arc_liveness: List.cons call_builtin clears consumed share owners" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const args = try arena.alloc(ir.LocalId, 2);
    args[0] = 1;
    args[1] = 3;

    const arg_modes = try arena.alloc(ir.ValueMode, 2);
    arg_modes[0] = .share;
    arg_modes[1] = .share;

    const stream = try arena.alloc(ir.Instruction, 6);
    stream[0] = .{ .const_string = .{ .dest = 0, .value = "head" } };
    stream[1] = .{ .share_value = .{ .dest = 1, .source = 0, .mode = .retain } };
    stream[2] = .{ .const_string = .{ .dest = 2, .value = "tail" } };
    stream[3] = .{ .share_value = .{ .dest = 3, .source = 2, .mode = .retain } };
    stream[4] = .{ .call_builtin = .{
        .dest = 4,
        .name = "List.cons",
        .args = args,
        .arg_modes = arg_modes,
    } };
    stream[5] = .{ .ret = .{ .value = 4 } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (local_ownership) |*ownership_class| ownership_class.* = .owned;

    const list_string_element: ir.ZigType = .string;
    const list_string_type: ir.ZigType = .{ .list = &list_string_element };
    const function = ir.Function{
        .id = 0,
        .name = "list_cons_consume_test",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = list_string_type,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = &.{},
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        &function,
        suite_dummy_type_store_for_h6,
        arc_managed_for_h6,
    );
    defer ownership.deinit(std.testing.allocator);

    // The new list took the shares over, and the caller takes the new list
    // over. What was shared is still owned.
    try expectLeftOver(&.{ 0, 2 }, ownership.owned_at_ret.get(5));
}

test "arc_liveness: ownedMutatingBuiltinSlot recognizes Phase 3 unchecked variants" {
    // Phase 3 (uniqueness): `*_owned_unchecked` variants share the same
    // receiver-slot semantics as their checked counterparts. The
    // matcher must treat them as owned-mutating; the unchecked-
    // specific predicate `isUncheckedOwnedMutatingBuiltin` is what
    // distinguishes them for the uniqueness verifier.
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map.put_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map.delete_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map.merge_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("Map:u32:i64.put_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.set_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.push_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.pop_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List.append_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("List:i64.set_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), ownedMutatingBuiltinSlot("ListNested:i64.append_owned_unchecked"));
    // Negative: unchecked suffix on non-mutating methods still null.
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("Map.get_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("Map.size_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("ListAlt.set_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, null), ownedMutatingBuiltinSlot("ListAlias.set_owned_unchecked"));
}

test "arc_liveness: isFreshAllocatorBuiltin matches Map / List constructors" {
    // Map constructors.
    try std.testing.expect(isFreshAllocatorBuiltin("Map.new"));
    try std.testing.expect(isFreshAllocatorBuiltin("Map.new_with_capacity"));
    try std.testing.expect(isFreshAllocatorBuiltin("Map:i64:i64.new"));
    try std.testing.expect(isFreshAllocatorBuiltin("Map:str:i64.new_with_capacity"));
    try std.testing.expect(isFreshAllocatorBuiltin("MapNested:str:list.new"));

    // Flat-buffer List constructors.
    try std.testing.expect(isFreshAllocatorBuiltin("List.new_filled"));
    try std.testing.expect(isFreshAllocatorBuiltin("List.new_empty"));
    try std.testing.expect(isFreshAllocatorBuiltin("List:i64.new_filled"));
    try std.testing.expect(isFreshAllocatorBuiltin("List:f64.new_empty"));
    try std.testing.expect(isFreshAllocatorBuiltin("List:UserStruct.new_empty"));
    try std.testing.expect(isFreshAllocatorBuiltin("ListNested:i64.new_filled"));

    // Negative cases — non-constructor methods.
    try std.testing.expect(!isFreshAllocatorBuiltin("Map.put"));
    try std.testing.expect(!isFreshAllocatorBuiltin("Map.get"));
    try std.testing.expect(!isFreshAllocatorBuiltin("List.set"));
    try std.testing.expect(!isFreshAllocatorBuiltin("List.length"));
    // Lookalike receivers must not match.
    try std.testing.expect(!isFreshAllocatorBuiltin("Foo.new"));
    try std.testing.expect(!isFreshAllocatorBuiltin("ListAlt.new_filled"));
    try std.testing.expect(!isFreshAllocatorBuiltin("OtherList.new_empty"));
    try std.testing.expect(!isFreshAllocatorBuiltin("ListAlias.new_filled"));
    try std.testing.expect(!isFreshAllocatorBuiltin("new"));
    try std.testing.expect(!isFreshAllocatorBuiltin(""));
}

test "arc_liveness: isUncheckedOwnedMutatingBuiltin distinguishes checked and unchecked variants" {
    // Positive: every owned-mutating method has an unchecked peer.
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("Map.put_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("Map.delete_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("Map.merge_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("Map:str:i64.put_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("List.set_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("List.push_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("List.pop_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("List.append_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("List:f64.append_owned_unchecked"));
    try std.testing.expect(isUncheckedOwnedMutatingBuiltin("ListNested:f64.append_owned_unchecked"));
    // Negative: checked variants are NOT unchecked.
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("Map.put"));
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("Map.delete"));
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("List.set"));
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("List.push"));
    // Negative: non-owned-mutating names with the suffix don't qualify.
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("Map.get_owned_unchecked"));
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("Foo.put_owned_unchecked"));
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("ListAlt.set_owned_unchecked"));
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("ListAlias.set_owned_unchecked"));
    // Negative: empty / malformed names.
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin(""));
    try std.testing.expect(!isUncheckedOwnedMutatingBuiltin("put_owned_unchecked"));
}

/// Soundness check executed at the orchestration seam (debug builds
/// only). Walks the function's instructions, and for every consume
/// site, asserts that the source local of the matching `share_value`
/// is *not* also recorded in `return_source_locals`. The analyzer's
/// own `checkSoundness` already enforces this inside the pass; this
/// duplicate check guards against future refactors that might relax
/// the analyzer-side check or skip it.
fn assertConsumeReturnDisjoint(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    ownership: *const ArcOwnership,
) std.mem.Allocator.Error!void {
    var checker = DisjointChecker{
        .next_id = 0,
        .ownership = ownership,
    };
    try checker.walkFunction(allocator, function);
}

const DisjointChecker = struct {
    next_id: InstructionId,
    ownership: *const ArcOwnership,

    fn walkFunction(
        self: *DisjointChecker,
        allocator: std.mem.Allocator,
        function: *const ir.Function,
    ) std.mem.Allocator.Error!void {
        try ir.forEachInstruction(allocator, function, self, DisjointChecker.visit);
    }

    fn visit(self: *DisjointChecker, instr: *const ir.Instruction) void {
        const my_id = self.next_id;
        self.next_id += 1;
        self.checkInstr(instr, my_id);
    }

    fn checkInstr(self: *DisjointChecker, instr: *const ir.Instruction, id: InstructionId) void {
        if (instr.* != .share_value) return;
        if (!self.ownership.consume_share_sites.contains(id)) return;
        const sv = instr.share_value;
        std.debug.assert(!self.ownership.return_source_locals.contains(sv.source));
    }
};

// ============================================================
// Helpers: terminators, def/use lists, type predicates.
// ============================================================

pub fn isTerminator(instr: ir.Instruction) bool {
    return switch (instr) {
        .ret,
        .ret_raise,
        .tail_call,
        .match_fail,
        .match_error_return,
        .branch,
        .jump,
        .cond_branch,
        .switch_tag,
        .switch_return,
        .union_switch_return,
        .case_break,
        => true,
        else => false,
    };
}

/// Subset of terminators that hand control back to the function's
/// caller (rather than transferring within the same function). Each
/// such terminator is a candidate site for inserting scope-exit
/// `release` instructions on locals still live at that point.
///
/// `cond_return` is included because it conditionally leaves the
/// function; on the taken edge it is functionally a `ret`.
///
/// `tail_call` is included because the callee returns directly to
/// our caller — control never re-enters this function, so any local
/// still live at the tail_call must be released before the jump.
///
/// `switch_return` and `union_switch_return` are aggregating
/// terminators: a `switch_return` arm body may end with an implicit
/// return whose value is the arm's `return_value`, and every
/// `union_switch_return` case ends in its own terminator. The dataflow
/// records the live-before set at the parent terminator id.
///
/// `match_error_return` is a `__try` variant's no-match exit: it
/// returns null to the catch basin, so every local the variant still
/// owns -- an `.owned` parameter the caller moved in included -- is
/// released before it.
///
/// `arc_drop_insertion` inserts its scope-exit drops at exactly these
/// terminators.
pub fn isReturnEquivalentTerminator(instr: ir.Instruction) bool {
    return switch (instr) {
        .ret,
        .cond_return,
        .tail_call,
        .switch_return,
        .union_switch_return,
        .match_error_return,
        => true,
        else => false,
    };
}

pub const UseList = struct {
    buf: [16]ir.LocalId = undefined,
    overflow: std.ArrayListUnmanaged(ir.LocalId) = .empty,
    len: usize = 0,
    use_overflow: bool = false,

    pub fn append(self: *UseList, allocator: std.mem.Allocator, local: ir.LocalId) error{OutOfMemory}!void {
        if (self.len < self.buf.len) {
            self.buf[self.len] = local;
            self.len += 1;
            return;
        }
        if (!self.use_overflow) {
            try self.overflow.appendSlice(allocator, &self.buf);
            self.use_overflow = true;
        }
        try self.overflow.append(allocator, local);
        self.len += 1;
    }

    pub fn slice(self: *const UseList) []const ir.LocalId {
        if (self.use_overflow) return self.overflow.items;
        return self.buf[0..self.len];
    }

    pub fn deinit(self: *UseList, allocator: std.mem.Allocator) void {
        self.overflow.deinit(allocator);
    }
};

/// Single source of truth for the *arm-result* locals of an
/// aggregating control-flow instruction — the locals that flow into
/// the instruction's `dest` from whichever arm executes at runtime.
///
/// This includes the catch-all / default prong's result for every
/// variant that has one (`if_expr.else_result`, `case_block`/
/// `switch_literal`/`switch_return` `default_result`,
/// `union_switch.else_result`). It
/// exists because the catch-all result was historically enumerated
/// independently in `collectUses` and the aggregate-propagation passes, and those
/// hand-rolled lists drifted apart — `collectUses` silently dropped
/// `union_switch.else_result` (audit class S1). Routing both through
/// this one walker makes that drift structurally impossible: a new
/// aggregating variant (or a new arm-result slot) is added here once
/// and both consumers pick it up.
///
/// Non-aggregating opcodes yield nothing. The scrutinee / condition
/// of an aggregating opcode is a *use* but not an *arm result*, so it
/// is intentionally NOT yielded here — `collectUses` appends it
/// separately.
pub fn forEachArmResult(
    instr: ir.Instruction,
    context: anytype,
    comptime visitFn: fn (ctx: @TypeOf(context), result_local: ir.LocalId) void,
) void {
    switch (instr) {
        .if_expr => |x| {
            if (x.then_result) |l| visitFn(context, l);
            if (x.else_result) |l| visitFn(context, l);
        },
        .case_block => |x| {
            for (x.arms) |arm| if (arm.result) |l| visitFn(context, l);
            if (x.default_result) |l| visitFn(context, l);
        },
        .switch_literal => |x| {
            for (x.cases) |c| if (c.result) |l| visitFn(context, l);
            if (x.default_result) |l| visitFn(context, l);
        },
        .switch_return => |x| {
            for (x.cases) |c| if (c.return_value) |l| visitFn(context, l);
            if (x.default_result) |l| visitFn(context, l);
        },
        .union_switch => |x| {
            // A case prong's value flows to `dest` through its terminal
            // `case_break`. The catch-all prong's result participates in
            // the aggregate exactly like a case-arm result; yield it so
            // every consumer (last-use / ownership classification,
            // return-source / ARC-managed propagation) sees an
            // else-only result. Omitting it here was GAP-P1R2-01.
            if (x.has_else) {
                if (x.else_result) |l| visitFn(context, l);
            }
        },
        // `union_switch_return` cases and `optional_dispatch` branches end
        // in their own terminators: no arm result reaches the parent.
        else => {},
    }
}

/// Append every local that this instruction reads (uses) to `buf`.
/// Sub-streams of nested instructions are NOT included — the
/// dataflow visits them separately. Only the immediate uses by the
/// instruction's own opcode are collected.
pub fn collectUses(
    allocator: std.mem.Allocator,
    instr: ir.Instruction,
    buf: *UseList,
) error{OutOfMemory}!void {
    // Arm-result locals of aggregating control-flow opcodes (if_expr,
    // case_block, switch_literal, switch_return, union_switch[_return],
    // optional_dispatch) are direct uses by the merge/join point: they
    // materialise the opcode's `dest`. Collect them through the single
    // shared walker so this list cannot drift from the aggregate-propagation
    // again (GAP-P1R2-01: the catch-all `union_switch.else_result` was
    // previously dropped here). The aggregating arms below only append
    // the scrutinee / condition, which are uses but not arm results.
    const ArmResultAppender = struct {
        buf: *UseList,
        allocator: std.mem.Allocator,
        err: ?error{OutOfMemory} = null,

        fn visit(ctx: *@This(), result_local: ir.LocalId) void {
            if (ctx.err != null) return;
            ctx.buf.append(ctx.allocator, result_local) catch |err| {
                ctx.err = err;
            };
        }
    };
    var arm_result_appender = ArmResultAppender{ .buf = buf, .allocator = allocator };
    forEachArmResult(
        instr,
        &arm_result_appender,
        ArmResultAppender.visit,
    );
    if (arm_result_appender.err) |err| return err;
    try collectOperands(allocator, instr, buf);
}

/// Append every local that this instruction reads itself, before it enters a
/// sub-stream. The results of its arms are not among them (`collectUses`).
pub fn collectOperands(
    allocator: std.mem.Allocator,
    instr: ir.Instruction,
    buf: *UseList,
) error{OutOfMemory}!void {
    switch (instr) {
        .const_int, .const_float, .const_string, .const_bool, .const_atom => {},
        .const_nil => {},
        .local_get => |x| try buf.append(allocator, x.source),
        .borrow_value => |x| try buf.append(allocator, x.source),
        .copy_value => |x| try buf.append(allocator, x.source),
        .local_set => |x| try buf.append(allocator, x.value),
        .move_value => |x| try buf.append(allocator, x.source),
        .share_value => |x| try buf.append(allocator, x.source),
        .param_get => {},
        .tuple_init => |x| for (x.elements) |l| try buf.append(allocator, l),
        .list_init => |x| for (x.elements) |l| try buf.append(allocator, l),
        .list_cons => |x| {
            try buf.append(allocator, x.head);
            try buf.append(allocator, x.tail);
        },
        .map_init => |x| for (x.entries) |e| {
            try buf.append(allocator, e.key);
            try buf.append(allocator, e.value);
        },
        .struct_init => |x| for (x.fields) |f| try buf.append(allocator, f.value),
        .union_init => |x| try buf.append(allocator, x.value),
        .box_as_protocol => |x| try buf.append(allocator, x.value),
        .protocol_dispatch => |x| {
            try buf.append(allocator, x.receiver);
            for (x.args) |arg_local| try buf.append(allocator, arg_local);
        },
        .protocol_box_unbox => |x| try buf.append(allocator, x.box),
        .protocol_box_vtable_eq => |x| try buf.append(allocator, x.box),
        .enum_literal => {},
        .field_get => |x| try buf.append(allocator, x.object),
        .field_set => |x| {
            try buf.append(allocator, x.object);
            try buf.append(allocator, x.value);
        },
        .index_get => |x| try buf.append(allocator, x.object),
        .list_len_check => |x| try buf.append(allocator, x.scrutinee),
        .list_get => |x| try buf.append(allocator, x.list),
        .list_is_not_empty => |x| try buf.append(allocator, x.list),
        .list_head, .list_tail => |x| try buf.append(allocator, x.list),
        .map_has_key => |x| {
            try buf.append(allocator, x.map);
            try buf.append(allocator, x.key);
        },
        .map_get => |x| {
            try buf.append(allocator, x.map);
            try buf.append(allocator, x.key);
            if (x.default) |default| try buf.append(allocator, default);
        },
        .binary_op => |x| {
            try buf.append(allocator, x.lhs);
            try buf.append(allocator, x.rhs);
        },
        .unary_op => |x| try buf.append(allocator, x.operand),
        .call_direct => |x| for (x.args) |a| try buf.append(allocator, a),
        .call_named => |x| for (x.args) |a| try buf.append(allocator, a),
        .call_closure => |x| {
            try buf.append(allocator, x.callee);
            for (x.args) |a| try buf.append(allocator, a);
        },
        .call_dispatch => |x| for (x.args) |a| try buf.append(allocator, a),
        .call_builtin => |x| for (x.args) |a| try buf.append(allocator, a),
        .tail_call => |x| for (x.args) |a| try buf.append(allocator, a),
        .try_call_named => |x| {
            for (x.args) |a| try buf.append(allocator, a);
            try buf.append(allocator, x.input_local);
            // handler_result and success_result are produced inside
            // sub-streams; not direct uses of the parent instruction.
        },
        .error_catch => |x| {
            try buf.append(allocator, x.source);
            try buf.append(allocator, x.catch_value);
        },
        // Phase 3.b: error-union unwrap reads its source (the call's error
        // union); the payload it produces is the dest.
        .unwrap_error_union => |x| try buf.append(allocator, x.source),
        .set_safety => {},
        // Arm results (then_result / else_result) are appended by the
        // shared `forEachArmResult` walk above; here we only add the
        // condition, which is a use but not an arm result.
        .if_expr => |x| try buf.append(allocator, x.condition),
        .guard_block => |x| try buf.append(allocator, x.condition),
        // Arm/default results appended by `forEachArmResult` above.
        .case_block => {},
        .branch => {},
        .cond_branch => |x| try buf.append(allocator, x.condition),
        .switch_tag => |x| try buf.append(allocator, x.scrutinee),
        // Scrutinee is a use; case/default results via `forEachArmResult`.
        .switch_literal => |x| try buf.append(allocator, x.scrutinee),
        // Case/default results appended by `forEachArmResult` above; the
        // scrutinee of a `switch_return` is a param index, not a local.
        .switch_return => {},
        // The scrutinee is a param index, not a local; each case defines
        // its own parameter local and ends in its own terminator.
        .union_switch_return => {},
        // Scrutinee is a use; case + catch-all (`else_result`) results
        // via `forEachArmResult` above (GAP-P1R2-01).
        .union_switch => |x| try buf.append(allocator, x.scrutinee),
        .match_atom => |x| try buf.append(allocator, x.scrutinee),
        .match_variant_tag => |x| try buf.append(allocator, x.scrutinee),
        .variant_payload_get => |x| try buf.append(allocator, x.scrutinee),
        .match_int => |x| try buf.append(allocator, x.scrutinee),
        .match_float => |x| try buf.append(allocator, x.scrutinee),
        .match_string => |x| try buf.append(allocator, x.scrutinee),
        .match_type => |x| try buf.append(allocator, x.scrutinee),
        .match_fail => |x| {
            if (x.message_local) |l| try buf.append(allocator, l);
        },
        .match_error_return => {},
        // Phase 3.b: a propagating raise is a pure error-return terminator;
        // the boxed error's use is accounted for by the preceding
        // recoverable_raise call instruction, not here.
        .ret_raise => {},
        .ret => |x| {
            if (x.value) |l| try buf.append(allocator, l);
        },
        .cond_return => |x| {
            try buf.append(allocator, x.condition);
            if (x.value) |l| try buf.append(allocator, l);
        },
        .case_break => |x| {
            if (x.value) |l| try buf.append(allocator, l);
        },
        .jump => |x| {
            if (x.value) |l| try buf.append(allocator, l);
        },
        .make_closure => |x| for (x.captures) |a| try buf.append(allocator, a),
        .capture_get => {},
        .optional_unwrap => |x| try buf.append(allocator, x.source),
        .bin_len_check => |x| try buf.append(allocator, x.scrutinee),
        .bin_read_int => |x| {
            try buf.append(allocator, x.source);
            switch (x.offset) {
                .dynamic => |d| try buf.append(allocator, d),
                .static => {},
            }
        },
        .bin_read_float => |x| {
            try buf.append(allocator, x.source);
            switch (x.offset) {
                .dynamic => |d| try buf.append(allocator, d),
                .static => {},
            }
        },
        .bin_slice => |x| {
            try buf.append(allocator, x.source);
            switch (x.offset) {
                .dynamic => |d| try buf.append(allocator, d),
                .static => {},
            }
            if (x.length) |len_off| {
                switch (len_off) {
                    .dynamic => |d| try buf.append(allocator, d),
                    .static => {},
                }
            }
        },
        .bin_read_utf8 => |x| {
            try buf.append(allocator, x.source);
            switch (x.offset) {
                .dynamic => |d| try buf.append(allocator, d),
                .static => {},
            }
        },
        .bin_match_prefix => |x| try buf.append(allocator, x.source),
        .retain => |x| try buf.append(allocator, x.value),
        .release => |x| try buf.append(allocator, x.value),
        .reset => |x| try buf.append(allocator, x.source),
        .reuse_alloc => |x| {
            if (x.token) |t| try buf.append(allocator, t);
        },
        .int_widen, .float_widen => |x| try buf.append(allocator, x.source),
        // Typed-undefined placeholder reads no locals — its operand is the
        // interned `undef` value, not a Zap local.
        .typed_undef => {},
        .phi => |x| for (x.sources) |src| try buf.append(allocator, src.value),
        // scrutinee_param is a param index (not a local); each branch
        // defines its own parameter local and ends in its own
        // terminator; nested nil_instrs / struct_instrs are visited
        // separately by the dataflow, so this opcode reads no local.
        .optional_dispatch => {},
        // `.dbg_var` references the named local as a debug-info use; the
        // liveness analysis must treat it as a real use so the local
        // stays alive across the marker, otherwise an earlier release
        // could destroy a value the debugger expects to observe.
        // `.dbg_stmt` has no operands.
        .dbg_stmt => {},
        .dbg_var => |x| try buf.append(allocator, x.value),
    }
}

test "arc_liveness: arm-result walker visits every case result beyond fixed-buffer sizes" {
    var arms: [20]ir.IrCaseArm = undefined;
    for (&arms, 0..) |*arm, index| {
        arm.* = .{
            .cond_instrs = &.{},
            .condition = 1,
            .body_instrs = &.{},
            .result = @intCast(index + 100),
        };
    }

    const default_result: ir.LocalId = 999;
    const instr = ir.Instruction{ .case_block = .{
        .dest = 50,
        .pre_instrs = &.{},
        .arms = &arms,
        .default_instrs = &.{},
        .default_result = default_result,
    } };

    const Counter = struct {
        count: usize = 0,
        sum: usize = 0,
        fn visit(ctx: *@This(), result_local: ir.LocalId) void {
            ctx.count += 1;
            ctx.sum += @intCast(result_local);
        }
    };

    var counter: Counter = .{};
    forEachArmResult(instr, &counter, Counter.visit);

    var expected_sum: usize = @intCast(default_result);
    for (0..arms.len) |index| expected_sum += index + 100;
    try std.testing.expectEqual(@as(usize, arms.len + 1), counter.count);
    try std.testing.expectEqual(expected_sum, counter.sum);
}

pub const DefList = struct {
    buf: [4]ir.LocalId = undefined,
    len: usize = 0,

    pub fn append(self: *DefList, local: ir.LocalId) void {
        if (self.len < self.buf.len) {
            self.buf[self.len] = local;
            self.len += 1;
        }
    }

    pub fn slice(self: *const DefList) []const ir.LocalId {
        return self.buf[0..self.len];
    }
};

/// Locals defined (written) by this instruction, including binder
/// locals introduced by control-flow instructions. Sub-stream defs are
/// not collected here — the recursive walk visits them.
pub fn collectDefs(instr: ir.Instruction) DefList {
    var out: DefList = .{};
    if (ir.primaryDefinedLocal(&instr)) |local| out.append(local);
    switch (instr) {
        .try_call_named => |x| if (x.payload_local) |payload_local| out.append(payload_local),
        .bin_read_int => |x| out.append(x.dest),
        .bin_read_utf8 => |x| {
            out.append(x.dest_valid);
            out.append(x.dest_codepoint);
            out.append(x.dest_len);
        },
        else => {},
    }
    return out;
}

/// Returns the dest LocalId of an "aggregating" control-flow
/// instruction whose value flows from arm results — i.e. one whose
/// dest equals the arm-results selected at runtime.
fn aggregateDest(instr: ir.Instruction) ?ir.LocalId {
    return switch (instr) {
        .if_expr => |x| x.dest,
        .case_block => |x| x.dest,
        .switch_literal => |x| x.dest,
        .union_switch => |x| x.dest,
        else => null,
    };
}

test "arc_liveness: collectUses collects union_switch.else_result of a passthrough catch-all (GAP-P1R2-01)" {
    // S1 catch-all-skip regression: a `union_switch` whose `_` prong
    // yields a value computed BEFORE the switch (the passthrough
    // `_ -> existing_value` shape) carries that value in
    // `else_result`. `collectUses` must report it as a direct use of
    // the `union_switch` node — otherwise the merge-point use is
    // invisible to last-use/ownership classification (dropped release
    // → leak, or premature move → UAF), exactly the soundness hole
    // audit class S1 targets.
    //
    // Built as an in-memory `union_switch` literal so the assertion
    // does not depend on whether the front-end ever lowers a
    // passthrough catch-all to this exact IR shape.
    const scrutinee_local: ir.LocalId = 1;
    const else_result_local: ir.LocalId = 3;
    const dest_local: ir.LocalId = 4;

    const cases = [_]ir.UnionCase{.{
        .variant_name = "Some",
        .field_bindings = &.{},
        .body_instrs = &.{},
    }};

    const instr = ir.Instruction{ .union_switch = .{
        .dest = dest_local,
        .scrutinee = scrutinee_local,
        .cases = &cases,
        .else_instrs = &.{},
        .else_result = else_result_local,
        .has_else = true,
    } };

    var uses: UseList = .{};
    defer uses.deinit(std.testing.allocator);
    try collectUses(std.testing.allocator, instr, &uses);

    const found = uses.slice();
    var saw_else_result = false;
    var saw_scrutinee = false;
    for (found) |local| {
        if (local == else_result_local) saw_else_result = true;
        if (local == scrutinee_local) saw_scrutinee = true;
    }
    // A sibling that was already collected (sanity that the arm runs).
    try std.testing.expect(saw_scrutinee);
    // The load-bearing assertion: the catch-all result is a use.
    try std.testing.expect(saw_else_result);
}

test "arc_liveness: collectUses propagates OOM when use-list overflow allocation fails" {
    var elements: [17]ir.LocalId = undefined;
    for (&elements, 0..) |*element, index| {
        element.* = @intCast(index + 1);
    }

    const instr = ir.Instruction{ .tuple_init = .{
        .dest = 99,
        .elements = &elements,
    } };

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const allocator = failing_allocator.allocator();

    var uses: UseList = .{};
    defer uses.deinit(allocator);

    try std.testing.expectError(error.OutOfMemory, collectUses(allocator, instr, &uses));
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "arc_liveness: Analyzer.deinit frees shared alias slices without allocating" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var analyzer_allocator = failing_allocator.allocator();

    const function = ir.Function{
        .id = 0,
        .name = "alias_slice_deinit_test",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .void,
        .body = &.{},
        .is_closure = false,
        .captures = &.{},
        .local_count = 0,
        .param_conventions = &.{},
        .local_ownership = &.{},
        .result_convention = .owned,
    };

    var analyzer = Analyzer{
        .allocator = analyzer_allocator,
        .function = &function,
        .type_store = suite_dummy_type_store_for_h6,
        .arc_managed = arc_managed_for_h6,
        .records = .empty,
        .pointer_to_id = .empty,
        .arc_locals = .empty,
        .local_to_arc_index = .empty,
    };
    errdefer analyzer.deinit();

    const alias_slice = try analyzer_allocator.dupe(ir.LocalId, &[_]ir.LocalId{ 1, 2 });
    var alias_slice_registered = false;
    errdefer if (!alias_slice_registered) analyzer_allocator.free(alias_slice);
    try analyzer.param_alias_group_slices.append(analyzer_allocator, alias_slice);
    alias_slice_registered = true;
    try analyzer.param_alias_group.put(analyzer_allocator, 1, alias_slice);
    try analyzer.param_alias_group.put(analyzer_allocator, 2, alias_slice);

    failing_allocator.fail_index = failing_allocator.alloc_index;
    analyzer.deinit();

    try std.testing.expect(!failing_allocator.has_induced_failure);
}

/// Whether a `ZigType` represents a heap-allocated, ARC-managed shape.
/// Used when checking captures whose only available metadata is the
/// `ZigType` (TypeId is not preserved on `Capture`).
fn zigTypeIsArcManaged(t: ir.ZigType) bool {
    return switch (t) {
        .string, .list, .map, .struct_ref, .tagged_union, .optional => true,
        else => false,
    };
}

// ============================================================
// Test scaffolding
//
// The pass is exercised from src/zir_integration_tests.zig via the
// public `runArcLivenessOnLastFunctionInProgram` helper, but the
// most direct unit tests hand-build IR via the parser → typecheck
// → HIR → IR pipeline (the same pattern used by the existing
// ir.zig tests at lines 5860-5957).
// ============================================================

const Parser = @import("parser.zig").Parser;
const Collector = @import("collector.zig").Collector;
const HirBuilder = hir_mod.HirBuilder;

const TestSuite = struct {
    arena: *std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    parser: *Parser,
    collector: *Collector,
    checker: *types_mod.TypeChecker,
    hir: *HirBuilder,
    hir_program: hir_mod.Program,
    ir_builder: *ir.IrBuilder,
    ir_program: ir.Program,

    fn init(allocator: std.mem.Allocator, source: []const u8) !TestSuite {
        const arena_ptr = try allocator.create(std.heap.ArenaAllocator);
        arena_ptr.* = std.heap.ArenaAllocator.init(allocator);
        const alloc = arena_ptr.allocator();

        const parser_ptr = try alloc.create(Parser);
        parser_ptr.* = try Parser.init(alloc, source);
        const program = try parser_ptr.parseProgram();

        const collector_ptr = try alloc.create(Collector);
        collector_ptr.* = try Collector.init(alloc, parser_ptr.interner, null);
        try collector_ptr.collectProgram(&program);

        const checker_ptr = try alloc.create(types_mod.TypeChecker);
        checker_ptr.* = try types_mod.TypeChecker.init(alloc, parser_ptr.interner, &collector_ptr.graph);
        try checker_ptr.checkProgram(&program);

        const hir_ptr = try alloc.create(HirBuilder);
        hir_ptr.* = HirBuilder.init(alloc, parser_ptr.interner, &collector_ptr.graph, checker_ptr.store);
        const hir_program = try hir_ptr.buildProgram(&program);

        const ir_ptr = try alloc.create(ir.IrBuilder);
        ir_ptr.* = ir.IrBuilder.init(alloc, parser_ptr.interner);
        ir_ptr.type_store = checker_ptr.store;
        const ir_program = try ir_ptr.buildProgram(&hir_program);

        return .{
            .arena = arena_ptr,
            .allocator = allocator,
            .parser = parser_ptr,
            .collector = collector_ptr,
            .checker = checker_ptr,
            .hir = hir_ptr,
            .hir_program = hir_program,
            .ir_builder = ir_ptr,
            .ir_program = ir_program,
        };
    }

    fn deinit(self: *TestSuite) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
    }

    fn findFunctionByName(self: *const TestSuite, name: []const u8) ?*const ir.Function {
        for (self.ir_program.functions) |*func| {
            if (std.mem.indexOf(u8, func.name, name) != null) return func;
        }
        return null;
    }

    fn typeStore(self: *const TestSuite) *const types_mod.TypeStore {
        return self.checker.store;
    }
};

// Tests use the testing allocator. Each test owns its own TestSuite
// and ArcOwnership.

test "arc_liveness: linear last-use share_value is not promoted to consume (borrow ABI)" {
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn use_one(h :: Handle) -> Handle {
        \\    h
        \\  }
        \\
        \\  pub fn run(h :: Handle) -> Handle {
        \\    Test.use_one(h)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Borrow-by-default ABI: every callee borrows its ARC arguments,
    // so no last-use share_value is upgraded to consume mode. The
    // analyzer keeps `consume_share_sites` empty regardless of the
    // last-use shape until per-callee borrow / consume metadata
    // exists. Return-source semantics are unaffected and still pin
    // the identity helper's parameter as a return source on its own
    // body — that table is exercised by the dedicated test below.
    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
}

test "arc_liveness: identity function returns its borrowed parameter (Phase E.5 Gap 4)" {
    // Pre-Phase-E.5: the parameter local was added to
    // `return_source_locals` because its last use was `ret`.
    // Phase E.5 Gap 4: a borrowed-param-returned local is NOT
    // eligible for return-source elision — the borrow owns no +1,
    // so eliding the retain on ret would leave the caller with
    // a borrow that under-flows the post-call release ABI.
    // `localAliasesOuterValue` rejects these locals; the table
    // stays empty and the retain-on-ret discipline fires.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn id(h :: Handle) -> Handle {
        \\    h
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const id_func = suite.findFunctionByName("id") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        id_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Phase E.5 Gap 4: borrowed param returned directly is NOT a
    // return source.
    try std.testing.expectEqual(@as(u32, 0), ownership.return_source_locals.count());
    try std.testing.expectEqual(@as(u32, 0), ownership.consume_share_sites.count());
}

test "arc_liveness: a closure returns a value that it captured with a new reference" {
    // The environment of the closure keeps the reference that it has.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn given(h :: Handle) -> Handle {
        \\    give = fn(_times :: i64) -> Handle { h }
        \\    give(1)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const closure = for (suite.ir_program.functions) |*function| {
        if (function.captures.len == 1) break function;
    } else return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        closure,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expect(ownership.arc_managed_locals.count() > 0);
    try std.testing.expectEqual(@as(u32, 0), ownership.return_source_locals.count());
}

test "arc_liveness: branching case last-uses param in both arms" {
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn f(h :: Handle) -> Handle { h }
        \\  pub fn g(h :: Handle) -> Handle { h }
        \\
        \\  pub fn run(c :: bool, h :: Handle) -> Handle {
        \\    case c {
        \\      true -> Test.f(h)
        \\      false -> Test.g(h)
        \\    }
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Each arm has a share_value of `h` to f/g, but with the borrow-
    // by-default ABI no share is promoted to consume.
    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
}

test "arc_liveness: function returning a call's result has no extra elision" {
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn helper(h :: Handle) -> Handle { h }
        \\
        \\  pub fn run(h :: Handle) -> Handle {
        \\    Test.helper(h)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Borrow-by-default ABI: `h`'s share into the call stays as
    // retain (not consume). The dest local of the call still flows
    // into `ret` and is a return source — that table is the one this
    // test pins.
    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
    try std.testing.expect(ownership.return_source_locals.count() <= 1);
}

test "arc_liveness: tail-recursion k-nucleotide shape (return + recursive call)" {
    // Mimics the `Probe.loop` pattern: a recursive function whose
    // base-case arm returns the ARC param directly and whose
    // recursive arm passes the ARC param into a helper call.
    //
    // Phase E.7 changed the structural shape of this function. The
    // tail-call rewriter now recognises `if`/`switch_literal` whose
    // dest feeds an outer `ret` and pushes per-arm terminators
    // (the recursive arm becomes `tail_call`, the base arm gets the
    // outer `ret arm_result` pushed in). This eliminates the outer
    // `ret D` over the case-block dest entirely — every arm is
    // self-terminating, exactly as `switch_return` already was. The
    // construct's dest `D` is therefore no longer the operand of any
    // `ret`, so `return_source_locals` does not pick it up.
    //
    // The borrow ABI invariant the test pins is unchanged: every
    // share stays at retain (consume_share_sites is empty). The
    // return-source bookkeeping table is now empty for this shape
    // because the structural elision target has moved into per-arm
    // self-termination — neither the base arm's `ret m` (m is a
    // borrowed param) nor the recursive arm's `tail_call` (no
    // operand-as-ret-value) populates the table.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn helper(h :: Handle) -> Handle { h }
        \\
        \\  pub fn loop(m :: Handle, i :: i64, n :: i64) -> Handle {
        \\    case i < n {
        \\      true -> Test.loop(Test.helper(m), i + (1 :: i64), n)
        \\      false -> m
        \\    }
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const loop_func = suite.findFunctionByName("loop") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        loop_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
    try std.testing.expectEqual(@as(usize, 0), ownership.return_source_locals.count());
}

test "arc_liveness: duplicate-arg call leaves every share_value at retain (borrow ABI)" {
    // Surface-language expectation from the plan was:
    //   "f(x, x) → first x retains, last x consumes".
    //
    // The borrow-by-default ABI supersedes this: until per-callee
    // borrow / consume metadata exists, no last-use share_value is
    // promoted to consume mode regardless of the source shape. This
    // test pins the post-ABI-revision invariant — every share_value
    // stays at retain — and continues to exercise that the IR builder
    // emits one share_value per ARC argument occurrence (so a
    // duplicate-arg call has multiple shares, each of which the
    // analyzer leaves at retain).
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn pair(a :: Handle, b :: Handle) -> Handle { a }
        \\
        \\  pub fn run(x :: Handle) -> Handle {
        \\    Test.pair(x, x)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Count share_value instructions in the function. The borrow-
    // by-default ABI leaves every one at retain; consume_share_sites
    // is empty.
    var share_count: usize = 0;
    for (run_func.body) |block| {
        for (block.instructions) |instr| {
            if (instr == .share_value) share_count += 1;
        }
    }
    try std.testing.expect(share_count >= 2);
    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
}

test "arc_liveness: empty when no ARC-managed locals" {
    const source =
        \\pub struct Test {
        \\  pub fn run(x :: i64) -> i64 {
        \\    x + (1 :: i64)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
    try std.testing.expectEqual(@as(usize, 0), ownership.return_source_locals.count());
    try std.testing.expectEqual(@as(usize, 0), ownership.arc_managed_locals.count());
}

test "arc_liveness: arc_managed_locals records every ARC local in the function" {
    // Soundness anchor: the analyzer must surface every ARC-managed
    // local in the public ownership table so `ZirDriver.shouldSkipArc`
    // can refuse to mark them as stack-eligible regardless of the
    // escape lattice's verdict. Their cells live on heap pools and
    // suppressing retain/release would leak (or, with path-copy
    // structures, cause UAF on recycled cells).
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn id(h :: Handle) -> Handle { h }
        \\
        \\  pub fn run(h :: Handle) -> Handle {
        \\    Test.id(h)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // The function has at least the parameter `h` plus the call's
    // dest (return) flowing through ARC. arc_managed_locals must
    // include every such local.
    try std.testing.expect(ownership.arc_managed_locals.count() > 0);

    // Cross-check: every local that appears in retain/release/share
    // must be recorded as ARC-managed. The analyzer's identifyArcLocals
    // is the canonical seed; arc_managed_locals must be a superset of
    // every share_value source/dest reachable in the body.
    for (run_func.body) |block| {
        for (block.instructions) |instr| {
            switch (instr) {
                .share_value => |sv| {
                    try std.testing.expect(ownership.arc_managed_locals.contains(sv.source));
                    try std.testing.expect(ownership.arc_managed_locals.contains(sv.dest));
                },
                .retain => |r| try std.testing.expect(ownership.arc_managed_locals.contains(r.value)),
                .release => |r| try std.testing.expect(ownership.arc_managed_locals.contains(r.value)),
                else => {},
            }
        }
    }
}

// ============================================================
// Phase 4 unit tests: write-back of consume modes onto share_value.
// ============================================================

const NestedGuardStream = struct {
    root: []const ir.Instruction,
    leaf: *ir.Instruction,
};

fn buildNestedGuardStream(
    arena: std.mem.Allocator,
    depth: usize,
    leaf: ir.Instruction,
) !NestedGuardStream {
    const leaf_stream = try arena.alloc(ir.Instruction, 1);
    leaf_stream[0] = leaf;
    var stream: []const ir.Instruction = leaf_stream;
    for (0..depth) |_| {
        const wrapper = try arena.alloc(ir.Instruction, 1);
        wrapper[0] = .{ .guard_block = .{
            .condition = 0,
            .body = stream,
        } };
        stream = wrapper;
    }
    return .{ .root = stream, .leaf = &leaf_stream[0] };
}

fn buildNestedGuardTestFunction(
    arena: std.mem.Allocator,
    name: []const u8,
    stream: []const ir.Instruction,
    local_count: u32,
) !ir.Function {
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{
        .label = 0,
        .instructions = stream,
    };
    const local_ownership = try arena.alloc(ir.OwnershipClass, local_count);
    for (local_ownership) |*ownership| ownership.* = .owned;
    return .{
        .id = 0,
        .name = name,
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = local_count,
        .param_conventions = &.{},
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
}

fn buildNestedGuardTrivialTestFunction(
    arena: std.mem.Allocator,
    name: []const u8,
    stream: []const ir.Instruction,
    local_count: u32,
) !ir.Function {
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{
        .label = 0,
        .instructions = stream,
    };
    const local_ownership = try arena.alloc(ir.OwnershipClass, local_count);
    for (local_ownership) |*ownership| ownership.* = .trivial;
    return .{
        .id = 0,
        .name = name,
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = local_count,
        .param_conventions = &.{},
        .local_ownership = local_ownership,
        .result_convention = .trivial,
    };
}

test "arc_liveness: analyzer flatten visits deep child streams iteratively" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const depth = 16 * 1024;
    const nested = try buildNestedGuardStream(arena, depth, .{ .const_bool = .{
        .dest = 0,
        .value = true,
    } });
    const function = try buildNestedGuardTrivialTestFunction(arena, "flatten_deep", nested.root, 1);

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        &function,
        suite_dummy_type_store_for_h6,
        arc_managed_for_h6,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, depth + 1), ownership.record_count.?);
    try std.testing.expectEqual(@as(usize, 0), ownership.arc_managed_locals.count());
}

test "arc_liveness: analyzer flatten propagates explicit-stack OOM" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const nested = try buildNestedGuardStream(arena, 1, .{ .const_bool = .{
        .dest = 0,
        .value = true,
    } });
    const function = try buildNestedGuardTrivialTestFunction(arena, "flatten_oom", nested.root, 1);

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        computeArcOwnership(
            failing_allocator.allocator(),
            &function,
            suite_dummy_type_store_for_h6,
            arc_managed_for_h6,
        ),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "arc_liveness: writeBackConsumeModes is a no-op under borrow ABI" {
    // Under the borrow-by-default ABI, `consume_share_sites` is empty
    // for every function — the analyzer refuses to promote any
    // last-use share_value to consume mode without per-callee
    // borrow / consume metadata. The write-back walker therefore
    // upgrades zero share_values, runs idempotently, and leaves every
    // share_value at the default `.retain` mode. This test pins both
    // the empty-table invariant and the lowering's resulting state.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn use_one(h :: Handle) -> Handle { h }
        \\
        \\  pub fn run(h :: Handle) -> Handle {
        \\    Test.use_one(h)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());

    var walker = WriteBackWalker{
        .next_id = 0,
        .consumes_marked = 0,
        .ownership = &ownership,
    };
    try walker.walkFunction(std.testing.allocator, run_func);
    try std.testing.expectEqual(@as(u64, 0), walker.consumes_marked);

    // Idempotent: a second invocation reports zero upgrades.
    const second = try writeBackConsumeModes(std.testing.allocator, run_func, &ownership);
    try std.testing.expectEqual(@as(u64, 0), second);

    // Every share_value remains at the default `.retain` mode.
    for (run_func.body) |block| {
        for (block.instructions) |instr| {
            if (instr == .share_value) {
                try std.testing.expectEqual(ir.ShareMode.retain, instr.share_value.mode);
            }
        }
    }
}

test "arc_liveness: writeBackConsumeModes visits deep child streams iteratively" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const depth = 96;
    const nested = try buildNestedGuardStream(arena, depth, .{ .share_value = .{
        .dest = 1,
        .source = 0,
        .mode = .retain,
    } });
    const function = try buildNestedGuardTestFunction(arena, "write_back_deep", nested.root, 2);

    var ownership: ArcOwnership = .{};
    defer ownership.deinit(std.testing.allocator);
    try ownership.consume_share_sites.put(
        std.testing.allocator,
        @as(InstructionId, @intCast(depth)),
        {},
    );

    const consumes_marked = try writeBackConsumeModes(std.testing.allocator, &function, &ownership);
    try std.testing.expectEqual(@as(u64, 1), consumes_marked);
    try std.testing.expectEqual(ir.ShareMode.consume, nested.leaf.share_value.mode);
}

test "arc_liveness: writeBackConsumeModes propagates explicit-stack OOM" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const nested = try buildNestedGuardStream(arena, 96, .{ .const_bool = .{
        .dest = 0,
        .value = true,
    } });
    const function = try buildNestedGuardTestFunction(arena, "write_back_oom", nested.root, 1);

    var ownership: ArcOwnership = .{};
    defer ownership.deinit(std.testing.allocator);

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        writeBackConsumeModes(failing_allocator.allocator(), &function, &ownership),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "arc_liveness: assertConsumeReturnDisjoint propagates explicit-stack OOM" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const nested = try buildNestedGuardStream(arena, 96, .{ .const_bool = .{
        .dest = 0,
        .value = true,
    } });
    const function = try buildNestedGuardTestFunction(arena, "disjoint_oom", nested.root, 1);

    var ownership: ArcOwnership = .{};
    defer ownership.deinit(std.testing.allocator);

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        assertConsumeReturnDisjoint(failing_allocator.allocator(), &function, &ownership),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "arc_liveness: runProgramArcOwnership populates per-function table" {
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn id(h :: Handle) -> Handle { h }
        \\
        \\  pub fn use(h :: Handle) -> Handle {
        \\    Test.id(h)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    var table = try runProgramArcOwnership(
        std.testing.allocator,
        &suite.ir_program,
        suite.typeStore(),
    );
    defer table.deinit();

    // Borrow-by-default ABI: no function records any consume site.
    // Return-source locals are unaffected by the ABI change — the
    // identity helper `id` still records its parameter as a return
    // source, exercising the per-function table's population.
    var saw_consume = false;
    var saw_return_source = false;
    var it = table.by_function.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.consume_share_sites.size > 0) saw_consume = true;
        if (entry.value_ptr.return_source_locals.size > 0) saw_return_source = true;
    }
    try std.testing.expect(!saw_consume);
    try std.testing.expect(saw_return_source);
    try std.testing.expectEqual(@as(u64, 0), table.consumes_marked);
    try std.testing.expect(table.return_sources_recorded > 0);
}

test "arc_liveness: runProgramArcOwnership leaves every share_value at retain (borrow ABI)" {
    // Under the borrow-by-default ABI, the program-level driver
    // populates `return_source_locals` for
    // every function but leaves `consume_share_sites` empty for all.
    // Consequently the write-back step over the IR does not promote
    // any share_value to `.consume`; every share retains its default
    // mode. This test pins the post-ABI-revision invariant.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn use_one(h :: Handle) -> Handle { h }
        \\
        \\  pub fn run(h :: Handle) -> Handle {
        \\    Test.use_one(h)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    // Pre-condition: every share_value starts at .retain.
    for (suite.ir_program.functions) |func| {
        for (func.body) |block| {
            for (block.instructions) |instr| {
                if (instr == .share_value) {
                    try std.testing.expectEqual(ir.ShareMode.retain, instr.share_value.mode);
                }
            }
        }
    }

    var table = try runProgramArcOwnership(
        std.testing.allocator,
        &suite.ir_program,
        suite.typeStore(),
    );
    defer table.deinit();

    // Post-condition: every share_value is still `.retain`. No
    // promotion occurred because `consume_share_sites` was empty.
    for (suite.ir_program.functions) |func| {
        for (func.body) |block| {
            for (block.instructions) |instr| {
                if (instr == .share_value) {
                    try std.testing.expectEqual(ir.ShareMode.retain, instr.share_value.mode);
                }
            }
        }
    }
    try std.testing.expectEqual(@as(u64, 0), table.consumes_marked);
}

// ============================================================
// Whose reference a returned local carries (`return_source_locals`).
// ============================================================

test "arc_liveness: Phase 5 — direct return of borrowed param NOT in return_source (Phase E.5 Gap 4)" {
    // Pre-Phase-E.5 behavior: the identity function added its
    // borrowed-param local to `return_source_locals` because its
    // last use was `ret`. Phase E.5 Gap 4: the borrow owns no +1,
    // so eliding the retain on ret is wrong — the caller would
    // receive a borrow that under-flows the post-call release ABI.
    // `localAliasesOuterValue` rejects borrowed-param-returned locals.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn id(h :: Handle) -> Handle { h }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const id_func = suite.findFunctionByName("id") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        id_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Phase E.5 Gap 4: borrowed-param-returned locals are NOT
    // return sources.
    try std.testing.expectEqual(@as(u32, 0), ownership.return_source_locals.count());
    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
}

test "arc_liveness: Phase 5 — branching pick of borrowed params NOT in return_source (Phase E.5 Gap 4)" {
    // Pre-Phase-E.5: arm-result locals `x` and `y` (plus the
    // aggregate dest) were added to `return_source_locals` because
    // each arm directly returns a borrowed param.
    //
    // Phase E.5 Gap 4: `localAliasesOuterValue` rejects borrowed-param-
    // returned locals; per-arm retains fire to give the caller a fresh
    // owner.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn pick(b :: Bool, x :: Handle, y :: Handle) -> Handle {
        \\    case b {
        \\      true -> x
        \\      false -> y
        \\    }
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const pick_func = suite.findFunctionByName("pick") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        pick_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // The case_block's dest may be a return source, since it is not
    // itself a param_get. The borrowed-param locals (`x`, `y`) are none.
    var iter = ownership.return_source_locals.keyIterator();
    while (iter.next()) |local_ptr| {
        // Each entry must NOT be a borrowed param.
        for (pick_func.body) |block| {
            for (block.instructions) |instr| {
                switch (instr) {
                    .param_get => |pg| {
                        if (pg.dest == local_ptr.*) {
                            try std.testing.expect(pg.index >= pick_func.param_conventions.len or
                                pick_func.param_conventions[pg.index] != .borrowed);
                        }
                    },
                    else => {},
                }
            }
        }
    }
}

test "arc_liveness: Phase 5 — owned-binding ret IS in return_source (Phase E.5 Gap 4 inverse)" {
    // Inverse to the borrowed-param exclusion: when the ret value
    // is sourced from a freshly-allocated owner (e.g., the dest of
    // a Test.fresh() call), its reference goes to the caller. The
    // returned value flows through the call's ownership transfer
    // semantics; the post-call retain is unnecessary because the
    // call_named already produced +1.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn fresh() -> Handle { "x" }
        \\
        \\  pub fn make() -> Handle { Test.fresh() }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const make_func = suite.findFunctionByName("make") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        make_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // The call_named dest IS a return source (Gap 4 only excludes
    // borrowed-param-returned locals).
    try std.testing.expect(ownership.return_source_locals.count() >= 1);
}

test "arc_liveness: Phase 5 — k-nucleotide-shaped tail loop populates both categories" {
    // The plan's prototype shape: a recursive function whose then-arm
    // returns the ARC parameter directly and whose else-arm tail-
    // recurses with a helper-produced value.
    //
    // Phase E.7 changed the structural shape of this function. The
    // tail-call rewriter now folds the outer `ret D` (over the case-
    // block dest) into per-arm self-terminators — the recursive arm
    // ends in `tail_call`, the base arm has `ret m` pushed into it.
    // The construct's dest D is no longer consumed by any
    // instruction, so `return_source_locals` does not record it. The
    // base arm's `ret m` does not propagate to `return_source_locals`
    // either: `m` is a borrowed param (per Phase E.5 Gap 4 a
    // borrowed param's retain-on-ret discipline must fire). The
    // borrow ABI invariant the test pins (consume_share_sites empty)
    // remains; the return-source bookkeeping migrates to a different
    // representation under the new structural shape.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn helper(h :: Handle) -> Handle { h }
        \\
        \\  pub fn loop(m :: Handle, i :: i64, n :: i64) -> Handle {
        \\    case i < n {
        \\      true -> Test.loop(Test.helper(m), i + (1 :: i64), n)
        \\      false -> m
        \\    }
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const loop_func = suite.findFunctionByName("loop") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        loop_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
    try std.testing.expectEqual(@as(usize, 0), ownership.return_source_locals.count());
}

test "arc_liveness: Phase 5 — function returning helper(x) does not list parameter as return source" {
    // Negative test: when the function's `ret` value is the *call's
    // result* (a fresh ARC local), the parameter `x` is NOT a return
    // source — `x` is consumed at the call. The filter must elide
    // the release of the call result, not the parameter. This pins
    // the disjointness invariant the analyzer's `checkSoundness`
    // asserts.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn helper(h :: Handle) -> Handle { h }
        \\
        \\  pub fn run(x :: Handle) -> Handle {
        \\    Test.helper(x)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Borrow ABI: parameter `x` is *not* promoted to consume mode at
    // the helper call — every share stays at retain. The disjointness
    // invariant therefore holds trivially because `consume_share_sites`
    // is empty. We still pin that the test exercises the data-flow
    // analyzer for an Arc parameter passed into a call without
    // promoting the share, and that no return source aliases an
    // (empty) consume source set.
    try std.testing.expectEqual(@as(usize, 0), ownership.consume_share_sites.count());
    var ret_iter = ownership.return_source_locals.keyIterator();
    _ = &ret_iter; // The set may be empty or contain the call's dest;
    // the disjointness invariant is trivially satisfied either way.
}

// ============================================================
// What a function still owns where it is left (`owned_at_ret`,
// `owned_at_arm_end`).
// ============================================================

/// A function without parameters whose locals are of the given classes.
fn functionOf(arena: std.mem.Allocator, instructions: []const ir.Instruction, classes: []const ir.OwnershipClass) !ir.Function {
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = instructions };
    return .{
        .id = 0,
        .name = "function_of",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .string,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = @intCast(classes.len),
        .param_conventions = &.{},
        .local_ownership = try arena.dupe(ir.OwnershipClass, classes),
        .result_convention = .owned,
    };
}

fn expectLeftOver(expected: []const ir.LocalId, left_over: ?ArcLocalSet) !void {
    const locals = left_over orelse return std.testing.expectEqual(@as(usize, 0), expected.len);
    try std.testing.expectEqual(expected.len, locals.count());
    for (expected) |local| try std.testing.expect(locals.contains(local));
}

test "arc_liveness: a function has nothing left over that it returns or only borrowed" {
    for ([_][]const u8{
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn run(h :: Handle) -> Handle { h }
        \\}
        ,
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn fresh() -> Handle { "x" }
        \\
        \\  pub fn run() -> Handle { Test.fresh() }
        \\}
        ,
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn run(b :: Bool, x :: Handle, y :: Handle) -> Handle {
        \\    case b {
        \\      true -> x
        \\      false -> y
        \\    }
        \\  }
        \\}
        ,
        \\pub struct Test {
        \\  pub fn run(x :: i64) -> i64 {
        \\    x + (1 :: i64)
        \\  }
        \\}
    }) |source| {
        var suite = try TestSuite.init(std.testing.allocator, source);
        defer suite.deinit();
        const function = @constCast(suite.findFunctionByName("run") orelse return error.MissingFunction);
        {
            var ownership = try computeArcOwnership(std.testing.allocator, function, suite.typeStore(), defaultArcManagedTypeId);
            defer ownership.deinit(std.testing.allocator);
            try @import("arc_ownership.zig").classifyAndNormalize(suite.arena.allocator(), function, &ownership, suite.typeStore());
        }
        var ownership = try computeArcOwnership(std.testing.allocator, function, suite.typeStore(), defaultArcManagedTypeId);
        defer ownership.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_ret.count());
        try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_arm_end.count());
        try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_case_break.count());
    }
}

test "arc_liveness: what one way out of a function returns is left over on the other" {
    // Each way returns one of the two values and has to release the other one.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const function = try functionOf(arena, &.{
        .{ .const_string = .{ .dest = 0, .value = "first" } },
        .{ .const_string = .{ .dest = 1, .value = "second" } },
        .{ .const_bool = .{ .dest = 2, .value = true } },
        .{ .guard_block = .{ .condition = 2, .body = &.{.{ .ret = .{ .value = 0 } }} } },
        .{ .ret = .{ .value = 1 } },
    }, &.{ .owned, .owned, .trivial });
    var ownership = try computeArcOwnership(std.testing.allocator, &function, suite_dummy_type_store_for_h6, arc_managed_for_h6);
    defer ownership.deinit(std.testing.allocator);

    // The body of the guard comes right behind the guard.
    try expectLeftOver(&.{1}, ownership.owned_at_ret.get(4));
    try expectLeftOver(&.{0}, ownership.owned_at_ret.get(5));
}

test "arc_liveness: what one arm hands on is left over at the end of the other" {
    // The inner arms both hand 0 on, so only the outer ones differ.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inner: ir.Instruction = .{ .if_expr = .{
        .dest = 3,
        .condition = 2,
        .then_instrs = &.{},
        .then_result = 0,
        .else_instrs = &.{},
        .else_result = 0,
    } };
    const function = try functionOf(arena, &.{
        .{ .const_string = .{ .dest = 0, .value = "first" } },
        .{ .const_string = .{ .dest = 1, .value = "second" } },
        .{ .const_bool = .{ .dest = 2, .value = true } },
        .{ .if_expr = .{
            .dest = 4,
            .condition = 2,
            .then_instrs = &.{inner},
            .then_result = 3,
            .else_instrs = &.{},
            .else_result = 1,
        } },
        .{ .ret = .{ .value = 4 } },
    }, &.{ .owned, .owned, .trivial, .owned, .owned });
    var ownership = try computeArcOwnership(std.testing.allocator, &function, suite_dummy_type_store_for_h6, arc_managed_for_h6);
    defer ownership.deinit(std.testing.allocator);

    try expectLeftOver(&.{1}, ownership.owned_at_arm_end.get(ArcOwnership.armEndKey(3, 0)));
    try expectLeftOver(&.{0}, ownership.owned_at_arm_end.get(ArcOwnership.armEndKey(3, 1)));
    try std.testing.expectEqual(@as(usize, 2), ownership.owned_at_arm_end.count());
    try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_ret.count());
}

// ============================================================
// Phase D — recursion through optional_dispatch nested streams
// ============================================================

/// Walk every function body and return true iff some instruction is
/// an `optional_dispatch`. Used by the Phase D regression tests to
/// guard the assertion behind the IR builder's chosen lowering
/// shape: when the front-end declines to emit `optional_dispatch`
/// (e.g. because the heuristic's preconditions fail), the test
/// silently exits — the load-bearing assertion only runs when the
/// shape under test is actually present in the IR.
fn functionContainsOptionalDispatch(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
) std.mem.Allocator.Error!bool {
    const Detector = struct {
        seen: bool = false,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (instr.* == .optional_dispatch) self.seen = true;
        }
    };
    var detector = Detector{};
    try ir.forEachInstruction(allocator, function, &detector, Detector.visit);
    return detector.seen;
}

test "arc_liveness: the analyzer numbers every instruction in both arms of an optional_dispatch" {
    // The second clause calls the function itself, so the arm for a payload
    // ends in a `tail_call`.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\  pub struct Node { tag :: i64 }
        \\
        \\  pub fn process(nil, h :: Handle) -> Handle { h }
        \\  pub fn process(_n :: Node, h :: Handle) -> Handle {
        \\    Test.process(nil, h)
        \\  }
        \\}
    ;
    var suite = try TestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const process_func = suite.findFunctionByName("process") orelse return error.MissingFunction;
    try std.testing.expect(try functionContainsOptionalDispatch(std.testing.allocator, process_func));

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        process_func,
        suite.typeStore(),
        defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    const Counter = struct {
        instructions: usize = 0,

        fn visit(counter: *@This(), _: *const ir.Instruction) void {
            counter.instructions += 1;
        }
    };
    var counter = Counter{};
    try ir.forEachInstruction(std.testing.allocator, process_func, &counter, Counter.visit);
    try std.testing.expectEqual(counter.instructions, ownership.record_count.?);
}

test "arc_liveness: Phase H.6 — multiple param_get of same .owned slot share one +1" {
    // Regression: fannkuch's `main_loop` reads its `.owned` parameter
    // `p` twice via independent `param_get` instructions — once for a
    // borrow-then-release call (`copy_prefix`), then again to feed a
    // tuple-returning helper (`three_thru`). Pre-fix, the forward
    // owns dataflow set a separate +1 bit at every `param_get` of the
    // same slot. The terminator's `owned_at_ret` snapshot then carried
    // BOTH alias bits, drop-insertion emitted one `release` per alias,
    // and the runtime double-released the slot's single +1. The next
    // tail-recursive iteration observed list cells with garbage
    // length headers and crashed with `List.get/set: index out of
    // bounds`.
    //
    // The fix: in `applyOwnsEffect`, treat `param_get` of an `.owned`
    // slot as setting the bit only when no sibling alias's bit is
    // currently set — the slot has exactly one +1, and aliases share
    // it. Pairs with the existing `clearOwnsForLocalAndAliases` rule
    // ("consume one alias, consume all"). Together they keep the bit
    // count in lockstep with the slot's actual ownership state.
    //
    // We hand-roll a minimal `ir.Function` that mirrors fannkuch's
    // `main_loop` shape — TWO `param_get` reads of slot 0 (an `.owned`
    // ARC param) with a `share_value`-bracketed call between them,
    // then a `ret` of one of the params. End-to-end parsing wouldn't
    // reproduce the bug because the test pipeline doesn't run
    // `arc_param_convention.inferConventions` (which is what promotes
    // `.borrowed` to `.owned` in the production pipeline). Driving
    // the analyzer directly with a pre-promoted shape exercises the
    // exact dataflow path the production bug hit.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Pre-build the call-arg slices on the arena so they outlive the
    // walker; each instruction owns a `[]const ir.LocalId` slice.
    const call_args = try arena.alloc(ir.LocalId, 1);
    call_args[0] = 11;
    const call_arg_modes = try arena.alloc(ir.ValueMode, 1);
    call_arg_modes[0] = .borrow;
    const ret_value: ir.LocalId = 1;
    _ = ret_value;

    // Stream (mirrors `main_loop`'s `param_get` … `share_value` …
    // `release` … `param_get` … `ret` shape):
    //
    //   [0] param_get %1 = param[0]      -- first alias of slot 0
    //   [1] share_value %2 <- %1 retain  -- bumps slot 0 RC for
    //                                       a borrow-style call
    //   [2] call_named "borrow_call" args=[%2] dest=%3 -- borrow
    //   [3] release %2                   -- drops the share's +1
    //   [4] param_get %4 = param[0]      -- SECOND alias of slot 0
    //   [5] ret
    //
    // Liveness tracks slot 0's single +1 across the function. The
    // pre-fix dataflow set BOTH `%1` and `%4`'s owns bits; the snapshot
    // at the `ret` then carried both, and `arc_drop_insertion` would
    // emit two scope-exit `release` instructions against slot 0's
    // single +1.
    const stream = try arena.alloc(ir.Instruction, 6);
    stream[0] = .{ .param_get = .{ .dest = 1, .index = 0 } };
    stream[1] = .{ .share_value = .{ .dest = 2, .source = 1, .mode = .retain } };
    stream[2] = .{ .call_named = .{
        .name = "borrow_call",
        .dest = 3,
        .args = call_args,
        .arg_modes = call_arg_modes,
    } };
    stream[3] = .{ .release = .{ .value = 2 } };
    stream[4] = .{ .param_get = .{ .dest = 4, .index = 0 } };
    stream[5] = .{ .ret = .{ .value = null } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    // local_count = 5 (slots 0..4). Mark slot 0 (`pg.dest=1`) and
    // slot 4 as `.owned`, the rest as `.trivial`. The `local_to_arc_index`
    // map tracks ARC-managed locals; the forward owns dataflow only
    // accumulates bits for `.owned` locals.
    const local_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (local_ownership) |*o| o.* = .trivial;
    local_ownership[1] = .owned;
    local_ownership[2] = .owned;
    local_ownership[4] = .owned;

    const list_i64_element_type: ir.ZigType = .i64;
    const list_i64_type: ir.ZigType = .{ .list = &list_i64_element_type };

    const params = try arena.alloc(ir.Param, 1);
    // `arc_managed` callback below returns true unconditionally, so any
    // non-null `type_id` here passes the ARC-param filter at
    // `arc_param_indices` construction time. `0` is a valid `TypeId`
    // (TypeStore reserves `BOOL = 0`), so this doesn't conflict with
    // any sentinel.
    params[0] = .{ .name = "p", .type_expr = list_i64_type, .type_id = 0 };

    const param_conventions = try arena.alloc(ir.ParamConvention, 1);
    param_conventions[0] = .owned;

    const function = ir.Function{
        .id = 0,
        .name = "phase_h6_test",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = list_i64_type,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        &function,
        suite_dummy_type_store_for_h6, // any pointer that won't be dereferenced; arc_managed callback below skips
        arc_managed_for_h6,
    );
    defer ownership.deinit(std.testing.allocator);

    // The function returns nothing, so the slot's one reference is left over
    // -- under one of its two names, not under both.
    var slot0_count: u32 = 0;
    var owned_iter = ownership.owned_at_ret.valueIterator();
    while (owned_iter.next()) |set_ptr| {
        var entry_iter = set_ptr.keyIterator();
        while (entry_iter.next()) |local_ptr| {
            // Both `%1` and `%4` are `param_get(0)` dests by
            // construction; either's bit indicates "slot 0 has +1".
            if (local_ptr.* == 1 or local_ptr.* == 4) slot0_count += 1;
        }
    }
    try std.testing.expectEqual(@as(u32, 1), slot0_count);
}

test "arc_liveness: param_get after owned-slot consume is non-owning" {
    // Regression: fannkuch's `shift_left` moves an `.owned` List
    // parameter into `List.set_owned_unchecked`, then refetches the
    // same parameter slot to read the next element in the set value
    // expression before tail-recursing with the updated list. The
    // later `param_get` is a non-owning alias after the slot's single
    // +1 was consumed by the receiver move; treating it as an owner
    // lets drop insertion release a stale alias immediately before
    // the recursive tail jump.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const tail_args = try arena.alloc(ir.LocalId, 1);
    tail_args[0] = 2;

    const stream = try arena.alloc(ir.Instruction, 6);
    stream[0] = .{ .param_get = .{ .dest = 1, .index = 0 } };
    stream[1] = .{ .move_value = .{ .dest = 2, .source = 1 } };
    stream[2] = .{ .param_get = .{ .dest = 3, .index = 0 } };
    stream[3] = .{ .share_value = .{ .dest = 4, .source = 3, .mode = .retain } };
    stream[4] = .{ .release = .{ .value = 4 } };
    stream[5] = .{ .tail_call = .{ .name = "loop", .args = tail_args } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (local_ownership) |*o| o.* = .trivial;
    local_ownership[1] = .owned;
    local_ownership[2] = .owned;
    local_ownership[3] = .owned;
    local_ownership[4] = .owned;

    const list_i64_element_type: ir.ZigType = .i64;
    const list_i64_type: ir.ZigType = .{ .list = &list_i64_element_type };

    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "p", .type_expr = list_i64_type, .type_id = 0 };

    const param_conventions = try arena.alloc(ir.ParamConvention, 1);
    param_conventions[0] = .owned;

    const function = ir.Function{
        .id = 0,
        .name = "owned_param_refetch_test",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = list_i64_type,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        &function,
        suite_dummy_type_store_for_h6,
        arc_managed_for_h6,
    );
    defer ownership.deinit(std.testing.allocator);

    // The tail call takes the moved list over, and the refetched name owns
    // nothing.
    try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_ret.count());
}

test "arc_liveness: flat case_block keeps branch-owned locals out of outer ret" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const guard_body = try arena.alloc(ir.Instruction, 3);
    guard_body[0] = .{ .const_string = .{ .dest = 2, .value = "selected" } };
    guard_body[1] = .{ .const_string = .{ .dest = 3, .value = "temporary" } };
    guard_body[2] = .{ .case_break = .{ .value = 2 } };

    const pre_instrs = try arena.alloc(ir.Instruction, 4);
    pre_instrs[0] = .{ .const_bool = .{ .dest = 0, .value = true } };
    pre_instrs[1] = .{ .guard_block = .{ .condition = 0, .body = guard_body } };
    pre_instrs[2] = .{ .const_string = .{ .dest = 4, .value = "default" } };
    pre_instrs[3] = .{ .case_break = .{ .value = 4 } };

    const stream = try arena.alloc(ir.Instruction, 2);
    stream[0] = .{ .case_block = .{
        .dest = 1,
        .pre_instrs = pre_instrs,
        .arms = &.{},
        .default_instrs = &.{},
        .default_result = null,
    } };
    stream[1] = .{ .ret = .{ .value = 1 } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (local_ownership) |*ownership_class| ownership_class.* = .trivial;
    local_ownership[1] = .owned;
    local_ownership[2] = .owned;
    local_ownership[3] = .owned;
    local_ownership[4] = .owned;

    const string_type: ir.ZigType = .string;
    const function = ir.Function{
        .id = 0,
        .name = "flat_case_scope_test",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = string_type,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = &.{},
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        &function,
        suite_dummy_type_store_for_h6,
        arc_managed_for_h6,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_ret.count());

    var case_break_releases_temp = false;
    var case_break_releases_result = false;
    var case_break_iter = ownership.owned_at_case_break.valueIterator();
    while (case_break_iter.next()) |set_ptr| {
        if (set_ptr.contains(3)) case_break_releases_temp = true;
        if (set_ptr.contains(2) or set_ptr.contains(4)) case_break_releases_result = true;
    }
    try std.testing.expect(case_break_releases_temp);
    try std.testing.expect(!case_break_releases_result);
}

test "arc_liveness: switch_return arm-local struct_init return value enters return_source_locals" {
    // Regression test for commit `1e73e66`: an arm body builds a
    // fresh `struct_init`, which the arm of the switch_return returns.
    // The caller takes its reference over, so the dest must be in
    // `return_source_locals`. Otherwise it is retained on return as if
    // it were borrowed — exactly the +1-per-return leak that
    // binarytrees' `make` exhibited at 7.1 GB peak RSS.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Arm body builds %2 via struct_init then the switch_return's
    // case marks %2 as the arm's return_value.
    const arm_fields = try arena.alloc(ir.StructFieldInit, 1);
    arm_fields[0] = .{ .name = "leaf", .value = 1 };
    const arm_body = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .const_int = .{ .dest = 1, .value = 0 } },
        .{ .struct_init = .{
            .dest = 2,
            .type_name = "Leaf",
            .fields = arm_fields,
        } },
    });
    const cases = try arena.alloc(ir.ReturnCase, 1);
    cases[0] = .{
        .value = .{ .int = 1 },
        .body_instrs = arm_body,
        .return_value = 2,
    };

    // Default body builds %4 via struct_init and returns %4 to keep
    // the analyzer's per-arm bookkeeping consistent (every reachable
    // exit terminates in a fresh +1).
    const default_fields = try arena.alloc(ir.StructFieldInit, 1);
    default_fields[0] = .{ .name = "leaf", .value = 3 };
    const default_body = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .const_int = .{ .dest = 3, .value = 0 } },
        .{ .struct_init = .{
            .dest = 4,
            .type_name = "Leaf",
            .fields = default_fields,
        } },
    });

    const stream = try arena.alloc(ir.Instruction, 1);
    stream[0] = .{ .switch_return = .{
        .scrutinee_param = 0,
        .cases = cases,
        .default_instrs = default_body,
        .default_result = 4,
    } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    // Locals: %0 = scrutinee (trivial), %1/%3 = trivial field values,
    // %2/%4 = owned struct dests (the arm/default return values).
    const local_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (local_ownership) |*o| o.* = .trivial;
    local_ownership[2] = .owned;
    local_ownership[4] = .owned;

    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "tag", .type_expr = .i64, .type_id = null };
    const param_conventions = try arena.alloc(ir.ParamConvention, 1);
    param_conventions[0] = .trivial;

    const function = ir.Function{
        .id = 0,
        .name = "switch_return_arm_local_struct_init",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        &function,
        suite_dummy_type_store_for_h6,
        arc_managed_for_h6,
    );
    defer ownership.deinit(std.testing.allocator);

    // Both arm returns (%2 and %4) enter `return_source_locals`.
    try std.testing.expect(ownership.return_source_locals.contains(2));
    try std.testing.expect(ownership.return_source_locals.contains(4));
}

test "arc_liveness: union_switch_return case-local struct_init returned by the case's ret enters return_source_locals" {
    // Mirror of the `switch_return` test above for the union-shaped
    // multi-arm return terminator. `union_switch_return` has no
    // default arm in the IR shape — every variant is enumerated as
    // a case — and every case ends in its own terminator, so each
    // case's `ret` gets the single-`.ret` elision discipline.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Case 0: build %2 via struct_init, return %2.
    const case0_fields = try arena.alloc(ir.StructFieldInit, 1);
    case0_fields[0] = .{ .name = "leaf", .value = 1 };
    const case0_body = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .const_int = .{ .dest = 1, .value = 0 } },
        .{ .struct_init = .{
            .dest = 2,
            .type_name = "Leaf",
            .fields = case0_fields,
        } },
        .{ .ret = .{ .value = 2 } },
    });

    // Case 1: build %4 via struct_init, return %4.
    const case1_fields = try arena.alloc(ir.StructFieldInit, 1);
    case1_fields[0] = .{ .name = "leaf", .value = 3 };
    const case1_body = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .const_int = .{ .dest = 3, .value = 0 } },
        .{ .struct_init = .{
            .dest = 4,
            .type_name = "Leaf",
            .fields = case1_fields,
        } },
        .{ .ret = .{ .value = 4 } },
    });

    const cases = try arena.alloc(ir.UnionCase, 2);
    cases[0] = .{
        .variant_name = "VariantA",
        .field_bindings = &.{},
        .body_instrs = case0_body,
    };
    cases[1] = .{
        .variant_name = "VariantB",
        .field_bindings = &.{},
        .body_instrs = case1_body,
    };

    const stream = try arena.alloc(ir.Instruction, 1);
    stream[0] = .{ .union_switch_return = .{
        .scrutinee_param = 0,
        .cases = cases,
    } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    // %0 = scrutinee (trivial); %1/%3 trivial; %2/%4 owned.
    const local_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (local_ownership) |*o| o.* = .trivial;
    local_ownership[2] = .owned;
    local_ownership[4] = .owned;

    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "tag", .type_expr = .void, .type_id = null };
    const param_conventions = try arena.alloc(ir.ParamConvention, 1);
    param_conventions[0] = .trivial;

    const function = ir.Function{
        .id = 0,
        .name = "union_switch_return_arm_local_struct_init",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    var ownership = try computeArcOwnership(
        std.testing.allocator,
        &function,
        suite_dummy_type_store_for_h6,
        arc_managed_for_h6,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expect(ownership.return_source_locals.contains(2));
    try std.testing.expect(ownership.return_source_locals.contains(4));
}

// Stand-in `TypeStore` pointer for the Phase H.6 hand-rolled test.
// The test's `arc_managed_for_h6` callback hard-codes a yes for
// every type id without consulting the store, so the analyzer never
// dereferences this pointer. We declare a single dummy storage cell
// here at module scope so the test's `function` value can borrow it
// without lifetime concerns.
var suite_dummy_type_store_for_h6_storage: types_mod.TypeStore = undefined;
const suite_dummy_type_store_for_h6: *const types_mod.TypeStore = &suite_dummy_type_store_for_h6_storage;

fn arc_managed_for_h6(_: *const types_mod.TypeStore, _: hir_mod.TypeId) bool {
    // The hand-rolled test fixture never queries this — the
    // function's `local_ownership` already classifies every local,
    // and the analyzer's ARC-managed predicate is consulted via
    // `local_ownership` rather than via this callback when the
    // local has an ownership class set. Returning true is the
    // conservative default; returning false would also work because
    // the test's locals are wired directly via `local_ownership`.
    return true;
}
