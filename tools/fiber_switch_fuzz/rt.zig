//! What a fuzzed program runs on: a fiber whose every suspension overwrites all registers and may move it to
//! another "thread", which is another block of thread-local variables behind the same OS thread's thread pointer.
const std = @import("std");
const builtin = @import("builtin");
const fiber = std.Io.fiber;
const linux = std.os.linux;

pub threadlocal var t0: u64 = 0;
pub threadlocal var t1: [3]u64 = @splat(0);
pub threadlocal var t2: u32 = 0;
const mac = builtin.os.tag == .macos;

var thread_pointers: [2]usize = undefined;
/// Where the variables of the second thread are.
var second: [3]usize = undefined;
var current: u1 = 0;
var counter: u32 = 0;
pub var pattern: u64 = 0;
pub var hash: u64 = 0;

/// macOS: the address of a thread-local variable comes from a function in its descriptor. The one below returns the
/// variable in the block of the current "thread". It leaves alone every register that the system's function does.
const Descriptor = extern struct { thunk: *const anyopaque, key: usize, offset: usize };
export var fuzz_block: usize = 0;
var blocks: [2][256]u8 align(64) = undefined;
fn thunk() callconv(.naked) void {
    asm volatile (
        \\adrp x16, _fuzz_block@PAGE
        \\ldr x16, [x16, _fuzz_block@PAGEOFF]
        \\ldr x17, [x0, #16]
        \\add x0, x16, x17
        \\cmp x16, x17
        \\mov x16, #0xbad
        \\mov x17, #0xbad
        \\ret
    );
}
fn descriptor(comptime symbol: []const u8) *Descriptor {
    return asm volatile ("adrp %[d], " ++ symbol ++ "@TLVPPAGE\nldr %[d], [%[d], " ++ symbol ++ "@TLVPPAGEOFF]"
        : [d] "=r" (-> *Descriptor));
}

fn threadPointer() usize {
    if (mac) return @intFromPtr(&blocks[0]);
    return asm volatile ("mrs %[tp], tpidr_el0" : [tp] "=r" (-> usize) :: .{ .memory = true });
}
noinline fn setThreadPointer(tp: usize) void {
    if (mac) {
        @as(*volatile usize, &fuzz_block).* = tp;
        asm volatile ("" ::: .{ .memory = true });
        return;
    }
    asm volatile ("msr tpidr_el0, %[tp]" :: [tp] "r" (tp) : .{ .memory = true });
}

// ---- identity of an address: 0 = first thread, 1 = second thread. Pure, so that it stops no optimization.
pub inline fn who0() u64 { return @intFromBool(@intFromPtr(&t0) == second[0]); }
pub inline fn who1() u64 { return @intFromBool(@intFromPtr(&t1) == second[1]); }
pub inline fn who2() u64 { return @intFromBool(@intFromPtr(&t2) == second[2]); }
pub noinline fn who0Call() u64 { return @intFromBool(@intFromPtr(&t0) == second[0]); }
pub noinline fn address0() *u64 { return &t0; }
pub inline fn whose(p: *const u64) u64 {
    const a = @intFromPtr(p);
    return @as(u64, @intFromBool(a == second[0])) | @as(u64, @intFromBool(a >= second[1] and a < second[1] + 24)) << 1;
}

pub inline fn b(condition: bool) u64 {
    return @intFromBool(condition);
}

// ---- suspension
var fiber_context: fiber.Context = undefined;
var scheduler_context: fiber.Context = undefined;
var main_context: fiber.Context = undefined;
var stacks: [2][512 * 1024]u8 align(16) = undefined;

pub inline fn suspendInline() void {
    _ = fiber.contextSwitch(&.{ .old = &fiber_context, .new = &scheduler_context });
}
pub noinline fn suspendCall() void {
    suspendInline();
}
pub noinline fn suspendIf(condition: bool) void {
    if (condition) suspendInline();
}

const overwrite = blk: {
    @setEvalBranchQuota(100_000);
    var s: []const u8 = "";
    for (0..31) |n| if (n != 1 and n != 3 and n != 29 and !(mac and n == 18)) { s = s ++ std.fmt.comptimePrint("mov x{d}, #{d}\n", .{ n, 0xb00 + n }); };
    for (0..32) |n| s = s ++ std.fmt.comptimePrint("movi v{d}.16b, #{d}\n", .{ n, 0x40 + n });
    if (builtin.cpu.has(.aarch64, .sve)) for (0..16) |n| { s = s ++ std.fmt.comptimePrint("pfalse p{d}.b\n", .{n}); };
    break :blk s ++ "cmp x3, x3\n";
};

/// The scheduler's switch: `contextSwitch`, but what it leaves in the registers is garbage.
fn switchLeavingGarbage(s: *const fiber.Switch) void {
    _ = asm volatile (
        \\ ldp x0, x2, [x1]
        \\ ldr x3, [x2, #16]
        \\ mov x4, sp
        \\ stp x4, fp, [x0]
        \\ adr x5, 0f
        \\ ldp x4, fp, [x2]
        \\ str x5, [x0, #16]
        \\ mov sp, x4
        \\
        ++ overwrite ++
        \\ br x3
        \\0:
        : [m] "={x1}" (-> *const fiber.Switch),
        : [s] "{x1}" (s),
        : fiber_clobbers);
}
const fiber_clobbers: std.builtin.assembly.Clobbers = blk: {
    var c = fiber.aarch64_clobbers;
    c.x1 = false;
    break :blk c;
};

fn schedulerMain() callconv(.c) noreturn {
    while (true) {
        current ^= @truncate(pattern >> @intCast(counter & 63));
        counter +%= 1;
        setThreadPointer(thread_pointers[current]);
        switchLeavingGarbage(&.{ .old = &scheduler_context, .new = &fiber_context });
    }
}

var body: *const fn () u64 = undefined;
var result: u64 = undefined;
fn fiberMain() callconv(.c) noreturn {
    while (true) {
        result = body();
        switchLeavingGarbage(&.{ .old = &fiber_context, .new = &main_context });
    }
}

fn contextOn(stack: []align(16) u8, entry: *const fn () callconv(.c) noreturn) fiber.Context {
    return .{ .sp = @intFromPtr(stack.ptr) + stack.len, .fp = 0, .pc = @intFromPtr(entry) };
}

pub inline fn log(x: u64) void { hash = (hash ^ x) *% 0x100000001b3; }
pub noinline fn logCall(x: u64) void { log(x); }

noinline fn resetVariables(n: u64) void {
    t0 = 1000 * n + 7;
    t1 = .{ 1000 * n + 11, 1000 * n + 13, 1000 * n + 17 };
    t2 = @intCast(1000 * n + 19);
}
noinline fn hashVariables() void {
    log(t0);
    for (t1) |x| log(x);
    log(t2);
}

pub fn run(f: *const fn () u64, new_pattern: u64) u64 {
    inline for (0..2) |n| { setThreadPointer(thread_pointers[n]); resetVariables(n + 1); }
    setThreadPointer(thread_pointers[0]);
    current = 0;
    counter = 0;
    hash = 0xcbf29ce484222325;
    pattern = new_pattern;
    body = f;
    fiber_context = contextOn(&stacks[0], &fiberMain);
    scheduler_context = contextOn(&stacks[1], &schedulerMain);
    _ = fiber.contextSwitch(&.{ .old = &main_context, .new = &fiber_context });
    log(result);
    log(counter);
    inline for (0..2) |n| { setThreadPointer(thread_pointers[n]); hashVariables(); }
    setThreadPointer(thread_pointers[0]);
    return hash;
}

var area: [64 * 1024]u8 align(4096) = undefined;
noinline fn addresses() [3]usize { return .{ @intFromPtr(&t0), @intFromPtr(&t1), @intFromPtr(&t2) }; }
pub fn init() void {
    if (mac) for ([_]*Descriptor{ descriptor("\"_rt.t0\""), descriptor("\"_rt.t1\""), descriptor("\"_rt.t2\"") }, 0..) |d, k| {
        d.thunk = &thunk;
        d.offset = 64 * k;
    };
    thread_pointers[0] = threadPointer();
    thread_pointers[1] = if (mac) @intFromPtr(&blocks[1]) else linux.tls.prepareArea(&area);
    setThreadPointer(thread_pointers[1]);
    second = addresses();
    setThreadPointer(thread_pointers[0]);
}

/// Prints one line without the standard library's buffered writers, which use thread-locals.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, fmt, args) catch unreachable;
    if (mac) _ = std.c.write(1, line.ptr, line.len) else _ = linux.write(1, line.ptr, line.len);
}
