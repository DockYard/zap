//! Kernel fiber lifecycle over the fork's `std.Io.fiber` context-switch
//! primitive.
//!
//! Phase 1 item 1.1 of `docs/concurrency-implementation-plan.md` (job
//! P1-J1). This module owns create / resume / yield / finish for kernel
//! fibers and is the ONLY place a fiber stack returns to its pool. It
//! builds directly on `std.Io.fiber.Context`/`contextSwitch` (the substrate
//! chosen by the Appendix A scheduler decision) with the same stack layout
//! and naked entry trampoline the fork's `Io/Dispatch.zig` and the E9
//! measurement spike (`docs/concurrency-bench-results.md`) use:
//! an entry frame at the top of the stack, a naked trampoline that forwards
//! the stack pointer as the first parameter, and `fp = 0` to terminate
//! frame-pointer walks.
//!
//! ## The fiber-stack-lifetime invariant (structural enforcement)
//!
//! From the G2 triage of the Dispatch backend's fiber-lifetime race
//! (`docs/concurrency-bench-results.md`, plan Appendix A.4 item 4):
//! **a finished fiber's stack may not be freed or recycled until the
//! finishing fiber has provably left it.** The Dispatch bug freed a fiber
//! allocation from `await` while the finishing task was still executing
//! `yield`/`contextSwitch` on that fiber's stack.
//!
//! This module makes the invariant impossible to violate through its API:
//!
//! * A fiber cannot release its own stack. The entry function returns into
//!   `fiberMain`, whose final act is marking the fiber `.finished` and
//!   switching AWAY to the scheduler context. No kernel API path to a
//!   release is reachable from fiber-side code (`FiberExecution` exposes
//!   only `yield`), and `StackPool.release` independently panics — in
//!   every build mode — if called from a frame that lives inside the
//!   stack being released, which also covers code that smuggles a pool
//!   pointer onto the fiber and self-releases outside the kernel API.
//! * The stack is released to its pool ONLY by scheduler-side code, and
//!   only once the fiber has provably left it. There are exactly two
//!   release sites: `resumeFiber`'s post-switch path (the FINISH path —
//!   strictly AFTER the finishing fiber's final context switch has
//!   returned control to the scheduler, i.e. after the finishing fiber
//!   has provably left the stack: its cpu state was saved by that final
//!   switch and will never be restored) and `reclaimWithoutResume` (the
//!   KILL path, P1-J4 — legal only for `.ready` fibers, whose stack no
//!   code has ever touched, and `.suspended` fibers, whose cpu state was
//!   saved by their last yield switch and, by that call's contract, is
//!   never restored).
//!
//! Phase 1 runs a single scheduler; the same discipline extends to Phase 4
//! multicore because a fiber is owned by exactly one scheduler at a time,
//! so the resume-observes-finish edge and the release always happen on the
//! owning scheduler's thread.
//!
//! Build-mode posture: at ReleaseFast the ORDERING half of the invariant
//! (no release while code is still on the stack) is enforced by
//! `StackPool.release`'s always-on frame-address panic; the Debug-only
//! poison fill only adds OBSERVATION of ordering violations after the
//! fact (use-after-release reads poison), which is a diagnostic by
//! design, not the enforcement.
//!
//! ## Fiber roots are unwind-safe
//!
//! Native stack unwinds reach fiber roots routinely — Debug-allocator
//! allocation traces, panic reports, the Phase 1.6 crash reporter,
//! external profilers. Two structural properties make that safe:
//!
//! 1. **Termination:** the root frame (`fiberMain`) carries a {fp: 0,
//!    return address: 0} frame record — fp from the initial context, the
//!    return address zeroed by the trampoline (aarch64 `mov x30, xzr`) or
//!    the entry-frame writer (x86_64 return-address slot). Without it the
//!    unwinder walks into a stale "caller" address.
//! 2. **Headroom:** the entry frame sits `stack_top_unwind_headroom`
//!    bytes below the mapping's end, so unwinders that probe memory
//!    around the root frame record stay inside the mapping (see the
//!    constant's doc for the concrete fork-std overread this absorbs —
//!    observed as a SIGSEGV in `MachO.unwindFrameInner` followed by a
//!    self-deadlock of std's segfault handler on the module mutex).
//!
//! ## Toolchain requirement
//!
//! Build the kernel with the Zap Zig fork, at the commit which
//! `.zig-fork-commit` names. Stock Zig 0.16.0 miscompiles fibers:
//!
//! * **Lost registers.** Other fibers run before
//!   `std.Io.fiber.contextSwitch` returns, so its clobbers have to name every
//!   register in which the compiler can keep a value. Stock Zig drops the
//!   clobber of x30 (E9 "FORK BUG" section of
//!   `docs/concurrency-bench-results.md`), and its std names neither x18,
//!   which only some systems reserve, nor the condition flags. Every
//!   optimized build is affected.
//! * **A lost message.** The switch takes its message in x1, and stock Zig's
//!   std names x1 as a clobber too. The compiler then leaves out the
//!   instruction which puts the message there, unless it is there already.
//! * **Stale thread-locals.** A fiber may be resumed by another thread. Stock
//!   Zig computes the address of a thread-local once per function, so the
//!   fiber goes on with the variable of the first thread: that thread's
//!   current scheduler, or the heap of the process it runs now. The fork
//!   computes the address again after everything that may suspend a fiber.
//!
//! The canary tests at the end of this file fail under a compiler with either
//! defect. The `test-kernel` build step runs them in ReleaseFast too, for
//! exactly that reason.

const std = @import("std");
const builtin = @import("builtin");
const fork_fiber = std.Io.fiber;
const stack_pool = @import("stack_pool.zig");

const StackPool = stack_pool.StackPool;
const Stack = stack_pool.Stack;

comptime {
    if (!fork_fiber.supported) {
        @compileError("the Zap concurrency kernel requires stackful fiber support (aarch64/x86_64)");
    }
}

/// Whether the code in this image can safely run on a guard-paged fiber
/// stack.
pub const StackCheckPolicy = enum {
    /// Every function descends to its frame one probe stride at a time,
    /// touching each intervening page. A frame larger than the guard
    /// region cannot step over it, so the guard is a real boundary.
    probed,
    /// No probing. A single function whose frame exceeds the guard can
    /// move the stack pointer past it in one instruction and store
    /// below — on a pool whose stacks are contiguous, into the
    /// neighbouring fiber's live stack, with no fault and no diagnostic.
    unprobed,
};

/// Where `stackCheckPolicyOfRunningImage`'s answer came from.
///
/// The distinction is not cosmetic: only one of these two is EVIDENCE.
/// Exposing it means a fallback can never be silent — the gate cells
/// assert on it directly, so an image that fell back reports that fact
/// rather than presenting a build-time intention as a compiler-verified
/// property.
pub const StackCheckPolicySource = enum {
    /// `builtin.stack_check` — the compiler's own record of what it did
    /// with this module. Real evidence.
    compiler_reported,
    /// The build's mandate, used because the compiler that produced this
    /// image predates the reporting builtin. An assertion about what the
    /// build asked for, not about what the backend emitted.
    build_mandate,
};

/// Whether the compiler that produced this image reports its stack-check
/// decision through `builtin.stack_check`.
///
/// The builtin is a Zap-fork addition (`Package.Module.stack_check`
/// surfaced through `Builtin.zig`, fork commit `5ae47924a6`). Zap's
/// sources are compiled by whatever fork binary is installed, and during
/// a fork/Zap co-landing that binary routinely predates the Zap side by
/// hours — so an ungated read makes the whole tree, including
/// `zap build-obj` of this very unit and every `zap run`, fail to
/// compile against a compiler that is otherwise perfectly serviceable.
/// The decl check keeps both compilers building; the SOURCE constant
/// below keeps the difference visible instead of papering over it.
pub const stack_check_policy_is_compiler_reported = @hasDecl(builtin, "stack_check");

/// Where this image's policy answer comes from (see `StackCheckPolicySource`).
pub const stack_check_policy_source: StackCheckPolicySource =
    if (stack_check_policy_is_compiler_reported) .compiler_reported else .build_mandate;

/// The stack-check policy of the image this code is part of.
///
/// This reads the compiler's own record of the decision
/// (`builtin.stack_check`, emitted from `Package.Module.stack_check`)
/// rather than a constant maintained alongside the build. That
/// distinction is the whole point: a hand-maintained marker asserts what
/// the build was supposed to do, while this reports what the compiler
/// actually did, and the two diverge exactly in the cases worth
/// catching — a policy that failed to thread through, a stale cached
/// object, a target that silently declined.
///
/// Against a compiler with no such record (see
/// `stack_check_policy_is_compiler_reported`) the answer falls back to
/// the build's MANDATE, which across every Zap build posture is
/// stack-check ON: `build.zig` sets `.stack_check = true` on the kernel
/// modules and `concurrency_driver.KERNEL_OBJECT_STACK_CHECK` is `.on`
/// for the object every user binary links. Refusing instead would take
/// the opposite trade — every fiber on such a compiler panics at
/// admission, disabling concurrency outright on a toolchain whose only
/// deficiency is that it cannot answer the question. The fallback is not
/// silent: `stack_check_policy_source` reports it, and the standing gate
/// audits the emitted machine code, which is where the property is
/// actually true or false regardless of what any builtin says.
pub fn stackCheckPolicyOfRunningImage() StackCheckPolicy {
    // `comptime` on the condition is load-bearing, not decoration: it is
    // what keeps the `@field` out of semantic analysis on a compiler that
    // has no such decl. Written as a trailing early-return the `@field`
    // would sit in the function body rather than a folded branch and
    // would be analyzed unconditionally — reintroducing the exact
    // compile failure this gate exists to remove.
    if (comptime stack_check_policy_is_compiler_reported) {
        return if (@field(builtin, "stack_check")) .probed else .unprobed;
    } else {
        return .probed;
    }
}

/// Whether a fiber may be admitted, given the image's policy.
///
/// Fail-closed: a fiber is admitted only when the code that will run on
/// its stack is provably probed. Guard pages alone do not make pooled
/// stacks safe — they stop a walk that touches every page on the way
/// down, not a prologue that jumps over the guard in one step — so
/// running unprobed code on them is not a degraded mode to tolerate but
/// a boundary that does not exist.
fn assertRunningImageMayHostFibers() void {
    if (stackCheckPolicyOfRunningImage() != .probed) {
        @panic("fiber admission refused: this image was compiled without stack-clash probing, " ++
            "so a deep frame can step over a fiber stack's guard page into the neighbouring fiber's stack");
    }
}

/// ThreadSanitizer stackful-fiber annotations.
///
/// TSan models each OS thread as owning its machine stack for the thread's whole
/// life: its shadow stack (built by `__tsan_func_entry`/`_exit`) and per-thread
/// vector clock assume the stack pointer never changes owner. A manual fiber
/// context switch (`switchOneWay`) breaks that assumption — it swaps the machine
/// stack out from under TSan, whose instrumentation then walks a shadow stack
/// that no longer matches the real one. The symptom is not a false race but a
/// runtime HANG/fault deep inside TSan itself (a forced-TSan kernel run wedged
/// for hours inside `__tsan_func_entry`→`_sigtramp`), which is why the marquee
/// refcount proof and the timer tests were previously SKIPPED under TSan.
///
/// The fix is the documented fiber API every stackful runtime uses (Go, Rust,
/// Boost.Context/Boost.Fiber): give each kernel fiber its own TSan fiber context
/// (`__tsan_create_fiber`), leave the scheduler side on the OS thread's default
/// context (`__tsan_get_current_fiber`), and bracket EVERY machine switch with
/// `__tsan_switch_to_fiber` IMMEDIATELY before it so TSan moves its notion of the
/// running context in lockstep with the stack. A fiber that migrates between OS
/// threads then carries its own happens-before history with it, so its
/// non-atomic per-cell refcounts are tracked correctly across a steal.
///
/// The default (sync) switch also lays down a happens-before edge from the
/// switching context to the one switched to — exactly the cooperative-handoff
/// ordering the scheduler relies on. Crucially this does NOT weaken the
/// scheduler-local-refcount proof: a resume edge is scheduler→fiber and a
/// yield edge is fiber→scheduler, so chaining one process's quantum on core A to
/// its next quantum on core B still REQUIRES the run-queue/steal/wake atomics to
/// connect scheduler A to scheduler B — a fiber switch never links two
/// schedulers directly. A missing scheduler fence would still surface as a race.
///
/// Only linked under `-fsanitize-thread`: `enabled` is a comptime-false constant
/// otherwise, so every call and field folds away and the `extern` symbols are
/// never referenced (zero cost, nothing to link).
const tsan = struct {
    const enabled = builtin.sanitize_thread;

    /// A TSan fiber handle — a real opaque pointer under TSan, a zero-size value
    /// otherwise so non-TSan builds carry no per-fiber / per-scheduler field.
    const FiberHandle = if (enabled) ?*anyopaque else void;

    /// The empty handle (a fresh scheduler context has not captured one yet).
    const none: FiberHandle = if (enabled) null else {};

    // Standard TSan fiber runtime exports (compiler-rt `tsan_interface.cpp`);
    // referenced only from the `if (enabled)` bodies below, so never linked
    // outside `-fsanitize-thread`.
    extern fn __tsan_get_current_fiber() ?*anyopaque;
    extern fn __tsan_create_fiber(flags: c_uint) ?*anyopaque;
    extern fn __tsan_destroy_fiber(fiber: ?*anyopaque) void;
    extern fn __tsan_switch_to_fiber(fiber: ?*anyopaque, flags: c_uint) void;

    /// Create a fresh TSan fiber context for a newly-`init`ed kernel fiber.
    inline fn createFiber() FiberHandle {
        return if (enabled) __tsan_create_fiber(0) else {};
    }

    /// Destroy a kernel fiber's TSan context. Legal only once the fiber has
    /// provably left its stack and TSan's current context is NOT this one (the
    /// same release condition as the fiber's stack) — the reclaim sites.
    inline fn destroyFiber(handle: FiberHandle) void {
        if (enabled) __tsan_destroy_fiber(handle);
    }

    /// `resumeFiber`, immediately before switching INTO `kernel_fiber`: remember
    /// the resuming OS thread's own TSan context on `scheduler` (so the fiber's
    /// yield/finish switch hands control back to the right thread even after a
    /// cross-core steal), then move TSan into the fiber's context.
    inline fn enterFiber(scheduler: *SchedulerContext, kernel_fiber: *KernelFiber) void {
        if (enabled) {
            scheduler.tsan_fiber = __tsan_get_current_fiber();
            __tsan_switch_to_fiber(kernel_fiber.tsan_fiber, 0);
        }
    }

    /// A fiber, immediately before switching back to its scheduler (yield or
    /// finish): move TSan back to the resuming thread's remembered context.
    inline fn leaveToScheduler(kernel_fiber: *KernelFiber) void {
        if (enabled) __tsan_switch_to_fiber(kernel_fiber.scheduler.?.tsan_fiber, 0);
    }
};

/// A kernel fiber's entry point. Runs on the fiber's own stack; receives
/// the yield capability and the opaque argument passed to `init`.
/// Returning from this function finishes the fiber.
pub const EntryFunction = *const fn (execution: *FiberExecution, argument: ?*anyopaque) void;

/// Lifecycle of a kernel fiber. Transitions are owned by this module:
/// `init` → `.ready`; `resumeFiber` → `.running`; `FiberExecution.yield`
/// → `.suspended`; entry return → `.finished` (set on the fiber's stack,
/// immediately before its final switch away); `resumeFiber`'s post-switch
/// path → `.reclaimed` (stack returned to the pool; terminal).
pub const LifecycleState = enum(u8) {
    /// Created, never resumed. The `KernelFiber` value may still be moved.
    ready,
    /// Executing on its own stack right now.
    running,
    /// Yielded; waiting for the next `resumeFiber`.
    suspended,
    /// Entry function returned; the fiber is executing (or has executed)
    /// its final switch back to the scheduler and will never run again.
    finished,
    /// The scheduler observed `.finished` and released the stack back to
    /// the pool. Terminal.
    reclaimed,
};

/// Outcome of one `resumeFiber` call.
pub const ResumeOutcome = enum {
    /// The fiber suspended via `FiberExecution.yield`; resume it again
    /// later.
    yielded,
    /// The fiber's entry function returned; its stack has been released
    /// back to its pool and the fiber is `.reclaimed`.
    finished,
};

/// Saved scheduler-side cpu state while a fiber runs. One per scheduler
/// quantum driver; lives on the scheduler's stack or in scheduler state,
/// never on a fiber stack.
pub const SchedulerContext = struct {
    /// Where the running fiber's yield/finish switches return to. Filled
    /// by the context switch inside `resumeFiber`.
    resume_context: fork_fiber.Context = undefined,
    /// The resuming OS thread's own (scheduler-side) TSan fiber context,
    /// captured by `resumeFiber` before every switch-in so a fiber's
    /// yield/finish switch hands TSan's current context back to the thread now
    /// driving it (which may differ from spawn-time after a cross-core steal).
    /// Zero-size outside `-fsanitize-thread` (see the `tsan` namespace doc).
    tsan_fiber: tsan.FiberHandle = tsan.none,
};

/// The kernel fiber object: cpu context + pooled stack + lifecycle state.
/// Embedded by value in the process control block (`process.zig`).
///
/// MOVE SEMANTICS: the value may be moved freely while `.ready` (the entry
/// frame pointer is written at first resume); from the first `resumeFiber`
/// onward its address must be stable, because the fiber's own stack holds
/// pointers into it across suspensions.
pub const KernelFiber = struct {
    /// Saved cpu state while the fiber is not running.
    switch_context: fork_fiber.Context,
    /// The pooled stack backing this fiber.
    stack: Stack,
    /// Pool the stack was acquired from — the only place it may return to.
    origin_stack_pool: *StackPool,
    /// See `LifecycleState`.
    lifecycle_state: LifecycleState,
    /// Entry point run on the fiber's stack.
    entry_function: EntryFunction,
    /// Opaque argument forwarded to `entry_function`.
    entry_argument: ?*anyopaque,
    /// The scheduler currently (or last) driving this fiber; set by
    /// `resumeFiber` before every switch-in so yield/finish know where to
    /// switch back to.
    scheduler: ?*SchedulerContext,
    /// This fiber's own TSan fiber context (zero-size outside
    /// `-fsanitize-thread`). Created at `init`, switched INTO on every resume
    /// and OUT of on every yield/finish, destroyed at reclaim — the annotation
    /// that keeps TSan tracking this fiber's happens-before across its manual
    /// stack switches and its migration between OS threads (`tsan` namespace).
    tsan_fiber: tsan.FiberHandle,
};

/// The capability handed to a fiber's entry function. Deliberately narrow:
/// fiber-side code can suspend itself, and nothing else — in particular it
/// has no path to the stack pool, which is what makes the stack-lifetime
/// invariant structural (see the module doc).
pub const FiberExecution = struct {
    kernel_fiber: *KernelFiber,

    /// Suspend the calling fiber and return control to the scheduler that
    /// resumed it. `resumeFiber` returns `.yielded` there. When the fiber
    /// is next resumed, this call returns.
    pub fn yield(execution: *FiberExecution) void {
        const kernel_fiber = execution.kernel_fiber;
        std.debug.assert(kernel_fiber.lifecycle_state == .running);
        kernel_fiber.lifecycle_state = .suspended;
        // TSan: hand the current context back to the resuming thread's context
        // immediately before the machine switch away.
        tsan.leaveToScheduler(kernel_fiber);
        switchOneWay(&kernel_fiber.switch_context, &kernel_fiber.scheduler.?.resume_context);
        // Resumed: resumeFiber restored `.running` before switching in.
        std.debug.assert(kernel_fiber.lifecycle_state == .running);
    }
};

/// Create a kernel fiber: acquire a stack from `pool` and prepare the
/// initial cpu context so the first `resumeFiber` enters `entry_function`
/// on that stack via the naked trampoline. No code runs on the fiber stack
/// until the first resume.
pub fn init(
    pool: *StackPool,
    entry_function: EntryFunction,
    entry_argument: ?*anyopaque,
) stack_pool.AcquireError!KernelFiber {
    // Admission, before any stack is committed: the guard page this
    // fiber is about to rely on only isolates it from its neighbour if
    // the code that will run here probes.
    assertRunningImageMayHostFibers();
    const stack = try pool.acquire();
    return .{
        .switch_context = initialContext(stack),
        .stack = stack,
        .origin_stack_pool = pool,
        .lifecycle_state = .ready,
        .entry_function = entry_function,
        .entry_argument = entry_argument,
        .scheduler = null,
        .tsan_fiber = tsan.createFiber(),
    };
}

/// Run `kernel_fiber` until it yields or finishes. Must be called on the
/// scheduler's own stack (never from another fiber in Phase 1).
///
/// This function is the ONLY release site for fiber stacks, and the
/// release happens strictly after the finishing fiber's final context
/// switch has returned control here — the structural enforcement of the
/// stack-lifetime invariant (module doc). The state check on entry is
/// active in all build modes: resuming a `.running`/`.finished`/
/// `.reclaimed` fiber is a scheduler bug that must fail loudly, and the
/// check costs one predictable compare on the resume path.
pub fn resumeFiber(scheduler: *SchedulerContext, kernel_fiber: *KernelFiber) ResumeOutcome {
    switch (kernel_fiber.lifecycle_state) {
        // First resume: pin the KernelFiber address into the entry frame
        // at the top of the fiber stack (see `KernelFiber` move
        // semantics); the naked trampoline forwards that frame to
        // `fiberMain`.
        .ready => writeEntryFrame(kernel_fiber),
        .suspended => {},
        .running, .finished, .reclaimed => @panic(
            "resumeFiber: fiber is not resumable (running, finished, or reclaimed)",
        ),
    }
    kernel_fiber.scheduler = scheduler;
    kernel_fiber.lifecycle_state = .running;
    // TSan: move the current context into the fiber (and remember this thread's
    // own context on `scheduler` for the fiber to switch back to) IMMEDIATELY
    // before the machine switch — no instrumented access happens in between.
    tsan.enterFiber(scheduler, kernel_fiber);
    switchOneWay(&scheduler.resume_context, &kernel_fiber.switch_context);

    // Control is back on the scheduler's stack. The fiber either yielded
    // (state `.suspended`, set on the fiber stack before its switch) or
    // finished (state `.finished`, set as its final act before the switch
    // that brought us here).
    switch (kernel_fiber.lifecycle_state) {
        .suspended => return .yielded,
        .finished => {
            // THE stack-lifetime invariant's release site (module doc):
            // the finishing fiber's cpu state was saved by the switch
            // above and will never be restored — it has provably left the
            // stack, and we are executing on the scheduler's stack, so the
            // release is safe. `StackPool.release` independently re-checks
            // that this frame is not on the released stack.
            kernel_fiber.origin_stack_pool.release(kernel_fiber.stack);
            kernel_fiber.lifecycle_state = .reclaimed;
            // The finishing fiber switched TSan back to this scheduler's context
            // before its final machine switch (see `fiberMain`), so its own TSan
            // context is no longer current and is safe to destroy here — the
            // same "has provably left its stack" condition as the release above.
            tsan.destroyFiber(kernel_fiber.tsan_fiber);
            return .finished;
        },
        // No fiber-side path switches back while `.running`/`.ready`, and
        // `.reclaimed` is only ever set on this side of the switch.
        .running, .ready, .reclaimed => unreachable,
    }
}

/// Reclaim a fiber that will NEVER be resumed — the kill path (P1-J4,
/// plan item 1.4: exit/crash teardown of a process that is not currently
/// running). Releases the fiber's stack back to its pool and marks the
/// fiber `.reclaimed` (terminal).
///
/// Legal ONLY for:
///
/// * `.ready` fibers — no code has ever executed on the stack (the entry
///   frame is not even written until the first resume), so nothing can
///   still be "on" it; and
/// * `.suspended` fibers — the fiber's cpu state was saved by its last
///   yield's context switch, and because this call's contract is that the
///   fiber is never resumed, that state is never restored: the fiber has
///   provably left the stack, which is exactly the stack-lifetime
///   invariant's release condition (module doc). The abandoned frames on
///   the stack are NOT unwound — kernel teardown reclaims process-owned
///   resources through the drop-list and the manager's wholesale free
///   (plan Phase 1 item 1.4; `scheduler.zig`, "Exit and crash teardown"),
///   never through stack unwinding.
///
/// `.running` is forbidden (the caller would be releasing a stack that is
/// executing — precisely the Dispatch-backend bug the invariant exists to
/// prevent; `StackPool.release` independently panics on it), `.finished`
/// is forbidden (the finish path's release belongs to `resumeFiber`, which
/// always runs it before returning), and `.reclaimed` is a double release.
/// All are kernel bugs and panic in every build mode.
pub fn reclaimWithoutResume(kernel_fiber: *KernelFiber) void {
    switch (kernel_fiber.lifecycle_state) {
        .ready, .suspended => {},
        .running, .finished, .reclaimed => @panic(
            "reclaimWithoutResume: fiber is not reclaimable without resume (running, finished, or reclaimed)",
        ),
    }
    kernel_fiber.origin_stack_pool.release(kernel_fiber.stack);
    kernel_fiber.lifecycle_state = .reclaimed;
    // A `.ready` fiber's TSan context was never switched into; a `.suspended`
    // one switched back to its scheduler at its last yield — neither is the
    // current context, so both are safe to destroy on this reclaim path.
    tsan.destroyFiber(kernel_fiber.tsan_fiber);
}

/// The architecture-neutral view of a suspended fiber's saved cpu state
/// (plan Phase 1 item 1.6): the last-suspend program counter, frame
/// pointer, and stack pointer as captured by the fiber's final context
/// switch away. This module owns the arch-specific `Context` field names;
/// consumers (introspection snapshots, the crash reporter's saved-frame
/// walk) work with this view only.
pub const SavedRegisters = struct {
    /// Address of the instruction the fiber resumes at — the suspend
    /// point inside its last yield's context switch.
    program_counter: usize,
    /// The fiber's frame pointer at the suspend point. Walking the frame
    /// records from here reaches the fiber root's {fp: 0, ra: 0}
    /// terminator (the unwind-safe-root design, module doc).
    frame_pointer: usize,
    /// The fiber's stack pointer at the suspend point.
    stack_pointer: usize,
};

/// The last-suspend registers of `kernel_fiber`, or null when the fiber
/// has no walkable suspend point:
///
/// * `.ready` — no code has ever run on the stack (the saved context is
///   the synthetic entry context, not a suspend point);
/// * `.running` — the saved context is stale (it was consumed by the
///   switch-in that started the current quantum);
/// * `.finished`/`.reclaimed` — the fiber ran to completion; its stack
///   has been (or is about to be) released, so the saved state must not
///   be walked.
///
/// Only `.suspended` fibers — parked mid-yield with their stack intact —
/// return a value. Scheduler-thread discipline: read while the fiber's
/// owning scheduler is not resuming it.
pub fn savedRegisters(kernel_fiber: *const KernelFiber) ?SavedRegisters {
    if (kernel_fiber.lifecycle_state != .suspended) return null;
    const saved_context = &kernel_fiber.switch_context;
    return switch (builtin.cpu.arch) {
        .aarch64 => .{
            .program_counter = saved_context.pc,
            .frame_pointer = saved_context.fp,
            .stack_pointer = saved_context.sp,
        },
        .x86_64 => .{
            .program_counter = saved_context.rip,
            .frame_pointer = saved_context.rbp,
            .stack_pointer = saved_context.rsp,
        },
        else => |arch| @compileError("savedRegisters not implemented for " ++ @tagName(arch)),
    };
}

// ---------------------------------------------------------------------------
// Stack layout, entry trampoline, and context-switch plumbing.
// ---------------------------------------------------------------------------

/// Placed near the top of every fiber stack (16-byte aligned, below the
/// unwind headroom; the fiber's frames grow downward from it) — the same
/// layout `Io/Dispatch.zig` uses for its `AsyncClosure` and the E9 spike
/// for its `FiberArgs`. Written on the FIRST resume so the `KernelFiber`
/// value may move while `.ready`.
const EntryFrame = extern struct {
    kernel_fiber: *KernelFiber,
};

/// ABI-required stack alignment for the entry frame / initial stack
/// pointer (AAPCS64 and x86_64 SysV both require 16).
const entry_frame_alignment = 16;

/// Mapped headroom kept ABOVE the entry frame, inside the stack mapping.
///
/// Unwinders probe memory AROUND a frame record, not only below it, and
/// the fiber root's frame pointer would otherwise sit within a few dozen
/// bytes of the mapping's end. Concretely: the fork std's MachO
/// compact-unwind aarch64 `.FRAME` rule (`lib/std/debug/SelfInfo/
/// MachO.zig`, the `x_reg_pairs` loop) reads saved-register slots
/// ASCENDING from `fp - 8` (`reg_addr += 8`) even though Apple's frame
/// layout stores them DESCENDING below fp (Apple libunwind's
/// `CompactUnwinder_arm64` decrements) — so unwinding a root frame that
/// saves all five x-register pairs reads up to `fp + 0x38`, i.e. past the
/// top of a tightly-mapped stack, and SEGFAULTs the unwinder (after which
/// std's segfault handler self-deadlocks re-entering the module mutex it
/// already holds). The fork's Dispatch backend never faults on this only
/// because its fiber "stack top" has more of the same heap allocation
/// above it.
///
/// That ascending walk is a fork-std bug to be fixed on the fork-hygiene
/// track (it also restores garbage into x19..x28 unwind state on every
/// arm64 FRAME step), but mapped headroom above the root frame is correct
/// kernel design regardless: it keeps ANY unwinder that over-probes the
/// root vicinity — std, libunwind, external profilers sampling fiber
/// stacks — inside the mapping, turning a crash into (at worst) a
/// harmless garbage register in a walk that still terminates at the
/// root's {fp: 0, ra: 0} record. 256 bytes is ~5× the currently-known
/// worst overread and costs 0.1% of the default stack.
const stack_top_unwind_headroom: usize = 256;

/// Address of the entry frame near the top of `stack`, below the unwind
/// headroom.
fn entryFramePointer(stack: Stack) *EntryFrame {
    const frame_address = std.mem.alignBackward(
        usize,
        stack.top() - stack_top_unwind_headroom - @sizeOf(EntryFrame),
        entry_frame_alignment,
    );
    std.debug.assert(frame_address >= @intFromPtr(stack.usable().ptr));
    return @ptrFromInt(frame_address);
}

/// Populate the entry frame for the first switch-in. On x86_64 this also
/// zeroes the return-address slot the trampoline leaves below the frame:
/// `fiberMain`'s frame record must read {fp: 0, ra: 0} so native stack
/// unwinds terminate at the fiber root instead of walking off the stack
/// top (the aarch64 counterpart is the trampoline's `mov x30, xzr`; see
/// `fiberEntryTrampoline`).
fn writeEntryFrame(kernel_fiber: *KernelFiber) void {
    const frame = entryFramePointer(kernel_fiber.stack);
    frame.kernel_fiber = kernel_fiber;
    if (builtin.cpu.arch == .x86_64) {
        const return_address_slot: *usize = @ptrFromInt(@intFromPtr(frame) - 8);
        return_address_slot.* = 0;
    }
}

/// Initial cpu context for a created fiber: pc at the naked trampoline,
/// sp at the entry frame (x86_64 leaves the 8-byte return-address slot the
/// trampoline compensates for), fp zeroed to terminate frame-pointer
/// walks. Mirrors `Io/Dispatch.zig` `concurrent` and the E9 spike.
fn initialContext(stack: Stack) fork_fiber.Context {
    const frame = entryFramePointer(stack);
    return switch (builtin.cpu.arch) {
        .aarch64 => .{
            .sp = @intFromPtr(frame),
            .fp = 0,
            .pc = @intFromPtr(&fiberEntryTrampoline),
        },
        .x86_64 => .{
            .rsp = @intFromPtr(frame) - 8,
            .rbp = 0,
            .rip = @intFromPtr(&fiberEntryTrampoline),
        },
        else => |arch| @compileError("kernel fiber entry trampoline not implemented for " ++ @tagName(arch)),
    };
}

/// First-switch trampoline (mirrors `Io/Dispatch.zig` `AsyncClosure.entry`
/// and the E9 spike's `fiberEntry`): a created fiber's context points here
/// with sp = the entry frame, so the trampoline moves sp into the first
/// parameter register and branches to `fiberMain`; the switch that resumed
/// this fiber leaves its `*const Switch` message in the second parameter
/// register (x1 / rsi).
///
/// The aarch64 trampoline additionally ZEROES the link register. At first
/// entry x30 holds a stale scheduler-side code address (the context switch
/// does not define it), and `fiberMain`'s prologue would store it as this
/// frame's return address — sending every native stack unwind that reaches
/// the fiber root (Debug-allocator allocation traces, panic reports, the
/// Phase 1.6 crash reporter) onward into a bogus "caller" whose unwind
/// rule dereferences the zeroed frame pointer and SEGFAULTS inside the
/// unwinder. With lr = 0, the fiber root's frame record is {fp: 0, ra: 0}
/// and `std.debug.StackIterator` terminates cleanly (`ret_addr <= 1` /
/// fp-sentinel). See `writeEntryFrame` for the x86_64 counterpart.
fn fiberEntryTrampoline() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ mov x0, sp
            \\ mov x30, xzr
            \\ b %[call]
            :
            : [call] "X" (&fiberMain),
        ),
        .x86_64 => asm volatile (
            \\ leaq 8(%%rsp), %%rdi
            \\ jmp %[call:P]
            :
            : [call] "X" (&fiberMain),
        ),
        else => |arch| @compileError("kernel fiber entry trampoline not implemented for " ++ @tagName(arch)),
    }
}

/// First function executing on a fresh fiber stack. Runs the entry
/// function, then finishes the fiber: marks `.finished` and — as the final
/// act on this stack — switches away to the scheduler. The stack is
/// released by `resumeFiber` AFTER that switch returns control there,
/// never here (the stack-lifetime invariant; module doc).
fn fiberMain(
    frame: *EntryFrame,
    first_message: *const fork_fiber.Switch,
) callconv(.withStackAlign(.c, entry_frame_alignment)) noreturn {
    _ = first_message;
    const kernel_fiber = frame.kernel_fiber;
    var execution = FiberExecution{ .kernel_fiber = kernel_fiber };
    kernel_fiber.entry_function(&execution, kernel_fiber.entry_argument);

    kernel_fiber.lifecycle_state = .finished;
    while (true) {
        // TSan: hand the current context back to the resuming thread before the
        // final machine switch away (so `resumeFiber` can then destroy this
        // fiber's TSan context off the current path).
        tsan.leaveToScheduler(kernel_fiber);
        // Final act: leave this stack for good. Control re-entering this
        // loop would mean the scheduler resumed a finished fiber —
        // `resumeFiber`'s entry check panics before that can happen; the
        // loop is the last-resort guard (a stray resume re-parks instead
        // of running off the stack into freed memory, matching the E9
        // spike's defensive shape).
        switchOneWay(&kernel_fiber.switch_context, &kernel_fiber.scheduler.?.resume_context);
    }
}

/// One-way switch: save the current cpu state into `save_into` and restore
/// `restore_from`.
inline fn switchOneWay(save_into: *fork_fiber.Context, restore_from: *fork_fiber.Context) void {
    const message: fork_fiber.Switch = .{ .old = save_into, .new = restore_from };
    _ = fork_fiber.contextSwitch(&message);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const CounterProbe = struct {
    entered: bool = false,
    iterations_completed: usize = 0,
    local_accumulator_result: u64 = 0,
    yield_budget: usize,
};

fn countingEntry(execution: *FiberExecution, argument: ?*anyopaque) void {
    const probe: *CounterProbe = @ptrCast(@alignCast(argument.?));
    probe.entered = true;
    // Local state that must survive on the fiber stack across every yield.
    var local_accumulator: u64 = 1;
    var iteration: usize = 0;
    while (iteration < probe.yield_budget) : (iteration += 1) {
        execution.yield();
        local_accumulator = local_accumulator *% 31 +% iteration;
        probe.iterations_completed = iteration + 1;
    }
    probe.local_accumulator_result = local_accumulator;
}

fn expectedCountingAccumulator(yield_budget: usize) u64 {
    var local_accumulator: u64 = 1;
    var iteration: usize = 0;
    while (iteration < yield_budget) : (iteration += 1) {
        local_accumulator = local_accumulator *% 31 +% iteration;
    }
    return local_accumulator;
}

test "FiberContext: run-to-completion fiber finishes and reclaims its stack" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    var probe = CounterProbe{ .yield_budget = 0 };
    var kernel_fiber = try init(&pool, countingEntry, &probe);
    try testing.expectEqual(LifecycleState.ready, kernel_fiber.lifecycle_state);
    try testing.expectEqual(@as(u32, 1), pool.statistics().live_stack_count);

    var scheduler = SchedulerContext{};
    try testing.expectEqual(ResumeOutcome.finished, resumeFiber(&scheduler, &kernel_fiber));
    try testing.expect(probe.entered);
    try testing.expectEqual(LifecycleState.reclaimed, kernel_fiber.lifecycle_state);

    // The stack went back to the pool (released by the scheduler side).
    const stats = pool.statistics();
    try testing.expectEqual(@as(u32, 0), stats.live_stack_count);
    try testing.expectEqual(@as(u32, 1), stats.cached_stack_count);
}

test "FiberContext: yield suspends and locals survive across resumes" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    const yield_budget = 5;
    var probe = CounterProbe{ .yield_budget = yield_budget };
    var kernel_fiber = try init(&pool, countingEntry, &probe);
    var scheduler = SchedulerContext{};

    var resume_count: usize = 0;
    while (true) {
        const outcome = resumeFiber(&scheduler, &kernel_fiber);
        resume_count += 1;
        if (outcome == .finished) break;
        try testing.expectEqual(LifecycleState.suspended, kernel_fiber.lifecycle_state);
        // After the k-th yield the fiber has completed k-1 post-yield
        // iterations (it yields at the top of each loop pass).
        try testing.expectEqual(resume_count - 1, probe.iterations_completed);
    }
    // One resume enters the fiber; each of the `yield_budget` yields needs
    // one more.
    try testing.expectEqual(@as(usize, yield_budget + 1), resume_count);
    try testing.expectEqual(@as(usize, yield_budget), probe.iterations_completed);
    // The fiber-stack-resident accumulator survived every switch.
    try testing.expectEqual(expectedCountingAccumulator(yield_budget), probe.local_accumulator_result);
    try testing.expectEqual(LifecycleState.reclaimed, kernel_fiber.lifecycle_state);
}

test "FiberContext: two fibers interleave on one scheduler" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    const yield_budget = 4;
    var first_probe = CounterProbe{ .yield_budget = yield_budget };
    var second_probe = CounterProbe{ .yield_budget = yield_budget };
    var first_fiber = try init(&pool, countingEntry, &first_probe);
    var second_fiber = try init(&pool, countingEntry, &second_probe);
    var scheduler = SchedulerContext{};

    // Strict round-robin until both finish; interleaving must not corrupt
    // either fiber's stack-resident state.
    var first_done = false;
    var second_done = false;
    while (!first_done or !second_done) {
        if (!first_done and resumeFiber(&scheduler, &first_fiber) == .finished) first_done = true;
        if (!second_done and resumeFiber(&scheduler, &second_fiber) == .finished) second_done = true;
    }
    try testing.expectEqual(expectedCountingAccumulator(yield_budget), first_probe.local_accumulator_result);
    try testing.expectEqual(expectedCountingAccumulator(yield_budget), second_probe.local_accumulator_result);
    try testing.expectEqual(@as(u32, 0), pool.statistics().live_stack_count);
}

test "FiberContext: spawn-floor shape — sequential spawns reuse one pooled stack" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    var scheduler = SchedulerContext{};
    var reused_base: ?[*]u8 = null;
    var spawn_index: usize = 0;
    while (spawn_index < 1000) : (spawn_index += 1) {
        var probe = CounterProbe{ .yield_budget = 0 };
        var kernel_fiber = try init(&pool, countingEntry, &probe);
        if (reused_base) |expected_base| {
            // LIFO pool: every spawn after the first reuses the same
            // reservation — the plan A.2.1 "no mmap on the spawn hot
            // path" property, asserted structurally.
            try testing.expectEqual(expected_base, kernel_fiber.stack.mapping.ptr);
        } else {
            reused_base = kernel_fiber.stack.mapping.ptr;
        }
        try testing.expectEqual(ResumeOutcome.finished, resumeFiber(&scheduler, &kernel_fiber));
        try testing.expect(probe.entered);
    }
    const stats = pool.statistics();
    try testing.expectEqual(@as(u32, 0), stats.live_stack_count);
    try testing.expectEqual(@as(u32, 1), stats.live_stack_peak);
    try testing.expectEqual(@as(u32, 1), stats.cached_stack_count);
}

const LifetimeProbe = struct {
    pool: *StackPool,
    sentinel_address: ?usize = null,
    sentinel_length: usize = 0,
    live_count_seen_on_stack: u32 = 0,
    cached_count_seen_on_stack: u32 = 0,
};

const lifetime_sentinel_byte: u8 = 0x5A;

fn lifetimeProbeEntry(execution: *FiberExecution, argument: ?*anyopaque) void {
    _ = execution;
    const probe: *LifetimeProbe = @ptrCast(@alignCast(argument.?));
    // While this code runs on the fiber's stack, the stack must still be
    // live in the pool's accounting (not yet released or cached).
    const stats = probe.pool.statistics();
    probe.live_count_seen_on_stack = stats.live_stack_count;
    probe.cached_count_seen_on_stack = stats.cached_stack_count;

    // Last act on this stack: write a sentinel into a stack-local buffer
    // through a volatile pointer (cannot be elided). Last-writer-wins then
    // proves ordering: if the pool's Debug poison fill (the release-side
    // write) lands AFTER this write — the correct order — the bytes read
    // back as poison once the fiber is reclaimed. If release ran while the
    // fiber was still on its stack (the Dispatch bug), this sentinel would
    // overwrite the poison and remain visible.
    var sentinel_buffer: [64]u8 = undefined;
    const sentinel_pointer: [*]volatile u8 = @ptrCast(&sentinel_buffer);
    for (0..sentinel_buffer.len) |index| sentinel_pointer[index] = lifetime_sentinel_byte;
    probe.sentinel_address = @intFromPtr(&sentinel_buffer);
    probe.sentinel_length = sentinel_buffer.len;
}

test "FiberContext: stack-lifetime invariant — poison lands only after the final switch" {
    if (!stack_pool.poison_on_release) return error.SkipZigTest;

    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    var probe = LifetimeProbe{ .pool = &pool };
    var kernel_fiber = try init(&pool, lifetimeProbeEntry, &probe);
    // Capture the usable range before reclamation invalidates the handle.
    const usable_bytes = kernel_fiber.stack.usable();

    var scheduler = SchedulerContext{};
    try testing.expectEqual(ResumeOutcome.finished, resumeFiber(&scheduler, &kernel_fiber));
    try testing.expectEqual(LifecycleState.reclaimed, kernel_fiber.lifecycle_state);

    // While the fiber body ran on the stack, the stack was still live.
    try testing.expectEqual(@as(u32, 1), probe.live_count_seen_on_stack);
    try testing.expectEqual(@as(u32, 0), probe.cached_count_seen_on_stack);

    // The stack must now be cached (peak 1 → cap = floor 2), so its bytes
    // are still mapped and inspectable.
    try testing.expectEqual(@as(u32, 1), pool.statistics().cached_stack_count);

    // The sentinel the fiber wrote as its final act must have been
    // OVERWRITTEN by the poison fill: poison-after-sentinel proves the
    // release-side write happened after the fiber's last on-stack write,
    // i.e. after the final switch.
    const sentinel_address = probe.sentinel_address.?;
    const usable_start = @intFromPtr(usable_bytes.ptr);
    try testing.expect(sentinel_address >= usable_start);
    try testing.expect(sentinel_address + probe.sentinel_length <= usable_start + usable_bytes.len);
    const sentinel_bytes: [*]const volatile u8 = @ptrFromInt(sentinel_address);
    for (0..probe.sentinel_length) |index| {
        try testing.expectEqual(stack_pool.poison_byte, sentinel_bytes[index]);
    }
}

const UnwindProbe = struct {
    frames_captured: usize = 0,
};

fn unwindProbeEntry(execution: *FiberExecution, argument: ?*anyopaque) void {
    _ = execution;
    const probe: *UnwindProbe = @ptrCast(@alignCast(argument.?));
    // Capture a native stack trace FROM the fiber stack. This pins both
    // unwind-safety properties of the module doc: termination at the
    // fiber root (fiberMain's {fp: 0, ra: 0} frame record) and the mapped
    // headroom above the root frame (`stack_top_unwind_headroom`) that
    // absorbs the std unwinder's over-reads around the record. The
    // capture either returns normally — success — or the unwinder crashes
    // the test loudly (observed pre-fix as SIGSEGV + handler deadlock).
    var address_buffer: [32]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{}, &address_buffer);
    probe.frames_captured = trace.return_addresses.len;
}

test "FiberContext: native stack unwinding terminates at the fiber root" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    var probe = UnwindProbe{};
    var kernel_fiber = try init(&pool, unwindProbeEntry, &probe);
    var scheduler = SchedulerContext{};
    try testing.expectEqual(ResumeOutcome.finished, resumeFiber(&scheduler, &kernel_fiber));

    // Stack tracing may be compiled out (`std.options.allow_stack_tracing`
    // false) — then the capture legitimately returns zero frames and the
    // test only proves the call did not crash. When tracing is on, the
    // walk must have produced at least one frame and stopped on its own.
    if (std.options.allow_stack_tracing) {
        try testing.expect(probe.frames_captured > 0);
        try testing.expect(probe.frames_captured <= 32);
    }
}

test "FiberContext: savedRegisters exposes the last-suspend pc/fp of a suspended fiber only" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    var probe = CounterProbe{ .yield_budget = 1 };
    var kernel_fiber = try init(&pool, countingEntry, &probe);

    // `.ready`: no code has run — there is no suspend point yet.
    try testing.expectEqual(@as(?SavedRegisters, null), savedRegisters(&kernel_fiber));

    var scheduler = SchedulerContext{};
    try testing.expectEqual(ResumeOutcome.yielded, resumeFiber(&scheduler, &kernel_fiber));
    try testing.expectEqual(LifecycleState.suspended, kernel_fiber.lifecycle_state);

    // `.suspended`: the yield's context switch saved the suspend point.
    const saved = savedRegisters(&kernel_fiber) orelse return error.TestUnexpectedResult;
    try testing.expect(saved.program_counter != 0);
    const usable_bytes = kernel_fiber.stack.usable();
    const usable_start = @intFromPtr(usable_bytes.ptr);
    const usable_end = usable_start + usable_bytes.len;
    try testing.expect(saved.frame_pointer >= usable_start);
    try testing.expect(saved.frame_pointer < usable_end);
    try testing.expect(saved.stack_pointer >= usable_start);
    try testing.expect(saved.stack_pointer < usable_end);
    try testing.expect(saved.stack_pointer <= saved.frame_pointer);

    // Run to completion: a reclaimed fiber has no walkable suspend point
    // (its stack has already returned to the pool).
    try testing.expectEqual(ResumeOutcome.finished, resumeFiber(&scheduler, &kernel_fiber));
    try testing.expectEqual(@as(?SavedRegisters, null), savedRegisters(&kernel_fiber));
}

test "FiberContext: reclaimWithoutResume releases a never-run fiber's stack" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    var probe = CounterProbe{ .yield_budget = 0 };
    var kernel_fiber = try init(&pool, countingEntry, &probe);
    try testing.expectEqual(LifecycleState.ready, kernel_fiber.lifecycle_state);
    try testing.expectEqual(@as(u32, 1), pool.statistics().live_stack_count);

    // Kill path (P1-J4): the fiber never runs — no code ever touched its
    // stack — so the scheduler may reclaim it directly.
    reclaimWithoutResume(&kernel_fiber);
    try testing.expectEqual(LifecycleState.reclaimed, kernel_fiber.lifecycle_state);
    try testing.expect(!probe.entered);

    const stats = pool.statistics();
    try testing.expectEqual(@as(u32, 0), stats.live_stack_count);
    try testing.expectEqual(@as(u32, 1), stats.cached_stack_count);
}

test "FiberContext: reclaimWithoutResume releases a suspended fiber's stack after its last switch away" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    const yield_budget = 3;
    var probe = CounterProbe{ .yield_budget = yield_budget };
    var kernel_fiber = try init(&pool, countingEntry, &probe);
    var scheduler = SchedulerContext{};

    // Run the fiber into its first suspension: its stack now holds live
    // frames, and its cpu state was saved by the yield's context switch.
    try testing.expectEqual(ResumeOutcome.yielded, resumeFiber(&scheduler, &kernel_fiber));
    try testing.expectEqual(LifecycleState.suspended, kernel_fiber.lifecycle_state);
    try testing.expect(probe.entered);

    // Kill path (P1-J4): the suspended fiber will never be resumed, so it
    // has provably left its stack — the invariant's suspension analogue.
    reclaimWithoutResume(&kernel_fiber);
    try testing.expectEqual(LifecycleState.reclaimed, kernel_fiber.lifecycle_state);
    // The entry function never completed (it was abandoned mid-yield).
    try testing.expect(probe.iterations_completed < yield_budget);

    const stats = pool.statistics();
    try testing.expectEqual(@as(u32, 0), stats.live_stack_count);
    try testing.expectEqual(@as(u32, 1), stats.cached_stack_count);
}

// ---------------------------------------------------------------------------
// Miscompilation canary.
//
// Guards against building the kernel with a compiler that silently drops
// the aarch64 `.x30` clobber of `std.Io.fiber.contextSwitch` (stock Zig
// 0.16.0; fixed in the fork at 74c0b87fe5/6a425dbaeb — see the E9 "FORK
// BUG" section of docs/concurrency-bench-results.md). Under such a
// compiler at ReleaseFast, LLVM treats x30 as call-preserved across the
// switch asm; since the asm clobbers every other general-purpose register,
// the register allocator preferentially parks values that live across the
// switch in x30 — and a resumed fiber then observes whatever a DIFFERENT
// context left there (E9 observed fiberMain's argument pointer arriving as
// garbage). This test keeps several values live across many interleaved
// switches between two fibers and checks exact results, so a dropped
// clobber produces a loud checksum mismatch or a crash rather than silent
// corruption. It passes trivially in Debug; the `test-kernel` step runs it
// at ReleaseFast, where it bites.
// ---------------------------------------------------------------------------

const CanaryWorkload = struct {
    salt: u64,
    yield_budget: usize,
    resumes_observed: usize = 0,
    final_checksum: u64 = 0,
};

fn canaryEntry(execution: *FiberExecution, argument: ?*anyopaque) void {
    const workload: *CanaryWorkload = @ptrCast(@alignCast(argument.?));
    // All three of `workload` (a pointer), `local_checksum`, and
    // `remaining` are live across every switch below — prime candidates
    // for x30 under a clobber-dropping compiler.
    var local_checksum: u64 = workload.salt;
    var remaining: usize = workload.yield_budget;
    while (remaining > 0) : (remaining -= 1) {
        execution.yield();
        workload.resumes_observed += 1;
        local_checksum = local_checksum *% 6364136223846793005 +% workload.salt;
    }
    workload.final_checksum = local_checksum;
}

fn expectedCanaryChecksum(salt: u64, yield_budget: usize) u64 {
    var checksum: u64 = salt;
    var remaining: usize = yield_budget;
    while (remaining > 0) : (remaining -= 1) {
        checksum = checksum *% 6364136223846793005 +% salt;
    }
    return checksum;
}

test "FiberContext: miscompilation canary — live values across many switches (x30/lr clobber)" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    const yield_budget = 10_000;
    var first_workload = CanaryWorkload{ .salt = 0x9E3779B97F4A7C15, .yield_budget = yield_budget };
    var second_workload = CanaryWorkload{ .salt = 0xD1B54A32D192ED03, .yield_budget = yield_budget };
    var first_fiber = try init(&pool, canaryEntry, &first_workload);
    var second_fiber = try init(&pool, canaryEntry, &second_workload);
    var scheduler = SchedulerContext{};

    // Alternate the two fibers so every switch-in restores a context whose
    // registers another fiber's execution has since replaced.
    var first_done = false;
    var second_done = false;
    while (!first_done or !second_done) {
        if (!first_done and resumeFiber(&scheduler, &first_fiber) == .finished) first_done = true;
        if (!second_done and resumeFiber(&scheduler, &second_fiber) == .finished) second_done = true;
    }

    try testing.expectEqual(@as(usize, yield_budget), first_workload.resumes_observed);
    try testing.expectEqual(@as(usize, yield_budget), second_workload.resumes_observed);
    try testing.expectEqual(
        expectedCanaryChecksum(first_workload.salt, yield_budget),
        first_workload.final_checksum,
    );
    try testing.expectEqual(
        expectedCanaryChecksum(second_workload.salt, yield_budget),
        second_workload.final_checksum,
    );
}

// ---------------------------------------------------------------------------
// Switch canaries.
//
// The canary above finds a register which the switch loses only if the
// compiler happens to keep something in it. These two provoke it. One holds
// more live values across a switch than the compiler has registers, and the
// other side overwrites every register: a register which the compiler
// allocates but believes to be preserved comes back wrong. The other reads a
// thread-local on both sides of a switch that moves the fiber to another
// thread. Neither needs a crash to fail, except for a switch that loses its
// message, which goes to a random address.
// ---------------------------------------------------------------------------

/// More values than the compiler has general registers or vector registers, so
/// that it keeps one in every register which it believes the switch preserves.
const register_canary_value_count = 40;

const RegisterCanary = struct {
    integers_before: [register_canary_value_count]u64 = undefined,
    integers_after: [register_canary_value_count]u64 = @splat(0),
    vectors_before: [register_canary_value_count]@Vector(2, u64) = undefined,
    vectors_after: [register_canary_value_count]@Vector(2, u64) = @splat(@splat(0)),
    countdown: u64 = undefined,
    countdown_ended: bool = false,
    /// Divided on both sides of the switch. On a CPU with SVE the compiler
    /// divides vectors under a predicate register, which it sets only once if
    /// it believes that the switch preserves it. A lane that is not set in the
    /// predicate register keeps its dividend.
    dividend: @Vector(4, u32) = .{ 100, 200, 300, 400 },
    divisor: @Vector(4, u32) = .{ 10, 10, 10, 10 },
    quotients: [2]@Vector(4, u32) = undefined,
};

/// The context on the other side of the register canary's switch.
const RegisterOverwriter = extern struct {
    context: fork_fiber.Context,
    /// What it leaves in the registers. The canary may keep a pointer in a lost
    /// register and must not crash then, so this is the address of a second
    /// canary, which nobody reads.
    decoy: *RegisterCanary,
};

/// Overwrites every register, clears the zero flag, and switches back.
fn overwriteRegisters() callconv(.naked) noreturn {
    const overwrite_all = comptime instructions: {
        @setEvalBranchQuota(100_000);
        var instructions: []const u8 = "";
        for (2..31) |number| {
            if (number == 18 and builtin.os.tag.isDarwin()) continue; // the system's register
            if (number == 29) continue; // the frame pointer, which a switch restores
            instructions = instructions ++ std.fmt.comptimePrint("mov x{d}, x0\n", .{number});
        }
        for (0..32) |number| {
            instructions = instructions ++ std.fmt.comptimePrint("dup v{d}.2d, x0\n", .{number});
        }
        if (builtin.cpu.has(.aarch64, .sve)) for (0..16) |number| {
            instructions = instructions ++ std.fmt.comptimePrint("pfalse p{d}.b\n", .{number});
        };
        break :instructions instructions;
    };
    // x1 holds the message of the switch which came here: the contexts of the
    // canary and of this function. It is also the result of the canary's
    // switch, which the canary ignores, so it can hold the address to return to.
    asm volatile (
        \\ldp x2, x0, [x1]
        \\ldr x0, [x0, %[decoy_offset]]
        \\ldp x3, fp, [x2]
        \\ldr x1, [x2, #16]
        \\mov sp, x3
        \\
    ++ overwrite_all ++
        \\cmp x0, #0
        \\br x1
        :
        : [decoy_offset] "i" (@offsetOf(RegisterOverwriter, "decoy")),
    );
}

/// `message` comes first so that it does not arrive in x1, where the switch
/// takes it: the compiler has to move it there.
noinline fn holdValuesAcrossSwitch(message: *const fork_fiber.Switch, canary: *volatile RegisterCanary) void {
    canary.quotients[0] = canary.dividend / canary.divisor;
    var integers: [register_canary_value_count]u64 = undefined;
    inline for (&integers, 0..) |*integer, index| integer.* = canary.integers_before[index];
    var vectors: [register_canary_value_count]@Vector(2, u64) = undefined;
    inline for (&vectors, 0..) |*vector, index| vector.* = canary.vectors_before[index];
    // The countdown is stored before the switch and tested after it, which
    // lets the compiler use the flags of the subtraction for the test.
    const countdown = canary.countdown - 1;
    canary.countdown = countdown;
    _ = fork_fiber.contextSwitch(message);
    canary.countdown_ended = countdown == 0;
    inline for (integers, 0..) |integer, index| canary.integers_after[index] = integer;
    inline for (vectors, 0..) |vector, index| canary.vectors_after[index] = vector;
    canary.quotients[1] = canary.dividend / canary.divisor;
}

test "FiberContext: the switch preserves every register the compiler relies on" {
    if (builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    var canary = RegisterCanary{ .countdown = 1 };
    for (&canary.integers_before, &canary.vectors_before, 1..) |*integer, *vector, number| {
        integer.* = number *% 0x9E3779B97F4A7C15;
        vector.* = .{ ~integer.*, integer.* +% 1 };
    }
    var decoy = RegisterCanary{};
    var canary_context: fork_fiber.Context = undefined;
    var overwriter = RegisterOverwriter{
        .context = .{ .sp = 0, .fp = 0, .pc = @intFromPtr(&overwriteRegisters) },
        .decoy = &decoy,
    };

    holdValuesAcrossSwitch(&.{ .old = &canary_context, .new = &overwriter.context }, &canary);

    try testing.expectEqualSlices(u64, &canary.integers_before, &canary.integers_after);
    try testing.expectEqualSlices(@Vector(2, u64), &canary.vectors_before, &canary.vectors_after);
    try testing.expect(canary.countdown_ended);
    try testing.expectEqual([2]@Vector(4, u32){ .{ 10, 20, 30, 40 }, .{ 10, 20, 30, 40 } }, canary.quotients);
}

threadlocal var canary_thread_number: u32 = 0;

fn threadLocalCanaryEntry(execution: *FiberExecution, argument: ?*anyopaque) void {
    const seen_thread_numbers: *[2]u32 = @ptrCast(@alignCast(argument.?));
    seen_thread_numbers[0] = canary_thread_number;
    execution.yield();
    seen_thread_numbers[1] = canary_thread_number;
}

fn resumeOnThread(thread_number: u32, kernel_fiber: *KernelFiber, outcome: *ResumeOutcome) void {
    canary_thread_number = thread_number;
    var scheduler = SchedulerContext{};
    outcome.* = resumeFiber(&scheduler, kernel_fiber);
}

test "FiberContext: a fiber reads the thread-locals of the thread which resumed it" {
    var pool = StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();

    var seen_thread_numbers: [2]u32 = undefined;
    var kernel_fiber = try init(&pool, threadLocalCanaryEntry, &seen_thread_numbers);

    var first_outcome: ResumeOutcome = undefined;
    resumeOnThread(1, &kernel_fiber, &first_outcome);
    try testing.expectEqual(ResumeOutcome.yielded, first_outcome);

    var second_outcome: ResumeOutcome = undefined;
    const other_thread = try std.Thread.spawn(.{}, resumeOnThread, .{ 2, &kernel_fiber, &second_outcome });
    other_thread.join();
    try testing.expectEqual(ResumeOutcome.finished, second_outcome);

    try testing.expectEqual([2]u32{ 1, 2 }, seen_thread_numbers);
}
