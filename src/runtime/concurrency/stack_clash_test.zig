//! P0-14 — the fiber-stack clash boundary.
//!
//! `StackPool` hands every fiber one anonymous mapping with a single
//! PROT_NONE guard region at the low end (`stack_pool.zig`:
//! `guard_length = std.heap.pageSize()` — 16 KiB on aarch64-macos,
//! 4 KiB on Linux). Because stacks grow downward, that guard is the
//! ENTIRE isolation boundary between a fiber and whatever mapping sits
//! below it.
//!
//! Two facts turn that into a live memory-corruption primitive:
//!
//!   1. **Adjacent fiber stacks are contiguous.** Successive
//!      `acquire()` mappings from the same pool land back-to-back with
//!      a zero-byte gap (measured: eight successive 278528-byte
//!      mappings, gap 0 between each). So "the mapping below" is,
//!      routinely, the neighbouring fiber's live stack — not unmapped
//!      address space that would fault harmlessly.
//!
//!   2. **The code running on those stacks does not probe.** Because
//!      the fork denies stack probing on aarch64 entirely, a prologue
//!      may move SP past the guard in ONE instruction and then store.
//!      The guard is never touched, no fault occurs, and the store
//!      lands in the neighbour. The shipped concurrency-kernel object
//!      contains 22 such functions, headed by
//!      `crypto.tls.Server.init` at 557056 bytes — 34 guard pages in
//!      two `sub sp` instructions, immediately followed by a store —
//!      all reachable from fiber-executed code driven by REMOTE TLS
//!      handshake input.
//!
//! These cells prove the boundary by CONSTRUCTION rather than by
//! crashing: a canary is planted in the neighbour's stack and the
//! over-guard write is performed from a real fiber, so a pass means
//! "the guard stopped it" and a failure means "the canary changed" —
//! an observable, attributable clash rather than an ambiguous SIGSEGV.
//!
//! The admission cells cover the other half: a stack whose guard is
//! not provably PROT_NONE, or whose executing object carries no
//! recorded stack-check policy, must never enter service (INV-7,
//! INV-9). Absence of proof is a hard error, not a default-allow.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

const stack_pool = @import("stack_pool.zig");
const StackPool = stack_pool.StackPool;
const Stack = stack_pool.Stack;
const fiber_context = @import("fiber_context.zig");
const SchedulerContext = fiber_context.SchedulerContext;

/// The canary planted at the top of the LOW stack — the bytes an
/// over-guard write from the HIGH stack lands on. A recognizable,
/// non-zero, non-poison value so a partial overwrite is still obvious.
const canary_value: u64 = 0xDEADBEEFCAFEF00D;

/// What the clash writes. Distinct from the canary and from the Debug
/// poison byte so the failure message can say what happened.
const clash_value: u64 = 0x4141414141414141;

/// Two stacks acquired from the same pool, ordered by address, with
/// the byte gap between them.
const AdjacentStacks = struct {
    low: Stack,
    high: Stack,
    gap_bytes: usize,
};

/// How many stacks to acquire while looking for an adjacent pair. The
/// audit measured EIGHT successive `StackPool`-shape mappings with a
/// zero-byte gap between every one, so a batch this size finds an
/// adjacent pair essentially always. Scanning a batch rather than
/// trusting one pair matters: a single non-adjacent pair would make
/// the clash cells SKIP, and a security cell that can silently vanish
/// is no cell at all.
const adjacency_search_batch = 8;

/// Stacks acquired while searching, with the chosen pair identified by
/// index so the caller can release every one exactly once.
const AdjacencySearch = struct {
    acquired: [adjacency_search_batch]Stack,
    acquired_count: usize,
    pair: ?AdjacentStacks,

    fn releaseAll(self: *AdjacencySearch, pool: *StackPool) void {
        // Release in reverse acquisition order so the free list ends up
        // in the same LIFO shape the pool started with.
        var index = self.acquired_count;
        while (index > 0) {
            index -= 1;
            pool.release(self.acquired[index]);
        }
        self.acquired_count = 0;
    }
};

/// Acquire a batch of stacks and return the first pair the OS placed
/// back-to-back (gap 0), ordered by address. `pair` is null only if
/// the whole batch came back with gaps — the clash cells then skip
/// rather than assert on an accident of the address space, since the
/// pool cannot force adjacency and a non-adjacent pair proves nothing
/// either way.
///
/// The caller MUST call `releaseAll` — every acquired stack is owned
/// by the search, including the ones that did not form the pair.
fn searchForAdjacentPair(pool: *StackPool) !AdjacencySearch {
    var search = AdjacencySearch{
        .acquired = undefined,
        .acquired_count = 0,
        .pair = null,
    };
    errdefer search.releaseAll(pool);

    while (search.acquired_count < adjacency_search_batch) {
        search.acquired[search.acquired_count] = try pool.acquire();
        search.acquired_count += 1;
    }

    // Sort by base address so "adjacent" is a property of the address
    // space rather than of acquisition order.
    var ordered = search.acquired;
    std.mem.sort(Stack, ordered[0..], {}, struct {
        fn lessThan(_: void, left: Stack, right: Stack) bool {
            return @intFromPtr(left.mapping.ptr) < @intFromPtr(right.mapping.ptr);
        }
    }.lessThan);

    var index: usize = 0;
    while (index + 1 < ordered.len) : (index += 1) {
        const low = ordered[index];
        const high = ordered[index + 1];
        const low_end = @intFromPtr(low.mapping.ptr) + low.mapping.len;
        const high_base = @intFromPtr(high.mapping.ptr);
        if (high_base < low_end) continue; // overlapping is impossible; be defensive
        const gap = high_base - low_end;
        if (gap != 0) continue;
        search.pair = .{ .low = low, .high = high, .gap_bytes = gap };
        return search;
    }
    return search;
}

test "P0-14: adjacent fiber stacks are contiguous, so the guard carries the whole boundary" {
    // INV-10 — adjacency is EXPECTED, not exceptional. This cell does
    // not assert a defect; it records the premise the clash cells rest
    // on, so a future allocator change that introduced inter-stack
    // gaps would be noticed here rather than silently weakening the
    // clash tests into no-ops.
    var pool = StackPool.init(.{ .usable_size = 256 * 1024 });
    defer pool.deinit();

    var search = try searchForAdjacentPair(&pool);
    defer search.releaseAll(&pool);

    const pair = search.pair orelse {
        std.debug.print(
            "\n=== P0-14: no adjacent pair among {d} stacks ===\n" ++
                "the clash cells cannot demonstrate cross-fiber corruption on this run.\n",
            .{search.acquired_count},
        );
        return error.SkipZigTest;
    };
    try testing.expectEqual(@as(usize, 0), pair.gap_bytes);

    // The high stack's guard region is the LAST thing between the two:
    // its low end is exactly the low stack's high end.
    try testing.expectEqual(
        @intFromPtr(pair.low.mapping.ptr) + pair.low.mapping.len,
        @intFromPtr(pair.high.guard().ptr),
    );
}

/// What a clash probe does and what it observed. Lives on the test's
/// own stack (never the fiber's), so the fiber can report through it
/// even as it corrupts memory.
const ClashProbe = struct {
    /// Byte offset BELOW the high stack's usable base at which to
    /// write. `guard_length + 64` clears the whole guard and lands 64
    /// bytes into the neighbour — exactly where the canary is.
    write_offset_below_usable: usize,
    /// The high stack the fiber runs on.
    target_stack: Stack,
    /// Set by the fiber immediately before the over-guard store, so a
    /// fault is attributable to the store rather than to setup.
    reached_store: bool = false,
    /// Set by the fiber after the store returned — i.e. NO fault. This
    /// is the defect signal: the guard did not stop the write.
    store_completed: bool = false,
};

/// A REAL fiber entry (driven by `fiber_context.init` +
/// `resumeFiber`, on a pooled guard-paged stack) that performs a
/// single over-guard write.
///
/// This deliberately does NOT recurse to grow the stack: recursion
/// would touch every page on the way down and hit the guard by
/// accident, which proves only that a guard exists. The whole point of
/// the defect is the SKIPPED pages — a prologue that jumps the guard
/// in one step, exactly as `crypto.tls.Server.init` does with its
/// 34-page `sub sp`. A single far store models that precisely.
fn overGuardWriteEntry(execution: *fiber_context.FiberExecution, argument: ?*anyopaque) void {
    _ = execution;
    const probe: *ClashProbe = @ptrCast(@alignCast(argument.?));

    const usable_base = @intFromPtr(probe.target_stack.usable().ptr);
    const write_address = usable_base - probe.write_offset_below_usable;
    const write_target: *volatile u64 = @ptrFromInt(write_address);

    probe.reached_store = true;
    write_target.* = clash_value;
    probe.store_completed = true;
}

test "P0-14: an over-guard write from a fiber must fault, never reach the neighbour" {
    // RED-5. The canary sits at `low.top() - 64`: the highest bytes of
    // the LOW stack, which is where a downward-growing HIGH stack
    // lands once it steps past its guard.
    //
    // Post-fix this cell passes because the write never happens: a
    // probed prologue touches the guard page first and the process
    // takes a guard fault, which the runtime reports as a fiber stack
    // overflow rather than corrupting a neighbour. Pre-fix the store
    // completes silently and the canary flips.
    var pool = StackPool.init(.{ .usable_size = 256 * 1024 });
    defer pool.deinit();

    var search = try searchForAdjacentPair(&pool);
    defer search.releaseAll(&pool);
    const pair = search.pair orelse return error.SkipZigTest;

    // Plant the canary in the LOW stack's highest bytes.
    const canary_address = pair.low.top() - 64;
    const canary_slot: *volatile u64 = @ptrFromInt(canary_address);
    canary_slot.* = canary_value;

    // The write lands 64 bytes below the HIGH stack's usable base,
    // i.e. `guard_length + 64` below it — clear of the entire guard
    // and squarely on the canary.
    var probe = ClashProbe{
        .write_offset_below_usable = pair.high.guard_length + 64,
        .target_stack = pair.high,
    };
    try testing.expectEqual(canary_address, @intFromPtr(pair.high.usable().ptr) - probe.write_offset_below_usable);

    // Run it on a REAL fiber: the defect is about code executing with
    // a fiber's SP on a pooled stack, not about a raw pointer write
    // from the test's own stack.
    var clash_pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer clash_pool.deinit();
    var clash_fiber = try fiber_context.init(&clash_pool, overGuardWriteEntry, &probe);
    var scheduler = SchedulerContext{};
    _ = fiber_context.resumeFiber(&scheduler, &clash_fiber);

    try testing.expect(probe.reached_store);

    if (probe.store_completed and canary_slot.* != canary_value) {
        std.debug.print(
            "\n=== P0-14 CROSS-FIBER STACK CLASH ===\n" ++
                "a fiber wrote {d} bytes below its usable base (guard is {d} bytes)\n" ++
                "and the write landed in the ADJACENT fiber's live stack:\n" ++
                "  canary at 0x{x}: 0x{x} -> 0x{x}\n" ++
                "no fault, no panic, no diagnostic.\n",
            .{
                probe.write_offset_below_usable,
                pair.high.guard_length,
                canary_address,
                canary_value,
                canary_slot.*,
            },
        );
        return error.TestUnexpectedResult;
    }

    // Either the store faulted (the guard did its job) or it completed
    // without touching the canary. Only the first is acceptable: a
    // completed store means the guard was cleared.
    if (probe.store_completed) {
        std.debug.print(
            "\n=== P0-14: an over-guard store COMPLETED without faulting ===\n" ++
                "the guard region did not stop a write {d} bytes below the usable base.\n",
            .{probe.write_offset_below_usable},
        );
        return error.TestUnexpectedResult;
    }

    try testing.expectEqual(canary_value, canary_slot.*);
}

test "P0-14: a fiber-deep native frame must not reach the neighbour's stack" {
    // RED-6 in the shape the kernel can express directly. The frames
    // that make this a REMOTE-attacker problem are the TLS handshake
    // path's (`crypto.tls.Server.init`, 557056 bytes = 34 guard
    // pages); here the same geometry is exercised with an explicit
    // multi-guard-page step so the cell is hermetic and deterministic.
    //
    // The step size is deliberately far past ONE guard page: a
    // one-page overshoot could be caught by luck on a system that
    // happens to leave a hole, while a 34-page jump can only be
    // stopped by an actual probe.
    var pool = StackPool.init(.{ .usable_size = 1024 * 1024 });
    defer pool.deinit();

    var search = try searchForAdjacentPair(&pool);
    defer search.releaseAll(&pool);
    const pair = search.pair orelse return error.SkipZigTest;

    // 34 guard pages below the usable base — the `Server.init` step,
    // clamped so it stays inside the low stack's mapping (which it
    // does: the low stack is 1 MiB and 34 pages is at most 544 KiB).
    const tls_frame_guard_pages = 34;
    const step = pair.high.guard_length * tls_frame_guard_pages;
    try testing.expect(step < pair.low.mapping.len);

    const write_address = @intFromPtr(pair.high.usable().ptr) - step;
    const witness: *volatile u64 = @ptrFromInt(write_address);
    witness.* = canary_value;

    var probe = ClashProbe{
        .write_offset_below_usable = step,
        .target_stack = pair.high,
    };

    var clash_pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer clash_pool.deinit();
    var clash_fiber = try fiber_context.init(&clash_pool, overGuardWriteEntry, &probe);
    var scheduler = SchedulerContext{};
    _ = fiber_context.resumeFiber(&scheduler, &clash_fiber);

    if (probe.store_completed) {
        std.debug.print(
            "\n=== P0-14 DEEP-FRAME CLASH ===\n" ++
                "a {d}-guard-page SP step (the crypto.tls.Server.init shape, {d} bytes)\n" ++
                "wrote into the adjacent fiber's stack at 0x{x} with no fault.\n",
            .{ tls_frame_guard_pages, step, write_address },
        );
        return error.TestUnexpectedResult;
    }
}

// ---------------------------------------------------------------------------
// Admission — INV-7 and INV-9
// ---------------------------------------------------------------------------

test "P0-14: acquire proves the guard is PROT_NONE from the OS's own view" {
    // RED-7 / INV-9. `acquire` mmaps and mprotects, then trusts the
    // mprotect return. That is not proof the region is unreadable: it
    // proves only that the call reported success. The pool already has
    // a `readRegionProtection` helper that asks the OS
    // (`mach_vm_region` / `/proc/self/maps`) — but it lives inside the
    // test block, so production admission never consults it.
    //
    // This cell demands the query be part of admission: a public
    // accessor that reports the verified protection of a stack the
    // pool handed out, so "the guard is PROT_NONE" is an observable
    // property of every live stack rather than an assumption.
    if (!@hasDecl(StackPool, "verifyGuardProtection")) {
        std.debug.print(
            "\n=== P0-14 NO GUARD ADMISSION (INV-9) ===\n" ++
                "StackPool.acquire mprotects the guard and returns the stack without ever\n" ++
                "asking the OS whether the region is actually PROT_NONE; readRegionProtection\n" ++
                "exists only inside the test block. An unverified guard enters service.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    }

    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    const stack = try pool.acquire();
    defer pool.release(stack);

    // The accessor answers for a stack in service, and answers TRUE.
    try @field(StackPool, "verifyGuardProtection")(stack);
}

test "P0-14: a stack whose guard cannot be proven PROT_NONE never enters service" {
    // The fail-closed half of INV-9. `AcquireError.GuardProtectionFailed`
    // already exists for the mprotect-failure path (and correctly
    // unmaps before returning, so no unguarded stack escapes); the
    // verification path must fail the same way rather than degrade to
    // a warning.
    if (!@hasDecl(StackPool, "verifyGuardProtection")) return error.SkipZigTest;

    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    const stack = try pool.acquire();
    defer pool.release(stack);

    // Deliberately un-protect the guard behind the pool's back — the
    // shape a buggy mprotect, an mprotect racing another thread, or a
    // platform that silently ignores the call would produce.
    const guard_bytes = stack.guard();
    if (std.c.mprotect(@ptrCast(@alignCast(guard_bytes.ptr)), guard_bytes.len, .{ .READ = true, .WRITE = true }) != 0) {
        return error.SkipZigTest;
    }
    defer _ = std.c.mprotect(@ptrCast(@alignCast(guard_bytes.ptr)), guard_bytes.len, .{});

    try testing.expectError(
        error.GuardProtectionFailed,
        @field(StackPool, "verifyGuardProtection")(stack),
    );
}

test "P0-14: a fiber whose object carries no stack-check policy is refused" {
    // RED-8 / INV-7 — fail-closed admission. Probing is only a boundary
    // if the runtime KNOWS the code it is about to run was compiled
    // with it. Today neither `StackPool` nor `fiber_context.init`
    // records or checks any such policy, so an unprobed object is
    // admitted silently and the guard's whole protection story rests
    // on an unverified build-time assumption.
    //
    // The policy must therefore become an observable property of the
    // running image, and its ABSENCE must be a hard error rather than
    // a default-allow.
    if (!@hasDecl(fiber_context, "stackCheckPolicyOfRunningImage")) {
        std.debug.print(
            "\n=== P0-14 NO FAIL-CLOSED ADMISSION (INV-7) ===\n" ++
                "fiber_context.init admits any fiber regardless of whether the object that\n" ++
                "will execute on its stack was compiled with stack probing. Absence of proof\n" ++
                "is currently a default-ALLOW.\n",
            .{},
        );
        return error.TestUnexpectedResult;
    }

    // The running kernel object must itself carry the policy — this
    // test binary IS a fiber-executing image.
    const policy = @field(fiber_context, "stackCheckPolicyOfRunningImage")();
    if (policy != .probed) {
        std.debug.print(
            "\n=== P0-14: the running image reports stack-check policy '{s}' ===\n" ++
                "a fiber-executing object must be `.probed`; anything else must be refused\n" ++
                "at admission rather than run.\n",
            .{@tagName(policy)},
        );
        return error.TestUnexpectedResult;
    }
}
