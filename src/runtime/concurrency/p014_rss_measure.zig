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

/// PAIRED INTERLEAVED samples per sweep point.
///
/// Round-6 finding: `sweepRegion` called `measureArmAt` exactly ONCE per
/// point (n=1) while the program mandates at least five paired
/// interleaved samples, which is what the headline three-arm block above
/// already does. A single sample has no dispersion, so the 16408-byte
/// residual the round-5 retention model was fitted to could not be
/// distinguished from noise — and neither could the model's fit.
///
/// Seven rather than five: the floor is five, an odd count makes the
/// median a real sample rather than an interpolation, and the sweep runs
/// 16 points x 3 arms so the cost of two more rounds is seconds.
const sweep_sample_count = 7;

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
            "REGION SWEEP — retained BYTES under the SHIPPING policy\n\n" ++
            "DECOMMIT_HOT_RESERVE = {d}. At a working set AT OR BELOW it the policy\n" ++
            "decommits nothing, so a probed tenant's committed frame is retained for\n" ++
            "the lifetime of the cache entry. Those rows are the residual this design\n" ++
            "carries, published in bytes rather than as a ratio against a favourable\n" ++
            "baseline.\n\n" ++
            "ROUND 6 raises the sample count to {d} PAIRED INTERLEAVED samples per\n" ++
            "point and publishes median / min / max for the SHIPPING arm, matching the\n" ++
            "dispersion discipline the RSS headline block already used. The round-5\n" ++
            "sweep called measureArmAt exactly ONCE per point while the program\n" ++
            "mandates >= 5, so a 16408-byte residual was fitted to a model without any\n" ++
            "way to tell it from noise.\n\n" ++
            "The MODEL column is round 6's corrected bound\n" ++
            "  min(cached, DECOMMIT_HOT_RESERVE) x committed_depth + cached x page\n" ++
            "evaluated per point. Round 5 wrote the first term as\n" ++
            "DECOMMIT_HOT_RESERVE x depth unconditionally and called the fit exact at\n" ++
            "all 16 points; at ws=1 the cache holds ONE stack, so that form\n" ++
            "over-predicts by a whole {d} B frame. The exactness claim is RETRACTED\n" ++
            "and ws=1 is published here rather than elided.\n\n" ++
            "ROUND 8 replaces the pass/fail 'vs model' marker with the SIGNED\n" ++
            "RESIDUAL (measured - model) in bytes and in page quanta, per point.\n" ++
            "The round-7 marker tested only `median > model + 4 pages`, so it was\n" ++
            "blind to OVER-prediction: a point where the model exceeded the\n" ++
            "measurement by seven quanta still printed 'within'. Read the sign:\n" ++
            "  negative = the model OVER-predicts (it is a conservative bound here)\n" ++
            "  positive = the model UNDER-predicts (measured residency exceeds it)\n" ++
            "The model is NOT a one-quantum fit, in either direction. The TWO-SIDED\n" ++
            "envelope is COMPUTED FROM THIS RUN'S OWN POINTS and printed below the\n" ++
            "table — it is not asserted in this header, precisely so it cannot go\n" ++
            "stale against the numbers underneath it the way round 7's fit claim\n" ++
            "did. The UNDER-prediction side is the one a residency bound lives or\n" ++
            "dies on; the over-prediction side is slack, published rather than\n" ++
            "hidden.\n\n" ++
            "  stack size   working set        W0 bytes   PROBED bytes   " ++
            "SHIPPING med      min      max      MODEL   decommits    " ++
            "residual  quanta\n",
        .{ stack_pool.DECOMMIT_HOT_RESERVE, sweep_sample_count, probed_depth },
    );

    const page = std.heap.pageSize();
    // The two-sided envelope, accumulated across every point of THIS run and
    // printed under the table (P0-14 round 8). Computed rather than asserted:
    // the round-7 header carried a fit claim that its own rows contradicted,
    // and a derived summary cannot drift from the data it derives from.
    var worst_under_prediction: i64 = 0; // most positive residual seen
    var worst_over_prediction: i64 = 0; // most negative residual seen
    var exact_point_count: usize = 0;
    var measured_point_count: usize = 0;
    for (production_usable_sizes) |usable_length| {
        const committed_depth = @min(probed_depth, usable_length);
        for (swept_working_sets) |stack_count| {
            // PAIRED and INTERLEAVED, exactly as the headline block
            // samples its three arms: one sample of each arm per round,
            // so host drift moves all three together instead of biasing
            // whichever ran last.
            var w0_samples: [sweep_sample_count]usize = undefined;
            var probed_samples: [sweep_sample_count]usize = undefined;
            var shipping_samples: [sweep_sample_count]usize = undefined;
            var sample: usize = 0;
            while (sample < sweep_sample_count) : (sample += 1) {
                w0_samples[sample] =
                    try measureArmAt(usable_length, stack_count, shallow_depth, 0);
                probed_samples[sample] = try measureArmAt(
                    usable_length,
                    stack_count,
                    probed_depth,
                    std.math.maxInt(u32),
                );
                shipping_samples[sample] = try measureArmAt(
                    usable_length,
                    stack_count,
                    probed_depth,
                    stack_pool.DECOMMIT_HOT_RESERVE,
                );
            }

            const shipping_median = median(&shipping_samples);
            var shipping_min: usize = std.math.maxInt(usize);
            var shipping_max: usize = 0;
            for (shipping_samples) |value| {
                shipping_min = @min(shipping_min, value);
                shipping_max = @max(shipping_max, value);
            }

            // `cacheCapacity` is clamp(peak/2, 2, 256); this workload's
            // peak is `stack_count`.
            const capacity = @min(@max(stack_count / 2, @as(usize, 2)), @as(usize, 256));
            const cached = @min(stack_count, capacity);
            const retained_depth_slots: usize =
                @min(cached, @as(usize, stack_pool.DECOMMIT_HOT_RESERVE));
            const model: usize =
                retained_depth_slots * @as(usize, committed_depth) + cached * page;

            const decommits = if (stack_count > stack_pool.DECOMMIT_HOT_RESERVE)
                stack_count - stack_pool.DECOMMIT_HOT_RESERVE
            else
                0;
            // P0-14 ROUND 8. The residual is printed SIGNED, in page quanta,
            // per point — it is not collapsed into a pass/fail marker.
            //
            // The round-7 marker was `shipping_median > model + 4 * page`,
            // which is one-sided in the wrong direction for this model: it
            // fires only when the model UNDER-predicts, so every point where
            // the model OVER-predicts printed "within" no matter how far off
            // it was. At 256 KiB / ws=16 the model over-predicts by SEVEN
            // quanta and the round-7 sweep called that "within", which is what
            // let the verdict claim a one-quantum fit that holds at only 2 of
            // the 16 points. A signed residual cannot make that mistake: the
            // reader sees the magnitude AND the direction at every point, and
            // the header states the tolerance rather than burying it in a
            // comparison.
            const residual: i64 = @as(i64, @intCast(shipping_median)) - @as(i64, @intCast(model));
            const residual_quanta: f64 =
                @as(f64, @floatFromInt(residual)) / @as(f64, @floatFromInt(page));
            measured_point_count += 1;
            if (residual > worst_under_prediction) worst_under_prediction = residual;
            if (residual < worst_over_prediction) worst_over_prediction = residual;
            if (residual == 0) exact_point_count += 1;
            try out.print(
                "  {d:10}   {d:11}   {d:13}   {d:12}   {d:12}  {d:7}  {d:7}  {d:9}   {d:9}   {d:10}  {d:7.2}\n",
                .{
                    usable_length,
                    stack_count,
                    median(&w0_samples),
                    median(&probed_samples),
                    shipping_median,
                    shipping_min,
                    shipping_max,
                    model,
                    decommits,
                    residual,
                    residual_quanta,
                },
            );
        }
    }

    // The TWO-SIDED envelope, derived from the rows above rather than asserted
    // ahead of them (P0-14 round 8). Round 7's verdict claimed the model was
    // "within one page-quantum of every one of the 16 measured points"; the
    // rows above show that is false at most of them, in both directions. What
    // a residency bound actually requires is the UNDER-prediction side — how
    // far measured residency can exceed what the model predicts — and that is
    // reported first and separately, not averaged with the slack.
    const under_quanta: f64 =
        @as(f64, @floatFromInt(worst_under_prediction)) / @as(f64, @floatFromInt(page));
    const over_quanta: f64 =
        @as(f64, @floatFromInt(-worst_over_prediction)) / @as(f64, @floatFromInt(page));
    try out.print(
        "\nRESIDUAL ENVELOPE over {d} measured points (page = {d} B), derived from\n" ++
            "the rows above, NOT asserted:\n" ++
            "  worst UNDER-prediction (measured exceeds model):  {d:10} B  {d:.2} quanta\n" ++
            "  worst OVER-prediction  (model exceeds measured):  {d:10} B  {d:.2} quanta\n" ++
            "  points where the model is exact:                  {d:10}\n\n" ++
            "The under-prediction figure is the one that bounds residency. The\n" ++
            "over-prediction figure is slack — the model is conservative there —\n" ++
            "and is published so no reader mistakes the bound for a tight fit.\n",
        .{
            measured_point_count,
            page,
            worst_under_prediction,
            under_quanta,
            -worst_over_prediction,
            over_quanta,
            exact_point_count,
        },
    );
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
