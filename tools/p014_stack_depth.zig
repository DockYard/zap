//! How far AArch64 code moves the stack pointer below the stack it has touched.
//!
//! A fiber's stack ends in a guard of one page, and another fiber's stack may
//! begin right below it. The guard catches an overflow only while the stack
//! pointer is never more than a page below the lowest address touched so far:
//! the next access is then in the stack or in the guard. The probes that stack
//! checking puts into a function see to that. This analysis proves it.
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
//! It reads the assembly that LLVM prints when it is asked for that instead of an
//! object. The instructions are the same, and the assembly also says what an
//! object does not: where a jump by a table can lead. LLVM reads inline assembly
//! itself and prints it like its own, whatever it looked like in the source.
//!
//! What the analysis cannot bound is a finding too, and so are an instruction and
//! a jump that it does not understand, and code to which it finds no way. Code of
//! a new shape therefore fails the gate; it never passes unread.

const std = @import("std");
const control_flow = @import("aarch64_cfg");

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
    /// which execution goes on come out of memory, the old value was stored, and
    /// the function is left at once. It is resumed, with the stack pointer that
    /// it stored, at a label whose address it took.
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
    /// Nothing says where this instruction leads.
    unknown_target,
    /// The analysis finds nothing that leads here, so it has not judged the code.
    unreachable_code,
    /// The analysis does not know this instruction.
    unknown_instruction,
};

pub const Finding = struct {
    function: []const u8,
    /// Which instruction of the function it is.
    index: usize,
    instruction: Instruction,
    problem: Problem,

    pub fn format(finding: Finding, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}\n    instruction {d}, {s} {s}: ", .{
            finding.function,
            finding.index,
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
            .unknown_target => try writer.writeAll("nothing says where this leads"),
            .unreachable_code => try writer.writeAll("nothing leads here"),
            .unknown_instruction => try writer.writeAll("the analysis does not know this"),
        }
    }
};

/// What the analysis of an assembly found. The findings borrow from it.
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

/// Analyzes every function in an assembly that LLVM printed for Linux or macOS.
/// `last_line` is the line that it read last, for a message about an error.
pub fn analyze(
    gpa: std.mem.Allocator,
    text: []const u8,
    last_line: *[]const u8,
) (AssemblyError || std.mem.Allocator.Error)!Report {
    var assembly_arena: std.heap.ArenaAllocator = .init(gpa);
    defer assembly_arena.deinit();
    const assembly = try Assembly.read(assembly_arena.allocator(), text, last_line);

    var report: Report = .{};
    errdefer report.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..assembly.functions.items.len) |number| {
        try analyzeFunction(gpa, arena.allocator(), &assembly, number, &report);
        _ = arena.reset(.retain_capacity);
    }
    return report;
}

// ---------------------------------------------------------------------------
// The assembly
// ---------------------------------------------------------------------------

pub const AssemblyError = error{
    CodeOutsideOfFunction,
    /// A line in a function that is neither a label, nor a directive, nor an
    /// instruction, or an end or a start of a function that does not fit.
    UnexpectedLine,
    NoFunctions,
};

pub const Instruction = struct {
    mnemonic: []const u8,
    operands: []const u8,
};

/// What a line says, without its comment.
const Line = union(enum) {
    nothing,
    label: []const u8,
    /// `alias = symbol`
    alias: struct { []const u8, []const u8 },
    directive: Instruction,
    instruction: Instruction,
    other,

    fn parse(line: []const u8) Line {
        const text = std.mem.trimEnd(u8, withoutComment(line), " \t");
        const statement = std.mem.trimStart(u8, text, " \t");
        if (statement.len == 0) return .nothing;
        if (statement.len == text.len) {
            if (std.mem.cutSuffix(u8, text, ":")) |name| if (isName(name)) return .{ .label = name };
            const names = std.mem.cut(u8, text, " = ") orelse return .other;
            return if (isName(names[0])) .{ .alias = names } else .other;
        }
        const end = std.mem.findAny(u8, statement, " \t") orelse statement.len;
        const instruction: Instruction = .{
            .mnemonic = statement[0..end],
            .operands = std.mem.trimStart(u8, statement[end..], " \t"),
        };
        return if (statement[0] == '.') .{ .directive = instruction } else .{ .instruction = instruction };
    }

    /// A comment begins with `//` for Linux and with `;` for macOS.
    fn withoutComment(line: []const u8) []const u8 {
        if (std.mem.findAny(u8, line, "/;") == null) return line;
        var is_quoted = false;
        for (line, 0..) |character, index| switch (character) {
            '"' => if (!is_quoted or line[index - 1] != '\\') {
                is_quoted = !is_quoted;
            },
            ';' => if (!is_quoted) return line[0..index],
            '/' => if (!is_quoted and std.mem.startsWith(u8, line[index..], "//")) return line[0..index],
            else => {},
        };
        return line;
    }
};

/// How long the name or the number at the start of a text is.
fn nameLength(text: []const u8) usize {
    if (text.len != 0 and text[0] == '"') {
        var end: usize = 1;
        while (end < text.len and (text[end] != '"' or text[end - 1] == '\\')) end += 1;
        return if (end == text.len) 0 else end + 1;
    }
    for (text, 0..) |character, index| switch (character) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '$' => {},
        else => return index,
    };
    return text.len;
}

fn isName(text: []const u8) bool {
    return text.len != 0 and nameLength(text) == text.len and !std.ascii.isDigit(text[0]);
}

/// Goes through the names in a text, like `.LBB1_2` and `.LBB1_1` in
/// `(.LBB1_2-.LBB1_1)>>2`.
const NameIterator = struct {
    text: []const u8,

    fn next(iterator: *NameIterator) ?[]const u8 {
        while (iterator.text.len != 0) {
            const length = nameLength(iterator.text);
            const name = iterator.text[0..length];
            iterator.text = iterator.text[@max(length, 1)..];
            if (isName(name)) return name;
        }
        return null;
    }
};

const Assembly = struct {
    text: []const u8,
    functions: std.ArrayList(Body) = .empty,
    labels: std.StringHashMapUnmanaged(Label) = .empty,

    const Body = struct {
        name: []const u8,
        instructions: std.ArrayList(Instruction) = .empty,
    };

    const Label = union(enum) {
        /// It is in a function, in front of this instruction or at the end.
        code: struct { function: usize, index: usize },
        /// It is elsewhere, and what it names begins here in the text.
        data: usize,
        alias: []const u8,
    };

    /// The directives that stand between `.cfi_startproc` and `.cfi_endproc` and
    /// put nothing in the way of the instructions but perhaps `nop`.
    fn isHarmless(directive: []const u8) bool {
        for ([_][]const u8{ ".loc", ".file", ".size", ".p2align", ".tlsdesccall", ".loh" }) |harmless| {
            if (std.mem.eql(u8, directive, harmless)) return true;
        }
        return std.mem.startsWith(u8, directive, ".cfi_");
    }

    fn read(arena: std.mem.Allocator, text: []const u8, last_line: *[]const u8) !Assembly {
        var assembly: Assembly = .{ .text = text };
        var name: []const u8 = "";
        var body: ?*Body = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            last_line.* = line;
            switch (Line.parse(line)) {
                .nothing => {},
                .label => |label| if (body) |current| {
                    const index = current.instructions.items.len;
                    try assembly.labels.put(arena, label, .{ .code = .{ .function = assembly.functions.items.len - 1, .index = index } });
                } else {
                    try assembly.labels.put(arena, label, .{ .data = lines.index orelse text.len });
                    if (std.mem.find(u8, label, "func_begin") == null) name = label;
                },
                .alias => |alias| {
                    if (body != null) return error.UnexpectedLine;
                    if (isName(alias[1])) try assembly.labels.put(arena, alias[0], .{ .alias = alias[1] });
                },
                .directive => |directive| if (std.mem.eql(u8, directive.mnemonic, ".cfi_startproc")) {
                    if (body != null) return error.UnexpectedLine;
                    body = try assembly.functions.addOne(arena);
                    body.?.* = .{ .name = name };
                } else if (std.mem.eql(u8, directive.mnemonic, ".cfi_endproc")) {
                    body = null;
                } else if (body) |current| {
                    // Like `.inst` and `.word`, which no decoder has read.
                    if (!isHarmless(directive.mnemonic)) try current.instructions.append(arena, directive);
                },
                .instruction => |instruction| {
                    const current = body orelse return error.CodeOutsideOfFunction;
                    try current.instructions.append(arena, instruction);
                },
                .other => if (body != null) return error.UnexpectedLine,
            }
        }
        if (body != null) return error.UnexpectedLine;
        if (assembly.functions.items.len == 0) return error.NoFunctions;
        return assembly;
    }

    /// What a name stands for, or null if it is not defined here.
    fn find(assembly: *const Assembly, name: []const u8) ?Label {
        const label = assembly.labels.get(name) orelse return null;
        return if (label == .alias) assembly.find(label.alias) else label;
    }
};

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

/// The registers in which Linux and macOS return the results of a system call.
/// They keep the others.
const changed_by_system_call: RegisterSet = registers: {
    var registers: RegisterSet = .initEmpty();
    registers.setRangeValue(.{ .start = 0, .end = 2 }, true);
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

/// The number in `#16` or `#0x10`. A mask like `#0xffffffffffffffc0` is a
/// negative one.
fn immediate(operand: []const u8) ?i64 {
    const text = std.mem.cutPrefix(u8, operand, "#") orelse return null;
    return std.fmt.parseInt(i64, text, 0) catch
        @bitCast(std.fmt.parseInt(u64, text, 0) catch return null);
}

/// Reads the operands of an instruction, or null if there are too many. A comma
/// inside of brackets or quotes does not separate them.
fn splitOperands(text: []const u8, buffer: *[16][]const u8) ?[]const []const u8 {
    var operands: std.ArrayList([]const u8) = .initBuffer(buffer);
    var rest = text;
    while (rest.len != 0) {
        var end: usize = 0;
        var nesting: usize = 0;
        while (end < rest.len and (nesting != 0 or rest[end] != ',')) {
            switch (rest[end]) {
                '[', '{' => nesting += 1,
                ']', '}' => nesting -|= 1,
                else => {},
            }
            end += if (rest[end] == '"') @max(nameLength(rest[end..]), 1) else 1;
        }
        operands.appendBounded(std.mem.trim(u8, rest[0..end], " ")) catch return null;
        rest = rest[@min(end + 1, rest.len)..];
    }
    return operands.items;
}

// ---------------------------------------------------------------------------
// What an instruction does
// ---------------------------------------------------------------------------

/// What an instruction does to that which the analysis follows.
const Effect = union(enum) {
    sum: Sum,
    access: Access,
    computation: Computation,
    /// `cmp sp, x9`
    compare_with: Register,
    /// `adr x5, .Ltmp1`
    take_address: struct { target: Register, label: usize },
    call,
    system_call,
    jump: Jump,
    /// `br x3`
    jump_to_register: Register,
    leave,
    /// `brk`: execution ends.
    trap,
    /// It writes the stack pointer, and `sum` and `access` do not describe how.
    unbounded_move,
    unknown_target,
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
    /// The registers of which the address is made.
    address: RegisterSet = .initEmpty(),
    stored: RegisterSet = .initEmpty(),
    written: RegisterSet = .initEmpty(),
    /// Whether whole registers out of memory go into `written`.
    loads: bool = false,
    /// The base of the address, if it moves and is not the stack pointer.
    moved: ?Register = null,
};

/// Something that is made of other registers goes into this register, or into
/// none that is followed.
const Computation = struct {
    target: ?Register = null,
    operands: RegisterSet = .initEmpty(),
    /// What the names in the operands say about it.
    named: Value.Source = .other,
};

const Jump = struct {
    /// The instruction it leads to, or null for another function.
    target: ?usize,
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

fn startsWithAny(text: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| if (std.mem.startsWith(u8, text, prefix)) return true;
    return false;
}

fn isAny(text: []const u8, others: []const []const u8) bool {
    for (others) |other| if (std.mem.eql(u8, text, other)) return true;
    return false;
}

fn decode(function: *Function, instruction: Instruction) !Effect {
    const mnemonic = instruction.mnemonic;
    if (mnemonic[0] == '.') return .unknown_instruction;
    var buffer: [16][]const u8 = undefined;
    const operands = splitOperands(instruction.operands, &buffer) orelse return .unknown_instruction;
    for (operands) |operand| if (operand.len == 0) return .unknown_instruction;

    if (decodeControlFlow(function, mnemonic, operands)) |effect| return effect;
    if (operands.len == 0) return .{ .computation = .{} };
    for (operands, 0..) |operand, index| {
        if (operand[0] == '[') return decodeAccess(mnemonic, operands, index);
    }
    if (std.mem.eql(u8, mnemonic, "cmp") and operands.len == 2 and std.mem.eql(u8, operands[0], "sp")) {
        if (wholeRegister(operands[1])) |other| return .{ .compare_with = other };
    }
    if (isAny(mnemonic, &.{ "cmp", "cmn", "ccmp", "ccmn", "tst" })) return .{ .computation = .{} };

    // An instruction without a memory operand writes at most its first operand,
    // but for `mrrs`, which reads a system register of 128 bits.
    if (std.mem.eql(u8, mnemonic, "mrrs")) return .unknown_instruction;
    const target = namedRegister(operands[0]);
    if (wholeRegister(operands[0])) |whole| {
        if (decodeSum(mnemonic, operands[1..])) |sum| {
            return .{ .sum = .{ .target = whole, .base = sum.base, .length = sum.length } };
        }
        if (std.mem.eql(u8, mnemonic, "adr")) switch (function.destination(operands[1])) {
            .here => |label| return .{ .take_address = .{ .target = whole, .label = label } },
            .elsewhere => {},
            .unknown => return .{ .computation = .{ .target = whole, .named = .unclear } },
        };
    }
    if (target == stack_pointer) return .unbounded_move;

    var computation: Computation = .{ .target = target, .named = try function.sourceNamed(instruction.operands) };
    for (if (target == null) operands else operands[1..]) |operand| {
        if (namedRegister(operand)) |register| computation.operands.set(register);
    }
    // `bfi` and `pacia` change only a part of their target, and so may others
    // that name no other register, like `movk`.
    const is_new = !startsWithAny(mnemonic, &.{ "bf", "pac", "aut" }) and
        (computation.operands.count() != 0 or isAny(mnemonic, &.{ "mov", "mrs", "cset", "csetm", "adr", "adrp" }));
    if (target != null and !is_new) computation.operands.set(target.?);
    return .{ .computation = computation };
}

/// Null when execution goes on behind the instruction and nowhere else.
fn decodeControlFlow(function: *const Function, mnemonic: []const u8, operands: []const []const u8) ?Effect {
    if (std.mem.eql(u8, mnemonic, "bl")) {
        return if (operands.len == 1 and function.destination(operands[0]) == .elsewhere) .call else .unknown_target;
    }
    if (std.mem.eql(u8, mnemonic, "blr")) return .call;
    if (std.mem.eql(u8, mnemonic, "svc")) return .system_call;
    if (std.mem.eql(u8, mnemonic, "ret")) return .leave;
    if (std.mem.eql(u8, mnemonic, "brk")) return .trap;
    if (std.mem.eql(u8, mnemonic, "br")) {
        return if (operands.len == 1) .{ .jump_to_register = wholeRegister(operands[0]) orelse return .unknown_target } else .unknown_target;
    }
    const is_conditional = control_flow.isConditionalBranch(mnemonic);
    if (!is_conditional and !std.mem.eql(u8, mnemonic, "b")) {
        // Branches with pointer authentication and those of newer processors,
        // which `control_flow` takes for ordinary instructions.
        return if (startsWithAny(mnemonic, &.{ "blra", "bra", "ret", "eret", "bc.", "cb" })) .unknown_instruction else null;
    }
    if (operands.len == 0) return .unknown_target;
    var jump: Jump = .{
        .target = switch (function.destination(operands[operands.len - 1])) {
            .here => |label| label,
            .elsewhere => null,
            .unknown => return .unknown_target,
        },
        .is_conditional = is_conditional,
    };
    if (isAny(mnemonic, &.{ "b.le", "b.ls" })) jump.taken = .not_above;
    if (isAny(mnemonic, &.{ "b.gt", "b.hi" })) jump.not_taken = .not_above;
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
    // `ld64b` loads eight registers and names one, and `st64bv` also writes one.
    if (startsWithAny(mnemonic, &.{ "ld64b", "st64b" })) return .unknown_instruction;
    const memory = operands[memory_index];
    const writes_base_before = std.mem.endsWith(u8, memory, "!");
    const writes_base_after = memory_index + 1 < operands.len;
    var buffer: [16][]const u8 = undefined;
    const address = splitOperands(std.mem.trim(u8, memory, "[]!"), &buffer) orelse return .unknown_instruction;
    if (address.len == 0) return .unknown_instruction;
    const base = namedRegister(address[0]);
    const offset: ?i64 = switch (address.len) {
        1 => 0,
        2 => immediate(address[1]),
        else => null,
    };

    var access: Access = .{};
    for (address) |part| if (namedRegister(part)) |register| access.address.set(register);
    var is_predicated = false;
    var others: RegisterSet = .initEmpty();
    for (operands, 0..) |operand, index| {
        if (index == memory_index) continue;
        if (operand[0] == 'p' and operand.len > 1 and std.ascii.isDigit(operand[1])) is_predicated = true;
        // `cpyfp [x0]!, [x1]!, x2!` updates all three.
        if (namedRegister(std.mem.trim(u8, operand, "[]!"))) |register| others.set(register);
    }
    // A store reads the registers that it names, but for the exclusive ones, like
    // `stlxr`, which also write one. Atomic instructions read and write them.
    const only_stores = std.mem.startsWith(u8, mnemonic, "st") and std.mem.findScalar(u8, mnemonic, 'x') == null;
    const only_loads = startsWithAny(mnemonic, &.{ "ldr", "ldur", "ldp", "ldnp", "ldtr", "ldar", "ldap", "ldax", "ldx" });
    if (!only_loads) access.stored = others;
    if (!only_stores) access.written = others;
    if (access.written.isSet(stack_pointer)) return .unbounded_move;
    access.loads = isAny(mnemonic, &.{ "ldr", "ldur", "ldp" }) and operands[0][0] == 'x';

    if (base != stack_pointer) {
        if (writes_base_before or writes_base_after) access.moved = base;
        return .{ .access = access };
    }
    if (writes_base_before) access.move_before = offset orelse return .unbounded_move;
    if (writes_base_after) access.move_after = immediate(operands[memory_index + 1]) orelse return .unbounded_move;
    // A prefetch does not fault, and with a predicate an access may not happen.
    const surely_accesses = startsWithAny(mnemonic, &.{ "ld", "st" }) and !is_predicated;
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

    /// Where a value comes from, as far as it tells where a jump to it leads. An
    /// address in the code of the function can only come from one of its labels.
    const Source = union(enum) {
        /// Not from a label or a table.
        other,
        /// The same, but unchanged out of memory, like a function pointer or a
        /// saved stack pointer.
        memory,
        /// It is the address of this label.
        label: usize,
        /// It is an entry of this table, or an address in it, or computed from
        /// one of these.
        table: usize,
        /// It comes from labels or tables, but the analysis lost from which.
        unclear,

        /// Where a value comes from that comes from here or from there.
        fn either(here: Source, there: Source) Source {
            if (std.meta.eql(here, there)) return here;
            for ([_]Source{ here, there }) |source| {
                if (source != .other and source != .memory) return .unclear;
            }
            return .other;
        }
    };

    fn plus(value: Value, length: Length) Value {
        return .{
            .depth = if (value.depth == unknown_depth) unknown_depth else value.depth -| length.least(),
            .place = if (value.place) |place| place.plus(length) else null,
            .source = if (std.meta.eql(length, .{})) value.source else switch (value.source) {
                .other, .memory => .other,
                .table => value.source,
                .label, .unclear => .unclear,
            },
        };
    }
};

/// An address by its distance from one that the stack pointer had.
const Place = struct {
    /// Tells these addresses apart. 0 is the one with which the function was
    /// entered. The others belong to the instructions that move the stack
    /// pointer by an unknown length, and to those to which paths with different
    /// stack pointers lead.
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

    fn hasEntryStackPointer(state: *const State) bool {
        return std.meta.eql(state.values[stack_pointer].place, .{ .origin = 0 });
    }

    fn overwrite(state: *State, registers: RegisterSet, value: Value) void {
        var iterator = registers.iterator(.{});
        while (iterator.next()) |register| state.values[register] = value;
    }

    /// Where a value comes from that is computed from these registers and from
    /// what `named` says.
    fn sourceOf(state: *const State, registers: RegisterSet, named: Value.Source) Value.Source {
        var source = named;
        var has_label = false;
        var iterator = registers.iterator(.{});
        while (iterator.next()) |register| {
            const operand = state.values[register].source;
            switch (operand) {
                .other, .memory => {},
                .label => has_label = true,
                .table, .unclear => source = if (source == .other) operand else source.either(operand),
            }
        }
        // The entries of a table can be distances from a label.
        return if (has_label and source != .table) .unclear else source;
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

/// How often what holds at a label may change before the analysis gives up on the
/// registers that still get deeper, as they would in a loop that computes a new
/// address each time.
const patience = 8;

const Function = struct {
    gpa: std.mem.Allocator,
    /// For what is only needed until the function is analyzed.
    arena: std.mem.Allocator,
    assembly: *const Assembly,
    number: usize,
    name: []const u8,
    instructions: []const Instruction,
    effects: []Effect,
    /// The data that its instructions name, and to which of its labels that leads.
    tables: std.StringArrayHashMapUnmanaged([]const usize) = .empty,
    /// Whether it may have put an address out of a table into memory.
    stores_table: bool = false,
    /// The instructions, and the end, to which something else than the previous
    /// instruction leads.
    targets: []?*Target,
    /// The targets whose state changed since they were followed.
    pending: std.ArrayList(usize) = .empty,
    /// The instructions that the report covers.
    judged: std.DynamicBitSetUnmanaged,

    const Target = struct {
        /// What holds there, once something leads there.
        state: ?State = null,
        changes: usize = 0,
    };

    const Destination = union(enum) {
        here: usize,
        elsewhere,
        unknown,
    };

    /// Where a jump or a call to an operand leads.
    fn destination(function: *const Function, operand: []const u8) Destination {
        const label = function.assembly.find(operand) orelse
            return if (isName(operand)) .elsewhere else .unknown;
        if (label == .data) return .elsewhere;
        return if (label.code.function == function.number) .{ .here = label.code.index } else .unknown;
    }

    /// Notes that something may lead to a label.
    fn addTarget(function: *Function, label: usize) !void {
        if (function.targets[label] != null) return;
        function.targets[label] = try function.arena.create(Target);
        function.targets[label].?.* = .{};
    }

    /// What the names in the operands of an instruction say about its result.
    fn sourceNamed(function: *Function, operands: []const u8) !Value.Source {
        var source: Value.Source = .other;
        var names: NameIterator = .{ .text = operands };
        while (names.next()) |name| {
            const label = function.assembly.find(name) orelse continue;
            const named: Value.Source = switch (label) {
                .code => .unclear,
                .data => |start| .{ .table = try function.table(name, start) orelse continue },
                .alias => unreachable,
            };
            source = if (source == .other) named else source.either(named);
        }
        return source;
    }

    /// The number of the table that begins there in the assembly, or null if the
    /// data does not name a label of the function.
    fn table(function: *Function, name: []const u8, start: usize) !?usize {
        const entry = try function.tables.getOrPut(function.arena, name);
        if (!entry.found_existing) {
            var labels: std.ArrayList(usize) = .empty;
            var has_data = false;
            var lines = std.mem.splitScalar(u8, function.assembly.text[start..], '\n');
            while (lines.next()) |line| switch (Line.parse(line)) {
                .nothing => {},
                .label => if (has_data) break,
                .directive => |directive| {
                    has_data = true;
                    var names: NameIterator = .{ .text = directive.operands };
                    while (names.next()) |named| {
                        if (isName(named)) switch (function.destination(named)) {
                            .here => |label| {
                                try labels.append(function.arena, label);
                                try function.addTarget(label);
                            },
                            .elsewhere, .unknown => {},
                        };
                    }
                },
                .alias, .instruction, .other => break,
            };
            entry.value_ptr.* = labels.items;
        }
        return if (entry.value_ptr.len == 0) null else entry.index;
    }

    /// Records that `state` can hold at a target.
    fn enter(function: *Function, index: usize, state: *const State) !void {
        const target = function.targets[index].?;
        if (target.state) |*known| {
            const before = known.*;
            for (&known.values, &state.values, 0..) |*value, other, register| {
                if (other.depth > value.depth) {
                    const gives_up = register != stack_pointer and target.changes == patience;
                    value.depth = if (gives_up) Value.unknown_depth else other.depth;
                }
                if (!std.meta.eql(value.place, other.place)) value.place = null;
                value.source = value.source.either(other.source);
            }
            const place = &known.values[stack_pointer].place;
            if (place.* == null) place.* = .{ .origin = 1 + function.effects.len + index };
            if (std.meta.eql(before, known.*)) return;
            target.changes = @min(target.changes + 1, patience);
        } else {
            target.state = state.*;
        }
        try function.pending.append(function.arena, index);
    }

    fn find(function: *Function, index: usize, problem: Problem, report: ?*Report) !void {
        const findings = &(report orelse return).findings;
        try findings.append(function.gpa, .{
            .function = function.name,
            .index = index,
            .instruction = function.instructions[index],
            .problem = problem,
        });
    }

    fn checkCall(function: *Function, index: usize, state: *const State, report: ?*Report) !void {
        const depth = state.values[stack_pointer].depth;
        if (depth > greatest_depth_at_call) try function.find(index, .{ .too_deep_at_call = depth }, report);
    }

    fn checkReturn(function: *Function, index: usize, state: *const State, report: ?*Report) !void {
        if (!state.hasEntryStackPointer()) try function.find(index, .other_stack_pointer_at_return, report);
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

    /// Goes where the value of a register says.
    fn jumpTo(function: *Function, index: usize, source: Value.Source, state: *const State, report: ?*Report) !void {
        switch (source) {
            .label => |label| try function.enter(label, state),
            .table => |number| for (function.tables.values()[number]) |label| try function.enter(label, state),
            // Without a frame it goes on in another function, which returns for
            // this one.
            .other, .memory => if (function.stores_table or !state.hasEntryStackPointer()) {
                try function.find(index, .unknown_target, report);
            },
            .unclear => try function.find(index, .unknown_target, report),
        }
    }

    /// Whether the instruction behind `index` jumps to an address out of memory.
    fn leavesBehind(function: *const Function, index: usize, state: *const State) bool {
        if (index + 1 == function.effects.len) return false;
        return switch (function.effects[index + 1]) {
            .jump_to_register => |register| state.values[register].source == .memory,
            else => false,
        };
    }

    /// Follows the instructions from a target to where they lead. A `report` gets
    /// what is found on the way.
    fn follow(function: *Function, start: usize, report: ?*Report) !void {
        var state = function.targets[start].?.state.?;
        const values = &state.values;
        var compared: ?Register = null;
        // For a switch to another stack: which stack pointer the function stored
        // last, with which frame pointer, and which label it took the address of.
        var stored: ?struct { stack_pointer: Place, frame_pointer: Value } = null;
        var resumption: ?usize = null;

        for (function.effects[start..], start..) |effect, index| {
            if (index != start and function.targets[index] != null) return function.enter(index, &state);
            if (report != null) function.judged.set(index);
            const compared_before = compared;
            // Only a load or store that changes neither of the two may come
            // between a comparison and the jump that depends on it.
            const keeps_comparison = compared != null and effect == .access and effect.access.move_before == 0 and
                effect.access.move_after == 0 and !effect.access.written.isSet(compared.?);
            if (!keeps_comparison) compared = null;
            switch (effect) {
                .sum => |sum| {
                    const value = values[sum.base].plus(sum.length);
                    if (sum.target != stack_pointer) {
                        values[sum.target] = value;
                        continue;
                    }
                    const has_stored = stored != null and std.meta.eql(@as(?Place, stored.?.stack_pointer), values[stack_pointer].place);
                    if (value.source != .memory or !has_stored or !function.leavesBehind(index, &state)) {
                        try function.moveStackPointer(index, &state, value, report);
                        continue;
                    }
                    if (report) |found| {
                        found.moves.getPtr(.other_stack).* += 1;
                        function.judged.set(index + 1);
                    }
                    for (values[0..stack_pointer]) |*other| other.* = .{};
                    values[frame_pointer] = stored.?.frame_pointer;
                    return function.enter(resumption orelse return, &state);
                },
                .access => |access| {
                    if (access.move_before != 0) {
                        try function.moveStackPointer(index, &state, values[stack_pointer].plus(.{ .bytes = access.move_before }), report);
                    }
                    if (access.touched) |touched| {
                        const depth = values[stack_pointer].plus(.{ .bytes = touched }).depth;
                        if (depth > guard_length) try function.find(index, .{ .beyond_guard = depth }, report);
                        values[stack_pointer].depth = @min(values[stack_pointer].depth, touched);
                    }
                    var iterator = access.stored.iterator(.{});
                    while (iterator.next()) |register| {
                        const value = values[register];
                        if (value.source == .table or value.source == .unclear) function.stores_table = true;
                        if (value.place != null and std.meta.eql(value.place, values[stack_pointer].place)) stored = .{
                            .stack_pointer = value.place.?,
                            .frame_pointer = if (access.stored.isSet(frame_pointer)) values[frame_pointer] else .{},
                        };
                    }
                    const source = state.sourceOf(access.address, .other);
                    if (access.moved) |register| values[register] = .{ .source = source };
                    const is_from_memory = source == .other and access.loads;
                    state.overwrite(access.written, .{ .source = if (is_from_memory) .memory else source });
                    if (access.move_after != 0) {
                        try function.moveStackPointer(index, &state, values[stack_pointer].plus(.{ .bytes = access.move_after }), report);
                    }
                },
                .computation => |computation| {
                    const source = state.sourceOf(computation.operands, computation.named);
                    if (computation.target) |register| {
                        values[register] = .{ .source = source };
                    } else if (source != .other) {
                        function.stores_table = true;
                    }
                },
                .compare_with => |register| compared = register,
                .take_address => |taken| {
                    values[taken.target] = .{ .source = .{ .label = taken.label } };
                    resumption = taken.label;
                },
                .call => {
                    try function.checkCall(index, &state, report);
                    values[stack_pointer].depth = @min(values[stack_pointer].depth, greatest_depth_at_call);
                    state.overwrite(changed_by_call, .{});
                },
                .system_call => state.overwrite(changed_by_system_call, .{}),
                .jump => |jump| {
                    var taken = state;
                    if (compared_before) |register| taken.learn(jump.taken, register);
                    if (jump.target) |target| {
                        try function.enter(target, &taken);
                    } else {
                        try function.checkReturn(index, &taken, report);
                    }
                    if (!jump.is_conditional) return;
                    if (compared_before) |register| state.learn(jump.not_taken, register);
                },
                .jump_to_register => |register| return function.jumpTo(index, values[register].source, &state, report),
                .leave => return function.checkReturn(index, &state, report),
                .trap => return,
                .unbounded_move => try function.moveStackPointer(index, &state, .{}, report),
                .unknown_target => return function.find(index, .unknown_target, report),
                .unknown_instruction => try function.find(index, .unknown_instruction, report),
            }
        }
        // Behind the last instruction is another function.
        try function.checkCall(function.effects.len - 1, &state, report);
    }
};

fn analyzeFunction(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    assembly: *const Assembly,
    number: usize,
    report: *Report,
) std.mem.Allocator.Error!void {
    const body = assembly.functions.items[number];
    const instructions = body.instructions.items;
    if (instructions.len == 0) return;
    report.functions += 1;

    var function: Function = .{
        .gpa = gpa,
        .arena = arena,
        .assembly = assembly,
        .number = number,
        .name = body.name,
        .instructions = instructions,
        .effects = try arena.alloc(Effect, instructions.len),
        .targets = try arena.alloc(?*Function.Target, instructions.len + 1),
        .judged = try .initEmpty(arena, instructions.len),
    };
    @memset(function.targets, null);
    try function.addTarget(0);
    for (function.effects, instructions) |*effect, instruction| {
        effect.* = try decode(&function, instruction);
        switch (effect.*) {
            .jump => |jump| if (jump.target) |target| try function.addTarget(target),
            .take_address => |taken| try function.addTarget(taken.label),
            else => {},
        }
    }

    try function.enter(0, &.at_function_entry);
    while (function.pending.pop()) |target| try function.follow(target, null);

    for (function.targets, 0..) |target, index| {
        if (target != null and target.?.state != null) try function.follow(index, report);
    }
    var is_reported = false;
    for (function.effects, instructions, 0..) |effect, instruction, index| {
        if (function.judged.isSet(index)) {
            is_reported = false;
            continue;
        }
        const is_padding = effect == .trap or std.mem.eql(u8, instruction.mnemonic, "nop");
        if (is_padding or is_reported) continue;
        try function.find(index, .unreachable_code, report);
        is_reported = true;
    }
}

// ---------------------------------------------------------------------------
// Tests
//
// The code is what LLVM 21 emits, unless a comment says otherwise.
// ---------------------------------------------------------------------------

/// Expects these problems in a function. Each line of `code` is an instruction,
/// a label or a directive. Tables come behind `.cfi_endproc`.
fn expectProblems(expected: []const Problem, code: []const u8) !void {
    const gpa = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("function:\n\t.cfi_startproc\n");
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        if (std.mem.endsWith(u8, line, ":")) {
            try text.writer.print("{s}\n", .{line});
        } else {
            const mnemonic, const operands = std.mem.cutScalar(u8, line, ' ') orelse .{ line, "" };
            try text.writer.print("\t{s}\t{s}\n", .{ mnemonic, operands });
        }
    }
    if (std.mem.find(u8, code, ".cfi_endproc") == null) try text.writer.writeAll("\t.cfi_endproc\n");

    var last_line: []const u8 = "";
    var report = try analyze(gpa, text.written(), &last_line);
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

/// Expects these problems in a function that has each of `variants` between the
/// same lines.
fn expectProblemsInEach(expected: []const Problem, before: []const u8, variants: []const []const u8, behind: []const u8) !void {
    for (variants) |variant| {
        const code = try std.mem.join(std.testing.allocator, "\n", &.{ before, variant, behind });
        defer std.testing.allocator.free(code);
        try expectProblems(expected, code);
    }
}

test "a frame larger than the guard needs a probe in each page" {
    // 96 KiB with probes.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-32]!
        \\mov x29, sp
        \\sub x9, sp, #24, lsl #12
        \\loop:
        \\sub sp, sp, #1, lsl #12
        \\cmp sp, x9
        \\str xzr, [sp]
        \\b.ne loop
        \\bl other
        \\add sp, sp, #24, lsl #12
        \\ldp x29, x30, [sp], #32
        \\ret
    );
    // The same loop without the probe, and the frame without a loop.
    try expectProblems(&.{.{ .beyond_guard = 2 * 4096 }},
        \\stp x29, x30, [sp, #-32]!
        \\sub x9, sp, #24, lsl #12
        \\loop:
        \\sub sp, sp, #1, lsl #12
        \\cmp sp, x9
        \\b.ne loop
        \\add sp, sp, #24, lsl #12
        \\ldp x29, x30, [sp], #32
        \\ret
    );
    try expectProblems(&.{.{ .beyond_guard = 96 * 1024 }},
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #24, lsl #12
        \\add sp, sp, #24, lsl #12
        \\ldp x29, x30, [sp], #32
        \\ret
    );
}

test "steps that are each below a page add up" {
    // A buffer of 6000 bytes.
    try expectProblems(&.{.{ .beyond_guard = 4096 + 1904 }},
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #1, lsl #12
        \\sub sp, sp, #1904
        \\bl other
    );
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #1, lsl #12
        \\str xzr, [sp]
        \\sub sp, sp, #1904
        \\str xzr, [sp]
        \\bl other
    );
}

test "an access touches the stack only where it is" {
    // The frame pointer is stored 16 bytes below the top of the frame.
    try expectProblems(&.{},
        \\sub sp, sp, #1024
        \\stp x29, x30, [sp, #1008]
        \\bl other
    );
    // Of these probes, one also moves the stack pointer, behind the access.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #1, lsl #12
        \\str xzr, [sp], #-16
        \\sub sp, sp, #4080
        \\ldr xzr, [sp]
        \\sub sp, sp, #1, lsl #12
        \\brk #1
    );
    try expectProblems(&.{.{ .beyond_guard = 16 + 4096 }},
        \\stp x29, x30, [sp, #-32]!
        \\str xzr, [sp], #-16
        \\sub sp, sp, #1, lsl #12
        \\brk #1
    );
    // The next 4000 bytes come on top of the 1008 below the frame pointer. A
    // zero that is stored there initializes a variable and is no probe.
    try expectProblems(&.{.{ .beyond_guard = 1008 + 4000 }},
        \\sub sp, sp, #1024
        \\stp x29, x30, [sp, #1008]
        \\str xzr, [sp, #1008]
        \\sub sp, sp, #4000
        \\brk #1
    );
    // Not written by LLVM: accesses that say nothing about the stack pointer,
    // that may not fault, and that may not happen.
    try expectProblemsInEach(&.{.{ .beyond_guard = 4096 + 16 }}, "stp x29, x30, [sp, #-32]!\nsub sp, sp, #1, lsl #12", &.{
        "str xzr, [x9]",
        "str xzr, [sp, x9]",
        "prfm pldl1keep, [sp]",
        "st1b { z0.b }, p0, [sp]",
    }, "sub sp, sp, #16\nbrk #1");
    // Not written by LLVM: below the stack pointer.
    try expectProblems(&.{.{ .beyond_guard = 4096 + 8 }},
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #1, lsl #12
        \\stur x8, [sp, #-8]
        \\brk #1
    );
}

test "a function may expect that at most 1024 bytes are untouched" {
    const code = "stp x29, x30, [sp, #-16]!\nsub sp, sp, #{s}\n{s}\nbrk #1";
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{ "1024", "bl other" }));
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }}, std.fmt.comptimePrint(code, .{ "1040", "bl other" }));
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }}, std.fmt.comptimePrint(code, .{ "1040", "blr x8" }));
    // A function that never returns can run into the next one.
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }}, "stp x29, x30, [sp, #-16]!\nsub sp, sp, #1040");
    // Without a store at its start, a function has these bytes on top.
    try expectProblems(&.{.{ .beyond_guard = 1024 + 4096 }},
        \\sub sp, sp, #1, lsl #12
        \\str xzr, [sp]
        \\add sp, sp, #1, lsl #12
        \\ret
    );
    // A callee has touched nothing that the caller could rely on.
    try expectProblems(&.{.{ .beyond_guard = 1024 + 4096 }},
        \\stp x29, x30, [sp, #-16]!
        \\sub sp, sp, #1024
        \\bl other
        \\sub sp, sp, #1, lsl #12
        \\brk #1
    );
}

test "a function returns with the stack pointer that it was entered with" {
    // The last one is a prologue that LLVM shares between functions to save
    // space. Its callers would go on with another stack pointer.
    for ([_][]const u8{
        "stp x29, x30, [sp, #-16]!\nret",
        "stp x29, x30, [sp, #-16]!\nb other",
        "stp x29, x30, [sp, #-16]!\ncbz x0, other\nldp x29, x30, [sp], #16\nret",
        "stp x29, x30, [sp, #-32]!\nsub x9, sp, #160\nand sp, x9, #0xffffffffffffffc0\nadd sp, sp, #192\nret",
        "sub sp, sp, #32\nstp x20, x19, [sp, #16]\nret",
        "stp x29, x30, [sp, #-16]!\naddvl sp, sp, #-1\nadd sp, sp, #16\nldp x29, x30, [sp], #16\nret",
    }) |code| try expectProblems(&.{.other_stack_pointer_at_return}, code);
    try expectProblems(&.{}, "stp x29, x30, [sp, #-16]!\nldp x29, x30, [sp], #16\nb other");
    // Not written by LLVM: only one of the ways to the end has the frame that it
    // takes down, whichever way that is.
    for ([_][]const u8{ "cbz", "cbnz" }) |condition| for ([_][]const u8{ "#16", "#32" }) |length| {
        const code = try std.fmt.allocPrint(std.testing.allocator,
            \\stp x29, x30, [sp, #-16]!
            \\{s} x0, end
            \\sub sp, sp, #16
            \\end:
            \\add sp, sp, {s}
            \\ret
        , .{ condition, length });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{.other_stack_pointer_at_return}, code);
    };
}

test "a length in vectors counts with the longest vector on the way down" {
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-96]!
        \\sub sp, sp, #2240
        \\addvl sp, sp, #-2
        \\str xzr, [sp]
        \\bl other
        \\addvl sp, sp, #2
        \\add sp, sp, #2240
        \\ldp x29, x30, [sp], #96
        \\ret
    );
    try expectProblems(&.{.{ .beyond_guard = 17 * 256 }},
        \\stp x29, x30, [sp, #-96]!
        \\addvl sp, sp, #-17
        \\str xzr, [sp]
        \\addvl sp, sp, #17
        \\ldp x29, x30, [sp], #96
        \\ret
    );
    // Not written by LLVM: in predicates, an eighth of a vector each, and up by
    // the shortest vector.
    try expectProblems(&.{.{ .beyond_guard = 129 * 32 }}, "stp x29, x30, [sp, #-96]!\naddpl sp, sp, #-129\nbrk #1");
    try expectProblems(&.{.{ .beyond_guard = 4096 - 16 + 32 }},
        \\stp x29, x30, [sp, #-96]!
        \\addvl sp, sp, #-16
        \\addvl sp, sp, #1
        \\sub sp, sp, #32
        \\brk #1
    );
}

test "a probe loop ends at the address that it compares with" {
    // `debug.ElfFile.load` in the kernel for a processor with SVE.
    const prologue =
        \\stp x29, x30, [sp, #-96]!
        \\mov x29, sp
        \\sub x9, sp, #3920
        \\addvl x9, x9, #-1
        \\sub sp, sp, #1, lsl #12
        \\cmp sp, x9
        \\b.le end
        \\loop:
        \\{s}
        \\sub sp, sp, #1, lsl #12
        \\cmp sp, x9
        \\{s}
        \\end:
        \\mov sp, x9
        \\ldr xzr, [sp]
        \\bl other
        \\addvl sp, sp, #1
        \\add sp, sp, #3920
        \\ldp x29, x30, [sp], #96
        \\ret
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(prologue, .{ "str xzr, [sp]", "b.gt loop" }));
    // Not written by LLVM: without the probe, and with a loop that may end while
    // the stack pointer is still above that address, 3920 bytes and a vector
    // below the frame pointer.
    try expectProblems(&.{.{ .beyond_guard = 2 * 4096 }}, std.fmt.comptimePrint(prologue, .{ "nop", "b.gt loop" }));
    try expectProblems(&.{.{ .beyond_guard = 3920 + 256 }}, std.fmt.comptimePrint(prologue, .{ "str xzr, [sp]", "cbnz x0, loop" }));
}

test "a comparison tells something only where it holds" {
    // Not written by LLVM. The address in `x9` is 24 pages down.
    const code =
        \\stp x29, x30, [sp, #-32]!
        \\sub x9, sp, #24, lsl #12
        \\{s}
        \\{s}
        \\{s} there
        \\brk #1
        \\there:
        \\mov sp, x9
        \\brk #1
    ;
    for ([_][]const u8{ "b.le", "b.ls", "b.eq" }) |tells| {
        const holds = try std.fmt.allocPrint(std.testing.allocator, code, .{ "nop", "cmp sp, x9", tells });
        defer std.testing.allocator.free(holds);
        try expectProblems(&.{}, holds);
    }
    for ([_][]const u8{
        std.fmt.comptimePrint(code, .{ "nop", "cmp sp, x9", "b.gt" }),
        std.fmt.comptimePrint(code, .{ "nop", "cmp sp, x9", "b.hi" }),
        std.fmt.comptimePrint(code, .{ "nop", "cmp sp, x9", "b.ne" }),
        std.fmt.comptimePrint(code, .{ "nop", "cmp sp, w9, uxtw", "b.le" }),
        std.fmt.comptimePrint(code, .{ "nop", "cmp x9, sp", "b.le" }),
        std.fmt.comptimePrint(code, .{ "cmp sp, x9", "cmp x0, x1", "b.le" }),
        std.fmt.comptimePrint(code, .{ "cmp sp, x9", "subs x0, x0, #1", "b.le" }),
        std.fmt.comptimePrint(code, .{ "cmp sp, x9", "ldr x0, [sp], #16", "b.le" }),
        std.fmt.comptimePrint(code, .{ "cmp sp, x9", "str x0, [sp, #-16]!", "b.le" }),
    }) |tells_nothing| try expectProblems(&.{.{ .beyond_guard = 24 * 4096 }}, tells_nothing);
    try expectProblems(&.{.unbounded_move}, std.fmt.comptimePrint(code, .{ "cmp sp, x9", "ldr x9, [x0]", "b.le" }));
    // Behind a jump that is not taken, the opposite holds.
    for ([_][]const u8{ "b.gt", "b.hi", "b.ne" }) |tells| {
        const holds = try std.fmt.allocPrint(std.testing.allocator,
            \\stp x29, x30, [sp, #-32]!
            \\sub x9, sp, #24, lsl #12
            \\cmp sp, x9
            \\{s} there
            \\mov sp, x9
            \\there:
            \\brk #1
        , .{tells});
        defer std.testing.allocator.free(holds);
        try expectProblems(&.{}, holds);
    }
}

test "a call and a system call may change the registers of the caller" {
    // Not written by LLVM.
    for ([_]struct { []const u8, []const u8, []const Problem }{
        .{ "x9", "bl other", &.{.unbounded_move} },
        .{ "x9", "blr x8", &.{.unbounded_move} },
        .{ "x18", "bl other", &.{.unbounded_move} },
        .{ "x30", "bl other", &.{.unbounded_move} },
        .{ "x19", "bl other", &.{} },
        // The systems change only the registers with their results.
        .{ "x0", "svc #0", &.{.unbounded_move} },
        .{ "x1", "svc #0", &.{.unbounded_move} },
        .{ "x2", "svc #0", &.{} },
    }) |case| {
        const register, const call, const problems = case;
        const code = try std.fmt.allocPrint(std.testing.allocator, "stp x29, x30, [sp, #-32]!\nmov {s}, sp\n{s}\nmov sp, {s}\nbrk #1", .{ register, call, register });
        defer std.testing.allocator.free(code);
        try expectProblems(problems, code);
    }
}

test "a frame of unknown size needs a probe loop" {
    // `void f(unsigned long n) { for (i = 1; i < n; i++) { char b[i * 100]; g(b); } }`
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-48]!
        \\stp x20, x19, [sp, #32]
        \\mov x29, sp
        \\b next
        \\allocated:
        \\mov sp, x0
        \\ldr xzr, [sp]
        \\bl other
        \\mov sp, x21
        \\subs x19, x19, #1
        \\b.eq end
        \\next:
        \\add x9, x20, #15
        \\mov x8, sp
        \\mov x21, sp
        \\and x9, x9, #0xfffffffffffffff0
        \\sub x0, x8, x9
        \\loop:
        \\sub sp, sp, #1, lsl #12
        \\cmp sp, x0
        \\b.le allocated
        \\str xzr, [sp]
        \\b loop
        \\end:
        \\mov sp, x29
        \\ldp x29, x30, [sp], #48
        \\ret
    );
    // `char b[n]` without probes. That the frame of the function has one does
    // not help.
    try expectProblems(&.{.unbounded_move},
        \\stp x29, x30, [sp, #-16]!
        \\mov x29, sp
        \\str xzr, [sp]
        \\add x9, x0, #15
        \\mov x8, sp
        \\and x9, x9, #0xfffffffffffffff0
        \\sub x0, x8, x9
        \\mov sp, x0
        \\bl other
        \\mov sp, x29
        \\ldp x29, x30, [sp], #16
        \\ret
    );
    // Not written by LLVM: a loop that takes an address further down each time.
    try expectProblems(&.{.unbounded_move},
        \\stp x29, x30, [sp, #-16]!
        \\mov x9, sp
        \\loop:
        \\sub x9, x9, #16
        \\cbnz x0, loop
        \\mov sp, x9
        \\brk #1
    );
}

test "a frame with an alignment is larger by what the alignment may take" {
    // `crypto.aes.soft.Block.encrypt` in the kernel.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-96]!
        \\mov x29, sp
        \\sub x9, sp, #160
        \\and sp, x9, #0xffffffffffffffc0
        \\str x0, [sp, #56]
        \\bl other
        \\mov sp, x29
        \\ldp x29, x30, [sp], #96
        \\ret
    );
    // 64 KiB at an address that is a multiple of 64 KiB, without probes, and
    // with the frame pointer above the registers of the caller.
    try expectProblems(&.{.{ .beyond_guard = 0x1ffd0 + 0xffff }},
        \\stp x28, x27, [sp, #-32]!
        \\stp x29, x30, [sp, #16]
        \\add x29, sp, #16
        \\sub x9, sp, #31, lsl #12
        \\sub x9, x9, #4048
        \\and sp, x9, #0xffffffffffff0000
        \\bl other
        \\sub sp, x29, #16
        \\ldp x29, x30, [sp, #16]
        \\ldp x28, x27, [sp], #32
        \\ret
    );
}

test "the frame pointer leads back only while it holds a former stack pointer" {
    // Not written by LLVM.
    try expectProblemsInEach(&.{.unbounded_move}, "stp x29, x30, [sp, #-16]!\nmov x29, sp", &.{
        "sub x29, x29, x9",
        "add x29, x29, x9",
        "mov w29, w9",
        "ldr x29, [x0]",
        "ldp x9, x29, [x0]",
        "ldr x9, [x29], #8",
        "ldr x9, [x29, #8]!",
        "ldadd x9, x29, [x0]",
        "swp x9, x29, [x0]",
        "stxr w29, x9, [x0]",
        "sttxr w29, x9, [x0]",
        "cpyfp [x0]!, [x29]!, x2!",
    }, "mov sp, x29\nbrk #1");
    // A store leaves what it stores and where.
    try expectProblems(&.{}, "stp x29, x30, [sp, #-16]!\nmov x29, sp\nstp x29, x0, [x29, #8]\nmov sp, x29\nbrk #1");
}

/// `fork_fiber.contextSwitch`, in a function that has a probed frame and goes on
/// with it.
const fiber_switch =
    \\stp x29, x30, [sp, #-32]!
    \\mov x29, sp
    \\sub sp, sp, #1040
    \\str xzr, [sp]
    \\ldp x0, x2, [x1]
    \\ldr x3, [x2, #16]
    \\mov x4, sp
    \\stp x4, x29, [x0]
    \\adr x5, resumed
    \\ldp x4, x29, [x2]
    \\str x5, [x0, #16]
    \\mov sp, x4
    \\br x3
    \\resumed:
    \\bl other
    \\mov sp, x29
    \\ldp x29, x30, [sp], #32
    \\ret
;

/// The same with other lines in place of one or more.
fn changedSwitch(comptime line: []const u8, comptime replacement: []const u8) []const u8 {
    const before, const behind = comptime std.mem.cut(u8, fiber_switch, line ++ "\n").?;
    return before ++ replacement ++ (if (replacement.len == 0) "" else "\n") ++ behind;
}

test "a fiber switch leaves the stack as it is" {
    @setEvalBranchQuota(100_000);
    try expectProblems(&.{}, fiber_switch);
    // Behind paths with different stack pointers the function goes on with the
    // one that it stored.
    try expectProblems(&.{}, changedSwitch("str xzr, [sp]", "cbz x0, join\nsub sp, sp, #16\njoin:\nstr xzr, [sp]"));

    // Not written by LLVM, all that follows.
    for ([_][]const u8{
        // The function computed the stack pointer, or changed it after it was
        // loaded, or loaded only something else through it.
        changedSwitch("ldp x4, x29, [x2]", "sub x4, x4, x9"),
        changedSwitch("ldp x4, x29, [x2]", "ldr x4, [x2]\nadd x4, x4, #16"),
        changedSwitch("ldp x4, x29, [x2]", "ldr x9, [x4], #8"),
        // It computed where to go on.
        changedSwitch("ldr x3, [x2, #16]", "add x3, x2, #16"),
        // It did not store its stack pointer, or moved it since, so nothing says
        // with which one it goes on.
        changedSwitch("stp x4, x29, [x0]", "str x29, [x0, #8]"),
        changedSwitch("stp x4, x29, [x0]", "stp x4, x29, [x0]\nsub sp, sp, #16"),
        changedSwitch("stp x4, x29, [x0]", "stp x4, x29, [x0]\nstr x9, [sp, #-16]!"),
        changedSwitch("stp x4, x29, [x0]", "stp x4, x29, [x0]\nldr x9, [sp], #16"),
        changedSwitch("mov x4, sp", "add x4, sp, #16"),
    }) |code| try expectProblems(&.{ .unbounded_move, .unknown_target, .unreachable_code }, code);
    // It goes on with the other stack, and with the frame pointer from there.
    try expectProblems(&.{ .unbounded_move, .unbounded_move, .other_stack_pointer_at_return }, changedSwitch("br x3", ""));
    // When it goes on, only the stack pointer and the frame pointer are what they
    // were, and the frame pointer only if it was stored as well.
    for ([_][]const u8{
        changedSwitch("stp x4, x29, [x0]", "str x4, [x0]"),
        changedSwitch("mov x29, sp", "mov x19, sp"),
        changedSwitch("mov sp, x29", "mov sp, x19"),
    }) |code| try expectProblems(&.{ .unbounded_move, .other_stack_pointer_at_return }, code);
    // Nothing leads to the code behind a switch that takes no address.
    try expectProblems(&.{.unreachable_code}, changedSwitch("adr x5, resumed", ""));
}

test "a jump by a table leads to each label in the table" {
    // The second label is in the middle of code to which another way leads. That
    // one goes down no more than it went up.
    const deep =
        \\adrp x8, table
        \\add x8, x8, :lo12:table
        \\adr x9, second
        \\ldrb w10, [x8, x0]
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\first:
        \\add sp, sp, #16, lsl #12
        \\second:
        \\sub sp, sp, #16, lsl #12
        \\str xzr, [sp]
        \\cbnz x0, first
        \\brk #1
        \\.cfi_endproc
        \\table:
    ;
    try expectProblems(&.{.{ .beyond_guard = 1024 + 64 * 1024 }}, deep ++ "\n.byte (second-second)>>2");
    // The same with a frame record, a second table and a return.
    try expectProblems(&.{.{ .beyond_guard = 64 * 1024 }},
        \\stp x29, x30, [sp, #-16]!
        \\mov x29, sp
        \\cbnz x1, end
        \\adrp x8, one_table
        \\add x8, x8, :lo12:one_table
        \\ldr x9, [x8, x0, lsl #3]
        \\br x9
        \\first:
        \\add sp, sp, #16, lsl #12
        \\second:
        \\sub sp, sp, #16, lsl #12
        \\str xzr, [sp]
        \\cbnz x0, first
        \\add sp, sp, #16, lsl #12
        \\adrp x8, other_table
        \\add x8, x8, :lo12:other_table
        \\ldr x9, [x8, x0, lsl #3]
        \\br x9
        \\end:
        \\ldp x29, x30, [sp], #16
        \\ret
        \\.cfi_endproc
        \\one_table:
        \\.xword second
        \\other_table:
        \\.xword end
    );
    // A labeled `switch`: one case touches the buffer and goes on in the next,
    // which calls a function, and to which the table also leads.
    try expectProblems(&.{.{ .too_deep_at_call = 3008 }},
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #3008
        \\adrp x8, table
        \\add x8, x8, :lo12:table
        \\ldr x9, [x8, w0, uxtw #3]
        \\br x9
        \\touches:
        \\strb w10, [sp, #8]
        \\calls:
        \\add x0, sp, #8
        \\bl other
        \\brk #1
        \\.cfi_endproc
        \\table:
        \\.xword touches
        \\.xword calls
    );
}

test "a jump by a table leads nowhere else" {
    // One table without the frame and one with it. For macOS, entries of 32 bits
    // are distances from a label at the jump.
    try expectProblems(&.{},
        \\adrp x8, table_1@PAGE
        \\add x8, x8, table_1@PAGEOFF
        \\adr x9, without
        \\ldrb w10, [x8, x0]
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\without:
        \\ret
        \\with:
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #992
        \\adrp x8, table_2@PAGE
        \\add x8, x8, table_2@PAGEOFF
        \\here:
        \\adr x9, here
        \\ldrsw x10, [x8, x1, lsl #2]
        \\add x9, x9, x10
        \\mov w0, #1
        \\br x9
        \\one:
        \\bl other
        \\two:
        \\add sp, sp, #992
        \\ldp x29, x30, [sp], #32
        \\ret
        \\.cfi_endproc
        \\table_1:
        \\.byte (without-without)>>2
        \\.byte (with-without)>>2
        \\table_2:
        \\.long one-here
        \\.long two-here
    );
    // Without its frame, the function jumps to another one, whose address it got
    // from its caller or from a table of functions.
    const calls_function =
        \\stp x29, x30, [sp, #-16]!
        \\adrp x8, table
        \\add x8, x8, :lo12:table
        \\ldr x9, [x8, x0, lsl #3]
        \\br x9
        \\one:
        \\{s}
        \\ldp x29, x30, [sp], #16
        \\br x3
        \\.cfi_endproc
        \\table:
        \\.xword one
        \\functions:
        \\.xword other
        \\.xword another
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(calls_function, .{"ldr x3, [x1, #24]"}));
    try expectProblems(&.{}, std.fmt.comptimePrint(calls_function, .{"adrp x3, functions\nldr x3, [x3, :lo12:functions+8]"}));
}

test "a jump of which nothing says where it leads is a finding" {
    // Not written by LLVM, all of them but the first.
    const code =
        \\stp x29, x30, [sp, #-32]!
        \\adrp x8, table
        \\add x8, x8, :lo12:table
        \\{s}
        \\br x9
        \\label:
        \\ldp x29, x30, [sp], #32
        \\ret
        \\another:
        \\b label
        \\.cfi_endproc
        \\table:
        \\.xword label
        \\.xword another
        \\second:
        \\.xword another
        \\.xword label
    ;
    // From these it is still known that the address comes out of the table.
    for ([_][]const u8{
        "ldr x9, [x8, x0, lsl #3]",
        "add x8, x8, x0, lsl #3\nldr x9, [x8]",
        "add x8, x8, #8\nldr x9, [x8]",
        "ldr x7, [x8], #8\nldr x9, [x8]",
        "ldrh w7, [x8]\nadr x9, label\nadd x9, x9, x7, lsl #2",
        "ldr x7, [x8]\nmov x9, x7",
        "ldr x9, [x8]\nmovk x9, #0, lsl #48",
        "ldr x9, [x8]\nbfi x9, x0, #60, #4",
        "ldr x9, [x8]\nautia x9, x0",
    }) |known| {
        const text = try std.mem.replaceOwned(u8, std.testing.allocator, code, "{s}", known);
        defer std.testing.allocator.free(text);
        try expectProblems(&.{}, text);
    }
    for ([_][]const u8{
        "mov x9, x0",
        "ldr x9, [x0]",
        "ldr x9, [sp, #16]",
        "adr x9, label+4",
        "adr x9, #8",
        "adr x9, label\nadd x9, x9, #4",
        "adr x9, label\nadd x9, x9, x0, lsl #2",
        "adr x9, label\nadr x7, another\ncsel x9, x9, x7, eq",
        "adrp x9, label\nadd x9, x9, :lo12:label",
        "adrp x7, second\nldr x7, [x7, :lo12:second]\nldr x9, [x8]\ncsel x9, x9, x7, eq",
    }) |unknown| {
        const text = try std.mem.replaceOwned(u8, std.testing.allocator, code, "{s}", unknown);
        defer std.testing.allocator.free(text);
        try expectProblems(&.{ .unknown_target, .unreachable_code }, text);
    }
}

test "an address that a function stored can lead anywhere in it" {
    // Not written by LLVM. The function has no frame, so the first jump could go
    // to another function, if the table was not out of sight.
    const code =
        \\adrp x8, table
        \\add x8, x8, :lo12:table
        \\cbz x2, known
        \\{s}
        \\ldr x9, [x1]
        \\br x9
        \\known:
        \\ldr x9, [x8, x0, lsl #3]
        \\br x9
        \\label:
        \\ret
        \\.cfi_endproc
        \\table:
        \\.xword label
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{"nop"}));
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{"cmp x8, x9"}));
    for ([_][]const u8{
        std.fmt.comptimePrint(code, .{"str x8, [x1]"}),
        std.fmt.comptimePrint(code, .{"ldr x9, [x8]\nstp x3, x9, [x1]"}),
        std.fmt.comptimePrint(code, .{"swp x8, x9, [x1]"}),
        std.fmt.comptimePrint(code, .{"fmov d0, x8"}),
    }) |stores| try expectProblems(&.{.unknown_target}, stores);
}

test "a jump or a call into the middle of code is a finding" {
    // Not written by LLVM.
    for ([_][]const u8{ "b label+4", "b #8", "b.eq label+4", "cbz x0, label+4", "bl label" }) |jump| {
        const code = try std.mem.concat(std.testing.allocator, u8, &.{ jump, "\nlabel:\nmov x0, x1\nret" });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{ .unknown_target, .unreachable_code }, code);
    }
    for ([_][]const u8{ "b", "bl" }) |jump| {
        const code = try std.mem.concat(std.testing.allocator, u8, &.{
            "nop\ninside:\nret\n.cfi_endproc\nsecond:\n.cfi_startproc\n", jump, " inside\n.cfi_endproc",
        });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{.unknown_target}, code);
    }
}

test "every write to the stack pointer is judged" {
    // Not written by LLVM, all of them.
    try expectProblemsInEach(&.{.unbounded_move}, "stp x29, x30, [sp, #-16]!\nmov x9, sp", &.{
        "add sp, x9, x10",
        "sub sp, sp, x9",
        "sub sp, sp, w9, uxtw #4",
        "and sp, x9, #0xff",
        "and sp, x9, #0xfffffffffffff0ff",
        "orr sp, x9, #0xff",
        "eor sp, sp, #0xff",
        "mov sp, #65536",
        "add wsp, w9, #16",
        "irg sp, sp",
        "subg sp, sp, #16, #1",
        "ld1 { v0.16b }, [sp], x9",
        "ldr x0, [sp, x9]!",
        // The other register no longer holds a former stack pointer.
        "sub x9, x9, x10\nmov sp, x9",
        "add x9, x9, x10\nmov sp, x9",
        "add x9, sp, x10\nmov sp, x9",
        "add w9, w9, #16\nmov sp, x9",
        "mov x9, #16\nmov sp, x9",
        "adr x9, other\nmov sp, x9",
    }, "brk #1");
}

test "code to which nothing leads is a finding, unless it is padding" {
    // `debug.Dwarf.Unwind.deinit`, cut short: its last call through a pointer,
    // which is a jump, and an alignment in front of a loop.
    const code =
        \\stp x29, x30, [sp, #-80]!
        \\cbz x0, loop
        \\ldr x5, [x8, #24]
        \\ldp x29, x30, [sp], #80
        \\br x5
        \\{s}
        \\loop:
        \\subs x25, x25, #1
        \\b.ne loop
        \\ldp x29, x30, [sp], #80
        \\ret
    ;
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{"nop"}));
    try expectProblems(&.{}, std.fmt.comptimePrint(code, .{"brk #1"}));
    for ([_][]const u8{
        std.fmt.comptimePrint(code, .{"mov x0, x1"}),
        std.fmt.comptimePrint(code, .{"nop\nmov x0, x1"}),
        std.fmt.comptimePrint(code, .{"mov x0, x1\nnop\nmov x1, x2"}),
    }) |unreached| try expectProblems(&.{.unreachable_code}, unreached);
}

test "an instruction that is not known is a finding" {
    for ([_][]const u8{
        ".inst 0xd10043ff",
        ".word 2432713727",
        "retaa",
        "eret",
        "eretaa",
        "braa x8, x9",
        "blraa x8, x9",
        "bc.eq other",
        "cbgt x0, x1, other",
        "mrrs x0, x1, TTBR0_EL1",
        "ld64b x0, [x8]",
        "st64bv x0, x1, [x8]",
        "mov x0, , x1",
        "tbl v0.16b, a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q",
    }) |unknown| {
        const code = try std.mem.concat(std.testing.allocator, u8, &.{ unknown, "\nret" });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{.unknown_instruction}, code);
    }
}

/// `crypto.Certificate.Bundle.addCertsFromSlice`, cut short, for Linux.
const linux_assembly =
    "\t.file\t\"abi\"\n" ++
    "\t.text\n" ++
    "\t.p2align\t2\n" ++
    "\t.type\tcrypto.addCertsFromSlice,@function\n" ++
    "crypto.addCertsFromSlice:                // @crypto.addCertsFromSlice\n" ++
    ".Lfunc_begin1:\n" ++
    "\t.loc\t6 79 0\n" ++
    "\t.cfi_startproc\n" ++
    "// %bb.0:\n" ++
    "\tstp\tx29, x30, [sp, #-96]!          // 16-byte Folded Spill\n" ++
    "\t.cfi_def_cfa_offset 96\n" ++
    ".Ltmp1:\n" ++
    "\tsub\tsp, sp, #1, lsl #12            // =4096\n" ++
    "\tsub\tsp, sp, #416\n" ++
    "\tbl\t\"mem.eql(u8,//null;)\"\n" ++
    "\tb.hi\t.LBB1_2\n" ++
    "\t//APP\n" ++
    "\tnop\t// b nowhere, \"unless\n" ++
    "\t//NO_APP\n" ++
    ".LBB1_2:                                // =>This Inner Loop Header: Depth=1\n" ++
    "\tbrk\t#0x3e8\n" ++
    ".Lfunc_end1:\n" ++
    "\t.size\tcrypto.addCertsFromSlice, .Lfunc_end1-crypto.addCertsFromSlice\n" ++
    "\t.cfi_endproc\n" ++
    "                                        // -- End function\n" ++
    "\t.section\t.rodata,\"a\",@progbits\n" ++
    "__anon_1:\n" ++
    "\t.asciz\t\"a // b; \\\" c\"\n" ++
    "\n" ++
    "\t.globl\tzap_add\n" ++
    "zap_add = crypto.addCertsFromSlice\n";

/// The same for macOS, with the function in a section of its own.
const macos_assembly =
    "\t.section\t__TEXT,__x,regular\n" ++
    "\t.p2align\t2\n" ++
    "\"_mem.eql(u8,//null;)\":                 ; @\"mem.eql(u8,//null;)\"\n" ++
    "Lfunc_begin0:\n" ++
    "\t.cfi_startproc\n" ++
    "\tret\n" ++
    "\t.cfi_endproc\n" ++
    "_crypto.addCertsFromSlice:              ; @crypto.addCertsFromSlice\n" ++
    "Lfunc_begin1:\n" ++
    "\t.cfi_startproc\n" ++
    "\tstp\tx29, x30, [sp, #-96]!          ; 16-byte Folded Spill\n" ++
    "\tsub\tsp, sp, #1, lsl #12            ; =4096\n" ++
    "\tsub\tsp, sp, #416\n" ++
    "Lloh0:\n" ++
    "\tadrp\tx8, __MergedGlobals@PAGE\n" ++
    "\tb.hi\t\"_mem.eql(u8,//null;)\"\n" ++
    "\t.loh AdrpAdd\tLloh0, Lloh0\n" ++
    "\tbrk\t#0x1\n" ++
    "\t.cfi_endproc\n";

test "assembly for Linux and macOS is read" {
    const gpa = std.testing.allocator;
    var last_line: []const u8 = "";
    var linux = try analyze(gpa, linux_assembly, &last_line);
    defer linux.deinit(gpa);
    try std.testing.expectEqual(1, linux.functions);
    try std.testing.expectEqual(1, linux.findings.items.len);
    try std.testing.expectFmt(
        "crypto.addCertsFromSlice\n    instruction 2, sub sp, sp, #416: gets 4512 bytes below the last touched address, past a guard of 4096",
        "{f}",
        .{linux.findings.items[0]},
    );

    var macos = try analyze(gpa, macos_assembly, &last_line);
    defer macos.deinit(gpa);
    try std.testing.expectEqual(2, macos.functions);
    try std.testing.expectEqual(2, macos.findings.items.len);
    for (macos.findings.items, [_]Problem{ .{ .beyond_guard = 4096 + 416 }, .other_stack_pointer_at_return }) |finding, problem| {
        try std.testing.expectEqualStrings("_crypto.addCertsFromSlice", finding.function);
        try std.testing.expectEqual(problem, finding.problem);
    }
}

test "a table is found under each of its names" {
    const code =
        "function:\n\t.cfi_startproc\n\tadrp\tx8, {s}\n\tldr\tx9, [x8, :lo12:{s}]\n\tbr\tx9\none:\n\tnop\n" ++
        "two:\n\tsub\tsp, sp, #1, lsl #12\n\tret\n\t.cfi_endproc\n" ++
        "first:\nsecond:\n\t.xword\tone\n\t.xword\ttwo\nbehind:\n\t.xword\t5\nalias = second\nalias_of_alias = alias\n";
    inline for (.{ "first", "second", "alias", "alias_of_alias" }) |name| {
        var last_line: []const u8 = "";
        var report = try analyze(std.testing.allocator, std.fmt.comptimePrint(code, .{ name, name }), &last_line);
        defer report.deinit(std.testing.allocator);
        try std.testing.expectEqual(2, report.findings.items.len);
        try std.testing.expectEqual(Problem{ .beyond_guard = 1024 + 4096 }, report.findings.items[0].problem);
        try std.testing.expectEqual(.other_stack_pointer_at_return, report.findings.items[1].problem);
    }
}

test "text that is not the assembly of functions is an error" {
    const start = "function:\n\t.cfi_startproc\n";
    const end = "\t.cfi_endproc\n";
    const Case = struct { AssemblyError, []const u8, []const u8 };
    for ([_]Case{
        .{ error.NoFunctions, "", "" },
        .{ error.NoFunctions, "\t.text\nfunction:\n", "" },
        .{ error.CodeOutsideOfFunction, start ++ "\tret\n" ++ end ++ "\tret\n", "\tret" },
        .{ error.CodeOutsideOfFunction, "error: no such file or directory\n" ++ "\tret\n", "\tret" },
        .{ error.UnexpectedLine, start ++ "size = 65536\n" ++ end, "size = 65536" },
        .{ error.UnexpectedLine, start ++ "alias = function\n" ++ end, "alias = function" },
        .{ error.UnexpectedLine, start ++ "1 2 3\n" ++ end, "1 2 3" },
        .{ error.UnexpectedLine, start ++ "0:\n" ++ end, "0:" },
        .{ error.UnexpectedLine, start ++ start ++ end, "\t.cfi_startproc" },
        // The end is missing.
        .{ error.UnexpectedLine, start ++ "\tret\n", "" },
    }) |case| {
        const failure, const text, const line = case;
        var last_line: []const u8 = "";
        try std.testing.expectError(failure, analyze(std.testing.allocator, text, &last_line));
        try std.testing.expectEqualStrings(line, last_line);
    }
}
