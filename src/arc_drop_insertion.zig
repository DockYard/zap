const std = @import("std");
const ir = @import("ir.zig");
const arc_liveness = @import("arc_liveness.zig");
const local_liveness = @import("local_liveness.zig");
const elision = @import("memory/elision.zig");

// ============================================================
// ARC drop insertion.
//
// `insertScopeExitDrops` adds the `release`s that give back what a function
// owns, so that on every way through it each reference is given back exactly
// once. The IR says all of it after this pass; no later step adds a release or
// leaves one out.
//
// `arc_liveness` follows which locals own a reference and tells what is left
// over at each place that needs a release (`ArcOwnership`):
//
//   * `owned_at_ret`, where the function is left. What the instruction there
//     gives away itself is not left over: the caller takes the returned value
//     over, and the function itself the arguments of its tail call.
//   * `owned_at_arm_end` and `owned_at_case_break`, where the ways through a
//     branch meet behind it. Each way releases what it owns beyond the
//     others: what it made for itself, and what another way has given away.
//     An arm of a `switch_return` returns from the function at its end.
//   * `wholes_done_after`, behind the last read of a tuple, a union or a value
//     that may be nil which the function takes apart. Where that takes all parts
//     out, they take its references over instead, and the retains in
//     `handed_over` go away.
//
// A function that returns a value it does not own -- a borrowed parameter, or
// what its closure captured -- retains it for the caller first
// (`return_source_locals`).
//
// ----------------------------------------------------------------
// InstructionId numbering
// ----------------------------------------------------------------
//
// The tables are keyed by the `arc_liveness.InstructionId`s that the analyzer
// assigned while it went through the function depth first, parent before
// children, in the order of `ir.forEachChildStream`. The walk in this file
// takes the same order and counts along.
//
// ----------------------------------------------------------------
// Memory ownership of rewritten streams
// ----------------------------------------------------------------
//
// When a stream needs releases inserted, the pass allocates a fresh
// instruction slice via the supplied allocator. The IR builder's
// allocator (the `Pipeline.alloc` arena in `compiler.zig`) is the
// canonical owner of every IR slice; the new slices are allocated
// from the same allocator so they share its lifetime. The original
// slice is replaced via a `@constCast` of the slice header on the
// owning struct (Block, IfExpr, CaseBlock, etc.). The original slice
// is leaked from the pass's perspective: the IR builder's allocator
// is always an arena (or equivalent), so the original allocation is
// freed along with the rest of the IR program. We do not call
// `allocator.free(...)` on the original slice — the builder's arena
// owns it and the pass is not the rightful site to free it.
// ============================================================

const explicit_walk_inline_frame_capacity = 64;
const explicit_walk_inline_child_capacity = 16;

fn ExplicitInlineStack(comptime T: type, comptime inline_capacity: usize) type {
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

        fn append(self: *Self, allocator: std.mem.Allocator, item: T) error{OutOfMemory}!void {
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
            if (self.spill.items.len != 0) return &self.spill.items[self.spill.items.len - 1];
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

const ExplicitWalkControl = enum {
    keep_walking,
    stop,
};

const ExplicitInstructionFrame = struct {
    stream: []const ir.Instruction,
    next_index: usize = 0,
};

const ExplicitInstructionWalker = struct {
    allocator: std.mem.Allocator,
    frames: ExplicitInlineStack(ExplicitInstructionFrame, explicit_walk_inline_frame_capacity) = .{},
    child_streams: ExplicitInlineStack(ir.ChildStream, explicit_walk_inline_child_capacity) = .{},

    fn init(allocator: std.mem.Allocator) ExplicitInstructionWalker {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *ExplicitInstructionWalker) void {
        self.frames.deinit(self.allocator);
        self.child_streams.deinit(self.allocator);
    }

    fn walkStream(
        self: *ExplicitInstructionWalker,
        root_stream: []const ir.Instruction,
        context: anytype,
        comptime visitFn: fn (
            ctx: @TypeOf(context),
            instr: *const ir.Instruction,
        ) error{OutOfMemory}!ExplicitWalkControl,
    ) error{OutOfMemory}!ExplicitWalkControl {
        self.frames.clearRetainingCapacity();
        self.child_streams.clearRetainingCapacity();
        if (root_stream.len == 0) return .keep_walking;
        try self.frames.append(self.allocator, .{ .stream = root_stream });
        return self.drain(context, visitFn);
    }

    fn walkInstructionAndChildren(
        self: *ExplicitInstructionWalker,
        root_instruction: *const ir.Instruction,
        context: anytype,
        comptime visitFn: fn (
            ctx: @TypeOf(context),
            instr: *const ir.Instruction,
        ) error{OutOfMemory}!ExplicitWalkControl,
    ) error{OutOfMemory}!ExplicitWalkControl {
        self.frames.clearRetainingCapacity();
        self.child_streams.clearRetainingCapacity();
        switch (try visitFn(context, root_instruction)) {
            .keep_walking => {},
            .stop => return .stop,
        }
        try self.pushInstructionChildren(root_instruction);
        return self.drain(context, visitFn);
    }

    fn drain(
        self: *ExplicitInstructionWalker,
        context: anytype,
        comptime visitFn: fn (
            ctx: @TypeOf(context),
            instr: *const ir.Instruction,
        ) error{OutOfMemory}!ExplicitWalkControl,
    ) error{OutOfMemory}!ExplicitWalkControl {
        while (self.frames.len() != 0) {
            const frame = self.frames.topPtr();
            if (frame.next_index >= frame.stream.len) {
                _ = self.frames.pop();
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
        self: *ExplicitInstructionWalker,
        instr: *const ir.Instruction,
    ) error{OutOfMemory}!void {
        self.child_streams.clearRetainingCapacity();

        const ChildCollector = struct {
            walker: *ExplicitInstructionWalker,
            err: ?error{OutOfMemory} = null,

            fn onStream(ctx: *@This(), child: ir.ChildStream) void {
                if (ctx.err != null or child.stream.len == 0) return;
                ctx.walker.child_streams.append(ctx.walker.allocator, child) catch |err| {
                    ctx.err = err;
                };
            }
        };

        var collector = ChildCollector{ .walker = self };
        ir.forEachChildStream(instr, &collector, ChildCollector.onStream);
        if (collector.err) |err| return err;

        var child_index = self.child_streams.len();
        while (child_index > 0) {
            child_index -= 1;
            try self.frames.append(self.allocator, .{ .stream = self.child_streams.get(child_index).stream });
        }
    }
};

/// Adds the `release`s (and the retains of returned borrows) that make every
/// way through `function` give back what it owns, as `ownership` tells it.
///
/// Mutates `function` in place. Streams that contain no insertion
/// points are left untouched (their slice header is unchanged); only
/// streams with at least one terminator-with-live-set are rebuilt.
///
/// `allocator` must outlive the resulting IR; in production usage
/// it is the same allocator the IR builder used to build `function`.
pub fn insertScopeExitDrops(
    allocator: std.mem.Allocator,
    function: *ir.Function,
    ownership: *const arc_liveness.ArcOwnership,
) !void {
    // Most functions have no counted values.
    if (ownership.arc_managed_locals.count() == 0) return;

    var rebuilder = StreamRebuilder{
        .allocator = allocator,
        .ownership = ownership,
        .next_id = 0,
    };

    for (function.body, 0..) |_, block_index| {
        const block_ptr: *ir.Block = @constCast(&function.body[block_index]);
        const original = block_ptr.instructions;
        const rebuilt = try rebuilder.rebuildStream(original);
        if (rebuilt) |new_slice| {
            block_ptr.instructions = new_slice;
        }
    }

    // Audit R1: the rebuilder must have numbered exactly as many
    // instructions as the analyzer recorded. A mismatch proves the
    // rebuilder's structural traversal diverged from `flattenChildren`
    // (the historical `union_switch.else_instrs` skip), mis-keying every
    // lookup after the divergent instruction. Fail loudly in debug; no-op in release.
    arc_liveness.assertConsumerWalkMatches(ownership, rebuilder.next_id);
}

// ============================================================
// Free-at-last-use drop relocation (INDIVIDUAL_NO_REFCOUNT only).
//
// `insertScopeExitDrops` places every owned local's `.release` /
// `.protocol_box_drop` immediately before the function's ret-equivalent
// terminator — the SCOPE-EXIT placement. Under `refcounted` (ARC) the
// refcount closes the live window, so scope-exit timing is correct and a
// mid-scope `live_allocation_count()` leak checkpoint is inactive. Under
// `individual_no_refcount` (Tracking) there is no refcount: an owned value
// is reclaimed exactly at its scope-exit drop, but a `Zest`
// `assert_no_leaks { ... }` block samples `live_allocation_count()` MID-
// scope (its bindings are function-level locals, not block-scoped), so a box
// still parked at the terminator is counted as a live "leak" even though it
// is reclaimed at exit (no program-exit leak). A box bound inside a dead
// nested arm is also genuinely never reclaimed promptly.
//
// This pass implements the plan's `individual_no_refcount` step-2 "static
// free-at-last-use": relocate each scope-exit drop to immediately after the
// PROVEN last use of the dropped local — the inversion of the refcounted
// release-elision (which uses the same `arc_liveness` last-use facts to
// ELIDE a release). It is a count-preserving timing move: the exact set of
// drop instructions is unchanged, so it can neither introduce a double-free
// nor drop a value the analysis already proved standalone (a consumed-into-
// container / transferred-onward local never received a scope-exit drop in
// the first place — `dropsForTerminator` excludes them).
//
// Borrow-aware last use: a boxed closure's owner local (`add5` = local L) is
// commonly read only by a `copy_value` that feeds a transient
// `protocol_box_retain` borrow which is what the `protocol_dispatch` call
// actually consumes. `last_use_map[L]` is therefore the `copy_value`, BEFORE
// the call — freeing there would use-after-free the borrow. So the last use
// is computed over L's FORWARD ALIAS CLOSURE (every other name of L's value and
// every closure that captured it, transitively): the drop lands after the last
// instruction that reads any alias.
//
// Scope: the relocation is applied only within the top-level block stream
// (where scope-exit drops live and where the failing straight-line
// `assert_no_leaks` fixtures sit). A drop whose alias closure has its last
// use inside a NESTED sub-stream (an `if`/`case` arm) — a control-flow join —
// is left at the terminator: the existing scope-exit placement is already
// correct there, so leaving it is conservative (no regression) and never
// double/misses. ARC is byte-identical (the whole pass is a no-op unless the
// active manager declares `INDIVIDUAL_NO_REFCOUNT`).
// ============================================================

/// Relocate scope-exit owned-local drops to their proven last use under an
/// `individual_no_refcount` manager. No-op for every other reclamation model
/// (ARC `refcounted`, Arena/NoOp/Leak `bulk_or_never`, GC `traced`), so it is
/// safe to call unconditionally from the pipeline.
pub fn relocateOwnedDropsToLastUse(
    allocator: std.mem.Allocator,
    function: *ir.Function,
    declared_caps: u64,
) !void {
    if (elision.reclamationModel(declared_caps) != .individual_no_refcount) return;

    for (function.body, 0..) |_, block_index| {
        const block_ptr: *ir.Block = @constCast(&function.body[block_index]);
        const relocated = try relocateDropsInTopLevelStream(allocator, block_ptr.instructions);
        if (relocated) |new_slice| block_ptr.instructions = new_slice;
    }
}

/// A scope-exit drop pending relocation: the original instruction and the
/// index (within the rebuilt stream, BEFORE the trailing drop run) after
/// which it should be re-inserted.
const PendingRelocation = struct {
    drop: ir.Instruction,
    after_index: usize,
};

/// Rebuild one top-level stream relocating its trailing scope-exit drops to
/// their last-use sites. Returns a fresh slice when any drop moved, else
/// `null` (caller keeps the original).
fn relocateDropsInTopLevelStream(
    allocator: std.mem.Allocator,
    stream: []const ir.Instruction,
) error{OutOfMemory}!?[]const ir.Instruction {
    if (stream.len == 0) return null;

    // The terminator is the last instruction; the scope-exit drops are the
    // maximal run of `.release` instructions immediately before it.
    const terminator_index = stream.len - 1;
    if (!arc_liveness.isReturnEquivalentTerminator(stream[terminator_index])) return null;

    var drop_run_start = terminator_index;
    while (drop_run_start > 0 and stream[drop_run_start - 1] == .release) {
        drop_run_start -= 1;
    }
    if (drop_run_start == terminator_index) return null; // no scope-exit drops

    // Pre-drop region is `stream[0..drop_run_start]`; the drop run is
    // `stream[drop_run_start..terminator_index]`.
    var relocations: std.ArrayListUnmanaged(PendingRelocation) = .empty;
    defer relocations.deinit(allocator);
    var kept_drops: std.ArrayListUnmanaged(ir.Instruction) = .empty;
    defer kept_drops.deinit(allocator);

    // A plain `.release` (a `List`/`Map`/indirect-storage owner) is only safe
    // to relocate when its value cannot be read again after the proposed
    // last-use point through a path the last-use scan cannot see: chiefly a
    // `shareAnyPersistent` deep-clone (GAP-B clone-on-share / a recursive
    // struct stored into another owner) that follows the value's children.
    // The provably-safe condition is that the dropped local is PURELY LOCALLY
    // CONSUMED in this stream — never embedded into an aggregate
    // (`struct_init`/`list_init`/…), never the source of a `share_value` or a
    // persistent / box-share `retain` — AND the pre-drop region is
    // straight-line. `localIsEmbeddedOrShared` is a TOP-LEVEL scan; the
    // straight-line guard (no nested sub-streams) is what keeps it sufficient
    // for the plain path, since a hidden deep-clone could otherwise hide in an
    // arm the scan never visits.
    //
    // A boxed-existential drop (`.protocol_box_drop`) is exempt from BOTH the
    // straight-line and embedded-or-shared guards. The deep-clone hazard those
    // guards defend against does not apply: each box owner is INDEPENDENT
    // (transient borrows are `protocol_box_retain`, persistent / aggregate
    // shares clone the inner via `protocol_box_share`), so freeing a box after
    // its OWN last use can never dangle another owner. The one remaining
    // hazard — freeing the box before a LATER use of the box itself inside a
    // nested arm — is handled by `lastUseInPreDropRegion`, which walks every
    // nested sub-stream (audit arc-drop-verify--02): a use in an
    // `if`/`case` arm is reported at the enclosing branch's top-level index, so
    // the drop relocates to AFTER the branch and the box stays live across it.
    // This is why the box exemption is sound for branchy regions without the
    // straight-line guard, while preserving the relocation optimization.
    const region_is_straight_line = streamRegionIsStraightLine(stream[0..drop_run_start]);

    for (stream[drop_run_start..terminator_index]) |drop_instr| {
        const drop_local = drop_instr.release.value;
        const relocatable = drop_instr.release.kind == .protocol_box_drop or
            (region_is_straight_line and
                !localIsEmbeddedOrShared(stream[0..drop_run_start], drop_local));
        if (!relocatable) {
            try kept_drops.append(allocator, drop_instr);
            continue;
        }
        const last_use = try lastUseInPreDropRegion(
            allocator,
            stream[0..drop_run_start],
            drop_local,
        );
        if (last_use) |use_index| {
            try relocations.append(allocator, .{ .drop = drop_instr, .after_index = use_index });
        } else {
            // No use found anywhere in the pre-drop region (an unused owned
            // local, or its only uses are in the terminator args). Leave the
            // drop at scope exit. A use nested inside a branch/case arm is NOT
            // this case: `lastUseInPreDropRegion` reports it at the enclosing
            // top-level index, pinning the drop after the branch.
            try kept_drops.append(allocator, drop_instr);
        }
    }

    if (relocations.items.len == 0) return null; // nothing moved

    // Rebuild: walk the pre-drop region, emitting each instruction followed
    // by any drops whose `after_index` equals its index; then the kept drops;
    // then the terminator.
    var out: std.ArrayListUnmanaged(ir.Instruction) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, stream.len);

    for (stream[0..drop_run_start], 0..) |instr, idx| {
        try out.append(allocator, instr);
        for (relocations.items) |reloc| {
            if (reloc.after_index == idx) try out.append(allocator, reloc.drop);
        }
    }
    for (kept_drops.items) |drop_instr| try out.append(allocator, drop_instr);
    try out.append(allocator, stream[terminator_index]);

    return try out.toOwnedSlice(allocator);
}

/// True when no instruction in `region` hosts a nested sub-stream
/// (`if_expr`, `case_block`, `switch_*`, `union_switch*`, `try_call_named`,
/// `guard_block`, `optional_dispatch`). When the pre-drop region is
/// straight-line, the top-level last-use scan sees every use of a local, so a
/// plain-`.release` relocation cannot strand a hidden nested use. Branchy
/// functions (e.g. the `Zest` case dispatcher) keep their plain-`.release`
/// drops at scope exit.
fn streamRegionIsStraightLine(region: []const ir.Instruction) bool {
    for (region) |instr| {
        switch (instr) {
            .if_expr,
            .case_block,
            .switch_literal,
            .switch_return,
            .union_switch,
            .union_switch_return,
            .try_call_named,
            .guard_block,
            .optional_dispatch,
            => return false,
            else => {},
        }
    }
    return true;
}

/// True when `local` is embedded into an aggregate or shared into a longer-
/// lived owner anywhere in `region` — i.e. it appears as a value operand of
/// an aggregate constructor (`struct_init`/`list_init`/`list_cons`/
/// `union_init`/`map_init`/`tuple_init`/`box_as_protocol`) or is the source
/// of a `share_value` or a persistent / box-share `retain`. Such a value may
/// be deep-cloned by a later `shareAnyPersistent` that follows its children,
/// so freeing it ahead of scope exit could dangle the clone. A
/// purely-locally-consumed `List`/`Map` (built, borrowed via `List.get`/
/// `length`, then dropped) is NOT embedded-or-shared and is safe to relocate.
fn localIsEmbeddedOrShared(region: []const ir.Instruction, local: ir.LocalId) bool {
    for (region) |instr| {
        switch (instr) {
            .struct_init => |x| for (x.fields) |f| {
                if (f.value == local) return true;
            },
            .list_init => |x| for (x.elements) |e| {
                if (e == local) return true;
            },
            .tuple_init => |x| for (x.elements) |e| {
                if (e == local) return true;
            },
            .list_cons => |x| {
                if (x.head == local or x.tail == local) return true;
            },
            .union_init => |x| {
                if (x.value == local) return true;
            },
            .map_init => |x| for (x.entries) |e| {
                if (e.key == local or e.value == local) return true;
            },
            .box_as_protocol => |x| {
                if (x.value == local) return true;
            },
            .share_value => |x| {
                if (x.source == local) return true;
            },
            .retain => |x| {
                if (x.value == local and
                    (x.kind == .persistent or x.kind == .protocol_box_share))
                {
                    return true;
                }
            },
            else => {},
        }
    }
    return false;
}

/// Grow `closure` by one forward alias pass over `instr` and every NESTED
/// sub-stream it hosts: an instruction that gives a value of the closure
/// another name (`ir.aliasEdge`) adds that name. So does a `make_closure` that
/// captures such a value: it lends the value to the new closure's environment,
/// and the body reads it whenever the closure is called. Walks all child
/// streams via the canonical child-stream enumerator so an alias created
/// inside a branch/case arm (e.g. a `copy_value` of the box in an `if`
/// then-arm) is tracked — closing the gap that made `lastUseInPreDropRegion`
/// top-level-only (audit arc-drop-verify--02). Sets `changed` true when it
/// added at least one new member. Errors propagate (no swallowed OOM).
fn growAliasClosureThroughInstruction(
    allocator: std.mem.Allocator,
    instr: *const ir.Instruction,
    closure: *std.AutoHashMapUnmanaged(ir.LocalId, void),
    changed: *bool,
) error{OutOfMemory}!void {
    const Ctx = struct {
        allocator: std.mem.Allocator,
        closure: *std.AutoHashMapUnmanaged(ir.LocalId, void),
        changed: *bool,

        fn visit(ctx: *@This(), current: *const ir.Instruction) error{OutOfMemory}!ExplicitWalkControl {
            if (current.* == .make_closure) {
                const make_closure = current.make_closure;
                for (make_closure.captures) |capture| try ctx.follow(.{ .dest = make_closure.dest, .source = capture });
            } else if (ir.aliasEdge(current.*)) |alias| {
                try ctx.follow(alias);
            }
            return .keep_walking;
        }

        fn follow(ctx: *@This(), alias: ir.AliasEdge) error{OutOfMemory}!void {
            if (!ctx.closure.contains(alias.source) or ctx.closure.contains(alias.dest)) return;
            try ctx.closure.put(ctx.allocator, alias.dest, {});
            ctx.changed.* = true;
        }
    };

    var walker = ExplicitInstructionWalker.init(allocator);
    defer walker.deinit();
    var ctx = Ctx{ .allocator = allocator, .closure = closure, .changed = changed };
    _ = try walker.walkInstructionAndChildren(instr, &ctx, Ctx.visit);
}

/// True when `instr`, or ANY instruction in ANY of its nested sub-streams,
/// reads a local in `closure`.
/// Used by `lastUseInPreDropRegion` to anchor a nested use of the dropped box
/// (e.g. a dispatch inside an `if`/`case` arm) to its enclosing TOP-LEVEL
/// instruction's index — `arc_liveness.collectUses` itself sees only an
/// instruction's own immediate operands (for a branch op: the condition and
/// arm RESULT locals, never the locals consumed inside an arm body).
fn instructionOrChildrenUseClosure(
    allocator: std.mem.Allocator,
    instr: *const ir.Instruction,
    closure: *const std.AutoHashMapUnmanaged(ir.LocalId, void),
) error{OutOfMemory}!bool {
    const Ctx = struct {
        allocator: std.mem.Allocator,
        closure: *const std.AutoHashMapUnmanaged(ir.LocalId, void),
        found: bool = false,

        fn visit(ctx: *@This(), current: *const ir.Instruction) error{OutOfMemory}!ExplicitWalkControl {
            var uses = arc_liveness.UseList{};
            defer uses.deinit(ctx.allocator);
            try arc_liveness.collectUses(ctx.allocator, current.*, &uses);
            for (uses.slice()) |used_local| {
                if (ctx.closure.contains(used_local)) {
                    ctx.found = true;
                    return .stop;
                }
            }
            return .keep_walking;
        }
    };

    var walker = ExplicitInstructionWalker.init(allocator);
    defer walker.deinit();
    var ctx = Ctx{ .allocator = allocator, .closure = closure };
    _ = try walker.walkInstructionAndChildren(instr, &ctx, Ctx.visit);
    return ctx.found;
}

/// Compute the last index in `region` (a top-level pre-drop instruction
/// slice) at which `drop_local` or any local in its forward alias closure is
/// used — INCLUDING uses nested inside that index's sub-streams. Returns
/// `null` when no use exists in this region (the local is unused before the
/// drop run).
///
/// The forward alias closure follows every new name of the value and the
/// closures that captured it (`growAliasClosureThroughInstruction`): a
/// box parked in `add5` is read only by a `copy_value` whose result feeds the
/// dispatch call, so the box's effective extent is that of the copy.
///
/// Both the alias closure and the use scan walk nested sub-streams
/// (audit arc-drop-verify--02). A use inside a branch/case arm is reported at
/// the index of its ENCLOSING top-level instruction (the whole `if_expr` /
/// `case_block`), so the caller relocates the drop to AFTER that branch — the
/// box stays live across the entire conditional and is never freed before an
/// arm reads it. This makes the box-relocation optimization SOUND for branchy
/// regions instead of relying on the unconditional `kind == .protocol_box_drop`
/// exemption (which freed the box ahead of a nested last use).
fn lastUseInPreDropRegion(
    allocator: std.mem.Allocator,
    region: []const ir.Instruction,
    drop_local: ir.LocalId,
) error{OutOfMemory}!?usize {
    var closure: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
    defer closure.deinit(allocator);
    try closure.put(allocator, drop_local, {});

    // Grow the alias closure to a fixed point, walking top-level AND nested
    // instructions each iteration so aliases created inside arms are seen.
    var changed = true;
    while (changed) {
        changed = false;
        for (region) |*instr| {
            try growAliasClosureThroughInstruction(allocator, instr, &closure, &changed);
        }
    }

    // Scan for the last top-level instruction whose use set — including the
    // use sets of every nested sub-stream it hosts — intersects the closure.
    var last_use: ?usize = null;
    for (region, 0..) |*instr, idx| {
        if (try instructionOrChildrenUseClosure(allocator, instr, &closure)) {
            last_use = idx;
        }
    }
    return last_use;
}

const StreamRebuilder = struct {
    allocator: std.mem.Allocator,
    ownership: *const arc_liveness.ArcOwnership,

    /// Monotonically increasing instruction-id counter shared across
    /// the entire walk so the IDs assigned here line up exactly with
    /// the IDs the analyzer assigned in `flattenInstructions`.
    next_id: arc_liveness.InstructionId,

    /// Process one instruction stream. Returns `null` when no
    /// rewriting was needed (caller keeps the original slice) and a
    /// freshly-allocated slice when at least one terminator inside
    /// (or inside a nested sub-stream of) the stream required drop
    /// insertion or sub-stream rebuilding.
    fn rebuildStream(
        self: *StreamRebuilder,
        stream: []const ir.Instruction,
    ) error{OutOfMemory}!?[]const ir.Instruction {
        // Walk forward, mirroring `flattenInstructions`: assign
        // each instruction its `InstructionId` BEFORE recursing into
        // its children, so that the ID numbering matches the
        // analyzer's exactly.
        //
        // Two-pass strategy:
        //   1. First pass: assign IDs, recursively rebuild children,
        //      record the per-instruction outcome (id, possibly a
        //      rebuilt copy of the instruction with updated children,
        //      and the slice of `release` IR instructions to inject
        //      before this instruction if it is a ret-equivalent
        //      terminator with a non-empty live-before-ret entry).
        //   2. Second pass: if any outcome demands a rewrite,
        //      allocate a new instruction slice and stitch it
        //      together. Otherwise return `null`.
        //
        // The "rebuilt" Instruction copy is by-value — Zap's IR
        // instructions are tagged unions of small payload structs.
        // Reassigning the nested-stream slice fields is a small
        // memcpy and does not require pointer chasing.

        var outcomes: std.ArrayListUnmanaged(InstructionOutcome) = .empty;
        defer outcomes.deinit(self.allocator);
        try outcomes.ensureTotalCapacity(self.allocator, stream.len);

        var any_change = false;

        for (stream) |*instr| {
            const my_id = self.next_id;
            self.next_id += 1;

            const child_result = try self.rebuildChildren(instr, my_id);
            const drops = try self.releasesOf(switch (instr.*) {
                .case_break => self.ownership.owned_at_case_break.get(my_id),
                else => self.ownership.owned_at_ret.get(my_id),
            });
            const retains = try self.retainsForTerminator(instr);

            const drops_after = try self.releasesOf(self.ownership.wholes_done_after.get(my_id));
            const is_needless = self.ownership.handed_over.contains(my_id);

            const outcome: InstructionOutcome = .{
                .original_ptr = instr,
                .rebuilt_instruction = child_result.rebuilt,
                .drops_before = drops,
                .retains_before = retains,
                .drops_after = drops_after,
                .is_needless = is_needless,
            };
            try outcomes.append(self.allocator, outcome);

            if (child_result.rebuilt != null or drops.len != 0 or retains.len != 0 or drops_after.len != 0 or is_needless) {
                any_change = true;
            }
        }

        if (!any_change) return null;

        // Compute final size and allocate.
        var total: usize = 0;
        for (outcomes.items) |outcome| {
            total += outcome.drops_before.len + outcome.retains_before.len + outcome.drops_after.len;
            if (!outcome.is_needless) total += 1;
        }

        const new_slice = try self.allocator.alloc(ir.Instruction, total);
        var write_index: usize = 0;
        for (outcomes.items) |outcome| {
            // Order is load-bearing: releases of dying locals come
            // first, then the retain that bumps the returned value's
            // refcount, then the terminator itself. The releases
            // observe the un-retained refcount, so the retain
            // happening AFTER cannot accidentally rescue a local that
            // a preceding release brought down. The retain happens
            // before the terminator so the +1 is observable when the
            // caller reads its return slot.
            for (outcome.drops_before) |drop| {
                new_slice[write_index] = drop;
                write_index += 1;
            }
            for (outcome.retains_before) |retain_instr| {
                new_slice[write_index] = retain_instr;
                write_index += 1;
            }
            if (!outcome.is_needless) {
                new_slice[write_index] = outcome.rebuilt_instruction orelse outcome.original_ptr.*;
                write_index += 1;
            }
            for (outcome.drops_after) |drop| {
                new_slice[write_index] = drop;
                write_index += 1;
            }
        }
        std.debug.assert(write_index == total);

        return new_slice;
    }

    /// Result of a recursive walk into one instruction's children.
    /// `rebuilt` is non-null whenever any child stream was rewritten,
    /// in which case it carries a copy of the parent instruction
    /// with its sub-stream slice fields pointed at the rebuilt slices.
    const ChildResult = struct {
        rebuilt: ?ir.Instruction,
    };

    fn rebuildChildren(
        self: *StreamRebuilder,
        instr: *const ir.Instruction,
        parent_id: arc_liveness.InstructionId,
    ) error{OutOfMemory}!ChildResult {
        switch (instr.*) {
            // switch_return additionally appends a per-arm `arm_retain`
            // and implicit-return drops — it remains explicit below.
            // The arms of every other control-flow shape are rebuilt
            // through the canonical `ir.mapChildStreams` transformer
            // (which now rebuilds `union_switch.else_instrs`
            // too, in lock-step with the analyzer's numbering) and get
            // the releases of the ways that go on behind the branch. An
            // `optional_dispatch` branch's or `union_switch_return`
            // case's owned payload is an ordinary parameter local
            // released at the branch's own exits.
            .if_expr,
            .case_block,
            .switch_literal,
            .union_switch,
            .try_call_named,
            .guard_block,
            .optional_dispatch,
            .union_switch_return,
            => {
                var arms = ArmRebuilder{ .rebuilder = self, .branch_id = parent_id };
                return .{ .rebuilt = try ir.mapChildStreams(self.allocator, instr, &arms, ArmRebuilder.rebuild) };
            },
            .switch_return => |sr| {
                var any_case_changed = false;
                var new_cases: ?[]ir.ReturnCase = null;
                for (sr.cases, 0..) |case, idx| {
                    const new_body_opt = try self.rebuildStream(case.body_instrs);
                    const arm_retain = self.retainForReturnValue(case.return_value);
                    const arm_drops = try self.releasesOf(self.ownership.owned_at_arm_end.get(arc_liveness.ArcOwnership.armEndKey(parent_id, @intCast(idx))));
                    if (new_body_opt == null and arm_retain == null and arm_drops.len == 0) continue;
                    if (new_cases == null) {
                        const buf = try self.allocator.alloc(ir.ReturnCase, sr.cases.len);
                        for (sr.cases, 0..) |orig, j| buf[j] = orig;
                        new_cases = buf;
                    }
                    const base_body: []const ir.Instruction = new_body_opt orelse case.body_instrs;
                    const final_body = try self.appendImplicitReturnOps(base_body, arm_retain, arm_drops);
                    var case_copy = case;
                    case_copy.body_instrs = final_body;
                    new_cases.?[idx] = case_copy;
                    any_case_changed = true;
                }
                const new_default = try self.rebuildStream(sr.default_instrs);
                const default_retain = self.retainForReturnValue(sr.default_result);
                const default_drops = try self.releasesOf(self.ownership.owned_at_arm_end.get(arc_liveness.ArcOwnership.armEndKey(parent_id, @intCast(sr.cases.len))));
                if (!any_case_changed and
                    new_default == null and
                    default_retain == null and
                    default_drops.len == 0)
                {
                    return .{ .rebuilt = null };
                }
                var copy = sr;
                if (new_cases) |cases| copy.cases = cases;
                const default_base: []const ir.Instruction = new_default orelse sr.default_instrs;
                copy.default_instrs = try self.appendImplicitReturnOps(
                    default_base,
                    default_retain,
                    default_drops,
                );
                return .{ .rebuilt = ir.Instruction{ .switch_return = copy } };
            },
            else => return .{ .rebuilt = null },
        }
    }

    /// Rebuilds the arms of one branch, in the order of `ir.mapChildStreams`,
    /// and adds what each one releases where it reaches its end.
    const ArmRebuilder = struct {
        rebuilder: *StreamRebuilder,
        branch_id: arc_liveness.InstructionId,
        child_index: u32 = 0,

        fn rebuild(self: *ArmRebuilder, child: ir.ChildStream) error{OutOfMemory}!?[]const ir.Instruction {
            const rebuilder = self.rebuilder;
            const key = arc_liveness.ArcOwnership.armEndKey(self.branch_id, self.child_index);
            self.child_index += 1;
            const rebuilt = try rebuilder.rebuildStream(child.stream);
            const drops = try rebuilder.releasesOf(rebuilder.ownership.owned_at_arm_end.get(key));
            if (drops.len == 0) return rebuilt;
            return try std.mem.concat(rebuilder.allocator, ir.Instruction, &.{ rebuilt orelse child.stream, drops });
        }
    };

    /// The releases of what is left over at one place.
    fn releasesOf(self: *StreamRebuilder, left_over: ?arc_liveness.ArcLocalSet) error{OutOfMemory}![]ir.Instruction {
        const locals = left_over orelse return &.{};
        const releases = try self.allocator.alloc(ir.Instruction, locals.count());
        var iterator = locals.keyIterator();
        for (releases) |*release| release.* = .{ .release = .{ .value = iterator.next().?.* } };
        return releases;
    }

    /// The retain of the value that `instr` returns, if it is a borrow.
    fn retainsForTerminator(self: *StreamRebuilder, instr: *const ir.Instruction) error{OutOfMemory}![]ir.Instruction {
        const retain = self.retainForReturnValue(switch (instr.*) {
            .ret => |ret| ret.value,
            .cond_return => |cond_return| cond_return.value,
            else => null,
        }) orelse return &.{};
        const retains = try self.allocator.alloc(ir.Instruction, 1);
        retains[0] = retain;
        return retains;
    }

    /// The caller owns what it gets. A returned borrow has no reference to
    /// give to it, so it is retained first.
    fn retainForReturnValue(self: *const StreamRebuilder, return_value: ?ir.LocalId) ?ir.Instruction {
        const local = return_value orelse return null;
        if (!self.ownership.arc_managed_locals.contains(local)) return null;
        if (self.ownership.return_source_locals.contains(local)) return null;
        return .{ .retain = .{ .value = local } };
    }

    fn appendImplicitReturnOps(
        self: *StreamRebuilder,
        base: []const ir.Instruction,
        retain_instr: ?ir.Instruction,
        drops: []const ir.Instruction,
    ) error{OutOfMemory}![]const ir.Instruction {
        const retain_count: usize = if (retain_instr == null) 0 else 1;
        if (retain_count == 0 and drops.len == 0) return base;

        const buf = try self.allocator.alloc(ir.Instruction, base.len + retain_count + drops.len);
        for (base, 0..) |item, idx| buf[idx] = item;

        var write_index = base.len;
        // A multi-arm return's value is materialized by the parent
        // switch_return, not by a real `.ret` instruction in the arm.
        // Promote that arm value before releasing incoming owners so
        // an alias return such as `case 0 -> acc` cannot be freed
        // before the return-slot retain observes it.
        if (retain_instr) |instr| {
            buf[write_index] = instr;
            write_index += 1;
        }
        for (drops) |drop| {
            buf[write_index] = drop;
            write_index += 1;
        }
        std.debug.assert(write_index == buf.len);
        return buf;
    }
};

const InstructionOutcome = struct {
    original_ptr: *const ir.Instruction,
    rebuilt_instruction: ?ir.Instruction,
    drops_before: []ir.Instruction,
    retains_before: []ir.Instruction,
    drops_after: []ir.Instruction,
    /// A retain that is left out.
    is_needless: bool,
};

// ============================================================
// Phase 1.2.5.d: rewrite protocol-box releases
// ============================================================

/// Walk every `release` AND `retain` instruction in the function and
/// flip its `kind` to `.protocol_box_drop` / `.protocol_box_retain`
/// (with the correct `protocol_name`) when the target local is a known
/// protocol existential — that is, when `function.protocol_box_locals`
/// carries an entry for the instruction's value local.
///
/// Retain and release are symmetric here: a `ProtocolBox` is a 16-byte
/// fat-pointer value with no inline `ArcHeader`, so BOTH the generic
/// `retainAny(box)` and `releaseAny(box)` dispatchers mishandle it (the
/// former `@compileError`s — it only accepts single-item pointers — and
/// the latter would mis-interpret the box's `data_ptr` as a header).
/// Both must instead route through the per-protocol synthetic
/// `<Protocol>VTable.retain(box)` / `.drop(box)` helpers, which recover
/// the typed inner pointer via the vtable and run the standard ARC
/// retain/deep-release on it.
///
/// Why this pass is necessary: `insertScopeExitDrops` emits raw
/// `.release` instructions for every ARC-managed local at every
/// ret-equivalent terminator. The IR-level Release kind defaults to
/// `.release`, which lowers in the ZIR backend to a
/// `runtime.ArcRuntime.releaseAny(allocator, value)` call. That
/// dispatcher expects the local to be a slab-managed cell with an
/// inline ArcHeader — but a `ProtocolBox` is a 16-byte fat-pointer
/// value with no header. Routing the release through `releaseAny`
/// would mis-interpret the box's `data_ptr` field as a header and
/// either crash or silently double-free.
///
/// The correct lowering for a protocol-box release is
/// `@import("<Protocol>VTable").drop(box)`, which casts the box's
/// vtable slot to the protocol's typed vtable, invokes the
/// synthetic `__drop__` slot, and lets the per-impl adapter
/// recover the typed inner pointer to feed
/// `releaseProtocolBoxInner` — the existing ARC deep-walk +
/// slab-return path scoped to the concrete inner type.
///
/// Running this rewrite as a SEPARATE pass after
/// `insertScopeExitDrops` keeps the drop-insertion pass type-blind
/// and policy-agnostic; the box-specific routing belongs to the
/// consumption-site lowering surface (Phase 1.2.5.d) rather than
/// the analysis-driven drop scheduler.
///
/// `allocator` is the pipeline allocator used by the surrounding ARC
/// transformation passes. The binding-target pre-scan and explicit traversal
/// stacks use temporary allocations whose failures must propagate because
/// retain classification and full nested-stream coverage depend on them.
///
/// Idempotent: re-running the pass against an already-rewritten
/// function is a no-op because the second iteration's
/// `kind != .release` skip-check fires.
pub fn rewriteProtocolBoxReleases(
    allocator: std.mem.Allocator,
    function: *ir.Function,
) std.mem.Allocator.Error!void {
    if (function.protocol_box_locals.count() == 0) return;

    // FCC Phase 2 clone-on-share: to decide whether a PERSISTENT box retain
    // is a genuine new-owner SHARE (needs `.protocol_box_share` — a clone
    // under no-REFCOUNT_V1) or a transient borrow (`.protocol_box_retain` —
    // a plain refcount bump, balanced by its paired post-call release), the
    // rewrite needs whole-function visibility: a genuine new owner is a box
    // value that is bound to a NAMED local (it appears as a `local_set.value`,
    // e.g. `also = add5` lowers to `copy_value %4 <- %0; retain %4; local_set
    // %1 <- %4`), whereas a transient dispatch/call receiver is consumed
    // in-place and never re-bound. Collect the set of box locals that flow
    // into a `local_set` once, up front, then consult it per retain.
    var binding_targets: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
    defer binding_targets.deinit(allocator);
    try collectBoundLocals(allocator, function, &binding_targets);

    // The binding-target set alone under-approximates the genuine new
    // owners. A box value is ALSO a genuine second owner when it is
    // MOVE-consumed rather than re-bound: copied out of an owned aggregate
    // (e.g. the `{:cont, value, next_state}` tuple returned by
    // `Enumerable.next`) and then MOVED into a consuming callee (a `.move`
    // call argument such as `Enum`'s internal `dispose_and_return`, or a
    // receiver-consuming `unique self` dispatch), while the aggregate slot it
    // was copied from is ALSO dropped at scope exit. The move-consumer frees
    // the inner and the slot's scope-exit `.protocol_box_drop` frees it too,
    // so under a clone-on-share manager the retain must CLONE
    // (`.protocol_box_share`) — exactly as a non-boxed `.persistent` retain
    // already does via `shareAnyPersistent`. Without this, such a retain was
    // downgraded to a no-op `.protocol_box_retain`, the "second owner" aliased
    // the source's inner, and both frees reclaimed the SAME cell (a
    // double-free under `Memory.Tracking`; slab corruption under refcount ARC
    // that surfaces as a later allocation crash when a second instantiation of
    // the parametric adapter is boxed). A value that is only BORROWED (a
    // `.share`/`.borrow` dispatch/call receiver, e.g. a boxed `Callable`
    // closure that is called but not consumed) is NEITHER move-consumed NOR a
    // binding target, so it correctly stays a transient `.protocol_box_retain`
    // — cloning it there would leak.
    //
    // Whatever else takes a copy of the box over does the same: a tuple, a
    // struct, a list, a union, another box, and the caller or the branch that a
    // function or an arm hands it to.
    var taken_over: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
    defer taken_over.deinit(allocator);
    try collectTakenOverLocals(allocator, function, &taken_over);

    for (function.body) |*block_const| {
        const block: *ir.Block = @constCast(block_const);
        try rewriteProtocolBoxReleasesInStream(allocator, function, @constCast(block.instructions), &binding_targets, &taken_over);
    }
}

/// Collect every local that appears as the `value` operand of a `local_set`
/// or was taken out of a tuple, a union or a value that may be nil, anywhere in
/// the function body (walking nested control-flow streams). Used by
/// `rewriteProtocolBoxReleases` to recognise a box value that becomes a named
/// binding, or that what it was taken out of releases as well (a genuine new
/// owner), versus a transient borrow consumed in place.
fn collectBoundLocals(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    out: *std.AutoHashMapUnmanaged(ir.LocalId, void),
) std.mem.Allocator.Error!void {
    const Ctx = struct {
        allocator: std.mem.Allocator,
        out: *std.AutoHashMapUnmanaged(ir.LocalId, void),
        err: ?std.mem.Allocator.Error = null,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            switch (instr.*) {
                .local_set => |local_set| self.add(local_set.value),
                .index_get => |index_get| self.add(index_get.dest),
                .variant_payload_get => |payload_get| self.add(payload_get.dest),
                .optional_unwrap => |unwrap| self.add(unwrap.dest),
                .union_switch => |union_switch| for (union_switch.cases) |case| {
                    for (case.field_bindings) |binding| self.add(binding.local_index);
                },
                else => {},
            }
        }

        fn add(self: *@This(), bound: ir.LocalId) void {
            if (self.err != null) return;
            self.out.put(self.allocator, bound, {}) catch |err| {
                self.err = err;
            };
        }
    };

    var ctx = Ctx{ .allocator = allocator, .out = out };
    try ir.forEachInstruction(allocator, function, &ctx, Ctx.visit);
    if (ctx.err) |err| return err;
}

/// Collect every local that something takes over, anywhere in the function body
/// (walking nested control-flow streams): the `source` of a `move_value`, a
/// `.move` argument of any call/dispatch, a receiver-consuming protocol
/// dispatch's receiver, what goes into a tuple, a struct, a list, a union or
/// another box, and what leaves the function or an arm of a branch. Used by
/// `rewriteProtocolBoxReleases` to recognise a `.persistent` box retain whose
/// value is a genuine SECOND OWNER because whoever took it over frees its
/// inner — the complement of `collectBoundLocals` (a value bound to a named
/// local). A box value that is only BORROWED (a `.share`/`.borrow` receiver)
/// is neither and stays a transient `.protocol_box_retain`.
fn collectTakenOverLocals(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    out: *std.AutoHashMapUnmanaged(ir.LocalId, void),
) std.mem.Allocator.Error!void {
    const Ctx = struct {
        allocator: std.mem.Allocator,
        out: *std.AutoHashMapUnmanaged(ir.LocalId, void),
        err: ?std.mem.Allocator.Error = null,

        fn record(self: *@This(), local: ir.LocalId) void {
            self.out.put(self.allocator, local, {}) catch |err| {
                self.err = err;
            };
        }

        fn recordMoveArgs(self: *@This(), args: []const ir.LocalId, modes: []const ir.ValueMode) void {
            for (args, 0..) |arg, index| {
                if (index < modes.len and modes[index] == .move) self.record(arg);
            }
        }

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (self.err != null) return;
            switch (instr.*) {
                .move_value => |mv| self.record(mv.source),
                .call_direct => |c| self.recordMoveArgs(c.args, c.arg_modes),
                .call_named => |c| self.recordMoveArgs(c.args, c.arg_modes),
                .call_closure => |c| self.recordMoveArgs(c.args, c.arg_modes),
                .call_dispatch => |c| self.recordMoveArgs(c.args, c.arg_modes),
                .call_builtin => |c| self.recordMoveArgs(c.args, c.arg_modes),
                .protocol_dispatch => |pd| {
                    self.recordMoveArgs(pd.args, pd.arg_modes);
                    if (pd.receiver_consuming) self.record(pd.receiver);
                },
                .tuple_init => |init| for (init.elements) |element| self.record(element),
                .list_init => |init| for (init.elements) |element| self.record(element),
                .list_cons => |cons| {
                    self.record(cons.head);
                    self.record(cons.tail);
                },
                .struct_init => |init| for (init.fields) |field| self.record(field.value),
                .union_init => |init| self.record(init.value),
                .box_as_protocol => |box| self.record(box.value),
                .ret => |ret| if (ret.value) |value| self.record(value),
                .cond_return => |ret| if (ret.value) |value| self.record(value),
                .case_break => |leave| if (leave.value) |value| self.record(value),
                .if_expr => |branch| {
                    if (branch.then_result) |result| self.record(result);
                    if (branch.else_result) |result| self.record(result);
                },
                .switch_literal => |branch| {
                    for (branch.cases) |case| if (case.result) |result| self.record(result);
                    if (branch.default_result) |result| self.record(result);
                },
                .case_block => |branch| {
                    for (branch.arms) |arm| if (arm.result) |result| self.record(result);
                    if (branch.default_result) |result| self.record(result);
                },
                .switch_return => |branch| {
                    for (branch.cases) |case| if (case.return_value) |result| self.record(result);
                    if (branch.default_result) |result| self.record(result);
                },
                .union_switch => |branch| if (branch.else_result) |result| self.record(result),
                .try_call_named => |c| {
                    self.recordMoveArgs(c.args, c.arg_modes);
                    if (c.handler_result) |result| self.record(result);
                    if (c.success_result) |result| self.record(result);
                },
                else => {},
            }
        }
    };

    var ctx = Ctx{ .allocator = allocator, .out = out };
    try ir.forEachInstruction(allocator, function, &ctx, Ctx.visit);
    if (ctx.err) |err| return err;
}

fn rewriteProtocolBoxReleasesInStream(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
    stream: []ir.Instruction,
    binding_targets: *const std.AutoHashMapUnmanaged(ir.LocalId, void),
    taken_over: *const std.AutoHashMapUnmanaged(ir.LocalId, void),
) std.mem.Allocator.Error!void {
    const Ctx = struct {
        function: *const ir.Function,
        binding_targets: *const std.AutoHashMapUnmanaged(ir.LocalId, void),
        taken_over: *const std.AutoHashMapUnmanaged(ir.LocalId, void),

        fn visit(self: *@This(), instr: *const ir.Instruction) error{OutOfMemory}!ExplicitWalkControl {
            const instr_ptr: *ir.Instruction = @constCast(instr);
            switch (instr_ptr.*) {
                .release => |rel| {
                    if (rel.kind == .release) {
                        if (self.function.protocol_box_locals.get(rel.value)) |protocol_name| {
                            instr_ptr.* = .{ .release = .{
                                .value = rel.value,
                                .kind = .protocol_box_drop,
                                .protocol_name = protocol_name,
                            } };
                        }
                    }
                },
                // Symmetric to the release rewrite: a `.retain` of a known
                // protocol-box local must route through the synthetic
                // `<Protocol>VTable.{retain,share}(box)` helpers, not the
                // generic `retainAny`/`retainAnyPersistent` dispatchers (both
                // `@compileError` on a 16-byte `ProtocolBox` value — they
                // accept only single-item pointers).
                //
                // FCC Phase 2 distinguishes the two retain PURPOSES that the
                // generic ARC pipeline records on the box local, because under
                // a no-REFCOUNT_V1 manager they need different handling:
                //   * `.normal` — a TRANSIENT borrow (call-argument share)
                //     balanced by a matching post-call `.release`. Flip to
                //     `.protocol_box_retain` (a real refcount bump under a
                //     refcount manager; a no-op under no-REFCOUNT_V1, where the
                //     paired release is also elided). NO clone.
                //   * `.persistent` — a genuine SECOND OWNER with its own
                //     scope-exit `.protocol_box_drop` (a binding alias `g = f`,
                //     a box stashed into a struct field). Flip to
                //     `.protocol_box_share`, which under no-REFCOUNT_V1 CLONES
                //     the inner and rebinds the new owner so each owner frees
                //     its own inner exactly once (no double-free under
                //     `Memory.Tracking`). Cloning a transient borrow instead
                //     would leak (its drop is the borrow site's, not a
                //     scope-exit owner drop).
                // Already-rewritten box retains are left alone (idempotent
                // re-run guard).
                .retain => |ret| {
                    // Already-rewritten box retains are left alone (idempotent
                    // re-run guard); a non-box retain is left alone too.
                    if (ret.kind != .protocol_box_retain and ret.kind != .protocol_box_share) {
                        if (self.function.protocol_box_locals.get(ret.value)) |protocol_name| {
                            // A `.persistent` box retain becomes a genuine
                            // new-owner SHARE (clone under no-REFCOUNT_V1) when
                            // its value is a real second owner: either bound to
                            // a named local (a `local_set.value`, e.g.
                            // `also = add5`) OR taken over — moved into a
                            // consuming callee / receiver-consuming dispatch
                            // while the aggregate slot it was copied from is
                            // also dropped (e.g. `next_state` copied out of the
                            // `{:cont, ...}` tuple and moved into `Enum`'s
                            // `dispose_and_return`), put into another value, or
                            // handed out of an arm or the function while the
                            // name it was copied from is dropped there. All of
                            // them reach a genuine second
                            // free, so under a clone-on-share manager the retain
                            // must CLONE — mirroring the non-boxed `.persistent`
                            // path (`shareAnyPersistent`). A `.persistent`
                            // retain on a box that is neither (a transient
                            // borrowed dispatch/call receiver consumed in place,
                            // its scope-exit drop suppressed) stays a plain
                            // `.protocol_box_retain`; cloning it would leak.
                            const box_kind: ir.RetainKind = switch (ret.kind) {
                                .persistent => if (self.binding_targets.contains(ret.value) or
                                    self.taken_over.contains(ret.value))
                                    .protocol_box_share
                                else
                                    .protocol_box_retain,
                                .normal => .protocol_box_retain,
                                .protocol_box_retain, .protocol_box_share => unreachable,
                            };
                            instr_ptr.* = .{ .retain = .{
                                .value = ret.value,
                                .kind = box_kind,
                                .protocol_name = protocol_name,
                            } };
                        }
                    }
                },
                else => {},
            }
            return .keep_walking;
        }
    };

    var walker = ExplicitInstructionWalker.init(allocator);
    defer walker.deinit();
    var ctx = Ctx{ .function = function, .binding_targets = binding_targets, .taken_over = taken_over };
    _ = try walker.walkStream(stream, &ctx, Ctx.visit);
}

// ============================================================
// Tests
// ============================================================

const Parser = @import("parser.zig").Parser;
const Collector = @import("collector.zig").Collector;
const types_mod = @import("types.zig");
const hir_mod = @import("hir.zig");
const HirBuilder = hir_mod.HirBuilder;

/// End-to-end test fixture. Mirrors the `TestSuite` in arc_liveness.zig
/// to keep test assembly compact: parses Zap source, runs the type
/// checker, lowers to HIR, lowers to IR, and exposes lookups.
const DropTestSuite = struct {
    arena: *std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    parser: *Parser,
    collector: *Collector,
    checker: *types_mod.TypeChecker,
    hir: *HirBuilder,
    hir_program: hir_mod.Program,
    ir_builder: *ir.IrBuilder,
    ir_program: ir.Program,

    fn init(allocator: std.mem.Allocator, source: []const u8) !DropTestSuite {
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

    fn deinit(self: *DropTestSuite) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
    }

    fn findFunctionByName(self: *const DropTestSuite, name: []const u8) ?*ir.Function {
        for (self.ir_program.functions, 0..) |_, i| {
            const func: *ir.Function = @constCast(&self.ir_program.functions[i]);
            if (std.mem.indexOf(u8, func.name, name) != null) return func;
        }
        return null;
    }

    fn typeStore(self: *const DropTestSuite) *const types_mod.TypeStore {
        return self.checker.store;
    }

    /// Allocator used for new IR slices in the pass — must outlive
    /// the IR program. The arena owns everything; using its allocator
    /// keeps the lifetimes uniform with the original IR.
    fn irAllocator(self: *const DropTestSuite) std.mem.Allocator {
        return self.arena.allocator();
    }
};

const DeepGuardChain = struct {
    root: []ir.Instruction,
    leaf: []ir.Instruction,
};

fn buildDeepGuardChain(
    allocator: std.mem.Allocator,
    depth: usize,
    leaf_len: usize,
) error{OutOfMemory}!DeepGuardChain {
    const leaf = try allocator.alloc(ir.Instruction, leaf_len);
    var current = leaf;

    var remaining = depth;
    while (remaining > 0) : (remaining -= 1) {
        const wrapper = try allocator.alloc(ir.Instruction, 1);
        wrapper[0] = .{ .guard_block = .{
            .condition = 0,
            .body = current,
        } };
        current = wrapper;
    }

    return .{ .root = current, .leaf = leaf };
}

/// Count every `release` instruction across the function (including
/// nested streams). Useful for before/after assertions.
fn countReleases(function: *const ir.Function) !usize {
    const Counter = struct {
        count: *usize,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (instr.* == .release) self.count.* += 1;
        }
    };
    var count: usize = 0;
    var counter = Counter{ .count = &count };
    try ir.forEachInstruction(std.testing.allocator, function, &counter, Counter.visit);
    return count;
}

/// Collect every `release` instruction's value local, across nested
/// streams. Used to verify which locals had drops inserted.
fn collectReleaseLocals(
    allocator: std.mem.Allocator,
    function: *const ir.Function,
) !std.AutoHashMapUnmanaged(ir.LocalId, void) {
    var result: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty;
    const Walker = struct {
        result: *std.AutoHashMapUnmanaged(ir.LocalId, void),
        allocator: std.mem.Allocator,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (instr.* == .release) {
                self.result.put(self.allocator, instr.release.value, {}) catch {};
            }
        }
    };
    var walker = Walker{ .result = &result, .allocator = allocator };
    try ir.forEachInstruction(allocator, function, &walker, Walker.visit);
    return result;
}

test "rewriteProtocolBoxReleases rewrites protocol-box retain and release kinds" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const stream = try arena.alloc(ir.Instruction, 5);
    stream[0] = .{ .retain = .{ .value = 0, .kind = .persistent } };
    stream[1] = .{ .local_set = .{ .dest = 3, .value = 0 } };
    stream[2] = .{ .retain = .{ .value = 1, .kind = .persistent } };
    stream[3] = .{ .retain = .{ .value = 2, .kind = .normal } };
    stream[4] = .{ .release = .{ .value = 0 } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    var function = ir.Function{
        .id = 0,
        .name = "protocol_rewrite",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 4,
    };
    try function.protocol_box_locals.put(arena, 0, "Callable");
    try function.protocol_box_locals.put(arena, 1, "Callable");
    try function.protocol_box_locals.put(arena, 2, "Callable");

    try rewriteProtocolBoxReleases(arena, &function);

    try std.testing.expectEqual(ir.RetainKind.protocol_box_share, stream[0].retain.kind);
    try std.testing.expectEqualStrings("Callable", stream[0].retain.protocol_name orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(ir.RetainKind.protocol_box_retain, stream[2].retain.kind);
    try std.testing.expectEqualStrings("Callable", stream[2].retain.protocol_name orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(ir.RetainKind.protocol_box_retain, stream[3].retain.kind);
    try std.testing.expectEqualStrings("Callable", stream[3].retain.protocol_name orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(ir.ReleaseKind.protocol_box_drop, stream[4].release.kind);
    try std.testing.expectEqualStrings("Callable", stream[4].release.protocol_name orelse return error.TestUnexpectedResult);
}

test "rewriteProtocolBoxReleases: whatever takes the copy of a box over is a second owner" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Each of these keeps what is in the box after the first owner has dropped
    // it, or hands it to somebody who does.
    const keeps = try arena.dupe(ir.LocalId, &.{0});
    const fields = try arena.dupe(ir.StructFieldInit, &.{.{ .name = "box", .value = 0 }});
    for ([_]ir.Instruction{
        .{ .tuple_init = .{ .dest = 1, .elements = keeps } },
        .{ .list_init = .{ .dest = 1, .elements = keeps } },
        .{ .list_cons = .{ .dest = 1, .head = 0, .tail = 2 } },
        .{ .struct_init = .{ .dest = 1, .type_name = "Crate", .fields = fields } },
        .{ .union_init = .{ .dest = 1, .union_type = "Cargo", .variant_name = "Load", .value = 0 } },
        .{ .box_as_protocol = .{ .dest = 1, .value = 0, .protocol_name = "Other", .target_type_name = "Box", .value_zig_type = .{ .protocol_box = "Callable" } } },
        .{ .ret = .{ .value = 0 } },
        .{ .case_break = .{ .value = 0 } },
    }) |keeper| {
        const stream = try arena.dupe(ir.Instruction, &.{ .{ .retain = .{ .value = 0, .kind = .persistent } }, keeper });
        const blocks = try arena.dupe(ir.Block, &.{.{ .label = 0, .instructions = stream }});
        var function = ir.Function{
            .id = 0,
            .name = "box_owner",
            .scope_id = 0,
            .arity = 0,
            .params = &.{},
            .return_type = .void,
            .body = blocks,
            .is_closure = false,
            .captures = &.{},
            .local_count = 3,
        };
        try function.protocol_box_locals.put(arena, 0, "Callable");

        try rewriteProtocolBoxReleases(arena, &function);

        std.testing.expectEqual(ir.RetainKind.protocol_box_share, stream[0].retain.kind) catch |err| {
            std.debug.print("in front of {t}\n", .{keeper});
            return err;
        };
    }
}

test "rewriteProtocolBoxReleases propagates binding-target map insertion OOM" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const stream = try arena.alloc(ir.Instruction, 3);
    stream[0] = .{ .retain = .{ .value = 0, .kind = .persistent } };
    stream[1] = .{ .local_set = .{ .dest = 1, .value = 0 } };
    stream[2] = .{ .release = .{ .value = 0 } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = stream };

    var function = ir.Function{
        .id = 0,
        .name = "protocol_rewrite_oom",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 2,
    };
    try function.protocol_box_locals.put(arena, 0, "Callable");

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        rewriteProtocolBoxReleases(failing_allocator.allocator(), &function),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);

    try std.testing.expectEqual(ir.RetainKind.persistent, stream[0].retain.kind);
    try std.testing.expect(stream[0].retain.protocol_name == null);
    try std.testing.expectEqual(ir.ReleaseKind.release, stream[2].release.kind);
    try std.testing.expect(stream[2].release.protocol_name == null);
}

test "rewriteProtocolBoxReleases walks deep nested child streams iteratively" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    const chain = try buildDeepGuardChain(arena, explicit_walk_inline_frame_capacity + 96, 3);
    chain.leaf[0] = .{ .retain = .{ .value = 0, .kind = .persistent } };
    chain.leaf[1] = .{ .local_set = .{ .dest = 1, .value = 0 } };
    chain.leaf[2] = .{ .release = .{ .value = 0 } };

    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = chain.root };

    var function = ir.Function{
        .id = 0,
        .name = "protocol_rewrite_deep",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .void,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 2,
    };
    try function.protocol_box_locals.put(arena, 0, "Callable");

    try rewriteProtocolBoxReleases(std.testing.allocator, &function);

    try std.testing.expectEqual(ir.RetainKind.protocol_box_share, chain.leaf[0].retain.kind);
    try std.testing.expectEqualStrings("Callable", chain.leaf[0].retain.protocol_name orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(ir.ReleaseKind.protocol_box_drop, chain.leaf[2].release.kind);
    try std.testing.expectEqualStrings("Callable", chain.leaf[2].release.protocol_name orelse return error.TestUnexpectedResult);
}

test "arc_drop_insertion: function with no ARC locals is unchanged" {
    // A function with no ARC-managed locals must produce zero
    // insertions. The block instruction slice header must be
    // unchanged (same pointer + length) to confirm the fast path
    // short-circuits cleanly.
    const source =
        \\pub struct Test {
        \\  pub fn run(x :: i64) -> i64 {
        \\    x + (1 :: i64)
        \\  }
        \\}
    ;
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try arc_liveness.computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        arc_liveness.defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    const releases_before = try countReleases(run_func);
    const original_first_block_ptr = run_func.body[0].instructions.ptr;
    const original_first_block_len = run_func.body[0].instructions.len;

    try insertScopeExitDrops(suite.irAllocator(), run_func, &ownership);

    try std.testing.expectEqual(releases_before, try countReleases(run_func));
    // The slice header is preserved exactly — fast path was taken.
    try std.testing.expectEqual(original_first_block_ptr, run_func.body[0].instructions.ptr);
    try std.testing.expectEqual(original_first_block_len, run_func.body[0].instructions.len);
}

/// Drop insertion, and the passes before it, on one function.
fn insertDropsInto(suite: *DropTestSuite, function: *ir.Function) !void {
    {
        var ownership = try arc_liveness.computeArcOwnership(std.testing.allocator, function, suite.typeStore(), arc_liveness.defaultArcManagedTypeId);
        defer ownership.deinit(std.testing.allocator);
        try @import("arc_ownership.zig").classifyAndNormalize(suite.irAllocator(), function, &ownership, suite.typeStore());
    }
    var ownership = try arc_liveness.computeArcOwnership(std.testing.allocator, function, suite.typeStore(), arc_liveness.defaultArcManagedTypeId);
    defer ownership.deinit(std.testing.allocator);
    try insertScopeExitDrops(suite.irAllocator(), function, &ownership);
}

test "arc_drop_insertion: a borrowed parameter is not released" {
    // The caller owns it, whether the function returns it or not.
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
        \\  pub fn run(b :: Bool, x :: Handle, y :: Handle) -> Handle {
        \\    case b {
        \\      true -> x
        \\      false -> y
        \\    }
        \\  }
        \\}
        ,
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn run(_h :: Handle) -> i64 { 1 }
        \\}
    }) |source| {
        var suite = try DropTestSuite.init(std.testing.allocator, source);
        defer suite.deinit();
        const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
        try insertDropsInto(&suite, run_func);
        try std.testing.expectEqual(@as(usize, 0), try countReleases(run_func));
    }
}

test "arc_drop_insertion: a tail call takes its arguments over" {
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn helper(h :: Handle) -> Handle { h }
        \\
        \\  pub fn loop(acc :: Handle, n :: i64) -> Handle {
        \\    case n <= (0 :: i64) {
        \\      true -> acc
        \\      false -> Test.loop(Test.helper(acc), n - (1 :: i64))
        \\    }
        \\  }
        \\}
    ;
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();
    const loop_func = suite.findFunctionByName("loop") orelse return error.MissingFunction;
    try insertDropsInto(&suite, loop_func);

    var released = try collectReleaseLocals(std.testing.allocator, loop_func);
    defer released.deinit(std.testing.allocator);
    const TailCalls = struct {
        released: *const std.AutoHashMapUnmanaged(ir.LocalId, void),
        count: usize = 0,
        released_arguments: usize = 0,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (instr.* != .tail_call) return;
            self.count += 1;
            for (instr.tail_call.args) |argument| {
                if (self.released.contains(argument)) self.released_arguments += 1;
            }
        }
    };
    var tail_calls = TailCalls{ .released = &released };
    try ir.forEachInstruction(std.testing.allocator, loop_func, &tail_calls, TailCalls.visit);
    try std.testing.expectEqual(@as(usize, 1), tail_calls.count);
    try std.testing.expectEqual(@as(usize, 0), tail_calls.released_arguments);
}

test "arc_drop_insertion: no way through a function has anything left over after it" {
    for ([_][]const u8{
        // Each way returns one value and releases the other.
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn fresh() -> Handle { "x" }
        \\
        \\  pub fn run(b :: Bool) -> Handle {
        \\    first = Test.fresh()
        \\    second = Test.fresh()
        \\    case b {
        \\      true -> first
        \\      false -> second
        \\    }
        \\  }
        \\}
        ,
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn fresh() -> Handle { "x" }
        \\
        \\  pub fn run(c :: i64) -> Handle {
        \\    first = Test.fresh()
        \\    second = Test.fresh()
        \\    case c {
        \\      0 -> first
        \\      1 -> Test.fresh()
        \\      _ -> second
        \\    }
        \\  }
        \\}
        ,
        // An arm makes a value and only looks at it.
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn fresh() -> Handle { "x" }
        \\  pub fn observe(_h :: Handle) -> i64 { 0 }
        \\
        \\  pub fn run(c :: i64) -> i64 {
        \\    seen = case c {
        \\      0 -> {
        \\        made = Test.fresh()
        \\        Test.observe(made)
        \\      }
        \\      _ -> c
        \\    }
        \\    seen + c
        \\  }
        \\}
        ,
        // A clause for each arm of an `optional_dispatch`.
        \\pub struct Test {
        \\  opaque Handle = String
        \\  pub struct Node { tag :: i64 }
        \\
        \\  pub fn fresh() -> Handle { "x" }
        \\  pub fn observe(_h :: Handle) -> i64 { 0 }
        \\
        \\  pub fn run(nil, h :: Handle) -> i64 { Test.observe(h) }
        \\  pub fn run(node :: Node, _h :: Handle) -> i64 {
        \\    made = Test.fresh()
        \\    Test.observe(made) + node.tag
        \\  }
        \\}
    }) |source| {
        var suite = try DropTestSuite.init(std.testing.allocator, source);
        defer suite.deinit();
        const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
        try insertDropsInto(&suite, run_func);
        try std.testing.expect(try countReleases(run_func) > 0);

        var ownership = try arc_liveness.computeArcOwnership(std.testing.allocator, run_func, suite.typeStore(), arc_liveness.defaultArcManagedTypeId);
        defer ownership.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_ret.count());
        try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_arm_end.count());
        try std.testing.expectEqual(@as(usize, 0), ownership.owned_at_case_break.count());
    }
}

// ============================================================
// Phase 6.2c — retain-on-ret discipline tests.
// ============================================================

/// Count every `retain` instruction across the function (including
/// nested streams).
fn countRetains(function: *const ir.Function) !usize {
    const Counter = struct {
        count: *usize,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (instr.* == .retain) self.count.* += 1;
        }
    };
    var count: usize = 0;
    var counter = Counter{ .count = &count };
    try ir.forEachInstruction(std.testing.allocator, function, &counter, Counter.visit);
    return count;
}

test "arc_drop_insertion: direct return of borrowed param INSERTS retain (Phase E.5 Gap 4)" {
    // Identity function: `pub fn id(h :: Handle) -> Handle { h }`.
    // The borrow owns no reference that could go to the caller. Drop
    // insertion must retain it, so that the caller receives an owner that
    // balances the release it does with every result.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn id(h :: Handle) -> Handle { h }
        \\}
    ;
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const id_func = suite.findFunctionByName("id") orelse return error.MissingFunction;
    var ownership = try arc_liveness.computeArcOwnership(
        std.testing.allocator,
        id_func,
        suite.typeStore(),
        arc_liveness.defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Phase E.5 Gap 4: the borrowed-param-returned local is NOT a
    // return source. The retain-on-ret discipline fires.
    try std.testing.expectEqual(@as(u32, 0), ownership.return_source_locals.count());

    const retains_before = try countRetains(id_func);
    try insertScopeExitDrops(suite.irAllocator(), id_func, &ownership);
    const retains_after = try countRetains(id_func);

    // Exactly one retain was added at the ret site to promote the
    // borrowed param to a fresh owner for the caller.
    try std.testing.expect(retains_after > retains_before);
}

test "arc_drop_insertion: returned owned call result is not dropped before ret" {
    // A call result already owns the +1 that the caller receives.
    // Drop insertion must not release that local immediately before
    // returning it, or the caller gets a dead cell.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn fresh() -> Handle { "x" }
        \\
        \\  pub fn make() -> Handle { Test.fresh() }
        \\}
    ;
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const make_func = suite.findFunctionByName("make") orelse return error.MissingFunction;
    var ownership = try arc_liveness.computeArcOwnership(
        std.testing.allocator,
        make_func,
        suite.typeStore(),
        arc_liveness.defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    var returned_local: ?ir.LocalId = null;
    const RetFinder = struct {
        returned_local: *?ir.LocalId,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            if (instr.* == .ret and instr.ret.value != null) {
                self.returned_local.* = instr.ret.value;
            }
        }
    };
    var ret_finder = RetFinder{ .returned_local = &returned_local };
    try ir.forEachInstruction(std.testing.allocator, make_func, &ret_finder, RetFinder.visit);
    const ret_local = returned_local orelse return error.MissingReturn;

    try insertScopeExitDrops(suite.irAllocator(), make_func, &ownership);

    var release_locals = try collectReleaseLocals(std.testing.allocator, make_func);
    defer release_locals.deinit(std.testing.allocator);
    try std.testing.expect(!release_locals.contains(ret_local));
}

/// A function that ends in a `switch_return` of two arms, whose bodies are
/// empty.
fn switchReturnFunction(
    arena: std.mem.Allocator,
    before: []const ir.Instruction,
    results: [2]ir.LocalId,
    param_conventions: []const ir.ParamConvention,
    local_ownership: []const ir.OwnershipClass,
) !ir.Function {
    const cases = try arena.alloc(ir.ReturnCase, 1);
    cases[0] = .{ .value = .{ .int = 0 }, .body_instrs = &.{}, .return_value = results[0] };
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = try std.mem.concat(arena, ir.Instruction, &.{ before, &.{.{ .switch_return = .{
        .scrutinee_param = 0,
        .cases = cases,
        .default_instrs = &.{},
        .default_result = results[1],
    } }} }) };
    return .{
        .id = 0,
        .name = "switch_return",
        .scope_id = 0,
        .arity = @intCast(param_conventions.len),
        .params = &.{},
        .return_type = .string,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = @intCast(local_ownership.len),
        .param_conventions = param_conventions,
        .local_ownership = try arena.dupe(ir.OwnershipClass, local_ownership),
        .result_convention = .owned,
    };
}

fn insertDropsAsAnalyzed(arena: std.mem.Allocator, function: *ir.Function) !void {
    var type_store: types_mod.TypeStore = undefined;
    var ownership = try arc_liveness.computeArcOwnership(std.testing.allocator, function, &type_store, arc_liveness.defaultArcManagedTypeId);
    defer ownership.deinit(std.testing.allocator);
    try insertScopeExitDrops(arena, function, &ownership);
}

test "arc_drop_insertion: an arm of a switch_return releases what it does not return" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();
    var function = try switchReturnFunction(arena, &.{
        .{ .const_string = .{ .dest = 0, .value = "first" } },
        .{ .const_string = .{ .dest = 1, .value = "second" } },
    }, .{ 0, 1 }, &.{}, &.{ .owned, .owned });

    try insertDropsAsAnalyzed(arena, &function);

    try std.testing.expectEqual(@as(usize, 3), function.body[0].instructions.len);
    const switch_return = function.body[0].instructions[2].switch_return;
    try std.testing.expectEqualDeep(@as([]const ir.Instruction, &.{.{ .release = .{ .value = 1 } }}), switch_return.cases[0].body_instrs);
    try std.testing.expectEqualDeep(@as([]const ir.Instruction, &.{.{ .release = .{ .value = 0 } }}), switch_return.default_instrs);
}

test "arc_drop_insertion: an arm of a switch_return retains the borrow it returns" {
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();
    var function = try switchReturnFunction(arena, &.{
        .{ .param_get = .{ .dest = 0, .index = 0 } },
        .{ .const_string = .{ .dest = 1, .value = "second" } },
    }, .{ 0, 1 }, &.{.borrowed}, &.{ .borrowed, .owned });

    try insertDropsAsAnalyzed(arena, &function);

    const switch_return = function.body[0].instructions[2].switch_return;
    try std.testing.expectEqualDeep(@as([]const ir.Instruction, &.{
        .{ .retain = .{ .value = 0 } },
        .{ .release = .{ .value = 1 } },
    }), switch_return.cases[0].body_instrs);
    try std.testing.expectEqual(@as(usize, 0), switch_return.default_instrs.len);
}

test "arc_drop_insertion: tail call gets no retain (no return value at IR site)" {
    // `tail_call` is a ret-equivalent terminator that has no return
    // value — the callee returns directly to the caller's caller.
    // Phase 6.2c must skip it (no retain).
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn helper(h :: Handle) -> Handle { h }
        \\
        \\  pub fn loop(acc :: Handle, n :: i64) -> Handle {
        \\    case n <= (0 :: i64) {
        \\      true -> acc
        \\      false -> Test.loop(Test.helper(acc), n - (1 :: i64))
        \\    }
        \\  }
        \\}
    ;
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const loop_func = suite.findFunctionByName("loop") orelse return error.MissingFunction;
    var ownership = try arc_liveness.computeArcOwnership(
        std.testing.allocator,
        loop_func,
        suite.typeStore(),
        arc_liveness.defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try insertScopeExitDrops(suite.irAllocator(), loop_func, &ownership);

    // Walk the function: for every `tail_call` site, verify there is
    // no `.retain` instruction immediately preceding it inside the
    // same stream. (We check by walking each block's stream; for
    // arms inside case_block we rely on the recursive forEach to
    // visit every instruction sequence and assert the no-retain-
    // before-tail-call invariant per stream.)
    const TailCallNoRetainChecker = struct {
        ok: *bool,
        previous_was_retain: bool,
        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            switch (instr.*) {
                .tail_call => {
                    if (self.previous_was_retain) self.ok.* = false;
                    self.previous_was_retain = false;
                },
                .retain => {
                    self.previous_was_retain = true;
                },
                else => {
                    self.previous_was_retain = false;
                },
            }
        }
    };
    var ok = true;
    var checker = TailCallNoRetainChecker{ .ok = &ok, .previous_was_retain = false };
    try ir.forEachInstruction(std.testing.allocator, loop_func, &checker, TailCallNoRetainChecker.visit);
    try std.testing.expect(ok);
}

test "arc_drop_insertion: the result of a branch goes to the caller without a retain" {
    // `case b { true -> x; false -> y }` returns the case_block's
    // `dest`, which owns what the arm handed to it.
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
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const pick_func = suite.findFunctionByName("pick") orelse return error.MissingFunction;
    var ownership = try arc_liveness.computeArcOwnership(
        std.testing.allocator,
        pick_func,
        suite.typeStore(),
        arc_liveness.defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try std.testing.expect(ownership.return_source_locals.count() >= 1);

    const retains_before = try countRetains(pick_func);
    try insertScopeExitDrops(suite.irAllocator(), pick_func, &ownership);
    const retains_after = try countRetains(pick_func);

    try std.testing.expectEqual(retains_before, retains_after);
}

test "Phase E.5 Gap 7: owned binding whose last use is share_value gets scope-exit release" {
    // Liveness sees `share_value{shared, source}` as an ordinary read,
    // so `source` is dead after it. But a share_value RETAINS rather
    // than CONSUMES: `source` still owns its reference at the ret and
    // must be released.
    //
    // We exercise this with a function whose body binds the result
    // of a Test.fresh() call (a Handle owner) and then passes it
    // into Test.consume_immediately() — the only use is the
    // share_value into the consume call. The binding (`h`) is dead
    // per liveness at ret yet must be released.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn fresh() -> Handle {
        \\    "fresh"
        \\  }
        \\
        \\  pub fn observe(h :: Handle) -> i64 { 0 }
        \\
        \\  pub fn run() -> i64 {
        \\    h = Test.fresh()
        \\    Test.observe(h)
        \\  }
        \\}
    ;
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const run_func = suite.findFunctionByName("run") orelse return error.MissingFunction;
    var ownership = try arc_liveness.computeArcOwnership(
        std.testing.allocator,
        run_func,
        suite.typeStore(),
        arc_liveness.defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    // Identify the call_named for `Test.fresh` — its dest is the
    // owned binding that must be released at scope exit.
    var fresh_dest: ?ir.LocalId = null;
    for (run_func.body) |block| {
        for (block.instructions) |instr| {
            switch (instr) {
                .call_named => |c| {
                    if (std.mem.indexOf(u8, c.name, "fresh") != null) {
                        fresh_dest = c.dest;
                    }
                },
                else => {},
            }
        }
    }
    try std.testing.expect(fresh_dest != null);

    // Phase E.5 precondition: arc_managed_locals contains the call
    // dest (Gap 5 ensures registration of binding-owned locals).
    try std.testing.expect(ownership.arc_managed_locals.contains(fresh_dest.?));

    const releases_before = try countReleases(run_func);
    try insertScopeExitDrops(suite.irAllocator(), run_func, &ownership);
    const releases_after = try countReleases(run_func);

    // Phase E.5 Gap 7: at least one new release was inserted, and
    // one of them targets the fresh-call dest.
    try std.testing.expect(releases_after > releases_before);

    var release_locals = try collectReleaseLocals(std.testing.allocator, run_func);
    defer release_locals.deinit(std.testing.allocator);
    // Phase E.9: arc_liveness's `applyOwnsEffect` for `local_set`
    // transfers ownership from source to dest when both are .owned
    // (the two LocalIds alias the same cell — counting them as
    // independent owners would overcount). The released local may
    // therefore be either the call-dest (`fresh_dest`) or the
    // binding-dest (`local_set`'s dest) downstream of the call.
    // Accept either as a valid scope-exit release target — both
    // free the same cell.
    var binding_dest: ?ir.LocalId = null;
    for (run_func.body) |block| {
        for (block.instructions) |instr| {
            switch (instr) {
                .local_set => |ls| {
                    if (ls.value == fresh_dest.?) binding_dest = ls.dest;
                },
                else => {},
            }
        }
    }
    const released_call_dest = release_locals.contains(fresh_dest.?);
    const released_binding = if (binding_dest) |bd| release_locals.contains(bd) else false;
    try std.testing.expect(released_call_dest or released_binding);
}

test "arc_drop_insertion: flat case_block releases branch temporaries before case_break" {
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

    var function = ir.Function{
        .id = 0,
        .name = "flat_case_drop_test",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .string,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = 5,
        .param_conventions = &.{},
        .local_ownership = local_ownership,
        .result_convention = .owned,
    };

    var dummy_type_store: types_mod.TypeStore = undefined;
    var ownership = try arc_liveness.computeArcOwnership(
        std.testing.allocator,
        &function,
        &dummy_type_store,
        arc_liveness.defaultArcManagedTypeId,
    );
    defer ownership.deinit(std.testing.allocator);

    try insertScopeExitDrops(arena, &function, &ownership);

    for (function.body[0].instructions) |instr| {
        if (instr == .release) {
            try std.testing.expect(instr.release.value != 2);
            try std.testing.expect(instr.release.value != 3);
            try std.testing.expect(instr.release.value != 4);
        }
    }

    const rewritten_case = function.body[0].instructions[0].case_block;
    const rewritten_guard_body = rewritten_case.pre_instrs[1].guard_block.body;
    var saw_branch_temp_release = false;
    for (rewritten_guard_body, 0..) |instr, idx| {
        if (idx + 1 >= rewritten_guard_body.len) continue;
        if (instr == .release and instr.release.value == 3 and
            rewritten_guard_body[idx + 1] == .case_break and
            rewritten_guard_body[idx + 1].case_break.value.? == 2)
        {
            saw_branch_temp_release = true;
        }
    }
    try std.testing.expect(saw_branch_temp_release);
}

/// A function without parameters that runs `instructions` and has gone through
/// drop insertion.
fn withDrops(arena: std.mem.Allocator, instructions: []const ir.Instruction, classes: []const ir.OwnershipClass) !ir.Function {
    const blocks = try arena.alloc(ir.Block, 1);
    blocks[0] = .{ .label = 0, .instructions = instructions };
    var function = ir.Function{
        .id = 0,
        .name = "with_drops",
        .scope_id = 0,
        .arity = 0,
        .params = &.{},
        .return_type = .string,
        .body = blocks,
        .is_closure = false,
        .captures = &.{},
        .local_count = @intCast(classes.len),
        .local_ownership = try arena.dupe(ir.OwnershipClass, classes),
        .result_convention = .owned,
    };
    try insertDropsAsAnalyzed(arena, &function);
    return function;
}

const take_out_first = [_]ir.Instruction{
    .{ .index_get = .{ .dest = 2, .object = 1, .index = 0 } },
    .{ .retain = .{ .value = 2, .kind = .persistent } },
};

test "arc_drop_insertion: a tuple is released behind the last time it is taken apart" {
    // From there on `2` has the only reference to what the tuple held.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &(.{
        ir.Instruction{ .const_string = .{ .dest = 0, .value = "component" } },
        ir.Instruction{ .tuple_init = .{ .dest = 1, .elements = &.{0} } },
    } ++ take_out_first ++ .{
        ir.Instruction{ .const_int = .{ .dest = 3, .value = 1 } },
        ir.Instruction{ .ret = .{ .value = 2 } },
    }), &.{ .owned, .owned, .owned, .trivial });

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 7), body.len);
    try std.testing.expect(body[3] == .retain);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 1 } }, body[4]);
}

test "arc_drop_insertion: a tuple with a second name is released behind the last read of both" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &(.{
        ir.Instruction{ .const_string = .{ .dest = 0, .value = "component" } },
        ir.Instruction{ .tuple_init = .{ .dest = 1, .elements = &.{0} } },
        ir.Instruction{ .borrow_value = .{ .dest = 3, .source = 1 } },
    } ++ take_out_first ++ .{
        ir.Instruction{ .index_get = .{ .dest = 4, .object = 3, .index = 0 } },
        ir.Instruction{ .retain = .{ .value = 4, .kind = .persistent } },
        ir.Instruction{ .ret = .{ .value = 2 } },
    }), &.{ .owned, .owned, .owned, .borrowed, .owned });

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 10), body.len);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 1 } }, body[7]);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 4 } }, body[8]);
}

/// Makes the tuple 2 of 0 and 1, and takes both parts out as 3 and 4.
const take_out_both = [_]ir.Instruction{
    .{ .const_string = .{ .dest = 0, .value = "first" } },
    .{ .const_string = .{ .dest = 1, .value = "second" } },
    .{ .tuple_init = .{ .dest = 2, .elements = &.{ 0, 1 } } },
    .{ .index_get = .{ .dest = 3, .object = 2, .index = 0, .counted_components = 2 } },
    .{ .retain = .{ .value = 3, .kind = .persistent } },
    .{ .index_get = .{ .dest = 4, .object = 2, .index = 1, .counted_components = 2 } },
    .{ .retain = .{ .value = 4, .kind = .persistent } },
};

test "arc_drop_insertion: a tuple that ends with all its parts taken out hands them over" {
    // Neither a reference for each part nor a release of the tuple.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(
        arena_state.allocator(),
        &(take_out_both ++ .{ir.Instruction{ .ret = .{ .value = 3 } }}),
        &.{ .owned, .owned, .owned, .owned, .owned },
    );

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 7), body.len);
    try std.testing.expectEqual(@as(ir.LocalId, 3), body[3].index_get.dest);
    try std.testing.expectEqual(@as(ir.LocalId, 4), body[4].index_get.dest);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 4 } }, body[5]);
}

test "arc_drop_insertion: a tuple hands its counted parts over, whatever becomes of them in between" {
    // The list 0 gets a name and a use before the number is taken out, too.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &.{
        .{ .const_string = .{ .dest = 0, .value = "list" } },
        .{ .const_int = .{ .dest = 1, .value = 7 } },
        .{ .tuple_init = .{ .dest = 2, .elements = &.{ 0, 1 } } },
        .{ .index_get = .{ .dest = 3, .object = 2, .index = 0, .counted_components = 1 } },
        .{ .retain = .{ .value = 3, .kind = .persistent } },
        .{ .local_set = .{ .dest = 4, .value = 3 } },
        .{ .list_is_not_empty = .{ .dest = 5, .list = 4 } },
        .{ .index_get = .{ .dest = 6, .object = 2, .index = 1, .counted_components = 1 } },
        .{ .ret = .{ .value = 4 } },
    }, &.{ .owned, .trivial, .owned, .owned, .owned, .trivial, .trivial });

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 8), body.len);
    for (body) |instruction| try std.testing.expect(instruction != .retain and instruction != .release);
}

test "arc_drop_insertion: a tuple that a way out of the function needs hands nothing over" {
    // Between the parts the function may return, and releases the tuple there.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &.{
        .{ .const_string = .{ .dest = 0, .value = "list" } },
        .{ .const_int = .{ .dest = 1, .value = 7 } },
        .{ .tuple_init = .{ .dest = 2, .elements = &.{ 0, 1 } } },
        .{ .index_get = .{ .dest = 3, .object = 2, .index = 0, .counted_components = 1 } },
        .{ .retain = .{ .value = 3, .kind = .persistent } },
        .{ .const_bool = .{ .dest = 4, .value = true } },
        .{ .guard_block = .{ .condition = 4, .body = &.{.{ .ret = .{ .value = 3 } }} } },
        .{ .index_get = .{ .dest = 5, .object = 2, .index = 1, .counted_components = 1 } },
        .{ .ret = .{ .value = 3 } },
    }, &.{ .owned, .trivial, .owned, .owned, .trivial, .trivial });

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 10), body.len);
    try std.testing.expect(body[4] == .retain);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 2 } }, body[6].guard_block.body[0]);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 2 } }, body[8]);
}

test "arc_drop_insertion: a part that is taken out twice is handed over the second time" {
    // Until then the tuple holds it, so the first one has a reference of its
    // own.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(
        arena_state.allocator(),
        &(take_out_both ++ .{
            ir.Instruction{ .const_int = .{ .dest = 6, .value = 1 } },
            ir.Instruction{ .index_get = .{ .dest = 5, .object = 2, .index = 0, .counted_components = 2 } },
            ir.Instruction{ .retain = .{ .value = 5, .kind = .persistent } },
            ir.Instruction{ .ret = .{ .value = 3 } },
        }),
        &.{ .owned, .owned, .owned, .owned, .owned, .owned, .trivial },
    );

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 11), body.len);
    try std.testing.expectEqual(@as(ir.LocalId, 3), body[4].retain.value);
    for (body[5..]) |instruction| {
        try std.testing.expect(instruction != .retain);
        if (instruction == .release) try std.testing.expect(instruction.release.value == 4 or instruction.release.value == 5);
    }
}

/// A value that may be nil and that a case has looked at.
const looked_at = [_]ir.Instruction{
    .{ .const_string = .{ .dest = 0, .value = "list or nil" } },
    .{ .optional_unwrap = .{ .dest = 1, .source = 0 } },
    .{ .list_is_not_empty = .{ .dest = 2, .list = 1 } },
    .{ .borrow_value = .{ .dest = 3, .source = 0 } },
};

test "arc_drop_insertion: a whole that goes to a call last is released behind the call" {
    // Where a second owner has a copy, the share is the value itself.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &(looked_at ++ .{
        ir.Instruction{ .share_value = .{ .dest = 4, .source = 3 } },
        ir.Instruction{ .retain = .{ .value = 4, .kind = .normal } },
        ir.Instruction{ .call_named = .{ .dest = 5, .name = "size", .args = &.{4}, .arg_modes = &.{.share} } },
        ir.Instruction{ .release = .{ .value = 4 } },
        ir.Instruction{ .ret = .{ .value = 5 } },
    }), &.{ .owned, .borrowed, .trivial, .borrowed, .owned, .trivial });

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 10), body.len);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 4 } }, body[7]);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 0 } }, body[8]);
}

test "arc_drop_insertion: a whole that is copied last is released behind the reference for the copy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &(looked_at ++ .{
        ir.Instruction{ .copy_value = .{ .dest = 4, .source = 3 } },
        ir.Instruction{ .retain = .{ .value = 4, .kind = .persistent } },
        ir.Instruction{ .ret = .{ .value = 4 } },
    }), &.{ .owned, .borrowed, .trivial, .borrowed, .owned });

    const body = function.body[0].instructions;
    try std.testing.expectEqual(@as(usize, 8), body.len);
    try std.testing.expect(body[5] == .retain);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 0 } }, body[6]);
}

test "arc_drop_insertion: a tuple from a call through a box hands over the box in it" {
    // `next` returns what is left of a collection. One arm goes on with it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &.{
        .{ .const_string = .{ .dest = 0, .value = "collection" } },
        .{ .protocol_dispatch = .{
            .dest = 1,
            .receiver = 0,
            .protocol_name = "Enumerable",
            .method_name = "next",
            .method_index = 0,
            .arity = 1,
            .args = &.{},
            .arg_modes = &.{},
            .receiver_consuming = true,
            .return_type = .any,
        } },
        .{ .case_block = .{
            .dest = 5,
            .pre_instrs = &.{
                .{ .index_get = .{ .dest = 2, .object = 1, .index = 0, .counted_components = 1 } },
                .{ .index_get = .{ .dest = 3, .object = 1, .index = 2, .counted_components = 1 } },
                .{ .retain = .{ .value = 3, .kind = .persistent } },
                .{ .match_atom = .{ .dest = 4, .scrutinee = 2, .atom_name = "done" } },
                .{ .guard_block = .{ .condition = 4, .body = &.{.{ .ret = .{ .value = 2 } }} } },
                .{ .tail_call = .{ .name = "with_drops", .args = &.{3} } },
            },
            .arms = &.{},
            .default_instrs = &.{},
            .default_result = null,
        } },
    }, &.{ .owned, .owned, .trivial, .owned, .trivial, .trivial });

    const arms = function.body[0].instructions[2].case_block.pre_instrs;
    try std.testing.expectEqual(@as(usize, 5), arms.len);
    for (arms) |instruction| try std.testing.expect(instruction != .retain and instruction != .release);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 3 } }, arms[3].guard_block.body[0]);
}

test "arc_drop_insertion: a way that does not take the tuple apart releases it too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const function = try withDrops(arena_state.allocator(), &.{
        .{ .const_string = .{ .dest = 0, .value = "component" } },
        .{ .tuple_init = .{ .dest = 1, .elements = &.{0} } },
        .{ .const_bool = .{ .dest = 3, .value = true } },
        .{ .if_expr = .{
            .dest = 5,
            .condition = 3,
            .then_instrs = &take_out_first,
            .then_result = 2,
            .else_instrs = &.{.{ .const_string = .{ .dest = 4, .value = "other" } }},
            .else_result = 4,
        } },
        .{ .ret = .{ .value = 5 } },
    }, &.{ .owned, .owned, .owned, .trivial, .owned, .owned });

    const branch = function.body[0].instructions[3].if_expr;
    try std.testing.expectEqual(@as(usize, 3), branch.then_instrs.len);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 1 } }, branch.then_instrs[2]);
    try std.testing.expectEqual(@as(usize, 2), branch.else_instrs.len);
    try std.testing.expectEqual(ir.Instruction{ .release = .{ .value = 1 } }, branch.else_instrs[1]);
    try std.testing.expectEqual(@as(usize, 5), function.body[0].instructions.len);
}

test "arc-drop-verify--02: protocol_box_drop is NOT relocated above an if_expr that uses the box in an arm" {
    // Regression for arc-drop-verify--02. A boxed-existential
    // (`.protocol_box_drop`) owner is used at top level (its last TOP-LEVEL
    // use) and AGAIN inside an `if_expr` arm (its TRUE last use). The arm's
    // use is invisible to `arc_liveness.collectUses` (which collects only the
    // condition + arm RESULT locals, never the locals used inside an arm
    // body). Before the fix the box drop was made relocatable unconditionally
    // and relocated to its last top-level use — ABOVE the `if_expr` — so the
    // arm read a freed vtable-bearing box (use-after-free under
    // Memory.Tracking). The drop must stay AT OR AFTER the branch.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Locals: 0 = the boxed-existential owner (`add5`). 1 = condition.
    // Branch-arm body: copy the box into a transient (2) and dispatch on it
    // (3). The arm's result is a fresh int (4) so collectUses(if_expr) yields
    // only {condition, then_result, else_result} — never local 0.
    const then_instrs = try arena.alloc(ir.Instruction, 3);
    then_instrs[0] = .{ .copy_value = .{ .dest = 2, .source = 0 } };
    then_instrs[1] = .{ .call_dispatch = .{ .dest = 3, .group_id = 0, .args = &.{2}, .arg_modes = &.{} } };
    then_instrs[2] = .{ .const_int = .{ .dest = 4, .value = 0 } };

    const else_instrs = try arena.alloc(ir.Instruction, 1);
    else_instrs[0] = .{ .const_int = .{ .dest = 5, .value = 0 } };

    const stream = try arena.alloc(ir.Instruction, 5);
    // Top-level dispatch of the box: copy into a transient (6) then dispatch.
    // This is the box's last TOP-LEVEL use.
    stream[0] = .{ .copy_value = .{ .dest = 6, .source = 0 } };
    stream[1] = .{ .call_dispatch = .{ .dest = 7, .group_id = 0, .args = &.{6}, .arg_modes = &.{} } };
    // The branch whose then-arm dispatches the box again (its true last use).
    stream[2] = .{ .if_expr = .{
        .dest = 8,
        .condition = 1,
        .then_instrs = then_instrs,
        .then_result = 4,
        .else_instrs = else_instrs,
        .else_result = 5,
    } };
    // Scope-exit drop run (single boxed-existential drop) + terminator.
    stream[3] = .{ .release = .{ .value = 0, .kind = .protocol_box_drop, .protocol_name = "Callable" } };
    stream[4] = .{ .ret = .{ .value = 8 } };

    const result = try relocateDropsInTopLevelStream(arena, stream);
    // Either the stream is unchanged (drop kept at scope exit — null) or it
    // was rebuilt. In both cases the `.protocol_box_drop` of local 0 must
    // appear AT OR AFTER the `if_expr`, never before it.
    const final_stream = result orelse stream;

    var if_index: ?usize = null;
    var drop_index: ?usize = null;
    for (final_stream, 0..) |instr, idx| {
        switch (instr) {
            .if_expr => if_index = idx,
            .release => |r| {
                if (r.value == 0 and r.kind == .protocol_box_drop) drop_index = idx;
            },
            else => {},
        }
    }

    try std.testing.expect(if_index != null);
    try std.testing.expect(drop_index != null);
    // The box's drop must NOT be relocated above the branch that uses it.
    try std.testing.expect(drop_index.? > if_index.?);
}

test "arc_drop_insertion: a closure's body releases no captured value" {
    // The closure's environment owns `kept` for all its calls. The body uses
    // it in every way that needs an owner -- it returns it, and hands it to a
    // function -- and each of those has to take a copy.
    const source =
        \\pub struct Test {
        \\  opaque Handle = String
        \\
        \\  pub fn use(h :: Handle) -> Handle { h }
        \\
        \\  pub fn run(h :: Handle) -> Handle {
        \\    kept = h
        \\    reader = fn(again :: Bool) -> Handle {
        \\      case again {
        \\        true -> Test.use(kept)
        \\        false -> kept
        \\      }
        \\    }
        \\    reader(true)
        \\  }
        \\}
    ;
    var suite = try DropTestSuite.init(std.testing.allocator, source);
    defer suite.deinit();

    const closure = for (suite.ir_program.functions, 0..) |_, index| {
        const function: *ir.Function = @constCast(&suite.ir_program.functions[index]);
        if (function.captures.len > 0) break function;
    } else return error.MissingClosure;

    try insertDropsInto(&suite, closure);

    // The locals that hold the environment's own value: the capture and every
    // borrow of it.
    const Captures = struct {
        locals: std.AutoHashMapUnmanaged(ir.LocalId, void) = .empty,
        copies: usize = 0,
        failed: bool = false,

        fn visit(self: *@This(), instr: *const ir.Instruction) void {
            switch (instr.*) {
                .capture_get => |capture_get| self.put(capture_get.dest),
                .borrow_value => |borrow_value| if (self.locals.contains(borrow_value.source)) self.put(borrow_value.dest),
                .copy_value => |copy_value| if (self.locals.contains(copy_value.source)) {
                    self.copies += 1;
                },
                else => {},
            }
        }

        fn put(self: *@This(), local: ir.LocalId) void {
            self.locals.put(std.testing.allocator, local, {}) catch {
                self.failed = true;
            };
        }
    };
    var captures = Captures{};
    defer captures.locals.deinit(std.testing.allocator);
    try ir.forEachInstruction(std.testing.allocator, closure, &captures, Captures.visit);
    try std.testing.expect(!captures.failed);
    try std.testing.expect(captures.locals.count() > 0);
    // The returned capture is a copy of the environment's value.
    try std.testing.expect(captures.copies > 0);

    var released = try collectReleaseLocals(std.testing.allocator, closure);
    defer released.deinit(std.testing.allocator);
    var captured = captures.locals.keyIterator();
    while (captured.next()) |local| try std.testing.expect(!released.contains(local.*));
}

test "arc_drop_insertion: a captured box is dropped after the last use of the closure that reads it" {
    // `make_closure` puts the box into the closure's environment without
    // taking it over. The body reads the box whenever the closure is called,
    // so under an individual-no-refcount manager the drop belongs after the
    // last use of the closure, not after the closure is made.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Locals: 0 = the box, 1 = the closure, 2 = the closure under its name,
    // 3 and 4 = the results of two calls that take the closure.
    const stream = try arena.alloc(ir.Instruction, 7);
    stream[0] = .{ .make_closure = .{ .dest = 1, .function = 7, .captures = &.{0} } };
    stream[1] = .{ .local_set = .{ .dest = 2, .value = 1 } };
    stream[2] = .{ .call_direct = .{ .dest = 3, .function = 8, .args = &.{2}, .arg_modes = &.{.share} } };
    stream[3] = .{ .call_direct = .{ .dest = 4, .function = 8, .args = &.{2}, .arg_modes = &.{.share} } };
    stream[4] = .{ .const_int = .{ .dest = 5, .value = 0 } };
    stream[5] = .{ .release = .{ .value = 0, .kind = .protocol_box_drop, .protocol_name = "Labelled" } };
    stream[6] = .{ .ret = .{ .value = 5 } };

    const final_stream = (try relocateDropsInTopLevelStream(arena, stream)) orelse stream;
    var last_call: usize = 0;
    var drop_index: ?usize = null;
    for (final_stream, 0..) |instr, index| {
        switch (instr) {
            .call_direct => last_call = index,
            .release => drop_index = index,
            else => {},
        }
    }
    try std.testing.expectEqual(last_call + 1, drop_index orelse return error.MissingDrop);
}

test "arc-drop-verify--02: protocol_box_drop IS still relocated to a top-level last use when no branch uses the box" {
    // The fix must PRESERVE the optimization where it is safe. With a
    // straight-line region (and no nested use of the box), the box drop is
    // relocated to immediately after its last top-level use — exactly as
    // before. This guards against the over-conservative "any branch present
    // pins the drop" regression: here a branch exists but does NOT use the
    // box, so relocation to the top-level last use is still sound.
    var arena_obj = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_obj.deinit();
    const arena = arena_obj.allocator();

    // Branch arm that does NOT reference the box (local 0).
    const then_instrs = try arena.alloc(ir.Instruction, 1);
    then_instrs[0] = .{ .const_int = .{ .dest = 4, .value = 1 } };
    const else_instrs = try arena.alloc(ir.Instruction, 1);
    else_instrs[0] = .{ .const_int = .{ .dest = 5, .value = 0 } };

    const stream = try arena.alloc(ir.Instruction, 5);
    stream[0] = .{ .copy_value = .{ .dest = 6, .source = 0 } };
    stream[1] = .{ .call_dispatch = .{ .dest = 7, .group_id = 0, .args = &.{6}, .arg_modes = &.{} } };
    stream[2] = .{ .if_expr = .{
        .dest = 8,
        .condition = 1,
        .then_instrs = then_instrs,
        .then_result = 4,
        .else_instrs = else_instrs,
        .else_result = 5,
    } };
    stream[3] = .{ .release = .{ .value = 0, .kind = .protocol_box_drop, .protocol_name = "Callable" } };
    stream[4] = .{ .ret = .{ .value = 8 } };

    const result = try relocateDropsInTopLevelStream(arena, stream);
    // The box's last use is the top-level dispatch (index 1). Relocation must
    // move the drop to immediately after it — i.e. BEFORE the (box-free)
    // if_expr — which proves the optimization is preserved.
    try std.testing.expect(result != null);
    const final_stream = result.?;

    var if_index: ?usize = null;
    var drop_index: ?usize = null;
    for (final_stream, 0..) |instr, idx| {
        switch (instr) {
            .if_expr => if_index = idx,
            .release => |r| {
                if (r.value == 0 and r.kind == .protocol_box_drop) drop_index = idx;
            },
            else => {},
        }
    }
    try std.testing.expect(if_index != null);
    try std.testing.expect(drop_index != null);
    // Drop relocated ABOVE the branch (the box is not used in it).
    try std.testing.expect(drop_index.? < if_index.?);
}
