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
//!
//! It takes for granted what a compiler sees to, and what no analysis of single
//! functions can show:
//!
//!   * a called function keeps the registers that the ABI says it keeps,
//!   * the index of a jump by a table is within the table, and the table holds
//!     where the jump leads, not the address of another table,
//!   * a function has the address of a place inside of a function only from a label
//!     of its own, not by arithmetic and not from another function,
//!   * `ret` finds the return address in `x30`, unless the function has just put
//!     something else there that did not come out of memory,
//!   * the program never gets to the end of a function: LLVM leaves out what comes
//!     behind `unreachable`,
//!   * what is written as data is not executed.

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
    /// It goes to the stack of another fiber, in a `fiber_switch`.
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
    /// instruction, or an end or a start of a function that does not fit, or a
    /// function without a name.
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
    /// `alias = symbol` or `alias = symbol+4`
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
            return .{ .alias = std.mem.cut(u8, text, " = ") orelse return .other };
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

/// An entry of a table: `.Ltmp1`, `.LBB1_2-.Ltmp3` or `(.LBB1_2-.LBB1_1)>>2`.
const Entry = struct {
    label: []const u8,
    /// Where the entry is a distance, from where, and by how much it is shifted.
    base: ?[]const u8,
    shift: u6,

    fn parse(text: []const u8) ?Entry {
        const inner = std.mem.cutPrefix(u8, text, "(");
        const distance, const shift = if (inner) |shifted|
            std.mem.cut(u8, shifted, ")>>") orelse return null
        else
            .{ text, "0" };
        const label = distance[0..nameLength(distance)];
        const base = if (label.len == distance.len) null else std.mem.cutPrefix(u8, distance[label.len..], "-") orelse return null;
        if (base == null and inner != null) return null;
        return .{ .label = label, .base = base, .shift = std.fmt.parseInt(u6, shift, 0) catch return null };
    }
};

const Assembly = struct {
    text: []const u8,
    functions: std.ArrayList(Body) = .empty,
    labels: std.StringHashMapUnmanaged(Label) = .empty,
    /// What stands behind other names: a name, or an expression.
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,

    const Body = struct {
        name: []const u8,
        instructions: std.ArrayList(Instruction) = .empty,
        /// Whether it may return to its caller.
        returns: bool = false,
    };

    const Label = union(enum) {
        /// It is in a function, in front of this instruction or at the end.
        code: struct { function: usize, index: usize },
        /// It names a function.
        function: usize,
        /// It names something else, which begins here in the text.
        data: usize,
    };

    /// Whether a directive between `.cfi_startproc` and `.cfi_endproc` puts nothing
    /// in the way of the instructions but perhaps `nop`.
    fn isHarmless(directive: Instruction) bool {
        // With a second operand, it is that which fills the space.
        if (std.mem.eql(u8, directive.mnemonic, ".p2align")) {
            const behind_first = std.mem.cutScalar(u8, directive.operands, ',') orelse return true;
            return std.mem.startsWith(u8, behind_first[1], " ,");
        }
        return std.mem.startsWith(u8, directive.mnemonic, ".cfi_") or
            isAny(directive.mnemonic, &.{ ".loc", ".file", ".size", ".tlsdesccall", ".loh" });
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
                    if (!startsWithAny(label, &.{ ".Lfunc_begin", "Lfunc_begin" })) name = label;
                },
                .alias => |alias| {
                    if (body != null) return error.UnexpectedLine;
                    try assembly.aliases.put(arena, alias[0], alias[1]);
                },
                .directive => |directive| if (std.mem.eql(u8, directive.mnemonic, ".cfi_startproc")) {
                    if (body != null or name.len == 0) return error.UnexpectedLine;
                    try assembly.labels.put(arena, name, .{ .function = assembly.functions.items.len });
                    body = try assembly.functions.addOne(arena);
                    body.?.* = .{ .name = name };
                    name = "";
                } else if (std.mem.eql(u8, directive.mnemonic, ".cfi_endproc")) {
                    body = null;
                } else if (body) |current| {
                    // Like `.inst` and `.word`, which no decoder has read.
                    if (!isHarmless(directive)) try current.instructions.append(arena, directive);
                } else if (std.mem.eql(u8, directive.mnemonic, ".inst")) return error.CodeOutsideOfFunction,
                .instruction => |instruction| {
                    const current = body orelse return error.CodeOutsideOfFunction;
                    try current.instructions.append(arena, instruction);
                },
                .other => if (body != null) return error.UnexpectedLine,
            }
        }
        if (body != null) return error.UnexpectedLine;
        if (assembly.functions.items.len == 0) return error.NoFunctions;

        var has_changed = true;
        while (has_changed) {
            has_changed = false;
            for (assembly.functions.items, 0..) |*function, number| {
                if (function.returns or !assembly.mayReturn(number)) continue;
                function.returns = true;
                has_changed = true;
            }
        }
        return assembly;
    }

    /// Whether a function may return, as far as that is known of the others. It
    /// needs a return, a jump through a register or one to a function that may
    /// return, or it runs on behind its end. Where that is behind a call, it does
    /// not come back: the return address is no longer the one of its caller.
    fn mayReturn(assembly: *const Assembly, number: usize) bool {
        const instructions = assembly.functions.items[number].instructions.items;
        if (instructions.len == 0) return true;
        for (instructions) |instruction| {
            const mnemonic = instruction.mnemonic;
            if (isAny(mnemonic, &.{ "ret", "br" })) return true;
            if (!isJump(mnemonic)) continue;
            const target = lastOperand(instruction.operands) orelse return true;
            switch (assembly.find(target) orelse return true) {
                .code => |code| if (code.function != number or code.index == instructions.len) return true,
                .function => |other| if (assembly.functions.items[other].returns) return true,
                .data => return true,
            }
        }
        const last = instructions[instructions.len - 1];
        return !isTrap(last) and !isAny(last.mnemonic, &.{ "b", "bl", "blr" });
    }

    /// What a name is another one for, or the name itself if it is none.
    fn withoutAlias(assembly: *const Assembly, name: []const u8) []const u8 {
        return assembly.withoutAlias(assembly.aliases.get(name) orelse return name);
    }

    /// What a name stands for, or null if it is not defined here.
    fn find(assembly: *const Assembly, name: []const u8) ?Label {
        return assembly.labels.get(assembly.withoutAlias(name));
    }
};

// ---------------------------------------------------------------------------
// Operands
// ---------------------------------------------------------------------------

/// `x0` to `x30` by their numbers, and the stack pointer.
const Register = u5;
const frame_pointer: Register = 29;
const return_address: Register = 30;
const stack_pointer: Register = 31;
const register_count = 32;
const RegisterSet = std.StaticBitSet(register_count);

/// The registers that a called function may change.
const changed_by_call: RegisterSet = registers: {
    var registers: RegisterSet = .initEmpty();
    registers.setRangeValue(.{ .start = 0, .end = 19 }, true);
    registers.set(return_address);
    break :registers registers;
};

/// The registers in which code can sign an address without naming the register.
const changed_unnamed: RegisterSet = registers: {
    var registers: RegisterSet = .initEmpty();
    registers.setRangeValue(.{ .start = 16, .end = 18 }, true);
    registers.set(return_address);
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
    if (operand.len == 0 or (operand[0] != 'x' and operand[0] != 'w')) return null;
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
            end += @max(nameLength(rest[end..]), 1);
        }
        operands.appendBounded(std.mem.trim(u8, rest[0..end], " ")) catch return null;
        rest = rest[@min(end + 1, rest.len)..];
    }
    return operands.items;
}

/// The last operand, which says where a jump leads.
fn lastOperand(text: []const u8) ?[]const u8 {
    var buffer: [16][]const u8 = undefined;
    const operands = splitOperands(text, &buffer) orelse return null;
    return if (operands.len == 0) null else operands[operands.len - 1];
}

// ---------------------------------------------------------------------------
// What an instruction does
// ---------------------------------------------------------------------------

/// `contextSwitch` in lib/std/Io/fiber.zig of the Zig fork. `x1` points to the
/// addresses of two contexts. The function stores its stack pointer, its frame
/// pointer and the address of a label in the first. Then it takes the same out of
/// the second, where another fiber stored it, and goes on there. The way back is
/// the same: the function goes on at its label, with the stack pointer and the
/// frame pointer that it had. The other registers hold anything then.
const fiber_switch = [_]Instruction{
    .{ .mnemonic = "ldp", .operands = "x0, x2, [x1]" },
    .{ .mnemonic = "ldr", .operands = "x3, [x2, #16]" },
    .{ .mnemonic = "mov", .operands = "x4, sp" },
    .{ .mnemonic = "stp", .operands = "x4, x29, [x0]" },
    .{ .mnemonic = "adr", .operands = "x5, " }, // and the label
    .{ .mnemonic = "ldp", .operands = "x4, x29, [x2]" },
    .{ .mnemonic = "str", .operands = "x5, [x0, #16]" },
    .{ .mnemonic = "mov", .operands = "sp, x4" },
    .{ .mnemonic = "br", .operands = "x3" },
};

/// The label at which a function goes on whose instructions begin with a fiber
/// switch, or null if they do not.
fn labelOfSwitch(function: *const Function, instructions: []const Instruction) ?usize {
    if (instructions.len < fiber_switch.len) return null;
    var resumption: ?usize = null;
    for (fiber_switch, instructions[0..fiber_switch.len]) |expected, instruction| {
        if (!std.mem.eql(u8, instruction.mnemonic, expected.mnemonic)) return null;
        const label = std.mem.cutPrefix(u8, instruction.operands, expected.operands) orelse return null;
        if (label.len != 0) resumption = switch (function.destination(label)) {
            .here => |index| index,
            .function, .data, .unknown => return null,
        };
    }
    return resumption;
}

/// What an instruction does to that which the analysis follows.
const Effect = union(enum) {
    sum: Sum,
    /// `add x9, x9, x10, lsl #2`
    addition: Addition,
    access: Access,
    computation: Computation,
    /// `cmp sp, x9`
    compare_with: Register,
    /// `adr x5, .Ltmp1`
    take_address: struct { target: Register, label: usize },
    /// A fiber switch begins, after which the function goes on at this label.
    switch_stack: usize,
    /// `bl foo` or `blr x3`
    call: struct { register: ?Register = null, returns: bool = true },
    system_call,
    jump: Jump,
    /// `br x3`
    jump_to_register: Register,
    /// `ret`, which jumps to the address in `x30`, or `ret x3`
    leave: Register,
    /// `brk`: execution ends.
    trap,
    /// It writes the stack pointer, and `sum` and `access` do not describe how.
    unbounded_move,
    /// `autiasp`, `hint #7` and others change an address in one of three registers
    /// that they do not name.
    unnamed_change,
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

    /// The sum with another length, unless that is rounded.
    fn plus(length: Length, other: Length) ?Length {
        if (other.rounding != 0) return null;
        return .{ .bytes = length.bytes +| other.bytes, .predicates = length.predicates +| other.predicates };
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
    /// The base and the index.
    address: RegisterSet = .initEmpty(),
    stored: RegisterSet = .initEmpty(),
    written: RegisterSet = .initEmpty(),
    /// Whether it loads whole addresses.
    loads_addresses: bool = false,
    /// The register to which the address may add an index.
    base: ?Register = null,
    /// Whether the access moves its base, if that is not the stack pointer.
    moves_base: bool = false,
};

/// `target` becomes the sum of two others, of which the second may be shifted or
/// extended.
const Addition = struct {
    target: Register,
    left: Register,
    right: Register,
    /// Null if it is not just shifted to the left.
    shift: ?i64,
};

/// Something else that is made of other registers goes into this register, or
/// into none that is followed.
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

/// Whether execution ends with an instruction. `brk #0xf000` is `@breakpoint()`,
/// behind which a debugger goes on.
fn isTrap(instruction: Instruction) bool {
    return std.mem.eql(u8, instruction.mnemonic, "brk") and !std.mem.eql(u8, instruction.operands, "#0xf000");
}

fn decode(function: *Function, index: usize) !Effect {
    if (labelOfSwitch(function, function.instructions[index..])) |label| return .{ .switch_stack = label };
    const instruction = function.instructions[index];
    const mnemonic = instruction.mnemonic;
    if (mnemonic[0] == '.') return .unknown_instruction;
    if (isTrap(instruction)) return .trap;
    var buffer: [16][]const u8 = undefined;
    const operands = splitOperands(instruction.operands, &buffer) orelse return .unknown_instruction;
    for (operands) |operand| if (operand.len == 0) return .unknown_instruction;

    if (decodeControlFlow(function, mnemonic, operands)) |effect| return effect;
    if (operands.len == 0 or std.mem.eql(u8, mnemonic, "hint")) {
        return if (isAny(mnemonic, &.{ "nop", "isb", "yield" })) .{ .computation = .{} } else .unnamed_change;
    }
    for (operands, 0..) |operand, number| {
        if (operand[0] == '[') return decodeAccess(mnemonic, operands, number);
    }
    if (std.mem.eql(u8, mnemonic, "cmp") and operands.len == 2 and std.mem.eql(u8, operands[0], "sp")) {
        if (wholeRegister(operands[1])) |other| return .{ .compare_with = other };
    }
    if (isAny(mnemonic, &.{ "cmp", "cmn", "ccmp", "ccmn", "tst" })) return .{ .computation = .{} };

    // An instruction without a memory operand writes at most its first operand,
    // but for `mrrs`, which reads a system register of 128 bits.
    if (std.mem.eql(u8, mnemonic, "mrrs")) return .unknown_instruction;
    const target = namedRegister(operands[0]);
    if (target) |register| {
        if (decodeSum(mnemonic, operands[1..])) |sum| {
            return .{ .sum = .{ .target = register, .base = sum.base, .length = sum.length } };
        }
        if (register == stack_pointer) return .unbounded_move;
        if (std.mem.eql(u8, mnemonic, "adr")) switch (function.destination(operands[operands.len - 1])) {
            .here => |label| return .{ .take_address = .{ .target = register, .label = label } },
            .function, .data => {},
            .unknown => return .{ .computation = .{ .target = register, .named = .unclear } },
        };
    }
    if (std.mem.eql(u8, mnemonic, "add")) if (decodeAddition(operands)) |addition| return .{ .addition = addition };

    var computation: Computation = .{ .target = target, .named = try function.sourceNamed(mnemonic, instruction.operands) };
    var reads_vector = false;
    for (operands[1..]) |operand| {
        if (namedRegister(operand)) |register| computation.operands.set(register);
        if (namesVector(operand)) reads_vector = true;
    }
    // `bfi` and `pacia` change only a part of their target, and so may others
    // that name no other register, like `movk`.
    const is_new = !startsWithAny(mnemonic, &.{ "bf", "pac", "aut" }) and
        (computation.operands.count() != 0 or reads_vector or isAny(mnemonic, &.{ "mov", "mrs", "cset", "csetm", "adr", "adrp" }));
    if (target != null and !is_new) computation.operands.set(target.?);
    return .{ .computation = computation };
}

/// Whether `operand` is a register for vectors or floating point, or a lane of
/// one: `d0`, `v0.s[0]`, `z3.b`.
fn namesVector(operand: []const u8) bool {
    return operand.len > 1 and std.mem.findScalar(u8, "vqdshbz", operand[0]) != null and std.ascii.isDigit(operand[1]);
}

/// Whether it is a jump that names its target.
fn isJump(mnemonic: []const u8) bool {
    return std.mem.eql(u8, mnemonic, "b") or control_flow.isConditionalBranch(mnemonic);
}

/// Null when execution goes on behind the instruction and nowhere else.
fn decodeControlFlow(function: *const Function, mnemonic: []const u8, operands: []const []const u8) ?Effect {
    if (std.mem.eql(u8, mnemonic, "bl")) {
        if (operands.len != 1 or function.destination(operands[0]) != .function) return .unknown_target;
        const label = function.assembly.find(operands[0]) orelse return .{ .call = .{} };
        return .{ .call = .{ .returns = function.assembly.functions.items[label.function].returns } };
    }
    if (std.mem.eql(u8, mnemonic, "svc")) return .system_call;
    if (std.mem.eql(u8, mnemonic, "ret") and operands.len == 0) return .{ .leave = return_address };
    if (isAny(mnemonic, &.{ "blr", "br", "ret" })) {
        if (operands.len != 1) return .unknown_target;
        const register = namedRegister(operands[0]) orelse return .unknown_target;
        if (mnemonic[0] == 'r') return .{ .leave = register };
        return if (std.mem.eql(u8, mnemonic, "br")) .{ .jump_to_register = register } else .{ .call = .{ .register = register } };
    }
    if (!isJump(mnemonic)) {
        // Branches with pointer authentication and those of newer processors,
        // which `control_flow` takes for ordinary instructions.
        return if (startsWithAny(mnemonic, &.{ "blra", "bra", "ret", "eret", "bc.", "cb" })) .unknown_instruction else null;
    }
    if (operands.len == 0) return .unknown_target;
    var jump: Jump = .{
        .target = switch (function.destination(operands[operands.len - 1])) {
            .here => |label| label,
            .function => null,
            .data, .unknown => return .unknown_target,
        },
        .is_conditional = !std.mem.eql(u8, mnemonic, "b"),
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

/// Reads `x9, x9, x10, lsl #2`.
fn decodeAddition(operands: []const []const u8) ?Addition {
    if (operands.len < 3) return null;
    return .{
        .target = wholeRegister(operands[0]) orelse return null,
        .left = namedRegister(operands[1]) orelse return null,
        .right = namedRegister(operands[2]) orelse return null,
        .shift = if (operands.len == 3) 0 else if (std.mem.cutPrefix(u8, operands[3], "lsl ")) |number| immediate(number) else null,
    };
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

    var access: Access = .{ .base = base };
    for (address) |part| if (namedRegister(part)) |register| access.address.set(register);
    var is_predicated = false;
    var others: RegisterSet = .initEmpty();
    for (operands, 0..) |operand, index| {
        if (index == memory_index) continue;
        if (operand[0] == 'p') is_predicated = true;
        // `cpyfp [x0]!, [x1]!, x2!` updates all three.
        if (namedRegister(std.mem.trim(u8, operand, "[]!"))) |register| others.set(register);
    }
    // Of other instructions, like `swp`, it is not known which they only write.
    const only_loads = startsWithAny(mnemonic, &.{ "ldr", "ldur", "ldp", "ldnp", "ldtr", "ldar", "ldap", "ldax", "ldx" });
    const only_stores = std.mem.startsWith(u8, mnemonic, "st");
    if (!only_loads) access.stored = others;
    if (!only_stores) access.written = others;
    // But an exclusive store, like `stlxr`, writes its first register.
    if (only_stores and std.mem.findScalar(u8, mnemonic, 'x') != null) if (namedRegister(operands[0])) |register| {
        access.stored.unset(register);
        access.written.set(register);
    };
    if (access.written.isSet(stack_pointer)) return .unbounded_move;
    access.loads_addresses = isAny(mnemonic, &.{ "ldr", "ldur", "ldp" }) and operands[0][0] == 'x';

    if (base != stack_pointer) {
        access.moves_base = writes_base_before or writes_base_after;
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
    /// How far it is above the stack pointer with which the function was entered,
    /// if that is known.
    height: ?Length = null,
    source: Source = .other,

    const unknown_depth = std.math.maxInt(i64);

    /// What a value is, as far as it tells where a jump to it leads. An address
    /// in the code of the function can only come from one of its labels.
    const Source = union(enum) {
        /// None of the following.
        other,
        /// The address of this label.
        label: usize,
        /// The page of this table, which is a part of its address.
        page: usize,
        /// The address of this table, perhaps with an index. That it is in the
        /// table is up to the code, like that of every jump by a table.
        table: usize,
        /// The distance of one of the labels in this table from its base.
        distance: usize,
        /// The address of one of the labels in this table.
        entry: usize,
        /// Computed from one of these in a way that no compiler does, or one of
        /// several, by the path taken.
        unclear,

        /// What a value is that is this or that.
        fn either(this: Source, that: Source) Source {
            return if (std.meta.eql(this, that)) this else .unclear;
        }
    };

    fn plus(value: Value, length: Length) Value {
        return .{
            .depth = if (value.depth == unknown_depth) unknown_depth else value.depth -| length.least(),
            .height = if (value.height) |height| height.plus(length) else null,
            .source = if (std.meta.eql(length, .{}) or value.source == .table) value.source else value.source.either(.other),
        };
    }
};

/// What holds at an instruction, whichever path leads there.
const State = struct {
    values: [register_count]Value,
    /// Whether it is behind a call to a function that never returns. Then it
    /// never comes to pass, and does not count where something else leads.
    is_dead: bool = false,

    const at_function_entry: State = state: {
        var state: State = .{ .values = @splat(.{}) };
        state.values[stack_pointer] = .{ .depth = greatest_depth_at_call, .height = .{} };
        break :state state;
    };

    fn hasEntryStackPointer(state: *const State) bool {
        return std.meta.eql(state.values[stack_pointer].height, .{});
    }

    fn overwrite(state: *State, registers: RegisterSet, value: Value) void {
        var iterator = registers.iterator(.{});
        while (iterator.next()) |register| state.values[register] = value;
    }

    fn sourceOfComputation(state: *const State, computation: Computation) Value.Source {
        var iterator = computation.operands.iterator(.{});
        while (iterator.next()) |register| {
            const operand = state.values[register].source;
            const is_known = switch (computation.named) {
                // `add x9, x9, :lo12:table` behind `adrp x9, table`
                .table => |number| std.meta.eql(operand, .{ .page = number }),
                else => operand == .other,
            };
            if (!is_known) return .unclear;
        }
        return computation.named;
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
        if (compared.height) |height| pointer.height = height;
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
    /// The data that its instructions name.
    tables: std.StringArrayHashMapUnmanaged(Table) = .empty,
    /// Whether something that leads into the function may have gone to memory,
    /// from where it could come back, other than in a fiber switch.
    stores_target: bool = false,
    /// The instructions, and the end, to which something else than the previous
    /// instruction leads.
    targets: []?*Target,
    /// The targets whose state changed since they were followed.
    pending: std.ArrayList(usize) = .empty,
    /// The instructions to which it has found a way.
    judged: std.DynamicBitSetUnmanaged,

    const Target = struct {
        /// What holds there, once something leads there.
        state: ?State = null,
        changes: usize = 0,
    };

    const Table = struct {
        /// The labels of the function that it names.
        labels: []const usize,
        /// Where its entries are distances, the label and the shift to go back.
        base: ?struct { label: usize, shift: u6 },
        /// Whether all its entries are the addresses of such labels, or else all
        /// their distances from the same base.
        is_regular: bool,
    };

    const Destination = union(enum) {
        /// This instruction of the function, or its end.
        here: usize,
        /// The start of a function, or something that is not defined here.
        function,
        /// Data, which begins here in the text.
        data: usize,
        /// The middle of another function, or what is not just a name.
        unknown,
    };

    /// Where an operand leads.
    fn destination(function: *const Function, operand: []const u8) Destination {
        const label = function.assembly.find(operand) orelse
            return if (isName(function.assembly.withoutAlias(operand))) .function else .unknown;
        return switch (label) {
            .code => |code| if (code.function == function.number) .{ .here = code.index } else .unknown,
            .function => .function,
            .data => |start| .{ .data = start },
        };
    }

    /// Notes that something may lead to a label.
    fn addTarget(function: *Function, label: usize) !void {
        if (function.targets[label] != null) return;
        function.targets[label] = try function.arena.create(Target);
        function.targets[label].?.* = .{};
    }

    /// What the names in the operands of an instruction say about its result.
    fn sourceNamed(function: *Function, mnemonic: []const u8, operands: []const u8) !Value.Source {
        var source: Value.Source = .other;
        var names: NameIterator = .{ .text = operands };
        while (names.next()) |name| {
            const start = switch (function.destination(name)) {
                .here, .unknown => return .unclear,
                .function => continue,
                .data => |start| start,
            };
            const number = try function.table(name, start);
            const table_named = function.tables.values()[number];
            if (table_named.labels.len == 0) continue;
            if (!table_named.is_regular or source != .other) return .unclear;
            source = if (std.mem.eql(u8, mnemonic, "adrp"))
                .{ .page = number }
            else if (isAny(mnemonic, &.{ "adr", "add" })) .{ .table = number } else return .unclear;
        }
        return source;
    }

    /// Reads the data that begins there in the assembly, as far as it names labels
    /// of the function, and returns its number.
    fn table(function: *Function, name: []const u8, start: usize) !usize {
        const known = try function.tables.getOrPut(function.arena, name);
        if (known.found_existing) return known.index;
        var labels: std.ArrayList(usize) = .empty;
        var found: Table = .{ .labels = &.{}, .base = null, .is_regular = true };
        var has_data = false;
        var lines = std.mem.splitScalar(u8, function.assembly.text[start..], '\n');
        while (lines.next()) |line| switch (Line.parse(line)) {
            .nothing => {},
            .label => if (has_data) break,
            .directive => |directive| {
                if (!isAny(directive.mnemonic, &.{
                    ".byte", ".hword", ".short", ".word",  ".long",  ".xword", ".quad",
                    ".zero", ".space", ".fill",  ".ascii", ".asciz",
                })) break;
                defer has_data = true;
                var names: NameIterator = .{ .text = directive.operands };
                while (names.next()) |named| switch (function.destination(named)) {
                    .here => |label| {
                        try labels.append(function.arena, label);
                        try function.addTarget(label);
                    },
                    .function, .data, .unknown => {},
                };
                const entry = Entry.parse(directive.operands) orelse {
                    found.is_regular = false;
                    continue;
                };
                var base: @TypeOf(found.base) = null;
                if (entry.base) |base_name| switch (function.destination(base_name)) {
                    .here => |label| base = .{ .label = label, .shift = entry.shift },
                    .function, .data, .unknown => found.is_regular = false,
                };
                if (function.destination(entry.label) != .here) found.is_regular = false;
                if (has_data and !std.meta.eql(base, found.base)) found.is_regular = false;
                found.base = base;
            },
            .alias, .instruction, .other => break,
        };
        found.labels = labels.items;
        known.value_ptr.* = found;
        return known.index;
    }

    /// What the sum of two registers is. That of the base of a table and one of
    /// its distances is the address of one of its labels.
    fn sourceOfSum(function: *const Function, state: *const State, addition: Addition) Value.Source {
        const left = state.values[addition.left].source;
        const right = state.values[addition.right].source;
        if (left == .label and right == .distance) {
            const base = function.tables.values()[right.distance].base.?;
            if (base.label == left.label and base.shift == addition.shift) return .{ .entry = right.distance };
        }
        if (left == .table and right == .other) return left;
        if (right == .table and left == .other) return right;
        return left.either(right).either(.other);
    }

    /// What an access loads.
    fn sourceLoaded(function: *const Function, state: *const State, access: Access) Value.Source {
        var table_read: ?usize = null;
        var iterator = access.address.iterator(.{});
        while (iterator.next()) |register| switch (state.values[register].source) {
            .other => {},
            .table => |number| if (access.base != null and register == access.base.?) {
                table_read = number;
            } else return .unclear,
            else => return .unclear,
        };
        const number = table_read orelse return .other;
        if (function.tables.values()[number].base != null) return .{ .distance = number };
        return if (access.loads_addresses) .{ .entry = number } else .unclear;
    }

    /// Records that `state` can hold at a target.
    fn enter(function: *Function, index: usize, state: *const State) !void {
        const target = function.targets[index].?;
        if (target.state == null or (target.state.?.is_dead and !state.is_dead)) {
            target.state = state.*;
        } else if (state.is_dead and !target.state.?.is_dead) {
            return;
        } else {
            const known = &target.state.?;
            const before = known.*;
            for (&known.values, &state.values, 0..) |*value, other, register| {
                if (other.depth > value.depth) {
                    const gives_up = register != stack_pointer and target.changes == patience;
                    value.depth = if (gives_up) Value.unknown_depth else other.depth;
                }
                if (!std.meta.eql(value.height, other.height)) value.height = null;
                value.source = value.source.either(other.source);
            }
            if (std.meta.eql(before, known.*)) return;
            target.changes = @min(target.changes + 1, patience);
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
        state.values[stack_pointer] = .{ .depth = value.depth, .height = value.height };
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
            .entry => |number| for (function.tables.values()[number].labels) |label| try function.enter(label, state),
            // Without a frame it goes on in another function, which returns for
            // this one.
            .other => if (function.stores_target or !state.hasEntryStackPointer()) {
                try function.find(index, .unknown_target, report);
            },
            .page, .table, .distance, .unclear => try function.find(index, .unknown_target, report),
        }
    }

    /// Follows the instructions from a target to where they lead. A `report` gets
    /// what is found on the way.
    fn follow(function: *Function, start: usize, report: ?*Report) !void {
        var state = function.targets[start].?.state.?;
        const values = &state.values;
        var compared: ?Register = null;

        for (function.effects[start..], start..) |effect, index| {
            if (index != start and function.targets[index] != null) return function.enter(index, &state);
            function.judged.set(index);
            const compared_before = compared;
            // Only a load or store that changes neither of the two may come
            // between a comparison and the jump that depends on it.
            const keeps_comparison = compared != null and effect == .access and effect.access.move_before == 0 and
                effect.access.move_after == 0 and !effect.access.written.isSet(compared.?);
            if (!keeps_comparison) compared = null;
            switch (effect) {
                .sum => |sum| {
                    const value = values[sum.base].plus(sum.length);
                    if (sum.target == stack_pointer) {
                        try function.moveStackPointer(index, &state, value, report);
                    } else values[sum.target] = value;
                },
                .switch_stack => |label| {
                    if (report) |found| found.moves.getPtr(.other_stack).* += 1;
                    function.judged.setRangeValue(.{ .start = index, .end = index + fiber_switch.len }, true);
                    for (values[0..stack_pointer], 0..) |*value, register| {
                        if (register != frame_pointer) value.* = .{};
                    }
                    return function.enter(label, &state);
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
                    var stored = access.stored.iterator(.{});
                    while (stored.next()) |register| {
                        if (values[register].source != .other) function.stores_target = true;
                    }
                    const loaded = function.sourceLoaded(&state, access);
                    if (access.moves_base) if (access.base) |base| {
                        const source = values[base].source;
                        values[base] = .{ .source = if (source == .table) source else source.either(.other) };
                    };
                    state.overwrite(access.written, .{ .source = loaded });
                    if (access.move_after != 0) {
                        try function.moveStackPointer(index, &state, values[stack_pointer].plus(.{ .bytes = access.move_after }), report);
                    }
                },
                .addition => |addition| values[addition.target] = .{ .source = function.sourceOfSum(&state, addition) },
                .computation => |computation| {
                    const source = state.sourceOfComputation(computation);
                    if (computation.target) |register| {
                        values[register] = .{ .source = source };
                    } else if (source != .other) {
                        function.stores_target = true;
                    }
                },
                .compare_with => |register| compared = register,
                .take_address => |taken| values[taken.target] = .{ .source = .{ .label = taken.label } },
                .call => |call| {
                    if (call.register) |register| if (values[register].source != .other) {
                        return function.find(index, .unknown_target, report);
                    };
                    try function.checkCall(index, &state, report);
                    values[stack_pointer].depth = @min(values[stack_pointer].depth, greatest_depth_at_call);
                    state.overwrite(changed_by_call, .{});
                    if (!call.returns) state.is_dead = true;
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
                .leave => |register| {
                    if (values[register].source == .other) return function.checkReturn(index, &state, report);
                    return function.jumpTo(index, values[register].source, &state, report);
                },
                .trap => return,
                .unbounded_move => try function.moveStackPointer(index, &state, .{}, report),
                .unnamed_change => state.overwrite(changed_unnamed, .{}),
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
    for (function.effects, 0..) |*effect, index| {
        effect.* = try decode(&function, index);
        switch (effect.*) {
            .jump => |jump| if (jump.target) |target| try function.addTarget(target),
            .take_address => |taken| try function.addTarget(taken.label),
            .switch_stack => |label| try function.addTarget(label),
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

/// The problems in a function. Each line of `code` is an instruction, a label or a
/// directive. Tables come behind `.cfi_endproc`.
fn findProblems(code: []const u8) ![]const Problem {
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
    const problems = try gpa.alloc(Problem, report.findings.items.len);
    for (problems, report.findings.items) |*problem, finding| problem.* = finding.problem;
    return problems;
}

fn expectProblems(expected: []const Problem, code: []const u8) !void {
    const problems = try findProblems(code);
    defer std.testing.allocator.free(problems);
    errdefer std.debug.print("in the function\n{s}\n", .{code});
    try std.testing.expectEqualDeep(expected, problems);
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
    // Not written by LLVM: a loop that ends elsewhere, and one that never ends.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-32]!
        \\sub x9, sp, #24, lsl #12
        \\loop:
        \\sub sp, sp, #1, lsl #12
        \\str xzr, [sp]
        \\cmp sp, x9
        \\b.eq end
        \\b loop
        \\end:
        \\add sp, sp, #24, lsl #12
        \\ldp x29, x30, [sp], #32
        \\ret
    );
    try expectProblems(&.{.{ .beyond_guard = 4096 + 16 }}, "stp x29, x30, [sp, #-32]!\nloop:\nsub sp, sp, #16\nb loop");
    // Each frame is found.
    try expectProblems(&.{ .{ .beyond_guard = 65536 }, .{ .beyond_guard = 65536 + 16 } },
        \\stp x29, x30, [sp, #-32]!
        \\sub sp, sp, #16, lsl #12
        \\sub sp, sp, #16
        \\sub sp, sp, #16, lsl #12
        \\brk #1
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
        "ld1b { z0.b - z3.b }, pn8/z, [sp]",
        "ldr z0, [sp, #1, mul vl]",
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
    // A callee has touched nothing that the caller could rely on, and takes
    // nothing away. Behind a problem, the analysis goes on as if all was well.
    try expectProblems(&.{.{ .beyond_guard = 1024 + 4096 }},
        \\stp x29, x30, [sp, #-16]!
        \\sub sp, sp, #1024
        \\bl other
        \\sub sp, sp, #1, lsl #12
        \\brk #1
    );
    try expectProblems(&.{}, "stp x29, x30, [sp, #-16]!\nbl other\nsub sp, sp, #1, lsl #12\nbrk #1");
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }}, "stp x29, x30, [sp, #-16]!\nsub sp, sp, #1040\nbl other\nbl other\nbrk #1");
    // The way to the end of the function also leads into the next one.
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }}, "stp x29, x30, [sp, #-16]!\nsub sp, sp, #1040\ncbz x0, end\nbrk #1\nend:");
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

test "a stack pointer that is not above an address may be below it" {
    // Not written by LLVM, all of them. Only `b.eq` would show how large the
    // frame is.
    try expectProblemsInEach(&.{.other_stack_pointer_at_return},
        \\stp x29, x30, [sp, #-32]!
        \\sub x9, sp, #24, lsl #12
        \\loop:
        \\sub sp, sp, #1, lsl #12
        \\str xzr, [sp]
        \\cmp sp, x9
    , &.{ "b.le end\nb loop", "b.ls end\nb loop", "b.gt loop", "b.hi loop" },
        \\end:
        \\add sp, sp, #24, lsl #12
        \\ldp x29, x30, [sp], #32
        \\ret
    );
    // Here it is 1040 bytes below it.
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }},
        \\stp x29, x30, [sp, #-32]!
        \\mov x9, sp
        \\sub sp, sp, #1040
        \\cmp sp, x9
        \\b.le there
        \\brk #1
        \\there:
        \\bl other
        \\brk #1
    );
    // And here it comes back to it.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-32]!
        \\mov x9, sp
        \\sub sp, sp, #2000
        \\loop:
        \\add sp, sp, #16
        \\cmp sp, x9
        \\b.ne loop
        \\bl other
        \\brk #1
    );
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
        std.fmt.comptimePrint(code, .{ "nop", "cmp wsp, w9", "b.le" }),
        std.fmt.comptimePrint(code, .{ "nop", "cmp sp, w9", "b.le" }),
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
        .{ "x0", "bl other", &.{.unbounded_move} },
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
    // The other registers keep what they have through the loop, and one that gets
    // deeper only a few times is still bounded.
    try expectProblems(&.{},
        \\stp x29, x30, [sp, #-16]!
        \\mov x29, sp
        \\mov x9, sp
        \\loop:
        \\sub x9, x9, #16
        \\cbnz x0, loop
        \\mov sp, x29
        \\mov x9, sp
        \\cbz x0, join
        \\sub x9, x9, #16
        \\cbz x1, join
        \\sub x9, x9, #16
        \\cbz x2, join
        \\sub x9, x9, #16
        \\join:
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
    // These leave it as it is.
    try expectProblemsInEach(&.{}, "stp x29, x30, [sp, #-16]!\nmov x29, sp", &.{
        "stp x29, x0, [x29, #8]",
        "str x9, [x29, x0]",
        "cmp x29, x9",
        "cmn x29, x9",
        "ccmp x29, x9, #0, eq",
        "ccmn x29, x9, #0, eq",
        "tst x29, x9",
        "cbz x29, there\nthere:",
        "fmov d0, x29",
        "mov x31, x9",
        "add x9, x10",
    }, "mov sp, x29\nbrk #1");
}

/// A fiber switch in a function that has a probed frame and goes on with it.
const function_with_switch =
    \\stp x29, x30, [sp, #-32]!
    \\mov x29, sp
    \\sub sp, sp, #1040
    \\str xzr, [sp]
    \\mov x19, sp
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

/// The code with other lines in place of one.
fn changed(comptime code: []const u8, comptime line: []const u8, comptime replacement: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const before, const behind = std.mem.cut(u8, code, line ++ "\n").?;
    return before ++ replacement ++ "\n" ++ behind;
}

test "a fiber switch leaves the stack as it is" {
    try expectProblems(&.{}, function_with_switch);
    // Not written by LLVM: of the other registers nothing is known behind it.
    try expectProblems(&.{ .unbounded_move, .other_stack_pointer_at_return }, comptime changed(function_with_switch, "mov sp, x29", "mov sp, x19"));
    // The function goes on where the switch says.
    try expectProblems(&.{ .other_stack_pointer_at_return, .unreachable_code }, comptime changed(function_with_switch, "adr x5, resumed", "adr x5, end") ++ "\nend:\nret");
}

test "what is not exactly a fiber switch is judged like other code" {
    // Not written by LLVM.
    inline for ([_]struct { []const u8, []const u8 }{
        .{ "ldp x0, x2, [x1]", "ldp x2, x0, [x1]" },
        .{ "ldr x3, [x2, #16]", "ldr x3, [x0, #16]" },
        .{ "mov x4, sp", "mov x4, x19" },
        .{ "stp x4, x29, [x0]", "stp x4, x29, [x2]" },
        .{ "adr x5, resumed", "adr x5, resumed+4" },
        .{ "adr x5, resumed", "adr x5, other" },
        .{ "adr x5, resumed", "adr x6, resumed" },
        .{ "ldp x4, x29, [x2]", "ldp x4, x29, [x0]" },
        .{ "str x5, [x0, #16]", "str x5, [x0, #24]" },
        .{ "mov sp, x4", "mov sp, x4\nnop" },
        .{ "br x3", "blr x3" },
    }) |change| {
        const problems = try findProblems(comptime changed(function_with_switch, change[0], change[1]));
        defer std.testing.allocator.free(problems);
        try std.testing.expect(problems.len != 0);
        try std.testing.expectEqual(.unbounded_move, problems[0]);
    }
    // A switch may be the last thing in a function.
    try expectProblems(&.{},
        \\resumed:
        \\bl other
        \\ldp x0, x2, [x1]
        \\ldr x3, [x2, #16]
        \\mov x4, sp
        \\stp x4, x29, [x0]
        \\adr x5, resumed
        \\ldp x4, x29, [x2]
        \\str x5, [x0, #16]
        \\mov sp, x4
        \\br x3
    );
    // A jump into the middle.
    const problems = try findProblems(comptime changed(function_with_switch, "mov x4, sp", "middle:\nmov x4, sp") ++ "\nbehind:\ncbz x0, middle\nret");
    defer std.testing.allocator.free(problems);
    try std.testing.expect(problems.len != 0);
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

/// A function that jumps to `x9`, which the lines at `[lines]` compute from the
/// table in `x8`. Its entries are whole addresses. Another jump leads to each
/// label, so that only the first one can be a finding.
const jump_by_addresses =
    \\{[enter]s}
    \\adrp x8, table
    \\add x8, x8, :lo12:table
    \\cbz x3, known
    \\{[lines]s}
    \\br x9
    \\known:
    \\ldr x9, [x8]
    \\br x9
    \\label:
    \\{[leave]s}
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
    \\mixed:
    \\.xword label
    \\.xword function
    \\numbered:
    \\.xword 5
    \\.xword label
    \\beside:
    \\.xword label+4
    \\shifted:
    \\.xword (label)>>2
;

/// The same with entries that are distances.
const jump_by_distances =
    \\{[enter]s}
    \\adrp x8, table
    \\add x8, x8, :lo12:table
    \\cbz x3, known
    \\base:
    \\{[lines]s}
    \\br x9
    \\known:
    \\adr x9, label
    \\ldrh w10, [x8]
    \\add x9, x9, x10, lsl #2
    \\br x9
    \\label:
    \\{[leave]s}
    \\ret
    \\another:
    \\b label
    \\.cfi_endproc
    \\table:
    \\.hword (label-label)>>2
    \\.hword (another-label)>>2
    \\second:
    \\.word label-base
    \\.word another-base
    \\mixed:
    \\.word label-base
    \\.word another-label
    \\outside:
    \\.word label-function
;

/// Expects these problems with a frame, and those without one, for each of the
/// `variants` of `code`.
fn expectJumps(comptime code: []const u8, with: []const Problem, without: []const Problem, comptime variants: []const []const u8) !void {
    @setEvalBranchQuota(100_000);
    inline for (variants) |lines| {
        const enter = "stp x29, x30, [sp, #-32]!";
        const leave = "ldp x29, x30, [sp], #32";
        try expectProblems(with, comptime std.fmt.comptimePrint(code, .{ .enter = enter, .lines = lines, .leave = leave }));
        try expectProblems(without, comptime std.fmt.comptimePrint(code, .{ .enter = "nop", .lines = lines, .leave = "nop" }));
    }
}

test "a jump leads to the labels of the table from which its address comes" {
    try expectJumps(jump_by_addresses, &.{}, &.{}, &.{
        "ldr x9, [x8, x0, lsl #3]",
        "ldr x9, [x8, w0, uxtw #3]",
        "add x7, x8, x0, lsl #3\nsub x7, x7, #296\nldr x9, [x7]",
        // Not written by LLVM, all that follow.
        "add x7, x0, x8\nldr x9, [x7]",
        "ldr x7, [x8], #8\nldr x9, [x8]",
        "ldur x9, [x8, #8]",
        "ldr x9, [x8, #8]!",
        "ldp x7, x9, [x8]",
        "ldr x7, [x8]\nmov x9, x7",
        "adr x7, second\nldr x9, [x7]",
        "adr x9, another",
        "adr x7, another\nmov x9, x7",
    });
    try expectJumps(jump_by_distances, &.{}, &.{}, &.{
        "adr x9, label\nldrh w10, [x8, x0, lsl #1]\nadd x9, x9, x10, lsl #2",
        "adr x9, base\nadr x7, second\nldrsw x10, [x7, x0, lsl #2]\nadd x9, x9, x10",
    });
}

test "a register that is filled from a vector keeps nothing of the address it held" {
    // A `switch` that goes round: `x9` held the target of the last jump, and the
    // next index is counted in a vector and comes back in `x9`.
    try expectProblemsInEach(&.{},
        \\adrp x8, table
        \\add x8, x8, :lo12:table
        \\again:
        \\adr x9, first
        \\ldrb w10, [x8, x0]
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\first:
        \\fmov d0, x1
        \\cnt v0.8b, v0.8b
        \\addv b0, v0.8b
    , &.{ "fmov x9, d0", "fmov w9, s0", "umov w9, v0.h[0]", "mov w9, v0.s[0]", "fcvtzs x9, d0", "lastb w9, p0, z0.b" },
        \\add x0, x9, #1
        \\b again
        \\last:
        \\ret
        \\.cfi_endproc
        \\table:
        \\.byte (first-first)>>2
        \\.byte (last-first)>>2
    );
}

test "a jump to an address of another origin leads to another function" {
    // That needs the stack pointer of the entry. Not written by LLVM, all but the
    // first two.
    try expectJumps(jump_by_addresses, &.{.unknown_target}, &.{}, &.{
        "ldr x9, [x0]",
        "adrp x9, other\nadd x9, x9, :lo12:other",
        "mov x9, x0",
        "mov x9, #16",
        "ldr x9, [sp, #16]",
        "adrp x9, function\nadd x9, x9, :lo12:function",
        // What was in the register before is gone.
        "ldr x9, [x8]\nmadd x9, x0, x1, x2",
        "ldr x9, [x8]\nmov x9, #16",
        "ldr x9, [x8]\nmrs x9, TPIDR_EL0",
        "ldr x9, [x8]\ncset x9, eq",
        "ldr x9, [x8]\ncsetm x9, eq",
        "ldr x9, [x8]\nadr x9, other",
        "ldr x9, [x8]\nadrp x9, other",
        "ldr x9, [x8]\nldr x9, [x0]",
        "ldr x9, [x8]\nbl other",
    });
}

test "a jump of which nothing says where it leads is a finding" {
    // Not written by LLVM, all of them. This one leads to a frame of 64 KiB, or
    // behind it.
    try expectProblems(&.{ .unknown_target, .unreachable_code },
        \\adr x9, second
        \\add x9, x9, x10, lsl #2
        \\br x9
        \\first:
        \\add sp, sp, #16, lsl #12
        \\second:
        \\sub sp, sp, #16, lsl #12
        \\str xzr, [sp]
        \\cbnz x0, first
        \\brk #1
    );
    try expectJumps(jump_by_addresses, &.{.unknown_target}, &.{.unknown_target}, &.{
        // The table, its page, and what is computed from an entry.
        "mov x9, x8",
        "ldr x9, [x0, x8]",
        "ldr w9, [x8]",
        "ldrsw x9, [x8]",
        "adrp x9, table",
        "adrp x7, table\nldr x9, [x7]",
        "add x7, x0, :lo12:table\nldr x9, [x7]",
        "adrp x7, second\nadd x7, x7, :lo12:table\nldr x9, [x7]",
        "adrp x7, table\nsub x7, x7, :lo12:table\nldr x9, [x7]",
        "ldr x7, second\nldr x9, [x7]",
        "ldr x7, [x8]\nldr x9, [x7]",
        "ldr x9, [x8]\nldr x7, [x9], #8",
        "ldr x9, [x8]\nadd x9, x9, #4",
        "ldr x9, [x8]\nadd x9, x9, x0",
        "ldr x9, [x8]\nadd x9, x0, x9",
        "ldr x9, [x8]\nmovk x9, #0, lsl #48",
        "ldr x9, [x8]\nincd x9",
        "ldr x9, [x8]\nbfi x9, x0, #60, #4",
        "ldr x9, [x8]\npacia x9, x0",
        "ldr x9, [x8]\nautia x9, x0",
        "ldr x9, [x8]\nadd w9, w9, w0",
        "mov w7, w8\nldr x9, [x7]",
        "add w7, w8, w0\nldr x9, [x7]",
        "ldr x7, [x8]\nldr x9, [x8, #8]\ncsel x9, x9, x7, eq",
        "lsl x7, x8, #1\nldr x9, [x7]",
        "sub x7, x8, x0\nldr x9, [x7]",
        "adr x7, second\nadd x7, x7, x8\nldr x9, [x7]",
        // One of two, by the path taken.
        "adr x9, label\ncbz x0, either\nadr x9, another\neither:\nnop",
        "cbz x0, either\nadr x8, second\neither:\nldr x9, [x8]",
        "ldr x9, [x0]\ncbz x0, either\nadr x9, another\neither:\nnop",
        // Behind a label, or at a distance from this instruction.
        "adr x9, label+4",
        "adr x9, #8",
        "adrp x9, label",
        "adr x9, label\nadd x9, x9, #4",
        "adr x9, label\nadd x9, x9, x0, lsl #2",
        "adr x9, label\nadr x7, another\ncsel x9, x9, x7, eq",
        // Tables that also have something else.
        "adr x7, mixed\nldr x9, [x7]",
        "adr x7, numbered\nldr x9, [x7]",
        "adr x7, beside\nldr x9, [x7]",
        "adr x7, shifted\nldr x9, [x7]",
    });
    try expectJumps(jump_by_distances, &.{.unknown_target}, &.{.unknown_target}, &.{
        "ldrh w9, [x8]",
        "adr x9, label\nldrh w10, [x8]\nadd x9, x9, x10",
        "adr x9, label\nldrh w10, [x8]\nadd x9, x9, x10, lsl #3",
        "adr x9, another\nldrh w10, [x8]\nadd x9, x9, x10, lsl #2",
        "adr x9, label\nldrh w10, [x8]\nadd x9, x10, x9, lsl #2",
        "ldrh w10, [x8]\nadd x9, x0, x10, lsl #2",
        "adr x9, label\nadr x7, second\nldrsw x10, [x7]\nadd x9, x9, x10",
        "adr x9, base\nadr x7, second\nldrsw x10, [x7]\nadd x9, x9, x10, sxtw",
        "adr x9, label\nldrh w10, [x8]\nadd x9, x9, x10, lsl #2\nadd x9, x9, x10, lsl #2",
        "adr x9, base\nadr x7, mixed\nldrsw x10, [x7]\nadd x9, x9, x10",
        "adr x9, label\nadr x7, mixed\nldrsw x10, [x7]\nadd x9, x9, x10",
        "adr x9, base\nadr x7, outside\nldrsw x10, [x7]\nadd x9, x9, x10",
    });
}

test "nothing goes on behind a call to a function that never returns" {
    // A labeled `switch` of which one case panics. The table stays in a register
    // that a function may change, because the other cases call none.
    const code =
        \\adrp x8, table
        \\add x8, x8, :lo12:table
        \\ldr x9, [x8, x0, lsl #3]
        \\br x9
        \\fails:
        \\bl fail
        \\goes_on:
        \\ldr x9, [x8, x1, lsl #3]
        \\br x9
        \\ends:
        \\ret
        \\.cfi_endproc
        \\table:
        \\.xword fails
        \\.xword goes_on
        \\.xword ends
        \\fail:
        \\.cfi_startproc
        \\{s}
        \\.cfi_endproc
        \\stop:
        \\.cfi_startproc
        \\mov x0, #1
        \\loop:
        \\bl exit
        \\b loop
        \\.cfi_endproc
        \\returns:
        \\.cfi_startproc
        \\ret
        \\.cfi_endproc
    ;
    inline for (.{ "bl abort", "blr x1", "brk #1", "b stop", "cbz x0, there\nbl stop\nthere:\nbl abort" }) |never_returns| {
        try expectProblems(&.{}, comptime std.fmt.comptimePrint(code, .{never_returns}));
    }
    // Of these functions it is not known, or not true.
    inline for (.{
        "cbz x0, there\nret\nthere:\nbl abort",
        "cbz x0, there\nbr x3\nthere:\nbl abort",
        "cbz x0, returns\nbl abort",
        "cbz x0, end\nbl abort\nend:\nnop",
        "cbz x0, end\nbl abort\nend:",
        "brk #0xf000",
        "b other",
        "b function",
        "b returns",
        "nop",
    }) |may_return| {
        try expectProblems(&.{.unknown_target}, comptime std.fmt.comptimePrint(code, .{may_return}));
    }
    // One that jumps into the middle of another function, or to data, is a finding
    // itself.
    inline for (.{ "b goes_on", "b table" }) |jump| {
        try expectProblems(&.{ .unknown_target, .unknown_target }, comptime std.fmt.comptimePrint(code, .{jump}));
    }
    try expectProblems(&.{ .unknown_target, .unknown_target, .unreachable_code }, std.fmt.comptimePrint(code, .{"b\nbl abort"}));
    // In Debug, code may still stand there, and only it may lead to some label. It
    // is judged like other code, but does not count where something else leads.
    try expectProblems(&.{},
        \\cbz x0, end
        \\stp x29, x30, [sp, #-16]!
        \\bl fail
        \\b only
        \\end:
        \\ret
        \\only:
        \\ldp x29, x30, [sp], #16
        \\b end
        \\.cfi_endproc
        \\fail:
        \\.cfi_startproc
        \\brk #1
        \\.cfi_endproc
    );
    for ([_][]const u8{ "cbz", "cbnz" }) |condition| for ([_][]const Problem{ &.{}, &.{.{ .beyond_guard = 65536 }} }, [_][]const u8{ "#16", "#16, lsl #12" }) |problems, length| {
        const dead = try std.fmt.allocPrint(std.testing.allocator,
            \\stp x29, x30, [sp, #-16]!
            \\{s} x0, end
            \\bl fail
            \\sub sp, sp, {s}
            \\end:
            \\ldp x29, x30, [sp], #16
            \\ret
            \\.cfi_endproc
            \\fail:
            \\.cfi_startproc
            \\brk #1
            \\.cfi_endproc
        , .{ condition, length });
        defer std.testing.allocator.free(dead);
        try expectProblems(problems, dead);
    };
    // It still needs the stack.
    try expectProblems(&.{.{ .too_deep_at_call = 1040 }},
        \\stp x29, x30, [sp, #-16]!
        \\sub sp, sp, #1040
        \\bl fail
        \\.cfi_endproc
        \\fail:
        \\.cfi_startproc
        \\brk #1
        \\.cfi_endproc
    );
}

test "a jump may lead to what the function stored" {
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
    inline for (.{
        "nop",
        "cmp x8, x9",
        "str x9, [x8]",
        // What was in the register before does not go to memory.
        "ldr x8, [x1]",
        "ldur x8, [x1, #8]",
        "ldp x8, x7, [x1]",
        "ldnp x8, x7, [x1]",
        "ldtr x8, [x1]",
        "ldar x8, [x1]",
        "ldapr x8, [x1]",
        "ldaxr x8, [x1]",
        "ldxr x8, [x1]",
        "stxr w8, x7, [x1]",
    }) |stores_nothing| try expectProblems(&.{}, comptime std.fmt.comptimePrint(code, .{stores_nothing}));
    inline for (.{
        "str x8, [x1]",
        "ldr x9, [x8]\nstp x3, x9, [x1]",
        "swp x8, x9, [x1]",
        "stxr w9, x8, [x1]",
        "stlxp w9, x7, x8, [x1]",
        "adrp x9, table\nstr x9, [x1]",
        "fmov d0, x8",
        "adr x9, label\nstr x9, [x1]",
        "adr x9, label\nstr x9, [x1]\ncbz x0, known",
    }) |stores| try expectProblems(&.{.unknown_target}, comptime std.fmt.comptimePrint(code, .{stores}));
    // `scheduler.ProcessContext.blocking` in the kernel, cut short. The label that
    // a fiber switch stores leads only to where the function goes on.
    try expectProblems(&.{}, comptime changed(function_with_switch, "ldp x29, x30, [sp], #32",
        \\cbz x0, end
        \\ldp x29, x30, [sp], #32
        \\br x1
        \\end:
        \\ldp x29, x30, [sp], #32
    ));
}

test "a return and a call through a register lead where it says" {
    // Not written by LLVM.
    for ([_][]const u8{ "adr x9, label\nret x9", "adr x30, label\nret", "adr x9, label\nbr x9" }) |jump| {
        const code = try std.mem.concat(std.testing.allocator, u8, &.{ jump, "\nlabel:\nsub sp, sp, #1, lsl #12\nbrk #1" });
        defer std.testing.allocator.free(code);
        try expectProblems(&.{.{ .beyond_guard = 1024 + 4096 }}, code);
    }
    try expectProblems(&.{}, "ldr x9, [x1]\nret x9");
    try expectProblems(&.{.other_stack_pointer_at_return}, "stp x29, x30, [sp, #-16]!\nldr x9, [x1]\nret x9");
    try expectProblems(&.{ .unknown_target, .unreachable_code }, "adr x9, label\nblr x9\nret\nlabel:\nret");
    try expectProblems(&.{}, "stp x29, x30, [sp, #-16]!\nldr x9, [x1]\nblr x9\nldp x29, x30, [sp], #16\nret");
}

test "a jump or a call into the middle of code is a finding" {
    // Not written by LLVM.
    for ([_][]const u8{ "b label+4", "b #8", "b.eq label+4", "cbz x0, label+4", "bl label", "bl label+4", "br label", "b", "bl", "br", "blr" }) |jump| {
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

test "a jump and a call lead only to the start of a function" {
    // The names come from module-level assembly.
    const code = "function:\n\t.cfi_startproc\n\t{s}\n\t.cfi_endproc\ndata:\n\t.word\t0xd14043ff\n" ++
        "alias = function\nalias_of_alias = alias\nmiddle = function+4\nother_middle = middle\nof_data = data\n";
    inline for (.{ "b\t", "bl\t" }) |jump| inline for (.{
        .{ "function", 0 }, .{ "alias", 0 },   .{ "alias_of_alias", 0 }, .{ "unknown", 0 },
        .{ "data", 1 },     .{ "of_data", 1 }, .{ "middle", 1 },         .{ "other_middle", 1 },
    }) |case| {
        const name, const findings = case;
        var last_line: []const u8 = "";
        var report = try analyze(std.testing.allocator, comptime std.fmt.comptimePrint(code, .{jump ++ name}), &last_line);
        defer report.deinit(std.testing.allocator);
        errdefer std.debug.print("{s}{s}\n", .{ jump, name });
        try std.testing.expectEqual(findings, report.findings.items.len);
        for (report.findings.items) |finding| try std.testing.expectEqual(.unknown_target, finding.problem);
    };
}

test "execution goes on behind a breakpoint" {
    // `if (x == 5) @breakpoint(); if (x == 6) @trap(); f();` for macOS.
    const code =
        \\stp x29, x30, [sp, #-16]!
        \\mov x29, sp
        \\cmp x0, #5
        \\b.eq breaks
        \\cmp x0, #6
        \\b.ne calls
        \\brk #0x1
        \\breaks:
        \\brk #0xf000
        \\calls:
        \\ldp x29, x30, [sp], #16
        \\b f
    ;
    try expectProblems(&.{}, code);
    try expectProblems(&.{.other_stack_pointer_at_return}, comptime changed(code, "brk #0xf000", "sub sp, sp, #16\nbrk #0xf000"));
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
        "mov w9, wsp\nmov sp, x9",
        "add x9, x10, #16\nmov sp, x9",
        "orr sp, x9, #0xfffffffffffffff0",
        "ldr sp, [x9]",
        "mov x9, #16\nmov sp, x9",
        "adr x9, other\nmov sp, x9",
        // These change a register that they do not name.
        "mov x30, sp\nautiasp\nmov sp, x30",
        "mov x17, sp\npacia1716\nmov sp, x17",
        "mov x16, sp\nhint #40\nmov sp, x16",
    }, "brk #1");
    // These change none.
    try expectProblemsInEach(&.{}, "stp x29, x30, [sp, #-16]!\nmov x16, sp", &.{ "nop", "isb", "yield", "dmb ish" }, "mov sp, x16\nbrk #1");
    // And the others leave these alone.
    try expectProblemsInEach(&.{}, "stp x29, x30, [sp, #-16]!", &.{ "mov x15, sp\nautiasp\nmov sp, x15", "mov x18, sp\nautiasp\nmov sp, x18" }, "brk #1");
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
    try expectProblems(&.{ .unreachable_code, .unreachable_code }, "cbz x0, end\nret\nmov x0, x1\nend:\nret\nmov x0, x1");
}

test "an instruction that is not known is a finding" {
    for ([_][]const u8{
        ".inst 0xd10043ff",
        ".word 2432713727",
        ".p2align 4, 0x91",
        ".p2align 4, 0x0, 8",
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
        "ldr x0, []",
        "ldr x0, [x1, a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p]",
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
    "\t.loc\t6 80 5\n" ++
    "\t.file\t7 \"/std\" \"mem.zig\"\n" ++
    "\t.p2align\t5, , 16\n" ++
    "\t.tlsdesccall current\n" ++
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

/// A function that jumps by the data at `{s}`, whose second label is a problem.
const function_with_data =
    "function:\n\t.cfi_startproc\n\tadrp\tx8, {s}\n\tadd\tx8, x8, :lo12:{s}\n\tldr\tx9, [x8]\n\tbr\tx9\none:\n\tnop\n" ++
    "two:\n\tsub\tsp, sp, #1, lsl #12\n\tret\n\t.cfi_endproc\n" ++
    "first:\nsecond:\n\t.xword\tone\n\t.xword\ttwo\n\t.size\tsecond, 16\nbehind:\n\t.xword\t5\n" ++
    "alias = second\nalias_of_alias = alias\nof_an_entry = second+8\n";

test "a function has the name in front of it" {
    // The second function calls the first one, which returns.
    const code =
        "my_func_beginning:\n.Lfunc_begin0:\n\t.cfi_startproc\n\tret\n\t.cfi_endproc\n" ++
        "func_beginner:\nLfunc_begin1:\n\t.cfi_startproc\n\tbl\tmy_func_beginning\n\tsub\tsp, sp, #1, lsl #12\n\tbrk\t#1\n\t.cfi_endproc\n";
    var last_line: []const u8 = "";
    var report = try analyze(std.testing.allocator, code, &last_line);
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(1, report.findings.items.len);
    try std.testing.expectEqualStrings("func_beginner", report.findings.items[0].function);
}

test "a table is found under each of its names" {
    inline for (.{ "first", "second", "alias", "alias_of_alias" }) |name| {
        var last_line: []const u8 = "";
        var report = try analyze(std.testing.allocator, std.fmt.comptimePrint(function_with_data, .{ name, name }), &last_line);
        defer report.deinit(std.testing.allocator);
        try std.testing.expectEqual(2, report.findings.items.len);
        try std.testing.expectEqual(Problem{ .beyond_guard = 1024 + 4096 }, report.findings.items[0].problem);
        try std.testing.expectEqual(.other_stack_pointer_at_return, report.findings.items[1].problem);
    }
    // Not under a name for something in it.
    var last_line: []const u8 = "";
    var report = try analyze(std.testing.allocator, comptime std.fmt.comptimePrint(function_with_data, .{ "of_an_entry", "of_an_entry" }), &last_line);
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(2, report.findings.items.len);
    try std.testing.expectEqual(.unknown_target, report.findings.items[0].problem);
    try std.testing.expectEqual(.unreachable_code, report.findings.items[1].problem);
}

test "a table ends where its data ends, and has nothing but entries" {
    const code =
        \\adr x8, table
        \\ldrsw x10, [x8, x0, lsl #2]
        \\adr x9, one
        \\add x9, x9, x10
        \\br x9
        \\one:
        \\nop
        \\two:
        \\ret
        \\.cfi_endproc
        \\table:
        \\{s}
    ;
    // For both systems, with what may come behind a table.
    inline for (.{
        ".byte one-one\n.byte two-one\n.size table, 2\n.p2align 2\nother:\n.word 5",
        ".hword one-one\n.hword two-one\n.section .rodata\n.word 5",
        ".word one-one\n.word two-one\n.text",
        ".short one-one\n.short two-one\nother:\n.quad 5",
        ".long one-one\n.long two-one",
    }) |table| try expectProblems(&.{}, comptime std.fmt.comptimePrint(code, .{table}));
    // An index could lead to what does not lead anywhere.
    inline for (.{ ".byte 5", ".hword 5", ".word 5", ".xword 5", ".short 5", ".long 5", ".quad 5", ".zero 4", ".space 4", ".fill 1, 4, 5", ".ascii \"5\"", ".asciz \"C:\\\\\"" }) |other| {
        try expectProblems(&.{ .unknown_target, .unreachable_code }, comptime std.fmt.comptimePrint(code, .{".word one-one\n.word two-one\n" ++ other}));
    }
}

test "the moves of the stack pointer are counted" {
    var last_line: []const u8 = "";
    var report = try analyze(std.testing.allocator, "function:\n\t.cfi_startproc\n" ++
        // Down three times, an access that moves nothing, up, to where it is, up.
        "\tstp\tx29, x30, [sp, #-32]!\n\tsub\tsp, sp, #16\n\tsub\tsp, sp, #16\n\tstr\tx0, [sp, #8]\n\tadd\tsp, sp, #32\n" ++
        "\tmov\tx9, sp\n\tmov\tsp, x9\n\tldp\tx29, x30, [sp], #32\n" ++
        // To the other stack, down to a problem, which does not count.
        "\tldp\tx0, x2, [x1]\n\tldr\tx3, [x2, #16]\n\tmov\tx4, sp\n\tstp\tx4, x29, [x0]\n\tadr\tx5, resumed\n" ++
        "\tldp\tx4, x29, [x2]\n\tstr\tx5, [x0, #16]\n\tmov\tsp, x4\n\tbr\tx3\nresumed:\n\tsub\tsp, sp, #2, lsl #12\n\tbrk\t#1\n" ++
        "\t.cfi_endproc\nempty:\n\t.cfi_startproc\n\t.cfi_endproc\n", &last_line);
    defer report.deinit(std.testing.allocator);
    try std.testing.expectEqual(1, report.functions);
    try std.testing.expectEqual(1, report.findings.items.len);
    try std.testing.expectEqual(3, report.moves.get(.down));
    try std.testing.expectEqual(3, report.moves.get(.up));
    try std.testing.expectEqual(1, report.moves.get(.other_stack));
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
        // A function without a name, which could take that of the one before.
        .{ error.UnexpectedLine, start ++ end ++ "\t.cfi_startproc\n" ++ end, "\t.cfi_startproc" },
        .{ error.CodeOutsideOfFunction, start ++ "\tret\n" ++ end ++ "raw:\n\t.inst\t0xd14043ff\n", "\t.inst\t0xd14043ff" },
        // The end is missing.
        .{ error.UnexpectedLine, start ++ "\tret\n", "" },
    }) |case| {
        const failure, const text, const line = case;
        var last_line: []const u8 = "";
        try std.testing.expectError(failure, analyze(std.testing.allocator, text, &last_line));
        try std.testing.expectEqualStrings(line, last_line);
    }
}
