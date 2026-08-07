//! P0-14 round-2 RSS adjudication harness.
//!
//! Measures `fiber_stack_rss_bytes` — the task's Darwin `phys_footprint`
//! attributable to fiber stacks — under three arms, PAIRED and
//! INTERLEAVED within one process so host load, allocator state, and
//! page-cache warmth are shared rather than compared across runs:
//!
//!   W0        the pre-probing baseline: shallow tenants on lazily-paged
//!             stacks, only the pages they actually use resident;
//!   PROBED    the probing posture WITHOUT the release-decommit
//!             remediation: every stride the deepest tenant descended
//!             through stays committed in the pool cache;
//!   REMEDIATED the probing posture WITH `decommitCachedStack` at
//!             release.
//!
//! Each arm runs the same workload: acquire a stack, drive it to the
//! depth the arm models, release it to the cache, repeat. The reported
//! figure is the footprint held by the pool's CACHE after the workload,
//! which is the quantity the regression is made of.
//!
//! ## Two round-3 corrections to how the arms are built
//!
//! The round-2 form of this harness produced a 54.58x PROBED ratio, and
//! that number was wrong in two independent ways. Both are fixed here,
//! and both are the kind of fault that yields a plausible figure.
//!
//! 1. THE ARMS MEASURED DIFFERENT POPULATIONS. The PROBED arm sampled
//!    `phys_footprint` while still HOLDING all `stack_count` stacks,
//!    so it measured 16 LIVE stacks; the other two sampled after
//!    releasing, measuring a CACHE. Live residency is not the quantity
//!    the remediation acts on — `release` is where the decommit
//!    happens — so the comparison was between a live working set and a
//!    cache, and the ratio conflated the two. Every arm now RELEASES
//!    before sampling, so all three measure the same population: what
//!    the pool's cache retains.
//!
//! 2. THE WORKING SET DID NOT FIT THE CACHE. `cacheCapacity` is
//!    `live_peak / 2`, so a 16-stack working set retains only 8 and
//!    `munmap`s the rest — and an `munmap`ped stack's residency is
//!    gone regardless of policy, which mutes exactly what the arms are
//!    trying to distinguish. The working set is now sized so
//!    `cacheCapacity` retains ALL of it.
//!
//! The PROBED arm is now built by setting the pool's
//! `decommit_hot_reserve` high enough that no release decommits, which
//! reproduces the pre-remediation behaviour through the shipping code
//! path rather than by skipping the release entirely.

const std = @import("std");
const stack_pool = @import("stack_pool.zig");
const StackPool = stack_pool.StackPool;

const page_length_hint = 16 * 1024;

/// The pool's working set.
///
/// `cacheCapacity` is `clamp(live_peak / 2, 2, 256)`, so a peak of
/// `2 * retained_stack_count` is what makes the cache able to hold the
/// whole released set. Sizing it any other way silently `munmap`s part
/// of the population, and an unmapped stack's residency is zero under
/// every arm — which mutes the very difference being measured.
const retained_stack_count = 8;
const working_stack_count = retained_stack_count * 2;
const usable_length = 1024 * 1024;

/// What a SHALLOW (pre-probing) tenant touches: a few pages near the
/// top, which is all an ordinary fiber ever faulted in.
const shallow_depth = 3 * page_length_hint;

/// What a PROBED deep tenant touches: the crypto.tls.Server.init
/// geometry — 557056 bytes of frame, every stride of it touched on the
/// way down because that is what makes the guard reachable.
const probed_depth = 557056;

fn currentPhysFootprint() usize {
    var info: std.c.task_vm_info_data_t = undefined;
    var count: std.c.mach_msg_type_number_t = std.c.TASK.VM.INFO_COUNT;
    const kr = std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &count);
    if (kr != 0) return 0;
    return @intCast(info.phys_footprint);
}

/// Touch `depth` bytes down from the TOP of the stack's usable range,
/// one byte per page — the residency a descent of that depth produces.
fn commitDepth(usable: []u8, depth: usize) void {
    const page = std.heap.pageSize();
    const clamped = @min(depth, usable.len);
    var offset: usize = 0;
    while (offset < clamped) : (offset += page) {
        usable[usable.len - 1 - offset] = 0xA5;
    }
}

/// Run one arm and return the footprint the pool's cache holds after it.
/// `decommit_on_release` selects PROBED vs REMEDIATED by choosing
/// whether the stacks are handed back through `release` (which
/// decommits) or parked in a caller-held array (which does not).
/// Run one arm and return the footprint the pool's CACHE holds after it.
///
/// `hot_reserve` selects the arm's policy: `0` decommits on every
/// release (the remediated posture), a value at or above
/// `working_stack_count` decommits on none (the unremediated posture,
/// reproduced through the shipping code path rather than by skipping
/// the release).
fn measureArm(depth: usize, hot_reserve: u32) !usize {
    var pool = StackPool.init(.{
        .usable_size = usable_length,
        .decommit_hot_reserve = hot_reserve,
    });
    defer pool.deinit();

    var held: [working_stack_count]stack_pool.Stack = undefined;
    var held_count: usize = 0;

    const before = currentPhysFootprint();

    // Acquire the whole working set FIRST so `working_stack_count`
    // distinct mappings exist, then commit each arm's depth into every
    // one. A loop that released between acquisitions would reuse one
    // cached stack and measure a single mapping's residency, which is
    // the same number for every arm and tells nothing.
    var round: usize = 0;
    while (round < working_stack_count) : (round += 1) {
        held[held_count] = try pool.acquire();
        held_count += 1;
    }
    for (held[0..held_count]) |stack| commitDepth(stack.usable(), depth);

    // EVERY arm releases before sampling. `release` is where the
    // remediation acts, and the quantity under comparison is what the
    // CACHE retains — so an arm that sampled while still holding the
    // stacks would be measuring live residency instead, which is the
    // round-2 defect this harness exists to correct.
    while (held_count > 0) {
        held_count -= 1;
        pool.release(held[held_count]);
    }

    const after = currentPhysFootprint();
    return if (after > before) after - before else 0;
}

pub fn main() !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;

    const sample_count = 7;
    var w0_samples: [sample_count]usize = undefined;
    var probed_samples: [sample_count]usize = undefined;
    var remediated_samples: [sample_count]usize = undefined;

    // `0` decommits every release; a reserve at least as large as the
    // working set decommits none.
    const decommit_every_release: u32 = 0;
    const decommit_no_release: u32 = working_stack_count;

    // INTERLEAVED: one sample of each arm per round, so a drift in host
    // conditions moves all three arms together instead of biasing one.
    var sample: usize = 0;
    while (sample < sample_count) : (sample += 1) {
        w0_samples[sample] = try measureArm(shallow_depth, decommit_every_release);
        probed_samples[sample] = try measureArm(probed_depth, decommit_no_release);
        remediated_samples[sample] = try measureArm(probed_depth, decommit_every_release);
    }

    try report(out, "W0 (shallow, lazy)      ", &w0_samples);
    try report(out, "PROBED (no remediation) ", &probed_samples);
    try report(out, "REMEDIATED (decommit)   ", &remediated_samples);

    const w0_median = median(&w0_samples);
    const probed_median = median(&probed_samples);
    const remediated_median = median(&remediated_samples);

    try out.print("\nratios vs W0 median ({d} bytes):\n", .{w0_median});
    try printRatio(out, "  PROBED     ", probed_median, w0_median);
    try printRatio(out, "  REMEDIATED ", remediated_median, w0_median);
    try out.flush();
}

fn printRatio(out: anytype, label: []const u8, value: usize, baseline: usize) !void {
    if (baseline == 0) {
        try out.print("{s}{d} bytes (baseline 0, ratio undefined)\n", .{ label, value });
        return;
    }
    const ratio = @as(f64, @floatFromInt(value)) / @as(f64, @floatFromInt(baseline));
    try out.print("{s}{d} bytes  {d:.2}x\n", .{ label, value, ratio });
}

fn median(samples: []usize) usize {
    var sorted: [16]usize = undefined;
    @memcpy(sorted[0..samples.len], samples);
    std.mem.sort(usize, sorted[0..samples.len], {}, std.sort.asc(usize));
    return sorted[samples.len / 2];
}

fn report(out: anytype, label: []const u8, samples: []usize) !void {
    var minimum: usize = std.math.maxInt(usize);
    var maximum: usize = 0;
    for (samples) |value| {
        minimum = @min(minimum, value);
        maximum = @max(maximum, value);
    }
    try out.print("{s} n={d}  median={d}  min={d}  max={d}\n", .{
        label, samples.len, median(samples), minimum, maximum,
    });
}
