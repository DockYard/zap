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
//! The clash cells drive a REAL fiber's own stack pointer down past its
//! stack, through actual function frames, and assert the process dies on
//! the guard. Two details make that the right shape:
//!
//!   * **Frames, not pointers.** Stack probing governs how a function
//!     moves ITS OWN stack pointer. A store through a computed absolute
//!     address (`@ptrFromInt(base - offset)`) is an ordinary memory
//!     write that no probing policy claims to stop — a cell built on one
//!     would fail forever regardless of how correct the compiler became,
//!     which is worse than no cell at all.
//!
//!   * **A child process, not an in-process check.** A guard hit is a
//!     SIGSEGV; the process does not survive to report it. So the
//!     descent runs in a FORKED child and the parent reads the wait
//!     status. A signal means the guard held; a clean exit means the
//!     descent reached its target with nothing stopping it, which on
//!     this pool means the store landed in the neighbouring fiber's
//!     stack. `fork` rather than a re-exec because Zig's test runner
//!     has no run-time test filter and panics on unrecognised
//!     arguments — see `runDeepFrameChild` for the full reasoning.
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

/// What a deep-frame probe was asked to do and what it observed. Lives
/// on the TEST's stack, never the fiber's, so the fiber can still report
/// through it after moving its own stack pointer arbitrarily far down.
const ClashProbe = struct {
    /// How far below its entry stack pointer the fiber should push its
    /// frame before storing.
    frame_bytes: usize,
    /// Set immediately before the deep frame's store, so a fault is
    /// attributable to the store rather than to setup.
    reached_store: bool = false,
    /// Set after the store returned — i.e. NO fault occurred.
    store_completed: bool = false,
};

/// The escape hatch that keeps `deepFrameEntry`'s buffer real. A store
/// to a volatile global is an observable side effect, so no
/// interprocedural pass may prove the buffer dead and delete the frame.
var frame_escape: ?*volatile anyopaque = null;

/// Consume a frame's address observably.
noinline fn escapeFrame(pointer: [*]volatile u8) void {
    @as(*volatile ?*volatile anyopaque, &frame_escape).* = @ptrCast(pointer);
}

/// Push a frame of `remaining_bytes` below the current stack pointer,
/// then store into it — the shape of a deep native prologue, built by
/// recursion over FIXED-SIZE frames so the total is a runtime value the
/// optimizer cannot fold away.
///
/// Each level's frame is one probe stride, which is the important part:
/// this is NOT a walk that touches every page (that would hit the guard
/// by accident and prove only that a guard exists). Under the policy
/// each level's prologue probes its own single stride, so the guard is
/// reached by a touch. Without the policy a compiler is free to emit no
/// probe at all, and whether the guard is hit depends on where each
/// frame's store happens to land.
noinline fn pushFrame(remaining_bytes: usize, probe: *ClashProbe) void {
    var block: [frame_block_bytes]u8 = undefined;
    block[0] = @truncate(remaining_bytes);
    block[block.len - 1] = 0xA5;
    escapeFrame(&block);
    if (remaining_bytes > frame_block_bytes) {
        pushFrame(remaining_bytes - frame_block_bytes, probe);
        return;
    }
    probe.reached_store = true;
    // The deepest store: this is the byte that lands in the neighbour
    // if the descent cleared the guard without touching it.
    block[0] = 0x41;
    escapeFrame(&block);
    probe.store_completed = true;
}

/// One recursion level's frame size. A whole probe stride, so a level
/// that fails to probe skips exactly the page a probing level would have
/// touched.
const frame_block_bytes: usize = 4096;

/// A REAL fiber entry (`fiber_context.init` + `resumeFiber`, on a pooled
/// guard-paged stack) that drives its own stack pointer down by
/// `frame_bytes` and stores there.
///
/// Driving SP through actual frames rather than writing through a
/// computed absolute pointer is what makes this a test of the fix. Stack
/// probing governs how a function moves ITS OWN stack pointer; a store
/// through `@ptrFromInt(some_address)` is an ordinary memory write that
/// no probing policy claims to stop, so a cell built on one would fail
/// forever no matter how correct the compiler became.
fn deepFrameEntry(execution: *fiber_context.FiberExecution, argument: ?*anyopaque) void {
    _ = execution;
    const probe: *ClashProbe = @ptrCast(@alignCast(argument.?));
    pushFrame(probe.frame_bytes, probe);
}

/// How the deep-frame descent ended, as observed from OUTSIDE the
/// process that performed it.
const DeepFrameOutcome = union(enum) {
    /// The descent faulted — the guard stopped it. This is the passing
    /// outcome for every clash cell. Carries the terminating signal
    /// number so a failure elsewhere can say WHICH signal arrived.
    faulted: u32,
    /// The descent RAN TO COMPLETION and stored at its target depth.
    /// Nothing stopped it, which on this pool means the store landed
    /// below the stack — routinely in the neighbouring fiber.
    completed,
    /// The child died before reaching the descent. A broken cell, not a
    /// passing one, and reported as such.
    failed_before_descent: u8,
};

/// Run the deep frame on a fiber whose stack is `usable_size` bytes, in
/// a child process, and report how it ended.
///
/// ## Why a child process at all
///
/// A guard hit is a SIGSEGV: the process does not survive to report it.
/// So the descent runs somewhere expendable and the parent reads the
/// wait status. That keeps the assertion honest in BOTH directions — a
/// signal means the guard stopped the descent, a clean exit means it
/// completed with nothing in the way.
///
/// ## Why `fork` rather than re-executing this binary
///
/// The obvious shape is to re-run this test binary against a single
/// test name. That does not work here, and the reason is worth stating
/// so it does not get "fixed" back:
///
///   * Zig's default test runner (`lib/compiler/test_runner.zig` in the
///     fork) accepts exactly `--listen=-`, `--seed=`, and
///     `--cache-dir=`. It PANICS on anything else
///     ("unrecognized command line argument"). There is no
///     `--test-filter` at RUN time — filtering is a BUILD-time option
///     (`b.addTest(.filters)`), baked into which tests the binary
///     contains. A re-exec with a filter flag therefore cannot select a
///     cell; it can only crash the child, which the parent would then
///     have to distinguish from a guard fault by exit code — an
///     assertion resting on a panic.
///
///   * Re-executing also runs every OTHER test in the binary in the
///     child, including this file's siblings, which would re-enter this
///     function and fork again.
///
/// `fork` avoids both. The child is this exact process at this exact
/// point: same pool geometry, same compiled code, same policy — which
/// is stronger evidence than a fresh process would be, because there is
/// no re-derivation step in which the geometry under test could drift.
///
/// ## Why the handler is reset in the child
///
/// `std.debug`'s segfault handler turns a SIGSEGV into a panic and a
/// non-zero EXIT, which would present a guard hit as `.completed` — the
/// exact inversion this cell exists to catch. The child restores the
/// default disposition for the fault signals first, so the guard hit
/// reaches the parent as a SIGNAL.
fn runDeepFrameChild(usable_size: usize, frame_bytes: usize) !DeepFrameOutcome {
    const child_pid = std.c.fork();
    if (child_pid < 0) return error.SkipZigTest;

    if (child_pid == 0) {
        // ---- child ----
        // Restore default fault disposition so a guard hit terminates
        // by signal instead of being converted into a panic + exit.
        const default_action: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.debug.updateSegfaultHandler(&default_action);

        descendPastGuard(usable_size, frame_bytes) catch std.c._exit(8);
        // Reaching here means the descent completed. A distinct code so
        // the parent can tell it from a setup failure.
        std.c._exit(9);
    }

    // ---- parent ----
    var wait_status: c_int = 0;
    while (true) {
        const reaped = std.c.waitpid(child_pid, &wait_status, 0);
        if (reaped == child_pid) break;
        if (reaped < 0) return error.SkipZigTest;
    }

    const status: u32 = @bitCast(wait_status);
    if (std.c.W.IFSIGNALED(status)) {
        return .{ .faulted = @intFromEnum(std.c.W.TERMSIG(status)) };
    }
    if (std.c.W.IFEXITED(status)) {
        const code = std.c.W.EXITSTATUS(status);
        if (code == 9) return .completed;
        return .{ .failed_before_descent = code };
    }
    return error.SkipZigTest;
}

/// Descend `frame_bytes` on a fiber stack of `usable_size`. Only ever
/// called in the child.
fn descendPastGuard(usable_size: usize, frame_bytes: usize) !void {
    var pool = StackPool.init(.{ .usable_size = usable_size });
    defer pool.deinit();

    var probe = ClashProbe{ .frame_bytes = frame_bytes };
    var fiber = try fiber_context.init(&pool, deepFrameEntry, &probe);
    var scheduler = SchedulerContext{};
    _ = fiber_context.resumeFiber(&scheduler, &fiber);
}

test "P0-14: a fiber frame deeper than its stack must fault on the guard" {
    // RED-5. A fiber descends further than its own usable stack. The
    // guard region is all that lies between it and whatever the OS
    // mapped below — on this pool, routinely the neighbouring fiber's
    // live stack (see the adjacency cell above).
    //
    // With probing, the descent touches each stride on the way down and
    // faults the moment it reaches the guard. Without it, a frame can
    // clear the guard untouched and the store lands in the neighbour
    // with no fault at all — which is what this cell exists to forbid.
    const usable_size = 256 * 1024;
    // Well past the end of the stack AND past the guard below it, so
    // reaching this depth without faulting means the guard was cleared.
    const frame_bytes = usable_size + (64 * 1024);

    switch (try runDeepFrameChild(usable_size, frame_bytes)) {
        .faulted => return, // guard fault — the boundary held
        .completed => {
            std.debug.print(
                "\n=== P0-14 CROSS-FIBER STACK CLASH ===\n" ++
                    "a fiber pushed a {d}-byte frame on a {d}-byte stack and stored there\n" ++
                    "WITHOUT faulting: the guard region was cleared untouched, so the store\n" ++
                    "landed below the stack — on this pool, the adjacent fiber's live stack.\n",
                .{ frame_bytes, usable_size },
            );
            return error.TestUnexpectedResult;
        },
        // The child died before it got to the descent; that is a broken
        // cell, not a passing one.
        .failed_before_descent => |code| {
            std.debug.print(
                "\n=== P0-14: deep-frame child exited with {d} before completing the descent ===\n",
                .{code},
            );
            return error.TestUnexpectedResult;
        },
    }
}

test "P0-14: the TLS-handshake frame geometry must fault on the guard" {
    // RED-6. The frames that make this a REMOTE-attacker problem belong
    // to the TLS 1.3 server handshake path, whose deepest function
    // (`crypto.tls.Server.init`) frames 557056 bytes — 34 guard pages —
    // in two `sub sp` instructions. Here the same DEPTH is driven on a
    // production-sized fiber stack.
    //
    // The depth matters: a one-page overshoot might be caught by luck on
    // a system that happens to leave a hole below the mapping, but a
    // 34-page jump can only be stopped by an actual probe.
    const usable_size = 1024 * 1024; // abi.production_fiber_stack_size
    const tls_server_init_frame_bytes = 557056;
    const frame_bytes = usable_size + tls_server_init_frame_bytes;

    switch (try runDeepFrameChild(usable_size, frame_bytes)) {
        .faulted => return,
        .completed => {
            std.debug.print(
                "\n=== P0-14 DEEP-FRAME CLASH ===\n" ++
                    "a fiber reached {d} bytes below its entry SP on a {d}-byte production\n" ++
                    "stack — the crypto.tls.Server.init geometry — and stored there with no\n" ++
                    "fault. That store lands in the adjacent fiber's stack.\n",
                .{ frame_bytes, usable_size },
            );
            return error.TestUnexpectedResult;
        },
        .failed_before_descent => |code| {
            std.debug.print(
                "\n=== P0-14: deep-frame child exited with {d} before completing the descent ===\n",
                .{code},
            );
            return error.TestUnexpectedResult;
        },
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

    // The policy's PROVENANCE, asserted separately from its value.
    //
    // The read of `builtin.stack_check` is gated on `@hasDecl`, because
    // Zap is compiled by whatever fork binary is installed and that
    // binary routinely predates the Zap side of a co-landing — an
    // ungated read fails the whole tree to compile. Against such a
    // compiler the answer falls back to the build's MANDATE, which is
    // an assertion about what the build asked for rather than evidence
    // about what the backend emitted.
    //
    // That distinction must never go quiet. Under `zig build test` the
    // compiler is the fork, which DOES report — so the expected
    // provenance here is `.compiler_reported`, and a run that fell back
    // says so out loud instead of presenting an intention as a verified
    // property.
    const source = @field(fiber_context, "stack_check_policy_source");
    if (source != .compiler_reported) {
        std.debug.print(
            "\n=== P0-14: the stack-check policy came from '{s}', not the compiler ===\n" ++
                "This image was built by a compiler with no `builtin.stack_check`, so the\n" ++
                "`.probed` answer above is the BUILD'S MANDATE, not evidence about the\n" ++
                "emitted code. Rebuild against a fork at or after 5ae47924a6 to make the\n" ++
                "admission check load-bearing; until then only the standing disassembly\n" ++
                "gate (tools/fiber_stack_probing_gate_test.zig) proves the property.\n",
            .{@tagName(source)},
        );
        return error.TestUnexpectedResult;
    }
}
