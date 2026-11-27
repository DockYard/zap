//! `Custom.ForeignRc` — a TEST-FIXTURE third-party REFCOUNT_V1 v1.2 memory
//! manager with its OWN block format and its OWN relocation domain.
//!
//! ## Purpose: the P1-PROG-03a relocation-domain proof
//!
//! The O(1) region-move send (`Process.send_move` of a large flat List/Map)
//! detaches a container block from the sender's heap and adopts it, by
//! pointer, into the receiver's heap. That is sound only when both managers
//! write the SAME block format. `Memory.ARC` and `Memory.ORC` share the
//! first-party PageBlock format (`LargeHeader`, magic "ZMLG"); this manager
//! deliberately does NOT. It is a well-behaved, fully working refcounted
//! manager whose blocks carry a different header layout and magic, and it
//! attests its own relocation domain through the descriptor-only `RLOC`
//! capability (P1-PROG-03a spec §3.1).
//!
//! It is a PROVENANCE SENTINEL: `adopt_region` and `free_detached_region`
//! refuse any block that is not in this manager's format, and `adopt_region`
//! refuses any context this manager did not mint. Either refusal counts the
//! event and panics with `relocation-sentinel: foreign region`, so a region
//! that crossed into the wrong domain is a loud, attributable failure instead
//! of silent heap corruption. Every context teardown prints the manager's
//! cumulative counters (a STAT-like debug line) so the proof harness can
//! assert how many regions moved, were adopted, and were reclaimed as
//! orphans, and that no foreign block or context was ever seen.
//!
//! ## Block format
//!
//! Every allocation — small or large — is `[BlockHeader][payload]`, with the
//! header immediately before the payload pointer. Payloads up to
//! `SMALL_BLOCK_LIMIT` bytes come from the context's arena; larger payloads
//! are standalone `page_allocator` blocks linked into the context's page list
//! (so a killed process's teardown reclaims them), and only those are
//! relocatable. The header is the same SIZE as the PageBlock `LargeHeader`
//! and keeps its magic at offset 0, so a cross-format read on either side
//! lands on the other format's magic and fails its check deterministically —
//! never a read before the mapping.
//!
//! ## Self-contained convention (spec section 11.1.1)
//!
//! Imports only `std` and `builtin` and redeclares the ABI extern shapes
//! locally, like every manager the fork compiles standalone.

const std = @import("std");
const builtin = @import("builtin");

// ---------------------------------------------------------------------------
// ABI extern types — redeclared locally (spec section 11.1.1).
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
};

const ZapCapabilityDescV1 = extern struct {
    id: u32,
    version: u16,
    size: u16,
    flags: u32,
    vtable: *const anyopaque,
};

const ZapDeepWalkFn = *const fn (object: *anyopaque) callconv(.c) void;

const ZapRefcountCapabilityV1 = extern struct {
    retain: *const fn (ctx: *anyopaque, object: *anyopaque) callconv(.c) void,
    release: *const fn (ctx: *anyopaque, object: *anyopaque, deep_walk: ?ZapDeepWalkFn) callconv(.c) void,
    retain_sized: *const fn (ctx: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void,
    release_sized: *const fn (ctx: *anyopaque, object: *anyopaque, size: usize, alignment: u32, deep_walk: ?ZapDeepWalkFn) callconv(.c) void,
    allocate_refcounted: *const fn (ctx: *anyopaque, size: usize, alignment: u32) callconv(.c) ?[*]u8,
    refcount_sized: *const fn (ctx: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) u32,
    detach_region: *const fn (ctx: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) bool,
    adopt_region: *const fn (ctx: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void,
    free_detached_region: *const fn (object: *anyopaque) callconv(.c) void,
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

/// `ZapRelocationDomainIdV1` (P1-PROG-03a spec §3.1): a 128-bit
/// author-chosen constant; all-zero means "not relocation-admitted".
const ZapRelocationDomainIdV1 = extern struct {
    high: u64,
    low: u64,
};

/// `ZapRelocationCapabilityV1`: the descriptor-only `RLOC` vtable.
const ZapRelocationCapabilityV1 = extern struct {
    domain: ZapRelocationDomainIdV1,
};

comptime {
    const pointer_size: usize = @sizeOf(*const anyopaque);
    if (@sizeOf(ZapMemoryManagerMetaV1) != 32) @compileError(
        "custom foreign_rc: ZapMemoryManagerMetaV1 v1.0 must be exactly 32 bytes",
    );
    if (@sizeOf(ZapInitOptions) != 8) @compileError(
        "custom foreign_rc: ZapInitOptions v1.0 must be exactly 8 bytes",
    );
    if (@sizeOf(ZapCapabilityDescV1) != std.mem.alignForward(usize, 12, pointer_size) + pointer_size) @compileError(
        "custom foreign_rc: ZapCapabilityDescV1 must be its integer prefix plus one pointer",
    );
    if (@offsetOf(ZapMemoryManagerCoreV1, "get_capability_desc") != 16 + 4 * pointer_size) @compileError(
        "custom foreign_rc: ZapMemoryManagerCoreV1.get_capability_desc must be the fifth pointer slot",
    );
    if (@sizeOf(ZapRefcountCapabilityV1) != 9 * pointer_size) @compileError(
        "custom foreign_rc: ZapRefcountCapabilityV1 (v1.2) must be nine pointer slots wide",
    );
    if (@offsetOf(ZapRefcountCapabilityV1, "free_detached_region") != 8 * pointer_size) @compileError(
        "custom foreign_rc: ZapRefcountCapabilityV1.free_detached_region must be the ninth pointer slot",
    );
    if (@sizeOf(ZapRelocationCapabilityV1) != 16) @compileError(
        "custom foreign_rc: ZapRelocationCapabilityV1 must be exactly 16 bytes",
    );
}

// ---------------------------------------------------------------------------
// Manager constants
// ---------------------------------------------------------------------------

/// The name this manager reports in its sentinel diagnostics.
const MANAGER_NAME = "Custom.ForeignRc";

/// `ZMEM` FourCC magic in the target's native byte order (spec §3.4).
const ZMEM_MAGIC: u32 = switch (builtin.target.cpu.arch.endian()) {
    .little => 0x4D454D5A,
    .big => 0x5A4D454D,
};

const REFC_TAG: u32 = std.mem.readInt(u32, "REFC", builtin.target.cpu.arch.endian());
const RLOC_TAG: u32 = std.mem.readInt(u32, "RLOC", builtin.target.cpu.arch.endian());

/// REFCOUNTED (`REFCOUNT_V1`, bit 0): byte-identical to `Memory.ARC`.
const CAP_DECLARED_CAPS: u64 = 0x0000_0000_0000_0001;

const SECTION_NAME = switch (builtin.target.ofmt) {
    .elf => ".zapmem",
    .macho => "__DATA,__zapmem",
    .coff => ".zapmem",
    .wasm => ".zapmem",
    else => @compileError("custom foreign_rc: unsupported object format for .zapmem section"),
};

/// This manager's relocation domain: a random constant minted for THIS block
/// format (never derived from a name).
const RELOCATION_DOMAIN = ZapRelocationDomainIdV1{
    .high = 0xb659_0404_a99b_db43,
    .low = 0xe59c_6853_51c5_e1f8,
};

/// Block-format magic, at offset 0 of every `BlockHeader`. Deliberately not
/// the PageBlock "ZMLG" value.
const BLOCK_MAGIC: u32 = 0x5A46_5242; // "ZFRB": Zap Foreign Refcounted Block.

/// Context provenance magic: the first word of every context this manager's
/// `init` mints, cleared at `deinit`.
const CONTEXT_MAGIC: u64 = 0x464F_5245_4947_4E43; // "FOREIGNC"

/// Largest payload served from the context arena. Larger payloads are
/// standalone page blocks and the only relocatable ones (the same threshold
/// the first-party managers use, so the proof's 1000-element lists qualify).
const SMALL_BLOCK_LIMIT: usize = 4096;

const STORAGE_SMALL: u32 = 1;
const STORAGE_PAGE: u32 = 2;

// ---------------------------------------------------------------------------
// Block format
// ---------------------------------------------------------------------------

/// The header in front of every payload. Same size as the PageBlock
/// `LargeHeader`, different layout and magic (see the module doc).
const BlockHeader = extern struct {
    magic: u32,
    refcount: u32,
    /// Links in the owning context's page-block list (page storage only;
    /// null while a block is detached and in flight).
    previous: ?*BlockHeader,
    next: ?*BlockHeader,
    byte_length: usize,
    alignment: u32,
    storage: u32,
};

comptime {
    if (@offsetOf(BlockHeader, "magic") != 0) @compileError(
        "custom foreign_rc: the block magic must sit at offset 0",
    );
    if (@sizeOf(BlockHeader) != 16 + @sizeOf(usize) + 2 * @sizeOf(?*BlockHeader)) @compileError(
        "custom foreign_rc: BlockHeader must match the PageBlock LargeHeader size",
    );
}

/// Byte offset from a block's allocation base to its payload pointer.
inline fn leadingBytesFor(alignment: u32) usize {
    return std.mem.alignForward(usize, @sizeOf(BlockHeader), alignment);
}

inline fn blockHeaderOf(object: *anyopaque) *BlockHeader {
    const payload: [*]u8 = @ptrCast(object);
    return @ptrCast(@alignCast(payload - @sizeOf(BlockHeader)));
}

/// One process's private heap.
const ForeignRcContext = struct {
    context_magic: u64,
    small_arena: std.heap.ArenaAllocator,
    page_head: ?*BlockHeader,
};

// ---------------------------------------------------------------------------
// Sentinel counters (binary-wide, cumulative)
// ---------------------------------------------------------------------------

var live_context_count: std.atomic.Value(usize) = .init(0);
var region_detach_count: std.atomic.Value(usize) = .init(0);
var region_adopt_count: std.atomic.Value(usize) = .init(0);
var orphan_reclaim_count: std.atomic.Value(usize) = .init(0);
var foreign_region_count: std.atomic.Value(usize) = .init(0);
var foreign_context_count: std.atomic.Value(usize) = .init(0);

fn reportCounters() void {
    std.debug.print(
        "relocation-sentinel: " ++ MANAGER_NAME ++ " live_contexts={d} region_detaches={d} region_adopts={d} orphan_reclaims={d} foreign_regions={d} foreign_contexts={d}\n",
        .{
            live_context_count.load(.monotonic),
            region_detach_count.load(.monotonic),
            region_adopt_count.load(.monotonic),
            orphan_reclaim_count.load(.monotonic),
            foreign_region_count.load(.monotonic),
            foreign_context_count.load(.monotonic),
        },
    );
}

/// Refuse a block that is not in this manager's format during a relocation
/// operation (adopt or orphan reclaim): count it and fail loudly.
fn requireOwnFormatRegion(header: *const BlockHeader, comptime operation: []const u8) void {
    if (header.magic == BLOCK_MAGIC) return;
    _ = foreign_region_count.fetchAdd(1, .monotonic);
    reportCounters();
    @panic("relocation-sentinel: foreign region (" ++ MANAGER_NAME ++ " " ++ operation ++ " received a block of another format)");
}

/// Refuse a context this manager did not mint during a relocation operation.
fn requireOwnContext(context_pointer: *anyopaque, comptime operation: []const u8) *ForeignRcContext {
    const context: *ForeignRcContext = @ptrCast(@alignCast(context_pointer));
    if (context.context_magic == CONTEXT_MAGIC) return context;
    _ = foreign_context_count.fetchAdd(1, .monotonic);
    reportCounters();
    @panic("relocation-sentinel: foreign region (" ++ MANAGER_NAME ++ " " ++ operation ++ " called with a context it did not mint)");
}

/// Non-relocation paths: a block not in this format is plain corruption.
fn requireOwnFormatBlock(header: *const BlockHeader, comptime operation: []const u8) void {
    if (header.magic != BLOCK_MAGIC) @panic("custom.foreign_rc: " ++ operation ++ ": block is not in this manager's format");
}

// ---------------------------------------------------------------------------
// Block allocation
// ---------------------------------------------------------------------------

fn pageAlignment(alignment: u32) std.mem.Alignment {
    return .fromByteUnits(@max(alignment, @as(u32, @intCast(std.heap.page_size_min))));
}

fn smallAlignment(alignment: u32) std.mem.Alignment {
    return .fromByteUnits(@max(alignment, @as(u32, @alignOf(BlockHeader))));
}

fn linkPageBlock(context: *ForeignRcContext, header: *BlockHeader) void {
    header.previous = null;
    header.next = context.page_head;
    if (context.page_head) |old_head| old_head.previous = header;
    context.page_head = header;
}

fn unlinkPageBlock(context: *ForeignRcContext, header: *BlockHeader) void {
    if (header.previous) |previous| {
        previous.next = header.next;
    } else {
        context.page_head = header.next;
    }
    if (header.next) |next| next.previous = header.previous;
    header.previous = null;
    header.next = null;
}

fn allocateBlock(context: *ForeignRcContext, byte_length: usize, alignment: u32, initial_refcount: u32) ?[*]u8 {
    std.debug.assert(alignment > 0 and std.math.isPowerOfTwo(alignment));
    if (byte_length == 0) return null;
    const leading = leadingBytesFor(alignment);
    const total = std.math.add(usize, leading, byte_length) catch return null;
    const is_page_block = byte_length > SMALL_BLOCK_LIMIT;
    const base = if (is_page_block)
        std.heap.page_allocator.rawAlloc(total, pageAlignment(alignment), @returnAddress()) orelse return null
    else
        context.small_arena.allocator().rawAlloc(total, smallAlignment(alignment), @returnAddress()) orelse return null;
    const header: *BlockHeader = @ptrCast(@alignCast(base + leading - @sizeOf(BlockHeader)));
    header.* = .{
        .magic = BLOCK_MAGIC,
        .refcount = initial_refcount,
        .previous = null,
        .next = null,
        .byte_length = byte_length,
        .alignment = alignment,
        .storage = if (is_page_block) STORAGE_PAGE else STORAGE_SMALL,
    };
    if (is_page_block) linkPageBlock(context, header);
    return base + leading;
}

/// Return a page block's mapping to the OS. The header must already be
/// validated and unlinked.
fn releasePageMapping(header: *BlockHeader) void {
    const leading = leadingBytesFor(header.alignment);
    const total = leading + header.byte_length;
    const base: [*]u8 = @ptrFromInt(@intFromPtr(header) + @sizeOf(BlockHeader) - leading);
    const alignment = pageAlignment(header.alignment);
    header.magic = 0;
    std.heap.page_allocator.rawFree(base[0..total], alignment, @returnAddress());
}

fn freeBlock(context: *ForeignRcContext, header: *BlockHeader) void {
    requireOwnFormatBlock(header, "free");
    if (header.storage == STORAGE_PAGE) {
        unlinkPageBlock(context, header);
        releasePageMapping(header);
        return;
    }
    const leading = leadingBytesFor(header.alignment);
    const total = leading + header.byte_length;
    const base: [*]u8 = @ptrFromInt(@intFromPtr(header) + @sizeOf(BlockHeader) - leading);
    const alignment = smallAlignment(header.alignment);
    header.magic = 0;
    context.small_arena.allocator().rawFree(base[0..total], alignment, @returnAddress());
}

// ---------------------------------------------------------------------------
// Core vtable
// ---------------------------------------------------------------------------

fn foreignRcInit(options: ?*const ZapInitOptions) callconv(.c) ?*anyopaque {
    _ = options;
    const context = std.heap.page_allocator.create(ForeignRcContext) catch return null;
    context.* = .{
        .context_magic = CONTEXT_MAGIC,
        .small_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        .page_head = null,
    };
    _ = live_context_count.fetchAdd(1, .monotonic);
    return @ptrCast(context);
}

/// Wholesale-free the context: every live page block, then the arena, then
/// the context itself. Prints the cumulative sentinel counters.
fn foreignRcDeinit(context_pointer: *anyopaque) callconv(.c) void {
    const context: *ForeignRcContext = @ptrCast(@alignCast(context_pointer));
    std.debug.assert(context.context_magic == CONTEXT_MAGIC);
    while (context.page_head) |header| {
        requireOwnFormatBlock(header, "deinit");
        unlinkPageBlock(context, header);
        releasePageMapping(header);
    }
    context.small_arena.deinit();
    context.context_magic = 0;
    std.heap.page_allocator.destroy(context);
    _ = live_context_count.fetchSub(1, .monotonic);
    reportCounters();
}

fn foreignRcAllocate(context_pointer: *anyopaque, size: usize, alignment: u32) callconv(.c) ?[*]u8 {
    const context: *ForeignRcContext = @ptrCast(@alignCast(context_pointer));
    return allocateBlock(context, size, alignment, 0);
}

fn foreignRcDeallocate(context_pointer: *anyopaque, memory: [*]u8, size: usize, alignment: u32) callconv(.c) void {
    _ = alignment;
    if (size == 0) return;
    const context: *ForeignRcContext = @ptrCast(@alignCast(context_pointer));
    freeBlock(context, blockHeaderOf(memory));
}

fn foreignRcGetCapabilityDesc(context_pointer: *anyopaque, id: u32) callconv(.c) ?*const ZapCapabilityDescV1 {
    _ = context_pointer;
    if (id == REFC_TAG) return &refcount_descriptor;
    if (id == RLOC_TAG) return &relocation_descriptor;
    return null;
}

// ---------------------------------------------------------------------------
// REFCOUNT_V1 v1.2
// ---------------------------------------------------------------------------

/// Inline-header retain: the runtime keeps a 4-byte refcount at offset 0.
fn foreignRcRetain(context_pointer: *anyopaque, object: *anyopaque) callconv(.c) void {
    _ = context_pointer;
    const refcount: *u32 = @ptrCast(@alignCast(object));
    _ = @atomicRmw(u32, refcount, .Add, 1, .monotonic);
}

/// Inline-header release: on the zero transition `deep_walk` tears the cell
/// down (and frees it through `core.deallocate`).
fn foreignRcRelease(context_pointer: *anyopaque, object: *anyopaque, deep_walk: ?ZapDeepWalkFn) callconv(.c) void {
    _ = context_pointer;
    const refcount: *u32 = @ptrCast(@alignCast(object));
    const previous = @atomicRmw(u32, refcount, .Sub, 1, .acq_rel);
    std.debug.assert(previous > 0);
    if (previous == 1) {
        if (deep_walk) |walk| walk(object);
    }
}

fn foreignRcRetainSized(context_pointer: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void {
    _ = context_pointer;
    _ = alignment;
    if (size == 0) return;
    const header = blockHeaderOf(object);
    requireOwnFormatBlock(header, "retain_sized");
    _ = @atomicRmw(u32, &header.refcount, .Add, 1, .monotonic);
}

fn foreignRcReleaseSized(
    context_pointer: *anyopaque,
    object: *anyopaque,
    size: usize,
    alignment: u32,
    deep_walk: ?ZapDeepWalkFn,
) callconv(.c) void {
    _ = alignment;
    if (size == 0) return;
    const context: *ForeignRcContext = @ptrCast(@alignCast(context_pointer));
    const header = blockHeaderOf(object);
    requireOwnFormatBlock(header, "release_sized");
    const previous = @atomicRmw(u32, &header.refcount, .Sub, 1, .acq_rel);
    std.debug.assert(previous > 0);
    if (previous == 1) {
        if (deep_walk) |walk| walk(object);
        freeBlock(context, header);
    }
}

fn foreignRcAllocateRefcounted(context_pointer: *anyopaque, size: usize, alignment: u32) callconv(.c) ?[*]u8 {
    const context: *ForeignRcContext = @ptrCast(@alignCast(context_pointer));
    return allocateBlock(context, size, alignment, 1);
}

fn foreignRcRefcountSized(context_pointer: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) u32 {
    _ = context_pointer;
    _ = alignment;
    if (size == 0) return 0;
    const header = blockHeaderOf(object);
    requireOwnFormatBlock(header, "refcount_sized");
    return @atomicLoad(u32, &header.refcount, .acquire);
}

/// Sender side of the region move: unlink a page block from the sending
/// context so it is owned by no heap while in flight. Arena-backed (small)
/// blocks are not relocatable; the caller copies them instead.
fn foreignRcDetachRegion(context_pointer: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) bool {
    _ = alignment;
    if (size <= SMALL_BLOCK_LIMIT) return false;
    const context = requireOwnContext(context_pointer, "detach_region");
    const header = blockHeaderOf(object);
    requireOwnFormatBlock(header, "detach_region");
    if (header.storage != STORAGE_PAGE) return false;
    unlinkPageBlock(context, header);
    _ = region_detach_count.fetchAdd(1, .monotonic);
    return true;
}

/// Receiver side of the region move — the sentinel: only a block in this
/// format, adopted into a context this manager minted, is accepted.
fn foreignRcAdoptRegion(context_pointer: *anyopaque, object: *anyopaque, size: usize, alignment: u32) callconv(.c) void {
    _ = size;
    _ = alignment;
    const context = requireOwnContext(context_pointer, "adopt_region");
    const header = blockHeaderOf(object);
    requireOwnFormatRegion(header, "adopt_region");
    std.debug.assert(header.storage == STORAGE_PAGE);
    linkPageBlock(context, header);
    _ = region_adopt_count.fetchAdd(1, .monotonic);
}

/// Orphan reclaim for a detached block nobody adopted — the sentinel again:
/// only a block in this format is accepted. Context-free (the block is in no
/// context's list).
fn foreignRcFreeDetachedRegion(object: *anyopaque) callconv(.c) void {
    const header = blockHeaderOf(object);
    requireOwnFormatRegion(header, "free_detached_region");
    std.debug.assert(header.storage == STORAGE_PAGE);
    releasePageMapping(header);
    _ = orphan_reclaim_count.fetchAdd(1, .monotonic);
}

// ---------------------------------------------------------------------------
// Capability tables
// ---------------------------------------------------------------------------

const refcount_vtable: ZapRefcountCapabilityV1 = .{
    .retain = foreignRcRetain,
    .release = foreignRcRelease,
    .retain_sized = foreignRcRetainSized,
    .release_sized = foreignRcReleaseSized,
    .allocate_refcounted = foreignRcAllocateRefcounted,
    .refcount_sized = foreignRcRefcountSized,
    .detach_region = foreignRcDetachRegion,
    .adopt_region = foreignRcAdoptRegion,
    .free_detached_region = foreignRcFreeDetachedRegion,
};

const refcount_descriptor: ZapCapabilityDescV1 = .{
    .id = REFC_TAG,
    .version = 1,
    .size = @sizeOf(ZapRefcountCapabilityV1),
    .flags = 0,
    .vtable = @ptrCast(&refcount_vtable),
};

const relocation_vtable: ZapRelocationCapabilityV1 = .{ .domain = RELOCATION_DOMAIN };

const relocation_descriptor: ZapCapabilityDescV1 = .{
    .id = RLOC_TAG,
    .version = 1,
    .size = @sizeOf(ZapRelocationCapabilityV1),
    .flags = 0,
    .vtable = @ptrCast(&relocation_vtable),
};

// ---------------------------------------------------------------------------
// `.zapmem` section (spec §3.2)
// ---------------------------------------------------------------------------

const ZapMemorySection = extern struct {
    meta: ZapMemoryManagerMetaV1,
    core: ZapMemoryManagerCoreV1,
};

pub const zap_memory_section: ZapMemorySection = .{
    .meta = .{
        .magic = ZMEM_MAGIC,
        .abi_major = 1,
        .abi_minor = 1,
        .size = @sizeOf(ZapMemoryManagerMetaV1),
        ._reserved2 = 0,
        .desc_count = 0,
        .declared_caps = CAP_DECLARED_CAPS,
        .core_vtable_offset = @offsetOf(ZapMemorySection, "core"),
        .reserved = 0,
    },
    .core = .{
        .abi_major = 1,
        .abi_minor = 1,
        .size = @sizeOf(ZapMemoryManagerCoreV1),
        .declared_caps = CAP_DECLARED_CAPS,
        .init = foreignRcInit,
        .deinit = foreignRcDeinit,
        .allocate = foreignRcAllocate,
        .deallocate = foreignRcDeallocate,
        .get_capability_desc = foreignRcGetCapabilityDesc,
    },
};

// The linker symbol is emitted only for a standalone manager object (the
// driver's validation object); a compiler-driven binary binds the manager
// through this module's `zap_memory_section` decl (see `Memory.ARC`).
comptime {
    if (builtin.output_mode == .Obj) {
        @export(&zap_memory_section, .{ .name = "zap_memory_section", .section = SECTION_NAME, .linkage = .weak });
    }
}

// ---------------------------------------------------------------------------
// Uniform manager interface — the `pub` names the runtime's comptime dispatch
// calls when a manager is the manifest default. This fixture is selected per
// spawn, but keeps the full interface so it stays a complete manager.
// ---------------------------------------------------------------------------

pub const init = foreignRcInit;
pub const deinit = foreignRcDeinit;
pub const allocate = foreignRcAllocate;
pub const deallocate = foreignRcDeallocate;
pub const allocateRefcounted = foreignRcAllocateRefcounted;
pub const retain = foreignRcRetain;
pub const release = foreignRcRelease;
pub const retainSized = foreignRcRetainSized;
pub const releaseSized = foreignRcReleaseSized;
pub const refcountSized = foreignRcRefcountSized;
pub const detachRegion = foreignRcDetachRegion;
pub const adoptRegion = foreignRcAdoptRegion;
pub const freeDetachedRegion = foreignRcFreeDetachedRegion;
pub const getCapabilityDesc = foreignRcGetCapabilityDesc;
