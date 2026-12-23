//! How far AArch64 code moves the stack pointer below the stack it has touched.
//!
//! A fiber's stack ends in a guard of one page, and another fiber's stack may
//! begin right below it. The guard catches an overflow only while the stack
//! pointer is never more than a page below the lowest address touched so far:
//! the next access is then in the stack or in the guard. The probes that stack
//! checking puts into a function see to that. This analysis proves it, on the
//! machine code as `llvm-objdump -d` prints it.
//!
//! The depth of an address is how many bytes it is below the lowest touched one.
//! For each instruction the analysis bounds the depth of the stack pointer, and
//! of the values in the other registers because `mov sp, x9` takes the stack
//! pointer there, over all paths that lead to the instruction. The depth of a
//! value stays what it is when the stack pointer moves, and only gets less when
//! more of the stack is touched.
//!
//! It takes one function at a time. LLVM lets a function leave 1024 bytes
//! untouched when it calls another, so the analysis starts each function at that
//! depth and rejects a call at a greater one. A call leaves the stack pointer as
//! it was, so the analysis rejects a function that returns with another one.
//!
//! What it cannot bound is a finding too, and so are an instruction that the
//! disassembler does not know and code to which it finds no way. Machine code of
//! a new shape therefore fails the gate; it never passes unread.

const std = @import("std");
const control_flow = @import("aarch64_cfg");
const Instruction = control_flow.Instruction;

/// The guard is one page: 4 KiB on Linux, 16 KiB on macOS.
pub const guard_length = 4096;

/// `StackProbeMaxUnprobedStack` in LLVM's AArch64ISelLowering.h.
const greatest_depth_at_call = 1024;

/// What a write to the stack pointer does, and so why it is safe.
pub const Move = enum {
    /// It goes down by a bounded length, and does not get deeper than a page.
    down,
    /// It goes up, or back to an address that is not deeper than a page.
    up,
    /// It goes to the stack of another fiber: its new value and the address at
    /// which execution goes on come out of memory, and the function is left at
    /// once. It is resumed, with the stack pointer it had, at an address that it
    /// took before.
    other_stack,
};

pub const Problem = union(enum) {
    /// The stack pointer gets this deep, which is deeper than the guard is long.
    beyond_guard: i64,
    /// The stack pointer is this deep at a call or a jump to another function,
    /// which is deeper than that function expects.
    too_deep_at_call: i64,
    /// Nothing bounds how deep this instruction moves the stack pointer.
    unbounded_move,
    /// The function returns, or jumps to another one that returns for it, with
    /// another stack pointer than it was entered with, or perhaps so.
    other_stack_pointer_at_return,
    /// The analysis finds nothing that leads here, so it has not judged the code.
    unreachable_code,
    /// The disassembler does not know this instruction.
    unknown_instruction,
};

pub const Finding = struct {
    function: []const u8,
    instruction: Instruction,
    problem: Problem,

    pub fn format(finding: Finding, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}\n    {x}: {s} {s}: ", .{
            finding.function,
            finding.instruction.address,
            finding.instruction.mnemonic,
            finding.instruction.operands,
        });
        switch (finding.problem) {
            .beyond_guard => |depth| try writer.print(
                "gets {d} bytes below the last touched address, past a guard of {d}",
                .{ depth, guard_length },
            ),
            .too_deep_at_call => |depth| try writer.print(
                "leaves {d} bytes untouched for a function that expects at most {d}",
                .{ depth, greatest_depth_at_call },
            ),
            .unbounded_move => try writer.writeAll("nothing bounds how deep the stack pointer gets"),
            .other_stack_pointer_at_return => try writer.writeAll("returns with another stack pointer"),
            .unreachable_code => try writer.writeAll("nothing leads here"),
            .unknown_instruction => try writer.writeAll("the disassembler does not know this instruction"),
        }
    }
};

/// What the analysis of a listing found. The findings borrow from the listing.
pub const Report = struct {
    functions: usize = 0,
    /// The writes to the stack pointer, without those that are findings.
    moves: std.EnumArray(Move, usize) = .initFill(0),
    findings: std.ArrayList(Finding) = .empty,

    pub fn deinit(report: *Report, gpa: std.mem.Allocator) void {
        report.findings.deinit(gpa);
        report.* = undefined;
    }
};

pub const ListingError = error{
    /// The listing is not one of AArch64 code.
    NotAArch64,
    /// The listing has a line that `llvm-objdump -d` does not print for code.
    UnexpectedLine,
    NoFunctions,
};

/// Analyzes every function in a listing of `llvm-objdump -d`, with or without
/// `--no-show-raw-insn`, of an ELF or a Mach-O object. `last_line` is the line
/// that it read last, for a message about an error.
pub fn analyze(
    gpa: std.mem.Allocator,
    listing: []const u8,
    last_line: *[]const u8,
) (ListingError || std.mem.Allocator.Error)!Report {
    var report: Report = .{};
    errdefer report.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var instructions: std.ArrayList(Instruction) = .empty;
    defer instructions.deinit(gpa);

    var is_aarch64 = false;
    var function: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, listing, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        last_line.* = line;
        const next_function = functionLabel(line);
        if (next_function == null and function != null) {
            if (parseInstruction(line)) |instruction| {
                if (instructions.getLastOrNull()) |previous| {
                    if (instruction.address != previous.address + 4) return error.UnexpectedLine;
                }
                try instructions.append(gpa, instruction);
                continue;
            }
        }
        if (function) |name| {
            try analyzeFunction(gpa, &arena, name, instructions.items, &report);
            instructions.clearRetainingCapacity();
        }
        function = next_function;
        if (next_function != null) {
            if (!is_aarch64) return error.NotAArch64;
        } else if (std.mem.cut(u8, line, ":\tfile format ")) |object| {
            is_aarch64 = std.mem.endsWith(u8, object[1], "aarch64") or std.mem.endsWith(u8, object[1], "arm64");
        } else if (!std.mem.startsWith(u8, line, "Disassembly of section ")) {
            return error.UnexpectedLine;
        }
    }
    if (function) |name| try analyzeFunction(gpa, &arena, name, instructions.items, &report);
    if (report.functions == 0) return error.NoFunctions;
    return report;
}

/// The name in `0000000000000018 <name>:`.
fn functionLabel(line: []const u8) ?[]const u8 {
    const address, const rest = std.mem.cut(u8, line, " <") orelse return null;
    _ = std.fmt.parseInt(u64, address, 16) catch return null;
    return std.mem.cutSuffix(u8, rest, ">:");
}

/// Reads `      1c: 94000000     \tbl\t0x1c <name+0x1c>`, without what the
/// disassembler adds to the operands.
fn parseInstruction(line: []const u8) ?Instruction {
    const address, const rest = std.mem.cutScalar(u8, line, ':') orelse return null;
    var columns = std.mem.splitScalar(u8, rest, '\t');
    _ = columns.first(); // the encoding
    const mnemonic = columns.next() orelse return null;
    if (mnemonic.len == 0) return null;
    var operands = columns.next() orelse "";
    for ([_][]const u8{ "//", ";", "<" }) |addition| {
        if (std.mem.cut(u8, operands, addition)) |parts| operands = parts[0];
    }
    return .{
        .address = std.fmt.parseInt(u64, std.mem.trimStart(u8, address, " "), 16) catch return null,
        .mnemonic = mnemonic,
        .operands = std.mem.trimEnd(u8, operands, " "),
    };
}

// ---------------------------------------------------------------------------
// Operands
// ---------------------------------------------------------------------------

/// `x0` to `x30` by their numbers, and the stack pointer.
const Register = u5;
const frame_pointer: Register = 29;
const stack_pointer: Register = 31;
const register_count = 32;
const RegisterSet = std.StaticBitSet(register_count);

/// The registers that a called function may change.
const changed_by_call: RegisterSet = registers: {
    var registers: RegisterSet = .initEmpty();
    registers.setRangeValue(.{ .start = 0, .end = 19 }, true);
    registers.set(30);
    break :registers registers;
};

/// The register that an operand names. `w9` is a part of `x9`.
fn namedRegister(operand: []const u8) ?Register {
    if (std.mem.eql(u8, operand, "sp") or std.mem.eql(u8, operand, "wsp")) return stack_pointer;
    if (operand.len < 2 or (operand[0] != 'x' and operand[0] != 'w')) return null;
    const number = std.fmt.parseInt(Register, operand[1..], 10) catch return null;
    return if (number < stack_pointer) number else null;
}

/// The register that an operand names, unless it names only a part of it.
fn wholeRegister(operand: []const u8) ?Register {
    return if (operand[0] == 'w') null else namedRegister(operand);
}

/// The number in `#0x10`. A mask like `#0xffffffffffffffc0` is a negative one.
fn immediate(operand: []const u8) ?i64 {
    const text = std.mem.cutPrefix(u8, operand, "#") orelse return null;
    return std.fmt.parseInt(i64, text, 0) catch
        @bitCast(std.fmt.parseInt(u64, text, 0) catch return null);
}

/// Goes through the operands of an instruction. A comma inside of brackets does
/// not separate operands.
pub const OperandIterator = struct {
    text: []const u8,
    index: usize = 0,

    pub fn next(iterator: *OperandIterator) ?[]const u8 {
        if (iterator.index >= iterator.text.len) return null;
        const start = iterator.index;
        var nesting: usize = 0;
        while (iterator.index < iterator.text.len) : (iterator.index += 1) {
            switch (iterator.text[iterator.index]) {
                '(', '[', '{' => nesting += 1,
                ')', ']', '}' => nesting -|= 1,
                ',' => if (nesting == 0) {
                    defer iterator.index += 1;
                    return iterator.text[start..iterator.index];
                },
                else => {},
            }
        }
        return iterator.text[start..];
    }
};

// ---------------------------------------------------------------------------
// What an instruction does
// ---------------------------------------------------------------------------

/// What an instruction does to that which the analysis follows.
const Effect = union(enum) {
    sum: Sum,
    /// `add x9, x9, x10, lsl #2`
    sum_of_registers: Register,
    access: Access,
    /// Something else goes into this register, or into none that is followed.
    overwrite: ?Register,
    /// `cmp sp, x9`
    compare_with: Register,
    /// `adr x5, 0x1c`
    take_address: struct { target: Register, address: u64 },
    call,
    system_call,
    jump: Jump,
    /// `br x3`
    jump_to_register: ?Register,
    leave,
    /// `brk`: execution ends.
    trap,
    /// It writes the stack pointer, and `sum` and `access` do not describe how.
    unbounded_move,
    unknown_instruction,
};

/// `target` becomes `base` plus `length`.
const Sum = struct {
    target: Register,
    base: Register,
    length: Length,
};

const Length = struct {
    bytes: i64 = 0,
    /// In predicate registers, each of which is an eighth of a vector register.
    /// The processor decides how long that is: 2 to 32 bytes.
    predicates: i64 = 0,
    /// Then rounded down by up to this many bytes.
    rounding: i64 = 0,

    /// The least that it can be, in bytes.
    fn least(length: Length) i64 {
        return length.bytes + length.predicates * @as(i64, if (length.predicates < 0) 32 else 2) - length.rounding;
    }
};

/// A load or store. It moves the stack pointer up by `move_before`, accesses
/// memory, and moves it by `move_after`.
const Access = struct {
    move_before: i64 = 0,
    /// How far above the stack pointer the first byte it surely accesses is, if
    /// it accesses the stack through the stack pointer.
    touched: ?i64 = null,
    move_after: i64 = 0,
    written: RegisterSet = .initEmpty(),
    /// Whether whole registers out of memory go into `written`.
    loads: bool = false,
};

const Jump = struct {
    target: u64,
    is_conditional: bool,
    /// What the condition says about `x9` behind `cmp sp, x9`, where the jump is
    /// taken and where it is not.
    taken: Comparison = .unknown,
    not_taken: Comparison = .unknown,
};

const Comparison = enum {
    unknown,
    /// The stack pointer is not above the other register.
    not_above,
    equal,
};

fn decode(instruction: Instruction) Effect {
    const mnemonic = instruction.mnemonic;
    if (mnemonic[0] == '<' or mnemonic[0] == '.') return .unknown_instruction;

    var buffer: [16][]const u8 = undefined;
    var list: std.ArrayList([]const u8) = .initBuffer(&buffer);
    var iterator: OperandIterator = .{ .text = instruction.operands };
    while (iterator.next()) |operand| {
        const text = std.mem.trim(u8, operand, " ");
        if (text.len == 0) return .unknown_instruction;
        list.appendBounded(text) catch return .unknown_instruction;
    }
    const operands = list.items;

    if (decodeControlFlow(instruction, operands)) |effect| return effect;
    if (operands.len == 0) return .{ .overwrite = null };
    for (operands, 0..) |operand, index| {
        if (operand[0] == '[') return decodeAccess(mnemonic, operands, index);
    }
    if (std.mem.eql(u8, mnemonic, "cmp") and operands.len == 2 and std.mem.eql(u8, operands[0], "sp")) {
        if (wholeRegister(operands[1])) |other| return .{ .compare_with = other };
    }
    for ([_][]const u8{ "cmp", "cmn", "ccmp", "ccmn", "tst" }) |comparison| {
        if (std.mem.eql(u8, mnemonic, comparison)) return .{ .overwrite = null };
    }

    // An instruction without a memory operand writes at most its first operand,
    // but for `mrrs`, which reads a system register of 128 bits.
    if (std.mem.eql(u8, mnemonic, "mrrs")) return .unknown_instruction;
    const target = namedRegister(operands[0]) orelse return .{ .overwrite = null };
    if (wholeRegister(operands[0]) != null) {
        if (decodeSum(mnemonic, operands[1..])) |sum| {
            return .{ .sum = .{ .target = target, .base = sum.base, .length = sum.length } };
        }
        if (std.mem.eql(u8, mnemonic, "add") and target != stack_pointer) return .{ .sum_of_registers = target };
        if (std.mem.eql(u8, mnemonic, "adr")) {
            const address = control_flow.branchTarget(instruction.operands) orelse return .unknown_instruction;
            return .{ .take_address = .{ .target = target, .address = address } };
        }
    }
    return if (target == stack_pointer) .unbounded_move else .{ .overwrite = target };
}

/// Null when execution goes on behind the instruction and nowhere else.
fn decodeControlFlow(instruction: Instruction, operands: []const []const u8) ?Effect {
    const mnemonic = instruction.mnemonic;
    if (std.mem.eql(u8, mnemonic, "bl") or std.mem.eql(u8, mnemonic, "blr")) return .call;
    if (std.mem.eql(u8, mnemonic, "svc")) return .system_call;
    if (std.mem.eql(u8, mnemonic, "br") and operands.len == 1) return .{ .jump_to_register = wholeRegister(operands[0]) };
    if (!control_flow.isTerminator(mnemonic)) {
        // Branches with pointer authentication and those of newer processors,
        // which `control_flow` takes for ordinary instructions.
        for ([_][]const u8{ "blra", "bra", "ret", "eret", "bc.", "cb" }) |other_branch| {
            if (std.mem.startsWith(u8, mnemonic, other_branch)) return .unknown_instruction;
        }
        return null;
    }
    const is_conditional = control_flow.isConditionalBranch(mnemonic);
    if (std.mem.eql(u8, mnemonic, "ret")) return .leave;
    if (!is_conditional and !std.mem.eql(u8, mnemonic, "b")) return .trap;
    var jump: Jump = .{
        .target = control_flow.branchTarget(instruction.operands) orelse return .unknown_instruction,
        .is_conditional = is_conditional,
    };
    if (std.mem.eql(u8, mnemonic, "b.le") or std.mem.eql(u8, mnemonic, "b.ls")) jump.taken = .not_above;
    if (std.mem.eql(u8, mnemonic, "b.gt") or std.mem.eql(u8, mnemonic, "b.hi")) jump.not_taken = .not_above;
    if (std.mem.eql(u8, mnemonic, "b.eq")) jump.taken = .equal;
    if (std.mem.eql(u8, mnemonic, "b.ne")) jump.not_taken = .equal;
    return .{ .jump = jump };
}

/// Reads the operands behind the target of an instruction that computes a
/// register plus a length.
fn decodeSum(mnemonic: []const u8, operands: []const []const u8) ?struct { base: Register, length: Length } {
    if (operands.len == 0) return null;
    const base = wholeRegister(operands[0]) orelse return null;
    if (std.mem.eql(u8, mnemonic, "mov")) return .{ .base = base, .length = .{} };

    if (operands.len < 2) return null;
    const number = immediate(operands[1]) orelse return null;
    if (std.mem.eql(u8, mnemonic, "add") or std.mem.eql(u8, mnemonic, "sub")) {
        const shift = if (operands.len == 2)
            0
        else
            immediate(std.mem.cutPrefix(u8, operands[2], "lsl ") orelse return null) orelse return null;
        const bytes = number << @intCast(shift);
        return .{ .base = base, .length = .{ .bytes = if (mnemonic[0] == 'a') bytes else -bytes } };
    }
    if (std.mem.eql(u8, mnemonic, "addvl")) return .{ .base = base, .length = .{ .predicates = 8 * number } };
    if (std.mem.eql(u8, mnemonic, "addpl")) return .{ .base = base, .length = .{ .predicates = number } };
    if (std.mem.eql(u8, mnemonic, "and")) {
        // Clears the lowest bits, if it is a mask that clears no others.
        const cleared = ~number;
        if (cleared < 0 or cleared & (cleared +% 1) != 0) return null;
        return .{ .base = base, .length = .{ .rounding = cleared } };
    }
    return null;
}

fn decodeAccess(mnemonic: []const u8, operands: []const []const u8, memory_index: usize) Effect {
    // It loads eight registers and names one.
    if (std.mem.eql(u8, mnemonic, "ld64b")) return .unknown_instruction;
    const memory = operands[memory_index];
    const writes_base_before = std.mem.endsWith(u8, memory, "!");
    const writes_base_after = memory_index + 1 < operands.len;
    var address = std.mem.splitScalar(u8, std.mem.trim(u8, memory, "[]!"), ',');
    const base = wholeRegister(address.first());
    const offset: ?i64 = if (address.next()) |text|
        (if (address.next() == null) immediate(std.mem.trim(u8, text, " ")) else null)
    else
        0;

    // A store reads the registers it names. The exclusive ones, like `stlxr`, and
    // `st64bv` also write one.
    const only_reads = std.mem.startsWith(u8, mnemonic, "st") and
        std.mem.findScalar(u8, mnemonic, 'x') == null and !std.mem.startsWith(u8, mnemonic, "st64b");
    var access: Access = .{};
    var is_predicated = false;
    for (operands, 0..) |operand, index| {
        if (operand[0] == 'p' and operand.len > 1 and std.ascii.isDigit(operand[1])) is_predicated = true;
        if (only_reads or index == memory_index) continue;
        // `cpyfp [x0]!, [x1]!, x2!` updates all three.
        if (namedRegister(std.mem.trim(u8, operand, "[]!"))) |register| access.written.set(register);
    }
    if (access.written.isSet(stack_pointer)) return .unbounded_move;
    for ([_][]const u8{ "ldr", "ldur", "ldp" }) |load| {
        if (std.mem.eql(u8, mnemonic, load)) access.loads = operands[0][0] == 'x';
    }

    if (base != stack_pointer) {
        if (base) |register| {
            if (writes_base_before or writes_base_after) access.written.set(register);
        }
        return .{ .access = access };
    }
    if (writes_base_before) access.move_before = offset orelse return .unbounded_move;
    if (writes_base_after) access.move_after = immediate(operands[memory_index + 1]) orelse return .unbounded_move;
    // A prefetch does not fault, and with a predicate an access may not happen.
    const surely_accesses = (std.mem.startsWith(u8, mnemonic, "ld") or std.mem.startsWith(u8, mnemonic, "st")) and !is_predicated;
    if (surely_accesses) access.touched = if (writes_base_before) 0 else offset;
    return .{ .access = access };
}

// ---------------------------------------------------------------------------
// What holds at an instruction
// ---------------------------------------------------------------------------

/// What is known about the value in a register.
const Value = struct {
    /// How deep it is, at most.
    depth: i64 = unknown_depth,
    place: ?Place = null,
    source: Source = .other,

    const unknown_depth = std.math.maxInt(i64);

    /// Where it comes from, as far as that tells where a jump to it leads.
    const Source = enum {
        other,
        /// It was loaded, like a function pointer or a saved stack pointer.
        memory,
        /// It is the sum of two registers, like an address by a jump table.
        sum,
    };

    fn plus(value: Value, length: Length) Value {
        return .{
            .depth = if (value.depth == unknown_depth) unknown_depth else value.depth -| length.least(),
            .place = if (value.place) |place| place.plus(length) else null,
        };
    }
};

/// An address by its distance from one that the stack pointer had.
const Place = struct {
    /// Tells these addresses apart. 0 is the one with which the function was
    /// entered. The others belong to the instructions that move the stack
    /// pointer by an unknown length, and to the blocks to which paths with
    /// different stack pointers lead.
    origin: usize,
    bytes: i64 = 0,
    predicates: i64 = 0,

    fn plus(place: Place, length: Length) ?Place {
        if (length.rounding != 0) return null;
        return .{
            .origin = place.origin,
            .bytes = place.bytes +| length.bytes,
            .predicates = place.predicates +| length.predicates,
        };
    }
};

/// What holds at an instruction, whichever path leads there.
const State = struct {
    values: [register_count]Value,

    const at_function_entry: State = state: {
        var state: State = .{ .values = @splat(.{}) };
        state.values[stack_pointer] = .{ .depth = greatest_depth_at_call, .place = .{ .origin = 0 } };
        break :state state;
    };

    fn hasEntryStackPointer(state: State) bool {
        return std.meta.eql(state.values[stack_pointer].place, .{ .origin = 0 });
    }

    fn overwrite(state: *State, registers: RegisterSet, value: Value) void {
        var iterator = registers.iterator(.{});
        while (iterator.next()) |register| state.values[register] = value;
    }

    /// Takes in what a comparison of the stack pointer with `register` showed.
    /// An address that is not below the stack pointer is not deeper either.
    fn learn(state: *State, comparison: Comparison, register: Register) void {
        if (comparison == .unknown) return;
        const compared = &state.values[register];
        const pointer = &state.values[stack_pointer];
        compared.depth = @min(compared.depth, pointer.depth);
        if (comparison != .equal) return;
        pointer.depth = compared.depth;
        if (compared.place) |place| pointer.place = place;
    }
};

/// How often what holds at the start of a block may change before the analysis
/// gives up on the registers that still get deeper, as they would in a loop that
/// computes a new address each time.
const patience = 8;

const Function = struct {
    gpa: std.mem.Allocator,
    /// For what is only needed until the function is analyzed.
    arena: std.mem.Allocator,
    name: []const u8,
    graph: control_flow.ControlFlowGraph,
    effects: []const Effect,
    /// What holds at the start of each block, once something leads to it.
    starts: []?State,
    changes: []usize,
    /// The blocks whose start changed since they were followed.
    pending: std.ArrayList(usize) = .empty,
    /// What holds at each jump by a table, by the block of the jump.
    table_jumps: std.AutoArrayHashMapUnmanaged(usize, State) = .empty,

    /// Finds out what holds at the start of each block.
    fn solve(function: *Function) !void {
        var has_predecessor: std.DynamicBitSetUnmanaged = try .initEmpty(function.arena, function.starts.len);
        has_predecessor.set(0); // The function starts there.
        for (function.graph.successors) |successors| has_predecessor.setUnion(successors);

        try function.enter(0, .at_function_entry);
        while (function.pending.items.len != 0) {
            while (function.pending.pop()) |block| try function.follow(block, null);
            // The listing does not show where a jump table leads. The blocks that
            // nothing else leads to must be among its targets, and others with
            // the same stack pointer may be. Those with another one are not: a
            // block has several stack pointers only in a loop of probes, and in a
            // function that allocates memory of a length that it computes, which
            // Zig cannot express.
            for (function.table_jumps.values()) |state| {
                for (function.starts, 0..) |start, block| {
                    const leads_there = !has_predecessor.isSet(block) or (start != null and
                        std.meta.eql(start.?.values[stack_pointer].place, state.values[stack_pointer].place));
                    if (leads_there) try function.enter(block, state);
                }
            }
            if (function.pending.items.len != 0) continue;
            // What is left are loops into which only a table leads.
            const unreached = for (function.starts, 0..) |start, block| {
                if (start == null) break block;
            } else return;
            for (function.table_jumps.values()) |state| try function.enter(unreached, state);
        }
    }

    /// Records that `state` can hold at the start of `block`.
    fn enter(function: *Function, block: usize, state: State) !void {
        if (function.starts[block]) |*start| {
            const before = start.*;
            for (&start.values, state.values, 0..) |*value, other, register| {
                if (other.depth > value.depth) {
                    const gives_up = register != stack_pointer and function.changes[block] == patience;
                    value.depth = if (gives_up) Value.unknown_depth else other.depth;
                }
                if (!std.meta.eql(value.place, other.place)) value.place = null;
                if (value.source != other.source) value.source = .other;
            }
            const place = &start.values[stack_pointer].place;
            if (place.* == null) place.* = .{ .origin = 1 + function.effects.len + block };
            if (std.meta.eql(before, start.*)) return;
            function.changes[block] = @min(function.changes[block] + 1, patience);
        } else {
            function.starts[block] = state;
        }
        try function.pending.append(function.arena, block);
    }

    /// Goes on at the instruction at `address`, or in another function.
    fn goTo(function: *Function, address: u64, from: usize, state: State, report: ?*Report) !void {
        // A jump that the linker completes is one to itself until then.
        const is_elsewhere = address == function.graph.instructions[from].address;
        const block = function.graph.blockIndexOfAddress(address);
        if (is_elsewhere or block == null) return function.checkReturn(from, state, report);
        try function.enter(block.?, state);
    }

    fn checkCall(function: *Function, index: usize, state: State, report: ?*Report) !void {
        const depth = state.values[stack_pointer].depth;
        if (depth > greatest_depth_at_call) try function.find(index, .{ .too_deep_at_call = depth }, report);
    }

    fn checkReturn(function: *Function, index: usize, state: State, report: ?*Report) !void {
        if (!state.hasEntryStackPointer()) try function.find(index, .other_stack_pointer_at_return, report);
    }

    fn find(function: *Function, index: usize, problem: Problem, report: ?*Report) !void {
        const findings = &(report orelse return).findings;
        try findings.append(function.gpa, .{
            .function = function.name,
            .instruction = function.graph.instructions[index],
            .problem = problem,
        });
    }

    /// The instruction at `index` writes `value` to the stack pointer. Behind a
    /// finding the analysis goes on as if all was well, so that it reports each
    /// problem once.
    fn moveStackPointer(function: *Function, index: usize, state: *State, value: Value, report: ?*Report) !void {
        const depth_before = state.values[stack_pointer].depth;
        state.values[stack_pointer] = .{
            .depth = value.depth,
            .place = value.place orelse .{ .origin = 1 + index },
        };
        if (value.depth > guard_length) {
            state.values[stack_pointer].depth = 0;
            const problem: Problem = if (value.depth == Value.unknown_depth) .unbounded_move else .{ .beyond_guard = value.depth };
            return function.find(index, problem, report);
        }
        const counts = &(report orelse return).moves;
        counts.getPtr(if (value.depth > depth_before) .down else .up).* += 1;
    }

    /// Whether the instruction behind `index` jumps to an address out of memory.
    fn leavesBehind(function: *Function, index: usize, state: State) bool {
        if (index + 1 == function.effects.len) return false;
        return switch (function.effects[index + 1]) {
            .jump_to_register => |target| if (target) |register| state.values[register].source == .memory else false,
            else => false,
        };
    }

    /// Follows a block from its start to where it leads. A `report` gets what
    /// is found on the way.
    fn follow(function: *Function, block: usize, report: ?*Report) !void {
        const instructions = function.graph.instructions;
        const end = function.firstInstruction(block + 1);
        var state = function.starts[block].?;
        const values = &state.values;
        var compared: ?Register = null;
        // Where the function goes on after a switch to another stack: the
        // address it took last, and the frame pointer that goes with it.
        var resumption: ?struct { address: u64, frame_pointer: Value } = null;

        for (function.firstInstruction(block)..end) |index| {
            const effect = function.effects[index];
            const compared_before = compared;
            // Only a load or store that changes neither of the two may come
            // between a comparison and the jump that depends on it.
            const keeps_comparison = compared != null and effect == .access and effect.access.move_before == 0 and
                effect.access.move_after == 0 and !effect.access.written.isSet(compared.?);
            if (!keeps_comparison) compared = null;
            switch (effect) {
                .sum => |sum| {
                    const base = values[sum.base];
                    if (sum.target != stack_pointer) {
                        values[sum.target] = base.plus(sum.length);
                    } else if (base.source == .memory and function.leavesBehind(index, state)) {
                        if (report) |found| found.moves.getPtr(.other_stack).* += 1;
                        const resumed = resumption orelse return;
                        for (values[0..stack_pointer]) |*value| value.* = .{};
                        values[frame_pointer] = resumed.frame_pointer;
                        return function.goTo(resumed.address, index, state, report);
                    } else {
                        resumption = null;
                        try function.moveStackPointer(index, &state, base.plus(sum.length), report);
                    }
                },
                .access => |access| {
                    if (access.move_before != 0) {
                        resumption = null;
                        try function.moveStackPointer(index, &state, values[stack_pointer].plus(.{ .bytes = access.move_before }), report);
                    }
                    if (access.touched) |touched| {
                        const depth = values[stack_pointer].plus(.{ .bytes = touched }).depth;
                        if (depth > guard_length) try function.find(index, .{ .beyond_guard = depth }, report);
                        values[stack_pointer].depth = @min(values[stack_pointer].depth, touched);
                    }
                    state.overwrite(access.written, .{ .source = if (access.loads) .memory else .other });
                    if (access.move_after != 0) {
                        resumption = null;
                        try function.moveStackPointer(index, &state, values[stack_pointer].plus(.{ .bytes = access.move_after }), report);
                    }
                },
                .sum_of_registers => |target| values[target] = .{ .source = .sum },
                .overwrite => |target| if (target) |register| {
                    values[register] = .{};
                },
                .compare_with => |register| compared = register,
                .take_address => |taken| {
                    values[taken.target] = .{};
                    resumption = .{ .address = taken.address, .frame_pointer = values[frame_pointer] };
                },
                .call => {
                    try function.checkCall(index, state, report);
                    values[stack_pointer].depth = @min(values[stack_pointer].depth, greatest_depth_at_call);
                    state.overwrite(changed_by_call, .{});
                },
                .system_call => state.overwrite(changed_by_call, .{}),
                .jump => |jump| {
                    var taken = state;
                    if (compared_before) |register| taken.learn(jump.taken, register);
                    try function.goTo(jump.target, index, taken, report);
                    if (!jump.is_conditional) return;
                    if (compared_before) |register| state.learn(jump.not_taken, register);
                },
                .jump_to_register => |target| {
                    // Without a frame it goes on in another function, which
                    // returns for this one. That is not the sum of two registers.
                    const is_sum = if (target) |register| values[register].source == .sum else false;
                    if (state.hasEntryStackPointer() and !is_sum) return;
                    return function.table_jumps.put(function.arena, block, state);
                },
                .leave => return function.checkReturn(index, state, report),
                .trap => return,
                .unbounded_move => {
                    resumption = null;
                    try function.moveStackPointer(index, &state, .{}, report);
                },
                .unknown_instruction => try function.find(index, .unknown_instruction, report),
            }
        }
        // Behind the last instruction is another function.
        if (end == instructions.len) return function.checkCall(end - 1, state, report);
        try function.goTo(instructions[end].address, end - 1, state, report);
    }

    /// The index of the first instruction of a block, or behind the last block.
    fn firstInstruction(function: Function, block: usize) usize {
        if (block == function.graph.block_leaders.len) return function.graph.instructions.len;
        return (function.graph.block_leaders[block] - function.graph.instructions[0].address) / 4;
    }
};

fn analyzeFunction(
    gpa: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    name: []const u8,
    instructions: []const Instruction,
    report: *Report,
) std.mem.Allocator.Error!void {
    if (instructions.len == 0) return;
    defer _ = arena.reset(.retain_capacity);
    const allocator = arena.allocator();

    const effects = try allocator.alloc(Effect, instructions.len);
    for (effects, instructions) |*effect, instruction| effect.* = decode(instruction);
    const graph = control_flow.buildControlFlowGraph(allocator, instructions) catch |build_error| switch (build_error) {
        error.EmptyFunction => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const block_count = graph.block_leaders.len;
    var function: Function = .{
        .gpa = gpa,
        .arena = allocator,
        .name = name,
        .graph = graph,
        .effects = effects,
        .starts = try allocator.alloc(?State, block_count),
        .changes = try allocator.alloc(usize, block_count),
    };
    @memset(function.starts, null);
    @memset(function.changes, 0);
    try function.solve();

    for (function.starts, 0..) |start, block| {
        if (start != null) {
            try function.follow(block, report);
            continue;
        }
        for (function.firstInstruction(block)..function.firstInstruction(block + 1)) |index| {
            const is_padding = effects[index] == .trap or std.mem.eql(u8, instructions[index].mnemonic, "nop");
            if (!is_padding) break try function.find(index, .unreachable_code, report);
        }
    }
    report.functions += 1;
}

// ---------------------------------------------------------------------------
// Tests
//
// The code is what LLVM 21 emits, unless a comment says otherwise.
// ---------------------------------------------------------------------------

/// Expects these problems in a function that has one instruction in each line of
/// `code`, the first at address 0.
fn expectProblems(expected: []const Problem, code: []const u8) !void {
    const gpa = std.testing.allocator;
    var listing: std.Io.Writer.Allocating = .init(gpa);
    defer listing.deinit();
    try listing.writer.writeAll("test.o:\tfile format elf64-littleaarch64\n0000000000000000 <function>:\n");
    var lines = std.mem.splitScalar(u8, code, '\n');
    var address: usize = 0;
    while (lines.next()) |line| : (address += 4) {
        const mnemonic, const operands = std.mem.cutScalar(u8, line, ' ') orelse .{ line, "" };
        try listing.writer.print("{x}:\t{s}\t{s}\n", .{ address, mnemonic, operands });
    }

    var last_line: []const u8 = "";
    var report = try analyze(gpa, listing.written(), &last_line);
    defer report.deinit(gpa);
    var problems: std.ArrayList(Problem) = .empty;
    defer problems.deinit(gpa);
    for (report.findings.items) |finding| try problems.append(gpa, finding.problem);
    std.testing.expectEqualDeep(expected, problems.items) catch |mismatch| {
        std.debug.print("{s}\nfound:\n", .{code});
        for (report.findings.items) |finding| std.debug.print("  {f}\n", .{finding});
        return mismatch;
    };
}

test "a frame larger than the guard needs a probe in each page" {
    // 96 KiB with probes.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x20]!
        \\mov x29, sp
        \\sub x9, sp, #0x18, lsl #12
        \\sub sp, sp, #0x1, lsl #12
        \\cmp sp, x9
        \\str xzr, [sp]
        \\b.ne 0xc
        \\bl 0x1c
        \\add sp, sp, #0x18, lsl #12
        \\ldp x29, x30, [sp], #0x20
        \\ret
    );
    // The same loop without the probe, and the frame without a loop.
    try expectProblems(&.{.{ .beyond_guard = 2 * 4096 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub x9, sp, #0x18, lsl #12
        \\sub sp, sp, #0x1, lsl #12
        \\cmp sp, x9
        \\b.ne 0x8
        \\add sp, sp, #0x18, lsl #12
        \\ldp x29, x30, [sp], #0x20
        \\ret
    );
    try expectProblems(&.{.{ .beyond_guard = 96 * 1024 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0x18, lsl #12
        \\add sp, sp, #0x18, lsl #12
        \\ldp x29, x30, [sp], #0x20
        \\ret
    );
}

test "steps that are each below a page add up" {
    // A buffer of 6000 bytes.
    try expectProblems(&.{.{ .beyond_guard = 4096 + 0x770 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0x1, lsl #12
        \\sub sp, sp, #0x770
        \\bl 0xc
    );
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0x1, lsl #12
        \\str xzr, [sp]
        \\sub sp, sp, #0x770
        \\str xzr, [sp]
        \\bl 0x14
    );
}

test "an access touches the stack only where it is" {
    // The frame pointer is stored 16 bytes below the top of the frame.
    try expectProblems(&.{},
        \\sub sp, sp, #0x400
        \\stp x29, x30, [sp, #0x3f0]
        \\bl 0x8
    );
    // Of these probes, one also moves the stack pointer, behind the access.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0x1, lsl #12
        \\str xzr, [sp], #-0x10
        \\sub sp, sp, #0xff0
        \\ldr xzr, [sp]
        \\sub sp, sp, #0x1, lsl #12
        \\brk #0x1
    );
    try expectProblems(&.{.{ .beyond_guard = 16 + 4096 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\str xzr, [sp], #-0x10
        \\sub sp, sp, #0x1, lsl #12
        \\brk #0x1
    );
    // The next 4000 bytes come on top of the 1008 below the frame pointer. A
    // zero that is stored there initializes a variable and is no probe.
    try expectProblems(&.{.{ .beyond_guard = 0x3f0 + 4000 }},
        \\sub sp, sp, #0x400
        \\stp x29, x30, [sp, #0x3f0]
        \\str xzr, [sp, #0x3f0]
        \\sub sp, sp, #0xfa0
        \\brk #0x1
    );
    // Not written by LLVM: accesses that say nothing about the stack pointer,
    // that may not fault, and that may not happen.
    for ([_][]const u8{
        "str xzr, [x9]",
        "str xzr, [sp, x9]",
        "prfm pldl1keep, [sp]",
        "st1b { z0.b }, p0, [sp]",
    }) |no_probe| {
        const code = try std.mem.concat(std.testing.allocator, u8, &.{
            "stp x29, x30, [sp, #-0x20]!\nsub sp, sp, #0x1, lsl #12\n", no_probe, "\nsub sp, sp, #0x10\nbrk #0x1",
        });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{.{ .beyond_guard = 4096 + 16 }}, code);
    }
    // Not written by LLVM: below the stack pointer.
    try expectProblems(&.{.{ .beyond_guard = 4096 + 8 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0x1, lsl #12
        \\stur x8, [sp, #-0x8]
        \\brk #0x1
    );
}

test "a function may expect that at most 1024 bytes are untouched" {
    const code =
        \\stp x29, x30, [sp, #-0x10]!
        \\sub sp, sp, #{s}
        \\{s} 0x8
        \\brk #0x1
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{ "0x400", "bl" }));
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }}, std.fmt.comptimePrint(code, .{ "0x410", "bl" }));
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }}, std.fmt.comptimePrint(code, .{ "0x410", "blr" }));
    // A function that never returns can run into the next one.
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }},
        \\stp x29, x30, [sp, #-0x10]!
        \\sub sp, sp, #0x410
    );
    // Without a store at its start, a function has these bytes on top.
    try expectProblems(&.{.{ .beyond_guard = 1024 + 4096 }},
        \\sub sp, sp, #0x1, lsl #12
        \\str xzr, [sp]
        \\add sp, sp, #0x1, lsl #12
        \\ret
    );
}

test "a function returns with the stack pointer that it was entered with" {
    // The last one is a prologue that LLVM shares between functions to save
    // space. Its callers would go on with another stack pointer.
    for ([_][]const u8{
        "stp x29, x30, [sp, #-0x10]!\nret",
        "stp x29, x30, [sp, #-0x10]!\nb 0x4",
        "stp x29, x30, [sp, #-0x10]!\ncbz x0, 0x1000\nldp x29, x30, [sp], #0x10\nret",
        "stp x29, x30, [sp, #-0x20]!\nsub x9, sp, #0xa0\nand sp, x9, #0xffffffffffffffc0\nadd sp, sp, #0xc0\nret",
        "sub sp, sp, #0x20\nstp x20, x19, [sp, #0x10]\nret",
    }) |code| try expectProblems(&.{.other_stack_pointer_at_return}, code);
    try expectProblems(&.{}, "stp x29, x30, [sp, #-0x10]!\nldp x29, x30, [sp], #0x10\nb 0x8");
}

test "a length in vectors counts with the longest vector" {
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x60]!
        \\sub sp, sp, #0x8c0
        \\addvl sp, sp, #-0x2
        \\str xzr, [sp]
        \\bl 0x10
        \\addvl sp, sp, #0x2
        \\add sp, sp, #0x8c0
        \\ldp x29, x30, [sp], #0x60
        \\ret
    );
    try expectProblems(&.{.{ .beyond_guard = 17 * 256 }},
        \\stp x29, x30, [sp, #-0x60]!
        \\addvl sp, sp, #-0x11
        \\str xzr, [sp]
        \\addvl sp, sp, #0x11
        \\ldp x29, x30, [sp], #0x60
        \\ret
    );
}

test "a probe loop ends at the address that it compares with" {
    // `debug.ElfFile.load` in the kernel for a processor with SVE.
    const prologue =
        \\stp x29, x30, [sp, #-0x60]!
        \\mov x29, sp
        \\sub x9, sp, #0xf50
        \\addvl x9, x9, #-0x1
        \\sub sp, sp, #0x1, lsl #12
        \\cmp sp, x9
        \\b.le 0x2c
        \\{s}
        \\sub sp, sp, #0x1, lsl #12
        \\cmp sp, x9
        \\{s}
        \\mov sp, x9
        \\ldr xzr, [sp]
        \\bl 0x34
        \\addvl sp, sp, #0x1
        \\add sp, sp, #0xf50
        \\ldp x29, x30, [sp], #0x60
        \\ret
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(prologue, .{ "str xzr, [sp]", "b.gt 0x1c" }));
    // Not written by LLVM: without the probe, and with a loop that may end while
    // the stack pointer is still above that address, 3920 bytes and a vector
    // below the frame pointer.
    try expectProblems(&.{.{ .beyond_guard = 2 * 4096 }}, std.fmt.comptimePrint(prologue, .{ "nop", "b.gt 0x1c" }));
    try expectProblems(&.{.{ .beyond_guard = 3920 + 256 }}, std.fmt.comptimePrint(prologue, .{ "str xzr, [sp]", "cbnz x0, 0x1c" }));
}

test "a comparison tells something only where it holds" {
    // Not written by LLVM. The address in `x9` is 24 pages down.
    const code =
        \\stp x29, x30, [sp, #-0x20]!
        \\sub x9, sp, #0x18, lsl #12
        \\{s}
        \\{s}
        \\{s} 0x18
        \\brk #0x1
        \\mov sp, x9
        \\brk #0x1
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{ "nop", "cmp sp, x9", "b.le" }));
    for ([_][]const u8{
        std.fmt.comptimePrint(code, .{ "nop", "cmp sp, x9", "b.gt" }),
        std.fmt.comptimePrint(code, .{ "nop", "cmp sp, x9", "b.ne" }),
        std.fmt.comptimePrint(code, .{ "cmp sp, x9", "cmp x0, x1", "b.le" }),
    }) |tells_nothing| try expectProblems(&.{.{ .beyond_guard = 24 * 4096 }}, tells_nothing);
    try expectProblems(&.{.unbounded_move}, std.fmt.comptimePrint(code, .{ "cmp sp, x9", "ldr x9, [x0]", "b.le" }));
}

test "a call and a system call may change the registers of the caller" {
    // Not written by LLVM.
    const code =
        \\stp x29, x30, [sp, #-0x20]!
        \\mov {s}, sp
        \\{s}
        \\mov sp, {s}
        \\brk #0x1
    ;
    for ([_][]const u8{
        std.fmt.comptimePrint(code, .{ "x9", "bl 0x8", "x9" }),
        std.fmt.comptimePrint(code, .{ "x9", "blr x8", "x9" }),
        std.fmt.comptimePrint(code, .{ "x9", "svc #0x0", "x9" }),
    }) |changed| try expectProblems(&.{.unbounded_move}, changed);
    // `x19` they have to keep.
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{ "x19", "bl 0x8", "x19" }));
}

test "a frame of unknown size needs a probe loop" {
    // `void f(unsigned long n) { for (i = 1; i < n; i++) { char b[i * 100]; g(b); } }`
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x30]!
        \\stp x20, x19, [sp, #0x20]
        \\mov x29, sp
        \\b 0x28
        \\mov sp, x0
        \\ldr xzr, [sp]
        \\bl 0x18
        \\mov sp, x21
        \\subs x19, x19, #0x1
        \\b.eq 0x50
        \\add x9, x20, #0xf
        \\mov x8, sp
        \\mov x21, sp
        \\and x9, x9, #0xfffffffffffffff0
        \\sub x0, x8, x9
        \\sub sp, sp, #0x1, lsl #12
        \\cmp sp, x0
        \\b.le 0x10
        \\str xzr, [sp]
        \\b 0x3c
        \\mov sp, x29
        \\ldp x29, x30, [sp], #0x30
        \\ret
    );
    // `char b[n]` without probes. That the frame of the function has one does
    // not help.
    try expectProblems(&.{.unbounded_move},
        \\stp x29, x30, [sp, #-0x10]!
        \\mov x29, sp
        \\str xzr, [sp]
        \\add x9, x0, #0xf
        \\mov x8, sp
        \\and x9, x9, #0xfffffffffffffff0
        \\sub x0, x8, x9
        \\mov sp, x0
        \\bl 0x20
        \\mov sp, x29
        \\ldp x29, x30, [sp], #0x10
        \\ret
    );
}

test "a frame with an alignment is larger by what the alignment may take" {
    // `crypto.aes.soft.Block.encrypt` in the kernel.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x60]!
        \\mov x29, sp
        \\sub x9, sp, #0xa0
        \\and sp, x9, #0xffffffffffffffc0
        \\str x0, [sp, #0x38]
        \\bl 0x14
        \\mov sp, x29
        \\ldp x29, x30, [sp], #0x60
        \\ret
    );
    // 64 KiB at an address that is a multiple of 64 KiB, without probes, and
    // with the frame pointer above the registers of the caller.
    try expectProblems(&.{.{ .beyond_guard = 0x1ffd0 + 0xffff }},
        \\stp x28, x27, [sp, #-0x20]!
        \\stp x29, x30, [sp, #0x10]
        \\add x29, sp, #0x10
        \\sub x9, sp, #0x1f, lsl #12
        \\sub x9, x9, #0xfd0
        \\and sp, x9, #0xffffffffffff0000
        \\bl 0x18
        \\sub sp, x29, #0x10
        \\ldp x29, x30, [sp, #0x10]
        \\ldp x28, x27, [sp], #0x20
        \\ret
    );
}

test "the frame pointer leads back only while it holds a former stack pointer" {
    // Not written by LLVM.
    for ([_][]const u8{
        "sub x29, x29, x9",
        "mov w29, w9",
        "ldr x29, [x0]",
        "ldp x9, x29, [x0]",
        "ldr x9, [x29], #0x8",
        "ldadd x9, x29, [x0]",
        "stxr w29, x9, [x0]",
        "sttxr w29, x9, [x0]",
        "st64bv x29, x0, [x9]",
        "cpyfp [x0]!, [x29]!, x2!",
    }) |write| {
        const code = try std.mem.concat(std.testing.allocator, u8, &.{
            "stp x29, x30, [sp, #-0x10]!\nmov x29, sp\n", write, "\nmov sp, x29\nbrk #0x1",
        });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{.unbounded_move}, code);
    }
}

test "a fiber switch leaves the stack as it is" {
    // `fork_fiber.contextSwitch`, in a function that has a probed frame and
    // goes on with it.
    const switch_and_return =
        \\stp x29, x30, [sp, #-0x20]!
        \\mov x29, sp
        \\sub sp, sp, #0x410
        \\str xzr, [sp]
        \\ldp x0, x2, [x1]
        \\ldr x3, [x2, #0x10]
        \\mov x4, sp
        \\stp x4, x29, [x0]
        \\adr x5, 0x34
        \\{s}
        \\str x5, [x0, #0x10]
        \\mov sp, x4
        \\{s}
        \\bl 0x34
        \\mov sp, x29
        \\ldp x29, x30, [sp], #0x20
        \\ret
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(switch_and_return, .{ "ldp x4, x29, [x2]", "br x3" }));
    // Not written by LLVM: a stack pointer that the function computed, and a
    // function that goes on with the other stack.
    try expectProblems(&.{.unbounded_move}, std.fmt.comptimePrint(switch_and_return, .{ "sub x4, x4, x9", "br x3" }));
    try expectProblems(&.{.unbounded_move}, std.fmt.comptimePrint(switch_and_return, .{ "ldr x4, [x2]", "nop" }));
    // Not written by LLVM: when the function goes on, only the stack pointer and
    // the frame pointer are what they were.
    try expectProblems(&.{.unbounded_move},
        \\stp x29, x30, [sp, #-0x20]!
        \\mov x9, sp
        \\ldp x0, x2, [x1]
        \\ldr x3, [x2, #0x10]
        \\mov x4, sp
        \\stp x4, x29, [x0]
        \\adr x5, 0x2c
        \\ldp x4, x29, [x2]
        \\str x5, [x0, #0x10]
        \\mov sp, x4
        \\br x3
        \\mov sp, x9
        \\brk #0x1
    );
}

test "a jump table leads to blocks with the stack pointer of its jump" {
    // Only the table leads to 0x20. To 0x28 also leads the branch at 0x8, on
    // whose way the stack is touched.
    const code =
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0x3e0
        \\cbz x0, 0x18
        \\adr x9, 0x20
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\str xzr, [sp]
        \\b 0x28
        \\{s}
        \\brk #0x1
        \\{s}
        \\brk #0x1
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{ "bl 0x20", "sub sp, sp, #0xc00" }));
    for ([_][]const u8{
        std.fmt.comptimePrint(code, .{ "sub sp, sp, #0xff0", "nop" }),
        std.fmt.comptimePrint(code, .{ "nop", "sub sp, sp, #0xff0" }),
    }) |too_deep| try expectProblems(&.{.{ .beyond_guard = 0x3e0 + 0xff0 }}, too_deep);

    // Which of the two tables leads to 0x24? The second finds more of the stack
    // untouched.
    try expectProblems(&.{.{ .beyond_guard = 0x3e0 + 0xff0 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\cbz x0, 0x14
        \\adr x9, 0x24
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\sub sp, sp, #0x3e0
        \\adr x9, 0x24
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\sub sp, sp, #0xff0
        \\brk #0x1
    );

    // In the probe loop the stack pointer is another one, so the table does not
    // lead there with the 992 bytes that are untouched at its jump.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub x9, sp, #0x18, lsl #12
        \\sub sp, sp, #0x1, lsl #12
        \\cmp sp, x9
        \\str xzr, [sp]
        \\b.ne 0x8
        \\sub sp, sp, #0x3e0
        \\adr x9, 0x28
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\brk #0x1
    );
    // To 0x10 the function goes without its frame, from a block to which only the
    // table leads.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-0x20]!
        \\adr x9, 0x14
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\ret
        \\ldp x29, x30, [sp], #0x20
        \\b 0x10
    );
    // A function without a frame.
    try expectProblems(&.{},
        \\adr x9, 0x10
        \\ldrb w10, [x8, x0]
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\ret
    );
    // Only the table leads to the loop at 0x10 and to 0x20. The state machine of
    // a labeled `switch` loads whole addresses.
    try expectProblems(&.{.{ .beyond_guard = 0x3e0 + 0xff0 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0x3e0
        \\ldr x14, [x9, x10, lsl #3]
        \\br x14
        \\subs x1, x1, #0x1
        \\b.ne 0x10
        \\ldr x14, [x9, x11, lsl #3]
        \\br x14
        \\sub sp, sp, #0xff0
        \\brk #0x1
    );
}

test "a jump table may lead to any instruction" {
    // The table leads to 0x10, which comes behind other code.
    try expectProblems(&.{.{ .beyond_guard = 1024 + 64 * 1024 }},
        \\adr x9, 0x10
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\add sp, sp, #0x10, lsl #12
        \\sub sp, sp, #0x10, lsl #12
        \\str xzr, [sp]
        \\cbnz x0, 0xc
        \\brk #0x1
    );
}

test "a second jump table does not hide where the first may lead" {
    // The first table leads to 0x1c and the second to 0x38.
    try expectProblems(&.{.{ .beyond_guard = 64 * 1024 }},
        \\stp x29, x30, [sp, #-0x10]!
        \\mov x29, sp
        \\cbnz x1, 0x38
        \\adr x9, 0x1c
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\add sp, sp, #0x10, lsl #12
        \\sub sp, sp, #0x10, lsl #12
        \\str xzr, [sp]
        \\cbnz x0, 0x18
        \\add sp, sp, #0x10, lsl #12
        \\adr x9, 0x38
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\ldp x29, x30, [sp], #0x10
        \\ret
    );
}

test "a jump table leads to a case that another case falls into" {
    // The table leads to 0x10 and to 0x14, where the buffer is untouched.
    try expectProblems(&.{.{ .too_deep_at_call = 0xbc0 }},
        \\stp x29, x30, [sp, #-0x20]!
        \\sub sp, sp, #0xbc0
        \\ldr x9, [x8, x0, lsl #3]
        \\br x9
        \\strb w10, [sp, #0x8]
        \\add x0, sp, #0x8
        \\bl 0x18
        \\brk #0x1
    );
}

test "every write to the stack pointer is judged" {
    // Not written by LLVM, all of them.
    for ([_][]const u8{
        "add sp, x9, x10",
        "sub sp, sp, x9",
        "sub sp, sp, w9, uxtw #4",
        "and sp, x9, #0xff",
        "orr sp, x9, #0xff",
        "eor sp, sp, #0xff",
        "mov sp, #0x10000",
        "add wsp, w9, #0x10",
        "irg sp, sp",
        "subg sp, sp, #0x10, #0x1",
        "ld1 { v0.16b }, [sp], x9",
        "ldr x0, [sp, x9]!",
    }) |write| {
        const code = try std.mem.concat(std.testing.allocator, u8, &.{
            "stp x29, x30, [sp, #-0x10]!\nmov x9, sp\nsub x9, x9, x11\n", write, "\nbrk #0x1",
        });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{.unbounded_move}, code);
    }
}

test "code to which nothing leads is a finding, unless it is padding" {
    // `debug.Dwarf.Unwind.deinit`, cut short: its last call through a pointer,
    // which is a jump, and an alignment in front of a loop.
    const code =
        \\stp x29, x30, [sp, #-0x50]!
        \\cbz x0, 0x18
        \\ldr x5, [x8, #0x18]
        \\ldp x29, x30, [sp], #0x50
        \\br x5
        \\{s}
        \\subs x25, x25, #0x1
        \\b.ne 0x18
        \\ldp x29, x30, [sp], #0x50
        \\ret
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{"nop"}));
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{"brk #0x1"}));
    try expectProblems(&.{.unreachable_code}, std.fmt.comptimePrint(code, .{"mov x0, x1"}));
}

test "an instruction that is not known is a finding" {
    for ([_][]const u8{ "<unknown>", ".word 0x0", "retaa", "blraa x8, x9", "cbgt x0, x1, 0x0", "mrrs x0, x1, TTBR0_EL1", "ld64b x0, [x8]" }) |unknown| {
        try expectProblems(&.{.unknown_instruction}, unknown);
    }
}

/// `crypto.Certificate.Bundle.addCertsFromSlice`, cut short, as `llvm-objdump
/// -d` prints it for ELF and, with `--no-show-raw-insn`, for Mach-O.
const elf_listing =
    "kernel.o:\tfile format elf64-littleaarch64\n" ++
    "\n" ++
    "Disassembly of section .text:\n" ++
    "\n" ++
    "0000000000000000 <mem.eql(u8,null)>:\n" ++
    "       0: d65f03c0     \tret\n" ++
    "\n" ++
    "0000000000000004 <crypto.addCertsFromSlice>:\n" ++
    "       4: a9ba7bfd     \tstp\tx29, x30, [sp, #-0x60]!\n" ++
    "       8: d14007ff     \tsub\tsp, sp, #0x1, lsl #12   // =0x1000\n" ++
    "       c: d10683ff     \tsub\tsp, sp, #0x1a0\n" ++
    "      10: 97fffffc     \tbl\t0x0 <mem.eql(u8,null)>\n" ++
    "      14: 54000068     \tb.hi\t0x10 <crypto.addCertsFromSlice+0xc>\n" ++
    "\n" ++
    "Disassembly of section .text.unlikely.:\n" ++
    "\n" ++
    "0000000000000000 <debug.panic>:\n" ++
    "       0: d4207d00     \tbrk\t#0x3e8\n";
const macho_listing =
    "kernel.o:\tfile format mach-o arm64\n" ++
    "\n" ++
    "Disassembly of section __TEXT,__text:\n" ++
    "\n" ++
    "0000000000000000 <ltmp0>:\n" ++
    "       0:      \tret\n" ++
    "\n" ++
    "0000000000000004 <_crypto.addCertsFromSlice>:\n" ++
    "       4:      \tstp\tx29, x30, [sp, #-0x60]!\n" ++
    "       8:      \tsub\tsp, sp, #0x1, lsl #12   ; =0x1000\n" ++
    "       c:      \tsub\tsp, sp, #0x1a0\n" ++
    "      10:      \tbl\t0x0 <ltmp0>\n" ++
    "      14:      \tb.hi\t0x10 <_crypto.addCertsFromSlice+0xc>\n";

test "listings of ELF and Mach-O objects are read" {
    const gpa = std.testing.allocator;
    var last_line: []const u8 = "";
    var elf = try analyze(gpa, elf_listing, &last_line);
    defer elf.deinit(gpa);
    try std.testing.expectEqual(3, elf.functions);
    try std.testing.expectEqual(1, elf.findings.items.len);
    try std.testing.expectFmt(
        "crypto.addCertsFromSlice\n    c: sub sp, sp, #0x1a0: gets 4512 bytes below the last touched address, past a guard of 4096",
        "{f}",
        .{elf.findings.items[0]},
    );

    var macho = try analyze(gpa, macho_listing, &last_line);
    defer macho.deinit(gpa);
    try std.testing.expectEqual(2, macho.functions);
    try std.testing.expectEqual(1, macho.findings.items.len);
    try std.testing.expectEqualStrings("_crypto.addCertsFromSlice", macho.findings.items[0].function);
    try std.testing.expectEqual(Problem{ .beyond_guard = 4096 + 0x1a0 }, macho.findings.items[0].problem);
}

test "a listing that is not one of AArch64 functions is an error" {
    const header = "kernel.o:\tfile format elf64-littleaarch64\n";
    const function = "0000000000000000 <function>:\n";
    const instruction = "       0:      \tret\n";
    const Case = struct { ListingError, []const u8, []const u8 };
    for ([_]Case{
        .{ error.NoFunctions, "", "" },
        .{ error.NoFunctions, header ++ "\nDisassembly of section .text:\n", "Disassembly of section .text:" },
        .{ error.NoFunctions, header ++ function, "0000000000000000 <function>:" },
        .{ error.NotAArch64, function ++ instruction, "0000000000000000 <function>:" },
        .{ error.NotAArch64, "kernel.o:\tfile format elf64-x86-64\n" ++ function ++ instruction, "0000000000000000 <function>:" },
        .{ error.UnexpectedLine, "error: 'kernel.o': No such file\n" ++ header, "error: 'kernel.o': No such file" },
        .{ error.UnexpectedLine, header ++ function ++ instruction ++ "\t\t...\n", "\t\t..." },
        // The instruction at 4 is missing.
        .{ error.UnexpectedLine, header ++ function ++ instruction ++ "       8:      \tret\n", "       8:      \tret" },
    }) |case| {
        const failure, const listing, const line = case;
        var last_line: []const u8 = "";
        try std.testing.expectError(failure, analyze(std.testing.allocator, listing, &last_line));
        try std.testing.expectEqualStrings(line, last_line);
    }
}
