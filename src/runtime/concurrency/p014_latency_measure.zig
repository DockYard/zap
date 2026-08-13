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
//!
//! ## Three round-5 corrections
//!
//! 1. THE GEOMETRY WAS NOT PRODUCTION. This harness ran at
//!    `default_usable_size` (256 KiB) while production fiber stacks are
//!    1 MiB (`abi.production_fiber_stack_size`). `commitDepth` clamps to
//!    `usable.len`, so the DEEP arm's 557056-byte frame — the
//!    `crypto.tls.Server.init` geometry the whole program exists for —
//!    was silently truncated to 262144, and every "deep" number was
//!    measured on a tenant less than half the modelled depth. Both
//!    geometries are now swept, and the production constant is IMPORTED
//!    rather than restated so it cannot drift.
//!
//! 2. THE PER-STACK FIGURE WAS DIVIDED TWICE. `measureArm` already
//!    returns nanoseconds per STACK (it divides by
//!    `cycles_per_sample * working_set`). The artifact and the
//!    `stack_pool.zig` doc then divided the worst cell by the working
//!    set again, publishing 8296 ns/cycle as "~519 ns per stack" and
//!    concluding the cost stays under a fresh mapping. 8296 IS the
//!    per-stack figure. The conclusion that depended on the halved
//!    number is retracted; see (3) for what replaced it.
//!
//! 3. THE FRESH-MAPPING REFERENCE WAS A CONSTANT FROM ANOTHER MACHINE.
//!    Every "still under a fresh mapping" claim compared against E9's
//!    1646 ns, measured on a host this one is not. A FRESH arm now
//!    measures the same quantity in the same process — mmap, guard
//!    mprotect, first-touch to the arm's depth, munmap — so
//!    `cond/fresh` is a same-machine ratio. Where pooled reuse is
//!    SLOWER than not pooling, the table says so.

const std = @import("std");
const builtin = @import("builtin");
const stack_pool = @import("stack_pool.zig");
const abi = @import("abi.zig");
const StackPool = stack_pool.StackPool;

/// The two geometries the sweep runs at.
///
/// `production_fiber_stack_size` is imported from `abi.zig` rather than
/// restated: the round-5 finding is that this harness measured 256 KiB
/// while production runs 1 MiB, and a copied constant is exactly how
/// that recurs. `default_usable_size` is kept because it is the geometry
/// the E9 floor was measured on, so the two rows are comparable to the
/// published history as well as to production.
const swept_usable_sizes = [_]usize{
    stack_pool.default_usable_size,
    abi.production_fiber_stack_size,
};

/// What a SHALLOW (pre-probing) tenant touches: a few pages near the
/// top, which is all an ordinary fiber ever faulted in.
const shallow_depth = 3 * 16 * 1024;

/// What a PROBED deep tenant touches: the `crypto.tls.Server.init`
/// geometry — 557056 bytes of frame, every stride of it touched on the
/// way down because that is what makes the guard reachable.
///
/// At the 256 KiB geometry `commitDepth` clamps this to 262144, which is
/// why the sweep reports both sizes and labels the clamp: a "deep" row
/// at 256 KiB is a 262144-byte tenant, not a 557056-byte one, and
/// reading it as the latter is what round 5 rejected.
const probed_depth = 557056;

/// Cycles per sample. Large enough that the per-cycle figure is not
/// dominated by the clock's own resolution.
const cycles_per_sample = 2000;

/// Paired interleaved samples per arm.
///
/// The program's floor is 5. Round 6 raises it to 11: the round-5
/// artifact's deep-tenant ratios (4.84 / 6.44 / 8.39) did not reproduce
/// across independent runs of the same harness at 7 samples (2.22 / 3.04
/// / 3.72, and 5.95), so seven medians were not enough to make the
/// magnitude stable. Eleven, with min/median/max published per arm, is
/// what the round-6 verdict is worded to — and the verdict is stated as a
/// RANGE, because the honest reading of this distribution is a range.
const sample_count = 11;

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

/// One SPAWN/DIE cycle with NO POOL AT ALL: `mmap` a fresh reservation,
/// `mprotect` its guard page, first-touch it to `depth`, `munmap` it.
///
/// This is the round-5 finding's arm, and what it replaces is a
/// CONSTANT. Every "the pooled cost stays under a fresh mapping" claim
/// in rounds 3 and 4 compared a number measured HERE against E9's
/// 1646 ns, measured on a different host — one that this machine's own
/// measurements show is roughly 2.09x faster at this operation. A ratio
/// whose numerator and denominator come from different machines is not a
/// ratio, and the conclusion it carried ("still under a fresh mapping")
/// was not supported.
///
/// The arm reproduces exactly what `StackPool.acquire` does on a MISS
/// (one anonymous `mmap` plus one `mprotect` of the low guard page) plus
/// what the tenant does (first-touch to `depth`) plus what `release`
/// does when the cache is full (`munmap`). It is the honest alternative
/// to pooling, measured in the same process, in the same interleaved
/// rounds, at the same depth.
///
/// ## Why `depth` is passed, and why it changes the verdict
///
/// The table reports TWO fresh columns, and the difference between them
/// is the whole adjudication:
///
///   FRESH    — `depth` is the arm's own tenant depth. The mapping
///              machinery AND the tenant's page faults, which is what a
///              spawn/die cycle costs when you do not pool.
///   FRESH1P  — `depth` is ONE PAGE. E9's literal measurement shape
///              ("mmap + guard mprotect + first-page fault + munmap"),
///              and the shape the 1646 ns constant names.
///
/// FRESH is the apples-to-apples comparison, because a deep tenant
/// faults its depth in under EITHER policy — pooling does not make those
/// faults go away, it makes them cheaper or not. FRESH1P prices only the
/// mapping machinery, so comparing a depth-committing pooled cycle
/// against it charges the pooled side for work the fresh side never did.
///
/// Both are published because the round-5 finding quotes a ratio built
/// on the FRESH1P shape, and a column a reader cannot see is a number
/// they cannot check.
fn measureFreshMappingArm(io: std.Io, working_set: usize, usable_size: usize, depth: usize) !u64 {
    const page = std.heap.pageSize();
    const guard_length = page;
    const mapping_length = usable_size + guard_length;

    const started = std.Io.Clock.now(.awake, io);
    var cycle: usize = 0;
    while (cycle < cycles_per_sample) : (cycle += 1) {
        var index: usize = 0;
        while (index < working_set) : (index += 1) {
            const mapping = std.posix.mmap(
                null,
                mapping_length,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            ) catch return error.StackReservationFailed;
            // The guard, spelled exactly as `StackPool.acquire`'s miss
            // path spells it. Without it this arm would be measuring a
            // cheaper operation than the pool's own miss and the
            // comparison would flatter pooling.
            if (std.c.mprotect(@ptrCast(mapping.ptr), guard_length, .{}) != 0) {
                std.posix.munmap(mapping);
                return error.GuardProtectionFailed;
            }
            // The FAIL-CLOSED ADMISSION READBACK, which round 6 found
            // missing. `StackPool.acquire`'s miss path does not merely
            // `mprotect` — it then asks the OS for its own view of the
            // region (`mach_vm_region` on Darwin) and refuses the stack
            // if the guard cannot be shown PROT_NONE. That is a syscall,
            // it is on the miss path, and this arm claimed in its own
            // doc to reproduce "exactly what StackPool.acquire does on a
            // MISS" while omitting it.
            //
            // The omission biased the adjudication AGAINST pooling in
            // the one direction that matters: the FRESH columns are the
            // denominator of `cond/fresh`, so understating them
            // understates how expensive not pooling is.
            //
            // MEASURED on this host at the 1 MiB geometry, 2000 cycles,
            // 11 paired samples, isolating the readback:
            //
            //   FRESH1P   without 2244 ns [2050..2909]
            //             with    2974 ns [2651..3414]   +730 ns
            //   FRESH     without 23047 ns [21262..24545]
            //             with    23485 ns [22277..26252]  +438 ns
            //
            // Smaller than the round-6 finding's cited +1217/+4731 — the
            // numbers here are what THIS host measures and are recorded
            // as such — but the same sign, and the FRESH1P delta is ~30%
            // of that arm, which is not a rounding difference in a
            // column used as a ratio denominator.
            //
            // Calling the pool's own `verifyGuardProtection` rather than
            // re-spelling the query keeps the arm honest by construction:
            // if the miss path's verification changes, this changes with
            // it.
            try StackPool.verifyGuardProtection(.{
                .mapping = mapping,
                .guard_length = guard_length,
            });
            commitDepth(mapping[guard_length..], depth);
            std.posix.munmap(mapping);
        }
    }
    const ended = std.Io.Clock.now(.awake, io);

    const total: u64 = @intCast(@max(0, ended.nanoseconds - started.nanoseconds));
    return total / (cycles_per_sample * working_set);
}

/// One arm: `cycles_per_sample` spawn/die cycles over a working set of
/// `working_set` stacks, returning nanoseconds PER STACK.
///
/// Per STACK, not per cycle — the divisor is `cycles_per_sample *
/// working_set`. Round 5's finding is that the artifact and
/// `stack_pool.zig` divided the returned figure by the working set a
/// SECOND time, publishing 8296 ns/stack as "~519 ns per stack" and
/// concluding from the halved number that the cost stays under a fresh
/// mapping. The name says per-stack now so the next reader does not
/// repeat it.
fn measureArm(
    io: std.Io,
    working_set: usize,
    usable_size: usize,
    depth: usize,
    arm: DecommitArm,
) !u64 {
    var pool = StackPool.init(.{
        .usable_size = usable_size,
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

    try out.print("P0-14 deep_frame_latency_ns — nanoseconds PER STACK per spawn/die cycle\n", .{});
    try out.print(
        "hot_reserve={d} cycles/sample={d} samples={d} (paired, interleaved)\n",
        .{ stack_pool.DECOMMIT_HOT_RESERVE, cycles_per_sample, sample_count },
    );
    try out.print(
        "\nEvery figure is PER STACK. measureArm divides by cycles*working_set,\n" ++
            "so the column IS the per-stack cost; dividing it again by the working\n" ++
            "set (as rounds 3 and 4 did) halves or worse the number being read.\n",
        .{},
    );
    try out.print(
        "\nNONE is the TRUE BASELINE: no decommit at release, the pre-P0-14\n" ++
            "behaviour. FRESH is not pooling at all — mmap + guard mprotect +\n" ++
            "first-touch + munmap, measured HERE rather than taken from E9's\n" ++
            "1646 ns constant, which came from a different and faster host.\n" ++
            "cond/fresh > 1 means pooled reuse is SLOWER than not pooling.\n\n",
        .{},
    );

    for (swept_usable_sizes) |usable_size| {
        try out.print(
            "\n===== usable={d} bytes ({s}) =====\n",
            .{
                usable_size,
                if (usable_size == abi.production_fiber_stack_size)
                    "PRODUCTION fiber stack"
                else
                    "stack-pool default; the E9 measurement geometry",
            },
        );
        if (probed_depth > usable_size) {
            try out.print(
                "  NOTE: the DEEP tenant's {d}-byte frame is CLAMPED to {d} here.\n" ++
                    "  These deep rows model a {d}-byte tenant, not the full\n" ++
                    "  crypto.tls.Server.init frame. The production rows below do.\n",
                .{ probed_depth, usable_size, usable_size },
            );
        }
        try out.print(
            "\n  tenant   working set      NONE  conditional  UNCONDITIONAL     " ++
                "FRESH   FRESH1P  cond/none  cond/fresh  cond/fresh1p\n",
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
                var fresh_samples: [sample_count]u64 = undefined;
                var fresh_first_page_samples: [sample_count]u64 = undefined;

                // INTERLEAVED: one sample of each arm per round, so a
                // drift in host conditions moves all four arms together
                // instead of biasing one. The FRESH arm is inside the
                // same rounds for exactly that reason — a fresh-mapping
                // figure measured in a separate pass would be no better
                // than the imported constant it replaces.
                var sample: usize = 0;
                while (sample < sample_count) : (sample += 1) {
                    none_samples[sample] =
                        try measureArm(io, working_set, usable_size, tenant.depth, .none);
                    conditional_samples[sample] =
                        try measureArm(io, working_set, usable_size, tenant.depth, .conditional);
                    unconditional_samples[sample] =
                        try measureArm(io, working_set, usable_size, tenant.depth, .unconditional);
                    fresh_samples[sample] =
                        try measureFreshMappingArm(io, working_set, usable_size, tenant.depth);
                    fresh_first_page_samples[sample] = try measureFreshMappingArm(
                        io,
                        working_set,
                        usable_size,
                        std.heap.pageSize(),
                    );
                }

                const baseline = spread(&none_samples);
                const with_policy = spread(&conditional_samples);
                const without_policy = spread(&unconditional_samples);
                const fresh = spread(&fresh_samples);
                const fresh_first_page = spread(&fresh_first_page_samples);
                try out.print(
                    "  {s}  {d:11}  {d:6} ns  {d:8} ns  {d:10} ns  {d:6} ns  {d:6} ns  " ++
                        "{d:7.2}x  {d:8.2}x  {d:10.2}x\n",
                    .{
                        tenant.label,
                        working_set,
                        baseline.median,
                        with_policy.median,
                        without_policy.median,
                        fresh.median,
                        fresh_first_page.median,
                        ratioAgainst(baseline.median, with_policy.median),
                        ratioAgainst(fresh.median, with_policy.median),
                        ratioAgainst(fresh_first_page.median, with_policy.median),
                    },
                );

                // DISPERSION, per arm, per point — round 6's finding.
                //
                // The round-5 artifact published cond/fresh1p as
                // 4.84 / 6.44 / 8.39 at ws=4/8/16, and independent
                // re-runs of the same harness read 2.22 / 3.04 / 3.72 and
                // 5.95. A median with no spread beside it cannot tell a
                // reader whether a figure is the arm's behaviour or the
                // run's weather, and the deep-tenant verdict was stated
                // from the single favourable run. Every arm now prints
                // min/median/max exactly as the RSS headline block does,
                // and the verdict below is worded to the RANGE these
                // establish rather than to a point estimate.
                try out.print(
                    "           spread: none[{d}..{d}] cond[{d}..{d}] uncond[{d}..{d}] " ++
                        "fresh[{d}..{d}] fresh1p[{d}..{d}]  " ++
                        "cond/fresh1p[{d:.2}..{d:.2}]\n",
                    .{
                        baseline.minimum,          baseline.maximum,
                        with_policy.minimum,       with_policy.maximum,
                        without_policy.minimum,    without_policy.maximum,
                        fresh.minimum,             fresh.maximum,
                        fresh_first_page.minimum,  fresh_first_page.maximum,
                        // The RANGE of the ratio, computed from the
                        // extremes in the direction each moves it: the
                        // smallest ratio pairs the cheapest conditional
                        // sample with the dearest fresh1p, and vice
                        // versa. A ratio-of-medians alone hides how much
                        // of the published magnitude is noise.
                        ratioAgainst(fresh_first_page.maximum, with_policy.minimum),
                        ratioAgainst(fresh_first_page.minimum, with_policy.maximum),
                    },
                );
            }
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

/// Median plus the extremes — what a reader needs to tell a stable
/// figure from a lucky one.
///
/// Round-6 finding: the round-5 artifact published cond/fresh1p ratios of
/// 4.84 / 6.44 / 8.39 that independent re-runs of the same harness could
/// not reproduce (2.22 / 3.04 / 3.72, and 5.95). The medians were real;
/// what was missing was any indication of how wide the underlying
/// distribution is, which is what makes a single run's magnitude look
/// settled when it is not.
const Spread = struct {
    median: u64,
    minimum: u64,
    maximum: u64,
};

fn spread(samples: []u64) Spread {
    var minimum: u64 = std.math.maxInt(u64);
    var maximum: u64 = 0;
    for (samples) |value| {
        minimum = @min(minimum, value);
        maximum = @max(maximum, value);
    }
    return .{ .median = median(samples), .minimum = minimum, .maximum = maximum };
}
