//! `Custom.ProviderProbe` — a test fixture: a memory manager that does what a
//! tracing collector does with its root provider (core ABI 1.3,
//! `docs/memory-manager-abi.md` section 4.8), and frees nothing.
//!
//! On every allocation it asks the provider for the roots of its heap, checks
//! the answer against what it can see itself, and reads every word of the
//! roots, as a conservative scan would. A wrong answer ends the program with
//! `provider-probe: heap N FAILED: ...` and status 97. Each heap reports once
//! which root classes it was given.
//!
//! The heap whose number is in PROVIDER_PROBE_REFUSE_HEAP refuses instead, so
//! `script_fixtures/run_gc_root_proof.sh` can see what a refused collection
//! ends. Heaps are numbered from 1 in the order of their creation.
//!
//! It declares BULK_OR_NEVER, so it is admitted for processes. The script also
//! builds a copy that declares TRACED: with concurrency off that one gets every
//! class the runtime provides, and with concurrency on it must be refused, like
//! any traced manager.

const std = @import("std");
const builtin = @import("builtin");

// ---------------------------------------------------------------------------
// ABI types, redeclared as every manager does (spec section 11.1.1).
// ---------------------------------------------------------------------------

const ZapMemoryManagerMetaV1 = extern struct {
    magic: u32,
    abi_major: u16,
    abi_minor: u16,
    size: u16,
    _reserved2: u16,
    desc_count: u32,
    declared_caps: u64,
    core_vtable_offset: u32,
    reserved: u32,
};

const ZapInitOptions = extern struct {
    size: u32,
    reserved: u32,
    root_provider: ?*const ZapRootProviderV1,
    stress_collection_stride: u32,
    _reserved_tail: u32,
};

const ZapRootRangeV1 = extern struct { low: usize, high: usize };

const ZapRootSetV1 = extern struct {
    size: u32,
    provided: u32,
    execution_stack: ZapRootRangeV1,
    image_globals: [*]const ZapRootRangeV1,
    image_global_count: usize,
    runtime_roots: [*]const ZapRootRangeV1,
    runtime_root_count: usize,
};

const ZapRootRefusal = enum(u32) {
    foreign_execution_context = 1,
    stack_pointer_outside_segment = 2,
    root_class_unavailable = 3,
    _,
};

const ZapRootProviderV1 = extern struct {
    size: u32,
    version: u16,
    _reserved: u16,
    resolve_roots: *const fn (manager_context: *anyopaque, roots: *ZapRootSetV1) callconv(.c) void,
    refuse: *const fn (manager_context: *anyopaque, reason: ZapRootRefusal) callconv(.c) noreturn,
};

/// The bits of `ZapRootSetV1.provided`.
const RootClass = enum(u5) { execution_stack, registers, image_globals, runtime_roots, list_and_map_buffers };

const ZapCapabilityDescV1 = extern struct {
    id: u32,
    version: u16,
    size: u16,
    flags: u32,
    vtable: *const anyopaque,
};

const ZapMemoryManagerCoreV1 = extern struct {
    abi_major: u16,
    abi_minor: u16,
    size: u32,
    declared_caps: u64,
    init: *const fn (?*const ZapInitOptions) callconv(.c) ?*anyopaque,
    deinit: *const fn (*anyopaque) callconv(.c) void,
    allocate: *const fn (*anyopaque, usize, u32) callconv(.c) ?[*]u8,
    deallocate: *const fn (*anyopaque, [*]u8, usize, u32) callconv(.c) void,
    get_capability_desc: *const fn (*anyopaque, u32) callconv(.c) ?*const ZapCapabilityDescV1,
};

const ZapMemorySection = extern struct {
    meta: ZapMemoryManagerMetaV1,
    core: ZapMemoryManagerCoreV1,
};

/// BULK_OR_NEVER. The script's TRACED copy has 0x4 here.
const DECLARED_CAPS: u64 = 0x0;

pub const zap_memory_section: ZapMemorySection = .{
    .meta = .{
        .magic = std.mem.readInt(u32, "ZMEM", builtin.target.cpu.arch.endian()),
        .abi_major = 1,
        .abi_minor = 3,
        .size = @sizeOf(ZapMemoryManagerMetaV1),
        ._reserved2 = 0,
        .desc_count = 0,
        .declared_caps = DECLARED_CAPS,
        .core_vtable_offset = @offsetOf(ZapMemorySection, "core"),
        .reserved = 0,
    },
    .core = .{
        .abi_major = 1,
        .abi_minor = 3,
        .size = @sizeOf(ZapMemoryManagerCoreV1),
        .declared_caps = DECLARED_CAPS,
        .init = init,
        .deinit = deinit,
        .allocate = allocate,
        .deallocate = deallocate,
        .get_capability_desc = getCapabilityDesc,
    },
};

// Only the driver's validation object carries the linker symbol; a binary
// binds every manager through its module's decl (see `Memory.ARC`).
comptime {
    if (builtin.output_mode == .Obj) @export(&zap_memory_section, .{
        .name = "zap_memory_section",
        .section = if (builtin.target.ofmt == .macho) "__DATA,__zapmem" else ".zapmem",
        .linkage = .weak,
    });
}

// ---------------------------------------------------------------------------
// The heap: page allocations, kept in a list until `deinit`.
// ---------------------------------------------------------------------------

const Block = struct { bytes: []u8, previous: ?*Block };

const Heap = struct {
    number: usize,
    provider: *const ZapRootProviderV1,
    refuses: bool,
    /// What the provider gave at the first allocation; null before it.
    provided: ?u32 = null,
    segment: ZapRootRangeV1 = .{ .low = 0, .high = 0 },
    blocks: ?*Block = null,

    fn fail(heap: *const Heap, comptime what: []const u8) noreturn {
        std.debug.print("provider-probe: heap {d} FAILED: {s}\n", .{ heap.number, what });
        std.c._exit(97);
    }
};

/// How many heaps exist so far. A writable global, so the image ranges must
/// hold it.
var heap_count = std.atomic.Value(usize).init(0);

pub fn init(options_or_null: ?*const ZapInitOptions) callconv(.c) ?*anyopaque {
    // Every `init` of the runtime carries the provider.
    const options = options_or_null orelse return null;
    if (options.size < @sizeOf(ZapInitOptions)) return null;
    const provider = options.root_provider orelse return null;
    if (provider.size < @sizeOf(ZapRootProviderV1) or provider.version != 1) return null;

    const heap = std.heap.page_allocator.create(Heap) catch return null;
    const number = heap_count.fetchAdd(1, .monotonic) + 1;
    const refusing_heap = std.c.getenv("PROVIDER_PROBE_REFUSE_HEAP");
    heap.* = .{
        .number = number,
        .provider = provider,
        .refuses = if (refusing_heap) |text| (std.fmt.parseInt(usize, std.mem.span(text), 10) catch 0) == number else false,
    };
    return heap;
}

pub fn deinit(context: *anyopaque) callconv(.c) void {
    const heap: *Heap = @ptrCast(@alignCast(context));
    var next = heap.blocks;
    while (next) |block| {
        next = block.previous;
        std.heap.page_allocator.free(block.bytes);
        std.heap.page_allocator.destroy(block);
    }
    std.heap.page_allocator.destroy(heap);
}

pub fn allocate(context: *anyopaque, size: usize, alignment: u32) callconv(.c) ?[*]u8 {
    const heap: *Heap = @ptrCast(@alignCast(context));
    resolveAndScan(heap);
    if (heap.refuses) heap.provider.refuse(context, .root_class_unavailable);

    if (alignment > std.heap.pageSize()) return null;
    const bytes = std.heap.page_allocator.alloc(u8, @max(size, 1)) catch return null;
    const block = std.heap.page_allocator.create(Block) catch return null;
    block.* = .{ .bytes = bytes, .previous = heap.blocks };
    heap.blocks = block;
    return bytes.ptr;
}

pub fn deallocate(_: *anyopaque, _: [*]u8, _: usize, _: u32) callconv(.c) void {}

pub fn getCapabilityDesc(_: *anyopaque, _: u32) callconv(.c) ?*const ZapCapabilityDescV1 {
    return null;
}

// ---------------------------------------------------------------------------
// The probe
// ---------------------------------------------------------------------------

noinline fn resolveAndScan(heap: *Heap) void {
    const no_ranges = [0]ZapRootRangeV1{};
    var roots = ZapRootSetV1{
        .size = @sizeOf(ZapRootSetV1),
        // The provider assigns the classes, whatever is in the set.
        .provided = std.math.maxInt(u32),
        .execution_stack = .{ .low = 0, .high = 0 },
        .image_globals = &no_ranges,
        .image_global_count = 0,
        .runtime_roots = &no_ranges,
        .runtime_root_count = 0,
    };
    heap.provider.resolve_roots(heap, &roots);

    if (has(roots, .registers)) heap.fail("the provider claims the registers, which are the manager's");
    if (has(roots, .execution_stack)) {
        const stack_pointer = @intFromPtr(&roots);
        const segment = roots.execution_stack;
        if (stack_pointer < segment.low or segment.high <= stack_pointer) heap.fail("the stack segment does not hold the stack pointer");
        // The stack of a process, or of the image, is one and the same
        // wherever the heap's owner runs.
        if (heap.segment.high != 0 and !std.meta.eql(heap.segment, segment)) heap.fail("the stack segment changed");
        heap.segment = segment;
        scan(.{ .low = std.mem.alignForward(usize, stack_pointer, @sizeOf(usize)), .high = segment.high });
    }
    if (has(roots, .image_globals)) {
        var holds_a_global = false;
        for (roots.image_globals[0..roots.image_global_count]) |range| {
            if (range.low <= @intFromPtr(&heap_count) and @intFromPtr(&heap_count) < range.high) holds_a_global = true;
            scan(range);
        }
        if (!holds_a_global) heap.fail("the image ranges miss a writable global");
    }
    if (!has(roots, .runtime_roots)) heap.fail("no runtime roots");
    for (roots.runtime_roots[0..roots.runtime_root_count]) |range| scan(range);

    if (heap.provided) |provided| {
        if (provided != roots.provided) heap.fail("the provided classes changed");
        return;
    }
    heap.provided = roots.provided;
    std.debug.print("provider-probe: heap {d}: execution_stack={s} image_globals={s} runtime_roots={d} list_and_map_buffers={s}\n", .{
        heap.number,
        if (has(roots, .execution_stack)) "yes" else "no",
        if (has(roots, .image_globals)) "yes" else "no",
        roots.runtime_root_count,
        if (has(roots, .list_and_map_buffers)) "yes" else "no",
    });
}

fn has(roots: ZapRootSetV1, class: RootClass) bool {
    return roots.provided & (@as(u32, 1) << @intFromEnum(class)) != 0;
}

/// Reads every word of `range`. A word outside mapped memory ends the program
/// with a segmentation fault.
fn scan(range: ZapRootRangeV1) void {
    var address = range.low;
    while (address + @sizeOf(usize) <= range.high) : (address += @sizeOf(usize)) {
        std.mem.doNotOptimizeAway(@as(*const volatile usize, @ptrFromInt(address)).*);
    }
}

// ---------------------------------------------------------------------------
// The refcount half of the manager interface. No program with this manager
// contains a refcount operation, so nothing reaches these.
// ---------------------------------------------------------------------------

const DeepWalk = *const fn (object: *anyopaque) callconv(.c) void;
const no_refcount = "Custom.ProviderProbe does not implement REFCOUNT_V1";

pub fn retain(_: *anyopaque, _: *anyopaque) callconv(.c) void {
    @panic(no_refcount);
}
pub fn release(_: *anyopaque, _: *anyopaque, _: ?DeepWalk) callconv(.c) void {
    @panic(no_refcount);
}
pub fn retainSized(_: *anyopaque, _: *anyopaque, _: usize, _: u32) callconv(.c) void {
    @panic(no_refcount);
}
pub fn releaseSized(_: *anyopaque, _: *anyopaque, _: usize, _: u32, _: ?DeepWalk) callconv(.c) void {
    @panic(no_refcount);
}
pub fn allocateRefcounted(_: *anyopaque, _: usize, _: u32) callconv(.c) ?[*]u8 {
    @panic(no_refcount);
}
pub fn refcountSized(_: *anyopaque, _: *anyopaque, _: usize, _: u32) callconv(.c) u32 {
    @panic(no_refcount);
}
pub inline fn refcountSlabClassIndex(comptime _: usize, comptime _: u32) ?u32 {
    return null;
}
pub inline fn allocateRefcountedClass(_: *anyopaque, comptime _: u32) ?[*]u8 {
    @panic(no_refcount);
}
pub inline fn retainSizedClass(_: *anyopaque, _: *anyopaque, comptime _: u32) void {
    @panic(no_refcount);
}
pub inline fn releaseSizedClass(_: *anyopaque, _: *anyopaque, comptime _: u32, _: ?DeepWalk) void {
    @panic(no_refcount);
}
pub inline fn refcountSizedClass(_: *anyopaque, _: *anyopaque, comptime _: u32) u32 {
    @panic(no_refcount);
}
