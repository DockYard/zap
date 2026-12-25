const std = @import("std");
const ir = @import("ir.zig");
const arc_liveness = @import("arc_liveness.zig");
const arc_ownership = @import("arc_ownership.zig");
const types_mod = @import("types.zig");
const uniqueness_signature = @import("uniqueness_signature.zig");
const uniqueness_fixpoint = @import("uniqueness_fixpoint.zig");
const uniqueness_interprocedural = @import("uniqueness_interprocedural.zig");
const uniqueness_decision = @import("uniqueness_decision.zig");
const elision = @import("memory/elision.zig");

const inline_walk_frame_capacity: usize = 64;
const inline_child_stream_capacity: usize = 16;

const InstructionStreamFrame = struct {
    stream: []const ir.Instruction,
    next_index: usize = 0,
};

fn InlineStack(comptime T: type, comptime inline_capacity: usize) type {
    return struct {
        inline_items: [inline_capacity]T = undefined,
        inline_len: usize = 0,
        spill: std.ArrayListUnmanaged(T) = .empty,

        const Self = @This();

        fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.spill.deinit(allocator);
        }

        fn clearRetainingCapacity(self: *Self) void {
            self.inline_len = 0;
            self.spill.clearRetainingCapacity();
        }

        fn len(self: *const Self) usize {
            return self.inline_len + self.spill.items.len;
        }

        fn append(self: *Self, allocator: std.mem.Allocator, item: T) std.mem.Allocator.Error!void {
            if (self.spill.items.len == 0 and self.inline_len < inline_capacity) {
                self.inline_items[self.inline_len] = item;
                self.inline_len += 1;
                return;
            }
            try self.spill.append(allocator, item);
        }

        fn get(self: *const Self, index: usize) T {
            std.debug.assert(index < self.len());
            if (index < self.inline_len) return self.inline_items[index];
            return self.spill.items[index - self.inline_len];
        }

        fn topPtr(self: *Self) *T {
            std.debug.assert(self.len() != 0);
            if (self.spill.items.len != 0) {
                return &self.spill.items[self.spill.items.len - 1];
            }
            return &self.inline_items[self.inline_len - 1];
        }

        fn pop(self: *Self) T {
            std.debug.assert(self.len() != 0);
            if (self.spill.items.len != 0) return self.spill.pop().?;
            self.inline_len -= 1;
            return self.inline_items[self.inline_len];
        }
    };
}

fn collectChildStreams(
    allocator: std.mem.Allocator,
    instr: *const ir.Instruction,
    child_streams: *InlineStack([]const ir.Instruction, inline_child_stream_capacity),
) std.mem.Allocator.Error!void {
    child_streams.clearRetainingCapacity();
    const ChildStreamCollector = struct {
        allocator: std.mem.Allocator,
        child_streams: *InlineStack([]const ir.Instruction, inline_child_stream_capacity),
        err: ?std.mem.Allocator.Error = null,

        fn onStream(ctx: *@This(), child: ir.ChildStream) void {
            if (ctx.err != null or child.stream.len == 0) return;
            ctx.child_streams.append(ctx.allocator, child.stream) catch |err| {
                ctx.err = err;
            };
        }
    };

    var collector = ChildStreamCollector{
        .allocator = allocator,
        .child_streams = child_streams,
    };
    ir.forEachChildStream(instr, &collector, ChildStreamCollector.onStream);
    if (collector.err) |err| return err;
}

// ============================================================
// Whole-program parameter-convention inference (Phase E.9).
//
// Pipeline placement:
//
//     ... → arc_liveness  (last-use side table)
//          → arc_param_convention  (THIS PASS — promotes .borrowed
//                                  to .owned where the program
//                                  agrees on consume semantics)
//               → arc_ownership   (classifier, reads param convention)
//                    → arc_verifier   (V7 — caller / callee agreement)
//                         → arc_drop_insertion
//                              → ...
//
// Why this pass exists:
//
// Phases A-E.8 fixed every retain/release imbalance the compiler can
// see in a single function. The only signal left is at function
// boundaries — specifically the case where a self-recursive callee
// produces a fresh ARC owner each iteration and tail-calls itself
// with that owner as one of its arguments. Under the borrow-by-
// default ABI, the caller emits a retain (`share_value`) and the
// callee emits no scope-exit release (the parameter is borrowed by
// the convention V4 enforces). Each iteration leaves +1 retain on
// the cell — for k-nucleotide's `count_kmers_loop`, that is exactly
// 8.75M leaked Map cells per run.
//
// The §4 plan calls for per-callee consume-mode metadata. The full
// Koka-style borrow inference is out of scope here; the focused rule
// implemented in this pass is sufficient to close the
// k-nucleotide leak while staying conservative for every other
// function in the program.
//
// Inference rule
// --------------
//
// For a function F and a parameter slot i whose default convention
// is `.borrowed` (i.e. the type is ARC-managed), promote
// `param_conventions[i]` to `.owned` IFF every condition holds:
//
//   1. F has at least one self-recursive call site (a `tail_call`
//      whose name equals F.name, OR a `call_named`/`call_direct`
//      that references F itself). The recursive site exercises the
//      consume convention from inside the same function, which is
//      the only case the inference covers.
//
//   2. EVERY self-recursive call site at slot i passes the argument
//      from a source that is dead at the call site. After Phase E.8
//      the recursive `tail_call`'s arg is fed by `move_value` (or a
//      `local_get` whose source's last use is the move site); the
//      pass treats both shapes as a "consume" signal.
//
//   3. EVERY non-recursive caller of F passes slot i at last use of
//      the source local. The pre-classifier IR shape for an ARC arg
//      is `share_value{shared, src}; call ... shared ...;
//      release{shared}` — when `last_use_map[src] == share_value
//      site`, the source is dead at the call.
//
// When all three hold, F's parameter slot i is marked `.owned`.
//   * Callee side: Phase B's drop-insertion filter releases the
//     parameter at every scope exit (the filter only skips locals
//     whose `param_conventions[i] == .borrowed`).
//   * Caller side: `arc_ownership` (Step 2) emits `move_value` for
//     the call argument and elides the matched `share_value` /
//     `release` pair, transferring ownership without bumping the
//     refcount.
//   * Verifier: V7 (Step 4) requires the caller's argument
//     convention to match the callee's parameter convention at every
//     call site.
//
// When ANY condition fails, the slot stays `.borrowed`. The
// inference is intentionally conservative — a wrong promotion to
// `.owned` is a soundness bug; a missed promotion costs an extra
// retain/release pair. Conservatism is correct.
//
// One case does not depend on the callers at all: a slot that one of
// F's own tail calls fills with a value that F owns. The frame that made
// the value is gone when the next round begins, so F has to own the slot
// (`ownSlotsFilledForTheNextRound`). A caller that still needs its value
// then hands over a reference of its own.
//
// ============================================================

/// Mutable view over a function's `param_conventions` so the
/// inference pass can refine entries in place. The slice in
/// `Function.param_conventions` is `[]const`; the pass's caller
/// (the compiler driver) uses `@constCast` to give us write access
/// at this seam, mirroring the existing pattern used by
/// `arc_drop_insertion` and `arc_liveness.writeBackConsumeModes`.
const MutableConventions = []ir.ParamConvention;

/// Run the inference pass across every function in `program`, which has to be
/// the whole program: who owns a slot depends on all callers of the function
/// and on whether anything takes it as a value.
///
/// `ownerships` provides per-function `ArcOwnership` (the output of
/// `arc_liveness.runProgramArcOwnership`). The inference reads
/// `last_use_map` to decide whether a non-recursive caller passes
/// at last use; without that map a caller's last-use status cannot
/// be determined and the slot stays `.borrowed` (safe default).
///
/// `type_store` is consulted to confirm a candidate parameter slot
/// is ARC-managed before promoting. Non-ARC slots default to
/// `.trivial` and never need consume-mode treatment.
///
/// The pass mutates `function.param_conventions` in place via
/// `@constCast`. After it runs, every function whose parameter
/// inference passed all three conditions has its convention
/// upgraded to `.owned`, and so has every slot that a function fills for
/// its own next round with a value of its own
/// (`ownSlotsFilledForTheNextRound`). The pass never demotes.
pub fn inferConventions(
    allocator: std.mem.Allocator,
    program: *ir.Program,
    ownerships: *arc_liveness.ProgramArcOwnership,
    type_store: *const types_mod.TypeStore,
    declared_caps: u64,
) !void {
    const clone_on_share = elision.reclamationModel(declared_caps) == .individual_no_refcount and
        elision.sharingStrategy(declared_caps) == .clone_on_share;

    // Pass 1: infer conventions on the program as-lowered.
    try runConventionInferenceFixpoint(allocator, program, ownerships);

    // Phase 4 (gap #302) — per-call-path ownership specialization.
    //
    // A self-recursive function over an indirect-storage recursive
    // struct (`chain_length`/`chain_sum`) carries ONE IR body that must
    // serve two distinct call instances under clone-on-share: a TOP
    // call entered with a value the caller only borrows (its source is
    // reused, so the IR builder hands the callee a fresh share-CLONE),
    // and the RECURSION which threads `node.next` deeper. Pass 1 leaves
    // such a function `.borrowed` whenever any caller fails the
    // at-last-use consume gate (the borrowed top entry), but that same
    // suppressed param release is the one that must free the recursion's
    // per-level clones — so they orphan (the gap #302 leak).
    //
    // ARC sidesteps this with a runtime refcount; clone-on-share has no
    // runtime signal, so ownership must be resolved STATICALLY per
    // call instance. The fix splits the leaking function into a second
    // `.owned`-ENTRY variant and retargets the recursion edge to it, so
    // the recursion MOVES `node.next` (no per-level clone) exactly like
    // the move-entry `chain_sum`. The original `.borrowed` variant is
    // preserved for the genuine borrowers (the top entry, escape
    // arguments). Gated on clone-on-share so ARC stays byte-identical.
    if (clone_on_share) {
        const created = try specializeRecursiveOwnershipVariants(allocator, program, ownerships);
        if (created) {
            // The new variants need their own last-use ownership table
            // before classification/verification/drop-insertion run.
            // Recompute over the grown program, then re-run inference so
            // the variants' own callees and any newly-unlocked
            // promotions converge.
            ownerships.deinit();
            ownerships.* = try arc_liveness.runProgramArcOwnership(allocator, program, type_store);
            try runConventionInferenceFixpoint(allocator, program, ownerships);
        }
    }
}

// ============================================================
// Gap #302 — per-call-path ownership specialization (clone-on-share).
// ============================================================

/// A function-slot pair identifying the leak signature: a self-recursive
/// function `F` whose ARC parameter slot `slot` stayed `.borrowed` after
/// Pass-1 inference AND whose self-recursion threads that slot via a
/// fresh `share_value` clone (the borrowed-entry + clone-recursion shape
/// that orphans per-level clones under clone-on-share).
const SpecializationCandidate = struct {
    function_index: usize,
    slot: usize,
};

/// Suffix appended to a leaking function's name to form its
/// `.owned`-entry variant. The variant is a structural sibling reached
/// only by the recursion edge; it never appears at a source call site,
/// so the synthetic name only needs to be unique within the program.
const owned_variant_suffix = "$owned302";

/// Create `.owned`-entry variants for every self-recursive function that
/// exhibits the gap-#302 leak signature, retarget the recursion edges to
/// them, and append the variants to `program.functions`. Returns true
/// when at least one variant was created (the caller then recomputes
/// ownership over the grown program).
///
/// Mechanism (see the `inferConventions` block comment for the why):
///   1. Identify candidates: `.borrowed` ARC slot + self-recursion that
///      passes that slot via a `share_value` clone.
///   2. For each candidate, deep-clone `F` into `F$owned` with the slot
///      flipped to `.owned` and a fresh `FunctionId`/name, and rewrite
///      `F$owned`'s OWN self-recursion to target `F$owned` (the owned
///      variant recurses into itself — move-entry all the way down).
///   3. Rewrite the ORIGINAL `F`'s self-recursion edge to target
///      `F$owned`, so the borrowed top entry's first descent crosses
///      into the move-entry variant and the clone cascade stops.
///
/// Convergence / mutual recursion: each candidate produces exactly one
/// owned sibling; the recursion retarget is a finite name rewrite. A
/// mutually-recursive group (A→B→A) would yield A$owned/B$owned with the
/// cross-edges rewritten in lockstep — the same finite construction. No
/// fixpoint is needed here because the variant set is bounded by the
/// candidate count; the subsequent `runConventionInferenceFixpoint`
/// re-run converges the conventions over the enlarged call graph.
fn specializeRecursiveOwnershipVariants(
    allocator: std.mem.Allocator,
    program: *ir.Program,
    ownerships: *const arc_liveness.ProgramArcOwnership,
) !bool {
    _ = ownerships;

    // Collect candidates first (a read-only scan), so the program slice
    // is not mutated mid-iteration.
    var candidates: std.ArrayListUnmanaged(SpecializationCandidate) = .empty;
    defer candidates.deinit(allocator);

    // Dedup by function name: a function may appear multiple times in
    // `program.functions` (per-struct lowering can emit copies with the
    // same name but distinct ids). We create exactly ONE variant per
    // (name, slot) and retarget the recursion edge in every copy, so
    // the synthesized variant name never collides.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    for (program.functions, 0..) |*function, fn_index| {
        // Only self-recursive functions can exhibit the clone cascade.
        if (!try functionIsSelfRecursive(allocator, function)) continue;
        for (function.param_conventions, 0..) |conv, slot| {
            if (conv != .borrowed) continue;
            if (!try selfRecursionClonesSlot(allocator, function, slot)) continue;
            // Dedup on (name, slot) so duplicate copies of the same
            // function don't each spawn a same-named variant.
            const key = try std.fmt.allocPrint(allocator, "{s}#{d}", .{ function.name, slot });
            const gop = try seen.getOrPut(allocator, key);
            if (gop.found_existing) {
                allocator.free(key);
                continue;
            }
            try candidates.append(allocator, .{ .function_index = fn_index, .slot = slot });
        }
    }

    if (candidates.items.len == 0) return false;

    // Compute a fresh FunctionId base = max existing id + 1.
    var next_id: ir.FunctionId = 0;
    for (program.functions) |function| {
        if (function.id >= next_id) next_id = function.id + 1;
    }

    // Build the owned variants. We must capture the original function
    // names BEFORE growing the slice (a realloc invalidates pointers,
    // but the name slices themselves are owned by the arena and stable).
    const original_len = program.functions.len;
    var variants: std.ArrayListUnmanaged(ir.Function) = .empty;
    defer variants.deinit(allocator);

    // Mutable view of the existing functions for the recursion-edge
    // rewrite on the originals.
    const existing: []ir.Function = @constCast(program.functions);

    for (candidates.items) |cand| {
        const original = &existing[cand.function_index];
        // Capture the original identity BEFORE any rewrite mutates it.
        const from_name = original.name;
        const from_local = original.local_name;
        const from_id = original.id;

        var variant = try ir.cloneFunctionDeep(allocator, original.*);
        variant.id = next_id;
        next_id += 1;
        // Distinct mangled name for the owned-entry variant.
        variant.name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ from_name, owned_variant_suffix });
        if (variant.local_name.len != 0) {
            variant.local_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ from_local, owned_variant_suffix });
        }
        // Flip the leaking slot to `.owned` so the callee frees its
        // (moved-in) argument at scope exit.
        const variant_conventions: MutableConventions = @constCast(variant.param_conventions);
        variant_conventions[cand.slot] = .owned;

        // The owned variant recurses into ITSELF (move-entry all the way
        // down). Rewrite every self-recursion call inside the variant
        // from the ORIGINAL name(s) to the variant name(s).
        retargetSelfRecursion(variant.body, from_name, from_local, from_id, variant.name, variant.local_name, variant.id);

        // The ORIGINAL (borrowed) variant's recursion edge now crosses
        // into the owned variant: rewrite its self-recursion calls to
        // target the variant. A function may appear multiple times in
        // `existing` (per-struct duplicate copies sharing a name); every
        // copy that names `from_name`/`from_local`/`from_id` must be
        // retargeted so no borrowed copy keeps the leaking self-edge.
        for (existing) |*copy| {
            if (nameMatches(copy.name, from_name, from_local) or copy.id == from_id) {
                retargetSelfRecursion(copy.body, from_name, from_local, from_id, variant.name, variant.local_name, variant.id);
            }
        }

        try variants.append(allocator, variant);
    }

    // Grow `program.functions` to hold the originals + variants.
    const grown = try allocator.alloc(ir.Function, original_len + variants.items.len);
    @memcpy(grown[0..original_len], existing[0..original_len]);
    @memcpy(grown[original_len..], variants.items);
    program.functions = grown;
    return variants.items.len > 0;
}

/// Does `function` contain a self-recursive call (by name or id)?
fn functionIsSelfRecursive(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
) std.mem.Allocator.Error!bool {
    const Probe = struct {
        name: []const u8,
        local_name: []const u8,
        id: ir.FunctionId,
        found: bool,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (self.found) return;
            if (callTargetsFunction(instr, self.name, self.local_name, self.id)) self.found = true;
        }
    };
    var probe = Probe{ .name = function.name, .local_name = function.local_name, .id = function.id, .found = false };
    try ir.forEachInstruction(allocator, function, &probe, Probe.visit);
    return probe.found;
}

/// Does the self-recursion of `function` thread parameter `slot` via the
/// recursive-struct DESCENT shape that orphans under clone-on-share?
///
/// The precise signature (matching `chain_length`/`chain_sum`): a
/// self-recursive call whose argument for `slot` is a `share_value`
/// clone whose source traces (through the IR-builder alias forms) to a
/// `field_get` whose object traces to a `param_get index=slot`. In other
/// words, the recursion descends into a FIELD of the very parameter it
/// is recursing on (`f(node.next)`), and clone-on-share lowers that
/// borrowed descent as a deep clone that orphans per level.
///
/// This is deliberately narrow: it EXCLUDES accumulator recursions
/// (combinators — the threaded value is not a field of the recursing
/// param), tail-recursive loop bodies (no per-level clone), and any
/// recursion whose argument is an external value. Only the
/// indirect-storage recursive-struct walker matches.
fn selfRecursionClonesSlot(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    slot: usize,
) std.mem.Allocator.Error!bool {
    const Probe = struct {
        name: []const u8,
        local_name: []const u8,
        id: ir.FunctionId,
        slot: usize,
        function: *const ir.Function,
        allocator: std.mem.Allocator,
        found: bool,
        err: ?std.mem.Allocator.Error = null,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (self.found or self.err != null) return;
            if (!callTargetsFunction(instr, self.name, self.local_name, self.id)) return;
            const args = callArgsOf(instr) orelse return;
            if (self.slot >= args.len) return;
            if (recursionArgIsParamFieldClone(self.allocator, self.function, args[self.slot], self.slot) catch |err| {
                self.err = err;
                return;
            }) self.found = true;
        }
    };
    var probe = Probe{
        .name = function.name,
        .local_name = function.local_name,
        .id = function.id,
        .slot = slot,
        .function = function,
        .allocator = allocator,
        .found = false,
    };
    try ir.forEachInstruction(allocator, function, &probe, Probe.visit);
    if (probe.err) |err| return err;
    return probe.found;
}

/// True when `arg_local` is a `share_value` clone whose source resolves
/// (through alias forms) to a `field_get` whose object resolves to a
/// `param_get index=slot` — the recursive-struct field descent.
fn recursionArgIsParamFieldClone(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    arg_local: ir.LocalId,
    slot: usize,
) std.mem.Allocator.Error!bool {
    // `arg_local` must be the dest of a `share_value` (the clone).
    const share_source = (try shareValueSourceOf(allocator, function, arg_local)) orelse return false;
    // The clone source must resolve to a `field_get` (a field extract).
    const field_object = (try fieldGetObjectOf(allocator, function, try resolveAliasRoot(allocator, function, share_source))) orelse return false;
    // The field's object must resolve to `param_get index=slot`.
    return (try paramGetIndexOf(allocator, function, try resolveAliasRoot(allocator, function, field_object))) == slot;
}

/// If `local_id` is the dest of a `share_value`, return its source.
fn shareValueSourceOf(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!?ir.LocalId {
    const Probe = struct {
        target: ir.LocalId,
        result: ?ir.LocalId,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (self.result != null) return;
            if (instr.* == .share_value and instr.share_value.dest == self.target) self.result = instr.share_value.source;
        }
    };
    var probe = Probe{ .target = local_id, .result = null };
    try ir.forEachInstruction(allocator, function, &probe, Probe.visit);
    return probe.result;
}

/// If `local_id` is the dest of a `field_get`, return its object local.
fn fieldGetObjectOf(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!?ir.LocalId {
    const Probe = struct {
        target: ir.LocalId,
        result: ?ir.LocalId,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (self.result != null) return;
            if (instr.* == .field_get and instr.field_get.dest == self.target) self.result = instr.field_get.object;
        }
    };
    var probe = Probe{ .target = local_id, .result = null };
    try ir.forEachInstruction(allocator, function, &probe, Probe.visit);
    return probe.result;
}

/// If `local_id` is the dest of a `param_get`, return its index.
fn paramGetIndexOf(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!?usize {
    const Probe = struct {
        target: ir.LocalId,
        result: ?usize,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (self.result != null) return;
            if (instr.* == .param_get and instr.param_get.dest == self.target) self.result = @intCast(instr.param_get.index);
        }
    };
    var probe = Probe{ .target = local_id, .result = null };
    try ir.forEachInstruction(allocator, function, &probe, Probe.visit);
    return probe.result;
}

/// Resolve a local through the IR-builder alias forms (`local_get`,
/// `borrow_value`, `copy_value`, `move_value`) to its root. Note:
/// `share_value` is intentionally NOT followed here (it is the clone
/// boundary we anchor on separately).
fn resolveAliasRoot(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!ir.LocalId {
    var current = local_id;
    var hops: usize = 0;
    while (hops < 16) : (hops += 1) {
        const next = (try aliasRootStep(allocator, function, current)) orelse break;
        current = next;
    }
    return current;
}

fn aliasRootStep(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!?ir.LocalId {
    const Probe = struct {
        target: ir.LocalId,
        result: ?ir.LocalId,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (self.result != null) return;
            self.result = switch (instr.*) {
                .local_get => |lg| if (lg.dest == self.target) lg.source else null,
                .borrow_value => |bv| if (bv.dest == self.target) bv.source else null,
                .copy_value => |cv| if (cv.dest == self.target) cv.source else null,
                .move_value => |mv| if (mv.dest == self.target) mv.source else null,
                else => null,
            };
        }
    };
    var probe = Probe{ .target = local_id, .result = null };
    try ir.forEachInstruction(allocator, function, &probe, Probe.visit);
    return probe.result;
}

/// Return the args slice of any call-shaped instruction, or null.
fn callArgsOf(instr: *const ir.Instruction) ?[]const ir.LocalId {
    return switch (instr.*) {
        .call_named => |c| c.args,
        .call_direct => |c| c.args,
        .tail_call => |c| c.args,
        .try_call_named => |c| c.args,
        .call_builtin => |c| c.args,
        else => null,
    };
}

/// Does `instr` call the function identified by (`name`, `local_name`,
/// `id`)? Handles by-name calls (`call_named`/`tail_call`/
/// `try_call_named`) and by-id calls (`call_direct`).
fn callTargetsFunction(
    instr: *const ir.Instruction,
    name: []const u8,
    local_name: []const u8,
    id: ir.FunctionId,
) bool {
    return switch (instr.*) {
        .call_named => |c| nameMatches(c.name, name, local_name),
        .tail_call => |c| nameMatches(c.name, name, local_name),
        .try_call_named => |c| nameMatches(c.name, name, local_name),
        .call_direct => |c| c.function == id,
        else => false,
    };
}

fn nameMatches(candidate: []const u8, name: []const u8, local_name: []const u8) bool {
    if (std.mem.eql(u8, candidate, name)) return true;
    if (local_name.len != 0 and std.mem.eql(u8, candidate, local_name)) return true;
    return false;
}

/// Rewrite every self-recursion call within `blocks` (recursively, into
/// nested streams) that targets (`from_name`/`from_local`/`from_id`) so
/// it instead targets (`to_name`/`to_local`/`to_id`). Mutates the
/// instruction slices in place — they were freshly allocated by
/// `cloneFunctionDeep` (variant) or are `@constCast`-able pipeline IR
/// (original).
fn retargetSelfRecursion(
    blocks: []const ir.Block,
    from_name: []const u8,
    from_local: []const u8,
    from_id: ir.FunctionId,
    to_name: []const u8,
    to_local: []const u8,
    to_id: ir.FunctionId,
) void {
    for (blocks) |block| {
        retargetStream(@constCast(block.instructions), from_name, from_local, from_id, to_name, to_local, to_id);
    }
}

fn retargetStream(
    stream: []ir.Instruction,
    from_name: []const u8,
    from_local: []const u8,
    from_id: ir.FunctionId,
    to_name: []const u8,
    to_local: []const u8,
    to_id: ir.FunctionId,
) void {
    for (stream) |*instr| {
        switch (instr.*) {
            .call_named => |*c| {
                if (nameMatches(c.name, from_name, from_local)) {
                    c.name = if (nameUsedLocal(c.name, from_name)) to_name else to_local;
                }
            },
            .tail_call => |*c| {
                if (nameMatches(c.name, from_name, from_local)) {
                    c.name = if (nameUsedLocal(c.name, from_name)) to_name else to_local;
                }
            },
            .try_call_named => |*c| {
                if (nameMatches(c.name, from_name, from_local)) {
                    c.name = if (nameUsedLocal(c.name, from_name)) to_name else to_local;
                }
            },
            .call_direct => |*c| {
                if (c.function == from_id) c.function = to_id;
            },
            else => {},
        }
        // Recurse into nested instruction streams, mirroring
        // `ir.forEachInstructionChildren`'s structural coverage.
        retargetNestedStreams(instr, from_name, from_local, from_id, to_name, to_local, to_id);
    }
}

/// Pick the destination name that matches which form the call used: when
/// the call referenced the qualified `name`, keep using the qualified
/// variant name; otherwise it referenced `local_name` and we use the
/// variant's local name. (`from_name` is the qualified name.)
fn nameUsedLocal(candidate: []const u8, qualified_name: []const u8) bool {
    return std.mem.eql(u8, candidate, qualified_name);
}

/// Mutable analog of `ir.forEachInstructionChildren`: recurse into every
/// nested instruction stream a structured instruction carries and rewrite
/// self-recursion edges inside them.
fn retargetNestedStreams(
    instr: *ir.Instruction,
    from_name: []const u8,
    from_local: []const u8,
    from_id: ir.FunctionId,
    to_name: []const u8,
    to_local: []const u8,
    to_id: ir.FunctionId,
) void {
    const R = struct {
        fn go(
            s: []const ir.Instruction,
            fnm: []const u8,
            flo: []const u8,
            fid: ir.FunctionId,
            tnm: []const u8,
            tlo: []const u8,
            tid: ir.FunctionId,
        ) void {
            retargetStream(@constCast(s), fnm, flo, fid, tnm, tlo, tid);
        }
    };
    switch (instr.*) {
        .if_expr => |ie| {
            R.go(ie.then_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            R.go(ie.else_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .case_block => |cb| {
            R.go(cb.pre_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            for (cb.arms) |arm| {
                R.go(arm.cond_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
                R.go(arm.body_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            }
            R.go(cb.default_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .switch_literal => |sl| {
            for (sl.cases) |c| R.go(c.body_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            R.go(sl.default_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .switch_return => |sr| {
            for (sr.cases) |c| R.go(c.body_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            R.go(sr.default_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .union_switch => |us| {
            for (us.cases) |c| R.go(c.body_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            // Catch-all `_` prong, previously skipped.
            if (us.has_else) R.go(us.else_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .union_switch_return => |usr| {
            for (usr.cases) |c| R.go(c.body_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .try_call_named => |tc| {
            R.go(tc.handler_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            R.go(tc.success_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .guard_block => |gb| {
            R.go(gb.body, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        .optional_dispatch => |od| {
            R.go(od.nil_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
            R.go(od.struct_instrs, from_name, from_local, from_id, to_name, to_local, to_id);
        },
        else => {},
    }
}

/// Run the convention-inference fixpoint (indices → lift set → monotone
/// promotion → side-channel stash) once over `program`. Idempotent and
/// monotone: re-running after the program grows only adds `.owned`
/// promotions, never demotes.
fn runConventionInferenceFixpoint(
    allocator: std.mem.Allocator,
    program: *ir.Program,
    ownerships: *const arc_liveness.ProgramArcOwnership,
) !void {
    // Build a quick lookup: function-name → FunctionId. Used by call
    // sites that reference callees by name (call_named, tail_call) to
    // resolve back to the function's parameter conventions slot.
    var name_to_id: std.StringHashMapUnmanaged(ir.FunctionId) = .empty;
    defer name_to_id.deinit(allocator);
    for (program.functions) |func| {
        // Both `function.name` and `function.local_name` may appear in
        // call sites depending on whether the call resolves the named
        // function or its struct-qualified form. Index both shapes so
        // the lookup hits regardless of which form the caller emitted.
        try name_to_id.put(allocator, func.name, func.id);
        if (func.local_name.len != 0) {
            // The local-name index is best-effort: a collision between
            // two different functions with the same local_name (across
            // structs) would cost the inference a missed promotion,
            // never a wrong one. The conservative outcome is acceptable
            // because Step 4's V7 catches any erroneous propagation.
            const gop = try name_to_id.getOrPut(allocator, func.local_name);
            if (!gop.found_existing) gop.value_ptr.* = func.id;
        }
    }

    // Build the call-site index: for each function id, accumulate the
    // call sites that target it. Each site carries enough info to
    // answer "is the source local at last use?" — we record the
    // function the call is *inside* (so we can look up its
    // ArcOwnership), the call args, and a tag describing the call
    // shape so the consume check can route correctly.
    var sites_by_target = SitesByTarget.init(allocator);
    defer sites_by_target.deinit();

    for (program.functions) |*caller_func| {
        try collectCallSites(
            allocator,
            caller_func,
            &name_to_id,
            &sites_by_target,
        );
    }

    // Build a function-id → function-pointer index so the consume
    // check can resolve a `CallSite.enclosing_function_id` back to
    // the caller's IR body. The caller's body is needed to verify
    // the uniqueness soundness check: a parameter slot that is re-fetched
    // via a later `param_get` is NOT at last-use at any earlier
    // share_value site, even if the share's specific source
    // LocalId happens to be dead afterwards.
    var function_index: std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function) = .empty;
    defer function_index.deinit(allocator);
    for (program.functions) |*func| {
        try function_index.put(allocator, func.id, func);
    }

    // Phase 1.3 chain-consistency audit (research2.md §1.5).
    //
    // Compute the uniqueness_signature fixpoint over the call graph. For each
    // function-slot pair (F, i), `lift_set` records whether the slot
    // is safe to promote BEYOND the borrowed-source veto. A slot is
    // lift-eligible iff:
    //
    //   1. `Sig(F, i) ∈ {CU, PU}` per the uniqueness_signature fixpoint.
    //   2. The local def-use chain at every call site to F-slot-i is
    //      consume-mode (last-use checks + chain-walk pass).
    //   3. EVERY call site's chain root, when it terminates at a
    //      `param_get` of a caller's parameter slot, terminates at a
    //      slot that is ALSO lift-eligible (the chain consistency
    //      property — promoting F.i without lifting the chain root
    //      would produce a double-release at runtime).
    //
    // The audit iterates a monotone fixpoint: a slot, once eligible,
    // stays eligible. Termination is bounded by the program's slot
    // count.
    //
    // This audit STRICTLY widens the existing `inferConventions`: a
    // slot that is lift-eligible may bypass the borrowed-source veto
    // (line 855-868) when its alias chain root is a `param_get` of a
    // caller's `.borrowed` slot — but only when that caller slot is
    // itself lift-eligible. The chain consistency guarantees that
    // promoting `(F, i)` to `.owned` will be matched by promoting
    // every parent slot in lockstep, so the runtime ABI invariant
    // ("if the callee owns +1, the caller owns a +1 to give") holds.
    var signatures = try uniqueness_fixpoint.computeSignaturesWithOwnership(allocator, program, ownerships);
    defer signatures.deinit(allocator);

    var lift_set = try computeLiftSet(
        allocator,
        program,
        &signatures,
        &sites_by_target,
        ownerships,
        &function_index,
        &name_to_id,
    );
    defer lift_set.deinit(allocator);

    // Veto set for indirectly-invocable functions (audit finding
    // arc-param--02). A parameter slot is promoted to `.owned` only when
    // EVERY non-recursive caller passes it at last use; on promotion
    // drop-insertion releases the parameter at every scope exit. But a
    // function taken as a VALUE (`make_closure` / funcref), reached via
    // `call_dispatch`, or the program entry point can be invoked by an
    // indirect caller that keeps the borrow ABI (share + release) on the
    // caller side — `arc_ownership`'s consume-site rewriter only adjusts
    // `call_named`/`call_direct`/`try_call_named` sites — so promoting
    // such a function's slot nets one extra release per indirect call
    // (refcount underflow → double-free/use-after-free under ARC, or
    // premature free under tracking managers). We therefore refuse to
    // promote ANY parameter slot of a value-escaping function. This is
    // the SAME `ir.collectValueEscapingFunctions` set the interprocedural
    // uniqueness fixpoint demotes, so the caller/callee retain-release
    // contracts agree across both analyses.
    var escaping = try ir.collectValueEscapingFunctions(allocator, program);
    defer escaping.deinit(allocator);

    // Phase L1 — caller-independent promotion of owned-mutating
    // wrapper receivers whose runtime honors the consume contract.
    //
    // The main fixpoint below promotes a slot only when EVERY caller
    // passes the argument at last use (plus a consume-side anchor).
    // That caller gate is the right conservatism for general callees,
    // but it systematically pins the monomorphized `lib/list.zap` and
    // `lib/map.zap` wrappers (`List.set` / `push` / `pop` / `append`,
    // `Map.put` / `delete` / `merge`): they are non-recursive leaves,
    // so the self-recursion promotion never fires, and a single
    // caller that re-reads its receiver in a later argument
    // (fannkuch-redux's `shift_left`:
    // `p = List.set(p, index, List.get(p, index + 1))` reads `p`
    // again while evaluating the third argument) keeps the wrapper
    // `.borrowed` for the WHOLE program. A `.borrowed` receiver
    // forces the classifier to manufacture a `copy_value` +
    // persistent-`retain` owner to feed the owned-consuming builtin,
    // so the runtime sees refcount >= 2, `mutationMayMoveInPlace()`
    // reports false, and EVERY hot-loop mutation clones — the
    // fannkuch-redux 30x-slower-than-C regression (and its Map twin,
    // the k-nucleotide always-clone dictionary loop).
    //
    // For these wrappers the caller gate is unnecessary; see
    // `paramConsumedOnlyByOwnedMutatingReceiver` for the promotion
    // conditions and the caller-independence soundness argument, and
    // `consumeHonoringOwnedMutatingBuiltinSlot` for why the rule is
    // scoped to builtins whose runtime consumes the moved-in receiver
    // reference on every path.
    //
    // The value-escaping veto applies here exactly as in the main
    // fixpoint: an indirect caller (closure value, dispatch, entry
    // point) keeps the borrow ABI on the caller side, which an
    // `.owned` callee would over-release (audit finding
    // arc-param--02).
    //
    // This runs BEFORE the main fixpoint so the promoted wrapper
    // slots serve as already-`.owned` anchors
    // (`streamHasOwnedZapCalleeConsumingAlias`'s Phase 2.3 check) for
    // the chain-consistency machinery in the same inference run.
    for (program.functions, 0..) |_, func_index| {
        const function: *ir.Function = @constCast(&program.functions[func_index]);
        if (escaping.contains(function.id)) continue;
        const conventions: MutableConventions = @constCast(function.param_conventions);
        for (conventions, 0..) |conv, slot_index| {
            if (conv != .borrowed) continue;
            if (!try paramConsumedOnlyByOwnedMutatingReceiver(allocator, function, slot_index)) continue;
            conventions[slot_index] = .owned;
        }
    }

    // Fixpoint iteration: a callee's slot can be promoted only when every
    // caller's source local satisfies the consume gates, including the
    // borrowed-source veto (the chain root must NOT be a `param_get` of
    // the caller's `.borrowed` parameter — UNLESS the audit has marked
    // that parameter slot as lift-eligible). Promoting one function's
    // slot from `.borrowed` to `.owned` can unlock promotions in the
    // functions that pass through that slot. Iterate until no more
    // promotions occur.
    //
    // The pass never demotes — only `.borrowed` → `.owned`. Termination
    // is guaranteed by the bounded total number of `.borrowed` slots
    // across the program.
    var changed = true;
    var iteration: u32 = 0;
    const max_iterations: u32 = 64;
    while (changed and iteration < max_iterations) : (iteration += 1) {
        changed = false;
        for (program.functions, 0..) |_, func_index| {
            const function: *ir.Function = @constCast(&program.functions[func_index]);
            if (try ownSlotsFilledForTheNextRound(allocator, function, &escaping)) changed = true;
            // Indirectly-invocable functions are never promoted: an
            // unseen indirect caller may pass a value it still owns or
            // shares, so an `.owned` callee ABI would over-release it
            // (audit finding arc-param--02). Leaving every slot
            // `.borrowed` keeps the borrow contract on both sides.
            if (escaping.contains(function.id)) continue;
            const before = countOwnedSlots(function);
            try evaluateFunction(
                allocator,
                function,
                &sites_by_target,
                ownerships,
                &function_index,
                &lift_set,
                &name_to_id,
                program,
            );
            const after = countOwnedSlots(function);
            if (after > before) changed = true;
        }
    }

    // Side-channel-stash promotion (recoverable-raise ownership transfer).
    //
    // The uniqueness-gated audit above DELIBERATELY refuses to lift a
    // parameter slot that escapes its function (`computeLiftSet` condition
    // 1: a slot whose uniqueness signature `aliases`/`top` cannot be proven
    // uniquely owned). That veto is correct for the GENERAL escape — an
    // escaped parameter the function does not also drop would double-free
    // if the caller transferred ownership in.
    //
    // The recoverable-raise stash is the ONE escape that IS a sound
    // ownership transfer: `Kernel.recoverable_raise(box)` moves the boxed
    // `Error` into the thread-local side-channel, and the matching owner is
    // recovered — in a DIFFERENT scope — by `Kernel.take_recoverable_raise`
    // (an `.owned` result). Exactly one net owner exists across the
    // transfer, so the `lib/kernel.zap` wrapper that forwards its boxed
    // parameter straight into that consuming `:zig.` stash builtin MUST
    // have an `.owned` slot: the caller transfers the box in (no caller
    // scope-exit release; the box arg is lowered `.move` by
    // `hir.buildRecoverableRaise`) and the recovered box becomes the sole
    // owner that drops the inner once.
    //
    // This is the ONLY drop-count model correct under BOTH managers. Under
    // `Memory.ARC` a `.borrowed` wrapper claim-retains the box for the
    // side-channel, which an extra caller release then balances; under
    // `Memory.Tracking` (no refcounts, `munmap`'d free pages) the
    // claim-retain is elided, so that extra caller release frees the inner
    // and the recovered drop double-frees it (segfault). Transferring
    // ownership removes the claim-retain and leaves exactly one drop site on
    // both managers. The promotion is structural
    // (forwards-param-into-side-channel-stash), never keyed on the wrapper's
    // mangled name.
    for (program.functions, 0..) |_, func_index| {
        const function: *ir.Function = @constCast(&program.functions[func_index]);
        // Same indirectly-invocable veto as the main fixpoint: a
        // value-escaping function's `.owned` ABI would be over-released
        // by an unseen indirect caller (audit finding arc-param--02).
        if (escaping.contains(function.id)) continue;
        const conventions: MutableConventions = @constCast(function.param_conventions);
        for (conventions, 0..) |conv, slot_index| {
            if (conv != .borrowed) continue;
            if (!try arc_liveness.functionForwardsParamIntoSideChannelStash(allocator, function, slot_index)) continue;
            conventions[slot_index] = .owned;
        }
    }
}

/// Makes `function` the owner of each slot that one of its own tail calls
/// fills with a value of the function's own, and says whether there was one.
///
/// The next round is the only one that can give such a value back: the frame
/// that made it is gone. So this does not depend on the callers. One that
/// still needs its value hands over a reference of its own
/// (`arc_ownership.rewriteOwnedConsumeSites`). A call through a value can do
/// nothing but lend, though, and neither can one of a function that says
/// itself that it only borrows the parameter. There the function adopts what
/// it gets in such a slot, before its loop starts.
fn ownSlotsFilledForTheNextRound(
    allocator: std.mem.Allocator,
    function: *ir.Function,
    escaping: *const ir.ValueEscapingFunctions,
) error{OutOfMemory}!bool {
    const conventions: MutableConventions = @constCast(function.param_conventions);
    var changed = false;
    while (try arc_ownership.lentSlotFilledWithAnOwnValue(allocator, function)) |slot| {
        const declared_borrowed = slot < function.params.len and function.params[slot].ownership_explicit and
            function.params[slot].ownership == .borrowed;
        if (declared_borrowed or escaping.contains(function.id)) {
            conventions[slot] = .adopted;
            function.loopify = true;
        } else {
            conventions[slot] = .owned;
        }
        changed = true;
    }
    return changed;
}

/// Set of `(FunctionId, slot)` pairs that have passed the chain-
/// consistency audit and are eligible to bypass the borrowed-source
/// veto in `siteConsumesSlot`.
///
/// Keyed by a packed `u64` of `(function_id << 32) | slot`. This is a
/// set, not a map — membership is the only signal.
const LiftSet = std.AutoHashMapUnmanaged(u64, void);

/// Pack a `(FunctionId, slot)` pair into a `u64` key. Slot is stored
/// in the low 32 bits; function id in the high 32 bits.
fn liftKey(function_id: ir.FunctionId, slot_index: usize) u64 {
    return (@as(u64, @intCast(function_id)) << 32) | @as(u64, @intCast(slot_index));
}

fn liftSetContains(lift_set: *const LiftSet, function_id: ir.FunctionId, slot_index: usize) bool {
    return lift_set.contains(liftKey(function_id, slot_index));
}

/// Compute the set of `(FunctionId, slot)` pairs that pass the
/// chain-consistency audit. The audit iterates a monotone fixpoint —
/// a slot, once eligible, never gets removed.
///
/// The audit's three conditions on `(F, i)`:
///
///   1. `Sig(F, i) ∈ {CU, PU}`. Slots whose signature is `aliases`
///      or `top` cannot be lifted: aliasing means the parameter
///      escapes the function (a tuple component or closure capture),
///      top means we can't prove uniqueness. Either way, the runtime
///      assumption that the cell is uniquely owned would be violated.
///
///   2. EVERY call site to F's slot i has a "consume-mode" local
///      def-use chain in the caller (the same check
///      `siteConsumesSlot` already performs MINUS the borrowed-source
///      veto). If any call site's local check fails, F.i can't be
///      lifted via the chain regardless.
///
///   3. EVERY call site's alias-chain root, when it is a `param_get`
///      of caller `C` slot `j`, has `(C, j)` ALSO in the lift set.
///      This is the chain-consistency property: promoting `F.i` to
///      `.owned` adds a callee scope-exit drop for the parameter; if
///      `(C, j)` is NOT lifted, `C` retains its `.borrowed` ABI and
///      its retain around the call to `F` is NOT elided — producing
///      a double release.
fn computeLiftSet(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    signatures: *const uniqueness_signature.ProgramSignatures,
    sites_by_target: *const SitesByTarget,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    function_index: *const std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function),
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
) !LiftSet {
    // Phase 1.3 chain-consistency audit (conservative monotone-up).
    // A candidate enters lift_set only when every chain dependency
    // is already in the set OR ends at a non-borrowed source. This
    // handles self-recursion and "anchored" slots (those whose body
    // forwards into an owned-mutating builtin or an already-promoted
    // Zap callee).
    //
    // The conservative pass cannot bootstrap mutually-recursive PU
    // chains (e.g., fannkuch's advance_perm/2 ↔ rotate_loop/1):
    // each slot's chain-consistency dependency is on the OTHER, so
    // neither enters the set first. Phase 2.4 follows the
    // conservative pass with two additional stages:
    //
    //   1. Optimistic SCC-bootstrap: a monotone-DOWN audit that
    //      starts from "all borrowed ARC slots are candidates" and
    //      removes those that fail audit conditions under the
    //      current candidate set. This admits mutual-recursion
    //      chains because the audit's chain-consistency check
    //      observes both inter-dependent slots simultaneously in
    //      the candidate set.
    //
    //   2. uniqueness pre-flight check: tentatively promote the candidate
    //      set's slots to `.owned` in `program.functions[*].param_conventions`,
    //      run the program-level uniqueness fixpoint
    //      (`uniqueness_interprocedural.analyzeProgram`), and prune any
    //      candidate whose slot the fixpoint demotes to non-unique.
    //      This mirrors what `arc_verifier::runUniquenessCheck` will check after
    //      the rewriter fires; if a candidate's body-level dataflow
    //      destroys uniqueness (via copy_value, share_value, or any
    //      other demoting operation the audit doesn't model),
    //      the uniqueness fixpoint catches it pre-emptively.
    //
    // Pruning a candidate may unblock OR re-block other candidates
    // (a removed candidate reduces the set used as the SCC anchor;
    // uniqueness may demote different slots in the next iteration). Iterate
    // (1) and (2) until a fixed point: the surviving set is the
    // uniqueness-verifier-aligned lift_set by construction.
    var lift_set: LiftSet = .empty;
    errdefer lift_set.deinit(allocator);

    // Stage 0: existing conservative monotone-up. Anything this
    // accepts is unconditionally uniqueness-sound (it always was — the
    // conservative scheme only ever admits chains whose roots end
    // at fresh allocations or already-`.owned` parents).
    var changed = true;
    var iteration: u32 = 0;
    const max_iterations: u32 = 64;
    while (changed and iteration < max_iterations) : (iteration += 1) {
        changed = false;
        for (program.functions) |*function| {
            for (function.param_conventions, 0..) |conv, slot_index| {
                if (conv != .borrowed) continue;
                if (liftSetContains(&lift_set, function.id, slot_index)) continue;
                if (!try slotPassesAuditConditions(
                    allocator,
                    function,
                    slot_index,
                    signatures,
                    sites_by_target,
                    ownerships,
                    function_index,
                    &lift_set,
                    name_to_id,
                    program,
                )) continue;
                try lift_set.put(allocator, liftKey(function.id, slot_index), {});
                changed = true;
            }
        }
    }

    // Stage 1+2: optimistic SCC-bootstrap + uniqueness pre-flight pruning.
    // Iterate the (candidate-generation, uniqueness-prune) pair until the
    // surviving set is stable.
    var preflight_iter: u32 = 0;
    const max_preflight_iter: u32 = 16;
    while (preflight_iter < max_preflight_iter) : (preflight_iter += 1) {
        // Generate optimistic candidates by relaxing the bootstrap
        // constraint: any borrowed ARC slot whose audit conditions
        // hold UNDER THE CURRENT lift_set is a candidate. SCC
        // partners enter the set together when they BOTH pass under
        // the optimistic seeding (every borrowed slot is a candidate
        // initially; iteratively prune those that fail).
        var candidates: LiftSet = .empty;
        defer candidates.deinit(allocator);
        try seedOptimisticCandidates(allocator, program, &lift_set, &candidates);
        try pruneOptimisticCandidates(
            allocator,
            program,
            signatures,
            sites_by_target,
            ownerships,
            function_index,
            name_to_id,
            &lift_set,
            &candidates,
        );

        // No new candidates beyond the conservative set — done.
        if (candidates.count() == 0) break;

        // uniqueness pre-flight: tentatively promote candidates' slots to
        // `.owned` in `param_conventions`, run uniqueness program-level
        // fixpoint that simulates the post-rewrite IR (share_value
        // at owned-arg sites is treated as move_value), restore
        // conventions, and intersect candidates with surviving
        // (unique-on-entry) slots.
        //
        // The simulation must also tentatively promote slots already
        // approved by the conservative `lift_set` (Stage 0). Those slots
        // WILL be promoted by `evaluateFunction` in the final fixpoint,
        // so the simulation must reflect the post-`evaluateFunction`
        // state — otherwise SCC partners further down the chain (e.g.
        // helper-of-helper functions whose chain root terminates at a
        // `lift_set` slot in a caller) will see the caller's slot as
        // `.borrowed`, the caller's `param_get` will lower as non-
        // unique under `isUniqueOnEntry`, and the share_value→move_value
        // simulation will read a non-unique source. The result is
        // false demotions on the SCC's interior slots even though the
        // post-promotion runtime ABI is sound.
        var survivors: LiftSet = .empty;
        defer survivors.deinit(allocator);
        try liftSetSurvivesUniquenessCheck(allocator, program, signatures, ownerships, &lift_set, &candidates, &survivors);

        // Merge survivors into the main lift_set.
        const before_count = lift_set.count();
        var iter = survivors.iterator();
        while (iter.next()) |entry| {
            try lift_set.put(allocator, entry.key_ptr.*, {});
        }
        const after_count = lift_set.count();

        // Stable: no new survivors added this round.
        if (after_count == before_count) break;
    }

    return lift_set;
}

/// Stage 1 (Phase 2.4): seed the optimistic candidate set with every
/// borrowed ARC parameter slot in the program that ISN'T already in
/// `lift_set`. The candidate set is the upper bound; subsequent
/// pruning removes slots that fail the audit conditions.
fn seedOptimisticCandidates(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    lift_set: *const LiftSet,
    candidates: *LiftSet,
) !void {
    for (program.functions) |*function| {
        for (function.param_conventions, 0..) |conv, slot_index| {
            if (conv != .borrowed) continue;
            if (liftSetContains(lift_set, function.id, slot_index)) continue;
            try candidates.put(allocator, liftKey(function.id, slot_index), {});
        }
    }
}

/// Stage 1 (Phase 2.4): monotone-DOWN pruning of the optimistic
/// candidate set. A candidate is removed if `slotPassesAuditConditions`
/// fails when given (lift_set ∪ candidates) as the eligibility set.
/// Iterates to fixpoint — removing one candidate may break another's
/// SCC dependency.
fn pruneOptimisticCandidates(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    signatures: *const uniqueness_signature.ProgramSignatures,
    sites_by_target: *const SitesByTarget,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    function_index: *const std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function),
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    lift_set: *const LiftSet,
    candidates: *LiftSet,
) !void {
    var changed = true;
    var iteration: u32 = 0;
    const max_iterations: u32 = 64;
    while (changed and iteration < max_iterations) : (iteration += 1) {
        changed = false;

        // Build the union view: lift_set ∪ candidates. The audit
        // accepts a borrowed parent slot in the chain-root check
        // when it's in either set.
        var union_set: LiftSet = .empty;
        defer union_set.deinit(allocator);
        var li = lift_set.iterator();
        while (li.next()) |entry| {
            try union_set.put(allocator, entry.key_ptr.*, {});
        }
        var ci = candidates.iterator();
        while (ci.next()) |entry| {
            try union_set.put(allocator, entry.key_ptr.*, {});
        }

        // Collect candidates to remove this round (can't mutate while
        // iterating).
        var to_remove: std.ArrayListUnmanaged(u64) = .empty;
        defer to_remove.deinit(allocator);

        var iter = candidates.iterator();
        while (iter.next()) |entry| {
            const key = entry.key_ptr.*;
            const fid: ir.FunctionId = @intCast(key >> 32);
            const slot: usize = @intCast(key & 0xFFFFFFFF);
            const function = function_index.get(fid) orelse {
                try to_remove.append(allocator, key);
                continue;
            };
            if (!try slotPassesAuditConditions(
                allocator,
                function,
                slot,
                signatures,
                sites_by_target,
                ownerships,
                function_index,
                &union_set,
                name_to_id,
                program,
            )) {
                try to_remove.append(allocator, key);
            }
        }

        if (to_remove.items.len == 0) continue;
        for (to_remove.items) |key| {
            _ = candidates.remove(key);
        }
        changed = true;
    }
}

/// Phase 2.4 uniqueness pre-flight check.
///
/// Given a candidate set of `(FunctionId, slot_index)` pairs that the
/// chain-consistency audit has accepted (under the optimistic SCC-
/// bootstrap), run a program-level uniqueness fixpoint UNDER A
/// TENTATIVE PROMOTION of those slots. Populate `survivors` with the
/// candidates whose slots remain proven `unique_on_entry` after the
/// fixpoint converges.
///
/// This bridges the disagreement between the audit's alias-chain
/// consistency check and the uniqueness verifier's full per-instruction
/// dataflow. The audit asks: "is the alias chain in consume mode?"
/// The uniqueness verifier asks: "is the cell uniquely owned per the
/// `uniqueness` dataflow at every instruction?" The two ask
/// different questions: the audit can pass while the verifier fails
/// because the body's intermediate operations (e.g., a `copy_value`
/// of a binding with further uses) demote uniqueness in ways the
/// audit doesn't track.
///
/// Mechanism: temporarily flip every candidate slot's
/// `param_conventions` entry to `.owned`. Run a tentative-rewrite-
/// aware uniqueness fixpoint: this simulates the post-rewrite IR shape that
/// `arc_ownership.rewriteOwnedConsumeSites` would produce after
/// promotion (each `share_value` whose dest is an `.owned` arg gets
/// move-style semantics for the uniqueness dataflow). Restore conventions
/// afterward. Candidates whose slots the fixpoint LEFT proven
/// unique-on-entry are uniqueness-sound and join `survivors`.
///
/// Why post-rewrite simulation: the uniqueness verifier runs AFTER
/// `rewriteOwnedConsumeSites` in the pipeline (compiler.zig). Running
/// the uniqueness dataflow on the PRE-rewrite IR would observe `share_value`
/// at every call site and demote uniqueness — even at sites where the
/// rewrite is about to turn `share_value` into `move_value`. The
/// pre-flight has to mirror what the verifier will see, not what's
/// in the IR right now. The simulator achieves this by pre-computing,
/// per function, the set of `share_value` instruction ids whose dest
/// flows into an `.owned` arg slot of a downstream call (under the
/// tentative conventions); the uniqueness dataflow then applies move-style
/// semantics at those sites.
///
/// SCC bootstrapping: because all candidates are tentatively promoted
/// SIMULTANEOUSLY, mutually-recursive PU chains can be validated. The
/// uniqueness fixpoint observes every inter-dependent slot at once and demotes
/// only those whose body actually destroys uniqueness — this is the
/// stronger guarantee that the conservative monotone-up scheme cannot
/// give for SCCs.
///
/// Soundness: a candidate that uniqueness demotes is pruned. The post-rewrite
/// verifier is a final safety net; if the pre-flight has bugs, the
/// verifier fires hard at compile time (never miscompilation).
fn liftSetSurvivesUniquenessCheck(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    signatures: *const uniqueness_signature.ProgramSignatures,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    approved: *const LiftSet,
    candidates: *const LiftSet,
    survivors: *LiftSet,
) !void {
    if (candidates.count() == 0) return;

    // Save originals and tentatively promote slots.
    //
    // Two sources of tentative promotion:
    //
    //   1. `approved` — slots already accepted by the conservative
    //      monotone-up audit (Stage 0). These will be promoted to
    //      `.owned` by `evaluateFunction` in the final fixpoint, so the
    //      simulation must observe them as `.owned` already. Otherwise
    //      the SCC partners further down the chain (helpers whose
    //      chain root terminates at an approved slot) would read the
    //      approved slot as `.borrowed` via `isUniqueOnEntry`, and the
    //      `share_value → move_value` rewrite simulation at an
    //      `.owned` arg slot would observe a non-unique source — a
    //      false-positive demotion that has nothing to do with the
    //      actual post-promotion runtime ABI.
    //
    //   2. `candidates` — the optimistic SCC-bootstrap set. These are
    //      the slots whose survival the pre-flight is testing. SCC
    //      partners enter together so mutually-recursive PU chains
    //      can be validated simultaneously.
    //
    // The mutation seam matches `evaluateFunction`'s @constCast of
    // `function.param_conventions` — the slice is `const` to the rest
    // of the IR but writeable by the inference pass and its sub-passes.
    var saved: std.AutoHashMapUnmanaged(u64, ir.ParamConvention) = .empty;
    defer saved.deinit(allocator);

    // Promote approved slots first so candidates added with the same
    // key (which can't actually happen — seedOptimisticCandidates
    // excludes lift_set members — but kept defensively) don't double-
    // record.
    var approved_iter = approved.iterator();
    while (approved_iter.next()) |entry| {
        const key = entry.key_ptr.*;
        const fid: ir.FunctionId = @intCast(key >> 32);
        const slot: usize = @intCast(key & 0xFFFFFFFF);
        const function = lookupFunctionMut(program, fid) orelse continue;
        if (slot >= function.param_conventions.len) continue;
        const original = function.param_conventions[slot];
        if (original == .owned) continue;
        try saved.put(allocator, key, original);
        const conventions: MutableConventions = @constCast(function.param_conventions);
        conventions[slot] = .owned;
    }

    var iter = candidates.iterator();
    while (iter.next()) |entry| {
        const key = entry.key_ptr.*;
        const fid: ir.FunctionId = @intCast(key >> 32);
        const slot: usize = @intCast(key & 0xFFFFFFFF);
        const function = lookupFunctionMut(program, fid) orelse continue;
        if (slot >= function.param_conventions.len) continue;
        const original = function.param_conventions[slot];
        try saved.put(allocator, key, original);
        const conventions: MutableConventions = @constCast(function.param_conventions);
        conventions[slot] = .owned;
    }

    // Restore originals on every exit path.
    defer {
        var ri = saved.iterator();
        while (ri.next()) |entry| {
            const key = entry.key_ptr.*;
            const fid: ir.FunctionId = @intCast(key >> 32);
            const slot: usize = @intCast(key & 0xFFFFFFFF);
            if (lookupFunctionMut(program, fid)) |function| {
                if (slot < function.param_conventions.len) {
                    const conventions: MutableConventions = @constCast(function.param_conventions);
                    conventions[slot] = entry.value_ptr.*;
                }
            }
        }
    }

    // Run program-level uniqueness fixpoint under the tentative state, with
    // post-rewrite simulation of share_value→move_value conversion at
    // owned-arg sites. `signatures` and `ownerships` are threaded
    // through to `TentativeAnalyzer` so it mirrors
    // `uniqueness.Analyzer`'s tuple_pending propagation, including
    // Phase 2.7 last-use entries for non-ARC aggregates that hold
    // ARC-managed components.
    var uniqueness = try analyzeProgramTentative(allocator, program, signatures, ownerships);
    defer uniqueness.deinit(allocator);

    // Filter candidates by uniqueness fixpoint result.
    var ci = candidates.iterator();
    while (ci.next()) |entry| {
        const key = entry.key_ptr.*;
        const fid: ir.FunctionId = @intCast(key >> 32);
        const slot: usize = @intCast(key & 0xFFFFFFFF);
        if (uniqueness.isUniqueOnEntry(fid, slot)) {
            try survivors.put(allocator, key, {});
        }
    }
}

/// Per-function set of `share_value` InstructionIds that should be
/// treated as `move_value` by the uniqueness dataflow during the pre-flight
/// simulation. Computed once per function from the tentative
/// `param_conventions` state. The set captures every share_value
/// whose dest is the arg-local at an `.owned` arg slot of a
/// downstream call in the same stream — exactly the share_value
/// instances that `arc_ownership.rewriteOwnedConsumeSites` would
/// rewrite to move_value after promotion.
const RewrittenShareSet = struct {
    /// Keyed by (function_id, instruction_id) packed into u64. The
    /// instruction_id is in the same depth-first id space that
    /// `uniqueness.Analyzer` and `arc_liveness.assignInstructionIds`
    /// agree on. Membership means "rewrite this share_value to
    /// move_value during the uniqueness dataflow walk".
    set: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn deinit(self: *RewrittenShareSet, allocator: std.mem.Allocator) void {
        self.set.deinit(allocator);
    }

    fn key(function_id: ir.FunctionId, instruction_id: arc_liveness.InstructionId) u64 {
        return (@as(u64, @intCast(function_id)) << 32) | @as(u64, @intCast(instruction_id));
    }

    fn contains(self: *const RewrittenShareSet, function_id: ir.FunctionId, instruction_id: arc_liveness.InstructionId) bool {
        return self.set.contains(key(function_id, instruction_id));
    }
};

/// Compute the `RewrittenShareSet` for `program` under the current
/// `param_conventions` (tentatively-promoted state). Walk every
/// function's body; for each call site, look up the callee's
/// param_conventions; for every `.owned` arg slot, locate the
/// preceding `share_value{dest = args[slot]}` in the same stream and
/// record its InstructionId.
fn computeRewrittenShareSet(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
) !RewrittenShareSet {
    var result: RewrittenShareSet = .{};
    errdefer result.deinit(allocator);

    var by_name: std.StringHashMapUnmanaged([]const ir.ParamConvention) = .empty;
    defer by_name.deinit(allocator);
    var by_id: std.AutoHashMapUnmanaged(ir.FunctionId, []const ir.ParamConvention) = .empty;
    defer by_id.deinit(allocator);
    for (program.functions) |func| {
        try by_name.put(allocator, func.name, func.param_conventions);
        if (func.local_name.len != 0) {
            const gop = try by_name.getOrPut(allocator, func.local_name);
            if (!gop.found_existing) gop.value_ptr.* = func.param_conventions;
        }
        try by_id.put(allocator, func.id, func.param_conventions);
    }

    for (program.functions) |*function| {
        var walker = ShareSetWalker{
            .allocator = allocator,
            .function_id = function.id,
            .by_name = &by_name,
            .by_id = &by_id,
            .result = &result,
            .next_id = 0,
        };
        for (function.body) |block| {
            try walker.walkStream(block.instructions);
        }
    }

    return result;
}

const ShareSetWalker = struct {
    allocator: std.mem.Allocator,
    function_id: ir.FunctionId,
    by_name: *const std.StringHashMapUnmanaged([]const ir.ParamConvention),
    by_id: *const std.AutoHashMapUnmanaged(ir.FunctionId, []const ir.ParamConvention),
    result: *RewrittenShareSet,
    next_id: arc_liveness.InstructionId,

    const StreamFrame = struct {
        stream: []const ir.Instruction,
        next_index: usize = 0,
        share_dest_to_id: std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId) = .empty,

        fn deinit(self: *StreamFrame, allocator: std.mem.Allocator) void {
            self.share_dest_to_id.deinit(allocator);
        }
    };

    /// Per-stream side table: dest-LocalId → InstructionId of the
    /// most-recent share_value in this stream. share_values do not
    /// cross structural boundaries (the IR builder emits each share
    /// in the same stream as its consume call), so a per-stream
    /// table is sufficient.
    fn walkStream(self: *ShareSetWalker, stream: []const ir.Instruction) error{OutOfMemory}!void {
        var stack: InlineStack(StreamFrame, inline_walk_frame_capacity) = .{};
        var child_streams: InlineStack([]const ir.Instruction, inline_child_stream_capacity) = .{};
        defer {
            while (stack.len() != 0) {
                var frame = stack.pop();
                frame.deinit(self.allocator);
            }
            stack.deinit(self.allocator);
            child_streams.deinit(self.allocator);
        }

        if (stream.len != 0) {
            try stack.append(self.allocator, .{ .stream = stream });
        }

        while (stack.len() != 0) {
            const frame = stack.topPtr();
            if (frame.next_index >= frame.stream.len) {
                var done = stack.pop();
                done.deinit(self.allocator);
                continue;
            }

            const instr = &frame.stream[frame.next_index];
            frame.next_index += 1;

            const my_id = self.next_id;
            self.next_id += 1;
            try self.processInstruction(instr, my_id, &frame.share_dest_to_id);
            try self.pushChildren(instr, &stack, &child_streams);
        }
    }

    fn pushChildren(
        self: *ShareSetWalker,
        instr: *const ir.Instruction,
        stack: *InlineStack(StreamFrame, inline_walk_frame_capacity),
        child_streams: *InlineStack([]const ir.Instruction, inline_child_stream_capacity),
    ) error{OutOfMemory}!void {
        try collectChildStreams(self.allocator, instr, child_streams);
        var child_index = child_streams.len();
        while (child_index > 0) {
            child_index -= 1;
            try stack.append(self.allocator, .{ .stream = child_streams.get(child_index) });
        }
    }

    fn processInstruction(
        self: *ShareSetWalker,
        instr: *const ir.Instruction,
        instr_id: arc_liveness.InstructionId,
        share_dest_to_id: *std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId),
    ) error{OutOfMemory}!void {
        switch (instr.*) {
            .share_value => |sv| {
                try share_dest_to_id.put(self.allocator, sv.dest, instr_id);
            },
            .call_named => |cn| {
                if (self.by_name.get(cn.name)) |conventions| {
                    try self.markOwnedArgShares(cn.args, conventions, share_dest_to_id);
                }
            },
            .try_call_named => |tcn| {
                if (self.by_name.get(tcn.name)) |conventions| {
                    try self.markOwnedArgShares(tcn.args, conventions, share_dest_to_id);
                }
            },
            .call_direct => |cd| {
                if (self.by_id.get(cd.function)) |conventions| {
                    try self.markOwnedArgShares(cd.args, conventions, share_dest_to_id);
                }
            },
            .call_builtin => |cb| {
                // Builtin owned-mutating sites: arc_ownership's
                // rewriteOwnedConsumeBuiltinSites turns share_value
                // into move_value when arc_liveness's
                // builtinArgCanMoveAtLastUse matches AND the source
                // is at last-use. For pre-flight purposes, recognise
                // those slots so the uniqueness dataflow propagates
                // uniqueness through the share.
                for (cb.args, 0..) |arg, slot| {
                    if (!arc_liveness.builtinArgCanMoveAtLastUse(cb.name, slot)) continue;
                    if (share_dest_to_id.get(arg)) |share_id| {
                        try self.result.set.put(
                            self.allocator,
                            RewrittenShareSet.key(self.function_id, share_id),
                            {},
                        );
                    }
                }
            },
            .tail_call => {
                // Tail calls have their share/release elided by Phase
                // E.8 already; nothing to do here.
            },
            else => {},
        }
    }

    fn markOwnedArgShares(
        self: *ShareSetWalker,
        args: []const ir.LocalId,
        conventions: []const ir.ParamConvention,
        share_dest_to_id: *const std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId),
    ) error{OutOfMemory}!void {
        const max_slot = @min(args.len, conventions.len);
        var slot: usize = 0;
        while (slot < max_slot) : (slot += 1) {
            if (conventions[slot] != .owned) continue;
            if (share_dest_to_id.get(args[slot])) |share_id| {
                try self.result.set.put(
                    self.allocator,
                    RewrittenShareSet.key(self.function_id, share_id),
                    {},
                );
            }
        }
    }
};

/// Tentative-rewrite-aware program-level uniqueness fixpoint. Mirrors
/// `uniqueness_interprocedural.analyzeProgram` but uses
/// `analyzeFunctionTentative` (a custom intraprocedural pass that
/// applies move-style semantics to share_value sites in a
/// `RewrittenShareSet`).
///
/// Phase 2.6.2 — `signatures` and `ownerships` are threaded through
/// to `TentativeAnalyzer` so it can mirror
/// `uniqueness.Analyzer`'s `tuple_pending` propagation. The
/// per-function `ArcOwnership` is looked up by id at each function
/// dispatch and passed to `analyzeFunctionTentative`; `null` is
/// permitted (the analyzer falls back to the legacy intraprocedural
/// behaviour when ownership info is absent).
fn analyzeProgramTentative(
    allocator: std.mem.Allocator,
    program: *const ir.Program,
    signatures: *const uniqueness_signature.ProgramSignatures,
    ownerships: *const arc_liveness.ProgramArcOwnership,
) !uniqueness_interprocedural.ProgramUniqueness {
    var result: uniqueness_interprocedural.ProgramUniqueness = .{};
    errdefer result.deinit(allocator);

    // Pre-compute the set of share_values that should be treated as
    // move_values by the uniqueness dataflow under the current (tentative)
    // conventions.
    var rewritten = try computeRewrittenShareSet(allocator, program);
    defer rewritten.deinit(allocator);

    // Initialise per-function uniqueness slices. Optimistic: every
    // `.owned` slot starts proven unique.
    for (program.functions) |func| {
        if (func.param_conventions.len == 0) {
            try result.by_function.put(allocator, func.id, &.{});
            continue;
        }
        const slots = try allocator.alloc(bool, func.param_conventions.len);
        for (func.param_conventions, 0..) |conv, idx| {
            slots[idx] = (conv == .owned);
        }
        try result.by_function.put(allocator, func.id, slots);
    }

    // Per-callee-name memo for the fresh-allocator-wrapper decision,
    // shared by every per-function tentative analyzer in this pass. The
    // decision is a pure function of (program, name), and the dataflow
    // queries it once per call SITE — without the memo each query rebuilds
    // `uniqueness_decision.ProgramFunctionIndex` from scratch, an
    // O(call sites × program functions) compile-time grind on the merged
    // whole-program analysis (mirrors `uniqueness.Analyzer`'s memo).
    var fresh_wrapper_memo: std.StringHashMapUnmanaged(bool) = .empty;
    defer fresh_wrapper_memo.deinit(allocator);

    // Build name → id lookup.
    var name_to_id: std.StringHashMapUnmanaged(ir.FunctionId) = .empty;
    defer name_to_id.deinit(allocator);
    for (program.functions) |func| {
        try name_to_id.put(allocator, func.name, func.id);
        if (func.local_name.len != 0) {
            const gop = try name_to_id.getOrPut(allocator, func.local_name);
            if (!gop.found_existing) gop.value_ptr.* = func.id;
        }
    }

    // Build reverse caller map.
    var callers_of: std.AutoHashMapUnmanaged(ir.FunctionId, std.ArrayListUnmanaged(ir.FunctionId)) = .empty;
    defer {
        var iter = callers_of.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit(allocator);
        }
        callers_of.deinit(allocator);
    }
    for (program.functions) |caller_func| {
        try collectTentativeCalleeFunctionIds(
            allocator,
            &caller_func,
            &name_to_id,
            &callers_of,
        );
    }

    // Worklist fixpoint.
    var worklist: std.ArrayListUnmanaged(ir.FunctionId) = .empty;
    defer worklist.deinit(allocator);
    for (program.functions) |func| {
        try worklist.append(allocator, func.id);
    }
    var in_worklist: std.AutoHashMapUnmanaged(ir.FunctionId, void) = .empty;
    defer in_worklist.deinit(allocator);
    for (program.functions) |func| {
        try in_worklist.put(allocator, func.id, {});
    }

    while (worklist.pop()) |func_id| {
        _ = in_worklist.remove(func_id);
        const caller = lookupTentativeFunction(program, func_id) orelse continue;

        // Phase 2.6.2 — per-function ARC ownership lookup. May be
        // null when the function had no ARC-managed locals (the
        // ownership analysis emits no entry in that case); the
        // analyzer treats that as "no last-use info" and skips
        // destructure-promotion at last-use.
        const function_ownership: ?*const arc_liveness.ArcOwnership = ownerships.get(caller.id);

        var caller_uniqueness = try analyzeFunctionTentative(
            allocator,
            caller,
            program,
            &result,
            &rewritten,
            signatures,
            function_ownership,
            &fresh_wrapper_memo,
        );
        defer caller_uniqueness.deinit(allocator);

        var demote_walker = TentativeDemotionWalker{
            .allocator = allocator,
            .caller = caller,
            .program = program,
            .name_to_id = &name_to_id,
            .uniqueness = &caller_uniqueness,
            .program_uniqueness = &result,
            .callers_of = &callers_of,
            .worklist = &worklist,
            .in_worklist = &in_worklist,
            .next_id = 0,
        };
        for (caller.body) |block| {
            try demote_walker.walkStream(block.instructions);
        }
    }

    return result;
}

fn lookupTentativeFunction(program: *const ir.Program, function_id: ir.FunctionId) ?*const ir.Function {
    for (program.functions) |*func| {
        if (func.id == function_id) return func;
    }
    return null;
}

fn collectTentativeCalleeFunctionIds(
    allocator: std.mem.Allocator,
    caller: *const ir.Function,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    callers_of: *std.AutoHashMapUnmanaged(ir.FunctionId, std.ArrayListUnmanaged(ir.FunctionId)),
) !void {
    for (caller.body) |block| {
        try collectTentativeCalleesIntoStream(allocator, caller.id, block.instructions, name_to_id, callers_of);
    }
}

fn collectTentativeCalleesIntoStream(
    allocator: std.mem.Allocator,
    caller_id: ir.FunctionId,
    stream: []const ir.Instruction,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    callers_of: *std.AutoHashMapUnmanaged(ir.FunctionId, std.ArrayListUnmanaged(ir.FunctionId)),
) error{OutOfMemory}!void {
    for (stream) |*instr| {
        switch (instr.*) {
            .call_named => |cn| {
                if (name_to_id.get(cn.name)) |target| {
                    try recordTentativeEdge(allocator, target, caller_id, callers_of);
                }
            },
            .call_direct => |cd| {
                try recordTentativeEdge(allocator, cd.function, caller_id, callers_of);
            },
            .try_call_named => |tcn| {
                if (name_to_id.get(tcn.name)) |target| {
                    try recordTentativeEdge(allocator, target, caller_id, callers_of);
                }
            },
            .tail_call => |tc| {
                if (name_to_id.get(tc.name)) |target| {
                    try recordTentativeEdge(allocator, target, caller_id, callers_of);
                }
            },
            .if_expr => |ie| {
                try collectTentativeCalleesIntoStream(allocator, caller_id, ie.then_instrs, name_to_id, callers_of);
                try collectTentativeCalleesIntoStream(allocator, caller_id, ie.else_instrs, name_to_id, callers_of);
            },
            .case_block => |cb| {
                try collectTentativeCalleesIntoStream(allocator, caller_id, cb.pre_instrs, name_to_id, callers_of);
                for (cb.arms) |arm| {
                    try collectTentativeCalleesIntoStream(allocator, caller_id, arm.cond_instrs, name_to_id, callers_of);
                    try collectTentativeCalleesIntoStream(allocator, caller_id, arm.body_instrs, name_to_id, callers_of);
                }
                try collectTentativeCalleesIntoStream(allocator, caller_id, cb.default_instrs, name_to_id, callers_of);
            },
            .switch_literal => |sl| {
                for (sl.cases) |c| try collectTentativeCalleesIntoStream(allocator, caller_id, c.body_instrs, name_to_id, callers_of);
                try collectTentativeCalleesIntoStream(allocator, caller_id, sl.default_instrs, name_to_id, callers_of);
            },
            .switch_return => |sr| {
                for (sr.cases) |c| try collectTentativeCalleesIntoStream(allocator, caller_id, c.body_instrs, name_to_id, callers_of);
                try collectTentativeCalleesIntoStream(allocator, caller_id, sr.default_instrs, name_to_id, callers_of);
            },
            .union_switch => |us| {
                for (us.cases) |c| try collectTentativeCalleesIntoStream(allocator, caller_id, c.body_instrs, name_to_id, callers_of);
                // Catch-all `_` prong: collect its call-graph edges too.
                if (us.has_else) try collectTentativeCalleesIntoStream(allocator, caller_id, us.else_instrs, name_to_id, callers_of);
            },
            .union_switch_return => |usr| {
                for (usr.cases) |c| try collectTentativeCalleesIntoStream(allocator, caller_id, c.body_instrs, name_to_id, callers_of);
            },
            .guard_block => |gb| {
                try collectTentativeCalleesIntoStream(allocator, caller_id, gb.body, name_to_id, callers_of);
            },
            .optional_dispatch => |od| {
                try collectTentativeCalleesIntoStream(allocator, caller_id, od.nil_instrs, name_to_id, callers_of);
                try collectTentativeCalleesIntoStream(allocator, caller_id, od.struct_instrs, name_to_id, callers_of);
            },
            else => {},
        }
    }
}

fn recordTentativeEdge(
    allocator: std.mem.Allocator,
    target: ir.FunctionId,
    caller: ir.FunctionId,
    callers_of: *std.AutoHashMapUnmanaged(ir.FunctionId, std.ArrayListUnmanaged(ir.FunctionId)),
) !void {
    const gop = try callers_of.getOrPut(allocator, target);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    for (gop.value_ptr.items) |existing| {
        if (existing == caller) return;
    }
    try gop.value_ptr.append(allocator, caller);
}

/// Per-call-site receiver and per-arg uniqueness, mirroring
/// `uniqueness_interprocedural.FunctionUniqueness` but produced by the
/// tentative-rewrite-aware analyzer.
const TentativeFunctionUniqueness = struct {
    sites: std.AutoHashMapUnmanaged(arc_liveness.InstructionId, bool) = .empty,
    arg_sites: std.AutoHashMapUnmanaged(arc_liveness.InstructionId, ArgEntry) = .empty,

    const ArgEntry = struct {
        target: ir.FunctionId,
        per_arg: []bool,
    };

    fn deinit(self: *TentativeFunctionUniqueness, allocator: std.mem.Allocator) void {
        self.sites.deinit(allocator);
        var iter = self.arg_sites.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.value_ptr.per_arg);
        }
        self.arg_sites.deinit(allocator);
    }
};

/// Tentative-rewrite-aware intraprocedural uniqueness dataflow. Mirrors
/// `uniqueness_interprocedural.ParameterizedAnalyzer` but adds a
/// `RewrittenShareSet` that adjusts the `share_value` effect: when
/// the share is in the rewritten set, applies move-value semantics
/// (transfer uniqueness from source to dest) instead of clearing
/// both.
///
/// Phase 2.6.2 — accepts `signatures` and `ownership` to mirror
/// `uniqueness.analyzeUniquenessFull`'s tuple_pending tracking.
/// Without these, the analyzer falls back to the legacy
/// intraprocedural behaviour: no per-component witness propagation
/// on call dests, no destructure-promotion-at-last-use. With them,
/// SCC candidates whose chain crosses a tuple-returning callee
/// followed by a destructure are admitted under the uniqueness pre-flight
/// — exactly the fannkuch `main_loop` ↔ `count_flips` /
/// `advance_perm` shape.
///
/// Phase 2.7 extends `arc_liveness.ArcOwnership` so
/// `ownership.isLastUseAt(aggregate_local, id)` also answers for
/// non-ARC aggregates that hold ARC-managed components. That keeps
/// the tentative uniqueness analyzer on the same last-use source of truth as
/// production uniqueness and avoids a second aggregate-specific liveness map
/// in this pass.
fn analyzeFunctionTentative(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    program: *const ir.Program,
    fixpoint: *const uniqueness_interprocedural.ProgramUniqueness,
    rewritten: *const RewrittenShareSet,
    signatures: *const uniqueness_signature.ProgramSignatures,
    ownership: ?*const arc_liveness.ArcOwnership,
    fresh_wrapper_memo: ?*std.StringHashMapUnmanaged(bool),
) !TentativeFunctionUniqueness {
    var analyzer = TentativeAnalyzer{
        .allocator = allocator,
        .function = function,
        .program = program,
        .fixpoint = fixpoint,
        .rewritten = rewritten,
        .signatures = signatures,
        .ownership = ownership,
        .fresh_wrapper_memo = fresh_wrapper_memo,
        .unique = .empty,
        .tuple_pending = .empty,
        .extracted = .empty,
        .next_id = 0,
        .result = .{},
        .try_call_success_unique = .empty,
    };
    defer {
        analyzer.unique.deinit(allocator);
        analyzer.deinitTuplePending();
        analyzer.deinitExtracted();
        analyzer.try_call_success_unique.deinit(allocator);
    }
    errdefer analyzer.result.deinit(allocator);

    for (function.body) |block| {
        try analyzer.walkStream(block.instructions);
    }
    return analyzer.result;
}

/// Phase 2.6.2 — per-tuple deferred classification record. Mirrors
/// `uniqueness.TuplePendingEntry`. One entry per `tuple_init` (or
/// per call dest synthesized from a callee's `return_components`)
/// whose components carry per-slot uniqueness information.
///
/// Lifetime: the entry resolves either at the parent tuple's last-
/// use (where every extracted local takes over its component's
/// uniqueness — the destructure-promotion idiom) or at any
/// "escape sink" (where the tuple is stored in another aggregate,
/// captured into a closure, or passed as an arg to a non-PU call).
/// `escapePending` invalidates the entry without freeing it
/// immediately so the helper code can keep using `getPtr` without
/// double-frees.
const TentativeTuplePendingEntry = struct {
    components_unique: []bool,
    extracted: std.ArrayListUnmanaged(TentativeExtractedRef),
    escaped: bool = false,
};

const TentativeExtractedRef = struct {
    local: ir.LocalId,
    component_idx: usize,
};

/// Phase 2.6.2 — reverse mapping for extracted locals. When an
/// `index_get(t, i)` adds a ref to `tuple_pending[t].extracted`, it
/// also adds an entry here pointing back at `(t, i)`. Sinks on the
/// extracted local can then trace back to the parent tuple to
/// dissolve the pending entry.
const TentativeExtractedSource = struct {
    source_tuple: ir.LocalId,
    component_idx: usize,
};

const TentativeAnalyzer = struct {
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    program: *const ir.Program,
    fixpoint: *const uniqueness_interprocedural.ProgramUniqueness,
    rewritten: *const RewrittenShareSet,
    /// Pass-scoped fresh-allocator-wrapper memo shared across every
    /// per-function analyzer of one `analyzeProgramTentative` run (see
    /// its declaration for the O(call sites × functions) rationale), or
    /// null in single-function test scaffolding (no sharing to win).
    fresh_wrapper_memo: ?*std.StringHashMapUnmanaged(bool) = null,
    /// Phase 2.6.2 — whole-program signatures. Used to synthesize
    /// per-component `tuple_pending` entries on call dests when the
    /// callee's `return_components` table records per-slot witnesses.
    signatures: *const uniqueness_signature.ProgramSignatures,
    /// Phase 2.6.2 — per-function ARC ownership info, or null for
    /// functions with no ARC-managed locals. When non-null, the
    /// analyzer queries `isLastUseAt` to decide when an
    /// `index_get + retain` destructure can promote the extracted
    /// local from its parent tuple's pending entry (the parent's
    /// implicit scope-exit release decrements the cell back to
    /// rc=1 immediately after the destructure's last index_get).
    ownership: ?*const arc_liveness.ArcOwnership,
    unique: std.AutoHashMapUnmanaged(ir.LocalId, void),
    /// Phase 2.6.2 — per-tuple deferred classification map.
    tuple_pending: std.AutoHashMapUnmanaged(ir.LocalId, TentativeTuplePendingEntry),
    /// Phase 2.6.2 — reverse map: extracted LocalId → its parent
    /// tuple and component index. Used by sinks on extracted
    /// locals to dissolve the parent's pending entry.
    extracted: std.AutoHashMapUnmanaged(ir.LocalId, TentativeExtractedSource),
    next_id: arc_liveness.InstructionId,
    result: TentativeFunctionUniqueness,
    /// GAP-P2-03T — per-`try_call_named` stash of the SUCCESS-arm
    /// payload's uniqueness, keyed by the instruction's id. Written in
    /// `applyEffect` (where the pre-call per-arg uniqueness snapshot is
    /// available, before the receiver is consumed) and consumed in
    /// `walkChildren` when meeting the handler and success arm results
    /// into `tcn.dest`. Mirrors `uniqueness.Analyzer.try_call_success_unique`.
    /// The stash is required because `walkChildren` runs AFTER
    /// `applyEffect` has already cleared the receiver's uniqueness bit and
    /// could no longer reconstruct the success-callee contract.
    try_call_success_unique: std.AutoHashMapUnmanaged(arc_liveness.InstructionId, bool),

    fn deinitTuplePending(self: *TentativeAnalyzer) void {
        var iter = self.tuple_pending.valueIterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.components_unique);
            entry.extracted.deinit(self.allocator);
        }
        self.tuple_pending.deinit(self.allocator);
    }

    fn deinitExtracted(self: *TentativeAnalyzer) void {
        self.extracted.deinit(self.allocator);
    }

    /// Phase 2.6.2 — drop a pending entry (free its slice and list).
    fn removePending(self: *TentativeAnalyzer, tuple_local: ir.LocalId) void {
        if (self.tuple_pending.fetchRemove(tuple_local)) |kv| {
            self.allocator.free(kv.value.components_unique);
            var entry = kv.value;
            entry.extracted.deinit(self.allocator);
        }
    }

    /// Phase 2.6.2 — escape a pending entry. Drops the parent's
    /// reverse-map entries for every extracted local (so a later
    /// sink doesn't try to trace back), then removes the parent
    /// entry. Mirrors `uniqueness.Analyzer.escapePending`.
    fn escapePending(self: *TentativeAnalyzer, tuple_local: ir.LocalId) void {
        if (self.tuple_pending.getPtr(tuple_local)) |entry| {
            for (entry.extracted.items) |ref| {
                _ = self.extracted.remove(ref.local);
            }
            self.removePending(tuple_local);
        }
    }

    /// Phase 2.6.2 — when an extracted local is consumed by a sink,
    /// its parent tuple's pending entry is invalidated for promotion.
    fn escapeIfExtractedLocal(self: *TentativeAnalyzer, local: ir.LocalId) void {
        const src = self.extracted.get(local) orelse return;
        self.escapePending(src.source_tuple);
    }

    /// Phase 2.6.2 — promote extracted locals at the parent tuple's
    /// last-use. The runtime contract that justifies this:
    ///
    ///   1. At `tuple_init` (or call return), components with
    ///      `components_unique[i]` true correspond to refcount-1
    ///      cells.
    ///   2. The tuple holds a +1 to each component's cell.
    ///   3. `index_get(t, i)` lowers to a borrow plus a paired
    ///      retain that bumps the cell to rc=2.
    ///   4. At the parent tuple's last-use, Phase 2.6.3's IR
    ///      transform inserts a balancing release that decrements
    ///      every extracted ARC-managed component's cell back to
    ///      rc=1 — the extracted local is now the sole owner.
    ///   5. Subsequent `_owned_unchecked` sites observe rc=1 cells.
    ///
    /// Last-use detection: `ArcOwnership.isLastUseAt` is the single
    /// source of truth. Phase 2.7 records entries there for non-ARC
    /// aggregates that hold ARC-managed components, while preserving
    /// `arc_managed_locals` as ARC-only.
    fn promoteExtractedAt(
        self: *TentativeAnalyzer,
        tuple_local: ir.LocalId,
        my_id: arc_liveness.InstructionId,
    ) error{OutOfMemory}!void {
        const entry = self.tuple_pending.getPtr(tuple_local) orelse return;
        if (entry.escaped) return;
        const at_last_use = blk: {
            const ownership = self.ownership orelse break :blk false;
            break :blk ownership.isLastUseAt(tuple_local, my_id);
        };
        if (!at_last_use) return;
        for (entry.extracted.items) |ref| {
            if (ref.component_idx < entry.components_unique.len and entry.components_unique[ref.component_idx]) {
                try self.unique.put(self.allocator, ref.local, {});
            }
            _ = self.extracted.remove(ref.local);
        }
        self.removePending(tuple_local);
    }

    /// Phase 2.6.2 — propagate a `tuple_pending` membership through
    /// an alias-form (move/share/local_get/local_set). Re-keys the
    /// pending entry from `source` to `dest` and patches the
    /// reverse-mapping for every extracted local.
    fn propagateTuplePending(self: *TentativeAnalyzer, dest: ir.LocalId, source: ir.LocalId) error{OutOfMemory}!void {
        if (dest == source) return;
        const kv = self.tuple_pending.fetchRemove(source) orelse return;
        self.removePending(dest);
        try self.tuple_pending.put(self.allocator, dest, kv.value);
        for (kv.value.extracted.items) |ref| {
            try self.extracted.put(self.allocator, ref.local, .{
                .source_tuple = dest,
                .component_idx = ref.component_idx,
            });
        }
    }

    /// Phase 2.6.2 — `borrow_value` does NOT consume its source, so
    /// we COPY the pending entry's component flags into a fresh
    /// entry under `dest`, preserving the source entry. The dest's
    /// entry has its own (initially empty) `extracted` list.
    fn copyTuplePending(self: *TentativeAnalyzer, dest: ir.LocalId, source: ir.LocalId) error{OutOfMemory}!void {
        if (dest == source) return;
        const src_entry = self.tuple_pending.getPtr(source) orelse return;
        if (src_entry.escaped) return;
        const flags_copy = try self.allocator.alloc(bool, src_entry.components_unique.len);
        @memcpy(flags_copy, src_entry.components_unique);
        self.removePending(dest);
        try self.tuple_pending.put(self.allocator, dest, .{
            .components_unique = flags_copy,
            .extracted = .empty,
        });
    }

    /// Phase 2.6.2 — propagate an `extracted` membership through an
    /// alias-form. The parent's `extracted` list is patched: the
    /// original `source` ref is replaced with `dest` so the parent's
    /// last-use promotion finds the renamed local.
    fn propagateExtractedAlias(self: *TentativeAnalyzer, dest: ir.LocalId, source: ir.LocalId) error{OutOfMemory}!void {
        if (dest == source) return;
        const kv = self.extracted.fetchRemove(source) orelse return;
        if (self.tuple_pending.getPtr(kv.value.source_tuple)) |entry| {
            for (entry.extracted.items) |*ref| {
                if (ref.local == source) ref.local = dest;
            }
        }
        try self.extracted.put(self.allocator, dest, kv.value);
    }

    /// Phase 2.6.2 — synthesize a tuple_pending entry on the call's
    /// dest using the callee's `return_components` table. Each
    /// component's `unique` flag is `true` iff the witness arg was
    /// unique at the call site (`pre_arg_unique[witness]`). When
    /// every component is non-witness or non-unique, no pending is
    /// installed.
    fn synthesizeReturnPendingFromSig(
        self: *TentativeAnalyzer,
        function_id: ir.FunctionId,
        args: []const ir.LocalId,
        dest: ir.LocalId,
        pre_arg_unique: []const bool,
    ) error{OutOfMemory}!void {
        const sig = self.signatures.forFunction(function_id) orelse return;
        if (sig.return_components.len == 0) return;
        var has_witness = false;
        for (sig.return_components) |opt| {
            if (opt != null) {
                has_witness = true;
                break;
            }
        }
        if (!has_witness) return;
        var flags = try self.allocator.alloc(bool, sig.return_components.len);
        for (sig.return_components, 0..) |opt, i| {
            flags[i] = false;
            if (opt) |arg_idx_u8| {
                const arg_idx: usize = @intCast(arg_idx_u8);
                if (arg_idx < args.len and arg_idx < pre_arg_unique.len) {
                    flags[i] = pre_arg_unique[arg_idx];
                }
            }
        }
        var any_unique = false;
        for (flags) |f| {
            if (f) {
                any_unique = true;
                break;
            }
        }
        if (!any_unique) {
            self.allocator.free(flags);
            return;
        }
        self.removePending(dest);
        try self.tuple_pending.put(self.allocator, dest, .{
            .components_unique = flags,
            .extracted = .empty,
        });
    }

    fn synthesizeReturnPendingByName(
        self: *TentativeAnalyzer,
        name: []const u8,
        args: []const ir.LocalId,
        dest: ir.LocalId,
        pre_arg_unique: []const bool,
    ) error{OutOfMemory}!void {
        const target_id: ir.FunctionId = blk: {
            for (self.program.functions) |func| {
                if (std.mem.eql(u8, func.name, name)) break :blk func.id;
            }
            return;
        };
        try self.synthesizeReturnPendingFromSig(target_id, args, dest, pre_arg_unique);
    }

    /// Phase 2.6.2 — snapshot per-arg uniqueness at the call site.
    /// Caller frees the returned slice.
    fn snapshotArgUnique(
        self: *TentativeAnalyzer,
        args: []const ir.LocalId,
    ) error{OutOfMemory}![]bool {
        const result = try self.allocator.alloc(bool, args.len);
        for (args, 0..) |arg, i| {
            result[i] = self.unique.contains(arg);
        }
        return result;
    }

    const IfExprStage = enum { then_branch, else_branch, finish };
    const CaseBlockStage = enum { pre_stream, post_pre_snapshot, arm_cond, arm_body, after_arm, default_stream, finish };
    const SwitchWithDefaultStage = enum { case_body, after_case, default_body, finish };
    const UnionSwitchStage = enum { case_body, after_case, else_body, after_else, finish };
    const UnionSwitchReturnStage = enum { case_body, after_case, finish };
    const GuardBlockStage = enum { body, finish };
    const OptionalDispatchStage = enum { nil_branch, struct_branch, finish };
    const TryCallStage = enum { handler_branch, after_handler, after_success };

    const IfExprFrame = struct {
        expr: *const ir.IfExpr,
        snapshot: TentativeSnapshot,
        stage: IfExprStage = .then_branch,
    };

    const CaseBlockFrame = struct {
        block: *const ir.CaseBlock,
        snapshot: TentativeSnapshot,
        post_pre: ?TentativeSnapshot = null,
        arm_index: usize = 0,
        stage: CaseBlockStage = .pre_stream,
    };

    const SwitchLiteralFrame = struct {
        switch_literal: *const ir.SwitchLiteral,
        snapshot: TentativeSnapshot,
        case_index: usize = 0,
        stage: SwitchWithDefaultStage = .case_body,
    };

    const SwitchReturnFrame = struct {
        switch_return: *const ir.SwitchReturn,
        snapshot: TentativeSnapshot,
        case_index: usize = 0,
        stage: SwitchWithDefaultStage = .case_body,
    };

    const UnionSwitchFrame = struct {
        union_switch: *const ir.UnionSwitch,
        snapshot: TentativeSnapshot,
        case_index: usize = 0,
        stage: UnionSwitchStage = .case_body,
    };

    const UnionSwitchReturnFrame = struct {
        union_switch_return: *const ir.UnionSwitchReturn,
        snapshot: TentativeSnapshot,
        case_index: usize = 0,
        stage: UnionSwitchReturnStage = .case_body,
    };

    const GuardBlockFrame = struct {
        guard_block: *const ir.GuardBlock,
        snapshot: TentativeSnapshot,
        stage: GuardBlockStage = .body,
    };

    const OptionalDispatchFrame = struct {
        optional_dispatch: *const ir.OptionalDispatch,
        snapshot: TentativeSnapshot,
        stage: OptionalDispatchStage = .nil_branch,
    };

    const TryCallFrame = struct {
        call: *const ir.TryCallNamed,
        snapshot: TentativeSnapshot,
        success_payload_unique: bool,
        handler_arm_unique: bool = false,
        stage: TryCallStage = .handler_branch,
    };

    const WalkFrame = union(enum) {
        stream: InstructionStreamFrame,
        if_expr: IfExprFrame,
        case_block: CaseBlockFrame,
        switch_literal: SwitchLiteralFrame,
        switch_return: SwitchReturnFrame,
        union_switch: UnionSwitchFrame,
        union_switch_return: UnionSwitchReturnFrame,
        try_call_named: TryCallFrame,
        guard_block: GuardBlockFrame,
        optional_dispatch: OptionalDispatchFrame,

        fn deinit(self: *WalkFrame, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .stream => {},
                .if_expr => |*frame| frame.snapshot.deinit(allocator),
                .case_block => |*frame| {
                    frame.snapshot.deinit(allocator);
                    if (frame.post_pre) |*post_pre| post_pre.deinit(allocator);
                },
                .switch_literal => |*frame| frame.snapshot.deinit(allocator),
                .switch_return => |*frame| frame.snapshot.deinit(allocator),
                .union_switch => |*frame| frame.snapshot.deinit(allocator),
                .union_switch_return => |*frame| frame.snapshot.deinit(allocator),
                .try_call_named => |*frame| frame.snapshot.deinit(allocator),
                .guard_block => |*frame| frame.snapshot.deinit(allocator),
                .optional_dispatch => |*frame| frame.snapshot.deinit(allocator),
            }
        }
    };

    fn walkStream(self: *TentativeAnalyzer, stream: []const ir.Instruction) error{OutOfMemory}!void {
        var stack: InlineStack(WalkFrame, inline_walk_frame_capacity) = .{};
        defer self.deinitWalkStack(&stack);

        try self.pushWalkStream(&stack, stream);
        while (stack.len() != 0) {
            switch (stack.topPtr().*) {
                .stream => |*frame| try self.stepStreamFrame(&stack, frame),
                .if_expr => |*frame| try self.stepIfExprFrame(&stack, frame),
                .case_block => |*frame| try self.stepCaseBlockFrame(&stack, frame),
                .switch_literal => |*frame| try self.stepSwitchLiteralFrame(&stack, frame),
                .switch_return => |*frame| try self.stepSwitchReturnFrame(&stack, frame),
                .union_switch => |*frame| try self.stepUnionSwitchFrame(&stack, frame),
                .union_switch_return => |*frame| try self.stepUnionSwitchReturnFrame(&stack, frame),
                .try_call_named => |*frame| try self.stepTryCallFrame(&stack, frame),
                .guard_block => |*frame| try self.stepGuardBlockFrame(&stack, frame),
                .optional_dispatch => |*frame| try self.stepOptionalDispatchFrame(&stack, frame),
            }
        }
    }

    fn pushWalkStream(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        stream: []const ir.Instruction,
    ) error{OutOfMemory}!void {
        if (stream.len == 0) return;
        try stack.append(self.allocator, .{ .stream = .{ .stream = stream } });
    }

    fn popWalkFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
    ) void {
        var frame = stack.pop();
        frame.deinit(self.allocator);
    }

    fn deinitWalkStack(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
    ) void {
        while (stack.len() != 0) self.popWalkFrame(stack);
        stack.deinit(self.allocator);
    }

    fn stepStreamFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *InstructionStreamFrame,
    ) error{OutOfMemory}!void {
        if (frame.next_index >= frame.stream.len) {
            self.popWalkFrame(stack);
            return;
        }

        const instr = &frame.stream[frame.next_index];
        frame.next_index += 1;

        const my_id = self.next_id;
        self.next_id += 1;
        try self.classifyCallSite(instr, my_id);
        try self.applyEffect(instr, my_id);
        try self.promoteAtLastUse(my_id);
        try self.pushChildFrame(stack, instr, my_id);
    }

    fn pushChildFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        instr: *const ir.Instruction,
        my_id: arc_liveness.InstructionId,
    ) error{OutOfMemory}!void {
        switch (instr.*) {
            .if_expr => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .if_expr = .{
                    .expr = &instr.if_expr,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .case_block => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .case_block = .{
                    .block = &instr.case_block,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .switch_literal => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .switch_literal = .{
                    .switch_literal = &instr.switch_literal,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .switch_return => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .switch_return = .{
                    .switch_return = &instr.switch_return,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .union_switch => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .union_switch = .{
                    .union_switch = &instr.union_switch,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .union_switch_return => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .union_switch_return = .{
                    .union_switch_return = &instr.union_switch_return,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .try_call_named => {
                const success_payload_unique = self.try_call_success_unique.get(my_id) orelse false;
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .try_call_named = .{
                    .call = &instr.try_call_named,
                    .snapshot = snapshot_value,
                    .success_payload_unique = success_payload_unique,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .guard_block => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .guard_block = .{
                    .guard_block = &instr.guard_block,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            .optional_dispatch => {
                var snapshot_value = try self.snapshot();
                stack.append(self.allocator, .{ .optional_dispatch = .{
                    .optional_dispatch = &instr.optional_dispatch,
                    .snapshot = snapshot_value,
                } }) catch |err| {
                    snapshot_value.deinit(self.allocator);
                    return err;
                };
            },
            else => {},
        }
    }

    fn stepIfExprFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *IfExprFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .then_branch => {
                frame.stage = .else_branch;
                try self.pushWalkStream(stack, frame.expr.then_instrs);
            },
            .else_branch => {
                try self.restore(&frame.snapshot);
                frame.stage = .finish;
                try self.pushWalkStream(stack, frame.expr.else_instrs);
            },
            .finish => {
                try self.restore(&frame.snapshot);
                self.popWalkFrame(stack);
            },
        }
    }

    fn stepCaseBlockFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *CaseBlockFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .pre_stream => {
                frame.stage = .post_pre_snapshot;
                try self.pushWalkStream(stack, frame.block.pre_instrs);
            },
            .post_pre_snapshot => {
                frame.post_pre = try self.snapshot();
                frame.stage = .arm_cond;
            },
            .arm_cond => {
                if (frame.arm_index >= frame.block.arms.len) {
                    frame.stage = .default_stream;
                    return;
                }
                frame.stage = .arm_body;
                try self.pushWalkStream(stack, frame.block.arms[frame.arm_index].cond_instrs);
            },
            .arm_body => {
                frame.stage = .after_arm;
                try self.pushWalkStream(stack, frame.block.arms[frame.arm_index].body_instrs);
            },
            .after_arm => {
                if (frame.post_pre) |*post_pre| {
                    try self.restore(post_pre);
                } else unreachable;
                frame.arm_index += 1;
                frame.stage = .arm_cond;
            },
            .default_stream => {
                frame.stage = .finish;
                try self.pushWalkStream(stack, frame.block.default_instrs);
            },
            .finish => {
                try self.restore(&frame.snapshot);
                self.popWalkFrame(stack);
            },
        }
    }

    fn stepSwitchLiteralFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *SwitchLiteralFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .case_body => {
                if (frame.case_index >= frame.switch_literal.cases.len) {
                    frame.stage = .default_body;
                    return;
                }
                frame.stage = .after_case;
                try self.pushWalkStream(stack, frame.switch_literal.cases[frame.case_index].body_instrs);
            },
            .after_case => {
                try self.restore(&frame.snapshot);
                frame.case_index += 1;
                frame.stage = .case_body;
            },
            .default_body => {
                frame.stage = .finish;
                try self.pushWalkStream(stack, frame.switch_literal.default_instrs);
            },
            .finish => {
                try self.restore(&frame.snapshot);
                self.popWalkFrame(stack);
            },
        }
    }

    fn stepSwitchReturnFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *SwitchReturnFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .case_body => {
                if (frame.case_index >= frame.switch_return.cases.len) {
                    frame.stage = .default_body;
                    return;
                }
                frame.stage = .after_case;
                try self.pushWalkStream(stack, frame.switch_return.cases[frame.case_index].body_instrs);
            },
            .after_case => {
                try self.restore(&frame.snapshot);
                frame.case_index += 1;
                frame.stage = .case_body;
            },
            .default_body => {
                frame.stage = .finish;
                try self.pushWalkStream(stack, frame.switch_return.default_instrs);
            },
            .finish => {
                try self.restore(&frame.snapshot);
                self.popWalkFrame(stack);
            },
        }
    }

    fn stepUnionSwitchFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *UnionSwitchFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .case_body => {
                if (frame.case_index >= frame.union_switch.cases.len) {
                    frame.stage = if (frame.union_switch.has_else) .else_body else .finish;
                    return;
                }
                frame.stage = .after_case;
                try self.pushWalkStream(stack, frame.union_switch.cases[frame.case_index].body_instrs);
            },
            .after_case => {
                try self.restore(&frame.snapshot);
                frame.case_index += 1;
                frame.stage = .case_body;
            },
            .else_body => {
                frame.stage = .after_else;
                try self.pushWalkStream(stack, frame.union_switch.else_instrs);
            },
            .after_else => {
                try self.restore(&frame.snapshot);
                frame.stage = .finish;
            },
            .finish => self.popWalkFrame(stack),
        }
    }

    fn stepUnionSwitchReturnFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *UnionSwitchReturnFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .case_body => {
                if (frame.case_index >= frame.union_switch_return.cases.len) {
                    frame.stage = .finish;
                    return;
                }
                frame.stage = .after_case;
                try self.pushWalkStream(stack, frame.union_switch_return.cases[frame.case_index].body_instrs);
            },
            .after_case => {
                try self.restore(&frame.snapshot);
                frame.case_index += 1;
                frame.stage = .case_body;
            },
            .finish => self.popWalkFrame(stack),
        }
    }

    fn stepTryCallFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *TryCallFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .handler_branch => {
                frame.stage = .after_handler;
                try self.pushWalkStream(stack, frame.call.handler_instrs);
            },
            .after_handler => {
                frame.handler_arm_unique = if (frame.call.handler_result) |hr|
                    self.unique.contains(hr)
                else
                    false;
                try self.restore(&frame.snapshot);
                if (frame.call.payload_local) |pl| {
                    if (frame.success_payload_unique) {
                        try self.unique.put(self.allocator, pl, {});
                    } else {
                        _ = self.unique.remove(pl);
                    }
                }
                frame.stage = .after_success;
                try self.pushWalkStream(stack, frame.call.success_instrs);
            },
            .after_success => {
                const success_arm_unique = if (frame.call.success_result) |sr|
                    self.unique.contains(sr)
                else
                    frame.success_payload_unique;
                try self.restore(&frame.snapshot);
                if (frame.handler_arm_unique and success_arm_unique) {
                    try self.unique.put(self.allocator, frame.call.dest, {});
                } else {
                    _ = self.unique.remove(frame.call.dest);
                }
                self.popWalkFrame(stack);
            },
        }
    }

    fn stepGuardBlockFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *GuardBlockFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .body => {
                frame.stage = .finish;
                try self.pushWalkStream(stack, frame.guard_block.body);
            },
            .finish => {
                try self.restore(&frame.snapshot);
                self.popWalkFrame(stack);
            },
        }
    }

    fn stepOptionalDispatchFrame(
        self: *TentativeAnalyzer,
        stack: *InlineStack(WalkFrame, inline_walk_frame_capacity),
        frame: *OptionalDispatchFrame,
    ) error{OutOfMemory}!void {
        switch (frame.stage) {
            .nil_branch => {
                frame.stage = .struct_branch;
                try self.pushWalkStream(stack, frame.optional_dispatch.nil_instrs);
            },
            .struct_branch => {
                try self.restore(&frame.snapshot);
                frame.stage = .finish;
                try self.pushWalkStream(stack, frame.optional_dispatch.struct_instrs);
            },
            .finish => {
                try self.restore(&frame.snapshot);
                self.popWalkFrame(stack);
            },
        }
    }

    /// Phase 2.6.2 — for every still-pending tuple whose last-use
    /// fires AT `my_id`, promote its extracted locals' uniqueness.
    /// Iterates a snapshot of the pending keys because the helper
    /// mutates the map.
    fn promoteAtLastUse(
        self: *TentativeAnalyzer,
        my_id: arc_liveness.InstructionId,
    ) error{OutOfMemory}!void {
        if (self.tuple_pending.count() == 0) return;
        var keys = std.ArrayListUnmanaged(ir.LocalId).empty;
        defer keys.deinit(self.allocator);
        var it = self.tuple_pending.keyIterator();
        while (it.next()) |k| try keys.append(self.allocator, k.*);
        for (keys.items) |k| try self.promoteExtractedAt(k, my_id);
    }

    fn classifyCallSite(self: *TentativeAnalyzer, instr: *const ir.Instruction, my_id: arc_liveness.InstructionId) error{OutOfMemory}!void {
        if (self.callSiteOwnedMutating(instr)) |info| {
            const is_unique = self.unique.contains(info.receiver);
            try self.result.sites.put(self.allocator, my_id, is_unique);
        }
        if (self.callSiteArgs(instr)) |info| {
            const per_arg = try self.allocator.alloc(bool, info.args.len);
            for (info.args, 0..) |arg, idx| {
                per_arg[idx] = self.unique.contains(arg);
            }
            try self.result.arg_sites.put(self.allocator, my_id, .{
                .target = info.target,
                .per_arg = per_arg,
            });
        }
    }

    const ReceiverInfo = struct { receiver: ir.LocalId };
    const ArgsInfo = struct {
        target: ir.FunctionId,
        args: []const ir.LocalId,
    };

    fn callSiteOwnedMutating(self: *TentativeAnalyzer, instr: *const ir.Instruction) ?ReceiverInfo {
        switch (instr.*) {
            .call_builtin => |cb| {
                const slot = arc_liveness.ownedMutatingBuiltinSlot(cb.name) orelse return null;
                if (slot >= cb.args.len) return null;
                return .{ .receiver = cb.args[slot] };
            },
            .call_named => |cn| {
                if (arc_liveness.ownedMutatingBuiltinSlot(cn.name)) |slot| {
                    if (slot >= cn.args.len) return null;
                    return .{ .receiver = cn.args[slot] };
                }
                if (self.calleeOwnedReceiverSlot(cn.name)) |slot| {
                    if (slot >= cn.args.len) return null;
                    return .{ .receiver = cn.args[slot] };
                }
                return null;
            },
            .call_direct => |cd| {
                const callee = lookupTentativeFunction(self.program, cd.function) orelse return null;
                if (arc_liveness.ownedMutatingBuiltinSlot(callee.name)) |slot| {
                    if (slot >= cd.args.len) return null;
                    return .{ .receiver = cd.args[slot] };
                }
                if (uniqueness_decision.ownedReceiverSlot(callee)) |slot| {
                    if (slot >= cd.args.len) return null;
                    return .{ .receiver = cd.args[slot] };
                }
                return null;
            },
            .try_call_named => |tcn| {
                if (arc_liveness.ownedMutatingBuiltinSlot(tcn.name)) |slot| {
                    if (slot >= tcn.args.len) return null;
                    return .{ .receiver = tcn.args[slot] };
                }
                if (self.calleeOwnedReceiverSlot(tcn.name)) |slot| {
                    if (slot >= tcn.args.len) return null;
                    return .{ .receiver = tcn.args[slot] };
                }
                return null;
            },
            else => return null,
        }
    }

    fn callSiteArgs(self: *TentativeAnalyzer, instr: *const ir.Instruction) ?ArgsInfo {
        switch (instr.*) {
            .call_named => |cn| {
                const target = self.lookupByName(cn.name) orelse return null;
                return .{ .target = target, .args = cn.args };
            },
            .call_direct => |cd| {
                return .{ .target = cd.function, .args = cd.args };
            },
            .try_call_named => |tcn| {
                const target = self.lookupByName(tcn.name) orelse return null;
                return .{ .target = target, .args = tcn.args };
            },
            .tail_call => |tc| {
                const target = self.lookupByName(tc.name) orelse return null;
                return .{ .target = target, .args = tc.args };
            },
            else => return null,
        }
    }

    fn lookupByName(self: *const TentativeAnalyzer, name: []const u8) ?ir.FunctionId {
        for (self.program.functions) |func| {
            if (std.mem.eql(u8, func.name, name)) return func.id;
            if (func.local_name.len != 0 and std.mem.eql(u8, func.local_name, name)) return func.id;
        }
        return null;
    }

    fn calleeOwnedReceiverSlot(self: *const TentativeAnalyzer, name: []const u8) ?usize {
        return uniqueness_decision.ownedReceiverSlotByName(self.program, name);
    }

    fn applyEffect(self: *TentativeAnalyzer, instr: *const ir.Instruction, my_id: arc_liveness.InstructionId) error{OutOfMemory}!void {
        switch (instr.*) {
            .tuple_init => |ti| {
                // Phase 2.6.2 — record per-component uniqueness in a
                // pending entry instead of unconditionally clearing
                // every element. The pending entry resolves at the
                // tuple's last-use (uniqueness flows to extracted
                // locals) or at any escape sink.
                var unique_flags = try self.allocator.alloc(bool, ti.elements.len);
                for (ti.elements, 0..) |elem, i| {
                    unique_flags[i] = self.unique.contains(elem);
                    _ = self.unique.remove(elem);
                    self.escapeIfExtractedLocal(elem);
                    self.escapePending(elem);
                }
                self.removePending(ti.dest);
                try self.tuple_pending.put(self.allocator, ti.dest, .{
                    .components_unique = unique_flags,
                    .extracted = .empty,
                });
                try self.unique.put(self.allocator, ti.dest, {});
            },
            .list_init => |li| {
                for (li.elements) |elem| {
                    _ = self.unique.remove(elem);
                    self.escapeIfExtractedLocal(elem);
                    self.escapePending(elem);
                }
                try self.unique.put(self.allocator, li.dest, {});
            },
            .list_cons => |lc| {
                _ = self.unique.remove(lc.head);
                _ = self.unique.remove(lc.tail);
                self.escapeIfExtractedLocal(lc.head);
                self.escapeIfExtractedLocal(lc.tail);
                self.escapePending(lc.head);
                self.escapePending(lc.tail);
                try self.unique.put(self.allocator, lc.dest, {});
            },
            .map_init => |mi| {
                for (mi.entries) |entry| {
                    _ = self.unique.remove(entry.key);
                    _ = self.unique.remove(entry.value);
                    self.escapeIfExtractedLocal(entry.key);
                    self.escapeIfExtractedLocal(entry.value);
                    self.escapePending(entry.key);
                    self.escapePending(entry.value);
                }
                try self.unique.put(self.allocator, mi.dest, {});
            },
            .struct_init => |si| {
                for (si.fields) |f| {
                    _ = self.unique.remove(f.value);
                    self.escapeIfExtractedLocal(f.value);
                    self.escapePending(f.value);
                }
                try self.unique.put(self.allocator, si.dest, {});
            },
            .union_init => |ui| {
                _ = self.unique.remove(ui.value);
                self.escapeIfExtractedLocal(ui.value);
                self.escapePending(ui.value);
                try self.unique.put(self.allocator, ui.dest, {});
            },
            .make_closure => |mc| {
                // Capturing into a closure escapes every captured
                // local's pending entry — components of any captured
                // tuple_pending can't be promoted afterwards.
                for (mc.captures) |cap| {
                    _ = self.unique.remove(cap);
                    self.escapeIfExtractedLocal(cap);
                    self.escapePending(cap);
                }
            },
            .call_builtin => |cb| {
                for (cb.args) |arg| {
                    self.escapeIfExtractedLocal(arg);
                    self.escapePending(arg);
                }
                if (arc_liveness.ownedMutatingBuiltinSlot(cb.name) != null) {
                    if (cb.args.len > 0) {
                        const slot = arc_liveness.ownedMutatingBuiltinSlot(cb.name).?;
                        if (slot < cb.args.len) {
                            _ = self.unique.remove(cb.args[slot]);
                        }
                    }
                    try self.unique.put(self.allocator, cb.dest, {});
                } else if (arc_liveness.consBuiltinTailSlot(cb.name)) |tail_slot| {
                    // Mirror `uniqueness.Analyzer.applyEffect`'s cons-
                    // tail-at-last-use gate (Layer 2) so the pre-flight
                    // observes the same uniqueness as the production
                    // dataflow the verifier runs: a `:zig.List.cons` dest
                    // inherits the tail's uniqueness ONLY when the tail
                    // was unique AND at its last use here (the rc-1 in-
                    // place fast path). This is what lets a
                    // `List.prepend(accumulator, value)` result be unique
                    // when the accumulator is unique-on-entry, so the
                    // recursive combinator call passes a unique arg to
                    // its `.owned` accumulator slot.
                    const tail_unique_at_last_use = blk: {
                        if (tail_slot >= cb.args.len) break :blk false;
                        const tail = cb.args[tail_slot];
                        if (!self.unique.contains(tail)) break :blk false;
                        const o = self.ownership orelse break :blk false;
                        break :blk o.isLastUseAt(tail, my_id);
                    };
                    if (tail_slot < cb.args.len) {
                        _ = self.unique.remove(cb.args[tail_slot]);
                    }
                    if (tail_unique_at_last_use) {
                        try self.unique.put(self.allocator, cb.dest, {});
                    } else {
                        _ = self.unique.remove(cb.dest);
                    }
                } else if (arc_liveness.isFreshAllocatorBuiltin(cb.name)) {
                    try self.unique.put(self.allocator, cb.dest, {});
                } else {
                    _ = self.unique.remove(cb.dest);
                }
            },
            .call_named => |cn| {
                const pre = try self.snapshotArgUnique(cn.args);
                defer self.allocator.free(pre);
                for (cn.args) |arg| {
                    self.escapeIfExtractedLocal(arg);
                    self.escapePending(arg);
                }
                try self.applyCalleeEffect(cn.name, cn.args, cn.dest, pre);
            },
            .call_direct => |cd| {
                const pre = try self.snapshotArgUnique(cd.args);
                defer self.allocator.free(pre);
                for (cd.args) |arg| {
                    self.escapeIfExtractedLocal(arg);
                    self.escapePending(arg);
                }
                const callee = lookupTentativeFunction(self.program, cd.function);
                if (callee) |func| {
                    try self.applyCalleeEffectWithFunction(func, cd.args, cd.dest, pre);
                } else {
                    _ = self.unique.remove(cd.dest);
                }
            },
            .try_call_named => |tcn| {
                // GAP-P2-03T — a `try_call_named`'s dest is NOT a plain call
                // result: it is the if-else MERGE of the success-arm value and
                // the handler-arm value (ir.zig TryCallNamed; the ZIR lowering
                // binds both arms into `dest`). Classifying dest from the
                // success-callee contract alone (the old
                // `applyCalleeEffect(name, args, dest, pre)` call) ignored the
                // handler arm, which can bind a SHARED/aliased value into the
                // same dest on the no-match path. In the TentativeAnalyzer that
                // over-optimism could admit an UNSOUND `.borrowed -> .owned`
                // promotion (the pre-flight gate this dataflow feeds), so the
                // dest must be classified by MEETING both arm results in
                // `walkChildren` — exactly as the canonical
                // `uniqueness.Analyzer` does.
                //
                // Here in `applyEffect` we only apply the call's ARG effect
                // (consume the receiver, dissolve arg pending entries) and
                // STASH the success-payload's uniqueness for the meet. The
                // stash is required because the meet runs after this arm has
                // cleared the receiver bit and could no longer reconstruct the
                // success-callee contract (uniqueness--04's freshness gate
                // consults the receiver's call-site uniqueness). We do NOT call
                // `applyCalleeEffect` — that would (wrongly) set dest from the
                // success contract alone.
                const pre = try self.snapshotArgUnique(tcn.args);
                defer self.allocator.free(pre);
                const success_payload_unique = try self.calleeContractResultUnique(tcn.name, pre);
                try self.try_call_success_unique.put(self.allocator, my_id, success_payload_unique);

                for (tcn.args) |arg| {
                    self.escapeIfExtractedLocal(arg);
                    self.escapePending(arg);
                }
                if (self.calleeReceiverSlotForTryCall(tcn.name)) |slot| {
                    if (slot < tcn.args.len) {
                        _ = self.unique.remove(tcn.args[slot]);
                    }
                }
            },
            .call_closure => |cc| {
                for (cc.args) |arg| {
                    self.escapeIfExtractedLocal(arg);
                    self.escapePending(arg);
                }
                _ = self.unique.remove(cc.dest);
            },
            .call_dispatch => |cd| {
                for (cd.args) |arg| {
                    self.escapeIfExtractedLocal(arg);
                    self.escapePending(arg);
                }
                _ = self.unique.remove(cd.dest);
            },
            .tail_call => |tc| {
                // Tail-calls also consume their args; their pending
                // entries dissolve.
                for (tc.args) |arg| {
                    self.escapeIfExtractedLocal(arg);
                    self.escapePending(arg);
                }
            },
            .move_value => |mv| {
                try self.propagateTuplePending(mv.dest, mv.source);
                try self.propagateExtractedAlias(mv.dest, mv.source);
                if (self.unique.contains(mv.source)) {
                    _ = self.unique.remove(mv.source);
                    try self.unique.put(self.allocator, mv.dest, {});
                } else {
                    _ = self.unique.remove(mv.dest);
                }
            },
            .share_value => |sv| {
                // Tentative-rewrite-aware effect: when this share's
                // dest flows into an `.owned` arg slot of a downstream
                // call (per the pre-computed RewrittenShareSet), the
                // post-rewrite IR will replace this share with
                // move_value. The uniqueness dataflow under the tentative
                // conventions therefore applies move-style semantics:
                // transfer uniqueness from source to dest.
                //
                // Otherwise apply the original semantics: clear both.
                if (self.rewritten.contains(self.function.id, my_id)) {
                    try self.propagateTuplePending(sv.dest, sv.source);
                    try self.propagateExtractedAlias(sv.dest, sv.source);
                    if (self.unique.contains(sv.source)) {
                        _ = self.unique.remove(sv.source);
                        try self.unique.put(self.allocator, sv.dest, {});
                    } else {
                        _ = self.unique.remove(sv.dest);
                    }
                } else {
                    _ = self.unique.remove(sv.source);
                    _ = self.unique.remove(sv.dest);
                    self.escapeIfExtractedLocal(sv.source);
                    self.escapePending(sv.source);
                }
            },
            .copy_value => |cv| {
                _ = self.unique.remove(cv.source);
                _ = self.unique.remove(cv.dest);
                self.escapeIfExtractedLocal(cv.source);
                self.escapePending(cv.source);
            },
            .borrow_value => |bv| {
                _ = self.unique.remove(bv.dest);
                try self.copyTuplePending(bv.dest, bv.source);
            },
            .local_get => |lg| {
                // `local_get` is a load. The classifier later decides
                // whether to lower it as `move_value` (when source is
                // at last-use), `copy_value` (retain), or
                // `borrow_value` (non-owning alias). The pre-flight
                // must mirror the path-sensitive classification:
                //
                //   * Source at last-use → classifier will emit
                //     `move_value`: propagate (move) tuple_pending,
                //     extracted, and uniqueness from source to dest.
                //   * Source NOT at last-use → classifier will emit
                //     `copy_value` or `borrow_value`: COPY
                //     tuple_pending so subsequent loads in the same
                //     stream still see the source's pending entry,
                //     and uniqueness does NOT transfer.
                //
                // The destructure pattern (`{v, tmp} = v_tmp`) reads
                // the tuple binding via multiple `local_get`s — one
                // per component. Without the copy-on-non-last-use
                // rule, the first load would consume the pending
                // entry, and the second load's `index_get` would see
                // no parent pending — losing the extracted-component
                // uniqueness witness that drives the spectral-norm
                // `iterate` chain.
                const source_at_last_use = blk: {
                    const ownership = self.ownership orelse break :blk false;
                    break :blk ownership.isLastUseAt(lg.source, my_id);
                };
                if (source_at_last_use) {
                    try self.propagateTuplePending(lg.dest, lg.source);
                    try self.propagateExtractedAlias(lg.dest, lg.source);
                    if (self.unique.contains(lg.source)) {
                        _ = self.unique.remove(lg.source);
                        try self.unique.put(self.allocator, lg.dest, {});
                    } else {
                        _ = self.unique.remove(lg.dest);
                    }
                } else {
                    try self.copyTuplePending(lg.dest, lg.source);
                    _ = self.unique.remove(lg.dest);
                }
            },
            .local_set => |ls| {
                try self.propagateTuplePending(ls.dest, ls.value);
                try self.propagateExtractedAlias(ls.dest, ls.value);
                if (self.unique.contains(ls.value)) {
                    _ = self.unique.remove(ls.value);
                    try self.unique.put(self.allocator, ls.dest, {});
                } else {
                    _ = self.unique.remove(ls.dest);
                }
            },
            .param_get => |pg| {
                if (self.fixpoint.isUniqueOnEntry(self.function.id, pg.index)) {
                    try self.unique.put(self.allocator, pg.dest, {});
                } else {
                    _ = self.unique.remove(pg.dest);
                }
            },
            .index_get => |ig| {
                _ = self.unique.remove(ig.dest);
                if (self.tuple_pending.getPtr(ig.object)) |entry| {
                    if (entry.escaped) return;
                    if (ig.index < entry.components_unique.len) {
                        try entry.extracted.append(self.allocator, .{
                            .local = ig.dest,
                            .component_idx = ig.index,
                        });
                        try self.extracted.put(self.allocator, ig.dest, .{
                            .source_tuple = ig.object,
                            .component_idx = ig.index,
                        });
                    }
                }
            },
            .release,
            .retain,
            .ret,
            .cond_return,
            .switch_tag,
            .branch,
            .cond_branch,
            .jump,
            .match_fail,
            .match_error_return,
            .case_break,
            .set_safety,
            => {},
            else => {},
        }
    }

    /// uniqueness--04 (tentative mirror) — convention-pair result-unique
    /// decision keyed by callee name. Delegates to the shared
    /// `uniqueness_decision` authority so it cannot drift from the
    /// canonical `uniqueness.Analyzer`. Unique only when the callee's
    /// signature proves whole-return PU AND the receiver was unique at the
    /// call site; the `.owned`/`.owned` convention pair alone is NOT
    /// sufficient evidence of result freshness.
    fn conventionPairResultUnique(
        self: *const TentativeAnalyzer,
        name: []const u8,
        slot: usize,
        pre_arg_unique: []const bool,
    ) bool {
        return uniqueness_decision.conventionPairResultUnique(self.signatures, self.program, name, slot, pre_arg_unique);
    }

    /// uniqueness--04 (tentative mirror) — convention-pair result-unique
    /// decision keyed by a resolved `call_direct` callee. Delegates to the
    /// shared `uniqueness_decision` authority.
    fn conventionPairResultUniqueByFunction(
        self: *const TentativeAnalyzer,
        function: *const ir.Function,
        slot: usize,
        pre_arg_unique: []const bool,
    ) bool {
        return uniqueness_decision.conventionPairResultUniqueByFunction(self.signatures, function, slot, pre_arg_unique);
    }

    /// GAP-P2-03T (tentative mirror) — whether the SUCCESS-path result of
    /// calling `name` is unique by the callee's runtime contract, given
    /// the pre-call per-arg uniqueness snapshot. Delegates to the shared
    /// `uniqueness_decision` authority — the SAME function the canonical
    /// `uniqueness.Analyzer` consumes — so the `try_call_named`
    /// success-arm classification is identical in both analyzers. Propagates
    /// fresh-wrapper recognition OOM instead of demoting it to "not unique."
    fn calleeContractResultUnique(
        self: *const TentativeAnalyzer,
        name: []const u8,
        pre_arg_unique: []const bool,
    ) std.mem.Allocator.Error!bool {
        return try uniqueness_decision.calleeContractResultUnique(self.allocator, self.signatures, self.program, name, pre_arg_unique);
    }

    /// GAP-P2-03T (tentative mirror) — the receiver slot a `try_call_named`
    /// to `name` consumes when its success-callee contract is
    /// owned-mutating. Delegates to the shared `uniqueness_decision`
    /// authority. Used by `applyEffect`'s `try_call_named` arg-effect to
    /// clear the consumed receiver's uniqueness, matching the plain-call
    /// receiver removal.
    fn calleeReceiverSlotForTryCall(self: *const TentativeAnalyzer, name: []const u8) ?usize {
        return uniqueness_decision.calleeReceiverSlotForTryCall(self.program, name);
    }

    fn applyCalleeEffect(
        self: *TentativeAnalyzer,
        name: []const u8,
        args: []const ir.LocalId,
        dest: ir.LocalId,
        pre_arg_unique: []const bool,
    ) error{OutOfMemory}!void {
        if (arc_liveness.ownedMutatingBuiltinSlot(name)) |slot| {
            if (slot < args.len) {
                _ = self.unique.remove(args[slot]);
            }
            try self.unique.put(self.allocator, dest, {});
            try self.synthesizeReturnPendingByName(name, args, dest, pre_arg_unique);
            return;
        }
        // uniqueness--04: fresh-allocator wrappers (unique on every path)
        // take precedence over the convention-pair gate, mirroring the
        // canonical `uniqueness.Analyzer`.
        if (try self.calleeIsFreshAllocatorWrapper(name)) {
            try self.unique.put(self.allocator, dest, {});
            return;
        }
        if (self.calleeOwnedReceiverSlot(name)) |slot| {
            // Receiver consumed regardless of result freshness.
            if (slot < args.len) {
                _ = self.unique.remove(args[slot]);
            }
            // uniqueness--04: the convention pair does NOT prove the result
            // is fresh. Mark dest unique ONLY with a whole-return-PU
            // signature witness AND a unique receiver at this call site,
            // matching the canonical `uniqueness.Analyzer`. Keeping this
            // tentative-rewrite dataflow in lockstep prevents it from
            // promoting a parameter on a false uniqueness assumption.
            if (self.conventionPairResultUnique(name, slot, pre_arg_unique)) {
                try self.unique.put(self.allocator, dest, {});
            } else {
                _ = self.unique.remove(dest);
            }
            try self.synthesizeReturnPendingByName(name, args, dest, pre_arg_unique);
            return;
        }
        _ = self.unique.remove(dest);
        try self.synthesizeReturnPendingByName(name, args, dest, pre_arg_unique);
    }

    fn applyCalleeEffectWithFunction(
        self: *TentativeAnalyzer,
        function: *const ir.Function,
        args: []const ir.LocalId,
        dest: ir.LocalId,
        pre_arg_unique: []const bool,
    ) error{OutOfMemory}!void {
        if (arc_liveness.ownedMutatingBuiltinSlot(function.name)) |slot| {
            if (slot < args.len) {
                _ = self.unique.remove(args[slot]);
            }
            try self.unique.put(self.allocator, dest, {});
            try self.synthesizeReturnPendingFromSig(function.id, args, dest, pre_arg_unique);
            return;
        }
        // uniqueness--04: fresh-allocator wrappers take precedence over the
        // convention-pair gate.
        if (try uniqueness_decision.isFreshAllocatorWrapper(self.allocator, function, self.program)) {
            try self.unique.put(self.allocator, dest, {});
            return;
        }
        if (uniqueness_decision.ownedReceiverSlot(function)) |slot| {
            // Receiver consumed regardless of result freshness.
            if (slot < args.len) {
                _ = self.unique.remove(args[slot]);
            }
            // uniqueness--04: gate dest-unique on the whole-return-PU
            // signature witness AND the receiver's call-site uniqueness.
            if (self.conventionPairResultUniqueByFunction(function, slot, pre_arg_unique)) {
                try self.unique.put(self.allocator, dest, {});
            } else {
                _ = self.unique.remove(dest);
            }
            try self.synthesizeReturnPendingFromSig(function.id, args, dest, pre_arg_unique);
            return;
        }
        _ = self.unique.remove(dest);
        try self.synthesizeReturnPendingFromSig(function.id, args, dest, pre_arg_unique);
    }

    fn calleeIsFreshAllocatorWrapper(self: *const TentativeAnalyzer, name: []const u8) std.mem.Allocator.Error!bool {
        if (self.fresh_wrapper_memo) |memo| {
            if (memo.get(name)) |cached| return cached;
        }
        const fresh = try uniqueness_decision.isFreshAllocatorWrapperByName(self.allocator, self.program, name);
        if (self.fresh_wrapper_memo) |memo| {
            try memo.put(self.allocator, name, fresh);
        }
        return fresh;
    }

    fn snapshot(self: *TentativeAnalyzer) error{OutOfMemory}!TentativeSnapshot {
        var copy: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
        var iter = self.unique.keyIterator();
        while (iter.next()) |k| {
            try copy.put(self.allocator, k.*, {});
        }
        return TentativeSnapshot{ .set = copy };
    }

    fn restore(self: *TentativeAnalyzer, snap: *const TentativeSnapshot) error{OutOfMemory}!void {
        self.unique.clearRetainingCapacity();
        var iter = snap.set.keyIterator();
        while (iter.next()) |k| {
            try self.unique.put(self.allocator, k.*, {});
        }
    }
};

const TentativeSnapshot = struct {
    set: std.AutoHashMapUnmanaged(ir.LocalId, void),

    fn deinit(self: *const TentativeSnapshot, allocator: std.mem.Allocator) void {
        var mut = self.*;
        mut.set.deinit(allocator);
    }
};

// The owned-receiver-slot lookup and the fresh-allocator-wrapper recognition
// that used to live here (duplicated from `uniqueness.zig` to avoid the
// `arc_param_convention -> uniqueness_interprocedural -> uniqueness` import
// cycle) are now the single source of truth in the leaf module
// `uniqueness_decision.zig`, shared with the canonical `uniqueness.Analyzer`.
// Consolidating them closes audit follow-up FU-15: the two copies had already
// drifted (this copy's scanner hand-maintained a variant list with an
// `else => {}` instead of the canonical `ir.forEachChildStream`, so it would
// have silently dropped any new child-stream-bearing instruction). The
// `TentativeAnalyzer`'s method wrappers (`calleeOwnedReceiverSlot`,
// `calleeIsFreshAllocatorWrapper`, `conventionPairResultUnique`, etc.) all
// delegate into that module.

const TentativeDemotionWalker = struct {
    allocator: std.mem.Allocator,
    caller: *const ir.Function,
    program: *const ir.Program,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    uniqueness: *const TentativeFunctionUniqueness,
    program_uniqueness: *uniqueness_interprocedural.ProgramUniqueness,
    callers_of: *const std.AutoHashMapUnmanaged(ir.FunctionId, std.ArrayListUnmanaged(ir.FunctionId)),
    worklist: *std.ArrayListUnmanaged(ir.FunctionId),
    in_worklist: *std.AutoHashMapUnmanaged(ir.FunctionId, void),
    next_id: arc_liveness.InstructionId,

    fn walkStream(self: *TentativeDemotionWalker, stream: []const ir.Instruction) error{OutOfMemory}!void {
        var stack: InlineStack(InstructionStreamFrame, inline_walk_frame_capacity) = .{};
        var child_streams: InlineStack([]const ir.Instruction, inline_child_stream_capacity) = .{};
        defer {
            stack.deinit(self.allocator);
            child_streams.deinit(self.allocator);
        }

        if (stream.len != 0) {
            try stack.append(self.allocator, .{ .stream = stream });
        }

        while (stack.len() != 0) {
            const frame = stack.topPtr();
            if (frame.next_index >= frame.stream.len) {
                _ = stack.pop();
                continue;
            }

            const instr = &frame.stream[frame.next_index];
            frame.next_index += 1;

            const my_id = self.next_id;
            self.next_id += 1;
            try self.maybeDemoteCallee(my_id);
            try collectChildStreams(self.allocator, instr, &child_streams);
            var child_index = child_streams.len();
            while (child_index > 0) {
                child_index -= 1;
                try stack.append(self.allocator, .{ .stream = child_streams.get(child_index) });
            }
        }
    }

    fn maybeDemoteCallee(self: *TentativeDemotionWalker, my_id: arc_liveness.InstructionId) error{OutOfMemory}!void {
        const arg_info = self.uniqueness.arg_sites.get(my_id) orelse return;
        const callee = lookupTentativeFunction(self.program, arg_info.target) orelse return;

        const callee_slots = self.program_uniqueness.by_function.get(callee.id) orelse return;
        for (callee.param_conventions, 0..) |conv, slot_idx| {
            if (slot_idx >= callee_slots.len) break;
            if (conv != .owned) continue;
            if (!callee_slots[slot_idx]) continue;
            if (slot_idx >= arg_info.per_arg.len) {
                callee_slots[slot_idx] = false;
                try self.enqueueCallers(callee.id);
                continue;
            }
            if (!arg_info.per_arg[slot_idx]) {
                callee_slots[slot_idx] = false;
                try self.enqueueCallers(callee.id);
            }
        }
    }

    fn enqueueCallers(self: *TentativeDemotionWalker, callee_id: ir.FunctionId) error{OutOfMemory}!void {
        const list = self.callers_of.get(callee_id) orelse return;
        for (list.items) |caller_id| {
            if (!self.in_worklist.contains(caller_id)) {
                try self.worklist.append(self.allocator, caller_id);
                try self.in_worklist.put(self.allocator, caller_id, {});
            }
        }
        if (!self.in_worklist.contains(callee_id)) {
            try self.worklist.append(self.allocator, callee_id);
            try self.in_worklist.put(self.allocator, callee_id, {});
        }
    }
};

/// Look up a function by id and return a mutable pointer (the IR
/// builder's slice is conceptually const, but the inference pass
/// mutates `param_conventions` via @constCast at the seam).
fn lookupFunctionMut(program: *const ir.Program, function_id: ir.FunctionId) ?*ir.Function {
    for (program.functions, 0..) |func, idx| {
        if (func.id == function_id) {
            return @constCast(&program.functions[idx]);
        }
    }
    return null;
}

/// Single-iteration audit predicate: does `(function, slot_index)`
/// pass conditions (1)–(3)?
///
/// `lift_set` is the *current* state of the audit's eligibility set.
/// A `param_get` chain root only counts as audit-eligible when its
/// slot is already in the set — fixpoint iteration ensures we
/// converge to the largest consistent set.
fn slotPassesAuditConditions(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    slot_index: usize,
    signatures: *const uniqueness_signature.ProgramSignatures,
    sites_by_target: *const SitesByTarget,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    function_index: *const std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function),
    lift_set: *const LiftSet,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    program: ?*const ir.Program,
) !bool {
    // Condition (1): signature must be CU or PU.
    if (!signatures.isCuOrPu(function.id, slot_index)) return false;

    // Condition (2) + (3): every call site's local check passes AND
    // every chain root either ends at a non-param source or at a
    // param slot already in the lift set.
    const sites = sites_by_target.get(function.id);
    if (sites.len == 0) return false; // No callers — nothing to lift. (Conservative.)

    for (sites) |site| {
        if (site.args.len <= slot_index) continue;
        const eligible = try siteAuditEligible(
            allocator,
            site,
            slot_index,
            ownerships,
            function_index,
            lift_set,
        );
        if (!eligible) return false;
    }

    // Condition (4): the slot must satisfy `shouldPromoteSlot`'s
    // anchor requirement. `shouldPromoteSlot` will only promote a
    // slot when EITHER the slot has a self-recursive consume site,
    // OR the body forwards the param into an owned-mutating
    // builtin's receiver (the Zap-fn-wrapper-around-zig-builtin
    // pattern), OR — Phase 1.3 extension — the body forwards the
    // param into a Zap-function call whose corresponding slot is
    // ALSO in `lift_set`. Without an anchor the slot will not
    // actually promote in `evaluateFunction`, and adding it to
    // `lift_set` would surface as an inconsistent chain when
    // `siteConsumesSlot`'s veto check sees the parent's slot stuck
    // `.borrowed` post-fixpoint — producing the double-release at
    // runtime.
    //
    // The third anchor case (forward-to-lifted-callee) closes the
    // gap that fannkuch's `advance_perm` exhibits: it forwards
    // `count` to `rotate_loop` (a Zap function, not a builtin), so
    // without the extension `advance_perm`'s `count` slot would
    // never satisfy the anchor and the chain would freeze at
    // `advance_perm`. With the extension, `advance_perm`'s
    // `count`-slot anchor is satisfied as soon as `rotate_loop`'s
    // matching slot enters `lift_set`.
    //
    // We require BOTH the chain consistency AND the matching anchor
    // because the audit's promise to consumers is "if I add (F, i)
    // to lift_set, F's slot i WILL be promoted to .owned by the end
    // of the inferConventions iteration." Without the anchor, that
    // promise breaks.
    var has_self_recursive = false;
    for (sites) |site| {
        if (site.is_self_recursive) {
            has_self_recursive = true;
            break;
        }
    }
    if (!has_self_recursive and !bodyConsumesParamViaOwnedSinkWithProgram(function, slot_index, lift_set, name_to_id, program)) {
        return false;
    }

    return true;
}

/// Per-call-site audit predicate. Mirrors `siteConsumesSlot`'s local
/// check but replaces the hard borrowed-source veto with a recursive
/// chain-eligibility query against the in-progress `lift_set`.
fn siteAuditEligible(
    allocator: std.mem.Allocator,
    site: CallSite,
    slot_index: usize,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    function_index: *const std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function),
    lift_set: *const LiftSet,
) !bool {
    switch (site.kind) {
        .tail_call => {
            // Self-recursive tail-call args are consumed by definition;
            // they NEVER terminate at a `param_get` of a different
            // parameter (they pass the same locals as the caller's),
            // so the audit succeeds when the call is self-recursive.
            // Non-self-recursive tail calls would be a Zap-level
            // surprise — treat conservatively as audit-fail.
            if (site.is_self_recursive) return true;
            return false;
        },
        .regular => |info| {
            const source = info.share_sources[slot_index] orelse return false;
            const share_id = info.share_instr_ids[slot_index].?;

            const fn_ownership = ownerships.get(site.enclosing_function_id) orelse return false;
            const last_use = fn_ownership.last_use_map.get(source) orelse return false;
            if (last_use != share_id) return false;

            const caller_func = function_index.get(site.enclosing_function_id) orelse return false;
            if (!try chainIsConsumeMode(allocator, caller_func, fn_ownership, source, share_id)) return false;

            const root_local = try traceAliasChainToRoot(allocator, caller_func, source);
            if (try paramSlotForLocal(allocator, caller_func, root_local)) |param_slot| {
                // Phase 1.8 item #4 — bounded-borrow refinement. Compute
                // the consume call's last-use id from the share_value's
                // dest (= site.args[slot_index]). Refetches whose
                // lifetime ends at or before this id are bounded
                // within the consume call's argument-evaluation window
                // and don't block promotion.
                const share_dest = site.args[slot_index];
                const consume_last_use_opt = fn_ownership.last_use_map.get(share_dest);
                const last_use_map_opt: ?*const std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId) =
                    if (consume_last_use_opt != null) &fn_ownership.last_use_map else null;
                const consume_last_use: arc_liveness.InstructionId = consume_last_use_opt orelse 0;
                if (try paramSlotIsRefetchedAfter(allocator, caller_func, param_slot, root_local, share_id, last_use_map_opt, consume_last_use)) return false;
                // Reflexive self-loop bootstrap. When a self-recursive
                // call passes the SAME slot straight back to itself
                // (chain root is `param_get` of `slot_index`, and this
                // very call targets the enclosing function), the chain
                // is trivially consistent: the parameter the recursion
                // consumes is the same parameter the recursion receives,
                // so there is exactly one linear owner threaded across
                // the recursion. This breaks the lift_set chicken-and-
                // egg for a single-function PU cycle (the reject branch
                // of `Enum.filter_next`/`reject_next` re-passes the
                // borrowed accumulator unchanged) without needing the
                // slot to already be in lift_set. Soundness is still
                // gated by the uniqueness pre-flight
                // (`liftSetSurvivesUniquenessCheck`) and the final
                // verifier — this only makes the slot a CANDIDATE.
                if (site.is_self_recursive and param_slot == slot_index) {
                    return true;
                }
                // The audit's chain-consistency core: when the chain
                // root is a `param_get` of a `.borrowed` parameter,
                // the audit succeeds only when that parameter slot is
                // ALSO in the lift set. This is the recursive
                // condition that makes the fixpoint sound.
                if (param_slot < caller_func.param_conventions.len and
                    caller_func.param_conventions[param_slot] == .borrowed)
                {
                    return liftSetContains(lift_set, caller_func.id, param_slot);
                }
            }
            return true;
        },
    }
}

fn countOwnedSlots(function: *const ir.Function) usize {
    var count: usize = 0;
    for (function.param_conventions) |conv| {
        if (conv == .owned) count += 1;
    }
    return count;
}

/// One call-site entry. The inference rule runs over these.
const CallSite = struct {
    /// The function inside which this call appears. Used to look up
    /// the caller's `ArcOwnership` for last-use queries.
    enclosing_function_id: ir.FunctionId,
    /// `true` when this call is self-recursive (the callee equals the
    /// enclosing function).
    is_self_recursive: bool,
    /// Args slice copied as-is from the call instruction.
    args: []const ir.LocalId,
    /// `last_use_query`: each call shape registers the InstructionId
    /// the arc_liveness analyzer assigns to "the moment the source
    /// local is consumed". For tail_call the share/release pair is
    /// already elided by the IrBuilder (Phase E.8) so the consume
    /// signal is the tail_call itself; we treat self-recursive
    /// tail_calls as automatic consume sites. For non-tail call
    /// sites, the consume signal lives on the *share_value* preceding
    /// the call. The inference pass passes both candidates to
    /// `evaluateCallSiteSlot` which picks the right last-use anchor.
    kind: CallKind,
};

const CallKind = union(enum) {
    /// Tail call. The args list is the tail_call's args; every arg is
    /// consumed by the tail jump (the frame goes away).
    tail_call,
    /// Regular call. `share_sources[i]` is the *source local* that
    /// the IrBuilder's `share_value` instruction lifted into
    /// `args[i]`. When the source is null the slot was either non-ARC
    /// or passed without a `share_value` (rare — generally the IR
    /// builder elides the share for `borrow` mode), and the
    /// inference defers to the safe default for that slot.
    regular: struct {
        /// Per-arg-slot: the LocalId of the share_value instruction's
        /// `source` field, when the IR builder emitted a
        /// `share_value{dest=args[i], source=...}` for slot i.
        /// `null` means no share was emitted for that slot.
        share_sources: []const ?ir.LocalId,
        /// Per-arg-slot: the InstructionId of the share_value
        /// instruction. Used as the last-use anchor for the source.
        share_instr_ids: []const ?arc_liveness.InstructionId,
    },
};

const SitesByTarget = struct {
    map: std.AutoHashMap(ir.FunctionId, std.ArrayList(CallSite)),
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator) SitesByTarget {
        return .{
            .map = std.AutoHashMap(ir.FunctionId, std.ArrayList(CallSite)).init(allocator),
            .allocator = allocator,
        };
    }

    fn deinit(self: *SitesByTarget) void {
        var iter = self.map.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.map.deinit();
    }

    fn append(self: *SitesByTarget, target: ir.FunctionId, site: CallSite) !void {
        const gop = try self.map.getOrPut(target);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(self.allocator, site);
    }

    fn get(self: *const SitesByTarget, target: ir.FunctionId) []const CallSite {
        if (self.map.getPtr(target)) |list| return list.items;
        return &.{};
    }
};

fn collectCallSites(
    allocator: std.mem.Allocator,
    caller: *const ir.Function,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    sites: *SitesByTarget,
) !void {
    // We need both per-instruction ids (so that share_value sites can
    // be paired with their last-use anchor in `last_use_map`) and a
    // call-by-call view that pairs each call with the share_values
    // that prepared its args. Walk every instruction stream in
    // depth-first order; assign ids in lockstep with
    // `arc_liveness.assignInstructionIds` so the InstructionIds we
    // record match the ones in the caller's `ArcOwnership.last_use_map`.

    var walker = SiteWalker{
        .allocator = allocator,
        .caller = caller,
        .name_to_id = name_to_id,
        .sites = sites,
    };
    for (caller.body) |block| {
        try walker.walkStream(block.instructions);
    }
}

const SiteWalker = struct {
    allocator: std.mem.Allocator,
    caller: *const ir.Function,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    sites: *SitesByTarget,
    /// Running instruction id, mirrored from `arc_liveness`'s
    /// depth-first traversal order. Both walkers must agree on the id
    /// assignment so cross-pass comparisons against `last_use_map` are
    /// meaningful.
    next_id: arc_liveness.InstructionId = 0,

    /// Per-stream: most recently observed `share_value{dest=X, source=Y}`
    /// table. Maps args[i]'s shared local back to its source. Tracked
    /// per-stream because share_values do not cross structural
    /// boundaries (the IR builder emits share/call/release as a single
    /// stream-local sequence). The maps are stack-local on each
    /// `walkStream` invocation so nested recursion does not clobber
    /// outer-scope tables.
    fn walkStream(self: *SiteWalker, stream: []const ir.Instruction) error{OutOfMemory}!void {
        const StreamFrame = struct {
            stream: []const ir.Instruction,
            next_index: usize = 0,
            share_dest_to_source: std.AutoHashMapUnmanaged(ir.LocalId, ir.LocalId) = .empty,
            share_dest_to_id: std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId) = .empty,

            fn deinit(frame: *@This(), allocator: std.mem.Allocator) void {
                frame.share_dest_to_source.deinit(allocator);
                frame.share_dest_to_id.deinit(allocator);
            }
        };

        var stack: InlineStack(StreamFrame, inline_walk_frame_capacity) = .{};
        var child_streams: InlineStack([]const ir.Instruction, inline_child_stream_capacity) = .{};
        defer {
            while (stack.len() != 0) {
                var frame = stack.pop();
                frame.deinit(self.allocator);
            }
            stack.deinit(self.allocator);
            child_streams.deinit(self.allocator);
        }

        if (stream.len != 0) {
            try stack.append(self.allocator, .{ .stream = stream });
        }

        while (stack.len() != 0) {
            const frame = stack.topPtr();
            if (frame.next_index >= frame.stream.len) {
                var done = stack.pop();
                done.deinit(self.allocator);
                continue;
            }

            const instr = &frame.stream[frame.next_index];
            frame.next_index += 1;

            const id = self.next_id;
            self.next_id += 1;
            try self.processInstruction(
                instr,
                id,
                &frame.share_dest_to_source,
                &frame.share_dest_to_id,
            );
            try collectChildStreams(self.allocator, instr, &child_streams);
            var child_index = child_streams.len();
            while (child_index > 0) {
                child_index -= 1;
                try stack.append(self.allocator, .{ .stream = child_streams.get(child_index) });
            }
        }
    }

    fn processInstruction(
        self: *SiteWalker,
        instr: *const ir.Instruction,
        id: arc_liveness.InstructionId,
        share_dest_to_source: *std.AutoHashMapUnmanaged(ir.LocalId, ir.LocalId),
        share_dest_to_id: *std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId),
    ) !void {
        switch (instr.*) {
            .share_value => |sv| {
                try share_dest_to_source.put(self.allocator, sv.dest, sv.source);
                try share_dest_to_id.put(self.allocator, sv.dest, id);
            },
            .tail_call => |tc| {
                // Self-recursive tail call. By Phase E.8 invariants
                // every arg is at the consume position (the frame
                // is replaced by the next iteration). Record as a
                // tail-call site against the function whose name
                // matches the caller.
                const target_id = self.name_to_id.get(tc.name) orelse return;
                try self.sites.append(target_id, .{
                    .enclosing_function_id = self.caller.id,
                    .is_self_recursive = target_id == self.caller.id,
                    .args = tc.args,
                    .kind = .tail_call,
                });
            },
            .call_named => |cn| {
                const target_id = self.name_to_id.get(cn.name) orelse return;
                try self.recordRegularCall(
                    target_id,
                    cn.args,
                    share_dest_to_source,
                    share_dest_to_id,
                );
            },
            .call_direct => |cd| {
                try self.recordRegularCall(
                    cd.function,
                    cd.args,
                    share_dest_to_source,
                    share_dest_to_id,
                );
            },
            .try_call_named => |tcn| {
                const target_id = self.name_to_id.get(tcn.name) orelse return;
                try self.recordRegularCall(
                    target_id,
                    tcn.args,
                    share_dest_to_source,
                    share_dest_to_id,
                );
            },
            // Indirect / unresolvable invocation forms record NO
            // convention-binding site here, and that is correct: a site
            // is what could PROMOTE a slot to `.owned`, but a function
            // reached this way must instead be VETOED from promotion
            // entirely (`runConventionInferenceFixpoint` skips every
            // function in `ir.collectValueEscapingFunctions`). Recording
            // these as direct sites would be unsound — they do not carry
            // the at-last-use consume guarantee a direct caller does.
            //   * `call_dispatch` resolves to a clause group; the group
            //     (and its clause entrypoints) is in the escaping set, so
            //     its parameters stay `.borrowed`.
            //   * `call_closure` invokes a function VALUE; whatever named
            //     function flowed into it was materialized by a
            //     `make_closure`, which the escaping set captures.
            //   * `call_builtin` targets a runtime intrinsic, not a Zap
            //     function with inferred conventions.
            .call_dispatch,
            .call_closure,
            .call_builtin,
            => {},
            else => {},
        }
    }

    fn recordRegularCall(
        self: *SiteWalker,
        target_id: ir.FunctionId,
        args: []const ir.LocalId,
        share_dest_to_source: *const std.AutoHashMapUnmanaged(ir.LocalId, ir.LocalId),
        share_dest_to_id: *const std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId),
    ) !void {
        const share_sources = try self.allocator.alloc(?ir.LocalId, args.len);
        const share_ids = try self.allocator.alloc(?arc_liveness.InstructionId, args.len);
        for (args, 0..) |arg_local, idx| {
            if (share_dest_to_source.get(arg_local)) |src| {
                share_sources[idx] = src;
                share_ids[idx] = share_dest_to_id.get(arg_local).?;
            } else {
                share_sources[idx] = null;
                share_ids[idx] = null;
            }
        }
        try self.sites.append(target_id, .{
            .enclosing_function_id = self.caller.id,
            .is_self_recursive = target_id == self.caller.id,
            .args = args,
            .kind = .{ .regular = .{
                .share_sources = share_sources,
                .share_instr_ids = share_ids,
            } },
        });
    }
};

fn evaluateFunction(
    allocator: std.mem.Allocator,
    function: *ir.Function,
    sites_by_target: *const SitesByTarget,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    function_index: *const std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function),
    lift_set: *const LiftSet,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    program: ?*const ir.Program,
) !void {
    if (function.param_conventions.len == 0) return;

    const sites = sites_by_target.get(function.id);
    if (sites.len == 0) return;

    // For each ARC-managed parameter slot, evaluate the three
    // conditions. Mutate via @constCast at the seam — the slice
    // header is `const` to the rest of the IR but writeable here by
    // design.
    const conventions: MutableConventions = @constCast(function.param_conventions);
    for (conventions, 0..) |*conv_ptr, slot_index| {
        if (conv_ptr.* != .borrowed) continue;
        if (try shouldPromoteSlot(allocator, function, slot_index, sites, ownerships, function_index, lift_set, name_to_id, program)) {
            conv_ptr.* = .owned;
        }
    }
}

fn shouldPromoteSlot(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    slot_index: usize,
    sites: []const CallSite,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    function_index: *const std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function),
    lift_set: *const LiftSet,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    program: ?*const ir.Program,
) !bool {
    var has_self_recursive = false;
    for (sites) |site| {
        if (site.args.len <= slot_index) {
            // The call uses fewer args than this slot. That means it
            // does not constrain the slot's convention; skip it
            // (this can occur for variadic-shaped clauses, though
            // Zap functions today have fixed arity).
            continue;
        }
        const consumes = try siteConsumesSlot(allocator, site, slot_index, ownerships, function_index, lift_set);
        if (!consumes) return false;
        if (site.is_self_recursive) has_self_recursive = true;
    }
    // Condition 1: at least one consume-side anchor exists for this
    // slot. The original phrasing required at least one self-recursive
    // call site, which is the canonical k-nucleotide accumulator
    // pattern. Phase 4 (dense Map) of the implementation plan adds a
    // second anchor: the function body forwards `slot_index` directly
    // into a consuming call_builtin slot. This covers `lib/map.zap`'s
    // thin `Map.put` Zap-fn wrapper, which simply forwards the receiver
    // to `:zig.Map.put(...)`, and `lib/list.zap`'s element-writing
    // wrappers, whose value parameter is stored directly into the list
    // buffer. These runtime ABI consume sites are semantically
    // equivalent to a self-recursive consumer for inference purposes.
    //
    // Without this extension the wrapper stays `.borrowed`, every
    // caller of `Map.put` emits a retain around the call, the
    // receiver enters the runtime with refcount >= 2, and the rc-1
    // fast path never fires — the source of the k-nucleotide perf
    // regression after the dense Map flip.
    //
    // Phase 1.3 chain-consistency extension: also accept forwarding
    // into a Zap function call whose slot is in `lift_set`. The
    // audit's monotone fixpoint guarantees that ALL slots in
    // `lift_set` will be promoted to `.owned` together, so a
    // function whose only anchor is a forward into another
    // lift-eligible slot still satisfies the consume-side property
    // when the iteration converges.
    if (!has_self_recursive and !bodyConsumesParamViaOwnedSinkWithProgram(function, slot_index, lift_set, name_to_id, program)) {
        return false;
    }
    return true;
}

/// Does the function's body forward `param_index` into a consuming
/// call_builtin slot OR an owned slot of a Zap function call? Walks
/// the function's instruction streams and tracks
/// the SSA chain from `param_get` to the call, allowing intermediate
/// `move_value`, `local_get`, `borrow_value`, and `share_value`
/// aliases.
///
/// `lift_set` and `name_to_id` are optional. When provided, the check
/// also accepts forwarding into a Zap function call whose
/// corresponding slot is in `lift_set` — this is the chain-consistency
/// extension for Phase 1.3 that allows a parameter slot to be
/// considered "consumed via a downstream owned callee" when the
/// downstream slot is itself being promoted in lockstep. Without this
/// extension, a function like fannkuch's `advance_perm` (which only
/// forwards `count` into `rotate_loop` — not into a call_builtin)
/// would never satisfy `shouldPromoteSlot`'s anchor requirement, and
/// the `count` chain through `advance_perm` could not be lifted even
/// when the rest of the chain is consistent.
///
/// The check is structural — we don't need a full last-use proof
/// here because the inference's outer condition (every caller passes
/// at last use) is what makes the promotion sound on the caller
/// side, and the matching consume effect inside the wrapper's body
/// is supplied by `arc_ownership.rewriteOwnedConsumeBuiltinSites`
/// (which gates on per-call-site last-use independently). Inside the
/// wrapper, the receiver flows directly into the consume site, so
/// the structural check is sufficient.
fn bodyConsumesParamViaOwnedBuiltin(
    function: *const ir.Function,
    param_index: usize,
) bool {
    return bodyConsumesParamViaOwnedSink(function, param_index, null, null);
}

/// Extended variant that also accepts forwarding into a Zap-function
/// call whose corresponding slot is in `lift_set` (or already has a
/// `.owned` convention).
fn bodyConsumesParamViaOwnedSink(
    function: *const ir.Function,
    param_index: usize,
    lift_set: ?*const LiftSet,
    name_to_id: ?*const std.StringHashMapUnmanaged(ir.FunctionId),
) bool {
    return bodyConsumesParamViaOwnedSinkWithProgram(function, param_index, lift_set, name_to_id, null);
}

/// Phase 2.3 — variant that also receives the `program` so the
/// anchor check can resolve the callee's `param_conventions[idx]`
/// directly. Without the program, the helper relies solely on the
/// `lift_set` predicate, which under-detects functions that have
/// ALREADY been promoted to `.owned` by a previous fixpoint
/// iteration. The previous behaviour blocked the chain at the
/// List.set wrapper because the wrapper's slot 0 was never
/// added to lift_set (its callers were across structs and
/// per-struct lift_set is empty).
fn bodyConsumesParamViaOwnedSinkWithProgram(
    function: *const ir.Function,
    param_index: usize,
    lift_set: ?*const LiftSet,
    name_to_id: ?*const std.StringHashMapUnmanaged(ir.FunctionId),
    program: ?*const ir.Program,
) bool {
    // Cap the alias-set size to keep the analysis bounded. Map.put,
    // Map.delete, Map.merge wrappers use a single param_get plus a
    // single share_value, so even nested generic functions stay well
    // under this threshold.
    const max_aliases: usize = 256;
    var alias_buf: [max_aliases]ir.LocalId = undefined;
    var alias_len: usize = 0;

    // Forward closure: starting from every `param_get index=param_index`
    // dest in the function body, follow `move_value`/`local_get`/
    // `borrow_value`/`share_value` chains. Iterate until the alias set
    // stops growing.
    var changed = true;
    while (changed) {
        changed = false;
        for (function.body) |block| {
            if (collectParamAliasesIntoStream(block.instructions, @intCast(param_index), &alias_buf, &alias_len, max_aliases)) {
                changed = true;
            }
        }
    }
    if (alias_len == 0) return false;

    // Now scan for any builtin consuming slot that can accept a
    // last-use owner and whose argument is in `alias_buf[0..alias_len]`.
    for (function.body) |block| {
        if (streamHasOwnedBuiltinConsumingAlias(block.instructions, alias_buf[0..alias_len])) return true;
    }
    // Phase 1.3 chain-consistency extension: also check for forwarding
    // into a Zap function call whose corresponding slot is in the
    // current `lift_set` (audit prediction) or already promoted to
    // `.owned`. This is what allows a function like fannkuch's
    // `advance_perm` (which only forwards `count` into `rotate_loop`)
    // to satisfy the anchor requirement when the entire chain is being
    // promoted in lockstep.
    //
    // Phase 2.3: also accept callees whose slot is ALREADY `.owned`
    // in the program's param_conventions. Promotions are sticky once
    // they fire, so a slot that was promoted in a previous fixpoint
    // iteration provides a valid anchor for any unpromoted caller.
    if (lift_set != null and name_to_id != null) {
        for (function.body) |block| {
            if (streamHasOwnedZapCalleeConsumingAlias(
                block.instructions,
                alias_buf[0..alias_len],
                lift_set.?,
                name_to_id.?,
                program,
            )) return true;
        }
    }
    return false;
}

/// Scan the stream looking for a `call_named`/`call_direct` to a Zap
/// function whose corresponding parameter slot is in `lift_set` OR
/// already has a `.owned` convention in the program. Mirrors
/// `streamHasOwnedBuiltinConsumingAlias` but for inter-Zap calls.
fn streamHasOwnedZapCalleeConsumingAlias(
    stream: []const ir.Instruction,
    alias_set: []const ir.LocalId,
    lift_set: *const LiftSet,
    name_to_id: *const std.StringHashMapUnmanaged(ir.FunctionId),
    program: ?*const ir.Program,
) bool {
    const targetSlotIsOwned = struct {
        fn check(prog: ?*const ir.Program, target_id: ir.FunctionId, slot_idx: usize) bool {
            const p = prog orelse return false;
            for (p.functions) |*f| {
                if (f.id == target_id) {
                    if (slot_idx >= f.param_conventions.len) return false;
                    return f.param_conventions[slot_idx] == .owned;
                }
            }
            return false;
        }
    }.check;
    for (stream) |*instr| {
        switch (instr.*) {
            .call_named => |cn| {
                if (name_to_id.get(cn.name)) |target_id| {
                    for (cn.args, 0..) |arg, idx| {
                        if (containsAlias(alias_set, arg) and
                            (liftSetContains(lift_set, target_id, idx) or
                                targetSlotIsOwned(program, target_id, idx))) return true;
                    }
                }
            },
            .call_direct => |cd| {
                for (cd.args, 0..) |arg, idx| {
                    if (containsAlias(alias_set, arg) and
                        (liftSetContains(lift_set, cd.function, idx) or
                            targetSlotIsOwned(program, cd.function, idx))) return true;
                }
            },
            .try_call_named => |tcn| {
                if (name_to_id.get(tcn.name)) |target_id| {
                    for (tcn.args, 0..) |arg, idx| {
                        if (containsAlias(alias_set, arg) and
                            (liftSetContains(lift_set, target_id, idx) or
                                targetSlotIsOwned(program, target_id, idx))) return true;
                    }
                }
            },
            .tail_call => |tc| {
                if (name_to_id.get(tc.name)) |target_id| {
                    for (tc.args, 0..) |arg, idx| {
                        if (containsAlias(alias_set, arg) and
                            (liftSetContains(lift_set, target_id, idx) or
                                targetSlotIsOwned(program, target_id, idx))) return true;
                    }
                }
            },
            .if_expr => |ie| {
                if (streamHasOwnedZapCalleeConsumingAlias(ie.then_instrs, alias_set, lift_set, name_to_id, program)) return true;
                if (streamHasOwnedZapCalleeConsumingAlias(ie.else_instrs, alias_set, lift_set, name_to_id, program)) return true;
            },
            .case_block => |cb| {
                if (streamHasOwnedZapCalleeConsumingAlias(cb.pre_instrs, alias_set, lift_set, name_to_id, program)) return true;
                for (cb.arms) |arm| {
                    if (streamHasOwnedZapCalleeConsumingAlias(arm.cond_instrs, alias_set, lift_set, name_to_id, program)) return true;
                    if (streamHasOwnedZapCalleeConsumingAlias(arm.body_instrs, alias_set, lift_set, name_to_id, program)) return true;
                }
                if (streamHasOwnedZapCalleeConsumingAlias(cb.default_instrs, alias_set, lift_set, name_to_id, program)) return true;
            },
            .switch_literal => |sl| {
                for (sl.cases) |c| {
                    if (streamHasOwnedZapCalleeConsumingAlias(c.body_instrs, alias_set, lift_set, name_to_id, program)) return true;
                }
                if (streamHasOwnedZapCalleeConsumingAlias(sl.default_instrs, alias_set, lift_set, name_to_id, program)) return true;
            },
            .switch_return => |sr| {
                for (sr.cases) |c| {
                    if (streamHasOwnedZapCalleeConsumingAlias(c.body_instrs, alias_set, lift_set, name_to_id, program)) return true;
                }
                if (streamHasOwnedZapCalleeConsumingAlias(sr.default_instrs, alias_set, lift_set, name_to_id, program)) return true;
            },
            .union_switch => |us| {
                for (us.cases) |c| {
                    if (streamHasOwnedZapCalleeConsumingAlias(c.body_instrs, alias_set, lift_set, name_to_id, program)) return true;
                }
                if (us.has_else) {
                    if (streamHasOwnedZapCalleeConsumingAlias(us.else_instrs, alias_set, lift_set, name_to_id, program)) return true;
                }
            },
            .union_switch_return => |usr| {
                for (usr.cases) |c| {
                    if (streamHasOwnedZapCalleeConsumingAlias(c.body_instrs, alias_set, lift_set, name_to_id, program)) return true;
                }
            },
            .guard_block => |gb| {
                if (streamHasOwnedZapCalleeConsumingAlias(gb.body, alias_set, lift_set, name_to_id, program)) return true;
            },
            .optional_dispatch => |od| {
                if (streamHasOwnedZapCalleeConsumingAlias(od.nil_instrs, alias_set, lift_set, name_to_id, program)) return true;
                if (streamHasOwnedZapCalleeConsumingAlias(od.struct_instrs, alias_set, lift_set, name_to_id, program)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn collectParamAliasesIntoStream(
    stream: []const ir.Instruction,
    param_index: u32,
    alias_buf: []ir.LocalId,
    alias_len: *usize,
    max_aliases: usize,
) bool {
    var changed = false;
    for (stream) |*instr| {
        switch (instr.*) {
            .param_get => |pg| if (pg.index == param_index) {
                if (markAlias(pg.dest, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .move_value => |mv| if (containsAlias(alias_buf[0..alias_len.*], mv.source)) {
                if (markAlias(mv.dest, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .local_get => |lg| if (containsAlias(alias_buf[0..alias_len.*], lg.source)) {
                if (markAlias(lg.dest, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .borrow_value => |bv| if (containsAlias(alias_buf[0..alias_len.*], bv.source)) {
                if (markAlias(bv.dest, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .share_value => |sv| if (containsAlias(alias_buf[0..alias_len.*], sv.source)) {
                if (markAlias(sv.dest, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .if_expr => |ie| {
                if (collectParamAliasesIntoStream(ie.then_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                if (collectParamAliasesIntoStream(ie.else_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .case_block => |cb| {
                if (collectParamAliasesIntoStream(cb.pre_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                for (cb.arms) |arm| {
                    if (collectParamAliasesIntoStream(arm.cond_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                    if (collectParamAliasesIntoStream(arm.body_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                }
                if (collectParamAliasesIntoStream(cb.default_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .switch_literal => |sl| {
                for (sl.cases) |c| {
                    if (collectParamAliasesIntoStream(c.body_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                }
                if (collectParamAliasesIntoStream(sl.default_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .switch_return => |sr| {
                for (sr.cases) |c| {
                    if (collectParamAliasesIntoStream(c.body_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                }
                if (collectParamAliasesIntoStream(sr.default_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .union_switch => |us| {
                for (us.cases) |c| {
                    if (collectParamAliasesIntoStream(c.body_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                }
                if (us.has_else) {
                    if (collectParamAliasesIntoStream(us.else_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                }
            },
            .union_switch_return => |usr| {
                for (usr.cases) |c| {
                    if (collectParamAliasesIntoStream(c.body_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                }
            },
            .try_call_named => |tcn| {
                if (collectParamAliasesIntoStream(tcn.handler_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                if (collectParamAliasesIntoStream(tcn.success_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .guard_block => |gb| {
                if (collectParamAliasesIntoStream(gb.body, param_index, alias_buf, alias_len, max_aliases)) changed = true;
            },
            .optional_dispatch => |od| {
                if (collectParamAliasesIntoStream(od.nil_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
                if (collectParamAliasesIntoStream(od.struct_instrs, param_index, alias_buf, alias_len, max_aliases)) changed = true;
            },
            else => {},
        }
    }
    return changed;
}

fn markAlias(
    local: ir.LocalId,
    alias_buf: []ir.LocalId,
    alias_len: *usize,
    max_aliases: usize,
) bool {
    if (containsAlias(alias_buf[0..alias_len.*], local)) return false;
    if (alias_len.* >= max_aliases) return false;
    alias_buf[alias_len.*] = local;
    alias_len.* += 1;
    return true;
}

fn containsAlias(set: []const ir.LocalId, local: ir.LocalId) bool {
    for (set) |id| {
        if (id == local) return true;
    }
    return false;
}

fn streamHasOwnedBuiltinConsumingAlias(
    stream: []const ir.Instruction,
    alias_set: []const ir.LocalId,
) bool {
    for (stream) |*instr| {
        switch (instr.*) {
            .call_builtin => |cb| {
                for (cb.args, 0..) |arg, slot| {
                    if (arc_liveness.builtinArgCanMoveAtLastUse(cb.name, slot) and
                        containsAlias(alias_set, arg))
                    {
                        return true;
                    }
                    // Cons tail: `:zig.List.cons(head, tail)` consumes the
                    // tail into the new cell (rc-1 in-place mutation when
                    // the tail is at last-use). A `List.prepend(list,
                    // value)` wrapper forwards its `list` slot straight
                    // into the cons tail, so that slot is consumed via an
                    // owned sink — a valid promotion anchor. This is the
                    // wrapper-around-builtin half of the cons-tail
                    // linearity (peer to the owned-mutating-builtin and
                    // list-element-consuming anchors above) that makes
                    // `List.prepend`'s list slot promotable to `.owned`,
                    // which in turn lets a combinator accumulator threaded
                    // through `List.prepend` stay unique.
                    if (arc_liveness.consBuiltinTailSlot(cb.name)) |tail_slot| {
                        if (tail_slot == slot and containsAlias(alias_set, arg)) return true;
                    }
                }
            },
            .if_expr => |ie| {
                if (streamHasOwnedBuiltinConsumingAlias(ie.then_instrs, alias_set)) return true;
                if (streamHasOwnedBuiltinConsumingAlias(ie.else_instrs, alias_set)) return true;
            },
            .case_block => |cb| {
                if (streamHasOwnedBuiltinConsumingAlias(cb.pre_instrs, alias_set)) return true;
                for (cb.arms) |arm| {
                    if (streamHasOwnedBuiltinConsumingAlias(arm.cond_instrs, alias_set)) return true;
                    if (streamHasOwnedBuiltinConsumingAlias(arm.body_instrs, alias_set)) return true;
                }
                if (streamHasOwnedBuiltinConsumingAlias(cb.default_instrs, alias_set)) return true;
            },
            .switch_literal => |sl| {
                for (sl.cases) |c| {
                    if (streamHasOwnedBuiltinConsumingAlias(c.body_instrs, alias_set)) return true;
                }
                if (streamHasOwnedBuiltinConsumingAlias(sl.default_instrs, alias_set)) return true;
            },
            .switch_return => |sr| {
                for (sr.cases) |c| {
                    if (streamHasOwnedBuiltinConsumingAlias(c.body_instrs, alias_set)) return true;
                }
                if (streamHasOwnedBuiltinConsumingAlias(sr.default_instrs, alias_set)) return true;
            },
            .union_switch => |us| {
                for (us.cases) |c| {
                    if (streamHasOwnedBuiltinConsumingAlias(c.body_instrs, alias_set)) return true;
                }
                if (us.has_else) {
                    if (streamHasOwnedBuiltinConsumingAlias(us.else_instrs, alias_set)) return true;
                }
            },
            .union_switch_return => |usr| {
                for (usr.cases) |c| {
                    if (streamHasOwnedBuiltinConsumingAlias(c.body_instrs, alias_set)) return true;
                }
            },
            .try_call_named => |tcn| {
                if (streamHasOwnedBuiltinConsumingAlias(tcn.handler_instrs, alias_set)) return true;
                if (streamHasOwnedBuiltinConsumingAlias(tcn.success_instrs, alias_set)) return true;
            },
            .guard_block => |gb| {
                if (streamHasOwnedBuiltinConsumingAlias(gb.body, alias_set)) return true;
            },
            .optional_dispatch => |od| {
                if (streamHasOwnedBuiltinConsumingAlias(od.nil_instrs, alias_set)) return true;
                if (streamHasOwnedBuiltinConsumingAlias(od.struct_instrs, alias_set)) return true;
            },
            else => {},
        }
    }
    return false;
}

// ============================================================
// Phase L1 — caller-independent promotion for owned-mutating
// wrapper receivers whose runtime honors the receiver-consume
// contract (List four: fannkuch-redux List.set rc-1 restoration;
// Map put/delete/merge: Phase 2 of the mutation campaign).
// ============================================================

/// Receiver slot of an owned-mutating builtin whose RUNTIME honors
/// the receiver-consume contract on EVERY execution path (`List*.set`
/// / `List*.push` / `List*.pop` / `List*.append` and `Map*.put` /
/// `Map*.delete` / `Map*.merge`, including their `_owned_unchecked`
/// peers), or `null` when `name` is not one.
///
/// By construction a non-null result here always equals
/// `arc_liveness.ownedMutatingBuiltinSlot(name)` — the predicate only
/// re-checks the accepted method set, never re-derives the slot. The
/// method list is kept EXPLICIT (rather than delegating wholesale to
/// the liveness predicate) so a builtin later added to the liveness
/// set does not silently join the caller-independent promotion rule
/// before its runtime is verified to consume.
///
/// "Honors the receiver-consume contract" means the runtime consumes
/// the moved-in receiver reference on every path: the rc-1 in-place
/// paths flow the consumed reference through to the result, the rc-1
/// grow paths free the old buffer shallowly, and the shared-clone
/// paths explicitly release the consumed receiver via
/// `releaseConsumedMutationReceiver` (`src/runtime.zig`; the List
/// four since Phase 1, `Map.put`/`Map.delete` since Phase 2a).
/// `Map.merge` additionally consumes BOTH operands — the slot-1
/// operand is folded and released via `releaseConsumedMergeOperand` —
/// matching the callsite protocol verified against the
/// post-drop-insertion IR of the monomorphized `lib/map.zap` merge
/// wrapper (a manufactured `copy_value` + `retain .persistent` +
/// `move_value` into each slot with no post-call release), and its
/// receiver paths mirror `putInner`'s rc-1 reuse / shared
/// own-clone-and-release discipline (Phase 2b); the runtime unit
/// tests "Map(i64,i64) merge …" in `src/runtime.zig` prove the
/// release balance on each path. Promoting a wrapper whose sink does
/// NOT consume would orphan the manufactured +1 owner that a
/// keeps-its-source caller hands in, leaking one receiver per call.
fn consumeHonoringOwnedMutatingBuiltinSlot(name: []const u8) ?usize {
    const receiver_slot = arc_liveness.ownedMutatingBuiltinSlot(name) orelse return null;
    const dot_index = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    var method = name[dot_index + 1 ..];
    const unchecked_suffix = "_owned_unchecked";
    if (std.mem.endsWith(u8, method, unchecked_suffix)) {
        method = method[0 .. method.len - unchecked_suffix.len];
    }
    const runtime_honors_receiver_consume =
        std.mem.eql(u8, method, "set") or
        std.mem.eql(u8, method, "push") or
        std.mem.eql(u8, method, "pop") or
        std.mem.eql(u8, method, "append") or
        std.mem.eql(u8, method, "put") or
        std.mem.eql(u8, method, "delete") or
        std.mem.eql(u8, method, "merge");
    if (!runtime_honors_receiver_consume) return null;
    return receiver_slot;
}

/// Grow the trivial-alias closure `alias_buf[0..alias_len.*]` to a
/// fixpoint over `function`'s body: every `move_value` / `local_get`
/// / `borrow_value` / `share_value` whose source is already in the
/// closure adds its dest. When `seed_param_index` is non-null, every
/// `param_get` of that parameter slot seeds the closure; pass `null`
/// to grow from pre-seeded entries only (the result-flow closure).
///
/// The closure is capped at `alias_buf.len`. Callers MUST treat a
/// full buffer (`alias_len.* == alias_buf.len`) as "possibly
/// incomplete" and bail conservatively — an incomplete closure would
/// let `ExclusiveMutatingReceiverAudit` miss a use of an untracked
/// alias.
fn growTrivialAliasClosure(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    seed_param_index: ?u32,
    alias_buf: []ir.LocalId,
    alias_len: *usize,
) std.mem.Allocator.Error!void {
    const Grower = struct {
        seed_param_index: ?u32,
        alias_buf: []ir.LocalId,
        alias_len: *usize,
        changed: bool = false,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            switch (instr.*) {
                .param_get => |pg| if (self.seed_param_index) |seed_index| {
                    if (pg.index == seed_index) {
                        if (markAlias(pg.dest, self.alias_buf, self.alias_len, self.alias_buf.len)) {
                            self.changed = true;
                        }
                    }
                },
                .move_value => |mv| self.followAliasLink(mv.source, mv.dest),
                .local_get => |lg| self.followAliasLink(lg.source, lg.dest),
                .borrow_value => |bv| self.followAliasLink(bv.source, bv.dest),
                .share_value => |sv| self.followAliasLink(sv.source, sv.dest),
                else => {},
            }
        }

        fn followAliasLink(self: *@This(), source: ir.LocalId, dest: ir.LocalId) void {
            if (!containsAlias(self.alias_buf[0..self.alias_len.*], source)) return;
            if (markAlias(dest, self.alias_buf, self.alias_len, self.alias_buf.len)) {
                self.changed = true;
            }
        }
    };

    // Iterate to a fixpoint: each pass either grows the closure by at
    // least one local or terminates the loop, so the iteration count
    // is bounded by `alias_buf.len`.
    while (true) {
        var grower = Grower{
            .seed_param_index = seed_param_index,
            .alias_buf = alias_buf,
            .alias_len = alias_len,
        };
        try ir.forEachInstruction(allocator, function, &grower, Grower.visit);
        if (!grower.changed) return;
    }
}

/// Instruction visitor for `paramConsumedOnlyByOwnedMutatingReceiver`:
/// audits EVERY use of the parameter's trivial-alias closure and
/// requires each one to be either a closure-internal alias link or
/// the receiver slot of a consume-honoring owned-mutating builtin
/// (`consumeHonoringOwnedMutatingBuiltinSlot`). Any other use —
/// another builtin slot, a Zap call argument, a `ret`, a store, a
/// debug binding — sets `violation` and the promotion rule does not
/// fire.
const ExclusiveMutatingReceiverAudit = struct {
    allocator: std.mem.Allocator,
    alias_set: []const ir.LocalId,
    /// Dests of the qualifying consuming `call_builtin`s. These seed
    /// the result-flow closure that the return probe checks.
    result_buf: []ir.LocalId,
    result_len: *usize,
    violation: bool = false,
    found_receiver_consume: bool = false,
    err: ?std.mem.Allocator.Error = null,

    fn visit(self: *@This(), instr: *const ir.Instruction) void {
        if (self.violation or self.err != null) return;
        switch (instr.*) {
            // Trivial alias links are the closure's own edges, not
            // escaping uses: each link's dest is itself in
            // `alias_set` (the closure ran to a fixpoint before this
            // audit), so the dest's uses are audited independently.
            .move_value => |mv| if (containsAlias(self.alias_set, mv.source)) return,
            .local_get => |lg| if (containsAlias(self.alias_set, lg.source)) return,
            .borrow_value => |bv| if (containsAlias(self.alias_set, bv.source)) return,
            .share_value => |sv| if (containsAlias(self.alias_set, sv.source)) return,
            // Pre-classifier borrow-ABI plumbing. This pass runs
            // BEFORE `arc_ownership.classifyAndNormalize`, so the
            // only `retain` (`.normal`) / `release` (`.release`)
            // instructions on the parameter's alias chain are the IR
            // builder's share/retain/release call plumbing — the
            // classifier discards them and re-derives ownership
            // plumbing from the FINAL `param_conventions` (a
            // promoted receiver lowers to a plain move; a borrowed
            // one gets a fresh manufactured owner). They carry no
            // independent ownership semantics for the parameter, so
            // they must not veto the receiver-only audit. Any other
            // retain/release kind at this stage (e.g. `.persistent`)
            // is outside this contract and conservatively vetoes via
            // the generic use scan below.
            .retain => |r| if (r.kind == .normal and containsAlias(self.alias_set, r.value)) return,
            .release => |r| if (r.kind == .release and containsAlias(self.alias_set, r.value)) return,
            .call_builtin => |cb| {
                const receiver_slot = consumeHonoringOwnedMutatingBuiltinSlot(cb.name);
                for (cb.args, 0..) |arg, arg_slot| {
                    if (!containsAlias(self.alias_set, arg)) continue;
                    const is_consuming_receiver =
                        receiver_slot != null and receiver_slot.? == arg_slot;
                    if (!is_consuming_receiver) {
                        self.violation = true;
                        return;
                    }
                    self.found_receiver_consume = true;
                    if (!markAlias(cb.dest, self.result_buf, self.result_len, self.result_buf.len) and
                        !containsAlias(self.result_buf[0..self.result_len.*], cb.dest))
                    {
                        // The result buffer saturated: the return
                        // probe could not see this call's result, so
                        // the rule cannot certify the shape.
                        self.violation = true;
                        return;
                    }
                }
                return;
            },
            else => {},
        }
        // Generic use scan for every other opcode (including `ret`,
        // `local_set`, Zap calls, and `dbg_var` — a debug binding
        // counts as a use here to stay aligned with
        // `arc_liveness.collectUses`, which anchors last-use analysis
        // on it).
        var uses = arc_liveness.UseList{};
        defer uses.deinit(self.allocator);
        arc_liveness.collectUses(self.allocator, instr.*, &uses) catch |collect_err| {
            self.err = collect_err;
            return;
        };
        for (uses.slice()) |use_local| {
            if (containsAlias(self.alias_set, use_local)) {
                self.violation = true;
                return;
            }
        }
    }
};

/// Instruction visitor that reports whether any return carrier
/// (`ret`, `cond_return`, `switch_return` / `union_switch_return`
/// arm returns) yields a local in `result_set` — the "the consuming
/// call's result is what the function returns" condition of the
/// owned-mutating wrapper promotion rule.
const ReturnedLocalProbe = struct {
    result_set: []const ir.LocalId,
    found: bool = false,

    fn visit(self: *@This(), instr: *const ir.Instruction) void {
        if (self.found) return;
        switch (instr.*) {
            .ret => |r| self.checkReturnedLocal(r.value),
            .cond_return => |cr| self.checkReturnedLocal(cr.value),
            .switch_return => |sr| {
                for (sr.cases) |case| self.checkReturnedLocal(case.return_value);
                self.checkReturnedLocal(sr.default_result);
            },
            // A `union_switch_return` case returns through its own
            // `ret`s, visited where they stand.
            else => {},
        }
    }

    fn checkReturnedLocal(self: *@This(), value: ?ir.LocalId) void {
        if (value) |returned_local| {
            if (containsAlias(self.result_set, returned_local)) self.found = true;
        }
    }
};

/// Phase L1 — does `function` consume parameter `param_index`
/// EXCLUSIVELY as the receiver of consume-honoring owned-mutating
/// builtins whose result the function returns?
///
/// The three conditions, all required:
///
///   1. Every use of the parameter's local — followed through the
///      trivial alias chains this pass already models (`move_value`,
///      `local_get`, `borrow_value`, `share_value`) — feeds the
///      receiver slot of a `call_builtin` accepted by
///      `consumeHonoringOwnedMutatingBuiltinSlot`.
///   2. At least one such consuming use exists.
///   3. A consuming call's result is what the function returns,
///      directly or through the same trivial alias chains.
///
/// A slot that satisfies this predicate is promoted to `.owned`
/// WITHOUT the main fixpoint's "every caller passes at last use"
/// gate. Caller-independence is sound because:
///
///   * Callee side: the wrapper hands its receiver to a builtin
///     whose runtime consumes the reference on every path (see
///     `consumeHonoringOwnedMutatingBuiltinSlot`), so the moved-in
///     owner is consumed exactly once.
///   * Caller side: `arc_ownership`'s owned-consume rewriter
///     (`rewriteOwnedConsumeSites` / `shouldMoveIntoOwnedConsume`)
///     moves the argument at last use, or manufactures an
///     independently retained owner when the caller keeps its
///     source, and drops the post-call release either way — the
///     callee always receives exactly one owner it may consume.
///   * The V7 verifier (`arc_verifier.zig`) still enforces
///     caller/callee convention agreement at every call site.
fn paramConsumedOnlyByOwnedMutatingReceiver(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    param_index: usize,
) std.mem.Allocator.Error!bool {
    const max_aliases: usize = 256;

    // Condition setup: trivial-alias closure of the parameter.
    var alias_buf: [max_aliases]ir.LocalId = undefined;
    var alias_len: usize = 0;
    try growTrivialAliasClosure(allocator, function, @intCast(param_index), alias_buf[0..], &alias_len);
    if (alias_len == 0) return false;
    // A full buffer means the closure may be incomplete, and an
    // incomplete closure could hide a non-receiver use from the
    // audit. Bail conservatively.
    if (alias_len == max_aliases) return false;

    // Conditions 1 + 2: every alias use is a consume-honoring
    // owned-mutating receiver.
    var result_buf: [max_aliases]ir.LocalId = undefined;
    var result_len: usize = 0;
    var audit = ExclusiveMutatingReceiverAudit{
        .allocator = allocator,
        .alias_set = alias_buf[0..alias_len],
        .result_buf = result_buf[0..],
        .result_len = &result_len,
    };
    try ir.forEachInstruction(allocator, function, &audit, ExclusiveMutatingReceiverAudit.visit);
    if (audit.err) |audit_err| return audit_err;
    if (audit.violation or !audit.found_receiver_consume) return false;

    // Condition 3: a consuming call's result reaches a return.
    try growTrivialAliasClosure(allocator, function, null, result_buf[0..], &result_len);
    if (result_len == max_aliases) return false;

    var probe = ReturnedLocalProbe{ .result_set = result_buf[0..result_len] };
    try ir.forEachInstruction(allocator, function, &probe, ReturnedLocalProbe.visit);
    return probe.found;
}

/// Does this call site pass `args[slot_index]` in a "consume"
/// position — i.e. is the source dead at the call?
fn siteConsumesSlot(
    allocator: std.mem.Allocator,
    site: CallSite,
    slot_index: usize,
    ownerships: *const arc_liveness.ProgramArcOwnership,
    function_index: *const std.AutoHashMapUnmanaged(ir.FunctionId, *const ir.Function),
    lift_set: *const LiftSet,
) !bool {
    switch (site.kind) {
        .tail_call => {
            // Self-recursive tail-call args are consumed by definition
            // (the frame goes away). For non-recursive tail calls the
            // same logic applies — Zap's tail_call only ever names
            // the enclosing function (by construction in the IR
            // builder), so this branch is effectively self-recursive
            // already, but we keep the guard explicit to stay
            // robust against future tail-call semantics.
            if (site.is_self_recursive) return true;
            // A non-self-recursive tail_call would be a Zap-level
            // surprise; treat conservatively as non-consume so the
            // inference stays sound.
            return false;
        },
        .regular => |info| {
            const source = info.share_sources[slot_index] orelse {
                // No share was emitted for this slot. The slot is
                // either non-ARC (in which case it does not need a
                // consume convention) or passed under a non-share
                // mode that the inference does not yet understand.
                // Treat as non-consume; convention stays .borrowed.
                return false;
            };
            const share_id = info.share_instr_ids[slot_index].?;
            // Is `source` at last use at the share_value site? The
            // arc_liveness analyzer records the share_value
            // instruction as the last use for sources that are
            // consumed there.
            const fn_ownership = ownerships.get(site.enclosing_function_id) orelse return false;
            const last_use = fn_ownership.last_use_map.get(source) orelse return false;
            if (last_use != share_id) return false;

            // uniqueness soundness gate (A2 — List(T) ARC promotion):
            //
            // The local-level last-use check above is necessary but
            // NOT sufficient. The `IrBuilder.emitLocalGet` helper
            // expands every named-binding read into a chain:
            //
            //     local_get  dest=A source=B
            //     retain     value=A      ; emitted when source is ARC-managed
            //     share_value dest=C source=A mode=retain
            //     call ... args=[C, ...]
            //     release    value=C
            //
            // The share_value's `source` is `A`, and `A` is at
            // last-use at the share_value site. But `A` was retained
            // immediately after `local_get`; aliasing `B`. The
            // chain is "consume" (no real retain needed) ONLY if `B`
            // was itself at last-use at the local_get site —
            // otherwise the local_get/retain pair was emitted because
            // the named binding has further uses, and rewriting the
            // share_value into `move_value` (uniqueness's promotion) would
            // remove a +1 the binding still owns, leading to use-
            // after-free when the binding is read again post-call.
            //
            // The same hazard applies to `param_get` chains: each
            // parameter reference produces a fresh `param_get
            // dest=X index=N`. If the parameter SLOT is read again
            // by another `param_get` later in the body, the slot is
            // not at last-use here.
            //
            // The check: walk the alias chain backward from `source`
            // through `local_get`, `borrow_value`, `copy_value`,
            // `move_value`, `share_value`. At each hop, verify the
            // local being aliased FROM is itself at last-use at the
            // alias instruction. If any hop fails the check, the
            // root binding has post-call uses and promotion is
            // unsound.
            //
            // The walk also stops at `param_get` and checks whether
            // the parameter slot is refetched elsewhere in the body.
            const caller_func = function_index.get(site.enclosing_function_id) orelse return false;
            if (!try chainIsConsumeMode(allocator, caller_func, fn_ownership, source, share_id)) return false;

            const root_local = try traceAliasChainToRoot(allocator, caller_func, source);
            if (try paramSlotForLocal(allocator, caller_func, root_local)) |param_slot| {
                // Phase 1.8 item #4 — bounded-borrow refinement. Compute
                // the consume call's last-use id from the share_value's
                // dest (= site.args[slot_index]). Refetches whose
                // lifetime ends at or before this id are bounded within
                // the consume call's argument-evaluation window and
                // don't block promotion.
                const share_dest = site.args[slot_index];
                const consume_last_use_opt = fn_ownership.last_use_map.get(share_dest);
                const last_use_map_opt: ?*const std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId) =
                    if (consume_last_use_opt != null) &fn_ownership.last_use_map else null;
                const consume_last_use: arc_liveness.InstructionId = consume_last_use_opt orelse 0;
                if (try paramSlotIsRefetchedAfter(allocator, caller_func, param_slot, root_local, share_id, last_use_map_opt, consume_last_use)) return false;
                // Phase 1.3 chain-consistency lift (research2.md §1.5).
                //
                // Historical soundness gate: when the alias chain's
                // root is a `param_get` of a `.borrowed` parameter,
                // the caller does NOT own a transferable +1 — the
                // parameter's cell is owned by the caller's caller
                // (the borrow ABI does retain on entry + release on
                // return; the function is just a borrower). A
                // `move_value` rewrite at this site would
                // double-release the cell: the callee's scope-exit
                // drop AND the caller's-caller post-call release
                // both fire on the same cell.
                //
                // The chain-consistency audit (`computeLiftSet`)
                // identifies pairs (caller_func, param_slot) where
                // the WHOLE chain — every parent slot all the way up
                // to a fresh allocation or non-borrowed source — can
                // be promoted in lockstep. When this caller's slot
                // is in the lift set, promoting the callee here is
                // sound: the audit guarantees the parent's slot is
                // ALSO being promoted in this same `inferConventions`
                // run, so the parent will own +1 and the chain's
                // ABI invariants line up end-to-end.
                if (param_slot < caller_func.param_conventions.len and
                    caller_func.param_conventions[param_slot] == .borrowed)
                {
                    if (!liftSetContains(lift_set, caller_func.id, param_slot)) {
                        return false;
                    }
                }
            }
            return true;
        },
    }
}

/// Walk backward through the IR-builder-emitted alias forms
/// (`local_get`, `borrow_value`, `copy_value`, `move_value`,
/// `share_value`) starting from `local_id` and return the deepest
/// root local that does not have an alias-form definition. Stops at
/// the first instruction that defines `current_local` whose form is
/// NOT one of the recognised alias forms (e.g., `param_get`,
/// `local_set`, `call_named` dest, etc.) — that local is the root.
///
/// The walk is bounded by an iteration cap to defend against
/// pathological IR shapes; in practice the IrBuilder's chains are
/// shallow (at most 3-4 hops between named binding and call arg).
fn traceAliasChainToRoot(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!ir.LocalId {
    var current = local_id;
    const max_hops: usize = 16;
    var hop: usize = 0;
    while (hop < max_hops) : (hop += 1) {
        const next_opt = try aliasSourceFor(allocator, function, current);
        if (next_opt) |next_local| {
            current = next_local;
        } else {
            break;
        }
    }
    return current;
}

/// Return the source local that defined `local_id` via an alias
/// instruction (`local_get`, `borrow_value`, `copy_value`,
/// `move_value`, `share_value`), along with the instruction id
/// of the defining alias instruction. Returns null if `local_id`
/// is not the dest of any alias instruction (i.e., it's a "root"
/// produced by `param_get`, `local_set`, a call dest, etc.).
const AliasStep = struct {
    source: ir.LocalId,
    instr_id: arc_liveness.InstructionId,
};

fn aliasStepFor(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!?AliasStep {
    const Visitor = struct {
        target: ir.LocalId,
        result: ?AliasStep,
        next_id: arc_liveness.InstructionId,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            const my_id = self.next_id;
            self.next_id += 1;
            if (self.result != null) return;
            const matched_source: ?ir.LocalId = switch (instr.*) {
                .local_get => |lg| if (lg.dest == self.target) lg.source else null,
                .borrow_value => |bv| if (bv.dest == self.target) bv.source else null,
                .copy_value => |cv| if (cv.dest == self.target) cv.source else null,
                .move_value => |mv| if (mv.dest == self.target) mv.source else null,
                .share_value => |sv| if (sv.dest == self.target) sv.source else null,
                else => null,
            };
            if (matched_source) |src| {
                self.result = .{ .source = src, .instr_id = my_id };
            }
        }
    };
    var visitor = Visitor{ .target = local_id, .result = null, .next_id = 0 };
    try ir.forEachInstruction(allocator, function, &visitor, Visitor.visit);
    return visitor.result;
}

/// Convenience: just the source local. Used by `traceAliasChainToRoot`
/// where the instruction id is not needed.
fn aliasSourceFor(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!?ir.LocalId {
    if (try aliasStepFor(allocator, function, local_id)) |step| return step.source;
    return null;
}

/// Walk the alias chain from `source` backward and verify that, at
/// every hop, the source local is at its last-use at the alias
/// instruction. The chain starts at the share_value's source (the
/// caller passes `share_id` as the share's instruction id, which
/// `last_use_map[source]` is expected to equal at the entry —
/// already verified by the surrounding caller).
///
/// Returns true when every aliased local is at last-use at its
/// defining alias instruction. Returns false at the first hop
/// where the source has post-alias uses (i.e., the underlying
/// binding is alive past the call).
fn chainIsConsumeMode(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    fn_ownership: *const arc_liveness.ArcOwnership,
    chain_start: ir.LocalId,
    share_id: arc_liveness.InstructionId,
) std.mem.Allocator.Error!bool {
    var current = chain_start;
    var current_consume_id: arc_liveness.InstructionId = share_id;
    const max_hops: usize = 16;
    var hop: usize = 0;
    while (hop < max_hops) : (hop += 1) {
        // Verify `current` is at its last-use at `current_consume_id`.
        // For the first iteration this is the share_value site (the
        // surrounding caller already verified this); subsequent
        // iterations check at the prior alias instruction.
        //
        // Phase 2.3: prefer the path-sensitive `isLastUseAt` predicate
        // over the single-entry `last_use_map` to handle the case
        // where a local is read multiple times across mutually-
        // exclusive branches. The single-entry map records only the
        // FINAL last-use (last write wins), so reads on disjoint
        // branches falsely fail the equality check even though each
        // is genuinely at last-use along its own path. This is the
        // exact pattern fannkuch's `advance_perm` exhibits — clause 0
        // and clause 1 each contain their own param_get + alias chain
        // for the `p` slot, but the analyzer's `last_use_map` only
        // records the LAST local_get of slot 1 across both clauses.
        if (!fn_ownership.isLastUseAt(current, current_consume_id)) return false;

        // Walk one hop further. If `current` was produced by an
        // alias instruction, the source becomes the new `current`
        // and the alias instruction's id becomes the new last-use
        // anchor. If `current` is a root (no alias step), we're done.
        const step_opt = try aliasStepFor(allocator, function, current);
        if (step_opt) |step| {
            current = step.source;
            current_consume_id = step.instr_id;
        } else {
            break;
        }
    }
    return true;
}

/// Walk `function`'s body looking for a `param_get` instruction
/// whose `dest` equals `local_id`. Returns the parameter slot
/// (`param_get.index`) when found, or null when `local_id` is not
/// the immediate destination of a `param_get`.
///
/// This is the local equivalent of `arc_drop_insertion.paramIndexForLocal`
/// — duplicated here so the uniqueness inference doesn't pull in
/// `arc_drop_insertion` (avoiding a cyclic-import situation; the
/// drop-insertion pass runs strictly AFTER uniqueness). Both helpers share
/// the same semantics: find the unique `param_get` dest mapping for
/// a candidate LocalId.
fn paramSlotForLocal(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    local_id: ir.LocalId,
) std.mem.Allocator.Error!?u32 {
    const Visitor = struct {
        target: ir.LocalId,
        result: ?u32,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (instr.* == .param_get and instr.param_get.dest == self.target) {
                self.result = instr.param_get.index;
            }
        }
    };
    var visitor = Visitor{ .target = local_id, .result = null };
    try ir.forEachInstruction(allocator, function, &visitor, Visitor.visit);
    return visitor.result;
}

/// Returns true when `function`'s body contains a `param_get` of
/// `param_slot` whose dest is NOT `share_source` along a STRUCTURAL
/// PATH that flows out of the share_value site — i.e. along any
/// successor of the share within the same stream, then any
/// successor of every enclosing instruction. Mutually-exclusive
/// arms (case_block arms, switch_literal cases, if_expr branches,
/// try_call success/handler) that don't contain the share_value
/// are pruned: they are unreachable from share's flow path.
///
/// The position-aware check is essential for the k-nucleotide
/// `Map.put` accumulator pattern: count_kmers_loop reads `m`
/// twice — once for `Map.get` (slot is still alive after) and once
/// for `Map.put` (slot is dead after; the recursive tail_call uses
/// `Map.put`'s result, not `m`). The first param_get IS visible
/// from the second's check (a flat "any other param_get" predicate
/// would reject), but the second IS at slot last-use because no
/// later instruction reads slot 4. Only post-share-on-the-share-path
/// refetches matter; pre-share reads and reads on disjoint arms
/// don't conflict with the move_value rewrite at the later site.
///
/// Earlier versions of this check used flat-id comparison
/// (`my_id > share_id`), which over-rejected: it counted refetches
/// in OTHER case arms as "after" the share even though those arms
/// are mutually exclusive with the share's arm. That over-rejection
/// blocked promotion of any wrapper whose only caller's body has a
/// case_block (e.g., a flat-list `fill_in_place`
/// reads `v` in case[0] for the recursive `set` call and reads `v`
/// again in case[1] for the base-case return; the two reads are on
/// disjoint paths, so the case[1] read must not block promotion
/// of the case[0]-bound share).
///
/// Phase 1.8 item #4 — bounded-borrow refinement. When `last_use_map`
/// is non-null, refetches whose lifetime is fully bounded WITHIN the
/// consume call's argument-evaluation window are ignored. A `param_get
/// dest=Q` is bounded iff `last_use_map[Q] <= consume_last_use_id`,
/// where `consume_last_use_id` is `last_use_map[share_dest]` (the
/// instruction id at which the consume call ends the share_value
/// dest's lifetime). The bounded refetch's value is consumed by some
/// non-mutating sub-call (e.g., `List.get`) before the outer consume
/// fires — it does not extend the parameter slot's live range past
/// the consume site, so it does not block promotion.
///
/// This refinement is essential for fannkuch's
/// `set(p, i, get(p, i+1))` shape: the inner `get(p, ...)` produces
/// a fresh `param_get` between the outer `set`'s share_value and
/// the outer `set` call. Without the refinement, the inner refetch
/// is treated as a post-share refetch and the audit rejects;
/// with it, the refetch's bounded lifetime is recognised and
/// promotion succeeds.
fn paramSlotIsRefetchedAfter(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    param_slot: u32,
    share_source: ir.LocalId,
    share_id: arc_liveness.InstructionId,
    last_use_map: ?*const std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId),
    consume_last_use_id: arc_liveness.InstructionId,
) std.mem.Allocator.Error!bool {
    var ctx = SuccessorScan{
        .slot = param_slot,
        .excluded_dest = share_source,
        .target_id = share_id,
        .next_id = 0,
        .found = false,
        .last_use_map = last_use_map,
        .consume_last_use_id = consume_last_use_id,
    };
    for (function.body) |block| {
        const status = try scanStreamSuccessors(allocator, block.instructions, &ctx);
        if (ctx.found) return true;
        if (status == .target_found_and_done) break;
    }
    return ctx.found;
}

/// State for the structural-successor scan used by
/// `paramSlotIsRefetchedAfter`. The scan has two modes that toggle
/// when the share_value at `target_id` is encountered:
///   * Pre-target: walk every instruction looking for the share id.
///     Don't record refetches; they're before the share.
///   * Post-target: record any `param_get index=slot` whose dest is
///     not the excluded source, and whose id is strictly greater
///     than the target. Only on the SAME structural path as the
///     share — sibling arms of the structure that contained the
///     share are pruned by the pre-target child-search frame.
const SuccessorScan = struct {
    slot: u32,
    excluded_dest: ir.LocalId,
    target_id: arc_liveness.InstructionId,
    /// Running depth-first instruction id. Mirrors `forEachInstruction`'s
    /// id assignment so target_id comparisons are meaningful.
    next_id: arc_liveness.InstructionId,
    /// Once we cross the share, we're in "post-target" mode for the
    /// remainder of this stream and every enclosing parent stream.
    found: bool,
    /// Phase 1.8 item #4 — bounded-borrow refinement. When non-null,
    /// `checkParamGet` consults `last_use_map[refetch.dest]` and
    /// suppresses the refetch flag when the dest's last-use id is
    /// `<= consume_last_use_id`. A bounded refetch is one whose
    /// value is fully consumed before the share_value's own consume
    /// call (e.g., a `List.get` argument inside the same `List.set`
    /// call's argument-evaluation window). Such refetches don't
    /// extend the parameter slot's live range past the outer consume
    /// site and therefore must not block promotion.
    last_use_map: ?*const std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId),
    /// The instruction id at which the consume call ends the
    /// share_value's dest lifetime. Equals `last_use_map[share_dest]`
    /// when the caller passes a real bound; meaningless and unread
    /// when `last_use_map` is null.
    consume_last_use_id: arc_liveness.InstructionId,
};

/// Stream-walk status: the share_value at `target_id` may live in
/// this stream, in a child of one of this stream's instructions, or
/// not be reachable from this stream at all. The status communicates
/// to the caller (the parent stream) whether it should switch to
/// post-target mode for sibling instructions that follow this one.
const StreamStatus = enum {
    /// Target was not encountered in this stream or any of its
    /// children. The caller's mode is unchanged.
    target_not_found,
    /// Target was encountered in this stream; subsequent instructions
    /// in the same stream were scanned in post-target mode. The
    /// caller's mode should switch to post-target after returning,
    /// because anything after the structure containing the target is
    /// also "after the share".
    target_found_and_done,
};

const SuccessorStreamFrame = struct {
    stream: []const ir.Instruction,
    next_index: usize = 0,
    post_target: bool = false,
    status: StreamStatus = .target_not_found,
};

const SuccessorChildSearchFrame = struct {
    child_streams: InlineStack([]const ir.Instruction, inline_child_stream_capacity) = .{},
    next_index: usize = 0,
    any_target: bool = false,

    fn deinit(self: *SuccessorChildSearchFrame, allocator: std.mem.Allocator) void {
        self.child_streams.deinit(allocator);
    }
};

const SuccessorFrame = union(enum) {
    stream: SuccessorStreamFrame,
    child_search: SuccessorChildSearchFrame,
    post_stream: InstructionStreamFrame,

    fn deinit(self: *SuccessorFrame, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .child_search => |*frame| frame.deinit(allocator),
            .stream, .post_stream => {},
        }
    }
};

/// Scan a stream from beginning to end. Within the stream, we either:
///   * never see the target id (target_not_found),
///   * or hit it; from that point onward in the same stream we run
///     post-target mode and visit only successors (no "siblings" —
///     siblings in the same stream are sequential successors), and
///     we visit children of those successors fully in post-target
///     mode.
fn scanStreamSuccessors(
    allocator: std.mem.Allocator,
    stream: []const ir.Instruction,
    ctx: *SuccessorScan,
) std.mem.Allocator.Error!StreamStatus {
    var stack: InlineStack(SuccessorFrame, inline_walk_frame_capacity) = .{};
    var post_child_streams: InlineStack([]const ir.Instruction, inline_child_stream_capacity) = .{};
    defer {
        while (stack.len() != 0) {
            var frame = stack.pop();
            frame.deinit(allocator);
        }
        stack.deinit(allocator);
        post_child_streams.deinit(allocator);
    }

    var root_status: StreamStatus = .target_not_found;
    try appendSuccessorStreamFrame(allocator, &stack, stream);
    while (stack.len() != 0 and !ctx.found) {
        switch (stack.topPtr().*) {
            .stream => |*frame| {
                if (frame.next_index >= frame.stream.len) {
                    const completed_status = frame.status;
                    var done = stack.pop();
                    done.deinit(allocator);
                    propagateSuccessorStatus(&stack, &root_status, completed_status);
                    continue;
                }

                const instr = &frame.stream[frame.next_index];
                frame.next_index += 1;

                const my_id = ctx.next_id;
                ctx.next_id += 1;
                if (frame.post_target) {
                    checkParamGet(instr, my_id, ctx);
                    if (ctx.found) continue;
                    try pushPostTargetChildren(allocator, &stack, &post_child_streams, instr);
                    continue;
                }

                if (my_id == ctx.target_id) {
                    // The target instruction itself. No children to check (the
                    // target is a share_value, which has no nested instructions).
                    frame.status = .target_found_and_done;
                    frame.post_target = true;
                    continue;
                }

                try pushSuccessorChildSearchFrame(allocator, &stack, instr);
            },
            .child_search => |*frame| {
                if (frame.next_index >= frame.child_streams.len()) {
                    const completed_status: StreamStatus = if (frame.any_target)
                        .target_found_and_done
                    else
                        .target_not_found;
                    var done = stack.pop();
                    done.deinit(allocator);
                    propagateSuccessorStatus(&stack, &root_status, completed_status);
                    continue;
                }

                const child_stream = frame.child_streams.get(frame.next_index);
                frame.next_index += 1;
                try appendSuccessorStreamFrame(allocator, &stack, child_stream);
            },
            .post_stream => |*frame| {
                if (frame.next_index >= frame.stream.len) {
                    var done = stack.pop();
                    done.deinit(allocator);
                    continue;
                }

                const instr = &frame.stream[frame.next_index];
                frame.next_index += 1;

                const my_id = ctx.next_id;
                ctx.next_id += 1;
                checkParamGet(instr, my_id, ctx);
                if (ctx.found) continue;
                try pushPostTargetChildren(allocator, &stack, &post_child_streams, instr);
            },
        }
    }

    return root_status;
}

fn appendSuccessorStreamFrame(
    allocator: std.mem.Allocator,
    stack: *InlineStack(SuccessorFrame, inline_walk_frame_capacity),
    stream: []const ir.Instruction,
) std.mem.Allocator.Error!void {
    if (stream.len == 0) return;
    try stack.append(allocator, .{ .stream = .{ .stream = stream } });
}

fn appendPostTargetStreamFrame(
    allocator: std.mem.Allocator,
    stack: *InlineStack(SuccessorFrame, inline_walk_frame_capacity),
    stream: []const ir.Instruction,
) std.mem.Allocator.Error!void {
    if (stream.len == 0) return;
    try stack.append(allocator, .{ .post_stream = .{ .stream = stream } });
}

fn propagateSuccessorStatus(
    stack: *InlineStack(SuccessorFrame, inline_walk_frame_capacity),
    root_status: *StreamStatus,
    status: StreamStatus,
) void {
    if (status != .target_found_and_done) return;
    if (stack.len() == 0) {
        root_status.* = .target_found_and_done;
        return;
    }
    switch (stack.topPtr().*) {
        .child_search => |*frame| frame.any_target = true,
        .stream => |*frame| {
            frame.status = .target_found_and_done;
            frame.post_target = true;
        },
        .post_stream => {},
    }
}

fn pushSuccessorChildSearchFrame(
    allocator: std.mem.Allocator,
    stack: *InlineStack(SuccessorFrame, inline_walk_frame_capacity),
    instr: *const ir.Instruction,
) std.mem.Allocator.Error!void {
    var child_frame = SuccessorChildSearchFrame{};
    collectChildStreams(allocator, instr, &child_frame.child_streams) catch |err| {
        child_frame.deinit(allocator);
        return err;
    };
    if (child_frame.child_streams.len() == 0) {
        child_frame.deinit(allocator);
        return;
    }
    stack.append(allocator, .{ .child_search = child_frame }) catch |err| {
        child_frame.deinit(allocator);
        return err;
    };
}

fn pushPostTargetChildren(
    allocator: std.mem.Allocator,
    stack: *InlineStack(SuccessorFrame, inline_walk_frame_capacity),
    child_streams: *InlineStack([]const ir.Instruction, inline_child_stream_capacity),
    instr: *const ir.Instruction,
) std.mem.Allocator.Error!void {
    try collectChildStreams(allocator, instr, child_streams);
    var child_index = child_streams.len();
    while (child_index > 0) {
        child_index -= 1;
        try appendPostTargetStreamFrame(allocator, stack, child_streams.get(child_index));
    }
}

fn checkParamGet(
    instr: *const ir.Instruction,
    instr_id: arc_liveness.InstructionId,
    ctx: *SuccessorScan,
) void {
    if (instr.* != .param_get) return;
    if (instr.param_get.index != ctx.slot) return;
    if (instr.param_get.dest == ctx.excluded_dest) return;
    if (instr_id <= ctx.target_id) return;

    // Phase 1.8 item #4 — bounded-borrow refinement. When the refetch's
    // dest has a last-use that is `<= consume_last_use_id`, the
    // refetch's lifetime is fully contained within the consume call's
    // argument-evaluation window. The fresh `param_get` doesn't extend
    // the parameter slot's live range past the consume site, so it
    // must not block promotion.
    //
    // The fannkuch shape `set(p, i, get(p, i+1))` is the canonical
    // example: lowering emits the outer set's share_value first,
    // then a fresh param_get for the inner get's receiver, then the
    // get-call (which is the refetch's last use), then the outer
    // set call (which is the share's last use). The refetch's
    // last-use precedes the consume's last-use, so the refetch is
    // bounded and safe to ignore.
    if (ctx.last_use_map) |last_use_map| {
        if (last_use_map.get(instr.param_get.dest)) |refetch_last_use| {
            if (refetch_last_use <= ctx.consume_last_use_id) {
                // Bounded refetch — does not block promotion.
                return;
            }
        }
        // No last-use entry for the refetch dest: conservatively
        // treat as post-share (we cannot prove the lifetime is
        // bounded). Falls through to `ctx.found = true`.
    }
    ctx.found = true;
}

// ============================================================
// Tests
// ============================================================

test "arc_param_convention: stub function exists and accepts empty program" {
    // Smoke test: the public symbol exists with the documented
    // signature. Real coverage lands once the inference fires on a
    // fixture that exercises a self-recursive call with a consumed
    // parameter (tail-recursive Map-accumulator shape).
    const fn_ptr: *const @TypeOf(inferConventions) = &inferConventions;
    _ = fn_ptr;
}

test "arc_param_convention: liftKey packs (FunctionId, slot) without collision" {
    // Sanity: the (FunctionId, slot) packing into a u64 must produce
    // distinct keys for distinct inputs across the ranges the
    // audit will encounter at production scale.
    const k1 = liftKey(0, 0);
    const k2 = liftKey(0, 1);
    const k3 = liftKey(1, 0);
    const k4 = liftKey(1, 1);
    try std.testing.expect(k1 != k2);
    try std.testing.expect(k1 != k3);
    try std.testing.expect(k1 != k4);
    try std.testing.expect(k2 != k3);
    try std.testing.expect(k2 != k4);
    try std.testing.expect(k3 != k4);

    // Edge: slot indices up to ~4 billion (u32 max) and function ids
    // similarly. The packing places the slot in the low 32 bits and
    // the function id in the high 32. Verify a high-id × high-slot
    // entry doesn't alias a low-id × low-slot entry.
    const k_low = liftKey(0, 1);
    const k_high = liftKey(1, 0);
    try std.testing.expect(k_low != k_high);
    try std.testing.expectEqual(@as(u64, 1), k_low);
    try std.testing.expectEqual(@as(u64, 1) << 32, k_high);
}

test "arc_param_convention: liftSetContains returns false on an empty set" {
    var set: LiftSet = .empty;
    defer set.deinit(std.testing.allocator);
    try std.testing.expect(!liftSetContains(&set, 0, 0));
    try std.testing.expect(!liftSetContains(&set, 42, 7));
}

test "arc_param_convention: liftSetContains hits the recorded entries" {
    var set: LiftSet = .empty;
    defer set.deinit(std.testing.allocator);
    try set.put(std.testing.allocator, liftKey(5, 2), {});
    try set.put(std.testing.allocator, liftKey(8, 0), {});

    try std.testing.expect(liftSetContains(&set, 5, 2));
    try std.testing.expect(liftSetContains(&set, 8, 0));
    try std.testing.expect(!liftSetContains(&set, 5, 0));
    try std.testing.expect(!liftSetContains(&set, 5, 3));
    try std.testing.expect(!liftSetContains(&set, 8, 1));
    try std.testing.expect(!liftSetContains(&set, 0, 0));
}

test "arc_param_convention: paramSlotIsRefetchedAfter ignores refetches in disjoint case arms" {
    // Build a function shaped like flat-list `fill_in_place`:
    //
    //   case scrut {
    //     true ->
    //       param_get index=0 dest=L0      -- the share's source
    //       share_value dest=L1 source=L0  -- target share
    //       call_named ... args=[L1]       -- consume site
    //     false ->
    //       param_get index=0 dest=L17     -- DIFFERENT local; disjoint arm
    //       ret value=L17
    //   }
    //
    // The structural-successor scan must not flag the case[1] refetch
    // as a post-share refetch, because case[0] and case[1] are
    // mutually exclusive on the share's path.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // case[0]: consumes slot 0
    const case0_body = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } }, // id 4 (after case_block, scrutinee, switch, and arm wiring)
        .{ .share_value = .{ .dest = 1, .source = 0, .mode = .retain } }, // id 5
        .{ .ret = .{ .value = 1 } }, // id 6
    });
    // case[1]: refetches slot 0 (disjoint arm)
    const case1_body = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .param_get = .{ .dest = 17, .index = 0 } }, // id 7
        .{ .ret = .{ .value = 17 } }, // id 8
    });
    // The switch_literal/case_block holds both arms.
    const cases = try arena.alloc(ir.LitCase, 2);
    cases[0] = .{
        .value = .{ .bool_val = true },
        .body_instrs = case0_body,
        .result = null,
    };
    cases[1] = .{
        .value = .{ .bool_val = false },
        .body_instrs = case1_body,
        .result = null,
    };
    const default_body = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .match_fail = .{ .message = "unreachable" } },
    });
    const top = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .param_get = .{ .dest = 18, .index = 1 } }, // id 0 (scrut prep)
        .{ .switch_literal = .{
            .dest = 19,
            .scrutinee = 18,
            .cases = cases,
            .default_instrs = default_body,
            .default_result = null,
        } }, // id 1
    });
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = top };

    const local_ownership = try arena.dupe(ir.OwnershipClass, &[_]ir.OwnershipClass{
        .owned, .owned, .owned, .owned, .owned, .owned, .owned, .owned,
        .owned, .owned, .owned, .owned, .owned, .owned, .owned, .owned,
        .owned, .owned, .owned, .owned,
    });
    const param_conventions = try arena.dupe(ir.ParamConvention, &[_]ir.ParamConvention{ .borrowed, .trivial });
    var function = ir.Function{
        .id = 100,
        .name = "test_func",
        .scope_id = 0,
        .arity = 2,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 20,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    // Compute the share_value's instruction id by walking the same
    // depth-first order. Top-level: param_get (id 0), switch_literal
    // (id 1). The switch's children: case[0].body[0]=param_get (id 2),
    // case[0].body[1]=share_value (id 3), case[0].body[2]=ret (id 4),
    // case[1].body[0]=param_get (id 5), case[1].body[1]=ret (id 6),
    // default.body[0]=match_fail (id 7).
    //
    // share_id is 3, share_source is L0.
    const share_id: arc_liveness.InstructionId = 3;
    const share_source: ir.LocalId = 0;

    // The pre-fix flat-id check would return TRUE (id 5's param_get
    // is > id 3). The new structural-successor check must return
    // FALSE: case[1] is on a path disjoint from the share.
    try std.testing.expect(!(try paramSlotIsRefetchedAfter(std.testing.allocator, &function, 0, share_source, share_id, null, 0)));
}

test "arc_param_convention: paramSlotIsRefetchedAfter detects refetch on the same flow path" {
    // Build a function where the same case arm has both a share AND
    // a later refetch into a different local — the legitimate
    // k-nucleotide-style shape that the original check was designed
    // to catch.
    //
    //   param_get index=0 dest=L0     -- first fetch
    //   share_value dest=L1 source=L0 -- target share
    //   call_named ... args=[L1]      -- first call
    //   param_get index=0 dest=L2     -- SECOND fetch (same flow path!)
    //   share_value dest=L3 source=L2 -- second share
    //   call_named ... args=[L3]      -- second call
    //
    // The structural-successor scan MUST flag the second param_get
    // as post-share (it's on the same straight-line path).
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const top = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } }, // id 0
        .{ .share_value = .{ .dest = 1, .source = 0, .mode = .retain } }, // id 1
        .{ .release = .{ .value = 1 } }, // id 2
        .{ .param_get = .{ .dest = 2, .index = 0 } }, // id 3 — refetch
        .{ .ret = .{ .value = 2 } }, // id 4
    });
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = top };

    const local_ownership = try arena.dupe(ir.OwnershipClass, &[_]ir.OwnershipClass{
        .owned, .owned, .owned, .owned,
    });
    const param_conventions = try arena.dupe(ir.ParamConvention, &[_]ir.ParamConvention{.borrowed});
    var function = ir.Function{
        .id = 200,
        .name = "test_refetch",
        .scope_id = 0,
        .arity = 1,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 4,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    const share_id: arc_liveness.InstructionId = 1;
    const share_source: ir.LocalId = 0;

    // The second param_get is on the SAME flow path as the share.
    // The check must catch it.
    try std.testing.expect(try paramSlotIsRefetchedAfter(std.testing.allocator, &function, 0, share_source, share_id, null, 0));
}

test "arc_param_convention: paramSlotIsRefetchedAfter ignores refetch bounded within consume call's arg eval (Phase 1.8 item #4)" {
    // Build a function shaped like fannkuch's `set(p, i, get(p, i+1))`:
    //
    //   param_get   dest=L0 index=0       -- first fetch (for set's receiver)
    //   share_value dest=L1 source=L0     -- share for set; target id = 1
    //   param_get   dest=L2 index=0       -- second fetch (for get's receiver) -- "refetch"
    //   call_builtin List.get args=[L2] -- consumes L2; last_use[L2] = id 3
    //   call_builtin List.set args=[L1] -- consumes L1; last_use[L1] = id 4
    //   ret value=L1                       -- (or whatever)
    //
    // Pre-Phase-1.8 behavior: the structural-successor scan sees the
    // L2-refetch at id 2 as post-share (id 2 > target id 1) and
    // flags it as a refetch — over-rejecting.
    //
    // Phase 1.8 behavior: the bounded-borrow refinement looks up
    // last_use[L2] = 3 and last_use[L1] = 4. Since
    // last_use[L2] (3) <= last_use[L1] (4), the L2 refetch's
    // lifetime is bounded WITHIN the set call's argument-evaluation
    // window — it isn't a post-share-and-still-live refetch.
    // The check returns false and the audit allows promotion.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const top = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } }, // id 0
        .{ .share_value = .{ .dest = 1, .source = 0, .mode = .retain } }, // id 1 — share_id (target)
        .{ .param_get = .{ .dest = 2, .index = 0 } }, // id 2 — refetch (post-target)
        .{ .release = .{ .value = 2 } }, // id 3 — last use of L2 (the get-call analog)
        .{ .release = .{ .value = 1 } }, // id 4 — last use of L1 (the set-call analog)
        .{ .ret = .{ .value = 1 } }, // id 5
    });
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = top };

    const local_ownership = try arena.dupe(ir.OwnershipClass, &[_]ir.OwnershipClass{
        .owned, .owned, .owned, .owned,
    });
    const param_conventions = try arena.dupe(ir.ParamConvention, &[_]ir.ParamConvention{.borrowed});
    var function = ir.Function{
        .id = 300,
        .name = "test_bounded_refetch",
        .scope_id = 0,
        .arity = 1,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 4,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    const share_id: arc_liveness.InstructionId = 1;
    const share_source: ir.LocalId = 0;
    const consume_last_use_id: arc_liveness.InstructionId = 4;

    // Build a last_use_map asserting:
    //   last_use[L2] = 3 (refetch ends at the L2-release before the consume)
    //   last_use[L1] = 4 (consume call's last use of the share_dest)
    var last_use_map: std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId) = .empty;
    defer last_use_map.deinit(std.testing.allocator);
    try last_use_map.put(std.testing.allocator, 1, 4);
    try last_use_map.put(std.testing.allocator, 2, 3);

    // Without the bounded-borrow refinement (legacy behavior — null
    // bounded_by) the check returns true.
    try std.testing.expect(try paramSlotIsRefetchedAfter(std.testing.allocator, &function, 0, share_source, share_id, null, 0));

    // With the bounded-borrow refinement: refetch's last-use (3) is
    // <= consume call's last-use (4), so the refetch is bounded and
    // ignored.
    try std.testing.expect(!(try paramSlotIsRefetchedAfter(std.testing.allocator, &function, 0, share_source, share_id, &last_use_map, consume_last_use_id)));
}

test "arc_param_convention: paramSlotIsRefetchedAfter still detects unbounded refetch even with bounded_by enabled" {
    // Same shape as the bounded-refetch test, but the second param_get's
    // last use is AFTER the consume call. The refetch is NOT bounded
    // and must still be flagged as a post-share refetch.
    //
    //   param_get   dest=L0 index=0
    //   share_value dest=L1 source=L0     -- share_id
    //   param_get   dest=L2 index=0       -- refetch
    //   release     value=L1              -- consume of share at id 3
    //   release     value=L2              -- L2's last use at id 4 (AFTER consume)
    //   ret
    //
    // last_use[L1] = 3 (consume call last-use)
    // last_use[L2] = 4 (post-consume, NOT bounded)
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const top = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } }, // id 0
        .{ .share_value = .{ .dest = 1, .source = 0, .mode = .retain } }, // id 1
        .{ .param_get = .{ .dest = 2, .index = 0 } }, // id 2 — refetch
        .{ .release = .{ .value = 1 } }, // id 3 — consume call last use
        .{ .release = .{ .value = 2 } }, // id 4 — refetch's last use (UNBOUNDED!)
        .{ .ret = .{ .value = 2 } }, // id 5
    });
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = top };

    const local_ownership = try arena.dupe(ir.OwnershipClass, &[_]ir.OwnershipClass{
        .owned, .owned, .owned, .owned,
    });
    const param_conventions = try arena.dupe(ir.ParamConvention, &[_]ir.ParamConvention{.borrowed});
    var function = ir.Function{
        .id = 301,
        .name = "test_unbounded_refetch",
        .scope_id = 0,
        .arity = 1,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 4,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    const share_id: arc_liveness.InstructionId = 1;
    const share_source: ir.LocalId = 0;
    const consume_last_use_id: arc_liveness.InstructionId = 3;

    var last_use_map: std.AutoHashMapUnmanaged(ir.LocalId, arc_liveness.InstructionId) = .empty;
    defer last_use_map.deinit(std.testing.allocator);
    try last_use_map.put(std.testing.allocator, 1, 3);
    try last_use_map.put(std.testing.allocator, 2, 4);

    // Refetch's last use (4) is > consume call last use (3), so the
    // refetch IS still live past the consume call and must be flagged.
    try std.testing.expect(try paramSlotIsRefetchedAfter(std.testing.allocator, &function, 0, share_source, share_id, &last_use_map, consume_last_use_id));
}

fn buildDeepGuardRefetchFunction(arena: std.mem.Allocator, depth: usize) !ir.Function {
    std.debug.assert(depth > 0);

    var nested_stream = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .share_value = .{ .dest = 1, .source = 0, .mode = .retain } },
        .{ .ret = .{ .value = 1 } },
    });

    var remaining_depth = depth;
    while (remaining_depth > 0) : (remaining_depth -= 1) {
        const wrapper = try arena.alloc(ir.Instruction, 1);
        wrapper[0] = .{ .guard_block = .{
            .condition = 0,
            .body = nested_stream,
        } };
        nested_stream = wrapper;
    }

    const top = try arena.alloc(ir.Instruction, 2);
    top[0] = nested_stream[0];
    top[1] = .{ .param_get = .{ .dest = 2, .index = 0 } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = top };

    const local_ownership = try arena.dupe(ir.OwnershipClass, &[_]ir.OwnershipClass{
        .owned, .owned, .owned,
    });
    const param_conventions = try arena.dupe(ir.ParamConvention, &[_]ir.ParamConvention{.borrowed});

    return ir.Function{
        .id = 302,
        .name = "deep_guard_refetch",
        .scope_id = 0,
        .arity = 1,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 3,
        .param_conventions = param_conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
}

test "arc_param_convention: paramSlotIsRefetchedAfter scans deep child streams iteratively" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const depth = inline_walk_frame_capacity + 32;
    var function = try buildDeepGuardRefetchFunction(arena, depth);

    const share_id: arc_liveness.InstructionId = @intCast(depth + 1);
    try std.testing.expect(try paramSlotIsRefetchedAfter(std.testing.allocator, &function, 0, 0, share_id, null, 0));
}

test "arc_param_convention: paramSlotIsRefetchedAfter propagates explicit stack OOM" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const depth = inline_walk_frame_capacity + 32;
    var function = try buildDeepGuardRefetchFunction(arena, depth);

    const share_id: arc_liveness.InstructionId = @intCast(depth + 1);
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        paramSlotIsRefetchedAfter(failing_allocator.allocator(), &function, 0, 0, share_id, null, 0),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "arc_param_convention: side-channel stash forwarding promotes wrapper slot to owned" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const args = try arena.alloc(ir.LocalId, 1);
    args[0] = 2;
    const arg_modes = try arena.alloc(ir.ValueMode, 1);
    arg_modes[0] = .move;

    const instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .move_value = .{ .dest = 1, .source = 0 } },
        .{ .share_value = .{ .dest = 2, .source = 1, .mode = .retain } },
        .{ .call_builtin = .{
            .dest = 3,
            .name = "Kernel.recoverable_raise",
            .args = args,
            .arg_modes = arg_modes,
        } },
        .{ .ret = .{ .value = 3 } },
    };
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &instrs) };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 4);
    for (local_ownership) |*ownership_class| ownership_class.* = .owned;

    const conventions = try arena.alloc(ir.ParamConvention, 1);
    conventions[0] = .borrowed;

    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "box", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 1);
    functions[0] = .{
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
        .param_conventions = conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer ownerships.deinit();
    try runConventionInferenceFixpoint(std.testing.allocator, &program, &ownerships);

    try std.testing.expectEqual(ir.ParamConvention.owned, conventions[0]);
}

// ============================================================
// Phase L1 — caller-independent owned-mutating wrapper promotion
// tests (List four + Map put/delete/merge)
// ============================================================

/// Build the canonical monomorphized-wrapper test function
/// `wrapper(receiver, operands…) -> <builtin>(receiver, operands…)`
/// used by the Phase L1 promotion tests, for builtins of two or three
/// arguments (`List.set(list, index, value)` / `Map.put(map, key,
/// value)` are three; `List.pop`-style receivers aside, `Map.delete
/// (map, key)` / `Map.merge(map_a, map_b)` are two). The body mirrors
/// the REAL pre-classifier IR the builder emits for `lib/list.zap` /
/// `lib/map.zap`'s thin wrappers (verified against
/// `List:set(i64)` in `FannkuchRedux` at inference time), including
/// the borrow-ABI plumbing the classifier later rebuilds: `local_get`
/// alias + `retain .normal` + retained `share_value` feeding the
/// builtin's receiver slot + post-call `release`. Returns the
/// function's conventions slice so tests can assert on the (in-place
/// mutated) slot.
fn buildMutatingWrapperTestProgram(
    arena: std.mem.Allocator,
    builtin_name: []const u8,
    builtin_arg_count: usize,
) !struct { program: ir.Program, conventions: []ir.ParamConvention } {
    std.debug.assert(builtin_arg_count >= 2 and builtin_arg_count <= 3);
    const param_count = builtin_arg_count;
    const result_local: ir.LocalId = @intCast(param_count);
    const receiver_alias_local: ir.LocalId = result_local + 1;
    const receiver_share_local: ir.LocalId = result_local + 2;
    const first_operand_local: ir.LocalId = result_local + 3;

    const args = try arena.alloc(ir.LocalId, builtin_arg_count);
    const arg_modes = try arena.alloc(ir.ValueMode, builtin_arg_count);
    args[0] = receiver_share_local;
    arg_modes[0] = .move;
    for (1..builtin_arg_count) |operand_slot| {
        args[operand_slot] = first_operand_local + @as(ir.LocalId, @intCast(operand_slot - 1));
        arg_modes[operand_slot] = .borrow;
    }

    var instruction_buffer: [12]ir.Instruction = undefined;
    var instruction_count: usize = 0;
    for (0..param_count) |param_index| {
        instruction_buffer[instruction_count] = .{ .param_get = .{
            .dest = @intCast(param_index),
            .index = @intCast(param_index),
        } };
        instruction_count += 1;
    }
    instruction_buffer[instruction_count] = .{ .local_get = .{ .dest = receiver_alias_local, .source = 0 } };
    instruction_count += 1;
    instruction_buffer[instruction_count] = .{ .retain = .{ .value = receiver_alias_local, .kind = .normal } };
    instruction_count += 1;
    instruction_buffer[instruction_count] = .{ .share_value = .{
        .dest = receiver_share_local,
        .source = receiver_alias_local,
        .mode = .retain,
    } };
    instruction_count += 1;
    instruction_buffer[instruction_count] = .{ .retain = .{ .value = receiver_share_local, .kind = .normal } };
    instruction_count += 1;
    for (1..builtin_arg_count) |operand_slot| {
        instruction_buffer[instruction_count] = .{ .local_get = .{
            .dest = args[operand_slot],
            .source = @intCast(operand_slot),
        } };
        instruction_count += 1;
    }
    instruction_buffer[instruction_count] = .{ .call_builtin = .{
        .dest = result_local,
        .name = builtin_name,
        .args = args,
        .arg_modes = arg_modes,
    } };
    instruction_count += 1;
    instruction_buffer[instruction_count] = .{ .release = .{ .value = receiver_share_local, .kind = .release } };
    instruction_count += 1;
    instruction_buffer[instruction_count] = .{ .ret = .{ .value = result_local } };
    instruction_count += 1;

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{
        .label = 0,
        .instructions = try arena.dupe(ir.Instruction, instruction_buffer[0..instruction_count]),
    };

    const local_count: u32 = @intCast(first_operand_local + (builtin_arg_count - 1));
    const local_ownership = try arena.alloc(ir.OwnershipClass, local_count);
    for (local_ownership) |*ownership_class| ownership_class.* = .owned;

    const conventions = try arena.alloc(ir.ParamConvention, param_count);
    conventions[0] = .borrowed;
    for (conventions[1..]) |*operand_convention| operand_convention.* = .trivial;

    const params = try arena.alloc(ir.Param, param_count);
    params[0] = .{ .name = "receiver", .type_expr = .void };
    for (params[1..], 0..) |*operand_param, operand_index| {
        operand_param.* = .{
            .name = if (operand_index == 0) "operand_one" else "operand_two",
            .type_expr = .void,
        };
    }

    const functions = try arena.alloc(ir.Function, 1);
    functions[0] = .{
        .id = 0,
        .name = "mutating_wrapper",
        .scope_id = 0,
        .arity = @intCast(param_count),
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = local_count,
        .param_conventions = conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
    return .{
        .program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null },
        .conventions = conventions,
    };
}

test "arc_param_convention: List mutating wrapper receiver promotes to owned without caller consume gating" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // No callers at all: the wrapper must be promoted purely from its
    // own body shape (receiver consumed into List.set, result
    // returned). The main fixpoint cannot do this — it requires call
    // sites — so this exercises the Phase L1 rule in isolation.
    var built = try buildMutatingWrapperTestProgram(arena, "List:i64.set", 3);

    var ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer ownerships.deinit();
    try runConventionInferenceFixpoint(std.testing.allocator, &built.program, &ownerships);

    try std.testing.expectEqual(ir.ParamConvention.owned, built.conventions[0]);
}

test "arc_param_convention: Map put wrapper receiver promotes to owned without caller consume gating" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Phase 2a made the Map runtime consume its receiver reference on
    // every `put` path (rc-1 flow-through / in-place resize, and
    // `releaseConsumedMutationReceiver` on the shared clone), so the
    // caller-independent rule now fires for the Map wrappers exactly
    // as it does for the List four.
    var built = try buildMutatingWrapperTestProgram(arena, "Map:i64:i64.put", 3);

    var ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer ownerships.deinit();
    try runConventionInferenceFixpoint(std.testing.allocator, &built.program, &ownerships);

    try std.testing.expectEqual(ir.ParamConvention.owned, built.conventions[0]);
}

test "arc_param_convention: Map delete wrapper receiver promotes to owned without caller consume gating" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // The two-argument peer of the `put` wrapper test: `delete`'s
    // shared clone path also releases the consumed receiver
    // (`releaseConsumedMutationReceiver`), so its wrapper promotes.
    var built = try buildMutatingWrapperTestProgram(arena, "Map:i64:i64.delete", 2);

    var ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer ownerships.deinit();
    try runConventionInferenceFixpoint(std.testing.allocator, &built.program, &ownerships);

    try std.testing.expectEqual(ir.ParamConvention.owned, built.conventions[0]);
}

test "arc_param_convention: Map merge wrapper receiver promotes to owned without caller consume gating" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Phase 2b verdict: the compiler's merge callsite protocol moves a
    // manufactured owner into BOTH slots with no post-call release
    // (verified by IR dump of the monomorphized `lib/map.zap` merge
    // wrapper), and the runtime now consumes both operands on every
    // path (rc-1 in-place fold, shared own-clone + receiver release,
    // `releaseConsumedMergeOperand` for the folded right operand) —
    // proven by the "Map(i64,i64) merge …" release-balance unit tests
    // in `src/runtime.zig`. The merge wrapper's receiver therefore
    // qualifies for the caller-independent promotion.
    var built = try buildMutatingWrapperTestProgram(arena, "Map:i64:i64.merge", 2);

    var ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer ownerships.deinit();
    try runConventionInferenceFixpoint(std.testing.allocator, &built.program, &ownerships);

    try std.testing.expectEqual(ir.ParamConvention.owned, built.conventions[0]);
}

test "arc_param_convention: List wrapper with a non-sink receiver use is NOT promoted" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // `wrapper(list, index, value) { _peek = List.get(list, index);
    // List.set(list, index, value) }` — the receiver has a read use
    // besides the consuming receiver slot, so the every-use audit
    // must reject the slot.
    const get_args = try arena.alloc(ir.LocalId, 2);
    get_args[0] = 0;
    get_args[1] = 1;
    const get_arg_modes = try arena.alloc(ir.ValueMode, 2);
    get_arg_modes[0] = .borrow;
    get_arg_modes[1] = .borrow;
    const set_args = try arena.alloc(ir.LocalId, 3);
    set_args[0] = 3;
    set_args[1] = 1;
    set_args[2] = 2;
    const set_arg_modes = try arena.alloc(ir.ValueMode, 3);
    set_arg_modes[0] = .move;
    set_arg_modes[1] = .borrow;
    set_arg_modes[2] = .borrow;

    const instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .param_get = .{ .dest = 1, .index = 1 } },
        .{ .param_get = .{ .dest = 2, .index = 2 } },
        .{ .call_builtin = .{
            .dest = 5,
            .name = "List:i64.get",
            .args = get_args,
            .arg_modes = get_arg_modes,
        } },
        .{ .share_value = .{ .dest = 3, .source = 0, .mode = .retain } },
        .{ .call_builtin = .{
            .dest = 4,
            .name = "List:i64.set",
            .args = set_args,
            .arg_modes = set_arg_modes,
        } },
        .{ .ret = .{ .value = 4 } },
    };
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &instrs) };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 6);
    for (local_ownership) |*ownership_class| ownership_class.* = .owned;

    const conventions = try arena.alloc(ir.ParamConvention, 3);
    conventions[0] = .borrowed;
    conventions[1] = .trivial;
    conventions[2] = .trivial;

    const params = try arena.alloc(ir.Param, 3);
    params[0] = .{ .name = "list", .type_expr = .void };
    params[1] = .{ .name = "index", .type_expr = .void };
    params[2] = .{ .name = "value", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 1);
    functions[0] = .{
        .id = 0,
        .name = "List_peek_then_set_wrapper",
        .scope_id = 0,
        .arity = 3,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 6,
        .param_conventions = conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer ownerships.deinit();
    try runConventionInferenceFixpoint(std.testing.allocator, &program, &ownerships);

    try std.testing.expectEqual(ir.ParamConvention.borrowed, conventions[0]);
}

test "arc_param_convention: List wrapper whose builtin result is not returned is NOT promoted" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // The consuming call's result is discarded and a constant is
    // returned instead — condition 3 (result reaches a return) must
    // reject the slot.
    const set_args = try arena.alloc(ir.LocalId, 3);
    set_args[0] = 3;
    set_args[1] = 1;
    set_args[2] = 2;
    const set_arg_modes = try arena.alloc(ir.ValueMode, 3);
    set_arg_modes[0] = .move;
    set_arg_modes[1] = .borrow;
    set_arg_modes[2] = .borrow;

    const instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .param_get = .{ .dest = 1, .index = 1 } },
        .{ .param_get = .{ .dest = 2, .index = 2 } },
        .{ .share_value = .{ .dest = 3, .source = 0, .mode = .retain } },
        .{ .call_builtin = .{
            .dest = 4,
            .name = "List:i64.set",
            .args = set_args,
            .arg_modes = set_arg_modes,
        } },
        .{ .const_int = .{ .dest = 5, .value = 0 } },
        .{ .ret = .{ .value = 5 } },
    };
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &instrs) };

    const local_ownership = try arena.alloc(ir.OwnershipClass, 6);
    for (local_ownership) |*ownership_class| ownership_class.* = .owned;

    const conventions = try arena.alloc(ir.ParamConvention, 3);
    conventions[0] = .borrowed;
    conventions[1] = .trivial;
    conventions[2] = .trivial;

    const params = try arena.alloc(ir.Param, 3);
    params[0] = .{ .name = "list", .type_expr = .void };
    params[1] = .{ .name = "index", .type_expr = .void };
    params[2] = .{ .name = "value", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 1);
    functions[0] = .{
        .id = 0,
        .name = "List_set_discard_wrapper",
        .scope_id = 0,
        .arity = 3,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 6,
        .param_conventions = conventions,
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer ownerships.deinit();
    try runConventionInferenceFixpoint(std.testing.allocator, &program, &ownerships);

    try std.testing.expectEqual(ir.ParamConvention.borrowed, conventions[0]);
}

test "arc_param_convention: consumeHonoringOwnedMutatingBuiltinSlot matches the List four and the Map three" {
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("List.set"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("List:i64.set"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("List:i64.push"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("ListNested:i64.pop"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("List.append"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("List.set_owned_unchecked"));

    // Phase 2: the Map runtime consumes its receiver on every
    // put/delete/merge path, so every Map prefix the liveness
    // predicate accepts now qualifies.
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("Map.put"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("Map:i64:i64.delete"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("MapNested:str:list.merge"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("Map.put_owned_unchecked"));
    try std.testing.expectEqual(@as(?usize, 0), consumeHonoringOwnedMutatingBuiltinSlot("Map.merge"));

    try std.testing.expectEqual(@as(?usize, null), consumeHonoringOwnedMutatingBuiltinSlot("List.get"));
    try std.testing.expectEqual(@as(?usize, null), consumeHonoringOwnedMutatingBuiltinSlot("List.cons"));
    try std.testing.expectEqual(@as(?usize, null), consumeHonoringOwnedMutatingBuiltinSlot("Map.get"));
    try std.testing.expectEqual(@as(?usize, null), consumeHonoringOwnedMutatingBuiltinSlot("Map.keys"));
    try std.testing.expectEqual(@as(?usize, null), consumeHonoringOwnedMutatingBuiltinSlot("Foo.set"));
    try std.testing.expectEqual(@as(?usize, null), consumeHonoringOwnedMutatingBuiltinSlot("MapAlt.put"));
}

// ============================================================
// Phase 2.4 uniqueness pre-flight check tests
// ============================================================

test "arc_param_convention: liftSetSurvivesUniquenessCheck admits a slot whose body is consume-mode" {
    // Build a synthetic function that forwards its slot directly into
    // an owned-mutating builtin and returns the result. Tentatively
    // promote the slot to .owned and verify the uniqueness fixpoint says
    // unique-on-entry.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Body of `set_zero(list) -> List.set(list, 0, 0)`.
    const args = try arena.alloc(ir.LocalId, 3);
    args[0] = 3;
    args[1] = 1;
    args[2] = 2;
    const arg_modes = try arena.alloc(ir.ValueMode, 3);
    arg_modes[0] = .move;
    arg_modes[1] = .borrow;
    arg_modes[2] = .borrow;
    const instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .const_int = .{ .dest = 1, .value = 0 } },
        .{ .const_int = .{ .dest = 2, .value = 0 } },
        .{ .move_value = .{ .dest = 3, .source = 0 } },
        .{ .call_builtin = .{
            .dest = 4,
            .name = "List:i64.set",
            .args = args,
            .arg_modes = arg_modes,
        } },
        .{ .ret = .{ .value = 4 } },
    };
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{
        .label = 0,
        .instructions = try arena.dupe(ir.Instruction, &instrs),
    };
    const ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (ownership) |*o| o.* = .owned;
    const conventions = try arena.alloc(ir.ParamConvention, 1);
    conventions[0] = .borrowed;
    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "arr", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 1);
    functions[0] = .{
        .id = 0,
        .name = "set_zero",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = conventions,
        .local_ownership = ownership,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var candidates: LiftSet = .empty;
    defer candidates.deinit(std.testing.allocator);
    try candidates.put(std.testing.allocator, liftKey(0, 0), {});

    var survivors: LiftSet = .empty;
    defer survivors.deinit(std.testing.allocator);
    var test_signatures = try uniqueness_fixpoint.computeSignatures(std.testing.allocator, &program);
    defer test_signatures.deinit(std.testing.allocator);
    var test_ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer test_ownerships.deinit();
    var empty_approved: LiftSet = .empty;
    defer empty_approved.deinit(std.testing.allocator);
    try liftSetSurvivesUniquenessCheck(std.testing.allocator, &program, &test_signatures, &test_ownerships, &empty_approved, &candidates, &survivors);

    // The slot's body is a thin forward to List.set — uniqueness should
    // see uniqueness preserved through the rewritten share→move and
    // admit the candidate. Note: this test has no callers, so the
    // optimistic seeding leaves slot 0 unique-on-entry by default.
    try std.testing.expect(survivors.count() == 1);
    try std.testing.expect(liftSetContains(&survivors, 0, 0));

    // Conventions must be restored (the pre-flight is non-mutating).
    try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[0].param_conventions[0]);
}

test "arc_param_convention: liftSetSurvivesUniquenessCheck rejects when caller passes a copy_value-clobbered receiver" {
    // The pre-flight's uniqueness simulation rejects a callee candidate slot
    // when its caller can't pass a unique value at the call site.
    // Mirror that pattern: the callee F.0 is the candidate; the
    // caller G's body does `copy_value` on G's owned slot before the
    // call to F. Under tentative promotion of F.0, the uniqueness fixpoint
    // observes G's call passing a non-unique arg → demotes F.0.
    //
    // Both functions are tentatively-promoted candidates here so the
    // SCC bootstrap mechanic is exercised — the demotion must
    // actually fire even when both slots start unique-on-entry.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Callee F: forwards slot 0 into List.set.
    const callee_args = try arena.alloc(ir.LocalId, 3);
    callee_args[0] = 3;
    callee_args[1] = 1;
    callee_args[2] = 2;
    const callee_modes = try arena.alloc(ir.ValueMode, 3);
    callee_modes[0] = .move;
    callee_modes[1] = .borrow;
    callee_modes[2] = .borrow;
    const callee_instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .const_int = .{ .dest = 1, .value = 0 } },
        .{ .const_int = .{ .dest = 2, .value = 0 } },
        .{ .move_value = .{ .dest = 3, .source = 0 } },
        .{ .call_builtin = .{
            .dest = 4,
            .name = "List:i64.set",
            .args = callee_args,
            .arg_modes = callee_modes,
        } },
        .{ .ret = .{ .value = 4 } },
    };
    const callee_blocks = try arena.alloc(ir.Block, 1);
    callee_blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &callee_instrs) };
    const callee_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (callee_ownership) |*o| o.* = .owned;
    const callee_conventions = try arena.alloc(ir.ParamConvention, 1);
    callee_conventions[0] = .borrowed;
    const callee_params = try arena.alloc(ir.Param, 1);
    callee_params[0] = .{ .name = "arr", .type_expr = .void };

    // Caller G: takes one slot, does `copy_value` to clobber it,
    // then calls F passing the COPY (which uniqueness says is non-unique).
    //
    //   [0] param_get %0 = index 0
    //   [1] copy_value %1 = %0   -- both cleared from unique
    //   [2] share_value %2 = %1  -- (in the rewritten set if F.0 .owned)
    //   [3] call_named name="callee" args=[%2] dest=%3
    //   [4] ret value=%3
    const caller_args = try arena.alloc(ir.LocalId, 1);
    caller_args[0] = 2;
    const caller_modes = try arena.alloc(ir.ValueMode, 1);
    caller_modes[0] = .move;
    const caller_instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .copy_value = .{ .dest = 1, .source = 0 } },
        .{ .share_value = .{ .dest = 2, .source = 1, .mode = .retain } },
        .{ .call_named = .{
            .dest = 3,
            .name = "callee",
            .args = caller_args,
            .arg_modes = caller_modes,
        } },
        .{ .ret = .{ .value = 3 } },
    };
    const caller_blocks = try arena.alloc(ir.Block, 1);
    caller_blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &caller_instrs) };
    const caller_ownership = try arena.alloc(ir.OwnershipClass, 4);
    for (caller_ownership) |*o| o.* = .owned;
    const caller_conventions = try arena.alloc(ir.ParamConvention, 1);
    caller_conventions[0] = .borrowed;
    const caller_params = try arena.alloc(ir.Param, 1);
    caller_params[0] = .{ .name = "arr", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 2);
    functions[0] = .{
        .id = 0,
        .name = "callee",
        .scope_id = 0,
        .arity = 1,
        .params = callee_params,
        .return_type = .void,
        .body = callee_blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = callee_conventions,
        .local_ownership = callee_ownership,
        .result_convention = .owned,
    };
    functions[1] = .{
        .id = 1,
        .name = "caller",
        .scope_id = 0,
        .arity = 1,
        .params = caller_params,
        .return_type = .void,
        .body = caller_blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 4,
        .param_conventions = caller_conventions,
        .local_ownership = caller_ownership,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var candidates: LiftSet = .empty;
    defer candidates.deinit(std.testing.allocator);
    try candidates.put(std.testing.allocator, liftKey(0, 0), {}); // callee.0
    try candidates.put(std.testing.allocator, liftKey(1, 0), {}); // caller.0

    var survivors: LiftSet = .empty;
    defer survivors.deinit(std.testing.allocator);
    var test_signatures = try uniqueness_fixpoint.computeSignatures(std.testing.allocator, &program);
    defer test_signatures.deinit(std.testing.allocator);
    var test_ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer test_ownerships.deinit();
    var empty_approved: LiftSet = .empty;
    defer empty_approved.deinit(std.testing.allocator);
    try liftSetSurvivesUniquenessCheck(std.testing.allocator, &program, &test_signatures, &test_ownerships, &empty_approved, &candidates, &survivors);

    // Caller's body has `copy_value` clobbering uniqueness before the
    // call to callee. The uniqueness fixpoint sees the call's arg is non-unique
    // → demotes callee.0. The pre-flight thus rejects callee.0 from
    // survivors. (caller.0 has no callers in this synthetic program,
    // so its unique-on-entry stays true and it survives.)
    try std.testing.expect(!liftSetContains(&survivors, 0, 0));

    // Conventions must be restored.
    try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[0].param_conventions[0]);
    try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[1].param_conventions[0]);
}

test "arc_param_convention: liftSetSurvivesUniquenessCheck restores conventions on every exit path" {
    // Smoke: when the candidate set is empty, the pre-flight is a
    // no-op. When non-empty, conventions are flipped, uniqueness runs, and
    // they're restored regardless of the result.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = &.{} };
    const ownership = try arena.alloc(ir.OwnershipClass, 0);
    const conventions = try arena.alloc(ir.ParamConvention, 1);
    conventions[0] = .borrowed;
    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "x", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 1);
    functions[0] = .{
        .id = 0,
        .name = "noop",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 0,
        .param_conventions = conventions,
        .local_ownership = ownership,
        .result_convention = .trivial,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var test_signatures = try uniqueness_fixpoint.computeSignatures(std.testing.allocator, &program);
    defer test_signatures.deinit(std.testing.allocator);
    var test_ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer test_ownerships.deinit();
    var empty_approved: LiftSet = .empty;
    defer empty_approved.deinit(std.testing.allocator);

    // Empty candidates: no-op.
    {
        var candidates: LiftSet = .empty;
        defer candidates.deinit(std.testing.allocator);
        var survivors: LiftSet = .empty;
        defer survivors.deinit(std.testing.allocator);
        try liftSetSurvivesUniquenessCheck(std.testing.allocator, &program, &test_signatures, &test_ownerships, &empty_approved, &candidates, &survivors);
        try std.testing.expectEqual(@as(u32, 0), survivors.count());
        try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[0].param_conventions[0]);
    }

    // Non-empty candidates: conventions flipped during the call,
    // restored after.
    {
        var candidates: LiftSet = .empty;
        defer candidates.deinit(std.testing.allocator);
        try candidates.put(std.testing.allocator, liftKey(0, 0), {});
        var survivors: LiftSet = .empty;
        defer survivors.deinit(std.testing.allocator);
        try liftSetSurvivesUniquenessCheck(std.testing.allocator, &program, &test_signatures, &test_ownerships, &empty_approved, &candidates, &survivors);
        // After the call returns, conventions are back to .borrowed.
        try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[0].param_conventions[0]);
    }
}

test "arc_param_convention: TentativeAnalyzer tuple_pending preserves witness through tuple_init+ret (Phase 2.6.2)" {
    // Build a function whose body constructs a tuple from a unique-on-
    // entry param and returns it. The uniqueness pre-flight should observe the
    // param as PU through the return-component witness mechanism: the
    // tuple_init goes onto `tuple_pending`, the `ret` resolves it as
    // PU. Tentative promotion of slot 0 to .owned should survive
    // because no demoting operation occurs in the body.
    //
    // Without Phase 2.6.2's tuple_pending in the TentativeAnalyzer,
    // the `tuple_init` would have unconditionally cleared the param's
    // unique bit, and a downstream uniqueness site fed by an extracted local
    // would see non-unique → reject the candidate.
    //
    //   pub fn id_tuple(v :: List(i64)) -> {List(i64)} { {v} }
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const tuple_elems = try arena.alloc(ir.LocalId, 1);
    tuple_elems[0] = 0;
    const instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .tuple_init = .{ .dest = 1, .elements = tuple_elems } },
        .{ .ret = .{ .value = 1 } },
    };
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &instrs) };
    const ownership_classes = try arena.alloc(ir.OwnershipClass, 2);
    for (ownership_classes) |*o| o.* = .owned;
    const conventions = try arena.alloc(ir.ParamConvention, 1);
    conventions[0] = .borrowed;
    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "v", .type_expr = .void };
    const functions = try arena.alloc(ir.Function, 1);
    functions[0] = .{
        .id = 0,
        .name = "id_tuple",
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 2,
        .param_conventions = conventions,
        .local_ownership = ownership_classes,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var test_signatures = try uniqueness_fixpoint.computeSignatures(std.testing.allocator, &program);
    defer test_signatures.deinit(std.testing.allocator);
    var test_ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer test_ownerships.deinit();

    var candidates: LiftSet = .empty;
    defer candidates.deinit(std.testing.allocator);
    try candidates.put(std.testing.allocator, liftKey(0, 0), {});
    var survivors: LiftSet = .empty;
    defer survivors.deinit(std.testing.allocator);
    var empty_approved: LiftSet = .empty;
    defer empty_approved.deinit(std.testing.allocator);
    try liftSetSurvivesUniquenessCheck(std.testing.allocator, &program, &test_signatures, &test_ownerships, &empty_approved, &candidates, &survivors);

    // The body has no demoting operations on the param's flow. With
    // tentative promotion to .owned, the uniqueness pre-flight should see
    // unique-on-entry preserved.
    try std.testing.expect(survivors.count() == 1);
    try std.testing.expect(liftSetContains(&survivors, 0, 0));
    try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[0].param_conventions[0]);
}

test "arc_param_convention: TentativeAnalyzer synthesizes return pending from callee signatures (Phase 2.6.2)" {
    // Caller g calls callee f, where f's signature has
    // return_components[0] = 0 (component 0 carries param slot 0).
    // The call's dest is then index_get(0) → v', which g uses as the
    // receiver of an owned-mutating builtin and returns. The uniqueness pre-
    // flight must:
    //   1. Synthesize a tuple_pending entry on the call dest using
    //      f's return_components witness.
    //   2. Record an extracted ref on index_get from that pending.
    //   3. (For destructure-promotion at last-use, ArcOwnership is
    //      required — this test omits it to keep the scaffold small.
    //      The unique-flag still propagates through to the uniqueness site
    //      via the receiver's pre-extract pending state.)
    //
    // For this test we simplify: we verify Phase 2.6.2's synthesis
    // path admits a callee whose body is a thin forward to a
    // fresh-allocator wrapper (returns rc=1 cell), under a tentative
    // promotion of caller's param 0 (the unique receiver).
    //
    // Concretely the test exercises the propagation idea using a
    // simpler, owned-receiver shape that the existing test scaffold
    // can model end-to-end: callee `f(v)` returns a tuple `{v}` (the
    // identity tuple), caller `g(v)` calls `f`, destructures, and
    // returns the destructured local. With Phase 2.6.2 working, the
    // pre-flight admits caller's slot 0 as survivable under tentative
    // promotion. This indirectly verifies the `synthesizeReturn*` and
    // `index_get`/`tuple_pending` plumbing.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Callee f: takes a List slot, returns {v}.
    const callee_tuple_elems = try arena.alloc(ir.LocalId, 1);
    callee_tuple_elems[0] = 0;
    const callee_instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .tuple_init = .{ .dest = 1, .elements = callee_tuple_elems } },
        .{ .ret = .{ .value = 1 } },
    };
    const callee_blocks = try arena.alloc(ir.Block, 1);
    callee_blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &callee_instrs) };
    const callee_ownership = try arena.alloc(ir.OwnershipClass, 2);
    for (callee_ownership) |*o| o.* = .owned;
    const callee_conventions = try arena.alloc(ir.ParamConvention, 1);
    callee_conventions[0] = .borrowed;
    const callee_params = try arena.alloc(ir.Param, 1);
    callee_params[0] = .{ .name = "v", .type_expr = .void };

    // Caller g: takes a List slot, calls f, destructures, returns.
    //   t = f(v0)
    //   v' = t[0]
    //   ret v'
    const call_args = try arena.alloc(ir.LocalId, 1);
    call_args[0] = 0;
    const call_modes = try arena.alloc(ir.ValueMode, 1);
    call_modes[0] = .borrow;
    const caller_instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .call_named = .{
            .dest = 1,
            .name = "f",
            .args = call_args,
            .arg_modes = call_modes,
        } },
        .{ .index_get = .{ .dest = 2, .object = 1, .index = 0 } },
        .{ .ret = .{ .value = 2 } },
    };
    const caller_blocks = try arena.alloc(ir.Block, 1);
    caller_blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &caller_instrs) };
    const caller_ownership = try arena.alloc(ir.OwnershipClass, 3);
    for (caller_ownership) |*o| o.* = .owned;
    const caller_conventions = try arena.alloc(ir.ParamConvention, 1);
    caller_conventions[0] = .borrowed;
    const caller_params = try arena.alloc(ir.Param, 1);
    caller_params[0] = .{ .name = "v", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 2);
    functions[0] = .{
        .id = 0,
        .name = "f",
        .scope_id = 0,
        .arity = 1,
        .params = callee_params,
        .return_type = .void,
        .body = callee_blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 2,
        .param_conventions = callee_conventions,
        .local_ownership = callee_ownership,
        .result_convention = .owned,
    };
    functions[1] = .{
        .id = 1,
        .name = "g",
        .scope_id = 0,
        .arity = 1,
        .params = caller_params,
        .return_type = .void,
        .body = caller_blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 3,
        .param_conventions = caller_conventions,
        .local_ownership = caller_ownership,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var test_signatures = try uniqueness_fixpoint.computeSignatures(std.testing.allocator, &program);
    defer test_signatures.deinit(std.testing.allocator);
    var test_ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer test_ownerships.deinit();

    // Sanity: the fixpoint must have observed the callee's return
    // components — component 0 carries parameter slot 0.
    const callee_sig = test_signatures.forFunction(0).?;
    try std.testing.expect(callee_sig.return_components.len >= 1);
    try std.testing.expectEqual(@as(?u8, 0), callee_sig.return_components[0]);

    var candidates: LiftSet = .empty;
    defer candidates.deinit(std.testing.allocator);
    try candidates.put(std.testing.allocator, liftKey(0, 0), {});
    try candidates.put(std.testing.allocator, liftKey(1, 0), {});
    var survivors: LiftSet = .empty;
    defer survivors.deinit(std.testing.allocator);
    var empty_approved: LiftSet = .empty;
    defer empty_approved.deinit(std.testing.allocator);
    try liftSetSurvivesUniquenessCheck(std.testing.allocator, &program, &test_signatures, &test_ownerships, &empty_approved, &candidates, &survivors);

    // Both slots survive: callee.0 because its body is a clean
    // tuple_init+ret; caller.0 because (with Phase 2.6.2 plumbing)
    // the call's dest gets a synthesized tuple_pending entry, and
    // the index_get of component 0 is recorded as an extracted ref.
    // The current scaffolding (no ArcOwnership) prevents
    // last-use-promotion from firing on the destructured local; this
    // test still validates that NO regression occurs at the uniqueness site
    // — the candidate must continue surviving as it did before
    // Phase 2.6.2 (synthesis is an OPTIONAL upgrade path; without
    // ArcOwnership, the dataflow falls back to the legacy behaviour
    // which still admits this clean shape).
    try std.testing.expect(liftSetContains(&survivors, 0, 0));
    try std.testing.expect(liftSetContains(&survivors, 1, 0));
}

test "arc_param_convention: liftSetSurvivesUniquenessCheck observes approved slots as .owned during simulation" {
    // Regression for commit 37fd795 (and the `approved`-promotion seam
    // introduced in fb32ef1). Stage 0 of the inference produces an
    // approved `lift_set`: slots already accepted by the conservative
    // monotone-up audit. Those slots will be promoted to `.owned` by
    // `evaluateFunction` in the final fixpoint, so the Stage-1
    // SCC-bootstrap simulation MUST observe them as `.owned` too —
    // otherwise SCC partners further down the chain read the
    // already-approved slot as `.borrowed` via `isUniqueOnEntry`, the
    // `share_value → move_value` rewrite simulation reads a non-unique
    // source, and the partner is falsely demoted.
    //
    // Synthesis:
    //
    //   Function `caller` (id=0, in `approved`):
    //     [0] param_get %0 = index 0      -- read caller's slot 0
    //     [1] share_value %1 = %0         -- to be rewritten to move
    //                                       because callee.0 is .owned
    //                                       (callee is in candidates,
    //                                       tentatively .owned)
    //     [2] call_named name="callee" args=[%1] dest=%2
    //     [3] ret value=%2
    //
    //   Function `callee` (id=1, in `candidates`):
    //     [0] param_get %0 = index 0      -- read callee's slot 0
    //     [1] const_int %1 = 0
    //     [2] const_int %2 = 0
    //     [3] move_value %3 = %0          -- transfer ownership
    //     [4] call_builtin "List:i64.set" args=[%3, %1, %2] dest=%4
    //     [5] ret value=%4
    //
    // Reversal test:
    //
    //   WITHOUT the `approved` promotion: caller.0 stays `.borrowed`
    //   during simulation. The interprocedural fixpoint's optimistic
    //   initialization sets `unique_on_entry[caller][0] = false` (only
    //   `.owned` slots start true). caller's `param_get` returns a
    //   non-unique value; the share→move rewrite reads a non-unique
    //   source; the per-arg uniqueness for callee.0 at the call site
    //   is false; the demotion walker flips
    //   `unique_on_entry[callee][0]` to false; callee fails the
    //   uniqueness check and `survivors` does NOT contain callee.0.
    //
    //   WITH the `approved` promotion: caller.0 is tentatively
    //   promoted to `.owned` before the fixpoint runs.
    //   `unique_on_entry[caller][0]` initializes to true; caller's
    //   `param_get` is unique; the share→move propagates uniqueness;
    //   the per-arg uniqueness for callee.0 is true;
    //   `unique_on_entry[callee][0]` stays true; callee survives.
    //
    // Mentally inverting the code under test: if a reviewer reverted
    // the `approved` promotion loop in
    // `liftSetSurvivesUniquenessCheck` (or passed `&empty_approved`
    // here), this test would fail — `survivors` would NOT contain
    // callee.0.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Caller function `caller` (id=0). slot 0 is in `approved`.
    const caller_args = try arena.alloc(ir.LocalId, 1);
    caller_args[0] = 1;
    const caller_modes = try arena.alloc(ir.ValueMode, 1);
    caller_modes[0] = .move;
    const caller_instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .share_value = .{ .dest = 1, .source = 0, .mode = .retain } },
        .{ .call_named = .{
            .dest = 2,
            .name = "callee",
            .args = caller_args,
            .arg_modes = caller_modes,
        } },
        .{ .ret = .{ .value = 2 } },
    };
    const caller_blocks = try arena.alloc(ir.Block, 1);
    caller_blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &caller_instrs) };
    const caller_ownership = try arena.alloc(ir.OwnershipClass, 3);
    for (caller_ownership) |*o| o.* = .owned;
    const caller_conventions = try arena.alloc(ir.ParamConvention, 1);
    caller_conventions[0] = .borrowed;
    const caller_params = try arena.alloc(ir.Param, 1);
    caller_params[0] = .{ .name = "arr", .type_expr = .void };

    // Callee function `callee` (id=1). slot 0 is in `candidates`.
    // Body forwards slot 0 into List:i64.set (recognized as an
    // owned-arg builtin, so the share_value is in the rewritten set
    // when callee.0 is tentatively promoted).
    const callee_args = try arena.alloc(ir.LocalId, 3);
    callee_args[0] = 3;
    callee_args[1] = 1;
    callee_args[2] = 2;
    const callee_modes = try arena.alloc(ir.ValueMode, 3);
    callee_modes[0] = .move;
    callee_modes[1] = .borrow;
    callee_modes[2] = .borrow;
    const callee_instrs = [_]ir.Instruction{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .const_int = .{ .dest = 1, .value = 0 } },
        .{ .const_int = .{ .dest = 2, .value = 0 } },
        .{ .move_value = .{ .dest = 3, .source = 0 } },
        .{ .call_builtin = .{
            .dest = 4,
            .name = "List:i64.set",
            .args = callee_args,
            .arg_modes = callee_modes,
        } },
        .{ .ret = .{ .value = 4 } },
    };
    const callee_blocks = try arena.alloc(ir.Block, 1);
    callee_blocks[0] = .{ .label = 0, .instructions = try arena.dupe(ir.Instruction, &callee_instrs) };
    const callee_ownership = try arena.alloc(ir.OwnershipClass, 5);
    for (callee_ownership) |*o| o.* = .owned;
    const callee_conventions = try arena.alloc(ir.ParamConvention, 1);
    callee_conventions[0] = .borrowed;
    const callee_params = try arena.alloc(ir.Param, 1);
    callee_params[0] = .{ .name = "arr", .type_expr = .void };

    const functions = try arena.alloc(ir.Function, 2);
    functions[0] = .{
        .id = 0,
        .name = "caller",
        .scope_id = 0,
        .arity = 1,
        .params = caller_params,
        .return_type = .void,
        .body = caller_blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 3,
        .param_conventions = caller_conventions,
        .local_ownership = caller_ownership,
        .result_convention = .owned,
    };
    functions[1] = .{
        .id = 1,
        .name = "callee",
        .scope_id = 0,
        .arity = 1,
        .params = callee_params,
        .return_type = .void,
        .body = callee_blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = callee_conventions,
        .local_ownership = callee_ownership,
        .result_convention = .owned,
    };
    var program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var test_signatures = try uniqueness_fixpoint.computeSignatures(std.testing.allocator, &program);
    defer test_signatures.deinit(std.testing.allocator);
    var test_ownerships = arc_liveness.ProgramArcOwnership.init(std.testing.allocator);
    defer test_ownerships.deinit();

    // Approved: caller.0. Candidates: callee.0.
    var approved: LiftSet = .empty;
    defer approved.deinit(std.testing.allocator);
    try approved.put(std.testing.allocator, liftKey(0, 0), {});

    var candidates: LiftSet = .empty;
    defer candidates.deinit(std.testing.allocator);
    try candidates.put(std.testing.allocator, liftKey(1, 0), {});

    var survivors: LiftSet = .empty;
    defer survivors.deinit(std.testing.allocator);
    try liftSetSurvivesUniquenessCheck(
        std.testing.allocator,
        &program,
        &test_signatures,
        &test_ownerships,
        &approved,
        &candidates,
        &survivors,
    );

    // With the `approved` promotion in place: caller.0 was treated as
    // `.owned` during simulation, caller's `param_get` returned
    // unique, the share→move rewrite at the call to callee passed a
    // unique arg, and callee.0 stays unique-on-entry. callee.0
    // survives.
    try std.testing.expect(liftSetContains(&survivors, 1, 0));

    // Sanity (the test's symmetric counterpart): the cascade only
    // fires because caller.0 is in `approved`. If `approved` were
    // empty, callee.0 would be demoted by the same mechanism that the
    // existing `copy_value-clobbered receiver` test exercises (the
    // caller's `param_get` of a `.borrowed` slot reads non-unique).
    // We confirm that branch explicitly to pin the demotion behaviour
    // and prove the test's regression-protection: if the `approved`
    // promotion loop were reverted, the WITH-approved branch would
    // observe the same survivors as the without-approved branch.
    var survivors_no_approved: LiftSet = .empty;
    defer survivors_no_approved.deinit(std.testing.allocator);
    var empty_approved: LiftSet = .empty;
    defer empty_approved.deinit(std.testing.allocator);
    try liftSetSurvivesUniquenessCheck(
        std.testing.allocator,
        &program,
        &test_signatures,
        &test_ownerships,
        &empty_approved,
        &candidates,
        &survivors_no_approved,
    );
    try std.testing.expect(!liftSetContains(&survivors_no_approved, 1, 0));

    // Conventions must be restored on every exit path.
    try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[0].param_conventions[0]);
    try std.testing.expectEqual(ir.ParamConvention.borrowed, program.functions[1].param_conventions[0]);
}

// ============================================================
// GAP-P2-03T / NOTE-P2-A — TentativeAnalyzer try_call_named parity
//
// These tests run the production `analyzeFunctionTentative` analyzer
// directly (the same pass `analyzeProgramTentative` runs at every
// worklist step) and assert on its `TentativeFunctionUniqueness.sites`
// map — the per-owned-mutating-call-site uniqueness record that the
// convention-inference demotion walker (`TentativeDemotionWalker`)
// consumes to decide whether a `.borrowed -> .owned` promotion is
// admissible. A `try_call_named` whose dest is the if-else MERGE of a
// (unique) success payload and a SHARED handler value must NOT leave
// the dest unique; if it does, a downstream owned-mutating builtin over
// that dest is wrongly recorded unique and the promotion gate is fooled.
//
// The canonical `uniqueness.Analyzer` mirrors of these live at
// `uniqueness.zig` "uniqueness--03: ..." / "uniqueness--04: ...". The
// TentativeAnalyzer copy of the dataflow historically drifted (FU-15);
// these lock parity on the soundness-relevant `try_call_named` dest
// classification.
// ============================================================

/// Build a minimal caller `ir.Function` for hand-rolled TentativeAnalyzer
/// tests. All locals are `.owned`; the arena owns every slice.
fn buildTentativeCaller(
    arena: std.mem.Allocator,
    name: []const u8,
    instructions: []const ir.Instruction,
    local_count: u32,
) !ir.Function {
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{
        .label = 0,
        .instructions = try arena.dupe(ir.Instruction, instructions),
    };
    const ownership = try arena.alloc(ir.OwnershipClass, local_count);
    for (ownership) |*o| o.* = .owned;
    return ir.Function{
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
        .local_ownership = ownership,
        .result_convention = .borrowed,
    };
}

/// Build a callee whose convention pair (`.owned` receiver slot +
/// `.owned` result) makes a `try_call_named` targeting it classify its
/// SUCCESS-path payload as unique. Body is empty — only the conventions
/// drive `calleeOwnedReceiverSlot`. Mirrors
/// `uniqueness.buildOwnedReceiverCallee`.
fn buildTentativeOwnedReceiverCallee(
    arena: std.mem.Allocator,
    id: ir.FunctionId,
    name: []const u8,
) !ir.Function {
    const param_conv = try arena.alloc(ir.ParamConvention, 1);
    param_conv[0] = .owned;
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = &.{} };
    const params = try arena.alloc(ir.Param, 1);
    params[0] = .{ .name = "receiver", .type_expr = .void };
    return ir.Function{
        .id = id,
        .name = name,
        .scope_id = 0,
        .arity = 1,
        .params = params,
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 0,
        .param_conventions = param_conv,
        .local_ownership = try arena.alloc(ir.OwnershipClass, 0),
        .result_convention = .owned,
    };
}

/// Install a whole-return PU signature (slot 0 preserves uniqueness,
/// whole-return witness) for `callee_id`. Mirrors
/// `uniqueness.installWholeReturnPuSignature`.
fn installTentativeWholeReturnPuSignature(
    signatures: *uniqueness_signature.ProgramSignatures,
    callee_id: ir.FunctionId,
) !void {
    const arena_alloc = signatures.arena.allocator();
    const params = try arena_alloc.alloc(uniqueness_signature.ParamSig, 1);
    params[0] = uniqueness_signature.ParamSig.preservesUniqueness(null);
    try signatures.by_function.put(std.testing.allocator, callee_id, .{
        .params = params,
        .return_components = &.{},
    });
}

/// Run `analyzeFunctionTentative` on `caller` within `program`, with a
/// fixpoint that marks every `.owned` slot of every function unique
/// (the optimistic seed `analyzeProgramTentative` uses) and an empty
/// rewritten-share set. Returns the analyzer's per-call-site uniqueness.
fn runTentativeForTest(
    allocator: std.mem.Allocator,
    caller: *const ir.Function,
    program: *const ir.Program,
    signatures: *const uniqueness_signature.ProgramSignatures,
) !TentativeFunctionUniqueness {
    var fixpoint: uniqueness_interprocedural.ProgramUniqueness = .{};
    defer fixpoint.deinit(allocator);
    for (program.functions) |func| {
        if (func.param_conventions.len == 0) {
            try fixpoint.by_function.put(allocator, func.id, &.{});
            continue;
        }
        const slots = try allocator.alloc(bool, func.param_conventions.len);
        for (func.param_conventions, 0..) |conv, idx| {
            slots[idx] = (conv == .owned);
        }
        try fixpoint.by_function.put(allocator, func.id, slots);
    }

    var rewritten: RewrittenShareSet = .{};
    defer rewritten.deinit(allocator);

    return analyzeFunctionTentative(
        allocator,
        caller,
        program,
        &fixpoint,
        &rewritten,
        signatures,
        null,
        null,
    );
}

test "GAP-P2-03T: TentativeAnalyzer try_call_named dest is NOT unique when the handler arm yields a shared value" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Direct parity mirror of `uniqueness.zig`'s "uniqueness--03:
    // try_call_named dest is NOT unique when the handler arm yields a
    // shared value", but exercising the TentativeAnalyzer (the
    // convention-inference pre-flight clone).
    //
    // The catch-basin `x |> step_fn(...) ~> handler` lowers to a
    // `try_call_named` whose dest is the if-else MERGE of the success
    // payload and the handler result. `step_fn`'s convention pair
    // (.owned receiver + .owned result) makes the SUCCESS payload unique,
    // but the handler binds %1 — a SHARED alias (rc>=2) of the fallback
    // map %0 — into the same dest. The dest is therefore NOT unique.
    //
    // Caller stream:
    //   [0] map_init %0 = {}                -- fallback map (the parked alias)
    //   [1] share_value %1 <- %0            -- %1 SHARED (rc>=2), NOT unique
    //   [2] map_init %2 = {}                -- fresh receiver, unique
    //   [3] move_value %3 <- %2             -- transfer to the call arg
    //   [4] try_call_named dest=%4 name="step_fn" args=[%3]
    //         handler_result = %1           -- SHARED value into dest (no-match)
    //         success_result = null         -- success value = owned payload
    //   [5] const_int %5 = 0
    //   [6] const_int %6 = 0
    //   [7] move_value %7 <- %4
    //   [8] call_builtin "Map.put" args=[%7,%5,%6] dest=%8  (owned-mutating site)
    //
    // PRE-FIX: dest %4 marked unique from the success contract alone, so
    //          the owned-mutating Map.put at id 8 records its receiver %7
    //          unique -> the promotion gate is fooled.
    // POST-FIX: dest %4 unique only if BOTH arms unique; the handler arm
    //          is shared, so the site at id 8 records NOT unique.
    const callee = try buildTentativeOwnedReceiverCallee(arena, 1, "step_fn");

    const try_args = try arena.dupe(ir.LocalId, &[_]ir.LocalId{3});
    const try_arg_modes = try arena.dupe(ir.ValueMode, &[_]ir.ValueMode{.move});
    const put_args = try arena.alloc(ir.LocalId, 3);
    put_args[0] = 7;
    put_args[1] = 5;
    put_args[2] = 6;
    const put_modes = try arena.alloc(ir.ValueMode, 3);
    put_modes[0] = .move;
    put_modes[1] = .borrow;
    put_modes[2] = .borrow;
    const caller_instrs = [_]ir.Instruction{
        .{ .map_init = .{ .dest = 0, .entries = &.{} } },
        .{ .share_value = .{ .dest = 1, .source = 0 } },
        .{ .map_init = .{ .dest = 2, .entries = &.{} } },
        .{ .move_value = .{ .dest = 3, .source = 2 } },
        .{ .try_call_named = .{
            .dest = 4,
            .name = "step_fn",
            .args = try_args,
            .arg_modes = try_arg_modes,
            .input_local = 0,
            .handler_instrs = &.{},
            .handler_result = 1,
            .success_instrs = &.{},
            .success_result = null,
            .payload_local = null,
        } },
        .{ .const_int = .{ .dest = 5, .value = 0 } },
        .{ .const_int = .{ .dest = 6, .value = 0 } },
        .{ .move_value = .{ .dest = 7, .source = 4 } },
        .{ .call_builtin = .{
            .dest = 8,
            .name = "Map.put",
            .args = put_args,
            .arg_modes = put_modes,
        } },
    };
    var caller = try buildTentativeCaller(arena, "caller", &caller_instrs, 9);
    caller.id = 0;

    const functions = try arena.alloc(ir.Function, 2);
    functions[0] = caller;
    functions[1] = callee;
    const program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var signatures = uniqueness_signature.ProgramSignatures.init(std.testing.allocator);
    defer signatures.deinit(std.testing.allocator);
    try installTentativeWholeReturnPuSignature(&signatures, 1);

    var result = try runTentativeForTest(std.testing.allocator, &caller, &program, &signatures);
    defer result.deinit(std.testing.allocator);

    // The owned-mutating Map.put at instruction id 8 must record its
    // receiver as NOT unique: the dest it was moved from aliases a shared
    // cell on the handler path.
    const recorded = result.sites.get(8);
    try std.testing.expect(recorded != null);
    try std.testing.expect(!recorded.?);
}

test "GAP-P2-03T: TentativeAnalyzer try_call_named dest IS unique when BOTH arms yield unique values (optimization preserved)" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Parity mirror of `uniqueness.zig`'s "uniqueness--03: ... BOTH arms
    // ... (optimization preserved)". The handler yields a FRESH map
    // (unique) instead of a shared alias, so the meet keeps the dest
    // unique and the downstream owned-mutating Map.put records unique.
    //
    // Caller stream:
    //   [0] map_init %0 = {}                -- fresh receiver, unique
    //   [1] move_value %1 <- %0             -- transfer to the call arg
    //   [2] try_call_named dest=%2 name="step_fn" args=[%1]
    //         handler_instrs:
    //           [.] map_init %5 = {}        -- FRESH handler fallback, unique
    //         handler_result = %5           -- unique value into dest (no-match)
    //         success_result = null         -- success value = owned payload
    //   [3] const_int %3 = 0
    //   [4] const_int %4 = 0
    //   [.] move_value %6 <- %2
    //   [.] call_builtin "Map.put" args=[%6,%3,%4] dest=%7 (owned-mutating site)
    //
    // The handler's map_init occupies an InstructionId between the
    // try_call_named (id 2) and the const_int — the handler stream is
    // numbered immediately after the parent in `walkStream`/`walkChildren`,
    // exactly as `arc_liveness.flattenChildren` orders it. Ids:
    //   0 map_init, 1 move, 2 try_call_named, 3 handler map_init,
    //   4 const_int, 5 const_int, 6 move, 7 call_builtin Map.put.
    const callee = try buildTentativeOwnedReceiverCallee(arena, 1, "step_fn");

    const try_args = try arena.dupe(ir.LocalId, &[_]ir.LocalId{1});
    const try_arg_modes = try arena.dupe(ir.ValueMode, &[_]ir.ValueMode{.move});
    const handler_instrs = try arena.dupe(ir.Instruction, &[_]ir.Instruction{
        .{ .map_init = .{ .dest = 5, .entries = &.{} } },
    });
    const put_args = try arena.alloc(ir.LocalId, 3);
    put_args[0] = 6;
    put_args[1] = 3;
    put_args[2] = 4;
    const put_modes = try arena.alloc(ir.ValueMode, 3);
    put_modes[0] = .move;
    put_modes[1] = .borrow;
    put_modes[2] = .borrow;
    const caller_instrs = [_]ir.Instruction{
        .{ .map_init = .{ .dest = 0, .entries = &.{} } },
        .{ .move_value = .{ .dest = 1, .source = 0 } },
        .{ .try_call_named = .{
            .dest = 2,
            .name = "step_fn",
            .args = try_args,
            .arg_modes = try_arg_modes,
            .input_local = 0,
            .handler_instrs = handler_instrs,
            .handler_result = 5,
            .success_instrs = &.{},
            .success_result = null,
            .payload_local = null,
        } },
        .{ .const_int = .{ .dest = 3, .value = 0 } },
        .{ .const_int = .{ .dest = 4, .value = 0 } },
        .{ .move_value = .{ .dest = 6, .source = 2 } },
        .{ .call_builtin = .{
            .dest = 7,
            .name = "Map.put",
            .args = put_args,
            .arg_modes = put_modes,
        } },
    };
    var caller = try buildTentativeCaller(arena, "caller_both_unique", &caller_instrs, 8);
    caller.id = 0;

    const functions = try arena.alloc(ir.Function, 2);
    functions[0] = caller;
    functions[1] = callee;
    const program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var signatures = uniqueness_signature.ProgramSignatures.init(std.testing.allocator);
    defer signatures.deinit(std.testing.allocator);
    try installTentativeWholeReturnPuSignature(&signatures, 1);

    var result = try runTentativeForTest(std.testing.allocator, &caller, &program, &signatures);
    defer result.deinit(std.testing.allocator);

    // Both arms unique -> dest unique -> the owned-mutating Map.put at
    // instruction id 7 records its receiver unique.
    const recorded = result.sites.get(7);
    try std.testing.expect(recorded != null);
    try std.testing.expect(recorded.?);
}

test "NOTE-P2-A: TentativeAnalyzer applies the uniqueness--04 return-freshness gate on a try_call_named success payload" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // The TentativeAnalyzer must apply the uniqueness--04 freshness gate
    // to the `try_call_named` SUCCESS payload: an `.owned`/`.owned`
    // convention pair alone does NOT prove the result is fresh. When the
    // receiver passed at the call site is SHARED (rc>=2), the success
    // payload is the (possibly aliased) receiver cell — NOT unique — even
    // though the success arm is the only path that reaches dest.
    //
    // Caller stream:
    //   [0] map_init %0 = {}                -- the map
    //   [1] share_value %1 <- %0            -- park alias; %0 now rc>=2, NOT unique
    //   [2] try_call_named dest=%2 name="accum_step" args=[%0]
    //         handler_result = null         -- void handler (never unique)
    //         success_result = null         -- success value = success payload
    //   [3] const_int %3 = 0
    //   [4] const_int %4 = 0
    //   [5] move_value %5 <- %2
    //   [6] call_builtin "Map.put" args=[%5,%3,%4] dest=%6 (owned-mutating site)
    //
    // `accum_step` has the `.owned`/`.owned` convention pair AND a
    // whole-return-PU signature (it returns its receiver) — so the
    // success payload's uniqueness is GATED on the receiver's call-site
    // uniqueness. The receiver %0 is shared, so the success payload is
    // NOT unique, the handler (void) is NOT unique, dest is NOT unique,
    // and the Map.put at id 6 records NOT unique.
    //
    // Without the gate (pre-fix), the convention pair would mark the
    // success payload unique unconditionally and id 6 would record unique.
    const callee = try buildTentativeOwnedReceiverCallee(arena, 1, "accum_step");

    const try_args = try arena.dupe(ir.LocalId, &[_]ir.LocalId{0});
    const try_arg_modes = try arena.dupe(ir.ValueMode, &[_]ir.ValueMode{.move});
    const put_args = try arena.alloc(ir.LocalId, 3);
    put_args[0] = 5;
    put_args[1] = 3;
    put_args[2] = 4;
    const put_modes = try arena.alloc(ir.ValueMode, 3);
    put_modes[0] = .move;
    put_modes[1] = .borrow;
    put_modes[2] = .borrow;
    const caller_instrs = [_]ir.Instruction{
        .{ .map_init = .{ .dest = 0, .entries = &.{} } },
        .{ .share_value = .{ .dest = 1, .source = 0 } },
        .{ .try_call_named = .{
            .dest = 2,
            .name = "accum_step",
            .args = try_args,
            .arg_modes = try_arg_modes,
            .input_local = 0,
            .handler_instrs = &.{},
            .handler_result = null,
            .success_instrs = &.{},
            .success_result = null,
            .payload_local = null,
        } },
        .{ .const_int = .{ .dest = 3, .value = 0 } },
        .{ .const_int = .{ .dest = 4, .value = 0 } },
        .{ .move_value = .{ .dest = 5, .source = 2 } },
        .{ .call_builtin = .{
            .dest = 6,
            .name = "Map.put",
            .args = put_args,
            .arg_modes = put_modes,
        } },
    };
    var caller = try buildTentativeCaller(arena, "caller_gate", &caller_instrs, 7);
    caller.id = 0;

    const functions = try arena.alloc(ir.Function, 2);
    functions[0] = caller;
    functions[1] = callee;
    const program = ir.Program{ .functions = functions, .type_defs = &.{}, .entry = null };

    var signatures = uniqueness_signature.ProgramSignatures.init(std.testing.allocator);
    defer signatures.deinit(std.testing.allocator);
    try installTentativeWholeReturnPuSignature(&signatures, 1);

    var result = try runTentativeForTest(std.testing.allocator, &caller, &program, &signatures);
    defer result.deinit(std.testing.allocator);

    // The freshness gate denies the success-payload uniqueness because
    // the receiver was shared; the owned-mutating Map.put at id 6 records
    // its receiver as NOT unique.
    const recorded = result.sites.get(6);
    try std.testing.expect(recorded != null);
    try std.testing.expect(!recorded.?);
}
