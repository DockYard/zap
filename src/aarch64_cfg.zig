//! aarch64 disassembly-listing control-flow analysis.
//!
//! Decodes an `otool -tv` textual listing into an instruction stream,
//! reconstructs the basic-block control-flow graph, solves the dominator
//! sets, and discharges the *guarded-indexing obligation*: every
//! index-scaled element address in the emitted code is dominated by a
//! FULL-WIDTH (64-bit) range decision, ON A REGISTER THE SCALED INDEX
//! PROVABLY DERIVES FROM, whose failing edge leads to a designated abort
//! and never back to the element access.
//!
//! The register-provenance clause is load-bearing and was added after a
//! critic demonstrated the analysis unsound without it: an earlier
//! revision located the decisions by scanning the whole function for ANY
//! register carrying a dominating sign-bit test, so a guard on `x8`
//! vouched for an access scaled on an unrelated `w20`. Dominance of a
//! decision that decides a DIFFERENT value proves nothing. A SECOND
//! critic iteration then demonstrated that a provenance walk over the
//! LINEAR INSTRUCTION STREAM is unsound in the same way, because the
//! nearest textually preceding definition of a register need not be a
//! definition that reaches the site at all. The obligation now ties the
//! decision to the value through `scaledIndexDerivesFromDecisionValue`
//! (below), which reasons over REACHING DEFINITIONS on the CFG, and all
//! four adversarial listings that exposed the two holes are kept as
//! permanent negative controls at the bottom of this file.
//!
//! SCOPE (deliberate, fail-closed): the obligation exists to prove that
//! CALLER-SUPPLIED indices are validated in their original domain before
//! every element access. Two access shapes sit outside it by design:
//!   * COMPILE-TIME CONSTANT indices (`List.get(updated, 1)`): no caller
//!     value exists to validate; the static bounds proof belongs to the
//!     compiler's own compile-time checking. These are accepted when
//!     every reaching definition of the scaled register is an immediate
//!     (possibly through transparent arithmetic), and every path
//!     terminates at one.
//!   * CONSTANT-PLUS-RECEIVER-ARITHMETIC sites (the same literal index
//!     adjusted by a `view.start` field load, e.g. `add w9, w9, #0x1`
//!     after `ldr w9, [view, #0x18]`): the index is still not
//!     caller-supplied, but the chain includes a receiver-state load
//!     whose relationship to the access is the runtime's structural
//!     invariant (`view.start <= len`), and the dominating decision is
//!     emitted in an arithmetic formulation (`subs len,start` followed by
//!     `cmp derived, #index+1`) rather than the direct sign-test +
//!     full-width compare this analyzer recognizes. Modelling that
//!     formulation soundly would require value analysis beyond this
//!     module's scope, so these sites are reported UNPROVEN rather than
//!     risk unsound acceptance — a fail-closed choice. Proof-cell
//!     fixtures must therefore exercise get/set paths with the opaque
//!     caller index, not literal indices through view-adjusted paths.
//!
//! This exists because a behavioral test can only ever SAMPLE inputs. A
//! security contract of the form "the bounds check dominates the element
//! access in every optimize mode" is a statement about the emitted code on
//! every path, and the only way to discharge it is to read the emitted
//! code. The security-remediation program P0-03 (validate collection
//! indices in their original integer domain) is the first consumer: its
//! pre-fix defect was an unvalidated `i64 -> u32` narrowing that the
//! optimizer folded away in ReleaseFast, so the 64-bit decision did not
//! exist in the emitted code at all — a shape no input sample can
//! distinguish from a correct build that simply was not given an
//! out-of-range index.
//!
//! The analysis is deliberately textual and target-specific: it consumes
//! what a disassembler prints, so it stays honest about the ACTUAL
//! instructions rather than re-deriving them from the compiler's own IR
//! (which is the thing under test). Subprocess invocation of the
//! disassembler belongs to the caller; everything here is pure.

const std = @import("std");

/// One decoded instruction. `mnemonic` and `operands` borrow the listing
/// text they were parsed from, which the caller must keep alive.
pub const Instruction = struct {
    address: u64,
    mnemonic: []const u8,
    operands: []const u8,
};

/// aarch64 conditional branches: the `b.<cond>` family plus the
/// compare-and-branch and test-and-branch forms. Each has TWO successors
/// (taken target and fall-through), which is what makes a rejecting edge
/// observable in the graph.
pub fn isConditionalBranch(mnemonic: []const u8) bool {
    if (std.mem.startsWith(u8, mnemonic, "b.")) return true;
    const two_way = [_][]const u8{ "cbz", "cbnz", "tbz", "tbnz" };
    for (two_way) |name| if (std.mem.eql(u8, mnemonic, name)) return true;
    return false;
}

/// Block terminators: the unconditional branch, the conditional family,
/// and the flow-ending instructions (`ret`, the indirect `br`, the `brk`
/// trap). `bl` is NOT a terminator — a call returns to the next
/// instruction, so it does not end a basic block.
pub fn isTerminator(mnemonic: []const u8) bool {
    if (std.mem.eql(u8, mnemonic, "b")) return true;
    if (isConditionalBranch(mnemonic)) return true;
    const flow_ending = [_][]const u8{ "ret", "br", "brk" };
    for (flow_ending) |name| if (std.mem.eql(u8, mnemonic, name)) return true;
    return false;
}

/// The branch destination in an operand string: the LAST `0x…` token of
/// the operands proper. Any trailing `;` comment is stripped first
/// (`b 0x100083374 ; symbol stub for: _write`) so a hex number inside a
/// comment can never be mistaken for the destination, and taking the last
/// token is what distinguishes the destination from the bit position in
/// `tbnz x8, #0x3f, 0x100…`.
pub fn branchTarget(operands: []const u8) ?u64 {
    const without_comment = if (std.mem.indexOfScalar(u8, operands, ';')) |comment_start|
        operands[0..comment_start]
    else
        operands;
    var search_from: usize = 0;
    var last: ?u64 = null;
    while (std.mem.indexOfPos(u8, without_comment, search_from, "0x")) |hex_start| {
        var end = hex_start + 2;
        while (end < without_comment.len and std.ascii.isHex(without_comment[end])) end += 1;
        if (end > hex_start + 2) {
            last = std.fmt.parseInt(u64, without_comment[hex_start + 2 .. end], 16) catch null;
        }
        search_from = end;
    }
    return last;
}

/// Parse a 64-bit register operand (`x12`) at the start of `text`,
/// returning its number. Rejects the 32-bit `w` form outright: the whole
/// point of the obligation is that the decision is made on the caller's
/// FULL-WIDTH value, so a `w` register is not a valid witness.
fn parse64BitRegister(text: []const u8) ?u8 {
    if (text.len < 2 or text[0] != 'x') return null;
    var end: usize = 1;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 1) return null;
    return std.fmt.parseInt(u8, text[1..end], 10) catch null;
}

/// `x<N>, #0x3f, 0x<target>` — the aarch64 idiom for "branch on the SIGN
/// BIT of a 64-bit register", i.e. the original-domain `index < 0`
/// decision. Returns the tested register number.
pub fn signBitTestRegister(operands: []const u8) ?u8 {
    const register = parse64BitRegister(operands) orelse return null;
    const first_comma = std.mem.indexOfScalar(u8, operands, ',') orelse return null;
    const rest = std.mem.trimStart(u8, operands[first_comma + 1 ..], " ");
    if (!std.mem.startsWith(u8, rest, "#0x3f")) return null;
    return register;
}

/// A full-width comparison of two 64-bit registers (`cmp x8, x10`, and
/// the flag-setting `subs`/`cmn` spellings) — the original-domain
/// `index >= len` decision performed on the caller's full value rather
/// than on a narrowed 32-bit `w` register. Returns the FIRST register
/// (the index side).
pub fn fullWidthCompareRegister(mnemonic: []const u8, operands: []const u8) ?u8 {
    const comparisons = [_][]const u8{ "cmp", "cmn", "subs" };
    var recognized = false;
    for (comparisons) |name| {
        if (std.mem.eql(u8, mnemonic, name)) recognized = true;
    }
    if (!recognized) return null;
    const left = parse64BitRegister(operands) orelse return null;
    const first_comma = std.mem.indexOfScalar(u8, operands, ',') orelse return null;
    const right = std.mem.trimStart(u8, operands[first_comma + 1 ..], " ");
    _ = parse64BitRegister(right) orelse return null;
    return left;
}

/// An INDEX-SCALED ELEMENT ADDRESS: `add x<d>, x<base>, <index>,
/// lsl|uxtw|sxtw #<n>` — base plus a scaled index, the shape the aarch64
/// backend emits for `&slots[index]`. This is the instruction the range
/// decision must dominate. Returns the scaled index register (`uxtw`/
/// `sxtw` extend a 32-bit `w` view of a 64-bit value, so the register
/// NUMBER is what identifies the index, not the width spelling).
pub fn scaledIndexAddressRegister(mnemonic: []const u8, operands: []const u8) ?u8 {
    if (!std.mem.eql(u8, mnemonic, "add")) return null;
    const scalings = [_][]const u8{ ", lsl #", ", uxtw #", ", sxtw #" };
    var scaling_start: ?usize = null;
    for (scalings) |scaling| {
        if (std.mem.lastIndexOf(u8, operands, scaling)) |position| scaling_start = position;
    }
    const index_end = scaling_start orelse return null;
    // The scaled operand is the last comma-separated field before the
    // shift spelling: `x9, x21, x22, lsl #3` -> `x22`.
    const index_start = if (std.mem.lastIndexOfScalar(u8, operands[0..index_end], ',')) |comma|
        comma + 1
    else
        return null;
    const index_text = std.mem.trimStart(u8, operands[index_start..index_end], " ");
    if (index_text.len < 2) return null;
    if (index_text[0] != 'x' and index_text[0] != 'w') return null;
    var end: usize = 1;
    while (end < index_text.len and std.ascii.isDigit(index_text[end])) end += 1;
    if (end == 1) return null;
    return std.fmt.parseInt(u8, index_text[1..end], 10) catch null;
}

/// The registers written by an instruction. aarch64's integer encodings
/// write their FIRST operand, with the store family (`st…`), the compare
/// family (`cmp`/`cmn`/`tst`), the branch family, and `ret` writing no
/// general-purpose register at all — for those the first operand is a
/// source, and treating it as a definition would sever a live value's
/// provenance at every compare. `subs`/`adds` DO write their first
/// operand in addition to the flags.
///
/// Returned as a bitset because the paired load `ldp x28, x27, [sp, #n]`
/// writes TWO registers. Reporting only the first would let the backward
/// walk treat the second as still-undefined and continue past it to an
/// older, unrelated definition — which would ADD registers to the origin
/// set and thereby widen the set of guards the obligation accepts. The
/// walk must see every definition to stop at the right one.
fn definedRegisters(mnemonic: []const u8, operands: []const u8) std.StaticBitSet(32) {
    var destinations = std.StaticBitSet(32).initEmpty();
    // Flag-only and control-flow instructions define nothing.
    const no_destination = [_][]const u8{ "cmp", "cmn", "tst", "ret", "br", "brk", "b", "bl", "blr", "nop" };
    for (no_destination) |name| if (std.mem.eql(u8, mnemonic, name)) return destinations;
    if (isConditionalBranch(mnemonic)) return destinations;
    // Stores read their register operands rather than writing them.
    if (std.mem.startsWith(u8, mnemonic, "st")) return destinations;

    if (parseAnyWidthRegister(operands)) |first| destinations.set(first);
    // The paired load's second destination is its second operand.
    if (std.mem.eql(u8, mnemonic, "ldp")) {
        if (std.mem.indexOfScalar(u8, operands, ',')) |comma| {
            if (parseAnyWidthRegister(operands[comma + 1 ..])) |second| destinations.set(second);
        }
    }
    return destinations;
}

/// The number of leading operand fields that are DESTINATIONS rather than
/// sources, so `sourceRegisters` can skip exactly those.
fn destinationFieldCount(mnemonic: []const u8, operands: []const u8) usize {
    if (definedRegisters(mnemonic, operands).count() == 0) return 0;
    return if (std.mem.eql(u8, mnemonic, "ldp")) 2 else 1;
}

/// Parse a register operand of EITHER width (`x12` or `w12`) at the start
/// of `text`, returning its number. The aarch64 `w<N>` view and `x<N>`
/// are the same architectural register, so provenance is tracked by
/// NUMBER — which is precisely why a 32-bit `cmp w8, w10` must not count
/// as the full-width decision even though it names the same register.
fn parseAnyWidthRegister(text: []const u8) ?u8 {
    const trimmed = std.mem.trimStart(u8, text, " ");
    if (trimmed.len < 2) return null;
    if (trimmed[0] != 'x' and trimmed[0] != 'w') return null;
    var end: usize = 1;
    while (end < trimmed.len and std.ascii.isDigit(trimmed[end])) end += 1;
    if (end == 1) return null;
    return std.fmt.parseInt(u8, trimmed[1..end], 10) catch null;
}

/// Every register operand of an instruction EXCEPT the destination, as a
/// bitset of register numbers. `xzr`/`wzr` (the zero register) and
/// immediates are naturally excluded — `zr` does not parse as a number.
fn sourceRegisters(mnemonic: []const u8, operands: []const u8) std.StaticBitSet(32) {
    var sources = std.StaticBitSet(32).initEmpty();
    const skipped_fields = destinationFieldCount(mnemonic, operands);
    // Strip any trailing disassembler comment before scanning operands.
    const text = if (std.mem.indexOfScalar(u8, operands, ';')) |comment|
        operands[0..comment]
    else
        operands;
    var field_iter = std.mem.splitScalar(u8, text, ',');
    var field_index: usize = 0;
    while (field_iter.next()) |field| : (field_index += 1) {
        if (field_index < skipped_fields) continue;
        // Memory operands (`[x20, #0x10]`) name a base register, but a
        // value LOADED from memory is a fresh value, not a copy of the
        // base — `loadsFromMemory` cuts those chains, so the base is not
        // a provenance source.
        const cleaned = std.mem.trim(u8, field, " []!");
        if (parseAnyWidthRegister(cleaned)) |register| sources.set(register);
    }
    return sources;
}

/// True when the instruction produces its result by reading memory. A
/// loaded value has no provenance from any register in this function, so
/// such a definition KILLS its destination rather than carrying derivation
/// through the address registers.
fn loadsFromMemory(mnemonic: []const u8) bool {
    return std.mem.startsWith(u8, mnemonic, "ld");
}

/// A direct or indirect call. Its RESULT (and every caller-saved register)
/// is a fresh value that no in-function derivation explains.
fn isCall(mnemonic: []const u8) bool {
    return std.mem.eql(u8, mnemonic, "bl") or std.mem.eql(u8, mnemonic, "blr");
}

/// The highest register number a call may clobber. Under AAPCS64 x0-x17
/// are caller-saved (x0-x7 arguments/results, x8 the indirect-result
/// register, x9-x15 temporaries, x16/x17 the intra-procedure-call
/// scratch registers) and x18 is platform-reserved; x19-x28 are
/// callee-saved and survive. A derivation chain running through a
/// caller-saved register is therefore CUT at a call, which is the "call
/// result" arm of the kill rule.
const highest_call_clobbered_register: usize = 18;

/// True when the site's scaled register is provably COMPILE-TIME
/// CONSTANT: following the same reaching-definitions walk as the
/// provenance analysis, every terminal definition in the chain is an
/// immediate (`mov w9, #0x1`), and no definition is a load, a call
/// result, or an unknown (a function parameter — no definition found at
/// the entry boundary). Transparent definitions (copies, widenings,
/// register arithmetic) are followed through. A constant index is not
/// caller-supplied, so the runtime-validation obligation does not apply
/// to it.
fn scaledIndexIsCompileTimeConstant(
    graph: *const ControlFlowGraph,
    site_instruction_index: usize,
) error{OutOfMemory}!bool {
    const site = graph.instructions[site_instruction_index];
    const scaled = scaledIndexAddressRegister(site.mnemonic, site.operands) orelse return false;
    const allocator = graph.allocator;

    const block_count = graph.block_leaders.len;
    var predecessors = try allocator.alloc(std.ArrayListUnmanaged(usize), block_count);
    defer {
        for (predecessors) |*list| list.deinit(allocator);
        allocator.free(predecessors);
    }
    for (predecessors) |*list| list.* = .empty;
    for (graph.successors, 0..) |edges, from| {
        var edge_iter = edges.iterator(.{});
        while (edge_iter.next()) |to| try predecessors[to].append(allocator, from);
    }

    var visited: [32]std.DynamicBitSetUnmanaged = undefined;
    for (&visited) |*set| set.* = try std.DynamicBitSetUnmanaged.initEmpty(allocator, block_count);
    defer for (&visited) |*set| set.deinit(allocator);

    const Query = struct { register: u8, at_instruction: usize };
    var worklist: std.ArrayListUnmanaged(Query) = .empty;
    defer worklist.deinit(allocator);
    try worklist.append(allocator, .{ .register = scaled, .at_instruction = site_instruction_index });

    var found_any_terminal = false;
    while (worklist.pop()) |query| {
        const block = graph.blockOfInstruction(query.at_instruction);
        if (visited[query.register].isSet(block)) continue;
        visited[query.register].set(block);

        const block_leader_address = graph.block_leaders[block];
        var block_start = query.at_instruction;
        while (block_start > 0 and graph.block_of_instruction[block_start - 1] == block_leader_address) block_start -= 1;

        var scan = query.at_instruction;
        var definition_index: ?usize = null;
        while (scan > block_start) {
            scan -= 1;
            const instruction = graph.instructions[scan];
            if (isCall(instruction.mnemonic) and query.register <= highest_call_clobbered_register) return false;
            if (definedRegisters(instruction.mnemonic, instruction.operands).isSet(query.register)) {
                definition_index = scan;
                break;
            }
        }

        if (definition_index) |defined_at| {
            const instruction = graph.instructions[defined_at];
            const sources = sourceRegisters(instruction.mnemonic, instruction.operands);
            if (loadsFromMemory(instruction.mnemonic) or isCall(instruction.mnemonic)) return false;
            if (sources.count() == 0) {
                // An immediate terminal: constant on this path.
                found_any_terminal = true;
                continue;
            }
            var source_iter = sources.iterator(.{});
            while (source_iter.next()) |source| {
                try worklist.append(allocator, .{ .register = @intCast(source), .at_instruction = defined_at });
            }
            continue;
        }

        if (predecessors[block].items.len == 0) {
            // No definition and no predecessors: the register is a
            // function parameter — an unknown runtime value, never a
            // compile-time constant.
            return false;
        }
        var pushed_any = false;
        for (predecessors[block].items) |predecessor| {
            if (visited[query.register].isSet(predecessor)) continue;
            pushed_any = true;
            const predecessor_leader = graph.block_leaders[predecessor];
            var predecessor_end = graph.instructions.len;
            while (predecessor_end > 0 and graph.block_of_instruction[predecessor_end - 1] != predecessor_leader) predecessor_end -= 1;
            try worklist.append(allocator, .{ .register = query.register, .at_instruction = predecessor_end });
        }
        // A query that finds no definition and has nowhere left to look
        // (a loop-carried value or a cycle with no terminal) is an
        // unknown, not a constant.
        if (!pushed_any) return false;
    }
    return found_any_terminal;
}

/// The set of registers whose value the scaled index at
/// `site_instruction_index` provably DERIVES FROM, computed as a
/// reaching-definitions walk over the CFG.
///
/// Requiring the guard to be literally ON the site's scaled-index
/// register is too strong to be correct — in every real optimized Zap
/// binary examined, the emitted site is `add x8, x11, w8, uxtw #3` where
/// `w8` was just REDEFINED by the view-start adjustment
/// `add w8, w9, w8` / `add w8, w9, w21`. The guarded value reaches the
/// site through arithmetic, not through a bare copy, so a copy-only
/// alias set would report a false violation on correct code.
///
/// What is both sound and sufficient is REACHING-DEFINITION provenance:
/// for the site's scaled register, find every definition that may carry
/// its value to the site ALONG THE CFG — the nearest in-block definition
/// before the site, or, when none exists, the definitions at the ends of
/// all predecessor blocks (recursively). A register joins the origin set
/// only through a TRANSPARENT definition (copy, widening, register
/// arithmetic), and its sources join in turn. A register is tainted —
/// and can never vouch for the site — when ANY of its reaching
/// definitions is a kill:
///   * a LOAD from memory (the value is fresh, not the caller's index),
///   * a CALL result, or
///   * an IMMEDIATE (`mov w9, #0x0` — no register sources at all).
///
/// SOUNDNESS CONDITION: for a guard on register R to vouch for the
/// site's scaled index, every value R may carry to the site along any
/// CFG path must descend from the value R held at the guard. The walk
/// establishes exactly this: R enters the origin set only when every
/// reaching definition of R is transparent, and tainting removes R from
/// candidacy entirely. A decoy definition on a non-reaching branch is
/// never visited, because the walk follows actual predecessor edges —
/// the linear-scan defect this replaces pulled decoys into the origin
/// set from blocks that could not reach the site at all.
fn collectScaledIndexOriginRegisters(
    graph: *const ControlFlowGraph,
    site_instruction_index: usize,
    allocator: std.mem.Allocator,
) error{OutOfMemory}!std.StaticBitSet(32) {
    var origins = std.StaticBitSet(32).initEmpty();
    var tainted = std.StaticBitSet(32).initEmpty();
    const site = graph.instructions[site_instruction_index];
    const scaled = scaledIndexAddressRegister(site.mnemonic, site.operands) orelse return origins;
    origins.set(scaled);

    // Predecessors: the graph stores successors only, so invert once.
    const block_count = graph.block_leaders.len;
    var predecessors = try allocator.alloc(std.ArrayListUnmanaged(usize), block_count);
    defer {
        for (predecessors) |*list| list.deinit(allocator);
        allocator.free(predecessors);
    }
    for (predecessors) |*list| list.* = .empty;
    for (graph.successors, 0..) |edges, from| {
        var edge_iter = edges.iterator(.{});
        while (edge_iter.next()) |to| try predecessors[to].append(allocator, from);
    }

    // Per-register visited-block sets keep the walk finite: a (register,
    // block) pair is examined at most once even in loops.
    var visited: [32]std.DynamicBitSetUnmanaged = undefined;
    for (&visited) |*set| set.* = try std.DynamicBitSetUnmanaged.initEmpty(allocator, block_count);
    defer for (&visited) |*set| set.deinit(allocator);

    const Query = struct { register: u8, at_instruction: usize };
    var worklist: std.ArrayListUnmanaged(Query) = .empty;
    defer worklist.deinit(allocator);
    try worklist.append(allocator, .{ .register = scaled, .at_instruction = site_instruction_index });

    while (worklist.pop()) |query| {
        if (tainted.isSet(query.register)) continue;
        const block = graph.blockOfInstruction(query.at_instruction);
        if (visited[query.register].isSet(block)) continue;
        visited[query.register].set(block);

        const block_leader_address = graph.block_leaders[block];
        var block_start = query.at_instruction;
        while (block_start > 0 and graph.block_of_instruction[block_start - 1] == block_leader_address) block_start -= 1;

        // The nearest in-block definition before the query point, if any.
        // A CALL between the definition and the query point CLOBBERS
        // every caller-saved register (x0–x18): a definition before the
        // call does not reach the query, because the callee may have
        // written the register. The chain is cut here — the value at the
        // query came from the callee, which no in-function derivation
        // explains, so the register is tainted.
        var scan = query.at_instruction;
        var definition_index: ?usize = null;
        var clobbered_by_call = false;
        while (scan > block_start) {
            scan -= 1;
            const instruction = graph.instructions[scan];
            if (isCall(instruction.mnemonic) and query.register <= highest_call_clobbered_register) {
                clobbered_by_call = true;
                break;
            }
            if (definedRegisters(instruction.mnemonic, instruction.operands).isSet(query.register)) {
                definition_index = scan;
                break;
            }
        }
        if (clobbered_by_call) {
            tainted.set(query.register);
            origins.unset(query.register);
            continue;
        }

        if (definition_index) |defined_at| {
            const instruction = graph.instructions[defined_at];
            const sources = sourceRegisters(instruction.mnemonic, instruction.operands);
            // A load, a call result, or a source-less (immediate)
            // definition is a fresh value: the guard's register cannot
            // vouch for it, so this register is tainted.
            if (loadsFromMemory(instruction.mnemonic) or
                isCall(instruction.mnemonic) or
                sources.count() == 0)
            {
                tainted.set(query.register);
                origins.unset(query.register);
                continue;
            }
            // Transparent definition: its sources are provenance too.
            var source_iter = sources.iterator(.{});
            while (source_iter.next()) |source| {
                const source_register: u8 = @intCast(source);
                if (origins.isSet(source_register) or tainted.isSet(source_register)) continue;
                origins.set(source_register);
                try worklist.append(allocator, .{ .register = source_register, .at_instruction = defined_at });
            }
            continue;
        }

        // No in-block definition: the reaching definitions live at the
        // ends of the predecessor blocks. Query each predecessor's tail.
        for (predecessors[block].items) |predecessor| {
            if (visited[query.register].isSet(predecessor)) continue;
            const predecessor_leader = graph.block_leaders[predecessor];
            var predecessor_end = graph.instructions.len;
            while (predecessor_end > 0 and graph.block_of_instruction[predecessor_end - 1] != predecessor_leader) predecessor_end -= 1;
            try worklist.append(allocator, .{ .register = query.register, .at_instruction = predecessor_end });
        }
    }

    // A tainted register can never vouch for the site, no matter how
    // many transparent paths it also has.
    var taint_iter = tainted.iterator(.{});
    while (taint_iter.next()) |tainted_register| origins.unset(tainted_register);
    return origins;
}

/// Decode the instructions of ONE function out of an `otool -tv` listing.
///
/// `symbol_name` selects the function: decoding starts at the label line
/// containing it and stops at the NEXT label (an `otool -tv -p <symbol>`
/// listing runs from the requested symbol to the end of the text section,
/// so the following label is the real end of the function). Lines that
/// are not `<hex address>\t<mnemonic>[\t<operands>]` are skipped.
///
/// The returned instructions borrow `listing`; the caller owns the slice.
pub fn parseListing(
    allocator: std.mem.Allocator,
    listing: []const u8,
    symbol_name: []const u8,
) error{OutOfMemory}![]Instruction {
    var instructions: std.ArrayListUnmanaged(Instruction) = .empty;
    errdefer instructions.deinit(allocator);

    var started = false;
    var line_iter = std.mem.splitScalar(u8, listing, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        // Function labels are un-indented, contain no tab, and end in ':'.
        if (line.len != 0 and line[line.len - 1] == ':' and
            std.mem.indexOfScalar(u8, line, '\t') == null)
        {
            if (started) break;
            if (std.mem.indexOf(u8, line, symbol_name) != null) started = true;
            continue;
        }
        if (!started) continue;

        var field_iter = std.mem.splitScalar(u8, line, '\t');
        const address_text = field_iter.next() orelse continue;
        const address = std.fmt.parseInt(u64, address_text, 16) catch continue;
        const mnemonic = field_iter.next() orelse continue;
        const operands = field_iter.next() orelse "";
        try instructions.append(allocator, .{
            .address = address,
            .mnemonic = mnemonic,
            .operands = operands,
        });
    }

    return instructions.toOwnedSlice(allocator);
}

/// A basic-block control-flow graph over a decoded function. Blocks are
/// identified externally by the address of their leader instruction and
/// internally by index into `block_leaders` (sorted ascending, so block 0
/// is the entry).
pub const ControlFlowGraph = struct {
    allocator: std.mem.Allocator,
    instructions: []const Instruction,
    block_leaders: []const u64,
    /// For instruction i, the leader address of its containing block.
    block_of_instruction: []const u64,
    /// Bitsets over `block_leaders` indices.
    successors: []std.DynamicBitSetUnmanaged,

    pub fn deinit(self: *ControlFlowGraph) void {
        for (self.successors) |*set| set.deinit(self.allocator);
        self.allocator.free(self.successors);
        self.allocator.free(self.block_leaders);
        self.allocator.free(self.block_of_instruction);
        self.* = undefined;
    }

    pub fn blockIndexOfAddress(self: ControlFlowGraph, leader: u64) ?usize {
        return std.sort.binarySearch(u64, self.block_leaders, leader, struct {
            fn order(key: u64, item: u64) std.math.Order {
                return std.math.order(key, item);
            }
        }.order);
    }

    /// The block containing instruction `instruction_index`.
    pub fn blockOfInstruction(self: ControlFlowGraph, instruction_index: usize) usize {
        return self.blockIndexOfAddress(self.block_of_instruction[instruction_index]).?;
    }

    /// True when every path from the entry to `block` passes through
    /// `dominator` — the singleton case of `setDominates`.
    pub fn dominates(self: ControlFlowGraph, dominator: usize, block: usize) error{OutOfMemory}!bool {
        var singleton = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.block_leaders.len);
        defer singleton.deinit(self.allocator);
        singleton.set(dominator);
        return self.setDominates(singleton, block);
    }

    /// True when `target` is reachable from `from` along any sequence of
    /// edges. Reflexive: a block reaches itself.
    pub fn reaches(self: ControlFlowGraph, from: usize, target: usize) error{OutOfMemory}!bool {
        var visited = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.block_leaders.len);
        defer visited.deinit(self.allocator);
        var worklist: std.ArrayListUnmanaged(usize) = .empty;
        defer worklist.deinit(self.allocator);
        try worklist.append(self.allocator, from);
        visited.set(from);
        while (worklist.pop()) |current| {
            if (current == target) return true;
            var iter = self.successors[current].iterator(.{});
            while (iter.next()) |next| {
                if (visited.isSet(next)) continue;
                visited.set(next);
                try worklist.append(self.allocator, next);
            }
        }
        return false;
    }

    /// True when the SET `blockers` collectively dominates `target`:
    /// every path from the entry to `target` passes through at least one
    /// member. Equivalently, `target` is unreachable from the entry once
    /// the members are removed from the graph — which is how it is
    /// computed here (a forward walk that never expands THROUGH a
    /// member).
    ///
    /// Set-dominance rather than single-block dominance is the property
    /// the guarded-indexing obligation actually needs: optimizers
    /// routinely duplicate a check across several blocks (tail
    /// duplication, jump threading, loop peeling), after which NO single
    /// check block dominates the guarded access even though every path
    /// still runs one of them. Demanding a single dominator would report
    /// a violation for well-guarded code.
    pub fn setDominates(
        self: ControlFlowGraph,
        blockers: std.DynamicBitSetUnmanaged,
        target: usize,
    ) error{OutOfMemory}!bool {
        if (blockers.isSet(target)) return true;
        var visited = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.block_leaders.len);
        defer visited.deinit(self.allocator);
        var worklist: std.ArrayListUnmanaged(usize) = .empty;
        defer worklist.deinit(self.allocator);

        visited.set(0);
        if (!blockers.isSet(0)) try worklist.append(self.allocator, 0);
        while (worklist.pop()) |current| {
            var iter = self.successors[current].iterator(.{});
            while (iter.next()) |next| {
                if (visited.isSet(next)) continue;
                visited.set(next);
                if (next == target) return false;
                // A blocker is reached but never passed through.
                if (blockers.isSet(next)) continue;
                try worklist.append(self.allocator, next);
            }
        }
        return !visited.isSet(target);
    }
};

/// Build the basic-block CFG of a decoded function: split the
/// instruction stream at leaders (the entry, in-function branch targets,
/// and instructions following a terminator) and record each block's
/// successors. Dominance is answered on demand from this graph by
/// `dominates` / `setDominates` rather than precomputed, because the
/// obligation asks about SETS of blocks and a dominator tree answers only
/// the singleton question.
pub fn buildControlFlowGraph(
    allocator: std.mem.Allocator,
    instructions: []const Instruction,
) error{ OutOfMemory, EmptyFunction }!ControlFlowGraph {
    if (instructions.len == 0) return error.EmptyFunction;

    var address_to_index: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer address_to_index.deinit(allocator);
    for (instructions, 0..) |instruction, i| try address_to_index.put(allocator, instruction.address, i);

    // Leaders: the entry, every in-function branch target, and every
    // instruction following a terminator.
    var leader_set: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer leader_set.deinit(allocator);
    try leader_set.put(allocator, instructions[0].address, {});
    for (instructions, 0..) |instruction, i| {
        if (!isTerminator(instruction.mnemonic)) continue;
        if (branchTarget(instruction.operands)) |target| {
            if (address_to_index.contains(target)) try leader_set.put(allocator, target, {});
        }
        if (i + 1 < instructions.len) try leader_set.put(allocator, instructions[i + 1].address, {});
    }

    const leaders = try allocator.alloc(u64, leader_set.count());
    errdefer allocator.free(leaders);
    {
        var iter = leader_set.keyIterator();
        var next: usize = 0;
        while (iter.next()) |key| : (next += 1) leaders[next] = key.*;
    }
    std.mem.sort(u64, leaders, {}, std.sort.asc(u64));

    const block_of_instruction = try allocator.alloc(u64, instructions.len);
    errdefer allocator.free(block_of_instruction);
    var current_leader: u64 = leaders[0];
    for (instructions, 0..) |instruction, i| {
        if (leader_set.contains(instruction.address)) current_leader = instruction.address;
        block_of_instruction[i] = current_leader;
    }

    const successors = try allocator.alloc(std.DynamicBitSetUnmanaged, leaders.len);
    errdefer allocator.free(successors);
    for (successors) |*set| set.* = try std.DynamicBitSetUnmanaged.initEmpty(allocator, leaders.len);
    errdefer for (successors) |*set| set.deinit(allocator);

    for (instructions, 0..) |instruction, i| {
        const from = leaderIndex(leaders, block_of_instruction[i]);
        const fall_through: ?u64 = if (i + 1 < instructions.len) instructions[i + 1].address else null;
        if (isTerminator(instruction.mnemonic)) {
            const conditional = isConditionalBranch(instruction.mnemonic);
            const unconditional = std.mem.eql(u8, instruction.mnemonic, "b");
            if (conditional or unconditional) {
                if (branchTarget(instruction.operands)) |target| {
                    if (address_to_index.get(target)) |target_index| {
                        successors[from].set(leaderIndex(leaders, block_of_instruction[target_index]));
                    }
                }
            }
            // Conditional branches also fall through; `ret`/`br`/`brk`
            // and the unconditional `b` do not.
            if (conditional) {
                if (fall_through) |address| successors[from].set(leaderIndex(leaders, address));
            }
        } else if (fall_through != null and leader_set.contains(fall_through.?)) {
            successors[from].set(leaderIndex(leaders, fall_through.?));
        }
    }

    return .{
        .allocator = allocator,
        .instructions = instructions,
        .block_leaders = leaders,
        .block_of_instruction = block_of_instruction,
        .successors = successors,
    };
}

fn leaderIndex(sorted_leaders: []const u64, address: u64) usize {
    return std.sort.binarySearch(u64, sorted_leaders, address, struct {
        fn order(key: u64, item: u64) std.math.Order {
            return std.math.order(key, item);
        }
    }.order).?;
}

/// The result of discharging the guarded-indexing obligation.
pub const GuardProof = struct {
    /// Index-scaled element-address sites that were found AND proven.
    proven_sites: usize,
    /// The first site that could not be proven, if any.
    unproven_site: ?Instruction,

    pub fn holds(self: GuardProof) bool {
        return self.unproven_site == null and self.proven_sites != 0;
    }
};

/// Discharge the guarded-indexing obligation over a whole function.
///
/// For EVERY index-scaled element-address site (`add xd, xbase, <index>,
/// lsl|uxtw|sxtw #n`), require two families of REJECTING DECISIONS, each
/// of which collectively dominates the site:
///   * sign-bit tests of a 64-bit register `x<r>` (the original-domain
///     `index < 0` decision), and
///   * full-width comparisons of that SAME register `x<r>` against
///     another 64-bit register (the original-domain `index >= len`
///     decision),
/// where `x<r>` must be a register the site's scaled index PROVABLY
/// DERIVES FROM (`collectScaledIndexOriginRegisters`), and a decision
/// counts only if it has an outgoing edge that REACHES a call whose
/// operands contain `abort_call_substring` and from which the
/// element-address site is NOT reachable — the rejecting edge.
///
/// The register-provenance requirement is not a refinement but a
/// soundness condition: a dominating range decision on a register the
/// indexed value does not derive from constrains nothing about the index,
/// so without it the analysis accepts a guard on `x8` as proof for an
/// access scaled on an unrelated `w20`.
///
/// Collective (set) dominance rather than single-block dominance is
/// essential: optimizers duplicate checks across blocks, so a correctly
/// guarded access often has no single dominating check even though every
/// path runs one. What the security contract requires — and what this
/// discharges — is that no path reaches the element address without
/// having passed one of them.
///
/// Together: on every path to the element address the caller's full-width
/// signed index was proven in range first, and the failing decisions go to
/// the abort and never rejoin the access path.
///
/// `proven_sites == 0` means the probe matched nothing; `holds()` treats
/// that as a failure so a vacuous proof can never pass for a real one.
pub fn proveFullWidthGuardDominatesScaledIndexSites(
    graph: *const ControlFlowGraph,
    abort_call_substring: []const u8,
) error{ OutOfMemory, NoAbortCall }!GuardProof {
    var abort_blocks: std.ArrayListUnmanaged(usize) = .empty;
    defer abort_blocks.deinit(graph.allocator);
    for (graph.instructions, 0..) |instruction, i| {
        if (!std.mem.eql(u8, instruction.mnemonic, "bl")) continue;
        if (std.mem.indexOf(u8, instruction.operands, abort_call_substring) == null) continue;
        const block = graph.blockOfInstruction(i);
        for (abort_blocks.items) |existing| {
            if (existing == block) break;
        } else try abort_blocks.append(graph.allocator, block);
    }
    if (abort_blocks.items.len == 0) return error.NoAbortCall;

    var proven_sites: usize = 0;
    for (graph.instructions, 0..) |instruction, i| {
        if (scaledIndexAddressRegister(instruction.mnemonic, instruction.operands) == null) continue;
        if (try siteIsGuarded(graph, i, abort_blocks.items)) {
            proven_sites += 1;
        } else {
            return .{ .proven_sites = proven_sites, .unproven_site = instruction };
        }
    }
    return .{ .proven_sites = proven_sites, .unproven_site = null };
}

fn siteIsGuarded(
    graph: *const ControlFlowGraph,
    site_instruction_index: usize,
    abort_blocks: []const usize,
) error{OutOfMemory}!bool {
    const site_block = graph.blockOfInstruction(site_instruction_index);
    // A site whose scaled register is provably COMPILE-TIME CONSTANT is
    // vacuously guarded: the value is not caller-supplied, so there is no
    // original domain to validate at runtime — the static bounds proof is
    // the compiler's own (a literal out-of-bounds index fails at compile
    // time upstream). Example: `List.get(updated, 1)` lowers to
    // `mov w9, #0x1` feeding the element address; requiring a runtime
    // decision for it would report a violation on correct code.
    if (try scaledIndexIsCompileTimeConstant(graph, site_instruction_index)) return true;
    // The guard is not required to name the site's own scaled register —
    // the value typically arrives through the `view.start + index`
    // adjustment — but it MUST name a register the scaled index provably
    // derives from. Without this restriction a dominating test of an
    // unrelated register would "prove" the site, which is the demonstrated
    // unsoundness the negative controls below pin.
    const origin_registers = try collectScaledIndexOriginRegisters(graph, site_instruction_index, graph.allocator);

    var tried_registers = std.StaticBitSet(32).initEmpty();
    for (graph.instructions) |instruction| {
        if (!std.mem.eql(u8, instruction.mnemonic, "tbnz") and
            !std.mem.eql(u8, instruction.mnemonic, "tbz")) continue;
        const index_register = signBitTestRegister(instruction.operands) orelse continue;
        if (index_register >= 32 or tried_registers.isSet(index_register)) continue;
        if (!origin_registers.isSet(index_register)) continue;
        tried_registers.set(index_register);

        var lower_decisions = try collectRejectingDecisions(graph, site_block, abort_blocks, .sign_bit_test, index_register);
        defer lower_decisions.deinit(graph.allocator);
        if (!try graph.setDominates(lower_decisions, site_block)) continue;

        var upper_decisions = try collectRejectingDecisions(graph, site_block, abort_blocks, .full_width_compare, index_register);
        defer upper_decisions.deinit(graph.allocator);
        if (!try graph.setDominates(upper_decisions, site_block)) continue;

        return true;
    }
    return false;
}

const DecisionKind = enum { sign_bit_test, full_width_compare };

/// Every block that makes decision `kind` on register `x<index_register>`
/// AND has a rejecting edge with respect to `site_block`, as a bitset.
fn collectRejectingDecisions(
    graph: *const ControlFlowGraph,
    site_block: usize,
    abort_blocks: []const usize,
    kind: DecisionKind,
    index_register: u8,
) error{OutOfMemory}!std.DynamicBitSetUnmanaged {
    var decisions = try std.DynamicBitSetUnmanaged.initEmpty(graph.allocator, graph.block_leaders.len);
    errdefer decisions.deinit(graph.allocator);
    for (graph.instructions, 0..) |instruction, i| {
        const matched = switch (kind) {
            .sign_bit_test => blk: {
                if (!std.mem.eql(u8, instruction.mnemonic, "tbnz") and
                    !std.mem.eql(u8, instruction.mnemonic, "tbz")) break :blk false;
                break :blk (signBitTestRegister(instruction.operands) orelse continue) == index_register;
            },
            .full_width_compare => (fullWidthCompareRegister(instruction.mnemonic, instruction.operands) orelse continue) == index_register,
        };
        if (!matched) continue;
        const block = graph.blockOfInstruction(i);
        if (decisions.isSet(block)) continue;
        if (!try blockHasRejectingEdge(graph, block, site_block, abort_blocks)) continue;
        decisions.set(block);
    }
    return decisions;
}

/// A block has a REJECTING edge when one of its outgoing edges reaches an
/// abort block and cannot reach the guarded site.
fn blockHasRejectingEdge(
    graph: *const ControlFlowGraph,
    decision_block: usize,
    site_block: usize,
    abort_blocks: []const usize,
) error{OutOfMemory}!bool {
    var iter = graph.successors[decision_block].iterator(.{});
    while (iter.next()) |edge| {
        if (try graph.reaches(edge, site_block)) continue;
        for (abort_blocks) |abort_block| {
            if (try graph.reaches(edge, abort_block)) return true;
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests. The fixtures are trimmed real `otool -tv` output from Zap binaries
// (addresses rebased for readability), so the parser is pinned against the
// disassembler's ACTUAL formatting — tabs, `#0x3f` bit positions, `; symbol
// stub for:` comments — rather than an idealized shape.
// ---------------------------------------------------------------------------

/// The guarded shape: sign-bit test, then a full-width compare, then the
/// element address; both decisions reject into the canonical abort.
const guarded_listing =
    "binary:\n" ++
    "(__TEXT,__text) section\n" ++
    "_prog.main:\n" ++
    "0000000100000000\tsub\tsp, sp, #0x10\n" ++
    "0000000100000004\ttbnz\tx8, #0x3f, 0x100000020\n" ++
    "0000000100000008\tmov\tw10, w10\n" ++
    "000000010000000c\tcmp\tx8, x10\n" ++
    "0000000100000010\tb.ge\t0x100000020\n" ++
    "0000000100000014\tadd\tx8, x11, w8, uxtw #3\n" ++
    "0000000100000018\tldr\tx1, [x8, #0x10]\n" ++
    "000000010000001c\tret\n" ++
    "0000000100000020\tbl\t_zap_runtime.Kernel.raise_with_kind\n" ++
    "_prog.next:\n" ++
    "0000000100000024\tret\n";

test "aarch64_cfg: the guarded shape discharges the obligation" {
    const allocator = std.testing.allocator;
    const instructions = try parseListing(allocator, guarded_listing, "_prog.main");
    defer allocator.free(instructions);
    // Decoding stops at the NEXT label: the trailing `_prog.next` body is
    // not part of the analyzed function.
    try std.testing.expectEqual(@as(usize, 9), instructions.len);

    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(proof.holds());
    try std.testing.expectEqual(@as(usize, 1), proof.proven_sites);
}

test "aarch64_cfg: a narrowed 32-bit compare does not discharge the obligation" {
    // The P0-03 defect shape: the range decision is made on a NARROWED
    // 32-bit view (`cmp w8, w10`) rather than the caller's full-width
    // value, so an index at or beyond 2^32 passes a check it should fail.
    // The listing is otherwise identical to the guarded one.
    const allocator = std.testing.allocator;
    const narrowed_listing = try std.mem.replaceOwned(u8, allocator, guarded_listing, "cmp\tx8, x10", "cmp\tw8, w10");
    defer allocator.free(narrowed_listing);

    const instructions = try parseListing(allocator, narrowed_listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
    try std.testing.expect(proof.unproven_site != null);
    try std.testing.expectEqualStrings("add", proof.unproven_site.?.mnemonic);
}

test "aarch64_cfg: a check duplicated across arms still discharges the obligation" {
    // The shape real optimized code takes (observed in every ReleaseFast
    // and ReleaseSmall Zap binary examined): the receiver is classified
    // first, and the SIGN-BIT test is duplicated into each arm before the
    // arms converge on the shared full-width compare. NO single sign-bit
    // block dominates the element address, yet every path runs one — so
    // the access is fully guarded. Demanding a single dominator would
    // report a false violation here, which is why the obligation is
    // stated as collective (set) dominance.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tcbz\tx11, 0x100000010\n" ++ // classify receiver
        "0000000100000004\tmov\tw10, w9\n" ++ // arm A
        "0000000100000008\ttbz\tx8, #0x3f, 0x100000018\n" ++ // sign test (copy 1)
        "000000010000000c\tb\t0x100000028\n" ++
        "0000000100000010\tmov\tw10, #0x0\n" ++ // arm B
        "0000000100000014\ttbnz\tx8, #0x3f, 0x100000028\n" ++ // sign test (copy 2)
        "0000000100000018\tcmp\tx8, x10\n" ++ // shared upper-bound check
        "000000010000001c\tb.ge\t0x100000028\n" ++
        "0000000100000020\tadd\tx8, x11, w8, uxtw #3\n" ++
        "0000000100000024\tret\n" ++
        "0000000100000028\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    // Neither sign-bit block dominates the element address on its own...
    const site_block = graph.blockIndexOfAddress(0x100000020).?;
    const first_sign_block = graph.blockIndexOfAddress(0x100000004).?;
    const second_sign_block = graph.blockIndexOfAddress(0x100000010).?;
    try std.testing.expect(!try graph.dominates(first_sign_block, site_block));
    try std.testing.expect(!try graph.dominates(second_sign_block, site_block));

    // ...but together they do, so the obligation is discharged.
    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(proof.holds());
    try std.testing.expectEqual(@as(usize, 1), proof.proven_sites);
}

test "aarch64_cfg: a check missing from ONE duplicated arm fails the obligation" {
    // The same duplicated shape as above with arm B's sign-bit test
    // deleted: one path reaches the element address without the
    // lower-bound decision. Set-dominance must be strict enough to catch
    // exactly this — it is the difference between "checks exist" and "no
    // path escapes them".
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tcbz\tx11, 0x100000010\n" ++
        "0000000100000004\tmov\tw10, w9\n" ++
        "0000000100000008\ttbz\tx8, #0x3f, 0x100000018\n" ++
        "000000010000000c\tb\t0x100000028\n" ++
        "0000000100000010\tmov\tw10, #0x0\n" ++
        "0000000100000014\tnop\n" ++ // arm B's sign test is GONE
        "0000000100000018\tcmp\tx8, x10\n" ++
        "000000010000001c\tb.ge\t0x100000028\n" ++
        "0000000100000020\tadd\tx8, x11, w8, uxtw #3\n" ++
        "0000000100000024\tret\n" ++
        "0000000100000028\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
    try std.testing.expect(proof.unproven_site != null);
}

test "aarch64_cfg: a decision that does not dominate the site fails the obligation" {
    // The compare is moved onto the rejecting side of the sign-bit test,
    // so it guards only one path and does not dominate the element
    // address. Dominance — not mere presence — is the property.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\ttbnz\tx8, #0x3f, 0x100000010\n" ++
        "0000000100000004\tadd\tx8, x11, x8, lsl #3\n" ++
        "0000000100000008\tldr\tx1, [x8, #0x10]\n" ++
        "000000010000000c\tret\n" ++
        "0000000100000010\tcmp\tx8, x10\n" ++
        "0000000100000014\tb.ge\t0x100000018\n" ++
        "0000000100000018\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
}

test "aarch64_cfg: a rejecting edge that rejoins the access path fails the obligation" {
    // The sign-bit test's "failing" edge falls back into the element
    // access instead of aborting, so the check decides nothing. The
    // obligation requires the failing edge to reach the abort and NOT
    // reach the site.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\ttbnz\tx8, #0x3f, 0x100000008\n" ++
        "0000000100000004\tcmp\tx8, x10\n" ++
        "0000000100000008\tadd\tx8, x11, x8, lsl #3\n" ++
        "000000010000000c\tldr\tx1, [x8, #0x10]\n" ++
        "0000000100000010\tret\n" ++
        "0000000100000014\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
}

test "aarch64_cfg: a listing with no element-address site is a vacuous proof, not a pass" {
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\ttbnz\tx8, #0x3f, 0x100000008\n" ++
        "0000000100000004\tret\n" ++
        "0000000100000008\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expectEqual(@as(usize, 0), proof.proven_sites);
    try std.testing.expect(proof.unproven_site == null);
    // Nothing was checked, so nothing is proven.
    try std.testing.expect(!proof.holds());
}

test "aarch64_cfg: a listing with no abort call is reported rather than silently passing" {
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tadd\tx8, x11, x8, lsl #3\n" ++
        "0000000100000004\tret\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    try std.testing.expectError(
        error.NoAbortCall,
        proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind"),
    );
}

test "aarch64_cfg: branch targets ignore hex inside disassembler comments" {
    // `b 0x100083374 ; symbol stub for: _write` — the comment's text must
    // not be mistaken for the destination, and the destination of a
    // three-operand `tbnz` is its LAST operand, not the bit position.
    try std.testing.expectEqual(@as(?u64, 0x100083374), branchTarget("0x100083374 ; symbol stub for: _write"));
    try std.testing.expectEqual(@as(?u64, 0x10007fddc), branchTarget("x8, #0x3f, 0x10007fddc"));
    try std.testing.expectEqual(@as(?u64, 0x10007fb88), branchTarget("0x10007fb88"));
    // No address token at all — e.g. the indirect `br x9`.
    try std.testing.expectEqual(@as(?u64, null), branchTarget("x9"));
}

test "aarch64_cfg: instruction predicates accept the real spellings and reject narrowed ones" {
    try std.testing.expectEqual(@as(?u8, 8), signBitTestRegister("x8, #0x3f, 0x10007fddc"));
    // A 32-bit sign test is a test of the NARROWED value, not the
    // caller's, so it is not a witness.
    try std.testing.expectEqual(@as(?u8, null), signBitTestRegister("w8, #0x1f, 0x10007fddc"));
    // Bit 0 is a flag test (`tbnz w8, #0x0`), not a sign test.
    try std.testing.expectEqual(@as(?u8, null), signBitTestRegister("x8, #0x0, 0x10007fddc"));

    try std.testing.expectEqual(@as(?u8, 22), fullWidthCompareRegister("cmp", "x22, x8"));
    try std.testing.expectEqual(@as(?u8, null), fullWidthCompareRegister("cmp", "w21, w8"));
    try std.testing.expectEqual(@as(?u8, null), fullWidthCompareRegister("cmp", "x8, #0x2"));
    try std.testing.expectEqual(@as(?u8, null), fullWidthCompareRegister("add", "x8, x9, x10"));

    try std.testing.expectEqual(@as(?u8, 8), scaledIndexAddressRegister("add", "x8, x11, w8, uxtw #3"));
    try std.testing.expectEqual(@as(?u8, 22), scaledIndexAddressRegister("add", "x9, x21, x22, lsl #3"));
    try std.testing.expectEqual(@as(?u8, 8), scaledIndexAddressRegister("add", "x8, x10, w8, sxtw #2"));
    try std.testing.expectEqual(@as(?u8, null), scaledIndexAddressRegister("add", "x8, x8, #0x8"));
    try std.testing.expectEqual(@as(?u8, null), scaledIndexAddressRegister("str", "x19, [x9, w21, uxtw #3]"));
}

test "aarch64_cfg: a guard on an UNRELATED register does not prove the site" {
    // PERMANENT NEGATIVE CONTROL (critic-demonstrated unsoundness #1).
    //
    // An earlier revision of this analysis located the guarding decisions
    // by scanning the whole function for ANY register carrying a
    // dominating sign-bit test, discarding the register the site actually
    // scales on. This listing is the counterexample: `x8` is fully and
    // correctly guarded — dominating sign-bit test, dominating full-width
    // compare, both rejecting into the canonical abort — but the element
    // address is scaled on `x20`, a value LOADED from memory that the
    // guard says nothing about. The old code reported this as proven.
    //
    // `x20`'s defining instruction is a load, which terminates the
    // backward provenance walk, so `x8` is not in the site's origin set
    // and no guard can vouch for it.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tldr\tx20, [x19, #0x20]\n" ++ // the ACTUAL index: unguarded
        "0000000100000004\ttbnz\tx8, #0x3f, 0x100000018\n" ++ // guards x8...
        "0000000100000008\tcmp\tx8, x10\n" ++ // ...fully...
        "000000010000000c\tb.ge\t0x100000018\n" ++ // ...and rejectingly
        "0000000100000010\tadd\tx9, x11, x20, lsl #3\n" ++ // but indexes on x20
        "0000000100000014\tret\n" ++
        "0000000100000018\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    // The guarded register is genuinely guarded — the failure is not that
    // the decisions are missing or non-dominating, but that they decide a
    // DIFFERENT value than the one being indexed.
    const site_index = 4;
    const origins = try collectScaledIndexOriginRegisters(&graph, site_index, std.testing.allocator);
    try std.testing.expect(origins.isSet(20));
    try std.testing.expect(!origins.isSet(8));

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
    try std.testing.expect(proof.unproven_site != null);
    try std.testing.expectEqualStrings("x9, x11, x20, lsl #3", proof.unproven_site.?.operands);
}

test "aarch64_cfg: a guarded site does not vouch for a narrowed sibling site" {
    // PERMANENT NEGATIVE CONTROL (critic-demonstrated unsoundness #2).
    //
    // Two element accesses in one function: the first is correctly guarded
    // in the full 64-bit domain, the second is guarded only by a NARROWED
    // 32-bit compare (`cmp w21, w10`) — the exact P0-03 defect shape, on a
    // second index. A whole-function search that stops at the first
    // satisfying register can be satisfied by the good site's guard and
    // pass the bad one. The obligation is per-site and per-register, so
    // the second site must still be reported.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        // --- site 1: fully guarded on x8 ---
        "0000000100000000\ttbnz\tx8, #0x3f, 0x100000030\n" ++
        "0000000100000004\tcmp\tx8, x10\n" ++
        "0000000100000008\tb.ge\t0x100000030\n" ++
        "000000010000000c\tadd\tx9, x11, x8, lsl #3\n" ++
        "0000000100000010\tldr\tx1, [x9, #0x10]\n" ++
        // --- site 2: a DIFFERENT index, 32-bit compare only ---
        "0000000100000014\tldr\tx21, [x19, #0x28]\n" ++
        "0000000100000018\tcmp\tw21, w10\n" ++
        "000000010000001c\tb.ge\t0x100000030\n" ++
        "0000000100000020\tadd\tx9, x11, w21, uxtw #3\n" ++
        "0000000100000024\tldr\tx2, [x9, #0x10]\n" ++
        "0000000100000028\tret\n" ++
        "0000000100000030\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
    // The FIRST site was genuinely proven before the second was rejected,
    // so this is not an analysis that simply fails everything.
    try std.testing.expectEqual(@as(usize, 1), proof.proven_sites);
    try std.testing.expect(proof.unproven_site != null);
    try std.testing.expectEqualStrings("x9, x11, w21, uxtw #3", proof.unproven_site.?.operands);
}

test "aarch64_cfg: a decoy definition on a non-reaching path does not pull its source into the origin set" {
    // PERMANENT NEGATIVE CONTROL (critic-demonstrated unsoundness #3a).
    //
    // Mechanism: a provenance walk over the LINEAR INSTRUCTION STREAM has
    // no notion of which definitions REACH the site. Here the site's
    // scaled register w8 has its reaching definition at the head
    // (`ldr w8, [x19, #0x20]` — unguarded caller data). A decoy
    // `add w8, w9, w21` sits textually between the load and the site but
    // on a block that BRANCHES AWAY (0x14 -> 0x28, never reaching 0x20).
    // The linear walk stopped at the decoy and pulled the guarded x21
    // into the origin set, certifying the unguarded load. The CFG-aware
    // walk follows real predecessor edges, so the decoy is never visited
    // and the load kills w8's provenance.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tldr\tw8, [x19, #0x20]\n" ++
        "0000000100000004\ttbnz\tx21, #0x3f, 0x100000030\n" ++
        "0000000100000008\tcmp\tx21, x10\n" ++
        "000000010000000c\tb.ge\t0x100000030\n" ++
        "0000000100000010\tcbz\tx11, 0x100000020\n" ++
        "0000000100000014\tadd\tw8, w9, w21\n" ++
        "0000000100000018\tb\t0x100000028\n" ++
        "000000010000001c\tnop\n" ++
        "0000000100000020\tadd\tx8, x12, w8, uxtw #3\n" ++
        "0000000100000024\tret\n" ++
        "0000000100000028\tret\n" ++
        "0000000100000030\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    // The decoy block (0x14) genuinely does NOT reach the site block
    // (0x20) — the precondition that makes the linear scan wrong.
    const decoy_block = graph.blockIndexOfAddress(0x100000014).?;
    const site_block = graph.blockIndexOfAddress(0x100000020).?;
    try std.testing.expect(!try graph.reaches(decoy_block, site_block));

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
    try std.testing.expect(proof.unproven_site != null);
    try std.testing.expectEqualStrings("x8, x12, w8, uxtw #3", proof.unproven_site.?.operands);
}

test "aarch64_cfg: a guard derived on one path only does not vouch for the shared site's other path" {
    // PERMANENT NEGATIVE CONTROL (critic-demonstrated unsoundness #3b).
    //
    // Mechanism: the same linear-scan defect generalized one step. The
    // shared site's scaled register w8 is defined on BOTH diamond arms:
    // arm B (0x20) with a bare unguarded LOAD, arm A (0x28) with
    // `add w8, w9, w21` — a transparent chain to the guarded x21. A guard
    // on x21 vouches only for the value w8 carries on arm A; on arm B the
    // site sees raw caller data. Because one reaching definition of w8 is
    // a load, w8 is tainted and no guard on its transparent-path sources
    // can prove the site.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\ttbnz\tx21, #0x3f, 0x100000040\n" ++
        "0000000100000004\tcmp\tx21, x10\n" ++
        "0000000100000008\tb.ge\t0x100000040\n" ++
        "000000010000000c\tcbz\tx11, 0x100000020\n" ++
        "0000000100000010\tb\t0x100000028\n" ++
        "0000000100000014\tnop\n" ++
        "0000000100000018\tnop\n" ++
        "000000010000001c\tnop\n" ++
        "0000000100000020\tldr\tw8, [x19, #0x20]\n" ++
        "0000000100000024\tb\t0x10000002c\n" ++
        "0000000100000028\tadd\tw8, w9, w21\n" ++
        "000000010000002c\tadd\tx8, x12, w8, uxtw #3\n" ++
        "0000000100000030\tldr\tx1, [x8, #0x10]\n" ++
        "0000000100000034\tret\n" ++
        "0000000100000040\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
    try std.testing.expect(proof.unproven_site != null);
    try std.testing.expectEqualStrings("x8, x12, w8, uxtw #3", proof.unproven_site.?.operands);
}

test "aarch64_cfg: provenance follows the real view-start adjustment" {
    // The register flow of an ACTUAL optimized Zap binary (trimmed from
    // the ReleaseSmall `RootProcessTrampoline` listing of the R3 proof
    // program). The guard is on `x21`, but the site scales on `w8`, which
    // is `view.start + index` — `add w8, w9, w21`. The guarded value
    // reaches the site through ARITHMETIC, not a copy.
    //
    // This is why the provenance walk must traverse register arithmetic:
    // a copy-only alias set would report a false violation on this,
    // correct, emitted code. It pins the positive direction of the same
    // mechanism the two adversarial controls above pin negatively.
    // The receiver-classification arms each carry their own copy of the
    // sign-bit test and converge on the shared full-width compare, which
    // is the layout the real listing has.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tldr\tw8, [x20, #0x8]\n" ++ // classify receiver
        "0000000100000004\tcbz\tw8, 0x100000020\n" ++ // -> arm B
        "0000000100000008\tmov\tw9, #0x0\n" ++ // arm A: view.start
        "000000010000000c\tmov\tw8, #-0x1\n" ++ // arm A: view.len
        "0000000100000010\tmov\tx10, x20\n" ++ // arm A: base
        "0000000100000014\ttbnz\tx21, #0x3f, 0x100000040\n" ++ // sign test (copy 1)
        "0000000100000018\tb\t0x100000028\n" ++
        "0000000100000020\tmov\tw9, #0x0\n" ++ // arm B
        "0000000100000024\ttbnz\tx21, #0x3f, 0x100000040\n" ++ // sign test (copy 2)
        "0000000100000028\tmov\tw8, w8\n" ++ // shared: widen len
        "000000010000002c\tcmp\tx21, x8\n" ++ // shared full-width compare
        "0000000100000030\tb.ge\t0x100000040\n" ++
        "0000000100000034\tadd\tw8, w9, w21\n" ++ // view.start + index
        "0000000100000038\tadd\tx8, x10, w8, uxtw #3\n" ++
        "000000010000003c\tret\n" ++
        "0000000100000040\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    // The site scales on w8; the guarded x21 is reachable through the
    // `add w8, w9, w21` adjustment, so it IS a legitimate origin.
    const site_index = 13;
    try std.testing.expectEqualStrings("x8, x10, w8, uxtw #3", graph.instructions[site_index].operands);
    const origins = try collectScaledIndexOriginRegisters(&graph, site_index, std.testing.allocator);
    try std.testing.expect(origins.isSet(8));
    try std.testing.expect(origins.isSet(21));

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(proof.holds());
    try std.testing.expectEqual(@as(usize, 1), proof.proven_sites);
}

test "aarch64_cfg: a guard does not vouch for a value copied across a clobbering call" {
    // PERMANENT NEGATIVE CONTROL (self-review finding, call-clobber cut).
    //
    // Mechanism: the guard tests x9 — a CALLER-SAVED register — before a
    // call, and the site's scaled register w12 is copied from w9 AFTER
    // the call. The callee may have written x9, so the pre-call `mov
    // w9, w21` does not reach the copy: the value at the site is not the
    // guarded value. A provenance walk that follows transparent copies
    // across a call for x0–x18 links the site to the guarded chain and
    // manufactures a pass. The call-clobber cut severs it.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tmov\tw9, w21\n" ++
        "0000000100000004\ttbnz\tx9, #0x3f, 0x100000030\n" ++
        "0000000100000008\tcmp\tx9, x10\n" ++
        "000000010000000c\tb.ge\t0x100000030\n" ++
        "0000000100000010\tbl\t_zap_runtime.Kernel.process_title\n" ++
        "0000000100000014\tmov\tw12, w9\n" ++
        "0000000100000018\tadd\tx8, x11, w12, uxtw #3\n" ++
        "000000010000001c\tldr\tx1, [x8, #0x10]\n" ++
        "0000000100000020\tret\n" ++
        "0000000100000030\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    const proof = try proveFullWidthGuardDominatesScaledIndexSites(&graph, "Kernel.raise_with_kind");
    try std.testing.expect(!proof.holds());
    try std.testing.expect(proof.unproven_site != null);
    try std.testing.expectEqualStrings("x8, x11, w12, uxtw #3", proof.unproven_site.?.operands);

    // The honest side: the same shape with the guard AFTER the call (or
    // the index in a callee-saved register x19+) keeps its proof. Here
    // the copy target w12 is defined between the call and the site from
    // a callee-saved source whose reaching definition is the guarded
    // transparent chain — the call never sits between the guard and the
    // copy.
    const surviving_listing =
        "_prog.main:\n" ++
        "0000000100000000\tmov\tw19, w21\n" ++
        "0000000100000004\ttbnz\tx19, #0x3f, 0x100000030\n" ++
        "0000000100000008\tcmp\tx19, x10\n" ++
        "000000010000000c\tb.ge\t0x100000030\n" ++
        "0000000100000010\tbl\t_zap_runtime.Kernel.process_title\n" ++
        "0000000100000014\tmov\tw12, w19\n" ++
        "0000000100000018\tadd\tx8, x11, w12, uxtw #3\n" ++
        "000000010000001c\tldr\tx1, [x8, #0x10]\n" ++
        "0000000100000020\tret\n" ++
        "0000000100000030\tbl\t_zap_runtime.Kernel.raise_with_kind\n";
    const surviving_instructions = try parseListing(allocator, surviving_listing, "_prog.main");
    defer allocator.free(surviving_instructions);
    var surviving_graph = try buildControlFlowGraph(allocator, surviving_instructions);
    defer surviving_graph.deinit();
    const surviving_proof = try proveFullWidthGuardDominatesScaledIndexSites(&surviving_graph, "Kernel.raise_with_kind");
    try std.testing.expect(surviving_proof.holds());
}

test "aarch64_cfg: a compile-time constant index is vacuously proven; a mixed constant/load path is not" {
    // The obligation validates CALLER-SUPPLIED indices. A literal index
    // (`List.get(updated, 1)` lowering to `mov w9, #0x1`) has no caller
    // domain to validate at runtime — the static bounds proof belongs to
    // the compiler's own compile-time checking, not to a runtime decision
    // the optimizer correctly elided. The first listing pins the constant
    // case as PROVEN. The second keeps the honest side: one path defines
    // the index by an immediate, the other by an unguarded load — the
    // load path is caller data and must still be reported.
    const allocator = std.testing.allocator;
    const constant_listing =
        "_prog.main:\n" ++
        "0000000100000000\tmov\tw9, #0x1\n" ++
        "0000000100000004\tmov\tx21, x20\n" ++
        "0000000100000008\tadd\tx8, x21, w9, uxtw #3\n" ++
        "000000010000000c\tldr\tx1, [x8, #0x10]\n" ++
        "0000000100000010\tret\n" ++
        "0000000100000014\tbl\t_zap_runtime.Kernel.raise_with_kind\n";
    const mixed_listing =
        "_prog.main:\n" ++
        "0000000100000000\tcbz\tx11, 0x100000010\n" ++
        "0000000100000004\tmov\tw9, #0x1\n" ++
        "0000000100000008\tb\t0x100000014\n" ++
        "000000010000000c\tnop\n" ++
        "0000000100000010\tldr\tw9, [x19, #0x20]\n" ++
        "0000000100000014\tmov\tx21, x20\n" ++
        "0000000100000018\tadd\tx8, x21, w9, uxtw #3\n" ++
        "000000010000001c\tldr\tx1, [x8, #0x10]\n" ++
        "0000000100000020\tret\n" ++
        "0000000100000024\tbl\t_zap_runtime.Kernel.raise_with_kind\n";

    const constant_instructions = try parseListing(allocator, constant_listing, "_prog.main");
    defer allocator.free(constant_instructions);
    var constant_graph = try buildControlFlowGraph(allocator, constant_instructions);
    defer constant_graph.deinit();
    const constant_proof = try proveFullWidthGuardDominatesScaledIndexSites(&constant_graph, "Kernel.raise_with_kind");
    try std.testing.expect(constant_proof.holds());

    const mixed_instructions = try parseListing(allocator, mixed_listing, "_prog.main");
    defer allocator.free(mixed_instructions);
    var mixed_graph = try buildControlFlowGraph(allocator, mixed_instructions);
    defer mixed_graph.deinit();
    const mixed_proof = try proveFullWidthGuardDominatesScaledIndexSites(&mixed_graph, "Kernel.raise_with_kind");
    try std.testing.expect(!mixed_proof.holds());
    try std.testing.expect(mixed_proof.unproven_site != null);
}

test "aarch64_cfg: definition and source operands are classified per instruction family" {
    // Which operand a mnemonic WRITES decides where a backward provenance
    // walk stops. Misclassifying `cmp`'s first operand as a definition
    // would sever a live value's provenance at every compare; missing
    // `ldp`'s SECOND destination would let the walk run past it to an
    // older, unrelated definition and widen the accepted guard set.
    try std.testing.expect(definedRegisters("cmp", "x8, x10").count() == 0);
    try std.testing.expect(definedRegisters("str", "x19, [x9, w21, uxtw #3]").count() == 0);
    try std.testing.expect(definedRegisters("stp", "x28, x27, [sp, #0xb0]").count() == 0);
    try std.testing.expect(definedRegisters("b.ge", "0x100000020").count() == 0);
    try std.testing.expect(definedRegisters("ret", "").count() == 0);

    const single = definedRegisters("add", "x8, x11, w8, uxtw #3");
    try std.testing.expect(single.isSet(8) and single.count() == 1);
    // `subs` writes its destination in addition to the flags.
    const flag_setting = definedRegisters("subs", "w10, w10, w9");
    try std.testing.expect(flag_setting.isSet(10) and flag_setting.count() == 1);
    // The paired load writes BOTH.
    const paired = definedRegisters("ldp", "x28, x27, [sp, #0xb0]");
    try std.testing.expect(paired.isSet(28) and paired.isSet(27) and paired.count() == 2);

    // Sources exclude the destination(s) and the memory-operand base.
    const add_sources = sourceRegisters("add", "x8, x11, w8, uxtw #3");
    try std.testing.expect(add_sources.isSet(11) and add_sources.isSet(8));
    const cmp_sources = sourceRegisters("cmp", "x22, x8");
    try std.testing.expect(cmp_sources.isSet(22) and cmp_sources.isSet(8));
    const paired_sources = sourceRegisters("ldp", "x28, x27, [sp, #0xb0]");
    try std.testing.expect(!paired_sources.isSet(28) and !paired_sources.isSet(27));
}

test "aarch64_cfg: dominators are solved over a diamond with a loop back-edge" {
    // A shape the straight-line fixtures do not cover: a diamond whose
    // join block loops back to the head. The fixpoint must converge and
    // the head must dominate every block.
    const allocator = std.testing.allocator;
    const listing =
        "_prog.main:\n" ++
        "0000000100000000\tcbz\tx0, 0x100000008\n" ++ // head: -> 0x08, 0x04
        "0000000100000004\tb\t0x10000000c\n" ++ // left  -> join
        "0000000100000008\tb\t0x10000000c\n" ++ // right -> join
        "000000010000000c\tcbnz\tx1, 0x100000000\n" ++ // join -> head (back-edge), 0x10
        "0000000100000010\tret\n";

    const instructions = try parseListing(allocator, listing, "_prog.main");
    defer allocator.free(instructions);
    var graph = try buildControlFlowGraph(allocator, instructions);
    defer graph.deinit();

    try std.testing.expectEqual(@as(usize, 5), graph.block_leaders.len);
    const head = graph.blockIndexOfAddress(0x100000000).?;
    const left = graph.blockIndexOfAddress(0x100000004).?;
    const right = graph.blockIndexOfAddress(0x100000008).?;
    const join = graph.blockIndexOfAddress(0x10000000c).?;
    const exit = graph.blockIndexOfAddress(0x100000010).?;

    for ([_]usize{ head, left, right, join, exit }) |block| {
        try std.testing.expect(try graph.dominates(head, block));
    }
    // Neither arm dominates the join — the other arm bypasses it.
    try std.testing.expect(!try graph.dominates(left, join));
    try std.testing.expect(!try graph.dominates(right, join));
    // The join dominates the exit, and the back-edge makes the head
    // reachable from the join.
    try std.testing.expect(try graph.dominates(join, exit));
    try std.testing.expect(try graph.reaches(join, head));
    try std.testing.expect(!try graph.reaches(exit, head));
}

