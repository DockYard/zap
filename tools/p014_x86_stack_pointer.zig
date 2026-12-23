//! What x86 code does to the stack pointer, read from a listing of
//! `llvm-objdump -d`: the decoder of the stack probing gate for x86 and x86_64,
//! and the cells that hold it to what the compiler emits there.
//!
//! No concurrency kernel for x86 is built or read at present, only the functions
//! of `p014_x86_corpus.zig`. AArch64 has an analysis of its own,
//! `p014_stack_depth.zig`.

const std = @import("std");
const stack_depth = @import("p014_stack_depth.zig");

/// The minimum guard length across supported targets, and therefore the
/// maximum admissible unprobed SP step.
const probe_stride_bytes: u64 = stack_depth.guard_length;

/// The corpus functions, compiled for x86 and x86_64 processors that spell the
/// same frames differently, disassembled by build.zig, which has the list.
const corpus_listing = @embedFile("x86-corpus");

/// Every instruction line from every corpus variant, plus the
/// non-vacuity signals the anti-vacuity cell checks so a corpus that
/// silently stopped containing SP writes fails loudly.
const SpWriteCorpus = struct {
    text: []u8,
    /// How many SP writes the corpus is required to contain. A corpus
    /// that produced fewer than this stopped exercising the decoder,
    /// and a clean sweep over it would mean nothing.
    minimum_expected_writes: usize,
    saw_lea_into_stack_pointer: bool,
    saw_sub_into_stack_pointer: bool,
    saw_install_into_stack_pointer: bool,
};

/// Reads the corpus functions out of the listing.
fn readSpWriteCorpus(allocator: std.mem.Allocator) !SpWriteCorpus {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(allocator);
    try appendCorpusFunctions(allocator, &text, corpus_listing);

    const owned = try text.toOwnedSlice(allocator);
    errdefer allocator.free(owned);

    var saw_lea = false;
    var saw_sub = false;
    var saw_install = false;
    // The non-vacuity signals, read from the corpus that was actually
    // produced rather than from what the variants were meant to produce.
    var line_iter = std.mem.splitScalar(u8, owned, '\n');
    var write_count: usize = 0;
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const parts = splitInstruction(line) orelse continue;
        const field_count = operandFieldCount(parts.operands);
        if (field_count < 2) continue;
        var field_iter = operandFields(parts.operands);
        var last_field: []const u8 = "";
        while (field_iter.next()) |field| last_field = field;
        if (!isX86StackPointer(std.mem.trim(u8, last_field, " \t\r"))) continue;
        if (x86MnemonicWritesNothing(parts.mnemonic)) continue;
        write_count += 1;

        if (std.mem.startsWith(u8, parts.mnemonic, "lea")) saw_lea = true;
        if (std.mem.startsWith(u8, parts.mnemonic, "sub")) saw_sub = true;
        if (movIntoStackPointerSource(line) != null) saw_install = true;
    }

    return .{
        .text = owned,
        // One SP write per object is the floor, and every real build emits
        // many more. The cell's job is to catch a corpus that stopped
        // producing SP writes at all, not to pin a number that shifts with
        // every LLVM version.
        .minimum_expected_writes = std.mem.count(u8, corpus_listing, ":\tfile format "),
        .saw_lea_into_stack_pointer = saw_lea,
        .saw_sub_into_stack_pointer = saw_sub,
        .saw_install_into_stack_pointer = saw_install,
    };
}
/// Append only the CORPUS FUNCTIONS' listing lines — those under a
/// label whose symbol starts with `p014Corpus` — to `text`.
///
/// The scoping is not cosmetic and not a way to make the cell easier to
/// pass. `objdump -d` disassembles a section by LINEAR SWEEP: it decodes
/// from the section start straight through, with no model of where
/// instructions actually begin. Any constant data the compiler places in
/// `.text` — jump tables, string literals, alignment padding — is
/// decoded as if it were code, and x86's dense variable-length encoding
/// means arbitrary bytes decode into SOMETHING. Observed here, from the
/// UTF-8 bytes of a panic message inside a Debug std function:
///
///     26edc: 69 64 20 65 6e 75 6d 20   imull $0x206d756e, 0x65(%rax,%riz), %esp
///                                       ^ the ASCII of "id enum "
///
/// That "instruction" is not in the program. No processor will execute
/// it, because control never enters mid-literal. Auditing it would mean
/// demanding the decoder classify text that happens to sit in a code
/// section, which is a question about objdump rather than about stack
/// safety — and answering it would mean either weakening the cell with
/// blanket exclusions or adding decoder arms for instructions no
/// compiler emits.
///
/// The corpus functions are compiler-emitted code end to end, so every
/// line under their labels IS an instruction. That is the population
/// whose SP writes the gate must account for, and restricting to it
/// keeps the cell's demand exact: every real SP write is claimed.
///
/// The restriction cannot hide a real finding, because the round-4
/// defect was found in exactly this population — the `leaq
/// -0x18000(%rsp), %rsp` the cell now audits is emitted INSIDE
/// `p014CorpusFixedDeep`.
fn appendCorpusFunctions(
    allocator: std.mem.Allocator,
    text: *std.ArrayListUnmanaged(u8),
    listing: []const u8,
) !void {
    var inside_corpus_function = false;
    var line_iter = std.mem.splitScalar(u8, listing, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        // An ELF label line: `0000000000000000 <p014CorpusFixedDeep>:`.
        if (std.mem.indexOfScalar(u8, line, '<')) |open| {
            if (std.mem.indexOfScalarPos(u8, line, open, '>')) |close| {
                if (std.mem.endsWith(u8, line, ">:")) {
                    const qualified = line[open + 1 .. close];
                    // Symbols carry a module prefix in most builds
                    // (`p014_sp_write_corpus.p014CorpusFixedDeep`) and
                    // none in others (ReleaseSmall drops it). Match on
                    // the trailing component so both spellings resolve.
                    const symbol = if (std.mem.lastIndexOfScalar(u8, qualified, '.')) |dot|
                        qualified[dot + 1 ..]
                    else
                        qualified;
                    inside_corpus_function = std.mem.startsWith(u8, symbol, "p014Corpus");
                    if (inside_corpus_function) {
                        try text.appendSlice(allocator, line);
                        try text.append(allocator, '\n');
                    }
                    continue;
                }
            }
        }
        if (!inside_corpus_function) continue;
        try text.appendSlice(allocator, line);
        try text.append(allocator, '\n');
    }
}

/// Whether SOME arm of the analysis claims this SP write.
///
/// "Claims" means the arm reaches a CONCLUSION about the instruction,
/// not merely that some function returns non-null on it. The distinction
/// is the whole value of the anti-vacuity cell, and getting it wrong
/// once already produced a green cell over a live hole:
/// `movIntoStackPointerSource` returns a register for
/// `leaq -0x18000(%rsp), %rsp`, because the destination is SP and the
/// operand names a register — so a "some function answered" test counts
/// it as claimed. But the provenance walk that consumes that answer then
/// examined the register and concluded `.stack_switch`, and the
/// end-to-end gate reported ZERO violations on a 98304-byte unprobed
/// descent.
///
/// So an INSTALL only counts as claimed when the classifier, run over
/// this instruction in isolation, actually resolves it — and an install
/// whose source is the stack pointer itself (`leaq -imm(%rsp), %rsp`)
/// is not an install at all. It is a self-referential SP write whose
/// magnitude is right there in the operand, which is `decodeSpStep`'s
/// job; routing it to a provenance walk that has no source register to
/// walk is how it became invisible.
fn spWriteIsClaimed(line: []const u8, mnemonic: []const u8, operands: []const u8) bool {
    // A decoded step — bounded or unbounded — is a conclusion.
    if (decodeSpStep(line) != null) return true;

    // An explicitly documented ascent is a conclusion.
    if (spWriteIsExplicitlyExcluded(mnemonic, operands)) return true;

    // An install is a conclusion only when its source is a register
    // whose provenance the classifier can actually WALK. An SP-based
    // source is not one: the value being installed IS the stack pointer
    // plus a displacement this very line carries, so there is nothing
    // to resolve and the step decoder owns the instruction.
    //
    // This condition is checked HERE rather than delegated to
    // `movIntoStackPointerSource`, and the redundancy is deliberate.
    // The production decoder answers the same question, and if it ever
    // stops — a refactor, a merge, a well-meant simplification — this
    // cell must still fail rather than accept a nominal claim.
    //
    // That is not hypothetical. An earlier draft of this function DID
    // delegate, on the reasoning that one rule beats two. A mutation
    // test that reverted BOTH decoder fixes then passed: the delegated
    // rule accepted `leaq -0x18000(%rsp), %rsp` because
    // `movIntoStackPointerSource` answered `%rsp` for it, while the
    // end-to-end gate reported ZERO violations on that 98304-byte
    // unprobed descent. The anti-vacuity cell had become vacuous in
    // exactly the way it exists to prevent.
    //
    // So the check is stated independently. The cost is a rule written
    // twice; the benefit is that this cell's verdict does not depend on
    // the code it is auditing.
    if (movIntoStackPointerSource(line) == null) return false;
    const clean = withoutObjdumpComment(operands);
    const comma = std.mem.lastIndexOfScalar(u8, clean, ',') orelse return false;
    const source = std.mem.trim(u8, clean[0..comma], " \t\r");
    return !fieldNamesStackPointer(source);
}

/// The SP writes that provably cannot descend, each with the reason.
///
/// This is the anti-vacuity cell's third disposition, and it is
/// deliberately an EXPLICIT list rather than a fallthrough: an SP write
/// that reaches here without matching one of these entries is a
/// spelling nobody has reasoned about, and the cell fails on it. The
/// cost of that is a loud failure when a backend invents a new epilogue
/// form; the cost of the alternative is a silent pass on a new DESCENT
/// form, which is the defect this whole campaign keeps rediscovering.
fn spWriteIsExplicitlyExcluded(mnemonic: []const u8, operands: []const u8) bool {
    const clean = withoutObjdumpComment(operands);
    const comma = std.mem.lastIndexOfScalar(u8, clean, ',') orelse return false;
    const source = std.mem.trim(u8, clean[0..comma], " \t\r");

    // `addq $<positive>, %rsp` — the fixed-frame epilogue. SP moves UP,
    // through pages already walked on the way down. (The NEGATIVE
    // immediate is a descent and is decoded as one; it never reaches
    // here.)
    if (std.mem.startsWith(u8, mnemonic, "add") and
        source.len >= 2 and source[0] == '$' and source[1] != '-')
    {
        return true;
    }

    // `subq $-<imm>, %rsp` — an ascent spelled as a subtraction, the
    // mirror of the case above. `rsp -= -n` is `rsp += n`.
    if (std.mem.startsWith(u8, mnemonic, "sub") and
        source.len >= 2 and source[0] == '$' and source[1] == '-')
    {
        return true;
    }

    // `leaq <positive>(%rsp), %rsp` — the epilogue on the `useLeaForSP`
    // subtargets, where the default build emits `addq $imm, %rsp`. SP
    // moves UP, through pages already walked on the way down.
    //
    // The NEGATIVE displacement is a descent and is decoded as one by
    // `decodeX86LeaSpStep`; it never reaches here. Neither does an
    // INDEXED form, which that decoder answers unbounded — so this
    // exclusion covers exactly the case where the operand text itself
    // proves the move is upward.
    if (std.mem.startsWith(u8, mnemonic, "lea")) {
        const open = std.mem.indexOfScalar(u8, source, '(') orelse return false;
        const close = std.mem.lastIndexOfScalar(u8, source, ')') orelse return false;
        if (close <= open) return false;
        const inside = source[open + 1 .. close];
        // An index register makes the distance unknown: not excludable.
        if (std.mem.indexOfScalar(u8, inside, ',') != null) return false;
        if (!isX86StackPointer(std.mem.trim(u8, inside, " \t\r"))) return false;
        const displacement = std.mem.trim(u8, source[0..open], " \t\r");
        return displacement.len == 0 or displacement[0] != '-';
    }

    // `popq %rsp` and friends: a one-operand instruction whose sole
    // field is SP. It moves SP by exactly the operand width, which is
    // far below any stride, and it ASCENDS.
    if (std.mem.startsWith(u8, mnemonic, "pop")) return true;

    // `leave` — `movq %rbp, %rsp` plus `popq %rbp`, the frame-pointer
    // epilogue in one instruction. It restores SP to the frame anchor,
    // which is at or above the entry SP.
    if (std.mem.eql(u8, mnemonic, "leave") or std.mem.eql(u8, mnemonic, "leaveq")) return true;

    return false;
}

/// One SP decrement found in a function's listing.
const SpStep = struct {
    /// Byte offset of the instruction within the object's text.
    address: u64,
    /// How far SP moves. `null` for a register-operand form, whose
    /// magnitude is a runtime value.
    bytes: ?u64,
    /// The listing line, for the failure message.
    text: []const u8,
};

/// A function whose prologue violates the guard bound.
const Violation = struct {
    symbol: []const u8,
    step: SpStep,
};

fn parseAddress(line: []const u8) u64 {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return 0;
    const address_text = std.mem.trim(u8, line[0..colon], " \t");
    return std.fmt.parseInt(u64, address_text, 16) catch 0;
}

/// True when `name` is an x86 stack-pointer register in either width.
/// The 32-bit `%esp` and the 64-bit `%rsp` are the same architectural
/// register; a decoder that knew only one would be blind to an entire
/// admitted target (`.x86`).
fn isX86StackPointer(name: []const u8) bool {
    return std.mem.eql(u8, name, "%rsp") or std.mem.eql(u8, name, "%esp");
}

/// Strip objdump's trailing `# imm = 0x18000` annotation from an operand
/// field. Wide x86 immediates always carry it, and parsing it as operand
/// text would make the destination check fail on exactly the largest —
/// most dangerous — steps.
fn withoutObjdumpComment(operands: []const u8) []const u8 {
    var search_from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, operands, search_from, '#')) |hash| {
        if (hash + 1 >= operands.len or std.ascii.isWhitespace(operands[hash + 1])) {
            return std.mem.trim(u8, operands[0..hash], " \t\r");
        }
        search_from = hash + 1;
    }
    return operands;
}

/// Decode a DIRECT SP decrement from an objdump line, if it is one: an
/// instruction whose destination is exactly `%rsp`/`%esp` and whose value
/// derives from the stack pointer itself, so the step size is either
/// readable from the line or provably a runtime value.
///
///     subq $0x18000, %rsp           ; immediate
///     subq %rax, %rsp               ; register — a dynamic frame
///     subl $0x1000, %esp            ; the 32-bit spellings, identically
///     subl %eax, %esp
///     andq $-0x1000, %rsp           ; the over-aligned MASK, in place
///
/// The mask descends by up to `align - 1` bytes with nothing touched on the
/// way, so it is decoded as an unbounded (dynamic) step. Reading it as a
/// magnitude would be worse than not decoding it.
///
/// The OTHER dynamic-frame form — SP installed from a general register
/// (`movq %r11, %rsp`) — is not decodable from one line: whether it descends
/// depends on where the source register came from.
/// `classifyStackPointerInstall` decides that over the function's instruction
/// stream, and `findGuardViolations` calls it.
///
/// Four arms, and the SIGN of the operand is what separates a descent
/// from an epilogue in three of them. That the sign means OPPOSITE
/// things under `sub` and `add` is not a quirk to be smoothed over —
/// it is the reason the two cannot share a path:
///
///     subq $0x18000, %rsp        rsp -= 98304    DESCENT
///     subq $-0x18000, %rsp       rsp += 98304    ascent
///     addq $0x18000, %rsp        rsp += 98304    ascent
///     addq $-0x18000, %rsp       rsp -= 98304    DESCENT
///     leaq -0x18000(%rsp), %rsp  rsp -= 98304    DESCENT
///     leaq 0x18000(%rsp), %rsp   rsp += 98304    ascent
fn decodeSpStep(line: []const u8) ?SpStep {
    const parts = splitInstruction(line) orelse return null;
    const operands = withoutObjdumpComment(parts.operands);

    const comma = std.mem.lastIndexOfScalar(u8, operands, ',') orelse return null;
    const destination = std.mem.trim(u8, operands[comma + 1 ..], " \t\r");
    if (!isX86StackPointer(destination)) return null;

    const source = std.mem.trim(u8, operands[0..comma], " \t\r");

    // `subq`/`subl` — the fixed-frame decrement.
    if (std.mem.eql(u8, parts.mnemonic, "subq") or std.mem.eql(u8, parts.mnemonic, "subl")) {
        if (source.len == 0) return null;
        if (source[0] != '$') {
            // A register source: the magnitude is a runtime value. This
            // is the self-hosted backend's `movl $imm, %eax` /
            // `subq %rax, %rsp` pair.
            return .{ .address = parseAddress(line), .bytes = null, .text = line };
        }
        // A NEGATIVE immediate under `sub` is an ASCENT — `rsp -= -n` is
        // `rsp += n` — and is deliberately not a step. This early return
        // is the mirror image of the `add` arm below, where a negative
        // immediate is a DESCENT. The asymmetry is why the two arms are
        // written separately rather than sharing a magnitude parser: a
        // shared `|imm|` reading would turn this ascent into a reported
        // violation and the `add` descent into silence, which is exactly
        // backwards in both directions.
        if (source.len < 2 or source[1] == '-') return null;
        const immediate = std.fmt.parseInt(u64, source[1..], 0) catch return null;
        return .{ .address = parseAddress(line), .bytes = immediate, .text = line };
    }

    // `addq`/`addl` — the epilogue when the immediate is POSITIVE, and a
    // descent of |imm| when it is negative. objdump renders the negative
    // form signed (`addq $-0x18000, %rsp`) with the unsigned encoding in
    // the annotation it already stripped.
    if (std.mem.eql(u8, parts.mnemonic, "addq") or std.mem.eql(u8, parts.mnemonic, "addl")) {
        if (source.len < 3 or source[0] != '$' or source[1] != '-') return null;
        const immediate = std.fmt.parseInt(u64, source[2..], 0) catch return null;
        return .{ .address = parseAddress(line), .bytes = immediate, .text = line };
    }

    // `lea` into SP — the `useLeaForSP` subtargets' spelling of the same
    // frame decrement. LLVM emits it for Atom and Bonnell in place of
    // `sub`, so a decoder that knows only `sub` sees an entire admitted
    // subtarget family's prologues as nothing at all.
    if (std.mem.startsWith(u8, parts.mnemonic, "lea")) {
        return decodeX86LeaSpStep(line, source);
    }

    // The over-aligned MASK, rewriting SP in place. Unbounded: the
    // immediate is an alignment mask, not a distance.
    if (std.mem.eql(u8, parts.mnemonic, "andq") or std.mem.eql(u8, parts.mnemonic, "andl")) {
        return .{ .address = parseAddress(line), .bytes = null, .text = line };
    }

    return null;
}

/// Decode `lea <memory>, %rsp` — an SP write whose new value is the
/// ADDRESS the memory operand names rather than its contents.
///
/// `source` is the already-trimmed memory operand. Three outcomes,
/// decided entirely by its shape:
///
///     leaq -0x18000(%rsp), %rsp   ; bounded descent of 98304 bytes
///     leaq 0x18000(%rsp), %rsp    ; the epilogue — not a step
///     leaq (%rsp,%rax,4), %rsp    ; index register: unbounded descent
///
/// A base register other than SP is NOT decoded here: `leaq
/// -0x8(%rbp), %rsp` installs SP from the frame pointer, whose position
/// relative to the current SP is a provenance question, and
/// `movIntoStackPointerSource` owns it.
fn decodeX86LeaSpStep(line: []const u8, source: []const u8) ?SpStep {
    const open = std.mem.indexOfScalar(u8, source, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, source, ')') orelse return null;
    if (close <= open) return null;

    const inside = source[open + 1 .. close];
    const first_comma = std.mem.indexOfScalar(u8, inside, ',');
    const base = std.mem.trim(u8, inside[0 .. first_comma orelse inside.len], " \t\r");
    if (!isX86StackPointer(base)) return null;

    // An INDEX register makes the distance a runtime value, exactly as
    // `subq %rax, %rsp` does. Unbounded rather than "the displacement",
    // because the index contributes an unknown amount on top of it.
    if (first_comma != null) {
        return .{ .address = parseAddress(line), .bytes = null, .text = line };
    }

    const displacement = std.mem.trim(u8, source[0..open], " \t\r");
    // No displacement at all (`leaq (%rsp), %rsp`) moves SP nowhere.
    if (displacement.len == 0) return null;
    // A POSITIVE displacement is the epilogue: SP moves UP, back through
    // pages already walked on the way down.
    if (displacement[0] != '-') return null;

    const magnitude = std.fmt.parseInt(u64, displacement[1..], 0) catch return null;
    return .{ .address = parseAddress(line), .bytes = magnitude, .text = line };
}

/// What an instruction that installs SP from a general register does to it.
///
/// `movq %r11, %rsp` spells three things: the epilogue's restore, where SP
/// moves UP; a switch to ANOTHER stack, whose value came out of memory; and a
/// genuine DESCENT, whose value derives from the current SP. The classifier
/// follows the source register's reaching definitions backwards and is
/// deliberately CONSERVATIVE — it answers `.descent` unless the chain provably
/// reaches a non-SP origin — because a missed descent is a silent hole in a
/// memory-safety boundary, while a misclassified switch is a loud failure.
const SpInstallKind = enum {
    /// SP restored from a plain copy of itself — the epilogue moving UP.
    frame_pointer_restore,
    /// SP replaced by a value loaded from memory: a switch to a
    /// DIFFERENT stack, not a descent within this one.
    stack_switch,
    /// SP installed from a value derived from the current SP — a
    /// runtime-sized descent within this frame.
    descent,
};

fn operandFields(operands: []const u8) stack_depth.OperandIterator {
    return .{ .text = withoutObjdumpComment(operands) };
}

fn operandFieldCount(operands: []const u8) usize {
    var iter = operandFields(operands);
    var count: usize = 0;
    while (iter.next()) |_| count += 1;
    return count;
}

/// The BASE register named by an operand field, whether the field is a
/// bare register (`%r11`) or a memory operand (`-0x1000(%rsp,%rax)`).
fn operandBaseRegisterText(field: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, field, " \t\r!");
    // A memory operand: the base is the first token inside the bracket.
    if (std.mem.indexOfAny(u8, trimmed, "([")) |open| {
        const rest = trimmed[open + 1 ..];
        const end = std.mem.indexOfAny(u8, rest, ",)]") orelse rest.len;
        return std.mem.trim(u8, rest[0..end], " \t\r");
    }
    return std.mem.trim(u8, trimmed, "[]");
}

/// True when an operand field names the stack pointer, directly or as a
/// memory operand's base — the marker that a value is SP-derived.
fn fieldNamesStackPointer(field: []const u8) bool {
    const base = operandBaseRegisterText(field);
    return isX86StackPointer(base);
}

/// True when an operand field is a MEMORY reference rather than a
/// register or an immediate. On x86 there is no `ld` mnemonic to key
/// on — a load is a `mov` whose source happens to be a memory operand —
/// so the shape has to be read off the operand itself.
fn fieldIsMemoryReference(field: []const u8) bool {
    return std.mem.indexOfAny(u8, std.mem.trim(u8, field, " \t\r"), "([") != null;
}

/// True when an x86 mnemonic READS its destination as well as writing
/// it. x86 is two-operand: `subq %rcx, %r11` computes `r11 -= rcx`, so
/// `%r11`'s own prior value is part of the result's provenance. Losing
/// that edge is how a genuine SP-derived descent gets mistaken for a
/// stack switch.
///
/// The exceptions are the pure writers: `mov` family and `lea` compute
/// their result entirely from the source operand.
fn x86MnemonicReadsDestination(mnemonic: []const u8) bool {
    if (std.mem.startsWith(u8, mnemonic, "mov")) return false;
    if (std.mem.startsWith(u8, mnemonic, "lea")) return false;
    return true;
}

/// True when an x86 mnemonic DEREFERENCES a memory operand — reads or
/// writes the bytes the operand addresses — rather than computing the
/// address itself.
///
/// The distinction decides whether an SP-based memory operand carries
/// the stack pointer's VALUE into the result. For a dereferencing
/// instruction it does not: `movq 0x8(%rsp), %rax` yields whatever was
/// stored there, which is data with its own unrelated provenance. For
/// `lea` it does: the instruction's entire purpose is to compute the
/// address, and an address formed from `%rsp` is SP arithmetic.
///
/// `lea` is the only x86 instruction that takes a memory operand and
/// does not touch memory — which is exactly why it is the one the
/// blanket skip got wrong.
fn x86MnemonicDereferencesMemory(mnemonic: []const u8) bool {
    return !std.mem.startsWith(u8, mnemonic, "lea");
}

/// True when an x86 mnemonic writes NO register — its last field is a
/// source, not a destination.
fn x86MnemonicWritesNothing(mnemonic: []const u8) bool {
    const writes_nothing = [_][]const u8{
        "cmp", "cmpq", "cmpl", "cmpw",  "cmpb",
        "test", "testq", "testl", "testw", "testb",
        "push", "pushq", "pushl", "jmp",  "call",
        "callq", "ret",  "retq", "nop",  "nopl",
        "nopw", "ud2",
    };
    for (writes_nothing) |name| if (std.mem.eql(u8, mnemonic, name)) return true;
    // Conditional branches: `je`, `jne`, `jae`, `jb`, ...
    if (mnemonic.len >= 2 and mnemonic[0] == 'j') return true;
    return false;
}

/// The general register an instruction that INSTALLS INTO SP names as
/// its first source, if the line is such an instruction.
///
/// Structural rather than a list of mnemonics, because SP is written from
/// a general register in more spellings than `mov`, and each is a complete
/// descent when its source is SP-derived (AT&T — destination LAST):
///
///     movq %r11, %rsp                   ; the over-aligned / VLA install
///     movq %rbp, %rsp                   ; the epilogue restore
///     leaq -0x8(%rbp), %rsp             ; the same, `lea` spelling
///     addq %r11, %rsp                   ; register-form addition
///     movl %eax, %esp                   ; the 32-bit spellings
///
/// Deliberately excluded are the forms whose source is the stack pointer
/// ITSELF, because those are the ordinary fixed-frame decrements whose
/// magnitude `decodeSpStep` reads directly and which have no source register
/// whose provenance could be walked: `subq`/`subl`/`andq`/`andl` into
/// `%rsp`/`%esp`.
fn movIntoStackPointerSource(line: []const u8) ?u8 {
    const parts = splitInstruction(line) orelse return null;
    const mnemonic = parts.mnemonic;
    const operands = parts.operands;
    if (x86MnemonicWritesNothing(mnemonic)) return null;
    // `subq`/`andq` into SP are the in-place decrements: `decodeSpStep`
    // owns them, and routing them here as well would double-count every
    // fixed-frame prologue.
    //
    // `add` is deliberately NOT excluded wholesale. `addq $-imm, %rsp`
    // is an in-place descent the step decoder owns, but `addq %r11,
    // %rsp` is a REGISTER-source install whose magnitude lives in the
    // register, and excluding it
    // here would lose the only arm that can classify it. The immediate
    // form is filtered below by the same `%`-prefix test that already
    // rejects `addq $0x18000, %rsp`.
    if (std.mem.startsWith(u8, mnemonic, "sub")) return null;
    if (std.mem.startsWith(u8, mnemonic, "and")) return null;

    const field_count = operandFieldCount(operands);
    if (field_count < 2) return null;

    var iter = operandFields(operands);
    var first_source: ?[]const u8 = null;
    var destination: []const u8 = "";
    var index: usize = 0;
    while (iter.next()) |field| : (index += 1) {
        if (index + 1 == field_count) {
            destination = std.mem.trim(u8, field, " \t\r");
        } else if (first_source == null) {
            first_source = field;
        }
    }
    if (!isX86StackPointer(destination)) return null;

    const source = first_source orelse return null;
    // An immediate source (`addq $0x18000, %rsp` — the epilogue) has no
    // register whose provenance could be walked.
    const base = operandBaseRegisterText(source);
    if (base.len == 0 or base[0] != '%') return null;

    // An SP-BASED source is not an install: the value being written IS
    // the stack pointer plus a displacement this line carries, which
    // `decodeSpStep` reads directly. `leaq -0x18000(%rsp), %rsp` reaches
    // here with a base of `%rsp`, and answering `.rsp` sends a bounded
    // 98304-byte descent into a provenance walk with nothing to walk —
    // which resolves to `stack_switch` and reports no violation at all.
    // The step decoder owns every self-referential SP write.
    if (isX86StackPointer(base)) return null;

    return parseX86RegisterNumber(base);
}

/// Split an objdump instruction line into mnemonic and operands. objdump
/// separates address, encoding, mnemonic, and operands with REAL TABS; a
/// line with fewer fields is not an instruction.
fn splitInstruction(line: []const u8) ?struct { mnemonic: []const u8, operands: []const u8 } {
    var field_iter = std.mem.splitScalar(u8, line, '\t');
    _ = field_iter.next() orelse return null; // address, encoding
    const second = field_iter.next() orelse return null;
    const third = field_iter.next() orelse return null;
    // The hand-written lines of the cells have the encoding in a column of
    // its own. It is space-separated hex byte pairs, which no mnemonic is.
    const looks_like_encoding = std.mem.indexOfScalar(u8, second, ' ') != null;
    const mnemonic = if (looks_like_encoding) third else second;
    const operands = if (looks_like_encoding) (field_iter.next() orelse "") else third;
    return .{
        .mnemonic = std.mem.trim(u8, mnemonic, " \t\r"),
        .operands = std.mem.trim(u8, operands, " \t\r"),
    };
}

/// Map an x86 register NAME to a stable number, collapsing the width
/// views of one architectural register onto one value.
///
/// Provenance has to survive width changes, and x86 changes width by
/// changing the NAME rather than the prefix: `%rax`, `%eax`, `%ax`,
/// `%al`, and `%ah` are all the same architectural register, and the
/// self-hosted backend genuinely mixes them — `movl $0x18008, %eax`
/// defines the value that `subq %rax, %rsp` then consumes. A walk that
/// treated `%eax` and `%rax` as different registers would find no
/// definition for `%rax`, conclude "incoming parameter", and answer
/// `stack_switch` on a real descent.
///
/// The numbering is the architectural encoding order.
fn parseX86RegisterNumber(text: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r[]()!");
    if (trimmed.len < 2 or trimmed[0] != '%') return null;
    const name = trimmed[1..];

    const Alias = struct { names: []const []const u8, number: u8 };
    const aliases = [_]Alias{
        .{ .names = &.{ "rax", "eax", "ax", "al", "ah" }, .number = 0 },
        .{ .names = &.{ "rcx", "ecx", "cx", "cl", "ch" }, .number = 1 },
        .{ .names = &.{ "rdx", "edx", "dx", "dl", "dh" }, .number = 2 },
        .{ .names = &.{ "rbx", "ebx", "bx", "bl", "bh" }, .number = 3 },
        .{ .names = &.{ "rsp", "esp", "sp", "spl" }, .number = 4 },
        .{ .names = &.{ "rbp", "ebp", "bp", "bpl" }, .number = 5 },
        .{ .names = &.{ "rsi", "esi", "si", "sil" }, .number = 6 },
        .{ .names = &.{ "rdi", "edi", "di", "dil" }, .number = 7 },
    };
    for (aliases) |alias| {
        for (alias.names) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return alias.number;
        }
    }

    // The numbered registers `%r8`..`%r15` and their `d`/`w`/`b` width
    // views (`%r11d`, `%r11w`, `%r11b`).
    if (name.len >= 2 and name[0] == 'r' and std.ascii.isDigit(name[1])) {
        var end: usize = 1;
        while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
        const number = std.fmt.parseInt(u8, name[1..end], 10) catch return null;
        if (number < 8 or number > 15) return null;
        if (end == name.len) return number;
        if (end + 1 == name.len and (name[end] == 'd' or name[end] == 'w' or name[end] == 'b')) {
            return number;
        }
        return null;
    }
    return null;
}

/// Whether the instruction writes the general register `register`.
fn instructionDefines(mnemonic: []const u8, operands: []const u8, register: u8) bool {
    // AT&T puts the destination LAST, and only when the mnemonic writes one
    // at all. A memory destination (`movq %rax, 0x8(%rsp)`) writes RAM, not a
    // register.
    if (x86MnemonicWritesNothing(mnemonic)) return false;
    const field_count = operandFieldCount(operands);
    if (field_count < 2) return false;
    var field_iter = operandFields(operands);
    var field_index: usize = 0;
    while (field_iter.next()) |field| : (field_index += 1) {
        if (field_index + 1 != field_count) continue;
        if (fieldIsMemoryReference(field)) return false;
        if (parseX86RegisterNumber(field)) |defined| return defined == register;
    }
    return false;
}

/// Whether the instruction READS the stack pointer as a source — the
/// marker that its result is derived from the current stack pointer.
fn instructionReadsStackPointer(mnemonic: []const u8, operands: []const u8) bool {
    const field_count = operandFieldCount(operands);
    var field_iter = operandFields(operands);
    var field_index: usize = 0;
    while (field_iter.next()) |field| : (field_index += 1) {
        const is_last = field_index + 1 == field_count;
        // The last field is a source too when the mnemonic READS
        // its destination (`subq %rcx, %r11` is `r11 -= rcx`) —
        // this is the two-operand edge whose loss would turn a
        // real descent into a stack switch. It is NOT a source
        // when the mnemonic is a pure writer.
        if (is_last and field_count >= 2 and !x86MnemonicReadsDestination(mnemonic)) {
            continue;
        }
        // A memory operand based on SP is skipped only when the
        // mnemonic DEREFERENCES it. `movq 0x8(%rsp), %rax` loads
        // what is STORED at that address, so its result is data
        // rather than SP; the classifier's load arm handles it,
        // and treating it as SP-derived would call every frame
        // reload a descent — and every fiber context switch too.
        //
        // `lea` is the exception, and dropping the edge for it
        // was a live hole: `lea` does not dereference anything.
        // Its result IS the address, and the address of
        // `-0x18000(%rsp)` is the stack pointer minus 98304. A
        // blanket skip made `leaq -0x18000(%rsp), %r11` followed
        // by `movq %r11, %rsp` classify as a stack SWITCH — a 24
        // guard-page unprobed descent read as a jump to an
        // unrelated stack.
        if (fieldIsMemoryReference(field) and x86MnemonicDereferencesMemory(mnemonic)) {
            continue;
        }
        if (fieldNamesStackPointer(field)) return true;
    }
    return false;
}

/// Whether a load's base register is the frame (`%rsp`/`%rbp`). A load from
/// the frame is still this stack's data, so it cannot be treated as a foreign
/// stack the way a load through an arbitrary pointer can.
fn loadBaseIsFrame(operands: []const u8) bool {
    const open = std.mem.indexOfScalar(u8, operands, '(') orelse return false;
    const rest = operands[open + 1 ..];
    const end = std.mem.indexOfAny(u8, rest, ",)") orelse rest.len;
    const base = std.mem.trim(u8, rest[0..end], " \t\r");
    return std.mem.eql(u8, base, "%rsp") or std.mem.eql(u8, base, "%rbp") or
        std.mem.eql(u8, base, "%esp") or std.mem.eql(u8, base, "%ebp");
}

/// True when the instruction at `index` is an x86 LOAD — a `mov`/`lea`
/// family instruction whose SOURCE is a memory operand.
///
/// x86 has no `ld` mnemonic to key on, so the load arm of the provenance
/// classifier (which answers "this value came out of memory, so it is a
/// switch to another stack, not a descent") has to read the shape off
/// the operands. `lea` is deliberately included: `leaq (%r11,%rbx), %rsp`
/// computes an ADDRESS from registers rather than dereferencing, so it is
/// NOT a load — which is why it is excluded below by the memory-source
/// test only applying to genuinely dereferencing forms.
fn x86InstructionIsLoad(mnemonic: []const u8, operands: []const u8) bool {
    if (!std.mem.startsWith(u8, mnemonic, "mov")) return false;
    const field_count = operandFieldCount(operands);
    if (field_count < 2) return false;
    var iter = operandFields(operands);
    const source = iter.next() orelse return false;
    return fieldIsMemoryReference(source);
}

/// The nearest definition of `register` strictly before `before_index`,
/// or null when none exists in this function (an incoming parameter, or
/// a callee-saved value established before entry).
fn nearestDefinitionBefore(
    instruction_lines: []const []const u8,
    before_index: usize,
    register: u8,
) ?usize {
    var scan = before_index;
    while (scan > 0) {
        scan -= 1;
        const parts = splitInstruction(instruction_lines[scan]) orelse continue;
        if (instructionDefines(parts.mnemonic, parts.operands, register)) return scan;
    }
    return null;
}

/// True when an instruction is an UNMODIFIED copy of the stack pointer
/// into a general register (`movq %rsp, %rbp`).
///
/// This is the one shape that makes a later SP install a RESTORE rather
/// than a descent: SP is set to a value SP itself already held, so it
/// cannot land below where it already was. Deciding it this way rather
/// than by the register NAME matters — a function that uses `%rbp` as an
/// ordinary temporary and descends through it would be waved through by a
/// "the frame-pointer register means frame pointer" rule.
fn isPlainStackPointerCopy(mnemonic: []const u8, operands: []const u8) bool {
    // `movq %rsp, %rbp` — the SOURCE (first field in AT&T) is
    // the bare stack pointer, and the mnemonic is a pure copy.
    if (!std.mem.startsWith(u8, mnemonic, "mov")) return false;
    if (operandFieldCount(operands) != 2) return false;
    var iter = operandFields(operands);
    const source = std.mem.trim(u8, iter.next() orelse return false, " \t\r");
    return isX86StackPointer(source);
}

/// True when an instruction establishes a frame pointer at a FIXED
/// offset AT OR ABOVE the current stack pointer — the over-aligned
/// function's frame-record anchor (`leaq 0x20(%rsp), %rbp`).
///
/// The second shape that makes a later SP install a RESTORE rather than
/// a descent. The anchor sits at or above the entry SP, so the
/// epilogue's install lands at or above where SP already was and cannot
/// descend past anything.
///
/// The FIXED-NON-NEGATIVE-OFFSET restriction matters: `leaq (%rsp,%rax),
/// %rbp` carries a runtime offset that could be negative, and `leaq
/// -0x20(%rsp), %rbp` moves DOWN — descents the classifier must keep
/// reporting.
fn isFixedOffsetAboveStackPointer(mnemonic: []const u8, operands: []const u8) bool {
    // `leaq <disp>(%rsp), %reg` with a non-negative displacement
    // and NO index register.
    if (!std.mem.startsWith(u8, mnemonic, "lea")) return false;
    if (operandFieldCount(operands) != 2) return false;
    var iter = operandFields(operands);
    const source = std.mem.trim(u8, iter.next() orelse return false, " \t\r");
    const open = std.mem.indexOfScalar(u8, source, '(') orelse return false;
    const close = std.mem.indexOfScalar(u8, source, ')') orelse return false;
    // An index register makes the offset a runtime value.
    const inside = source[open + 1 .. close];
    if (std.mem.indexOfScalar(u8, inside, ',') != null) return false;
    if (!isX86StackPointer(std.mem.trim(u8, inside, " \t\r"))) return false;
    const displacement = std.mem.trim(u8, source[0..open], " \t\r");
    // An empty or non-negative displacement is at or above SP.
    return displacement.len == 0 or displacement[0] != '-';
}
/// Classify the `movq %r11, %rsp` at `install_index` by walking the source
/// register's reaching definitions backwards.
///
/// The walk is keyed on (register, POSITION), not on register alone: a
/// register-only visited set stops at the first definition it finds and
/// never examines the older definition explaining it.
///
/// Fail-closed: any chain that does not resolve to a non-SP origin
/// answers `.descent`.
///
/// It walks the LINEAR instruction stream, taking the nearest textually
/// preceding definition, which is exact only while no control-flow join sits
/// between a definition and the install.
fn classifyStackPointerInstall(
    instruction_lines: []const []const u8,
    install_index: usize,
) SpInstallKind {
    const source_register = movIntoStackPointerSource(instruction_lines[install_index]) orelse
        return .descent;

    if (nearestDefinitionBefore(instruction_lines, install_index, source_register)) |defined_at| {
        if (splitInstruction(instruction_lines[defined_at])) |definition| {
            if (isPlainStackPointerCopy(definition.mnemonic, definition.operands)) {
                return .frame_pointer_restore;
            }
            // The over-aligned epilogue walks back to an anchor above the
            // entry SP, so nothing descends.
            if (isFixedOffsetAboveStackPointer(definition.mnemonic, definition.operands)) {
                return .frame_pointer_restore;
            }
        }
    }

    const Query = struct { register: u8, before_index: usize };
    var pending: [64]Query = undefined;
    var pending_length: usize = 1;
    pending[0] = .{ .register = source_register, .before_index = install_index };

    var visited: [64]Query = undefined;
    var visited_length: usize = 0;

    var resolved_to_foreign_origin = false;
    while (pending_length > 0) {
        pending_length -= 1;
        const query = pending[pending_length];

        var already_seen = false;
        for (visited[0..visited_length]) |seen| {
            if (seen.register == query.register and seen.before_index == query.before_index) {
                already_seen = true;
                break;
            }
        }
        if (already_seen) continue;
        // A chain longer than the bounded worklist is one this analysis
        // cannot vouch for: answer `.descent` rather than truncate into
        // a silent pass.
        if (visited_length == visited.len) return .descent;
        visited[visited_length] = query;
        visited_length += 1;

        const defined_at = nearestDefinitionBefore(
            instruction_lines,
            query.before_index,
            query.register,
        ) orelse {
            // No definition here: an incoming parameter or a
            // callee-saved value established before entry. Not
            // SP-derived, so not a descent on its own.
            resolved_to_foreign_origin = true;
            continue;
        };

        const parts = splitInstruction(instruction_lines[defined_at]) orelse return .descent;
        if (instructionReadsStackPointer(parts.mnemonic, parts.operands)) return .descent;

        if (x86InstructionIsLoad(parts.mnemonic, parts.operands)) {
            if (loadBaseIsFrame(parts.operands)) return .descent;
            resolved_to_foreign_origin = true;
            continue;
        }
        if (std.mem.startsWith(u8, parts.mnemonic, "call")) {
            resolved_to_foreign_origin = true;
            continue;
        }

        // AT&T writes the destination LAST, and that last field is ALSO a
        // source when the mnemonic reads what it overwrites (`subq %rcx,
        // %r11` is `r11 -= rcx`).
        const field_count = operandFieldCount(parts.operands);
        var had_source = false;
        var field_iter = operandFields(parts.operands);
        var field_index: usize = 0;
        while (field_iter.next()) |field| : (field_index += 1) {
            const is_source = field_index + 1 != field_count or
                field_count < 2 or
                x86MnemonicReadsDestination(parts.mnemonic);
            if (!is_source) continue;
            const source = parseX86RegisterNumber(field) orelse continue;
            had_source = true;
            if (pending_length == pending.len) return .descent;
            pending[pending_length] = .{ .register = source, .before_index = defined_at };
            pending_length += 1;
        }
        // A source-less definition is an immediate: an absolute SP, not
        // a descent from THIS frame.
        if (!had_source) resolved_to_foreign_origin = true;
    }

    return if (resolved_to_foreign_origin) .stack_switch else .descent;
}

/// True when a line TOUCHES a stack page through the stack pointer —
/// the probe instruction whose whole purpose is to fault on a guard.
///
///     movq $0x0, (%rsp)                 ; LLVM, a fixed frame
///     xorq $0x0, (%rsp)                 ; LLVM, a dynamic frame
///     testl %esp, -0x1000(%rsp,%rax)    ; x86_64, self-hosted
///
/// The split is by BACKEND, not by optimize mode: LLVM lowers the probe to
/// a zero STORE through SP in all four modes, the self-hosted x86_64
/// backend to a READ through SP in all four.
///
/// What makes each of these a PROBE rather than ordinary frame traffic
/// is TWO independent properties, and both are checked:
///
///   1. It moves no information — a zero store, or a `test` whose result
///      is discarded. A store of a live register through SP is a spill,
///      and accepting it would let any function with one claim to be
///      probed.
///
///   2. It touches the page SP has just ARRIVED at, i.e. the effective
///      address is provably at SP or below. That is what makes it fault
///      on a guard, which is the instruction's entire purpose. An access
///      anywhere ABOVE SP lands inside space the frame already owns and
///      can fault on nothing. It is decided over BOTH addressing terms by
///      `x86MemoryOperandReachesStackPointer`.
///
/// The negative controls in the recogniser cells pin both properties on
/// both axes.
fn isProbeTouch(line: []const u8) bool {
    const parts = splitInstruction(line) orelse return false;
    if (operandFieldCount(parts.operands) != 2) return false;

    var iter = operandFields(parts.operands);
    const source = std.mem.trim(u8, iter.next() orelse return false, " \t\r");
    const destination = std.mem.trim(u8, iter.next() orelse return false, " \t\r");

    // LLVM: a ZERO-VALUED write through the stack pointer, in either of
    // the two spellings it emits. The zero matters — a non-zero
    // immediate is data being written, not a page being walked.
    //
    //     movq $0x0, (%rsp)   ; the FIXED-frame probe loop
    //     xorq $0x0, (%rsp)   ; the DYNAMIC (alloca/VLA) probe loop
    //
    // Both appear in a SINGLE object compiled from a fixed 96 KiB frame
    // plus a VLA, and the split is by loop shape rather than subtarget:
    // confirmed at `-mcpu=atom` and `-mcpu=skylake` alike. A recogniser
    // that knew only the store read every VLA-containing function as
    // unprobed, which turns each of its dynamic steps into a reported
    // violation on correctly probed code.
    //
    // `xor $0, x` is a probe by the same argument the zero store is: it
    // moves no information (x ^ 0 == x) and its only architectural
    // effect is to touch the page.
    const is_zero_write = std.mem.startsWith(u8, parts.mnemonic, "mov") or
        std.mem.startsWith(u8, parts.mnemonic, "xor");
    if (is_zero_write) {
        if (!std.mem.eql(u8, source, "$0x0") and !std.mem.eql(u8, source, "$0")) return false;
        if (!fieldIsMemoryReference(destination)) return false;
        if (!isX86StackPointer(operandBaseRegisterText(destination))) return false;
        return x86MemoryOperandReachesStackPointer(destination);
    }

    // Self-hosted x86_64: `testl %esp, <mem through SP>` — a READ whose
    // result is discarded, in either addressing mode (`(%rsp)` for the
    // over-aligned loop, `-0x1000(%rsp,%rax)` for the counted one).
    if (std.mem.startsWith(u8, parts.mnemonic, "test")) {
        if (!isX86StackPointer(source)) return false;
        if (!fieldIsMemoryReference(destination)) return false;
        if (!isX86StackPointer(operandBaseRegisterText(destination))) return false;
        return x86MemoryOperandReachesStackPointer(destination);
    }

    return false;
}

/// True when an x86 memory operand's access lands at or below the stack
/// pointer — the region a descending frame is reaching into, and the
/// only place a probe can fault on a guard.
///
/// The caller has already established that the operand's BASE is SP. An
/// x86 memory operand is `disp(%base,%index,scale)`, so what remains is
/// THREE syntactic questions — the displacement's SIGN, its MAGNITUDE,
/// and the index's PRESENCE and SCALE — and the accepted set is stated
/// as an exhaustive enumeration over them rather than as a list of
/// literal spellings:
///
///   displacement          | index      | effective address | reaches
///   ----------------------|------------|-------------------|--------
///   empty / 0             | none       | SP                | YES
///   empty / 0             | any        | SP + s*idx        | NO
///   negative, any |d|     | none       | SP - |d|          | YES
///   negative, |d| >= 4096 | scale 1    | SP - |d| + idx    | YES
///   negative, |d| <  4096 | any index  | SP - |d| + s*idx  | NO
///   negative, any |d|     | scale != 1 | SP - |d| + s*idx  | NO
///   positive              | any        | SP + d (+ s*idx)  | NO
///
/// Concretely:
///
///     (%rsp)                  ; SP+0            — reaches
///     0x0(%rsp)               ; SP+0, explicit  — reaches
///     -0x8(%rsp)              ; SP-8, no index  — reaches
///     -0x1000(%rsp,%rax)      ; SP-4096+rax     — reaches (the
///                             ;                   self-hosted counted
///                             ;                   probe loop)
///     -0x1000(%rsp,%rax,8)    ; SP-4096+8*rax   — does NOT reach; the
///                             ;                   scale outruns the base
///     -0x8(%rsp,%rax,8)       ; SP-8+8*rax      — does NOT reach; the
///                             ;                   base is sub-stride
///     (%rsp,%rax)             ; SP+rax          — does NOT reach
///     0x8(%rsp)               ; SP+8            — does NOT reach; a
///                             ;                   zero-initialised local
///
/// The INDEX axis is the round-6 finding. Round 5 terminated the
/// displacement and left `displacement.len == 0` accepting
/// `(%rsp,%rax)`, whose effective address is at or above SP for any
/// non-negative index — the same condition the displacement arm
/// rejects. `subq %rax, %rsp` followed by `movq $0x0, (%rsp,%rax)` was a
/// laundering prologue that yielded zero violations, INV-4 disarmed with
/// the offset moved into a register.
///
/// MAGNITUDE and SCALE are the round-7 finding, and they are the same
/// defect one term to the left. Round 6 left the negative test firing
/// BEFORE the index was ever consulted, so any negative displacement of
/// any size with any index at any scale was admitted — while the
/// justification written for that row covers exactly ONE shape.
///
/// The negative-with-index row is load-bearing, not permissive.
/// `testl %esp, -0x1000(%rsp,%rax)` is the ONLY probe the self-hosted
/// x86_64 backend emits: its loop walks `%rax` from zero up to the frame
/// size IN STRIDE INCREMENTS, so the negative base bounds the access
/// above by SP+0 at the final iteration and the instruction's purpose is
/// to fault before it gets there. Rejecting every indexed operand would
/// make every self-hosted-compiled function read as unprobed — which
/// turns each of its dynamic steps into a reported violation on
/// correctly probed code, the fastest way to get a security gate
/// switched off.
///
/// That argument has two premises, and the rule now encodes both rather
/// than the conclusion alone:
///
///   * the negative base is AT LEAST ONE STRIDE, which is what puts the
///     first iteration a full page below the frame's SP; a sub-stride
///     base shifts a climbing address down by less than a page and
///     descends past no guard;
///   * the index is UNSCALED, because the loop counts in stride units
///     and the address therefore moves one byte per unit; a scale of 2,
///     4, or 8 multiplies the index's contribution and crosses SP+0 in a
///     fraction of the iterations the base was sized for.
///
/// Where either premise fails the argument for admitting the operand
/// fails with it, and the answer is NO.
fn x86MemoryOperandReachesStackPointer(field: []const u8) bool {
    const trimmed = std.mem.trim(u8, field, " \t\r");
    const open = std.mem.indexOfScalar(u8, trimmed, '(') orelse return false;
    const displacement = std.mem.trim(u8, trimmed[0..open], " \t\r");
    const has_index = x86MemoryOperandHasIndexRegister(trimmed);
    if (displacement.len != 0 and displacement[0] == '-') {
        // A BARE negative lands below SP with nothing climbing back up,
        // so it reaches at any magnitude. With an index present the two
        // counted-loop premises are what make it reach, and both are
        // read off the operand text.
        if (!has_index) return true;
        if (!x86MemoryOperandNegativeDisplacementReachesStride(displacement)) return false;
        return x86MemoryOperandIndexIsUnscaled(trimmed);
    }
    // Empty or explicitly-zero displacement: the effective address is SP
    // itself ONLY when no index register adds an unknown non-negative
    // term to it.
    if (has_index) return false;
    if (displacement.len == 0) return true;
    const value = std.fmt.parseInt(u64, displacement, 0) catch return false;
    return value == 0;
}

/// True when an x86 memory operand carries an INDEX register —
/// `(%rsp,%rax)` or `(%rsp,%rax,8)` — as opposed to a bare base.
///
/// AT&T spells the operand `disp(base,index,scale)`, so the index is the
/// second comma-separated field inside the parentheses.
fn x86MemoryOperandHasIndexRegister(field: []const u8) bool {
    const open = std.mem.indexOfScalar(u8, field, '(') orelse return false;
    const close = std.mem.indexOfScalarPos(u8, field, open, ')') orelse field.len;
    const inside = field[open + 1 .. close];
    const comma = std.mem.indexOfScalar(u8, inside, ',') orelse return false;
    return std.mem.trim(u8, inside[comma + 1 ..], " \t\r").len != 0;
}

/// True when a NEGATIVE displacement's magnitude is at least one probe
/// stride — the first premise of the counted-loop argument.
///
/// `displacement` is the raw operand text left of the `(`, including its
/// leading `-`. An unparsable magnitude answers FALSE: the premise is
/// what licenses admitting the operand, so a magnitude the gate cannot
/// read is a premise it cannot establish, and the fail-closed answer is
/// the only sound one for a security recogniser.
fn x86MemoryOperandNegativeDisplacementReachesStride(displacement: []const u8) bool {
    if (displacement.len < 2 or displacement[0] != '-') return false;
    const magnitude = std.fmt.parseInt(u64, displacement[1..], 0) catch return false;
    return magnitude >= probe_stride_bytes;
}

/// True when an x86 memory operand's index is UNSCALED — the second
/// premise of the counted-loop argument.
///
/// AT&T spells the operand `disp(base,index,scale)`, so the scale is the
/// THIRD comma-separated field inside the parentheses; its absence means
/// scale 1, and an explicit `,1` means the same address. Anything else
/// multiplies the index's contribution to the effective address, so the
/// negative base no longer bounds the walk by the number of iterations
/// it was sized for.
///
/// An unparsable or absent-with-a-trailing-comma scale answers FALSE for
/// the same fail-closed reason the magnitude predicate does: a premise
/// the gate cannot read is a premise it cannot establish.
///
/// A bare base with no index at all also answers FALSE — the question is
/// meaningless there, and the caller must have established index
/// presence with `x86MemoryOperandHasIndexRegister` first. Returning
/// FALSE rather than TRUE keeps a misuse fail-closed.
fn x86MemoryOperandIndexIsUnscaled(field: []const u8) bool {
    const open = std.mem.indexOfScalar(u8, field, '(') orelse return false;
    const close = std.mem.indexOfScalarPos(u8, field, open, ')') orelse field.len;
    const inside = field[open + 1 .. close];
    const first_comma = std.mem.indexOfScalar(u8, inside, ',') orelse return false;
    const after_index = inside[first_comma + 1 ..];
    const second_comma = std.mem.indexOfScalar(u8, after_index, ',') orelse {
        // No scale field: `(%rsp,%rax)` is scale 1 by definition. The
        // index itself must be non-empty, or there is no index to scale.
        return std.mem.trim(u8, after_index, " \t\r").len != 0;
    };
    if (std.mem.trim(u8, after_index[0..second_comma], " \t\r").len == 0) return false;
    const scale_text = std.mem.trim(u8, after_index[second_comma + 1 ..], " \t\r");
    const scale = std.fmt.parseInt(u64, scale_text, 0) catch return false;
    return scale == 1;
}

/// Walk every function in `listing` and collect violations: any single
/// SP step of at least the stride, and any runtime-sized SP move in a
/// function that contains no probe touch.
///
/// Runtime-sized moves come in two shapes and both are collected: the
/// `subq %rax, %rsp` form, decodable from one line, and the `movq %r11, %rsp`
/// form, which needs the function's whole instruction stream to tell a
/// descent from a stack switch (`classifyStackPointerInstall`). The
/// per-function instruction lines are therefore buffered as the walk
/// goes and the classification of installs runs at the function boundary,
/// which is also where the probe-touch decision is already made.
///
/// Symbol names borrow `listing`; the caller must keep it alive.
fn findGuardViolations(
    allocator: std.mem.Allocator,
    listing: []const u8,
) !std.ArrayListUnmanaged(Violation) {
    var violations: std.ArrayListUnmanaged(Violation) = .empty;
    errdefer violations.deinit(allocator);

    // Per-function accumulation: a dynamic step is only a violation if
    // the function has no probe touch anywhere, so the decision cannot
    // be made until the function ends.
    var current_symbol: []const u8 = "<before first symbol>";
    var function_has_probe_touch = false;
    var pending_dynamic: ?SpStep = null;

    // The current function's instruction lines, and the indices within
    // them of every `movq %r11, %rsp` seen. Reused across functions.
    var instruction_lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer instruction_lines.deinit(allocator);
    var stack_pointer_installs: std.ArrayListUnmanaged(usize) = .empty;
    defer stack_pointer_installs.deinit(allocator);

    const finishFunction = struct {
        fn run(
            gpa: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(Violation),
            symbol: []const u8,
            has_probe_touch: bool,
            dynamic_sub: ?SpStep,
            lines: []const []const u8,
            installs: []const usize,
        ) !void {
            if (has_probe_touch) return;
            if (dynamic_sub) |step| {
                try out.append(gpa, .{ .symbol = symbol, .step = step });
                return;
            }
            // Report only the FIRST descending install, matching the
            // `sub` arm: one unbounded move already condemns the
            // function, and listing every one would bury the report.
            for (installs) |install_index| {
                if (classifyStackPointerInstall(lines, install_index) != .descent) continue;
                const line = lines[install_index];
                try out.append(gpa, .{
                    .symbol = symbol,
                    .step = .{ .address = parseAddress(line), .bytes = null, .text = line },
                });
                return;
            }
        }
    }.run;

    var line_iter = std.mem.splitScalar(u8, listing, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        // Function labels are un-indented, tab-free, and end in ':'.
        const is_label = line.len != 0 and line[line.len - 1] == ':' and
            std.mem.indexOfScalar(u8, line, '\t') == null;
        if (is_label) {
            try finishFunction(
                allocator,
                &violations,
                current_symbol,
                function_has_probe_touch,
                pending_dynamic,
                instruction_lines.items,
                stack_pointer_installs.items,
            );
            current_symbol = line[0 .. line.len - 1];
            function_has_probe_touch = false;
            pending_dynamic = null;
            instruction_lines.clearRetainingCapacity();
            stack_pointer_installs.clearRetainingCapacity();
            continue;
        }

        if (isProbeTouch(line)) function_has_probe_touch = true;

        if (splitInstruction(line) != null) {
            if (movIntoStackPointerSource(line) != null) {
                try stack_pointer_installs.append(allocator, instruction_lines.items.len);
            }
            try instruction_lines.append(allocator, line);
        }

        const step = decodeSpStep(line) orelse continue;
        if (step.bytes) |bytes| {
            // An immediate step LARGER than the stride skips whole
            // pages: nothing between the old and new SP is ever
            // touched, so a guard sitting in that span is jumped
            // clean over. A step of exactly the stride is what the
            // probe loop itself emits and is safe — it lands on the
            // adjacent page, which the paired touch then faults on
            // (INV-1: no step may EXCEED the guard length).
            if (bytes > probe_stride_bytes) {
                try violations.append(allocator, .{ .symbol = current_symbol, .step = step });
            }
        } else if (pending_dynamic == null) {
            // Record the first runtime-sized move; whether it is a
            // violation depends on the function's probe touches.
            pending_dynamic = step;
        }
    }

    try finishFunction(
        allocator,
        &violations,
        current_symbol,
        function_has_probe_touch,
        pending_dynamic,
        instruction_lines.items,
        stack_pointer_installs.items,
    );
    return violations;
}


// ---------------------------------------------------------------------------
// The OFFSET axis
// ---------------------------------------------------------------------------
//
// A probe touches the page SP has just arrived at. Its whole architectural
// purpose is to fault when that page is the guard, which requires the
// access to land at SP+0 — the lowest address the frame now owns. An
// access at a POSITIVE displacement lands somewhere the frame already
// covers and is ordinary traffic: `movq $0x0, 0x8(%rsp)` is a Zig
// `x: u64 = 0` local being zero-initialised.
//
// The second cell below is the end-to-end consequence: a listing that moves
// SP by a runtime amount and then zero-initialises a local is the exact shape
// of a laundering prologue, and it is the shape a security gate must never
// answer "clean" on.

test "P0-14 gate: a probe touch must land at offset zero" {
    // Real emitted code, and none of it is a probe, because none of it
    // touches the page SP just arrived at.
    try std.testing.expect(!isProbeTouch("      6a:\t48 c7 44 24 08 00 00 00 00\tmovq\t$0x0, 0x8(%rsp)"));
    try std.testing.expect(!isProbeTouch("      82:\t48 83 b4 24 20 01 00 00 00\txorq\t$0x0, 0x120(%rsp)"));

    // And the positive side stays positive: no displacement is the touch.
    try std.testing.expect(isProbeTouch("     115:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("      6a:\t48 83 34 24 00\txorq\t$0x0, (%rsp)"));

    // An explicit ZERO displacement is the same address as no
    // displacement at all, in every syntax that can spell it.
    try std.testing.expect(isProbeTouch("     115:\t48 c7 44 24 00 00 00 00 00\tmovq\t$0x0, 0x0(%rsp)"));

    // The SELF-HOSTED counted-loop form keeps working. Its displacement
    // is NEGATIVE (`-0x1000`) with an index register that walks back up,
    // so the access lands at or below SP — the page being reached, which
    // is what a probe is. A rule that demanded a literal zero would
    // reject the one form the self-hosted x86_64 backend emits.
    try std.testing.expect(isProbeTouch(
        "     1dd:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));
    try std.testing.expect(isProbeTouch("      21:\t85 24 24\ttestl\t%esp, (%rsp)"));

    // A POSITIVE-displacement `testl` is not a probe either: the same
    // argument applies to the read form as to the store.
    try std.testing.expect(!isProbeTouch("      21:\t85 64 24 08\ttestl\t%esp, 0x8(%rsp)"));
}

test "P0-14 gate: a zero-init store at a positive offset does not launder an unbounded move" {
    // THE END-TO-END CELL. The recogniser cell above pins the predicate;
    // this one pins what the predicate is FOR, through the same
    // `findGuardViolations` the standing gate calls.
    //
    // The listing is a laundering prologue: SP moves by a RUNTIME amount
    // (`subq %rax, %rsp` — unbounded, so it can clear any guard), and the
    // function's only SP-based zero store is at `0x8(%rsp)`, an ordinary
    // local initialisation. Under the round-4 rule that store read as a
    // probe, `finishFunction` returned early, and the unbounded move was
    // reported as nothing at all.
    const allocator = std.testing.allocator;

    const laundering_listing =
        "_launderer:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 44 24 08 00 00 00 00\tmovq\t$0x0, 0x8(%rsp)\n" ++
        "      15:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      18:\t5d\tpopq\t%rbp\n";

    var violations = try findGuardViolations(allocator, laundering_listing);
    defer violations.deinit(allocator);
    try std.testing.expect(violations.items.len >= 1);
    try std.testing.expectEqualStrings("_launderer", violations.items[0].symbol);
    // The reported step is the RUNTIME-sized one, which is what makes it
    // unbounded rather than merely large.
    try std.testing.expect(violations.items[0].step.bytes == null);

    // NON-VACUITY of this cell. The same listing with a REAL probe
    // touch — the store moved to offset zero — must yield no violation,
    // or the two assertions above would pass on a `findGuardViolations`
    // that had simply stopped honouring probes at all.
    const probed_listing =
        "_probed:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)\n";
    var probed_violations = try findGuardViolations(allocator, probed_listing);
    defer probed_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), probed_violations.items.len);
}

// ---------------------------------------------------------------------------
// Round 6: the INDEX axis, which the displacement termination left open
// ---------------------------------------------------------------------------
//
// Round 5 terminated the DISPLACEMENT: an access at a positive
// displacement lands inside space the frame already owns and cannot
// fault on a guard, so it is not a probe. The rule it installed reads
// the displacement text and stops there — and an x86 memory operand has
// TWO addressing terms, not one.
//
//     movq $0x0, (%rsp,%rax)
//
// has an EMPTY displacement, so `x86MemoryOperandReachesStackPointer`
// answers YES on the strength of `displacement.len == 0`. Its effective
// address is SP + rax. For any non-negative index that is AT OR ABOVE
// SP — the exact condition round 5 rejected one term to the left. The
// index register launders the offset the displacement no longer can:
//
//     subq %rax, %rsp                 ; unbounded descent
//     movq $0x0, (%rsp,%rax)          ; "probe" at SP+rax
//
// yields ZERO violations under the round-5 rule, because
// `findGuardViolations` returns early from `finishFunction` the moment
// `has_probe_touch` is set. INV-4 is disarmed with the offset moved
// into a register.
//
// ## The rule, stated over ALL of the operand rather than a list of
// ## spellings
//
// An x86 SP-based memory operand is `disp(%base,%index,scale)`. With
// the base already established as SP, the access reaches the page SP
// arrived at exactly when the effective address is provably at or below
// SP. Round 6 enumerated displacement SIGN by index PRESENCE and called
// four rows exhaustive; ROUND 7 is that the negative rows were not
// discriminated at all — neither by the displacement's MAGNITUDE nor by
// the index's SCALE, both of which the "counted loop" justification
// silently assumes. Discriminated, the enumeration is six rows and no
// others:
//
//   displacement          | index      | effective address | reaches
//   ----------------------|------------|-------------------|--------
//   empty / 0             | none       | SP                | YES
//   empty / 0             | any        | SP + s*idx        | NO
//   negative, any |d|     | none       | SP - |d|          | YES
//   negative, |d| >= 4096 | scale 1    | SP - |d| + idx    | YES
//   negative, |d| <  4096 | any index  | SP - |d| + s*idx  | NO
//   negative, any |d|     | scale != 1 | SP - |d| + s*idx  | NO
//   positive              | any        | SP + d (+ s*idx)  | NO
//
// Row by row:
//
//   * EMPTY/ZERO with NO index is SP itself — the page the frame just
//     arrived at.
//   * EMPTY/ZERO with ANY index is SP + s*idx, at or above SP for a
//     non-negative index. Round 6's axis.
//   * NEGATIVE with NO index lands below SP with nothing climbing back
//     up, so it reaches at ANY magnitude: `-0x8(%rsp)` faults on a guard
//     exactly as `(%rsp)` does. The magnitude question exists only
//     because an index is present to undo it.
//   * NEGATIVE, at least one stride, UNSCALED index is the self-hosted
//     counted loop. Both conditions are premises of that argument, not
//     decoration: the loop walks `rax` from 0 up to the frame size IN
//     STRIDE INCREMENTS, so the base must be at least a stride for the
//     first iteration to land a page below SP, and the scale must be 1
//     for the address to advance one byte per unit of index.
//   * NEGATIVE, sub-stride, with an index climbs from less than a page
//     below SP and crosses SP+0 almost immediately: `-0x8(%rsp,%rax,8)`
//     is at or above SP for rax >= 1. This is the round-7 laundering
//     shape.
//   * NEGATIVE with a SCALED index crosses SP+0 in 1/s of the
//     iterations the base was sized for, so the base no longer bounds
//     the walk: `-0x1000(%rsp,%rax,8)` is above SP from rax = 512.
//   * POSITIVE is round 5 — space the frame already owns.
//
// The negative-with-index row keeps the self-hosted x86_64 backend's
// only probe form working, and it is why the fix is not "reject every
// indexed operand" — but it is admitted on its premises, not on the
// leading `-`.

test "P0-14 gate: a bare-indexed SP operand does not reach the page SP arrived at" {
    // THE INDEX AXIS, as negative controls in every spelling that can
    // put an unknown non-negative term into the effective address with
    // no negative displacement to bound it.
    //
    // Each of these has an EMPTY or ZERO displacement, so the round-5
    // rule answered YES on `displacement.len == 0`. None of them
    // touches the page SP arrived at: the effective address is SP+rax,
    // which for a non-negative index is at or above SP.
    try std.testing.expect(!isProbeTouch("       0:\t48 c7 04 04 00 00 00 00\tmovq\t$0x0, (%rsp,%rax)"));
    try std.testing.expect(!isProbeTouch("       8:\t48 c7 04 c4 00 00 00 00\tmovq\t$0x0, (%rsp,%rax,8)"));
    try std.testing.expect(!isProbeTouch("      10:\t85 24 04\ttestl\t%esp, (%rsp,%rax)"));
    try std.testing.expect(!isProbeTouch("      13:\t48 83 34 04 00\txorq\t$0x0, (%rsp,%rax)"));
    // An EXPLICIT zero displacement with an index is the same address as
    // an empty one with an index, and is rejected for the same reason.
    try std.testing.expect(!isProbeTouch("      18:\t48 c7 04 84 00 00 00 00\tmovq\t$0x0, 0x0(%rsp,%rax,4)"));
    // The 32-bit spelling, identically.
    try std.testing.expect(!isProbeTouch("       0:\tc7 04 04 00 00 00 00\tmovl\t$0x0, (%esp,%eax)"));

    // AND THE REACHING CLASSES STAY REACHING. Terminating the index axis
    // must not cost a single form the backends emit — the opposite
    // defect, which turns correctly probed code into reported
    // violations.
    try std.testing.expect(isProbeTouch("      23:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("       7:\tc7 04 24 00 00 00 00\tmovl\t$0x0, (%esp)"));
    try std.testing.expect(isProbeTouch("     115:\t48 c7 44 24 00 00 00 00 00\tmovq\t$0x0, 0x0(%rsp)"));
    try std.testing.expect(isProbeTouch("      21:\t85 24 24\ttestl\t%esp, (%rsp)"));
    // The self-hosted counted loop: NEGATIVE displacement WITH an index.
    // The negative base is the stride and the index counts back up
    // through it, so the access is bounded above by SP+0. This is the
    // ONLY probe form the self-hosted x86_64 backend emits and the row
    // that makes the negative-with-index arm load-bearing.
    try std.testing.expect(isProbeTouch(
        "      2b:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));
    try std.testing.expect(isProbeTouch(
        "      2b:\t48 c7 84 04 00 f0 ff ff 00 00 00 00\tmovq\t$0x0, -0x1000(%rsp,%rax,1)",
    ));
}

test "P0-14 gate: an indexed zero store does not launder an unbounded move" {
    // THE END-TO-END CELL for the index axis, through the same
    // `findGuardViolations` the standing gate calls — the analysis whose
    // dynamic-step exemption the recogniser gates.
    //
    // The prologue moves SP by a RUNTIME amount and then writes a zero
    // through an SP-based operand whose offset lives in a REGISTER. Under
    // the round-5 rule the empty displacement made that store a probe,
    // `finishFunction` returned early on `has_probe_touch`, and the
    // unbounded move was reported as nothing.
    const allocator = std.testing.allocator;

    const laundering_listing =
        "_index_launderer:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 04 04 00 00 00 00\tmovq\t$0x0, (%rsp,%rax)\n" ++
        "      14:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      17:\t5d\tpopq\t%rbp\n";

    var violations = try findGuardViolations(allocator, laundering_listing);
    defer violations.deinit(allocator);
    try std.testing.expect(violations.items.len >= 1);
    try std.testing.expectEqualStrings("_index_launderer", violations.items[0].symbol);
    // The reported step is the RUNTIME-sized one, which is what makes it
    // unbounded rather than merely large.
    try std.testing.expect(violations.items[0].step.bytes == null);

    // The SCALED spelling, which addresses even further above SP.
    const scaled_laundering_listing =
        "_scaled_launderer:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 04 c4 00 00 00 00\tmovq\t$0x0, (%rsp,%rax,8)\n";
    var scaled_violations = try findGuardViolations(allocator, scaled_laundering_listing);
    defer scaled_violations.deinit(allocator);
    try std.testing.expect(scaled_violations.items.len >= 1);

    // NON-VACUITY, and it is the load-bearing half. The SAME unbounded
    // move with the self-hosted counted-loop probe — negative
    // displacement, same index register — must yield NO violation. If
    // this failed, the two assertions above would be passing on a rule
    // that had simply stopped honouring indexed probes at all, which
    // would turn every self-hosted-compiled function into a reported
    // violation.
    const counted_loop_listing =
        "_counted_loop:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)\n";
    var counted_violations = try findGuardViolations(allocator, counted_loop_listing);
    defer counted_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), counted_violations.items.len);
}

// ---------------------------------------------------------------------------
// Round 7: the negative arm is a HOLE, not a row
// ---------------------------------------------------------------------------
//
// Round 6 terminated the index axis for an EMPTY displacement and left
// the negative arm exactly as round 5 wrote it:
//
//     if (displacement.len != 0 and displacement[0] == '-') return true;
//
// That test fires BEFORE `x86MemoryOperandHasIndexRegister` is ever
// consulted, so ANY negative displacement of ANY magnitude with ANY
// index register at ANY scale is admitted. The justification written
// above it covers exactly one shape — the self-hosted counted loop,
// where the negative base is at least one probe stride and the index
// counts back up toward SP+0 in stride increments — and the code
// admits an unbounded superset of it.
//
// The laundering prologue that superset permits:
//
//     subq %rax, %rsp                      ; unbounded descent
//     movq $0x0, -0x8(%rsp,%rax,8)         ; "probe" at SP - 8 + 8*rax
//
// The effective address is SP - 8 + 8*rax. For rax >= 1 that is at or
// above SP and climbing eight bytes per unit — it reaches nothing, and
// the eight-byte negative base cannot bound it because the index is not
// walking a stride, it is walking a scaled array. Under the round-6
// rule this yields ZERO violations: `finishFunction` returns early on
// `has_probe_touch`, so INV-4's unbounded-move detection is disarmed
// with the offset moved into a register and the displacement made
// nominally negative.
//
// ## The rule the justification actually supports
//
// A negative displacement WITH an index reaches only under the two
// conditions the counted loop supplies and the laundering prologue does
// not:
//
//   * |displacement| >= probe_stride_bytes. The negative base must be
//     at least one full stride, because that is what makes the access
//     land a stride below the frame's current SP at the loop's first
//     iteration and what bounds the walk. A sub-stride base (-0x8,
//     -0x1, -0x800) does not descend past a guard under any index
//     value; it just shifts a climbing address down by less than a page.
//
//   * The index is UNSCALED (scale 1, spelled either `(%rsp,%rax)` or
//     `(%rsp,%rax,1)`). The counted loop increments its index BY THE
//     STRIDE, so the scale is 1 and the effective address moves one
//     byte per unit of index. A scale of 2, 4, or 8 multiplies the
//     index's contribution and lets the address climb past SP+0 in a
//     fraction of the iterations the negative base was sized for — the
//     bound the row claims stops holding.
//
// Neither condition is a heuristic about what LLVM happens to emit:
// each is the precise arithmetic premise the "counted loop" argument
// rests on. Where either fails, the argument for admitting the operand
// fails with it, and the correct answer is NO.
//
// ## The enumeration, discriminated
//
// The four-row table was not exhaustive as documented: it collapsed
// every negative operand into two rows without discriminating magnitude
// or scale. Six rows, and no others:
//
//   displacement          | index      | effective address     | reaches
//   ----------------------|------------|-----------------------|--------
//   empty / 0             | none       | SP                    | YES
//   empty / 0             | any        | SP + s*idx            | NO
//   negative, any |d|     | none       | SP - |d|              | YES
//   negative, |d| >= 4096 | scale 1    | SP - |d| + idx        | YES
//   negative, |d| <  4096 | any index  | SP - |d| + s*idx      | NO
//   negative, any |d|     | scale != 1 | SP - |d| + s*idx      | NO
//   positive              | any        | SP + d (+ s*idx)      | NO
//
// The bare-negative row keeps NO magnitude condition: with no index
// there is nothing climbing back up, so `-0x8(%rsp)` lands eight bytes
// below SP and reaches the page SP arrived at exactly as `(%rsp)` does.
// The magnitude question only exists because an index is present to
// undo it.

test "P0-14 gate: a negative displacement does not admit any index at any scale" {
    // RED FIRST. Each of these has a NEGATIVE displacement and an index,
    // so the round-6 rule answered YES on `displacement[0] == '-'`
    // before ever looking at the index — and none of them is the
    // counted loop the row was written for.

    // SUB-STRIDE base with a SCALED index: SP - 8 + 8*rax. Climbs eight
    // bytes per unit from eight bytes below SP; at rax >= 1 it is at or
    // above SP. The laundering shape.
    try std.testing.expect(!isProbeTouch(
        "       0:\t48 c7 44 c4 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp,%rax,8)",
    ));
    // SUB-STRIDE base, UNSCALED index: SP - 1 + rax. One byte of
    // headroom is not a stride; this cannot fault on a guard.
    try std.testing.expect(!isProbeTouch(
        "       9:\t48 c7 44 04 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax)",
    ));
    // SUB-STRIDE base, SCALED index — both conditions fail at once.
    try std.testing.expect(!isProbeTouch(
        "      12:\t48 c7 44 c4 ff 00 00 00 00\tmovq\t$0x0, -0x1(%rsp,%rax,8)",
    ));
    // 2048 bytes: half a stride. A magnitude that LOOKS substantial and
    // still cannot carry the access past a 4096-byte guard.
    try std.testing.expect(!isProbeTouch(
        "      1b:\t48 c7 84 04 00 f8 ff ff 00 00 00 00\tmovq\t$0x0, -0x800(%rsp,%rax)",
    ));
    // STRIDE magnitude, BAD SCALE: -0x1000 is a full stride but the
    // index contributes eight bytes per unit, so the walk crosses SP+0
    // in 512 iterations rather than the 4096 the base was sized for.
    try std.testing.expect(!isProbeTouch(
        "      24:\t85 a4 c4 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax,8)",
    ));
    // The read form and the 32-bit spelling take the same rule.
    try std.testing.expect(!isProbeTouch("      2d:\t85 64 04 f8\ttestl\t%esp, -0x8(%rsp,%rax)"));
    try std.testing.expect(!isProbeTouch(
        "      31:\tc7 44 84 fc 00 00 00 00\tmovl\t$0x0, -0x4(%esp,%eax,4)",
    ));

    // AND THE COUNTED LOOP STAYS GREEN. This is the load-bearing half:
    // `-0x1000(%rsp,%rax)` is the ONLY probe the self-hosted x86_64
    // backend emits, and a rule that lost it would turn every
    // self-hosted-compiled function into a reported violation.
    try std.testing.expect(isProbeTouch(
        "      2b:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));
    // A DIFFERENT index register — the loop's register allocation is
    // per-function, so the rule must key on the scale, not the name.
    try std.testing.expect(isProbeTouch(
        "      32:\t85 a4 14 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%r10)",
    ));
    // The EXPLICIT scale-1 spelling addresses the same byte.
    try std.testing.expect(isProbeTouch(
        "      39:\t48 c7 84 04 00 f0 ff ff 00 00 00 00\tmovq\t$0x0, -0x1000(%rsp,%rax,1)",
    ));
    // A LARGER stride multiple is still at least one stride below SP.
    try std.testing.expect(isProbeTouch(
        "      45:\t85 a4 04 00 e0 ff ff\ttestl\t%esp, -0x2000(%rsp,%rax)",
    ));
    // BARE NEGATIVE keeps no magnitude condition: with no index there is
    // nothing climbing back up, so any negative displacement lands below
    // SP and reaches.
    try std.testing.expect(isProbeTouch(
        "      4c:\t48 c7 44 24 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp)",
    ));
    try std.testing.expect(isProbeTouch("      55:\t85 64 24 f8\ttestl\t%esp, -0x8(%rsp)"));
}

test "P0-14 gate: a negative scaled store does not launder an unbounded move" {
    // THE END-TO-END CELL for the round-7 axis, through the same
    // `findGuardViolations` the standing gate calls.
    //
    // The prologue moves SP by a RUNTIME amount and then writes a zero
    // through an operand whose displacement is negative but sub-stride
    // and whose index is scaled by eight. Under the round-6 rule the
    // leading '-' made that a probe before the index was examined,
    // `finishFunction` returned early on `has_probe_touch`, and the
    // unbounded move was reported as nothing.
    const allocator = std.testing.allocator;

    const laundering_listing =
        "_negative_scaled_launderer:\n" ++
        "       0:\t55\tpushq\t%rbp\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 44 c4 f8 00 00 00 00\tmovq\t$0x0, -0x8(%rsp,%rax,8)\n" ++
        "      15:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      18:\t5d\tpopq\t%rbp\n";

    var violations = try findGuardViolations(allocator, laundering_listing);
    defer violations.deinit(allocator);
    try std.testing.expect(violations.items.len >= 1);
    try std.testing.expectEqualStrings("_negative_scaled_launderer", violations.items[0].symbol);
    // The reported step is the RUNTIME-sized one, which is what makes it
    // unbounded rather than merely large.
    try std.testing.expect(violations.items[0].step.bytes == null);

    // The SUB-STRIDE, UNSCALED spelling: the other way the counted-loop
    // premise fails, and it must be caught by the magnitude condition
    // rather than by the scale one.
    const sub_stride_listing =
        "_sub_stride_launderer:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t48 c7 84 04 00 f8 ff ff 00 00 00 00\tmovq\t$0x0, -0x800(%rsp,%rax)\n";
    var sub_stride_violations = try findGuardViolations(allocator, sub_stride_listing);
    defer sub_stride_violations.deinit(allocator);
    try std.testing.expect(sub_stride_violations.items.len >= 1);

    // NON-VACUITY, and the load-bearing half: the SAME unbounded move
    // with the genuine counted-loop probe — stride magnitude, unscaled
    // index — must still yield NO violation. If this failed, the two
    // assertions above would be passing on a rule that had stopped
    // honouring indexed probes at all.
    const counted_loop_listing =
        "_round7_counted_loop:\n" ++
        "       4:\tb8 00 80 01 00\tmovl\t$0x18000, %eax\n" ++
        "       9:\t48 29 c4\tsubq\t%rax, %rsp\n" ++
        "       c:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)\n";
    var counted_violations = try findGuardViolations(allocator, counted_loop_listing);
    defer counted_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), counted_violations.items.len);
}

// ---------------------------------------------------------------------------
// Every spelling that the backends emit
// ---------------------------------------------------------------------------
//
// The x86 forms below are not guessed. They were enumerated by
// compiling the frame fixture for `x86_64-linux-gnu` and
// `x86-linux-gnu` at Debug / ReleaseSafe / ReleaseFast / ReleaseSmall
// on BOTH backends (`-fllvm` and `-fno-llvm`) with `-fstack-check`, and
// by compiling a C VLA at `-O2`, then taking every instruction whose
// destination field is exactly `%rsp` or `%esp`:
//
//     subq  $0x18000, %rsp        ; fixed-frame decrement, immediate
//     subq  %rax, %rsp            ; fixed-frame decrement, REGISTER
//     movq  %r11, %rsp            ; the over-aligned install
//     movq  %rbp, %rsp            ; the epilogue restore
//     movq  %rdi, %rsp            ; the VLA install (C VLA at -O2)
//     leaq  -0x8(%rbp), %rsp      ; the epilogue restore, lea spelling
//     leaq  -0x1000(%rsp), %rsp   ; a descent, lea spelling
//     andq  $-0x1000, %rsp        ; the over-aligned mask, IN-PLACE
//     subl  $0x18000, %esp        ; the 32-bit forms, identically
//     movl  %eax, %esp
//
// x86 is a TWO-OPERAND architecture: `subq %rax, %rsp` has SP as both a
// source and the destination, and `andq $-0x1000, %rsp` rewrites SP IN PLACE,
// descending by up to `align-1` bytes with no immediate that says so.

test "P0-14 gate: the x86_64 immediate SP decrement is decoded" {
    // `subq $imm, %rsp` is the x86_64 fixed-frame decrement. Its
    // magnitude is readable from the line, and a gate that cannot read it
    // reports a 96 KiB single-step prologue as clean.
    //
    // Observed at ReleaseSafe/ReleaseFast/ReleaseSmall on the LLVM
    // backend as the probe loop's own body (`subq $0x1000, %rsp`) and
    // in Debug across 1200+ prologues.
    const small = decodeSpStep("     14f:\t48 81 ec 00 10 00 00\tsubq\t$0x1000, %rsp").?;
    try std.testing.expectEqual(@as(u64, 0x1000), small.bytes.?);
    try std.testing.expectEqual(@as(u64, 0x14f), small.address);

    // objdump appends `# imm = 0x18000` to wide immediates. The
    // annotation must not be parsed as part of the operand.
    const annotated = decodeSpStep(
        "     148:\t49 81 eb 00 80 01 00\tsubq\t$0x18000, %rsp          # imm = 0x18000",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x18000), annotated.bytes.?);

    // The 32-bit spelling is the same instruction with a different
    // suffix and register name.
    const thirty_two_bit = decodeSpStep("      fa:\t81 ec 00 10 00 00\tsubl\t$0x1000, %esp").?;
    try std.testing.expectEqual(@as(u64, 0x1000), thirty_two_bit.bytes.?);

    // NEGATIVE CONTROLS. A memory operand that MENTIONS %rsp does not
    // move it, and neither does a subtraction into another register —
    // decoding either would invent violations that do not exist.
    try std.testing.expect(decodeSpStep("      31:\t48 83 6c 24 08 10\tsubq\t$0x10, 0x8(%rsp)") == null);
    try std.testing.expect(decodeSpStep("     148:\t49 81 eb 00 80 01 00\tsubq\t$0x18000, %r11") == null);
    // ADD moves SP UP: the epilogue, not a descent.
    try std.testing.expect(decodeSpStep("     142:\t48 81 c4 00 80 01 00\taddq\t$0x18000, %rsp") == null);
}

test "P0-14 gate: the x86_64 register-source SP decrement is an unbounded step" {
    // `subq %rax, %rsp` — the SELF-HOSTED x86_64 backend's fixed-frame
    // decrement, observed at ReleaseFast on `-fno-llvm`:
    //
    //     movl  $0x18008, %eax
    //     subq  %rax, %rsp
    //     testl %esp, -0x1000(%rsp,%rax)
    //
    // The magnitude is a register value, so no static bound can be read
    // from the line.
    const dynamic = decodeSpStep("     1da:\t48 29 c4\tsubq\t%rax, %rsp").?;
    try std.testing.expect(dynamic.bytes == null);
    try std.testing.expectEqual(@as(u64, 0x1da), dynamic.address);

    const thirty_two_bit = decodeSpStep("     10b:\t29 c4\tsubl\t%eax, %esp").?;
    try std.testing.expect(thirty_two_bit.bytes == null);
}

test "P0-14 gate: every x86 SP-install spelling routes through provenance" {
    // The x86 half of the round-2 spelling audit. Each of these
    // instructions has `%rsp` as its exact destination and a general
    // register as its source, so each installs SP from a value whose
    // provenance decides whether it descends.
    //
    // The listings put an SP-DERIVED value in the source register
    // (`movq %rsp, %r11` then `subq %rcx, %r11`), which makes every one
    // of them a genuine unbounded descent in a function with no probe
    // touch — exactly one violation each.
    const allocator = std.testing.allocator;

    const spellings = [_][]const u8{
        // The LLVM over-aligned install and the self-hosted VLA install.
        "      36:\t4c 89 dc\tmovq\t%r11, %rsp\n",
        // The `lea` spelling of the same move.
        "      36:\t48 8d 24 1c\tleaq\t(%r11,%rbx), %rsp\n",
        // Register-form add into SP.
        "      36:\t4c 01 dc\taddq\t%r11, %rsp\n",
    };
    for (spellings) |spelling| {
        const listing = try std.mem.concat(allocator, u8, &.{
            "_x86_spelling:\n",
            "       7:\t49 89 e3\tmovq\t%rsp, %r11\n",
            "       a:\t49 29 cb\tsubq\t%rcx, %r11\n",
            spelling,
        });
        defer allocator.free(listing);

        var violations = try findGuardViolations(allocator, listing);
        defer violations.deinit(allocator);
        if (violations.items.len != 1) {
            std.debug.print(
                "\n=== P0-14 UNDECODED x86 SP-WRITE SPELLING ===\n{s}" ++
                    "installs %rsp from an SP-derived register and must be reported as an\n" ++
                    "unbounded descent; the gate found {d} violation(s).\n",
                .{ spelling, violations.items.len },
            );
            return error.TestUnexpectedResult;
        }
    }

    // The MASK form. `andq $-0x1000, %rsp` rewrites SP in place and can
    // descend by up to `align - 1` bytes with nothing touched on the
    // way, and is observed verbatim in Debug's over-aligned prologue. Its
    // source IS %rsp, yet it is no ordinary decrement; it must be an
    // unbounded step instead.
    const mask_listing =
        "_x86_mask:\n" ++
        "       5:\t48 81 e4 00 f0 ff ff\tandq\t$-0x1000, %rsp\n";
    var mask_violations = try findGuardViolations(allocator, mask_listing);
    defer mask_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), mask_violations.items.len);

    // NEGATIVE CONTROL 1: the epilogue restore. `movq %rbp, %rsp` and
    // `leaq -0x8(%rbp), %rsp` both put SP back at or above where the
    // prologue found it — 1597 and 97 occurrences respectively in the
    // Debug object, so misreporting them would bury every real finding.
    const epilogue_listing =
        "_x86_epilogue:\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "      33:\t48 89 ec\tmovq\t%rbp, %rsp\n" ++
        "      36:\t5d\tpopq\t%rbp\n";
    var epilogue_violations = try findGuardViolations(allocator, epilogue_listing);
    defer epilogue_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), epilogue_violations.items.len);

    const lea_epilogue_listing =
        "_x86_lea_epilogue:\n" ++
        "       1:\t48 89 e5\tmovq\t%rsp, %rbp\n" ++
        "      33:\t48 8d 65 f8\tleaq\t-0x8(%rbp), %rsp\n";
    var lea_epilogue_violations = try findGuardViolations(allocator, lea_epilogue_listing);
    defer lea_epilogue_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), lea_epilogue_violations.items.len);

    // NEGATIVE CONTROL 2: a stack SWITCH. SP installed from a value
    // loaded out of MEMORY is a move to a different mapping with its
    // own guard, not a descent within this frame, as in the fiber context
    // switch.
    const switch_listing =
        "_x86_switch:\n" ++
        "       0:\t4c 8b 1f\tmovq\t(%rdi), %r11\n" ++
        "       3:\t4c 89 dc\tmovq\t%r11, %rsp\n";
    var switch_violations = try findGuardViolations(allocator, switch_listing);
    defer switch_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), switch_violations.items.len);
}

test "P0-14 gate: the x86 probe recogniser accepts every form the backend emits" {
    // ENUMERATED, not guessed. The frame fixture was compiled for
    // `x86_64-linux-gnu` and `x86-linux-gnu` at all four optimize modes
    // on BOTH backends with `-fstack-check`, and the probe instructions
    // counted:
    //
    //   target      mode          backend  testl-%esp  movq/movl-$0
    //   x86_64      Debug         llvm              0            78
    //   x86_64      Debug         self-hosted      76             0
    //   x86_64      ReleaseSafe   llvm              0             5
    //   x86_64      ReleaseSafe   self-hosted      69             0
    //   x86_64      ReleaseFast   llvm              0             5
    //   x86_64      ReleaseFast   self-hosted       4             0
    //   x86_64      ReleaseSmall  llvm              0             5
    //   x86_64      ReleaseSmall  self-hosted       4             0
    //   x86 (32)    all four      llvm              0        94 / 5
    //
    // The split is by BACKEND, not by optimize mode: LLVM lowers the
    // probe to a zero STORE through SP, the self-hosted x86_64 backend
    // to a `testl %esp, <mem>` READ through SP. Both touch the page,
    // which is all INV-4 requires. The round-2 recogniser knew only the
    // store, which is why it covered LLVM and missed self-hosted
    // entirely.
    //
    // The self-hosted form comes in two addressing modes, and BOTH are
    // in the emitted output:
    //
    //     testl %esp, (%rsp)                 ; the over-aligned loop
    //     testl %esp, -0x1000(%rsp,%rax)     ; the counted loop
    //
    // The second is the one a naive matcher misses: the index register
    // makes the operand text differ per function.

    // --- the LLVM store form, 64- and 32-bit ---
    try std.testing.expect(isProbeTouch("     115:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("     100:\tc7 04 24 00 00 00 00\tmovl\t$0x0, (%esp)"));

    // --- the self-hosted read form, both addressing modes ---
    try std.testing.expect(isProbeTouch("      21:\t85 24 24\ttestl\t%esp, (%rsp)"));
    try std.testing.expect(isProbeTouch(
        "     1dd:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rsp,%rax)",
    ));

    // NEGATIVE CONTROLS.
    //
    // A store of a REAL VALUE through SP is ordinary frame traffic —
    // 4347 `movb %reg, imm(%rsp)` lines in the Debug object alone —
    // and accepting it would let any function with a single spill claim
    // to be probed, which is the failure mode that switches a security
    // gate off while leaving it green.
    try std.testing.expect(!isProbeTouch("     122:\t40 88 bd 00 80 fe ff\tmovb\t%dil, -0x18000(%rbp)"));
    try std.testing.expect(!isProbeTouch("     1f0:\t40 88 3c 24\tmovb\t%dil, (%rsp)"));
    // A zero store through a GENERAL register proves nothing about
    // where the stack pointer is.
    try std.testing.expect(!isProbeTouch("      69:\t48 c7 04 24 00 00 00 00\tmovq\t$0x0, (%rax)"));
    // A NON-ZERO immediate store through SP is data, not a probe.
    try std.testing.expect(!isProbeTouch("      a0:\t48 c7 84 24 20 01 01 00\tmovq\t$0x10000, (%rsp)"));
    // `testl` against a general register does not touch a stack page.
    try std.testing.expect(!isProbeTouch("      1c:\t85 c0\ttestl\t%eax, %eax"));
    // Nor does a `testl` whose memory operand is based on something
    // other than the stack pointer.
    try std.testing.expect(!isProbeTouch("      2c:\t85 a4 04 00 f0 ff ff\ttestl\t%esp, -0x1000(%rax,%rcx)"));
}

// ---------------------------------------------------------------------------
// Round 4: the SP writes the mnemonic list did not name
// ---------------------------------------------------------------------------
//
// Rounds 2 and 3 grew the decoder by ENUMERATING what the backends
// emitted and adding an arm per observed spelling. That method has a
// structural blind spot, and round 4 is what walking into it looks
// like: the enumeration varied optimize mode, target, and backend, but
// held `-march` at its default. LLVM's `useLeaForSP` subtargets — Atom
// and Bonnell — lower the SAME frame decrement to a different
// instruction, and the decoder, built from a list of mnemonics that had
// never seen it, read that instruction as nothing at all.
//
// Compiled in this tree and disassembled with the same `objdump` the
// gate itself calls:
//
//     zig cc -target x86_64-linux-gnu -O2 -march=atom deep.c
//       leaq -0x18000(%rsp), %rsp        <-- 98304 bytes, ONE step
//
//     zig cc -target x86_64-linux-gnu -O2 deep.c        (default march)
//       subq $0x18000, %rsp              <-- the SAME frame, decoded
//
// 98304 bytes is 24 guard pages cleared in a single unprobed
// instruction. The default-`-march` spelling was a reported violation;
// the Atom spelling was silence. Nothing about the program changed —
// only the subtarget, which a downstream consumer sets with a flag.
//
// The four cells below are the four distinct ways an SP write escaped
// the list, each pinned to output from THIS tree rather than to a
// spelling someone reasoned their way to:
//
//   1. `leaq -<disp>(%rsp), %rsp` — a bounded descent whose magnitude
//      is `|disp|`, measured against the stride exactly as `subq $imm`.
//      A POSITIVE displacement is the matching epilogue and is not a
//      step. An INDEX register (`lea (%rsp,%rax,N), %rsp`) makes the
//      distance a runtime value: unbounded.
//
//   2. `leaq -0x18000(%rsp), %r11` + `movq %r11, %rsp` — the same
//      descent routed through a register. The install classifier calls
//      this a `stack_switch` because `instructionReadsStackPointer`
//      skips every memory-reference field, which for a NON-dereferencing
//      mnemonic throws away the only SP-derivation edge in the chain.
//
//   3. `addq $-<imm>, %rsp` — a descent spelled as an addition. The
//      `sub` arm returns early on a negative immediate, which is right
//      THERE (`subq $-imm, %rsp` moves SP UP) and wrong for `add`.
//
//   4. `xorq $0x0, (%rsp)` — a probe form LLVM emits for the dynamic
//      alloca loop in the same objects that carry `movq $0x0, (%rsp)`
//      for the fixed one. `isProbeTouch` accepted the store and
//      rejected the xor, so every function with a VLA read as unprobed.
//
// All four are in ONE object file in this tree: `probed_atom.o`,
// compiled `-O2 -march=atom -fstack-clash-protection` from a fixed
// 96 KiB frame plus a VLA.

test "P0-14 gate: `lea` into SP is a first-class SP step" {
    // The round-4 blocking finding. `leaq -<disp>(%rsp), %rsp` is the
    // Atom/Bonnell spelling of `subq $<disp>, %rsp` — same frame, same
    // descent, same guard pages crossed, and before this cell the
    // decoder returned null for it.
    //
    // Verbatim from `objdump -d` of this tree's `-march=atom` build:
    const atom_descent = decodeSpStep(
        "       5:\t48 8d a4 24 00 80 fe ff\tleaq\t-0x18000(%rsp), %rsp",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x18000), atom_descent.bytes.?);
    try std.testing.expectEqual(@as(u64, 0x5), atom_descent.address);

    // The probe LOOP body in the same object descends one stride at a
    // time in the same spelling.
    const loop_body = decodeSpStep(
        "       e:\t48 8d a4 24 00 f0 ff ff\tleaq\t-0x1000(%rsp), %rsp",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x1000), loop_body.bytes.?);

    // An INDEX register makes the distance a runtime value. `lea` with
    // a scaled index is the one shape whose magnitude cannot be read
    // off the line, so it decodes UNBOUNDED rather than as some
    // convenient displacement.
    const indexed = decodeSpStep("      14:\t48 8d 24 04\tleaq\t(%rsp,%rax), %rsp").?;
    try std.testing.expect(indexed.bytes == null);
    const scaled = decodeSpStep("      18:\t48 8d 24 84\tleaq\t(%rsp,%rax,4), %rsp").?;
    try std.testing.expect(scaled.bytes == null);

    // NEGATIVE CONTROLS.
    //
    // A POSITIVE displacement is the epilogue — `leaq 0x18000(%rsp),
    // %rsp` is what the Atom build emits where the default build emits
    // `addq $0x18000, %rsp`. It moves SP UP, through pages already
    // walked on the way down, and decoding it as a step would report a
    // violation on every correctly probed Atom function.
    try std.testing.expect(decodeSpStep(
        "      3f:\t48 8d a4 24 00 80 01 00\tleaq\t0x18000(%rsp), %rsp",
    ) == null);
    // A `lea` into a GENERAL register does not move SP. (It is an
    // SP-DERIVATION, which the provenance walk handles — see the
    // memory-operand cell — but it is not itself a step.)
    try std.testing.expect(decodeSpStep(
        "       0:\t4c 8d 9c 24 00 80 fe ff\tleaq\t-0x18000(%rsp), %r11",
    ) == null);
    // A `lea` into SP whose base is NOT SP is an install from a foreign
    // value: the provenance walk's business, not a bounded descent this
    // decoder can measure.
    try std.testing.expect(decodeSpStep(
        "      22:\t48 8d 65 f8\tleaq\t-0x8(%rbp), %rsp",
    ) == null);
    // The frame-pointer establish: `lea` into a general register with
    // no displacement at all, which the Atom build emits in place of
    // `movq %rsp, %rbp`.
    try std.testing.expect(decodeSpStep("       1:\t48 8d 2c 24\tleaq\t(%rsp), %rbp") == null);
}

test "P0-14 gate: an SP-based memory operand is an SP derivation" {
    // The round-4 provenance finding. Split the Atom descent across two
    // instructions and the classifier loses it entirely:
    //
    //     leaq -0x18000(%rsp), %r11    ; r11 = rsp - 98304
    //     movq %r11, %rsp              ; SP descends 98304 bytes
    //
    // `instructionReadsStackPointer` skipped EVERY memory-reference
    // field, on the reasoning that `movq 0x8(%rsp), %rax` loads what is
    // stored at that address rather than the address itself. True for a
    // load. False for `lea`, whose entire purpose is to compute the
    // ADDRESS — and the address of `-0x18000(%rsp)` is SP arithmetic.
    //
    // With the edge dropped, the walk reached `%r11`'s definition, saw
    // no SP source, and answered `stack_switch`: a 24-guard-page
    // unprobed descent classified as a jump to an unrelated stack.
    const allocator = std.testing.allocator;

    const listing =
        "lea_via_register:\n" ++
        "       0:\t4c 8d 9c 24 00 80 fe ff\tleaq\t-0x18000(%rsp), %r11\n" ++
        "       8:\t4c 89 dc\tmovq\t%r11, %rsp\n" ++
        "       b:\tc3\tretq\n";

    var violations = try findGuardViolations(allocator, listing);
    defer violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), violations.items.len);
    try std.testing.expectEqualStrings("lea_via_register", violations.items[0].symbol);

    // The unit-level edge, stated directly: `lea` READS the stack
    // pointer when its memory operand is SP-based.
    try std.testing.expect(instructionReadsStackPointer("leaq", "-0x18000(%rsp), %r11"));
    try std.testing.expect(instructionReadsStackPointer("leaq", "(%rsp,%rax,4), %r11"));
    try std.testing.expect(instructionReadsStackPointer("leal", "-0x1000(%esp), %ecx"));

    // NEGATIVE CONTROLS — the skip that must SURVIVE.
    //
    // A genuine dereferencing load through SP yields the STORED value,
    // not SP. The fiber context switch is exactly this shape, and
    // calling it SP-derived would turn all 54 kernel stack switches
    // into reported descents.
    try std.testing.expect(!instructionReadsStackPointer("movq", "0x8(%rsp), %rax"));
    try std.testing.expect(!instructionReadsStackPointer("movl", "0x8(%esp), %eax"));
    // A `lea` with no SP anywhere in it derives nothing from SP.
    try std.testing.expect(!instructionReadsStackPointer("leaq", "-0x18000(%rbp), %r11"));
    try std.testing.expect(!instructionReadsStackPointer("leaq", "(%rax,%rcx,4), %r11"));

    // And the classifier still calls a real switch a switch: SP
    // installed from a value LOADED out of memory.
    const switch_listing =
        "context_switch:\n" ++
        "       0:\t4c 8b 1e\tmovq\t(%rsi), %r11\n" ++
        "       3:\t4c 89 dc\tmovq\t%r11, %rsp\n" ++
        "       6:\tc3\tretq\n";
    var switch_violations = try findGuardViolations(allocator, switch_listing);
    defer switch_violations.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), switch_violations.items.len);
}

test "P0-14 gate: `add` with a negative immediate is a descent" {
    // A descent spelled as an addition. `addq $-0x18000, %rsp` is
    // `rsp -= 98304`, and the decoder — which treated ALL of `add` as
    // the epilogue — read it as nothing.
    //
    // Assembled and disassembled in this tree; objdump renders the
    // immediate signed, with the unsigned encoding in the annotation:
    //
    //       c: 48 81 c4 00 80 fe ff  addq $-0x18000, %rsp  # imm = 0xFFFE8000
    const negative_add = decodeSpStep(
        "       c:\t48 81 c4 00 80 fe ff\taddq\t$-0x18000, %rsp         # imm = 0xFFFE8000",
    ).?;
    try std.testing.expectEqual(@as(u64, 0x18000), negative_add.bytes.?);
    try std.testing.expectEqual(@as(u64, 0xc), negative_add.address);

    const thirty_two_bit = decodeSpStep("      2a:\t81 c4 00 f0 ff ff\taddl\t$-0x1000, %esp").?;
    try std.testing.expectEqual(@as(u64, 0x1000), thirty_two_bit.bytes.?);

    // A register-source `add` into SP is not decoded HERE: it is an
    // install whose provenance decides it, and it is already routed
    // through `movIntoStackPointerSource`. Decoding it as a bounded
    // step would be inventing a magnitude.

    // NEGATIVE CONTROLS.
    //
    // A POSITIVE `add` immediate is the epilogue and stays one.
    try std.testing.expect(decodeSpStep(
        "      27:\t48 81 c4 00 80 01 00\taddq\t$0x18000, %rsp          # imm = 0x18000",
    ) == null);
    // `subq $-imm, %rsp` is an ASCENT — `rsp -= -98304` moves SP UP by
    // 98304 — and must NOT reach the descent path. This is why the two
    // arms cannot share code: the sign means opposite things.
    try std.testing.expect(decodeSpStep(
        "      14:\t48 81 ec 00 80 fe ff\tsubq\t$-0x18000, %rsp",
    ) == null);
    // Neither spelling moves SP when the destination is another
    // register or a memory location.
    try std.testing.expect(decodeSpStep("      33:\t49 81 c3 00 80 fe ff\taddq\t$-0x18000, %r11") == null);
    try std.testing.expect(decodeSpStep("      3b:\t48 83 44 24 08 f0\taddq\t$-0x10, 0x8(%rsp)") == null);
}

test "P0-14 gate: the xor-zero probe form is recognised" {
    // LLVM emits TWO probe spellings under `-fstack-clash-protection`,
    // one per loop shape, and this tree's `probed_atom.o` contains both:
    //
    //     movq $0x0, (%rsp)      ; the FIXED-frame probe loop
    //     xorq $0x0, (%rsp)      ; the DYNAMIC (alloca/VLA) probe loop
    //
    // Confirmed at `-march=atom` AND `-march=skylake`, so it is the
    // dynamic-alloca lowering rather than a subtarget quirk. The
    // recogniser accepted the store and rejected the xor, which made
    // every function containing a VLA read as UNPROBED — and an
    // unprobed function's dynamic step is a reported violation, so the
    // failure was noisy in the direction that gets a gate disabled.
    //
    // A zero xor through SP is a probe by the same argument the zero
    // store is: it moves no information (x ^ 0 == x) and its only
    // effect is to touch the page.
    try std.testing.expect(isProbeTouch("      6a:\t48 83 34 24 00\txorq\t$0x0, (%rsp)"));
    try std.testing.expect(isProbeTouch("      82:\t83 34 24 00\txorl\t$0x0, (%esp)"));

    // NEGATIVE CONTROLS.
    //
    // A NON-ZERO xor immediate through SP flips real bits: that is a
    // data write, not a page walk, and accepting it would let ordinary
    // frame traffic claim to be probed.
    try std.testing.expect(!isProbeTouch("      6a:\t48 83 34 24 01\txorq\t$0x1, (%rsp)"));
    try std.testing.expect(!isProbeTouch("      6a:\t48 81 34 24 00 10 00 00\txorq\t$0x1000, (%rsp)"));
    // A zero xor through a GENERAL register proves nothing about where
    // the stack pointer is.
    try std.testing.expect(!isProbeTouch("      6a:\t48 83 30 00\txorq\t$0x0, (%rax)"));
    try std.testing.expect(!isProbeTouch("      6a:\t48 83 75 f8 00\txorq\t$0x0, -0x8(%rbp)"));
    // A register-source xor through SP is a read-modify-write of real
    // data, not a probe.
    try std.testing.expect(!isProbeTouch("      6a:\t48 31 04 24\txorq\t%rax, (%rsp)"));
}

test "P0-14 gate: every SP write in the corpus is claimed by some arm" {
    // The ANTI-VACUITY cell, and the one cell in this file that is not
    // built from the decoder's own vocabulary.
    //
    // Every round of this campaign found the same class of defect: an
    // instruction that writes the stack pointer, that no arm of the
    // decoder names, and that therefore passes in SILENCE. Round 4 found
    // `lea`, `add $-imm`, and an SP-derivation through a memory operand.
    // Each was closed by adding the missing arm — which is a fix for the
    // instance and not for the class, because the next unnamed spelling
    // is silent in exactly the same way.
    //
    // This cell asks the question from the other side. It does not
    // consult the decoder's mnemonic list at all. It takes every
    // instruction line in the corpus whose LAST OPERAND FIELD is exactly
    // `%rsp` or `%esp` — the structural definition of "this instruction
    // writes the stack pointer" in AT&T syntax, independent of what the
    // instruction is called — and asserts that SOME arm claims it:
    //
    //   * `decodeSpStep` reads it as a step (bounded or unbounded), or
    //   * `movIntoStackPointerSource` routes it to the provenance
    //     classifier as an install, or
    //   * it appears in the EXPLICIT exclusion list below, each entry
    //     carrying the reason it cannot move SP downward.
    //
    // An SP write matching none of the three fails this test. That is
    // the point: a future backend, subtarget, or LLVM version that
    // invents a fourth spelling gets a loud failure here rather than a
    // silent pass in the gate that matters.
    const allocator = std.testing.allocator;

    const corpus = try readSpWriteCorpus(allocator);
    defer allocator.free(corpus.text);

    var unclaimed: std.ArrayListUnmanaged([]const u8) = .empty;
    defer unclaimed.deinit(allocator);

    var claimed_count: usize = 0;
    var line_iter = std.mem.splitScalar(u8, corpus.text, '\n');
    while (line_iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const parts = splitInstruction(line) orelse continue;

        // The structural test for an SP write, asked WITHOUT reference
        // to the mnemonic: in AT&T syntax the destination is the last
        // operand field, so a last field of exactly `%rsp`/`%esp` is an
        // instruction whose result lands in the stack pointer.
        const field_count = operandFieldCount(parts.operands);
        if (field_count < 2) continue;
        var field_iter = operandFields(parts.operands);
        var last_field: []const u8 = "";
        while (field_iter.next()) |field| last_field = field;
        if (!isX86StackPointer(std.mem.trim(u8, last_field, " \t\r"))) continue;
        // A mnemonic that writes nothing (`cmpq %r11, %rsp`) has SP as
        // a SOURCE in its last field, not a destination.
        if (x86MnemonicWritesNothing(parts.mnemonic)) continue;

        if (spWriteIsClaimed(line, parts.mnemonic, parts.operands)) {
            claimed_count += 1;
            continue;
        }
        try unclaimed.append(allocator, line);
    }

    if (unclaimed.items.len != 0) {
        std.debug.print(
            "\nP0-14 ANTI-VACUITY: {d} instruction(s) write the stack pointer and no\n" ++
                "decoder arm claims them. Each is a silent pass in the standing gate.\n" ++
                "Either decode the spelling or add it to `spWriteIsExplicitlyExcluded`\n" ++
                "with the reason it cannot descend.\n",
            .{unclaimed.items.len},
        );
        for (unclaimed.items) |line| std.debug.print("  {s}\n", .{line});
        return error.UnclaimedStackPointerWrite;
    }

    // NON-VACUITY of the cell itself. A corpus with no SP writes in it
    // would pass this test trivially, so the corpus is required to
    // carry the spellings the four round-4 findings were about — if the
    // fixture generation ever silently stops producing them, this fails
    // rather than reporting a clean sweep over nothing.
    try std.testing.expect(claimed_count >= corpus.minimum_expected_writes);
    try std.testing.expect(corpus.saw_lea_into_stack_pointer);
    try std.testing.expect(corpus.saw_sub_into_stack_pointer);
    try std.testing.expect(corpus.saw_install_into_stack_pointer);
}

