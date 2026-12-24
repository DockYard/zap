//! Process control block (PCB) for the Zap concurrency kernel.
//!
//! Phase 1 item 1.1 of `docs/concurrency-implementation-plan.md` (job
//! P1-J1), implementing the plan §3 process definition: *a process is a
//! fiber (fixed guard-paged lazy-commit stack reservation) + a manager
//! context (vtable + state pointer in the process control block) + a
//! mailbox + a preemption budget + a drop-list of external resources + a
//! pid table slot.* This module defines the control block and its state
//! machine; spawn/exit/teardown orchestration is Phase 1 item 1.4 and the
//! mailbox is P1-J3.
//!
//! ## Pid identity (P1-J2 wiring)
//!
//! Identity lives in the generational pid table (`pid_table.zig`). A PCB
//! is born with `Pid.invalid`; the spawn path registers it (`register`)
//! to obtain its pid at creation, and the exit path unregisters it
//! (`unregister`) in the `.exiting` state — BEFORE manager teardown, so
//! every subsequent lookup dead-letters instead of observing a heap that
//! is being torn down. Those two calls are the creation/finish seams the
//! 1.4 spawn/exit orchestration will drive.
//!
//! ## Mailbox ownership and the teardown seam (P1-J3)
//!
//! The PCB owns its mailbox by value: a Vyukov intrusive MPSC queue
//! (`mailbox.zig`) whose empty state references its own embedded stub
//! envelope — which is why `init` constructs the PCB IN PLACE at its
//! final address (the same pinning `register` already demanded). Senders
//! resolve the pid (`pid_table.lookup`) and push envelopes drawn from
//! the shared envelope page pool (`envelope_pool.zig`); only the owning
//! process pops.
//!
//! Teardown seam (wired by 1.4/J4, in this order): (1) `unregister` the
//! pid — new senders dead-letter from that instant; (2) drain the
//! mailbox (`pop` until `.empty`, bounded-retrying `.transient_gap`) and
//! `envelope_pool.free` every envelope — dead-lettering the payloads;
//! (3) `abandon()` the process's envelope-pool `Handle` — its sender
//! side — so pages with still-in-flight envelopes are reclaimed by
//! their receivers (mimalloc-style abandon/reclaim, `envelope_pool.zig`);
//! (4) `manager.teardown()`. The pool `Handle` is created by the 1.4
//! spawn path and is deliberately NOT a PCB field yet: whether handles
//! bind per-process or per-scheduler-thread is a Phase 4 decision
//! (`envelope_pool.zig`, "Multi-producer posture").
//!
//! ## Manager binding (placeholder discipline)
//!
//! `ManagerContext` carries an opaque state pointer plus a minimal vtable —
//! enough for Phase 1 kernel tests, which drive it with a std-allocator-
//! backed test manager. Binding the REAL manager ABI
//! (`docs/memory-manager-abi.md`: `ZapManagerDescriptor`, capability
//! vtables, `zap_active_manager` symbol families) lands in later phases
//! of the plan: Phase 2 item 2.4 binds the real manifest manager (ARC)
//! with adoption semantics; Phase 3 items 3.1/3.3 add the per-spawn
//! manager families. When each landing arrives, this vtable is replaced
//! by (not layered over) the manager-ABI entry points, per the
//! no-fallbacks rule.
//!
//! ## Per-quantum current-process discipline (plan A.2.4 / A.3)
//!
//! Kernel entry points receive the `*ProcessControlBlock` as a parameter;
//! nothing in this module reads scheduler thread-local state. The scheduler
//! resolves the current process once per scheduling quantum and threads the
//! pointer through — E10 measured per-site TLV reads at +13.8% on the
//! pure-alloc shape, so re-resolution per call site is banned by design.
//!
//! ## Concurrency: PCB fields are owner-only
//!
//! Every PCB field is OWNER-ONLY: it is read and mutated only by the
//! owning process's own execution, or by the scheduler thread while the
//! process is not running (in Phase 1 these are the same thread; the
//! phrasing is the Phase 4 contract). Nothing in the PCB is thread-safe
//! by itself — the one deliberate exception is the mailbox, whose PUSH
//! side is any-thread by design (`mailbox.zig`). Foreign threads that
//! hold a PCB pointer from `pid_table.lookup` may push to the mailbox
//! and nothing else; `introspection.zig`'s cross-thread snapshots read
//! `state` on the documented best-effort basis.
//!
//! Phase 4 (M:N schedulers) — DONE (P4-J1): `state` is now an atomic
//! (`std.atomic.Value(ProcessState)`) because under M:N a process's state is
//! written by the scheduler running its quantum, read by a wake handshake on a
//! producer thread, and read best-effort by cross-thread `introspection.zig`
//! snapshots — three threads, so a plain field would be a data race. Every
//! OTHER PCB field stays owner-only: the wake/steal atomics
//! (`scheduler.zig`'s `park_state`, the run-queue lock, the wake stack) supply
//! the happens-before that orders one scheduler's quantum strictly before the
//! next scheduler's quantum for the same process, so non-atomic PCB fields
//! (mailbox consumer state, drop-list, budget) are touched by exactly one
//! thread at a time. `state` is atomic on top of that ordering so the
//! best-effort introspection read never tears.

const std = @import("std");
const fiber_context = @import("fiber_context.zig");
const pid_table = @import("pid_table.zig");
const mailbox_module = @import("mailbox.zig");
const signal_module = @import("signal.zig");
const blob_module = @import("blob.zig");
const observability_module = @import("observability.zig");
const socket_table = @import("socket_table.zig");
const socket_io = @import("socket_io.zig");
const root_provider_abi = @import("root_provider_abi.zig");

/// Process identifier — the generational pid of `pid_table.zig` (plan
/// Phase 1 item 1.2, locked design decision 4): `{slot, generation,
/// model bits, node bits}` packed into 64 bits. Re-exported here because
/// the PCB carries it; the table module owns the definition.
pub const Pid = pid_table.Pid;

/// Scheduling/lifecycle state of a process (plan §3). The legal
/// transitions are encoded in `isLegalTransition`; `transitionTo` enforces
/// them.
pub const ProcessState = enum(u8) {
    /// Allocated by spawn but not yet admitted to a run queue.
    embryo,
    /// Admitted; waiting in a run queue for a scheduler.
    runnable,
    /// Executing on a scheduler right now.
    running,
    /// Suspended awaiting an event (receive/timer/IO); off the run queues.
    waiting,
    /// Evacuated to the blocking / dirty-scheduler pool (P4-J3): the process
    /// yielded a `Process.blocking` call, its fiber runs on a dedicated
    /// blocking-pool OS thread, and its core scheduler is freed to run its
    /// other processes. Off the core run queues for the whole blocking episode;
    /// a completed blocking op RE-ATTACHES the process (`.blocking → .runnable`)
    /// onto a core. Distinct from `.waiting`: a `.waiting` process is parked on
    /// an event its own core will observe, whereas a `.blocking` process is
    /// executing native code on ANOTHER thread and cannot be torn down until it
    /// re-attaches (its fiber stack is live off-core).
    blocking,
    /// Tearing down (normal exit, crash, or kill). Terminal.
    exiting,
};

/// Whether a process may move from `from` to `to`.
///
/// * `embryo → runnable` — spawn admission (Phase 1.4).
/// * `embryo → exiting` — spawn-path failure aborts the embryo before
///   admission.
/// * `runnable → running` — a scheduler picked the process up.
/// * `runnable → exiting` — killed while queued (untrappable `kill`).
/// * `running → runnable` — preempted (budget exhausted) or yielded.
/// * `running → waiting` — suspended in receive/timer/IO.
/// * `running → blocking` — evacuated to the blocking pool by a
///   `Process.blocking` call (P4-J3).
/// * `running → exiting` — returned from its entry, crashed, or was
///   killed at a safepoint.
/// * `waiting → runnable` — woken by message/timer/IO completion.
/// * `waiting → exiting` — killed while suspended.
/// * `blocking → runnable` — the blocking op completed and the process
///   re-attached onto a core (P4-J3).
/// * `blocking → exiting` — killed / reaped after re-attach (the kill takes
///   effect once the off-core fiber returns; a `.blocking` process is never
///   torn down while its fiber is live on a pool thread).
/// * `exiting` is terminal — nothing leaves it.
pub fn isLegalTransition(from: ProcessState, to: ProcessState) bool {
    return switch (from) {
        .embryo => to == .runnable or to == .exiting,
        .runnable => to == .running or to == .exiting,
        .running => to == .runnable or to == .waiting or to == .blocking or to == .exiting,
        .waiting => to == .runnable or to == .exiting,
        .blocking => to == .runnable or to == .exiting,
        .exiting => false,
    };
}

/// Default preemption budget granted to a process at every scheduling
/// quantum, counted in reductions (safepoint polls decrement it — plan
/// Phase 2 item 2.5). 4000 mirrors BEAM's `CONTEXT_REDS`; the value is a
/// starting point to be tuned by the E2 gate measurements, not a contract.
pub const default_preemption_budget: u32 = 4000;

/// The per-quantum reduction budget the compiler-emitted safepoints see
/// (plan item 2.5, P2-J6). The scheduler publishes it at quantum entry
/// (`runQuantum`); it seeds the layer-2 bare-back-edge poll's loop-local
/// reduction counter that the ZIR builder emits into alloc-free loops.
/// Read-only from compiled code. `pub export` so a ZIR-emitted safepoint
/// in a user binary links against this symbol; with the concurrency gate
/// OFF no compiled code references it, so it costs nothing (plan §3
/// zero-cost guarantee). Homed here — the leaf module both `scheduler`
/// (writer) and `abi` (the slow-path reader) import — to avoid a
/// scheduler↔abi import cycle.
///
/// `threadlocal` (P4-J1, plan §5 Phase 4): under M:N schedulers, every
/// scheduler thread runs a DIFFERENT process's quantum simultaneously, so a
/// single binary-wide budget would be clobbered across cores (a data race and
/// a correctness bug — one core's preemption budget stomping another's). Each
/// scheduler thread owns its running process's budget in its own TLS slot; the
/// scheduler writes it at quantum entry (`runQuantum`). Costless with the gate
/// OFF (unreferenced). The Darwin TLV read cost is the price of per-core
/// current-process state; the J2 register/parameter-threading ceiling recovers
/// it (plan Appendix A.4 OQ1).
pub export threadlocal var zap_proc_reductions_budget: u32 = default_preemption_budget;

/// The layer-1 alloc-piggyback running reduction counter (plan item 2.5,
/// P2-J6). The runtime's allocation hot path decrements it once per cell
/// allocation and takes the slow path (`zap_proc_safepoint_slow`) when it
/// reaches zero; the slow path refreshes it from `zap_proc_reductions_budget`
/// via `refreshReductionCounter`. Distinct from the layer-2 loop-local
/// counter, which lives in the emitted loop's frame (a register after
/// LLVM promotion) so a tight numeric loop pays only a register decrement.
/// `pub export` for the same linkage reason as `zap_proc_reductions_budget`;
/// `threadlocal` for the same M:N reason (P4-J1): each scheduler thread
/// decrements ITS running process's counter, never a shared global.
pub export threadlocal var zap_proc_reductions_remaining: u32 = default_preemption_budget;

/// Refresh the layer-1 alloc running counter to a fresh quantum's budget.
/// Called by the C-ABI slow path (`zap_proc_safepoint_slow`) — including
/// when no process is current (allocations during runtime bootstrap reach
/// the slow path before the root process is scheduled), so pre-process
/// allocations do not re-enter the slow path on every call.
pub fn refreshReductionCounter() void {
    zap_proc_reductions_remaining = zap_proc_reductions_budget;
}

/// The current process's PRIVATE per-process manager context (plan item 3.1
/// / A.4 OQ1, P3-J1) — the scheduler↔runtime seam that routes each process's
/// compiled-code allocations to its OWN private heap. The scheduler publishes
/// the running process's `manager.manager_state` here at quantum entry
/// (`scheduler.zig`, `runQuantum`) and restores the prior value at quantum
/// exit; the runtime's allocation hot path reads it (gate ON) instead of the
/// binary-wide singleton, so a `List`/`Map`/`String`/box a process builds —
/// and every message it adopts through the deep-copy walker — lands in that
/// process's private context and is wholesale-freed with it at teardown.
///
/// A.4 OQ1 resolution: this PUBLISHED-per-quantum read from a stable memory
/// location beats the Phase-2 ambient `zap_proc_current()` per-allocation
/// lookup (a call) — measured in `docs/concurrency-bench-results.md` § OQ1;
/// full register/parameter threading is the J2 monomorphization ceiling. The
/// driver's execution context publishes the runtime's bootstrap binding here
/// (`publishDriverExecution`, P0-09) so out-of-quantum allocations (startup,
/// atexit) resolve a valid heap even though no process is current. Written
/// only by the execution-context publication below, so it always equals
/// `current_execution.binding`. `pub export` for the same cross-object
/// linkage reason as `zap_proc_reductions_budget`; unreferenced (and thus
/// costless) with the concurrency gate OFF — the runtime reads it only under
/// the comptime gate (plan §3 zero-cost guarantee).
///
/// `threadlocal` (P4-J1, plan §5 Phase 4 — THE sacred-invariant enabler): under
/// M:N schedulers, N scheduler threads each run a DIFFERENT process's quantum at
/// the same instant, each routing its process's allocations to that process's
/// OWN private heap. A single binary-wide global would be clobbered across cores
/// — every core's alloc hot path would resolve the LAST writer's context,
/// mixing two processes' heaps and violating the scheduler-local-refcount
/// invariant (Constraint 3). Per-thread state makes each core's current-context
/// read see only its own running process. The scheduler writes this thread's
/// slot at quantum entry and restores it at quantum exit (`runQuantum`); the
/// runtime's alloc hot path reads this thread's slot. The Darwin TLV read is the
/// per-core cost; J2 register/parameter threading is the recovery ceiling.
pub export threadlocal var zap_proc_active_arc_context: ?*anyopaque = null;

/// Minimal per-process memory-manager binding for Phase 1 kernel tests.
/// See the module doc's "Manager binding" section: the real manager-ABI
/// wiring replaces this vtable in Phase 2 item 2.4 (manifest ARC manager,
/// adoption semantics) and Phase 3 items 3.1/3.3 (per-spawn manager
/// families).
pub const ManagerVTable = struct {
    /// Allocate `byte_length` bytes at `alignment` from the process's
    /// manager. Returns null on exhaustion.
    allocate: *const fn (manager_state: ?*anyopaque, byte_length: usize, alignment: std.mem.Alignment) ?[*]u8,
    /// Release one allocation made by `allocate`.
    deallocate: *const fn (manager_state: ?*anyopaque, memory: [*]u8, byte_length: usize, alignment: std.mem.Alignment) void,
    /// Wholesale teardown at process exit (plan Phase 1 item 1.4:
    /// "wholesale arena/slab free on exit") — releases every live
    /// allocation of this process in one call.
    teardown: *const fn (manager_state: ?*anyopaque) void,
    /// Bytes currently live in this process's heap (plan Phase 1 item
    /// 1.6, the per-process "heap bytes" observability surface). The
    /// value is payload bytes — allocated minus deallocated request
    /// sizes — with manager-defined exactness: the Phase 1 test managers
    /// count requested bytes exactly; a real manager may report its
    /// internal accounting granularity instead. Advisory, never
    /// load-bearing; `teardown` returns it to zero.
    heapByteCount: *const fn (manager_state: ?*anyopaque) usize,
    /// Reset this process's ITERATION heap region to the receive-back-edge
    /// watermark (plan item 6.4, P6-J4 — the arena auto-reset). Called by
    /// `zap_proc_receive_iteration_reset`, which the compiler emits ONLY at
    /// receive sites whose iteration closure it PROVED (`src/receive_reset.zig`
    /// — no allocation made after the watermark is reachable at the receive
    /// point), so the reclamation here is sound by construction. Semantics are
    /// manager-governed: a BULK_OR_NEVER manager exposing the `ARSR`
    /// capability (Arena) captures a watermark on the first call and bulk-
    /// frees back to it on every later call; every other model keeps the
    /// default NO-OP (ARC/ORC already reclaimed deterministically via drops,
    /// Tracking frees at last use, Leak/NoOp never reclaim by design). The
    /// default keeps every existing vtable literal valid — only bindings that
    /// discover `ARSR` override it.
    iterationHeapReset: *const fn (manager_state: ?*anyopaque) void = defaultIterationHeapReset,
};

/// The `ManagerVTable.iterationHeapReset` default: no bulk-reset capability,
/// nothing to reclaim — the sound conservative behavior for every manager
/// that does not expose `ARSR` (see the field doc).
pub fn defaultIterationHeapReset(manager_state: ?*anyopaque) void {
    _ = manager_state;
}

/// Placeholder destructor for a PCB's `socket_sweep_node` before the socket
/// bridge installs the real one (`abi.zig`). The node is NEVER pushed onto
/// the drop-list while this placeholder is installed — the bridge sets the
/// real destructor AND registers the node in the same step, and clears the
/// flag on `init` — so reaching here means the drop-list ran an
/// unregistered node, a kernel bug.
fn unregisteredSocketSweepDestructor(node: *DropListNode) void {
    @branchHint(.cold);
    _ = node;
    @panic("socket_sweep_node destructor ran before the socket bridge installed it — kernel bug");
}

/// The relocation half of a `ManagerAdmission`: present only when the
/// process's manager is REFCOUNT_V1 v1.2 (it has the relocate slots) AND
/// attests a non-zero relocation domain through the descriptor-only `RLOC`
/// capability (manager ABI §8.9). A region may move only between two
/// processes whose admitted domains are equal.
pub const RelocationAdmission = struct {
    /// The single domain this process's manager detaches into and adopts
    /// from. Never the reserved all-zero id.
    domain: mailbox_module.RelocationDomainId,
    /// The manager's reclaim authority for a region this process detaches
    /// and nobody adopts (an orphan).
    free_detached_region: mailbox_module.RegionReclaimFn,
};

/// The immutable per-process manager facts, minted at exactly ONE point
/// (the kernel's `createProcessBinding`) when the process is spawned, and
/// carried in its `ManagerContext` — so in `PCB.manager` — for that pid
/// generation's whole life. The pid's 2-bit model field is taken from
/// `model`, so the pid bits and the binding can never disagree.
pub const ManagerAdmission = struct {
    /// Layout version of this record (`current_version`). Later programs
    /// extend the admission (root-provider fields, the codegen profile);
    /// they bump it so a reader can tell which facts were minted.
    version: u16,
    /// The reclamation model decoded from the manager's `declared_caps`.
    model: pid_table.ReclamationModel,
    /// The relocation admission, or null when the process is not
    /// relocation-admitted (every move to or from it copies).
    relocation: ?RelocationAdmission,

    /// The admission layout version this kernel mints.
    pub const current_version: u16 = 1;

    /// An admission for a manager that is never relocation-admitted — the
    /// scheduler-level test managers, which have no capability descriptors.
    pub fn withoutRelocation(model: pid_table.ReclamationModel) ManagerAdmission {
        return .{ .version = current_version, .model = model, .relocation = null };
    }
};

/// The ONE relocation comparison (spec §3.1): whether a region detached into
/// `witness_domain` may be enqueued into, or adopted by, a process holding
/// `receiver`. True only when the receiver is relocation-admitted and its
/// domain equals `witness_domain`. A zero domain never matches anything,
/// including another zero domain (I6). Used by the authoritative enqueue and
/// the receive-side begin-adopt.
pub fn relocationAdmissible(witness_domain: mailbox_module.RelocationDomainId, receiver: ManagerAdmission) bool {
    if (witness_domain.isZero()) return false;
    const receiver_relocation = receiver.relocation orelse return false;
    return receiver_relocation.domain.high == witness_domain.high and
        receiver_relocation.domain.low == witness_domain.low;
}

/// A process's manager binding: opaque per-process manager state plus the
/// dispatch vtable (the plan §3 "manager context" PCB field; the plan
/// A.2.5 monomorphized hot paths bypass this vtable — it serves cold
/// paths and Phase 1 tests), plus the immutable admission minted with it.
pub const ManagerContext = struct {
    /// Opaque per-process manager instance state.
    manager_state: ?*anyopaque,
    /// Dispatch table; see `ManagerVTable`.
    vtable: *const ManagerVTable,
    /// The per-process manager facts minted with this binding (see
    /// `ManagerAdmission`). The scheduler stamps the pid's model bits from
    /// `admission.model`.
    admission: ManagerAdmission,

    /// Allocate through the vtable. Convenience for cold paths and tests.
    pub fn allocate(manager: ManagerContext, byte_length: usize, alignment: std.mem.Alignment) ?[*]u8 {
        return manager.vtable.allocate(manager.manager_state, byte_length, alignment);
    }

    /// Deallocate through the vtable. Convenience for cold paths and tests.
    pub fn deallocate(manager: ManagerContext, memory: [*]u8, byte_length: usize, alignment: std.mem.Alignment) void {
        manager.vtable.deallocate(manager.manager_state, memory, byte_length, alignment);
    }

    /// Wholesale exit teardown through the vtable.
    pub fn teardown(manager: ManagerContext) void {
        manager.vtable.teardown(manager.manager_state);
    }

    /// Bytes currently live in the process heap, through the vtable
    /// (observability, plan item 1.6 — see `ManagerVTable.heapByteCount`
    /// for the exactness contract).
    pub fn heapByteCount(manager: ManagerContext) usize {
        return manager.vtable.heapByteCount(manager.manager_state);
    }

    /// Reset the iteration heap region to the receive-back-edge watermark,
    /// through the vtable (plan item 6.4 — see
    /// `ManagerVTable.iterationHeapReset` for the per-model semantics and
    /// the compiler-proof precondition).
    pub fn iterationHeapReset(manager: ManagerContext) void {
        manager.vtable.iterationHeapReset(manager.manager_state);
    }
};

/// Intrusive node of a process's drop-list: external (non-heap) resources
/// — fds, FFI handles — registered for destruction at process exit
/// (plan §3). Population and the exit-time run are Phase 1 item 1.4; the
/// PCB carries the typed head from day one so the teardown path never
/// needs a layout change.
pub const DropListNode = struct {
    /// Next registered resource (LIFO — destructors run newest-first).
    next: ?*DropListNode = null,
    /// Destroys the resource owning this node.
    destructor: *const fn (node: *DropListNode) void,
};

// ---------------------------------------------------------------------------
// The raise record (P0-01)
//
// A raised `Error` box crosses an abnormal return — from the raising frame to
// the frame that catches it (or to the process terminus) — through ONE record
// per process. The record lives in the PCB, never in thread state: processes
// multiplex on OS threads and migrate between cores, so a per-thread slot let a
// second process on the same core observe, take and release a box owned by
// another process's private heap (threat T5). In the PCB the record follows its
// process across every yield and migration and starts empty in every
// incarnation of a recycled record.
//
// The record is pending only inside the transport window (between the stash in
// the raising frame and the take in the catching frame). That window holds no
// user code, no process-heap allocation and no yield, so two raises can never
// both be pending: a stash into an occupied record, a take from an empty one,
// and a take by any process other than the raise origin are kernel invariant
// faults, never absorbed (a silent overwrite was threat T3).
// ---------------------------------------------------------------------------

/// The diagnostic of a stash into an occupied record (P0-01 K1).
pub const raise_record_stash_occupied_panic_message =
    "kernel invariant: raise record stash into an occupied record — a second raise while one is pending";
/// The diagnostic of a take from an empty record (P0-01 K2).
pub const raise_record_take_empty_panic_message =
    "kernel invariant: raise record take from an empty record — no raise is pending";
/// The diagnostic of a peek at an empty record.
pub const raise_record_peek_empty_panic_message =
    "kernel invariant: raise record peek at an empty record — no raise is pending";
/// The diagnostic of a take whose origin differs from the stash's (P0-01 R1).
pub const raise_record_take_foreign_origin_panic_message =
    "kernel invariant: raise record take by a process other than the raise origin";

/// A raised `Error` value as the runtime passes it: the `ProtocolBox` fat
/// pointer (`runtime.zig`), layout-identical so it crosses the C ABI by value.
/// The kernel never dereferences either pointer.
pub const RaisedBox = extern struct {
    data_ptr: ?*anyopaque,
    vtable: ?*const anyopaque,

    /// The absent box (an empty record holds it).
    pub const none: RaisedBox = .{ .data_ptr = null, .vtable = null };
};

/// Who raised: the process (pid bits, generation included) and the manager
/// binding whose heap owns the box. A take must present the same origin.
pub const RaiseOrigin = struct {
    pid_bits: u64,
    manager: ?*anyopaque,

    /// The origin of an empty record.
    pub const none: RaiseOrigin = .{ .pid_bits = 0, .manager = null };

    fn eql(left: RaiseOrigin, right: RaiseOrigin) bool {
        return left.pid_bits == right.pid_bits and left.manager == right.manager;
    }
};

/// The capacity of a raise's origin trace, in return addresses. Equal to the
/// runtime's `BACKTRACE_MAX_FRAMES`, whose captured backtrace the stash copies
/// in; a longer capture is truncated to this many frames.
pub const raise_trace_capacity: usize = 64;

/// One pooled origin trace: the return addresses captured where a raise was
/// born, rendered as the `error return trace:` section if the raise reaches a
/// terminus. Pooled rather than embedded so the ~520 bytes are not carried by
/// every PCB.
pub const RaiseTraceBuffer = struct {
    addresses: [raise_trace_capacity]usize,
    length: usize,
    /// Free-list link while the buffer sits in its pool.
    next_free: ?*RaiseTraceBuffer,

    /// The recorded addresses.
    pub fn view(buffer: *const RaiseTraceBuffer) []const usize {
        return buffer.addresses[0..buffer.length];
    }
};

/// The kernel pool of origin-trace buffers. Backed by the page allocator (like
/// the envelope pool), so taking a buffer at stash is not a process-heap
/// allocation, never ticks a reduction and never yields — the transport
/// window stays free of both. Bounded: an exhausted pool hands out no buffer,
/// and that raise simply carries no trace (diagnostics degrade, semantics do
/// not). Thread-safe: raising processes on every core stash concurrently.
pub const RaiseTracePool = struct {
    backing_allocator: std.mem.Allocator,
    lock: std.atomic.Mutex,
    free_head: ?*RaiseTraceBuffer,
    /// Every chunk carved so far, for `deinit`.
    chunks: std.ArrayList([]RaiseTraceBuffer),
    created_count: usize,
    outstanding_count: usize,
    capacity: usize,

    /// Buffers carved per backing allocation.
    pub const buffers_per_chunk: usize = 16;
    /// The default bound on live buffers (about 540 KiB of traces).
    pub const default_capacity: usize = 1024;

    pub fn init(backing_allocator: std.mem.Allocator, capacity: usize) RaiseTracePool {
        return .{
            .backing_allocator = backing_allocator,
            .lock = .unlocked,
            .free_head = null,
            .chunks = .empty,
            .created_count = 0,
            .outstanding_count = 0,
            .capacity = capacity,
        };
    }

    /// Free every chunk. Every buffer must have been released (each record is
    /// discarded at teardown before the pool goes away).
    pub fn deinit(pool: *RaiseTracePool) void {
        std.debug.assert(pool.outstanding_count == 0);
        for (pool.chunks.items) |chunk| pool.backing_allocator.free(chunk);
        pool.chunks.deinit(pool.backing_allocator);
        pool.* = undefined;
    }

    /// A buffer holding a copy of `addresses` (truncated to the capacity), or
    /// null when the pool is exhausted or cannot grow.
    pub fn acquireWith(pool: *RaiseTracePool, addresses: []const usize) ?*RaiseTraceBuffer {
        const buffer = pool.acquire() orelse return null;
        const length = @min(addresses.len, raise_trace_capacity);
        @memcpy(buffer.addresses[0..length], addresses[0..length]);
        buffer.length = length;
        return buffer;
    }

    fn acquire(pool: *RaiseTracePool) ?*RaiseTraceBuffer {
        while (!pool.lock.tryLock()) std.atomic.spinLoopHint();
        defer pool.lock.unlock();
        if (pool.free_head == null) pool.grow();
        const buffer = pool.free_head orelse return null;
        pool.free_head = buffer.next_free;
        buffer.next_free = null;
        pool.outstanding_count += 1;
        return buffer;
    }

    /// Carve one more chunk onto the free list, unless the pool is at its
    /// bound or the backing allocator refuses. Caller holds the lock.
    fn grow(pool: *RaiseTracePool) void {
        if (pool.created_count >= pool.capacity) return;
        const count = @min(buffers_per_chunk, pool.capacity - pool.created_count);
        pool.chunks.ensureUnusedCapacity(pool.backing_allocator, 1) catch return;
        const chunk = pool.backing_allocator.alloc(RaiseTraceBuffer, count) catch return;
        pool.chunks.appendAssumeCapacity(chunk);
        pool.created_count += count;
        for (chunk) |*buffer| {
            buffer.length = 0;
            buffer.next_free = pool.free_head;
            pool.free_head = buffer;
        }
    }

    /// Return a buffer taken by `acquireWith`.
    pub fn release(pool: *RaiseTracePool, buffer: *RaiseTraceBuffer) void {
        while (!pool.lock.tryLock()) std.atomic.spinLoopHint();
        defer pool.lock.unlock();
        std.debug.assert(pool.outstanding_count > 0);
        buffer.length = 0;
        buffer.next_free = pool.free_head;
        pool.free_head = buffer;
        pool.outstanding_count -= 1;
    }

    /// Buffers currently held by records.
    pub fn outstandingCount(pool: *RaiseTracePool) usize {
        while (!pool.lock.tryLock()) std.atomic.spinLoopHint();
        defer pool.lock.unlock();
        return pool.outstanding_count;
    }
};

/// The origin trace a raise record holds.
pub const RaiseTrace = union(enum) {
    /// The raise site captured no frames, so the raise has no trace (and no
    /// report section).
    absent,
    /// The captured frames, copied into a pooled buffer.
    buffered: *RaiseTraceBuffer,
    /// Frames were captured but the bounded pool had no buffer for them. The
    /// report says the trace is unavailable instead of omitting it silently.
    unavailable,
};

/// One process's raise record (see the section comment above).
pub const RaiseRecord = struct {
    box: RaisedBox,
    origin: RaiseOrigin,
    trace: RaiseTrace,
    pending: bool,

    /// The record of a process with no raise in flight.
    pub const empty: RaiseRecord = .{
        .box = .none,
        .origin = .none,
        .trace = .absent,
        .pending = false,
    };

    /// Record a raise. The record must be empty: a second pending raise is a
    /// kernel invariant fault, never an overwrite.
    pub fn stash(record: *RaiseRecord, box: RaisedBox, origin: RaiseOrigin, trace: RaiseTrace) void {
        if (record.pending) {
            @branchHint(.cold);
            @panic(raise_record_stash_occupied_panic_message);
        }
        record.* = .{ .box = box, .origin = origin, .trace = trace, .pending = true };
    }

    /// Take the pending raise for the catching frame: clear the record, return
    /// its trace buffer to `trace_pool`, and hand the box over. The record must
    /// be pending and `origin` must be the stash's.
    pub fn take(record: *RaiseRecord, origin: RaiseOrigin, trace_pool: ?*RaiseTracePool) RaisedBox {
        if (!record.pending) {
            @branchHint(.cold);
            @panic(raise_record_take_empty_panic_message);
        }
        if (!record.origin.eql(origin)) {
            @branchHint(.cold);
            @panic(raise_record_take_foreign_origin_panic_message);
        }
        const box = record.box;
        record.discard(trace_pool);
        return box;
    }

    /// The pending box, left in place (the unhandled-raise report reads it
    /// before the record is torn down). The record must be pending.
    pub fn peek(record: *const RaiseRecord) RaisedBox {
        if (!record.pending) {
            @branchHint(.cold);
            @panic(raise_record_peek_empty_panic_message);
        }
        return record.box;
    }

    /// The pending raise's origin trace; empty when no raise is pending or the
    /// raise has no buffered trace.
    pub fn traceView(record: *const RaiseRecord) []const usize {
        if (!record.pending) return &.{};
        return switch (record.trace) {
            .buffered => |buffer| buffer.view(),
            .absent, .unavailable => &.{},
        };
    }

    /// Whether the pending raise captured an origin trace that the exhausted
    /// pool could not keep. False when no raise is pending.
    pub fn traceUnavailable(record: *const RaiseRecord) bool {
        return record.pending and record.trace == .unavailable;
    }

    /// Empty the record, returning its trace buffer to `trace_pool`. The take
    /// path and process teardown both end here; a box still held at teardown
    /// is reclaimed with the process's heap.
    pub fn discard(record: *RaiseRecord, trace_pool: ?*RaiseTracePool) void {
        switch (record.trace) {
            // A trace buffer only ever comes from a pool, so a record holding
            // one always has a pool to return it to.
            .buffered => |buffer| trace_pool.?.release(buffer),
            .absent, .unavailable => {},
        }
        record.* = .empty;
    }
};

// ---------------------------------------------------------------------------
// Execution-context publication (P0-09; `docs/memory-manager-abi.md` §4.8)
//
// What an OS thread is executing right now. A tracing collector bounds its
// stack scan by the exact segment of the stack its execution context runs
// on, and may collect only the heap that context owns; the root provider
// reads both from here. The kernel resolves "the current process" here too
// (the raise record), on a core and on a blocking-pool thread alike.
//
// One writer per thread: `enterExecution`/`leaveExecution`, which the
// scheduler calls around every core quantum and every blocking phase, and
// `publishDriverExecution` on the driver thread at startup. They are also
// the only writers of `zap_proc_active_arc_context`, which therefore always
// equals `current_execution.binding` — the allocation hot path keeps reading
// that one TLS word. The segment and the process are read only on the thread
// that published them; a PCB's fiber stack is fixed for the process's life,
// so a migration or a blocking phase changes the thread, never the segment.
// ---------------------------------------------------------------------------

/// What kind of code an OS thread is executing.
pub const ExecutionKind = enum(u8) {
    /// Nothing the kernel published: a foreign thread, a core or pool thread
    /// between quanta. Such a thread owns no heap.
    none,
    /// The driver thread outside any quantum (startup, between quanta,
    /// atexit), on its OS stack, owning the runtime's bootstrap heap.
    driver,
    /// A core running one quantum of a process on the process's fiber.
    core_quantum,
    /// A blocking-pool thread running a process's `Process.blocking`
    /// operation on the process's fiber.
    blocking_phase,
};

/// The execution context of one OS thread (see the section comment above).
pub const ExecutionContext = struct {
    kind: ExecutionKind,
    /// The process whose code runs (`core_quantum`, `blocking_phase`), else
    /// null.
    process: ?*ProcessControlBlock,
    /// The manager binding of the heap this context owns (a process's
    /// `manager.manager_state`, or the runtime's bootstrap binding for the
    /// driver), else null. Equals `zap_proc_active_arc_context`.
    binding: ?*anyopaque,
    /// The exact `[low, high)` segment of the stack this thread runs on: the
    /// process's fiber usable stack, or the driver's OS thread stack (empty
    /// when the runtime discovered none).
    segment: root_provider_abi.ZapRootRangeV1,

    /// A thread that executes nothing the kernel published.
    pub const none: ExecutionContext = .{
        .kind = .none,
        .process = null,
        .binding = null,
        .segment = .empty,
    };

    /// A core running a quantum of `process`.
    pub fn coreQuantum(process: *ProcessControlBlock) ExecutionContext {
        return .{
            .kind = .core_quantum,
            .process = process,
            .binding = process.manager.manager_state,
            .segment = process.fiberSegment(),
        };
    }

    /// A blocking-pool thread running `process`'s blocking operation.
    pub fn blockingPhase(process: *ProcessControlBlock) ExecutionContext {
        return .{
            .kind = .blocking_phase,
            .process = process,
            .binding = process.manager.manager_state,
            .segment = process.fiberSegment(),
        };
    }
};

/// The calling thread's execution context.
pub threadlocal var current_execution: ExecutionContext = ExecutionContext.none;

/// Make `next` the calling thread's execution context and return the one it
/// replaces, which the caller hands back to `leaveExecution`. Also publishes
/// `next.binding` as `zap_proc_active_arc_context`.
pub fn enterExecution(next: ExecutionContext) ExecutionContext {
    const previous = current_execution;
    current_execution = next;
    zap_proc_active_arc_context = next.binding;
    return previous;
}

/// Restore the execution context `enterExecution` returned.
pub fn leaveExecution(previous: ExecutionContext) void {
    current_execution = previous;
    zap_proc_active_arc_context = previous.binding;
}

/// Publish the calling thread as the driver: outside any quantum it runs on
/// its OS stack `segment` and owns the bootstrap heap bound by
/// `bootstrap_binding`. Called once, on the thread that runs startup, before
/// any other allocation; a thread already executing a quantum or a blocking
/// phase is never the driver (a kernel invariant).
pub fn publishDriverExecution(segment: root_provider_abi.ZapRootRangeV1, bootstrap_binding: *anyopaque) void {
    switch (current_execution.kind) {
        .none, .driver => {},
        .core_quantum, .blocking_phase => {
            @branchHint(.cold);
            @panic("kernel invariant: the driver execution context was published from inside a process quantum or blocking phase");
        },
    }
    current_execution = .{
        .kind = .driver,
        .process = null,
        .binding = bootstrap_binding,
        .segment = segment,
    };
    zap_proc_active_arc_context = bootstrap_binding;
}

/// The process control block (plan §3). One per process; owned by the
/// kernel. Field order groups the scheduler-hot fields (state, budget,
/// fiber) ahead of exit-path fields.
pub const ProcessControlBlock = struct {
    /// Process identity. `Pid.invalid` from `init` until `register`
    /// acquires a pid-table slot; `Pid.invalid` again after `unregister`.
    pid: Pid,
    /// Lifecycle/scheduling state; mutate only via `transitionTo`, read via
    /// `currentState`. Atomic (P4-J1): under M:N the state is written by the
    /// scheduler running the quantum, transitioned `.waiting → .runnable` by a
    /// wake reviver (possibly a different scheduler thread, ordered by
    /// `scheduler.zig`'s `park_state` handshake), and read best-effort by
    /// cross-thread `introspection.zig` snapshots. Release stores / acquire
    /// loads so a transition publishes to the next observer without tearing.
    state: std.atomic.Value(ProcessState),
    /// Preemption budget in reductions for the current quantum; refilled
    /// by the scheduler at quantum start, decremented by safepoint polls
    /// (Phase 2.5).
    preemption_budget: u32,
    /// The process's fiber (cpu context + pooled guard-paged stack).
    fiber: fiber_context.KernelFiber,
    /// Per-process memory-manager binding.
    manager: ManagerContext,
    /// The process's mailbox (P1-J3): Vyukov intrusive MPSC over pool
    /// envelopes — any thread pushes, only this process pops. Owned by
    /// value; its embedded stub makes the PCB pinned from `init` on.
    /// See the module doc's "Mailbox ownership and the teardown seam".
    mailbox: mailbox_module.Mailbox,
    /// Head of the external-resource drop-list (see `DropListNode`).
    drop_list_head: ?*DropListNode,
    /// Per-process signal state (P5-J1, `signal.zig`): the link set, the
    /// incoming/outgoing monitor sets, the `trap_exit` flag, and the pending
    /// exit reason. Unlike the owner-only fields above, its cross-core-mutated
    /// sets are guarded by its own embedded lock (a peer links/monitors this
    /// process from another core). Empty at `init`; the scheduler drains it at
    /// teardown (propagating exit signals and `DOWN`s, then freeing its nodes).
    signal_state: signal_module.SignalState,
    /// The local-registry name this process is registered under (P5-J2,
    /// `registry.zig`), or `0` for none. A process holds AT MOST ONE name
    /// (Erlang/Elixir `register/2` semantics), so a single owner-only field
    /// suffices: `Process.register` sets it, `Process.unregister` clears it,
    /// and the scheduler releases the name at teardown (the register-then-crash
    /// race resolution — research.md §6.7). Owner-only like `drop_list_head`
    /// (only this process registers/unregisters its own name).
    registered_name: u64,
    /// The per-process ledger of owned `Zap.Blob` references (P6-J2,
    /// `blob.zig`): one entry per acquisition (`Blob.new`, an adopted blob
    /// receive, `Blob.get_global`). Owner-only like `drop_list_head`; the
    /// scheduler drains it at teardown (`releaseAllOwned`) so a process
    /// dying with blob handles releases every atomic reference it holds —
    /// the drop-list discipline (research.md §6.5) applied to the one
    /// sanctioned share tier.
    blob_ledger: blob_module.BlobLedger,
    /// The per-process ledgers of open `RuntimeInfo` snapshot handles
    /// (P0-12, `observability.zig`): one entry per process-listing /
    /// trace snapshot this process captured and has not closed. Owner-
    /// only like `blob_ledger`; the scheduler drains both at teardown
    /// (`releaseAllOwned`, step 4b) so a process dying mid-observation —
    /// exit, kill, or hibernate teardown — releases exactly its own
    /// retained generations and can never invalidate another observer's
    /// (independent observer lifetimes). Two ledgers because the two
    /// stores validate handles independently.
    snapshot_listing_ledger: observability_module.SnapshotLedger,
    /// The trace-kind twin of `snapshot_listing_ledger`.
    snapshot_trace_ledger: observability_module.SnapshotLedger,
    /// The per-process ledger of owned `Socket` handles (Phase S0,
    /// `socket_table.zig`): one entry per open socket this process owns.
    /// Owner-only like `drop_list_head`. Unlike `blob_ledger` (atomic
    /// refcount), sockets are single-owner and move-only, so teardown must
    /// CLOSE each still-owned fd — the `socket_sweep_node` drop-list
    /// destructor (registered at the process's first `Socket.connect`, so
    /// it runs on EVERY exit path — normal + kill) drains this ledger and
    /// closes every fd through the I/O seam. Empty at `init`.
    socket_ledger: socket_table.SocketLedger,
    /// The process's socket-sweep drop-list node (Phase S0). Registered on
    /// the drop-list at the first `Socket.connect` (idempotent —
    /// `socket_sweep_registered`), its destructor drains `socket_ledger`,
    /// closing every fd the process still owns. Embedded in the PCB
    /// (process-local, never in the shared domain) so a process's teardown
    /// only ever closes ITS OWN sockets — never a sibling that reused a
    /// domain slot. The destructor is installed by the `abi.zig` socket
    /// bridge (it needs the runtime's socket domain + I/O seam); this field
    /// is just its stable storage.
    socket_sweep_node: DropListNode,
    /// Whether `socket_sweep_node` has been registered on the drop-list
    /// (registered exactly once per process — re-pushing a linked node
    /// would corrupt the list). False at `init`; the socket bridge flips it
    /// true on first registration.
    socket_sweep_registered: bool,
    /// An fd produced by an IN-FLIGHT blocking connect/accept offload, held
    /// here for teardown reclamation (the HIGH-1 fd-lifecycle fix). connect/
    /// accept create the fd on the blocking-pool thread and only register it
    /// into the socket domain + `socket_ledger` in the fiber CONTINUATION that
    /// runs after the offload re-attaches. But a kill of a `.blocking` process
    /// tears it down WITHOUT resuming that continuation, so a fd produced right
    /// before the kill would never reach the ledger and the socket-sweep would
    /// never see it — an orphaned OS fd (a fd-exhaustion DoS under a kill
    /// loop). To close that gap the pool thread records the produced fd HERE
    /// (its FINAL act before re-attach — safe: the process is parked
    /// `.blocking`, no core touches the PCB, and the write is ordered before
    /// the re-attach handoff), the continuation PROMOTES it into the
    /// domain+ledger and clears this slot, and the socket-sweep destructor
    /// CLOSES whatever fd is still parked here — exactly-once reclamation on
    /// every exit path (normal, timeout, kill, crash) with no double-close.
    /// `socket_table.no_pending_socket_fd` (`-1`) when none. Owner/handoff-
    /// ordered like `socket_ledger`; never touched by two threads at once.
    socket_pending_fd: socket_table.Fd,
    /// A TLS session an IN-FLIGHT handshake offload established, held here for
    /// teardown reclamation until the offload's continuation binds it to its
    /// socket — the TLS twin of `socket_pending_fd` (the HIGH-1 pattern). The
    /// handshake runs on the blocking-pool thread, but the session is bound to
    /// its socket (`attachTls`, `upgradeToTls`, `completeServerHandshake`) only
    /// in the fiber CONTINUATION after re-attach, and a kill that lands once the
    /// handshake has succeeded tears the re-attached process down WITHOUT
    /// resuming that continuation: a session held only on the fiber stack would
    /// never be bound or freed — a leaked box holding live traffic secrets. So
    /// the pool thread parks the established session HERE as its final act
    /// before re-attach (the process is parked `.blocking`, only the pool thread
    /// touches its PCB, and the write is ordered before the re-attach handoff),
    /// the continuation TAKES it (clears this slot) as it binds it, and the
    /// socket-sweep destructor frees whatever session is still parked here —
    /// its `close_notify` leaving over the still-open fd before the ledger
    /// drain closes it — exactly once on every exit path. Opaque (a
    /// `socket_io.TlsSession`, freed through `socket_io.tlsFreeSession`); null
    /// when none.
    socket_pending_tls_session: ?*anyopaque,
    /// An IN-FLIGHT DNS-resolve slab slot (Stage 1 of the two-stage hostname
    /// connect), held here for teardown-visible ABANDON — the resolver analogue
    /// of `socket_pending_fd`. `connect_host` publishes the resolver-pool slot
    /// pointer here on-core BEFORE it submits the resolve and parks
    /// (`.waiting_for_resolve_deadline`); a kill of the parked process tears it
    /// down WITHOUT resuming the continuation, so the socket-sweep destructor
    /// reads this slot and abandons the resolve (marks it, drops the fiber's slab
    /// reference, clears this) — bounded reclamation on every exit path. Unlike
    /// `socket_pending_fd` a resolve produces NO fd, so there is no fd-lifecycle
    /// surface here — only the slab-slot reference. Opaque (`*anyopaque`): the
    /// slot type lives in `resolver_pool.zig`, which the socket bridge (not the
    /// scheduler) owns; the bridge casts it back in the sweep. Null when none.
    pending_resolve: ?*anyopaque,
    /// This process's PRIVATE arena for received-chunk bytes (the HIGH-4
    /// recv-lifetime fix). A `Socket.recv` chunk is a transient `String` the
    /// process reads off a socket; before this it copied into the process-
    /// GLOBAL, program-lifetime `runtime_arena`, which is grow-only (never
    /// reset), so a long-lived connection accumulated EVERY byte it ever
    /// received — a peer-controlled, unbounded memory-exhaustion DoS. Routing
    /// recv chunks into THIS per-process arena instead binds their lifetime to
    /// the OWNING PROCESS: they are wholesale-reclaimed when the process exits
    /// (cleanly or by crash/kill — `deinit` at teardown), so a
    /// process-per-connection server (the idiomatic topology) reclaims each
    /// connection's chunks at that connection's process death rather than
    /// holding them for the whole program's life. The recv leaf reads DIRECTLY
    /// into a buffer grown from this arena (no intermediate scratch — the
    /// HIGH-1 recv-scratch-on-kill leak is structurally gone), off-core during
    /// the blocking offload where THIS process is parked and only the pool
    /// thread touches its PCB (exclusive access, the scheduler-local invariant),
    /// so no lock is needed. Backed by `c_allocator`. Empty at `init` (no
    /// allocation until the first recv). Cross-process sends deep-copy the bytes
    /// into the receiver's own heap, so a sent chunk survives this arena's
    /// teardown as an independent copy.
    socket_recv_arena: std.heap.ArenaAllocator,

    /// The sender endpoint of this process's most recent `recv_from` (Phase S2
    /// datagram). A datagram carries its sender's address out-of-band; the
    /// recv leaf records it here (the peer analogue of `SocketLedger`'s
    /// `last_recv_status`) for the immediately-following (non-yielding)
    /// `recv_peer_*` accessor reads that build the `SocketDatagramData.peer`.
    /// Per-process, so it is race-free across green-process preemption.
    socket_last_recv_peer: socket_io.SocketEndpoint,
    /// Whether this process's most recent `recv_from` datagram was TRUNCATED
    /// (larger than the receive buffer): `1` truncated, `0` not. Surfaced
    /// through the distinct `SocketDatagramRecv.Truncated` variant so datagram
    /// loss is never silent. Read in the arm right after `recv_from`.
    socket_last_recv_truncated: i32,
    /// The true length of this process's most recent `recv_from` datagram
    /// (exact on Linux via the `MSG_TRUNC` recv flag; the captured floor on
    /// macOS). The `SocketDatagramData.datagram_size`. Read right after
    /// `recv_from`.
    socket_last_recv_datagram_len: i64,

    /// This process's raise record (P0-01; see `RaiseRecord`). Empty at
    /// `init`, so every incarnation of a recycled record starts with no raise
    /// pending; owner-only (the running process, or the blocking pool thread
    /// running its blocking phase, alone touches it); discarded at teardown,
    /// which returns its trace buffer to the pool.
    raise_record: RaiseRecord,

    /// The runtime memory of this process that can reference its heap — the
    /// runtime-roots class of a traced heap (P0-09): today exactly its raise
    /// record, whose box is referenced only from here between stash and
    /// take. Computed at `init` (the PCB is pinned from then on), so it is
    /// immutable for the incarnation and read without synchronization.
    runtime_root_ranges: [1]root_provider_abi.ZapRootRangeV1,

    /// Assemble a PCB IN PLACE — at its final address, which the mailbox
    /// pins from this call on (its empty state references its embedded
    /// stub envelope; `register` already required the same pinning) —
    /// in the `.embryo` state with no identity (`Pid.invalid` — identity
    /// is acquired by `register`), an empty mailbox, an empty drop-list,
    /// and a full default preemption budget. The caller provides the
    /// created fiber (see `fiber_context.init`) and the manager binding;
    /// spawn orchestration on top is Phase 1.4.
    pub fn init(
        process: *ProcessControlBlock,
        kernel_fiber: fiber_context.KernelFiber,
        manager: ManagerContext,
    ) void {
        process.pid = .invalid;
        process.state = .init(.embryo);
        process.preemption_budget = default_preemption_budget;
        process.fiber = kernel_fiber;
        process.manager = manager;
        process.mailbox.init();
        process.drop_list_head = null;
        process.signal_state = .{};
        process.registered_name = 0;
        process.blob_ledger = .empty;
        process.snapshot_listing_ledger = .empty;
        process.snapshot_trace_ledger = .empty;
        process.socket_ledger = .empty;
        process.socket_sweep_node = .{ .destructor = unregisteredSocketSweepDestructor };
        process.socket_sweep_registered = false;
        process.socket_pending_fd = socket_table.no_pending_socket_fd;
        process.socket_pending_tls_session = null;
        process.pending_resolve = null;
        process.socket_recv_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        process.socket_last_recv_peer = socket_io.SocketEndpoint.none;
        process.socket_last_recv_truncated = 0;
        process.socket_last_recv_datagram_len = 0;
        process.raise_record = .empty;
        process.runtime_root_ranges = .{root_provider_abi.ZapRootRangeV1.ofObject(&process.raise_record)};
    }

    /// The exact `[low, high)` usable segment of this process's fiber stack:
    /// the guard region excluded, the initial top included. Fixed for the
    /// process's life.
    pub fn fiberSegment(process: *const ProcessControlBlock) root_provider_abi.ZapRootRangeV1 {
        const usable = process.fiber.stack.usable();
        return .{ .low = @intFromPtr(usable.ptr), .high = process.fiber.stack.top() };
    }

    /// The runtime-roots ranges of this process (see `runtime_root_ranges`).
    pub fn runtimeRootRanges(process: *const ProcessControlBlock) []const root_provider_abi.ZapRootRangeV1 {
        return &process.runtime_root_ranges;
    }

    /// Creation seam (Phase 1.4 spawn path): acquire a pid-table slot
    /// for this process under `model` and record the pid in the PCB. The
    /// PCB must be at its final address (the table stores the pointer),
    /// in the `.embryo` state, and not already registered — violations
    /// are kernel bugs and panic in every build mode, matching
    /// `transitionTo`'s discipline. On `error.ProcessTableExhausted` the
    /// PCB is untouched and the spawn path surfaces the failure.
    pub fn register(
        process: *ProcessControlBlock,
        table: *pid_table.PidTable,
        model: pid_table.ReclamationModel,
    ) pid_table.PidTable.AcquireError!Pid {
        if (process.pid.toBits() != Pid.invalid.toBits()) {
            @branchHint(.cold);
            @panic("ProcessControlBlock.register: process already registered — kernel bug");
        }
        if (process.state.load(.monotonic) != .embryo) {
            @branchHint(.cold);
            @panic("ProcessControlBlock.register: identity must be acquired in the embryo state — kernel bug");
        }
        const pid = try table.acquire(process, model);
        process.pid = pid;
        return pid;
    }

    /// Finish seam (Phase 1.4 exit path): release this process's pid —
    /// instantly dead-lettering every outstanding copy of it — and reset
    /// the PCB's pid to `Pid.invalid`. Must run in the `.exiting` state
    /// and BEFORE `manager.teardown()`, so no lookup can resolve to a
    /// process whose heap is being torn down. Calling it unregistered or
    /// outside `.exiting` is a kernel bug and panics in every build mode.
    pub fn unregister(
        process: *ProcessControlBlock,
        table: *pid_table.PidTable,
    ) void {
        if (process.pid.toBits() == Pid.invalid.toBits()) {
            @branchHint(.cold);
            @panic("ProcessControlBlock.unregister: process is not registered — kernel bug");
        }
        if (process.state.load(.monotonic) != .exiting) {
            @branchHint(.cold);
            @panic("ProcessControlBlock.unregister: identity must be released in the exiting state — kernel bug");
        }
        table.release(process.pid);
        process.pid = .invalid;
    }

    /// Register an external (non-heap) resource for destruction at process
    /// exit: push `node` onto the drop-list head. LIFO by design —
    /// exit-time teardown (P1-J4) walks the list head-first, so
    /// destructors run newest-first, mirroring scope-exit `defer`
    /// ordering (research.md §6.5: the drop-list is the kernel analogue
    /// of BEAM resource destructors). The node is owned by the resource
    /// it destroys; the kernel never allocates or frees it. The list is
    /// owner-only like every PCB field (module doc, "Concurrency: PCB
    /// fields are owner-only").
    pub fn registerDropResource(process: *ProcessControlBlock, node: *DropListNode) void {
        node.next = process.drop_list_head;
        process.drop_list_head = node;
    }

    /// The process's current lifecycle state (atomic acquire load). The
    /// owning scheduler reads its own writes; a cross-thread wake handshake or
    /// best-effort introspection snapshot reads a consistent (non-torn) value
    /// ordered by the acquiring atomic that delivered the PCB pointer.
    pub fn currentState(process: *const ProcessControlBlock) ProcessState {
        return process.state.load(.acquire);
    }

    /// Move the process to `new_state`, enforcing `isLegalTransition`.
    /// Illegal transitions are kernel bugs and panic in every build mode —
    /// state-machine corruption must never propagate silently. The store is a
    /// release so the transition (and everything the transitioning thread wrote
    /// before it) publishes to the next observer of `state` (P4-J1). The
    /// legality read is `.monotonic`: only the current owner transitions, so the
    /// read-modify-write is not itself contended — the ordering that matters is
    /// the release store's visibility to the next owner, supplied here.
    pub fn transitionTo(process: *ProcessControlBlock, new_state: ProcessState) void {
        if (!isLegalTransition(process.state.load(.monotonic), new_state)) {
            @branchHint(.cold);
            @panic("ProcessControlBlock.transitionTo: illegal state transition");
        }
        process.state.store(new_state, .release);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const stack_pool = @import("stack_pool.zig");
const envelope_pool = @import("envelope_pool.zig");
const test_support = @import("test_support.zig");

/// The shared Phase 1 test-manager shape (`test_support.zig`).
const TestManager = test_support.CountingArenaManager;

test "PCB: state-transition legality matrix" {
    const State = ProcessState;
    const all_states = [_]State{ .embryo, .runnable, .running, .waiting, .exiting };
    const legal_transitions = [_][2]State{
        .{ .embryo, .runnable },
        .{ .embryo, .exiting },
        .{ .runnable, .running },
        .{ .runnable, .exiting },
        .{ .running, .runnable },
        .{ .running, .waiting },
        .{ .running, .exiting },
        .{ .waiting, .runnable },
        .{ .waiting, .exiting },
    };

    for (all_states) |from| {
        for (all_states) |to| {
            const expected_legal = for (legal_transitions) |pair| {
                if (pair[0] == from and pair[1] == to) break true;
            } else false;
            if (isLegalTransition(from, to) != expected_legal) {
                std.debug.print("transition {t} -> {t}: expected legal={}\n", .{ from, to, expected_legal });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "PCB: manager vtable allocate/deallocate/teardown round-trip" {
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();
    const manager = test_manager.managerContext();

    const first = manager.allocate(64, .of(u64)) orelse return error.TestUnexpectedResult;
    const second = manager.allocate(128, .of(u8)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), test_manager.allocation_count);
    first[0] = 0xAB;
    second[127] = 0xCD;

    manager.deallocate(first, 64, .of(u64));
    try testing.expectEqual(@as(usize, 1), test_manager.allocation_count);

    // Wholesale exit teardown releases everything still live.
    manager.teardown();
    try testing.expectEqual(@as(usize, 1), test_manager.teardown_count);
}

fn noopEntry(execution: *fiber_context.FiberExecution, argument: ?*anyopaque) void {
    _ = execution;
    _ = argument;
}

test "PCB: manager vtable heap-byte accounting tracks live bytes and resets on teardown" {
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();
    const manager = test_manager.managerContext();

    try testing.expectEqual(@as(usize, 0), manager.heapByteCount());
    const first = manager.allocate(64, .of(u64)) orelse return error.TestUnexpectedResult;
    _ = manager.allocate(100, .of(u8)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 164), manager.heapByteCount());

    manager.deallocate(first, 64, .of(u64));
    try testing.expectEqual(@as(usize, 100), manager.heapByteCount());

    // Wholesale exit teardown zeroes the live-byte accounting.
    manager.teardown();
    try testing.expectEqual(@as(usize, 0), manager.heapByteCount());
}

test "PCB: init defaults — embryo state, empty mailbox and drop-list, full budget" {
    var pool = stack_pool.StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();

    const kernel_fiber = try fiber_context.init(&pool, noopEntry, null);
    var process: ProcessControlBlock = undefined;
    ProcessControlBlock.init(&process, kernel_fiber, test_manager.managerContext());

    try testing.expectEqual(Pid.invalid.toBits(), process.pid.toBits());
    try testing.expectEqual(ProcessState.embryo, process.currentState());
    try testing.expectEqual(default_preemption_budget, process.preemption_budget);
    try testing.expectEqual(mailbox_module.PopOutcome.empty, process.mailbox.pop());
    try testing.expectEqual(@as(usize, 0), process.mailbox.depth());
    try testing.expectEqual(@as(?*DropListNode, null), process.drop_list_head);
    try testing.expectEqual(@as(u32, 0), process.blob_ledger.ownedCount());
    try testing.expectEqual(fiber_context.LifecycleState.ready, process.fiber.lifecycle_state);

    // Drain the embryo through a legal path so the stack returns to the pool.
    var scheduler = fiber_context.SchedulerContext{};
    process.transitionTo(.runnable);
    process.transitionTo(.running);
    try testing.expectEqual(fiber_context.ResumeOutcome.finished, fiber_context.resumeFiber(&scheduler, &process.fiber));
    process.transitionTo(.exiting);
    try testing.expectEqual(@as(u32, 0), pool.statistics().live_stack_count);
}

test "PCB: transitionTo walks a full legal lifecycle" {
    var pool = stack_pool.StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();

    const kernel_fiber = try fiber_context.init(&pool, noopEntry, null);
    var process: ProcessControlBlock = undefined;
    ProcessControlBlock.init(&process, kernel_fiber, test_manager.managerContext());

    const lifecycle = [_]ProcessState{ .runnable, .running, .waiting, .runnable, .running, .exiting };
    for (lifecycle) |next_state| {
        process.transitionTo(next_state);
        try testing.expectEqual(next_state, process.currentState());
    }

    // Release the never-run fiber's stack through the pool directly — the
    // scheduler-side teardown path (1.4) will own this once it exists.
    pool.release(process.fiber.stack);
}

const ProcessBodyProbe = struct {
    process: *ProcessControlBlock = undefined,
    allocated_value_seen: u64 = 0,
    yields_completed: usize = 0,
};

fn allocatingProcessBody(execution: *fiber_context.FiberExecution, argument: ?*anyopaque) void {
    const probe: *ProcessBodyProbe = @ptrCast(@alignCast(argument.?));
    const manager = probe.process.manager;
    // Allocate from this process's manager while running on the fiber
    // stack — the per-quantum discipline: the PCB pointer arrived as a
    // parameter (via the probe), not from thread-local state.
    const memory = manager.allocate(@sizeOf(u64), .of(u64)) orelse return;
    const value_pointer: *u64 = @ptrCast(@alignCast(memory));
    value_pointer.* = 0xFEEDFACE;
    execution.yield();
    probe.yields_completed += 1;
    probe.allocated_value_seen = value_pointer.*;
}

test "PCB: process body runs on its fiber, allocates from its manager, and exits with wholesale teardown" {
    var pool = stack_pool.StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();

    var probe = ProcessBodyProbe{};
    const kernel_fiber = try fiber_context.init(&pool, allocatingProcessBody, &probe);
    var process: ProcessControlBlock = undefined;
    ProcessControlBlock.init(&process, kernel_fiber, test_manager.managerContext());
    probe.process = &process;

    var scheduler = fiber_context.SchedulerContext{};
    process.transitionTo(.runnable);
    process.transitionTo(.running);
    try testing.expectEqual(fiber_context.ResumeOutcome.yielded, fiber_context.resumeFiber(&scheduler, &process.fiber));
    // The body suspended mid-quantum; model a receive-style wait.
    process.transitionTo(.waiting);
    process.transitionTo(.runnable);
    process.transitionTo(.running);
    try testing.expectEqual(fiber_context.ResumeOutcome.finished, fiber_context.resumeFiber(&scheduler, &process.fiber));

    // The manager-owned allocation survived the suspension.
    try testing.expectEqual(@as(u64, 0xFEEDFACE), probe.allocated_value_seen);
    try testing.expectEqual(@as(usize, 1), probe.yields_completed);

    // Exit: wholesale manager teardown, stack already reclaimed by the
    // scheduler-side release inside resumeFiber.
    process.transitionTo(.exiting);
    process.manager.teardown();
    try testing.expectEqual(@as(usize, 1), test_manager.teardown_count);
    try testing.expectEqual(@as(u32, 0), pool.statistics().live_stack_count);
}

test "PCB: register/unregister wire pid identity through the table across the process lifecycle" {
    var pool = stack_pool.StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();
    var table = try pid_table.PidTable.init(testing.allocator, .{ .capacity = 4 });
    defer table.deinit();

    const kernel_fiber = try fiber_context.init(&pool, noopEntry, null);
    var process: ProcessControlBlock = undefined;
    ProcessControlBlock.init(&process, kernel_fiber, test_manager.managerContext());

    // Creation seam: the embryo gains its identity from the table.
    const pid = try process.register(&table, .refcounted);
    try testing.expectEqual(pid.toBits(), process.pid.toBits());
    try testing.expect(pid.isLocal());
    try testing.expectEqual(pid_table.ReclamationModel.refcounted, pid.model);
    try testing.expectEqual(@as(?*ProcessControlBlock, &process), table.lookup(pid));
    try testing.expectEqual(@as(u32, 1), table.statistics().live_process_count);

    // Run the process to completion through a legal lifecycle.
    var scheduler = fiber_context.SchedulerContext{};
    process.transitionTo(.runnable);
    process.transitionTo(.running);
    try testing.expectEqual(fiber_context.ResumeOutcome.finished, fiber_context.resumeFiber(&scheduler, &process.fiber));
    process.transitionTo(.exiting);

    // Finish seam: unregister BEFORE manager teardown; the pid dies with
    // the registration and every outstanding copy dead-letters.
    process.unregister(&table);
    try testing.expectEqual(Pid.invalid.toBits(), process.pid.toBits());
    try testing.expectEqual(@as(?*ProcessControlBlock, null), table.lookup(pid));
    try testing.expectEqual(@as(u32, 0), table.statistics().live_process_count);
    try testing.expectEqual(@as(u64, 1), table.statistics().dead_letter_count);

    process.manager.teardown();
    try testing.expectEqual(@as(usize, 1), test_manager.teardown_count);
}

const DropOrderProbe = struct {
    node: DropListNode,
    log: *[4]u8,
    log_cursor: *usize,
    identity: u8,

    fn destructor(node: *DropListNode) void {
        const probe: *DropOrderProbe = @fieldParentPtr("node", node);
        probe.log[probe.log_cursor.*] = probe.identity;
        probe.log_cursor.* += 1;
    }
};

test "PCB: registerDropResource pushes LIFO so exit-time destructors run newest-first" {
    var pool = stack_pool.StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();

    const kernel_fiber = try fiber_context.init(&pool, noopEntry, null);
    var process: ProcessControlBlock = undefined;
    ProcessControlBlock.init(&process, kernel_fiber, test_manager.managerContext());

    var destruction_log: [4]u8 = @splat(0);
    var log_cursor: usize = 0;
    var probes: [3]DropOrderProbe = undefined;
    for (&probes, 0..) |*probe, index| {
        probe.* = .{
            .node = .{ .destructor = DropOrderProbe.destructor },
            .log = &destruction_log,
            .log_cursor = &log_cursor,
            .identity = @intCast('a' + index),
        };
        process.registerDropResource(&probe.node);
    }

    // LIFO: the most recently registered resource is the list head.
    try testing.expectEqual(@as(?*DropListNode, &probes[2].node), process.drop_list_head);
    try testing.expectEqual(@as(?*DropListNode, &probes[1].node), probes[2].node.next);
    try testing.expectEqual(@as(?*DropListNode, &probes[0].node), probes[1].node.next);
    try testing.expectEqual(@as(?*DropListNode, null), probes[0].node.next);

    // Walking the list head-first (what teardown does) runs newest-first.
    while (process.drop_list_head) |node| {
        process.drop_list_head = node.next;
        node.destructor(node);
    }
    try testing.expectEqual(@as(usize, 3), log_cursor);
    try testing.expectEqualSlices(u8, "cba", destruction_log[0..3]);

    // Drain the never-run fiber's stack through the pool directly (the
    // scheduler-side teardown path owns this once a scheduler exists).
    pool.release(process.fiber.stack);
}

const MailboxDeliveryProbe = struct {
    process: *ProcessControlBlock = undefined,
    received_payload_length: usize = 0,
    freed_envelope: bool = false,
};

fn receivingProcessBody(execution: *fiber_context.FiberExecution, argument: ?*anyopaque) void {
    _ = execution;
    const probe: *MailboxDeliveryProbe = @ptrCast(@alignCast(argument.?));
    // The owning process is the single consumer of its own mailbox.
    switch (probe.process.mailbox.pop()) {
        .envelope => |received| {
            probe.received_payload_length = received.fragment.payload_byte_length;
            envelope_pool.EnvelopePool.free(received);
            probe.freed_envelope = true;
        },
        .empty, .transient_gap => {},
    }
}

test "PCB: pool envelope pushed to the PCB mailbox is delivered to the process body and freed" {
    var pool = stack_pool.StackPool.init(.{ .usable_size = 64 * 1024 });
    defer pool.deinit();
    var test_manager = TestManager.init(testing.allocator);
    defer test_manager.arena.deinit();
    var message_pool = envelope_pool.EnvelopePool.init(testing.allocator, .{ .envelopes_per_page = 4 });
    defer message_pool.deinit();

    var probe = MailboxDeliveryProbe{};
    const kernel_fiber = try fiber_context.init(&pool, receivingProcessBody, &probe);
    var process: ProcessControlBlock = undefined;
    ProcessControlBlock.init(&process, kernel_fiber, test_manager.managerContext());
    probe.process = &process;

    // Sender side: draw an envelope from the shared pool and push it to
    // the process's mailbox (empty→nonempty: the wake signal fires).
    var sender_handle = envelope_pool.EnvelopePool.Handle.init(&message_pool);
    const envelope = try sender_handle.allocate();
    envelope.fragment.payload_byte_length = 0xC0FFEE;
    try testing.expect(process.mailbox.push(envelope));

    // Receiver side: run the process; its body pops and frees.
    var scheduler = fiber_context.SchedulerContext{};
    process.transitionTo(.runnable);
    process.transitionTo(.running);
    try testing.expectEqual(fiber_context.ResumeOutcome.finished, fiber_context.resumeFiber(&scheduler, &process.fiber));
    process.transitionTo(.exiting);

    try testing.expectEqual(@as(usize, 0xC0FFEE), probe.received_payload_length);
    try testing.expect(probe.freed_envelope);
    try testing.expectEqual(mailbox_module.PopOutcome.empty, process.mailbox.pop());
    try testing.expectEqual(@as(usize, 0), process.mailbox.depth());

    // Sender exit: the freed envelope left its page empty, so abandon
    // returns it — every page accounted.
    sender_handle.abandon();
    try testing.expectEqual(@as(u32, 0), message_pool.statistics().live_page_count);
    try testing.expectEqual(@as(u32, 0), message_pool.statistics().abandoned_page_count);

    process.manager.teardown();
}
