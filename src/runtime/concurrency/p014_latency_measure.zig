//! P0-14 round-3 deep-frame latency harness.
//!
//! Measures `deep_frame_latency_ns` — the metric the P0-14 ledger
//! declares required and which round 2 never captured — as the cost of
//! one POOLED SPAWN/DIE CYCLE: acquire a stack, drive it to the depth
//! the arm models, release it back to the pool.
//!
//! That cycle is the quantity the E9 floor
//! (`docs/concurrency-bench-results.md`: 8.99 ns pooled spawn against
//! 1646 ns for a fresh mapping) is stated in, so measuring the same
//! shape is what makes the two numbers comparable at all.
//!
//! ## What the A/B varies, and what it holds fixed
//!
//! Exactly one thing differs between the paired arms: the pool's
//! `decommit_hot_reserve`. Setting it to `0` reproduces the round-2
//! UNCONDITIONAL decommit; leaving it at `DECOMMIT_HOT_RESERVE` is the
//! shipping conditional policy. Same working set, same tenant depth,
//! same cache capacity, same process, same interleaving — so the
//! difference between the two numbers is the policy and nothing else.
//!
//! An earlier version of this harness varied the WORKING SET instead
//! (a small set staying inside the reserve, a large one exceeding it)
//! and read 8690 ns/cycle for the "decommit" arm. That number was
//! almost entirely `mmap`/`munmap`: `cacheCapacity` is `live_peak / 2`,
//! so a pool warmed to exactly the working set caches only half of it
//! and re-maps the rest every cycle. Two different amounts of mapping
//! traffic were being compared and the difference attributed to the
//! decommit. Both faults are fixed here — the peak is warmed to twice
//! the working set so every measured acquire is a pool HIT, and the
//! policy is the only variable.
//!
//! ## Why the whole curve is reported
//!
//! The conditional policy retains a CONSTANT number of hot stacks, so
//! its advantage is largest when the working set fits in the reserve
//! and shrinks as the surplus grows. Reporting only the favourable end
//! would be the same selective reading the round-2 numbers were
//! rejected for, so every working set from 1 to 16 is printed.

const std = @import("std");
const stack_pool = @import("stack_pool.zig");
const StackPool = stack_pool.StackPool;

const usable_length = stack_pool.default_usable_size;

/// What a SHALLOW (pre-probing) tenant touches: a few pages near the
/// top, which is all an ordinary fiber ever faulted in.
const shallow_depth = 3 * 16 * 1024;

/// What a PROBED deep tenant touches: the `crypto.tls.Server.init`
/// geometry — 557056 bytes of frame, every stride of it touched on the
/// way down because that is what makes the guard reachable.
const probed_depth = 557056;

/// Cycles per sample. Large enough that the per-cycle figure is not
/// dominated by the clock's own resolution.
const cycles_per_sample = 2000;

/// Paired interleaved samples per arm. The finding requires >= 5.
const sample_count = 7;

fn commitDepth(usable: []u8, depth: usize) void {
    const page = std.heap.pageSize();
    const clamped = @min(depth, usable.len);
    var offset: usize = 0;
    while (offset < clamped) : (offset += page) {
        usable[usable.len - 1 - offset] = 0xA5;
    }
}

/// Which decommit policy an arm runs.
///
/// `none` is the TRUE PRE-P0-14 BASELINE and the round-4 finding it
/// closes: the published A/B compared two policies that BOTH decommit,
/// so every number in it was a comparison between two remediations and
/// none of them said what the remediation costs against the code that
/// shipped before P0-14 existed. A speedup of one mitigation over
/// another is not a performance claim; the only claim a reader can act
/// on is against the behaviour they had.
const DecommitArm = enum {
    /// No decommit at release at all — what the pool did before P0-14.
    /// The stack keeps every page the probed tenant faulted in, for the
    /// lifetime of the cache entry.
    none,
    /// Decommit on every release, no reserve.
    unconditional,
    /// Decommit only past the hot reserve — the shipping policy.
    conditional,
};

/// One arm: `cycles_per_sample` spawn/die cycles over a working set of
/// `working_set` stacks, returning nanoseconds per cycle.
fn measureArm(io: std.Io, working_set: usize, depth: usize, arm: DecommitArm) !u64 {
    var pool = StackPool.init(.{
        .usable_size = usable_length,
        .decommit_hot_reserve = switch (arm) {
            // A reserve at or above the cache capacity means no cached
            // stack is ever past it, so no release decommits — which is
            // exactly the pre-P0-14 behaviour, expressed through the
            // same knob so the arms differ in ONE parameter.
            .none => std.math.maxInt(u32),
            .unconditional => 0,
            .conditional => stack_pool.DECOMMIT_HOT_RESERVE,
        },
    });
    defer pool.deinit();

    var held: [128]stack_pool.Stack = undefined;

    // Warm the PEAK to twice the working set before measuring.
    //
    // Load-bearing, not hygiene. `cacheCapacity` is `live_peak / 2`, so
    // a pool warmed to exactly `working_set` caches only half of it and
    // `munmap`s the rest — and the next cycle re-`mmap`s them, putting
    // a 1646 ns fresh-mapping cost inside every measured cycle.
    // Warming to 2x makes the capacity equal the working set, so every
    // release in the measured loop lands in the CACHE and every acquire
    // is a pool HIT — the shape the E9 floor was measured on, and the
    // only shape in which the decommit policy is the variable.
    var index: usize = 0;
    while (index < working_set * 2) : (index += 1) held[index] = try pool.acquire();
    while (index > 0) {
        index -= 1;
        pool.release(held[index]);
    }

    const started = std.Io.Clock.now(.awake, io);
    var cycle: usize = 0;
    while (cycle < cycles_per_sample) : (cycle += 1) {
        var acquired: usize = 0;
        while (acquired < working_set) : (acquired += 1) {
            held[acquired] = try pool.acquire();
            commitDepth(held[acquired].usable(), depth);
        }
        while (acquired > 0) {
            acquired -= 1;
            pool.release(held[acquired]);
        }
    }
    const ended = std.Io.Clock.now(.awake, io);

    const total: u64 = @intCast(@max(0, ended.nanoseconds - started.nanoseconds));
    return total / (cycles_per_sample * working_set);
}

pub fn main() !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;

    if (stack_pool.poison_on_release) {
        try out.print(
            "SKIPPED: Debug poisons every released stack, which commits every page\n" ++
                "and makes the cycle cost a memset rather than the policy under test.\n" ++
                "Build with -O ReleaseFast.\n",
            .{},
        );
        try out.flush();
        return;
    }

    try out.print("P0-14 deep_frame_latency_ns — pooled spawn/die cycle\n", .{});
    try out.print(
        "usable={d} hot_reserve={d} cycles/sample={d} samples={d} (paired, interleaved)\n",
        .{ usable_length, stack_pool.DECOMMIT_HOT_RESERVE, cycles_per_sample, sample_count },
    );
    try out.print("E9 pooled-spawn floor: 8.99 ns; fresh mapping: 1646 ns\n", .{});
    try out.print(
        "\nNONE is the TRUE BASELINE: no decommit at release, the pre-P0-14\n" ++
            "behaviour. Both other arms are REMEDIATIONS, and the cost that\n" ++
            "matters is theirs against NONE — not one against the other.\n\n",
        .{},
    );
    try out.print(
        "  tenant   working set        NONE   conditional  UNCONDITIONAL   " ++
            "cond/none  uncond/none\n",
        .{},
    );

    for ([_]struct { label: []const u8, depth: usize }{
        .{ .label = "SHALLOW", .depth = shallow_depth },
        .{ .label = "DEEP   ", .depth = probed_depth },
    }) |tenant| {
        for ([_]usize{ 1, 2, 4, 8, 16 }) |working_set| {
            var none_samples: [sample_count]u64 = undefined;
            var conditional_samples: [sample_count]u64 = undefined;
            var unconditional_samples: [sample_count]u64 = undefined;

            // INTERLEAVED: one sample of each arm per round, so a drift
            // in host conditions moves all three arms together instead
            // of biasing one.
            var sample: usize = 0;
            while (sample < sample_count) : (sample += 1) {
                none_samples[sample] = try measureArm(io, working_set, tenant.depth, .none);
                conditional_samples[sample] =
                    try measureArm(io, working_set, tenant.depth, .conditional);
                unconditional_samples[sample] =
                    try measureArm(io, working_set, tenant.depth, .unconditional);
            }

            const baseline = median(&none_samples);
            const with_policy = median(&conditional_samples);
            const without_policy = median(&unconditional_samples);
            const conditional_ratio = ratioAgainst(baseline, with_policy);
            const unconditional_ratio = ratioAgainst(baseline, without_policy);
            try out.print(
                "  {s}  {d:11}  {d:7} ns   {d:8} ns   {d:9} ns   {d:8.2}x   {d:8.2}x\n",
                .{
                    tenant.label,   working_set,        baseline,
                    with_policy,    without_policy,     conditional_ratio,
                    unconditional_ratio,
                },
            );
        }
    }
    try out.flush();
}

/// `measured / baseline`, the honest direction: >1 means the policy
/// costs MORE than doing nothing. Reported rather than a "speedup"
/// because the baseline is what the code did before, and a remediation
/// that is slower than the baseline should read as slower.
fn ratioAgainst(baseline: u64, measured: u64) f64 {
    if (baseline == 0) return 0;
    return @as(f64, @floatFromInt(measured)) / @as(f64, @floatFromInt(baseline));
}

fn median(samples: []u64) u64 {
    var sorted: [sample_count]u64 = undefined;
    @memcpy(sorted[0..samples.len], samples);
    std.mem.sort(u64, sorted[0..samples.len], {}, std.sort.asc(u64));
    return sorted[samples.len / 2];
}
