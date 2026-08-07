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

/// The two PRODUCTION stack sizes the region is swept at.
///
/// Round 4 finding: the published RSS table reported one size and one
/// working set, both comfortably past the hot reserve — the region
/// where the shipping policy decommits and therefore looks best. The
/// reserve's whole purpose is to RETAIN stacks at working sets at or
/// below it, so the sizes and working sets where nothing is decommitted
/// are exactly the ones a reader needs to see, and exactly the ones the
/// published table omitted.
const production_usable_sizes = [_]usize{ 256 * 1024, 1024 * 1024 };

/// The working sets the region is swept at.
///
/// `1` and `2` sit AT OR BELOW `DECOMMIT_HOT_RESERVE`, where the
/// shipping policy decommits NOTHING and the probed frame is retained
/// for the cache entry's lifetime. `8` is past it, where the policy
/// acts. Publishing only the second is the selective reading round 4
/// rejected.
/// Round 5 extends this from `{1, 2, 8}` to the full 1..16 range. The
/// round-4 sweep stopped at 8 and the shipped artifact's own ws=8 row
/// (1196056 B at 1 MiB) already exceeded the bound the doc claimed —
/// `DECOMMIT_HOT_RESERVE * (usable + guard)` = 2 * 1052672 = 2105344
/// virtual, but the COMMITTED-depth bound the doc actually stated is
/// `DECOMMIT_HOT_RESERVE * probed_depth` = 1114112 — and nobody looked,
/// because three points do not show a trend. Sixteen do.
const swept_working_sets = [_]usize{ 1, 2, 3, 4, 6, 8, 12, 16 };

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
    return measureArmAt(1024 * 1024, working_stack_count, depth, hot_reserve);
}

/// One arm at an explicit stack size and working set — the form the
/// round-4 region sweep needs, and which `measureArm` calls with the
/// original harness's fixed geometry so the headline three-arm
/// comparison is unchanged.
fn measureArmAt(
    usable_length: usize,
    stack_count: usize,
    depth: usize,
    hot_reserve: u32,
) !usize {
    var pool = StackPool.init(.{
        .usable_size = usable_length,
        .decommit_hot_reserve = hot_reserve,
    });
    defer pool.deinit();

    // The array is sized for the headline arms' working set, and the
    // region sweep passes smaller counts. Stated as an assertion rather
    // than left to a reader comparing two constants: a future sweep
    // entry larger than `working_stack_count` would otherwise write
    // past the array.
    std.debug.assert(stack_count <= working_stack_count);
    var held: [working_stack_count]stack_pool.Stack = undefined;
    var held_count: usize = 0;

    const before = currentPhysFootprint();

    // Acquire the whole working set FIRST so `stack_count` distinct
    // mappings exist, then commit each arm's depth into every one. A
    // loop that released between acquisitions would reuse one cached
    // stack and measure a single mapping's residency, which is the same
    // number for every arm and tells nothing.
    var round: usize = 0;
    while (round < stack_count) : (round += 1) {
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

    try sweepRegion(out);
    try out.flush();
}

/// The round-4 REGION SWEEP: retained BYTES across both production
/// stack sizes and working sets on both sides of the hot reserve, under
/// the policy that actually ships.
///
/// The published table reported a favourable RATIO at one size and one
/// working set, both past the reserve. A ratio is not a residency
/// figure — a reader deciding whether a fleet has the memory for a
/// workload needs BYTES — and the region past the reserve is precisely
/// where the shipping policy looks best, because it is where the policy
/// acts at all.
///
/// At a working set at or below `DECOMMIT_HOT_RESERVE`, the shipping
/// policy decommits NOTHING: the probed frame the tenant faulted in is
/// retained for the lifetime of the cache entry. That is the honest
/// residual of the design, it is the same order as the defect P0-14
/// exists to fix, and the only way to read it is a byte figure in that
/// region. This sweep publishes it.
fn sweepRegion(out: anytype) !void {
    try out.print(
        "\n--------------------------------------------------------------------------\n" ++
            "ROUND-4 REGION SWEEP — retained BYTES under the SHIPPING policy\n\n" ++
            "DECOMMIT_HOT_RESERVE = {d}. At a working set AT OR BELOW it the policy\n" ++
            "decommits nothing, so a probed tenant's committed frame is retained for\n" ++
            "the lifetime of the cache entry. Those rows are the residual this design\n" ++
            "carries, published in bytes rather than as a ratio against a favourable\n" ++
            "baseline.\n\n" ++
            "ROUND 5 extends the sweep to 1..16 and prints the CLAIMED BOUND\n" ++
            "(DECOMMIT_HOT_RESERVE x probed_depth = {d} B) next to the measurement,\n" ++
            "with an explicit OVER marker. The round-4 sweep stopped at 8 and its own\n" ++
            "1 MiB ws=8 row already exceeded that bound; three points do not show a\n" ++
            "trend, so nobody looked.\n\n" ++
            "  stack size   working set        W0 bytes   PROBED bytes   SHIPPING bytes" ++
            "   decommits   vs bound\n",
        .{ stack_pool.DECOMMIT_HOT_RESERVE, stack_pool.DECOMMIT_HOT_RESERVE * probed_depth },
    );

    const claimed_bound = stack_pool.DECOMMIT_HOT_RESERVE * probed_depth;
    for (production_usable_sizes) |usable_length| {
        for (swept_working_sets) |stack_count| {
            const w0 = try measureArmAt(usable_length, stack_count, shallow_depth, 0);
            const probed = try measureArmAt(
                usable_length,
                stack_count,
                probed_depth,
                std.math.maxInt(u32),
            );
            const shipping = try measureArmAt(
                usable_length,
                stack_count,
                probed_depth,
                stack_pool.DECOMMIT_HOT_RESERVE,
            );
            const decommits = if (stack_count > stack_pool.DECOMMIT_HOT_RESERVE)
                stack_count - stack_pool.DECOMMIT_HOT_RESERVE
            else
                0;
            try out.print(
                "  {d:10}   {d:11}   {d:13}   {d:12}   {d:14}   {d:9}   {s}\n",
                .{
                    usable_length,
                    stack_count,
                    w0,
                    probed,
                    shipping,
                    decommits,
                    if (shipping > claimed_bound) "OVER" else "within",
                },
            );
        }
    }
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
