const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Child = std.process.Child;
const ClientMessage = std.zig.Client.Message;
const Io = std.Io;
const MultiReader = Io.File.MultiReader;
const ServerMessage = std.zig.Server.Message;

const child_test_name_key = "ZAP_TEST_CHILD_EXACT_NAME";
const child_recursion_token_key = "ZAP_TEST_CHILD_RECURSION_TOKEN";
const child_alarm_seconds_key = "ZAP_TEST_CHILD_ALARM_SECONDS";

/// Extra seconds granted to the child's own alarm beyond the parent deadline.
///
/// The parent's absolute deadline governs every read, so the alarm only has to
/// catch a child that closed its streams and then never exited. Letting the
/// parent expire first keeps the ordinary timeout path observable and reserves
/// the alarm for the case the parent cannot detect.
const child_alarm_grace_seconds = 5;
const recursion_token_bytes = 16;
const recursion_token_hex_bytes = recursion_token_bytes * 2;
const protocol_header_bytes = @sizeOf(ServerMessage.Header);
const test_results_body_bytes = @sizeOf(ServerMessage.TestResults);
const TestResultFlags = ServerMessage.TestResults.Flags;
const LogErrorCount = @FieldType(TestResultFlags, "log_err_count");
const LeakCount = @FieldType(TestResultFlags, "leak_count");

comptime {
    std.debug.assert(@sizeOf(ClientMessage.Header) == 8);
    std.debug.assert(@alignOf(ClientMessage.Header) == 4);
    std.debug.assert(@offsetOf(ClientMessage.Header, "tag") == 0);
    std.debug.assert(@offsetOf(ClientMessage.Header, "bytes_len") == 4);
    std.debug.assert(@sizeOf(ServerMessage.Header) == 8);
    std.debug.assert(@alignOf(ServerMessage.Header) == 4);
    std.debug.assert(@offsetOf(ServerMessage.Header, "tag") == 0);
    std.debug.assert(@offsetOf(ServerMessage.Header, "bytes_len") == 4);
    std.debug.assert(@sizeOf(ServerMessage.TestResults) == 12);
    std.debug.assert(@alignOf(ServerMessage.TestResults) == 4);
    std.debug.assert(@offsetOf(ServerMessage.TestResults, "index") == 0);
    std.debug.assert(@offsetOf(ServerMessage.TestResults, "flags") == 4);
    std.debug.assert(@bitSizeOf(TestResultFlags) == 64);
    std.debug.assert(@bitOffsetOf(TestResultFlags, "status") == 0);
    std.debug.assert(@bitOffsetOf(TestResultFlags, "fuzz") == 2);
    std.debug.assert(@bitOffsetOf(TestResultFlags, "log_err_count") == 3);
    std.debug.assert(@bitOffsetOf(TestResultFlags, "leak_count") == 33);
}

/// Whether this test target can re-execute its current test image and speak the
/// Zig test-server protocol over child pipes.
pub const supported = builtin.is_test and
    builtin.link_libc and
    std.process.can_spawn and
    builtin.os.tag != .emscripten and
    @hasDecl(builtin, "test_functions") and
    @hasDecl(std.zig, "Client") and
    @hasDecl(std.zig, "Server") and
    testServerProtocolSupported(builtin.fuzz, builtin.zig_backend);

/// Bounds and process context for one exact fresh-image test invocation.
pub const Options = struct {
    timeout: Io.Duration = .fromSeconds(120),
    cwd: Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    max_frame_bytes: usize = 64 * 1024,
    max_protocol_bytes: usize = 256 * 1024,
    max_stderr_bytes: usize = 1024 * 1024,
};

pub const TestStatus = enum {
    pass,
    fail,
    skip,
};

/// The complete Zig test-server result. Leak and logged-error counts remain
/// observable independently of the ordinary pass/fail/skip status.
pub const Completion = struct {
    index: u32,
    status: TestStatus,
    leak_count: LeakCount,
    log_err_count: LogErrorCount,
};

pub const LimitViolation = struct {
    limit: usize,
    observed: usize,
};

pub const BodySizeMismatch = struct {
    tag: u32,
    expected: u32,
    actual: u32,
};

pub const TruncatedFrame = struct {
    expected: usize,
    actual: usize,
};

pub const ProtocolOrder = struct {
    expected: u32,
    actual: u32,
};

pub const IndexMismatch = struct {
    expected: u32,
    actual: u32,
};

pub const MalformedProtocol = union(enum) {
    body_size: BodySizeMismatch,
    truncated_frame: TruncatedFrame,
    zig_version,
};

/// A contained outcome that prevented acceptance of one complete test result.
pub const Abnormal = union(enum) {
    timeout,
    terminated: Child.Term,
    malformed_protocol: MalformedProtocol,
    unexpected_protocol_tag: u32,
    unexpected_protocol_order: ProtocolOrder,
    result_index_mismatch: IndexMismatch,
    malformed_status: u64,
    unexpected_fuzz,
    frame_too_large: LimitViolation,
    protocol_overflow: LimitViolation,
    stderr_overflow: LimitViolation,
    trailing_protocol: usize,
    unclean_exit: Child.Term,
};

pub const Outcome = union(enum) {
    completed: Completion,
    abnormal: Abnormal,
};

/// One contained invocation result. `stderr` is bounded by `Options` and owned
/// by the caller.
pub const Result = struct {
    outcome: Outcome,
    stderr: []u8,

    pub fn deinit(result: *Result, allocator: Allocator) void {
        allocator.free(result.stderr);
        result.* = undefined;
    }
};

pub const RunError = error{
    Unsupported,
    TestNotFound,
    DuplicateTestName,
    TestIndexOverflow,
    InvalidTimeout,
    InvalidLimits,
    RecursiveInvocation,
};

/// Construct the complete name Zig places in `builtin.test_functions` for a
/// quoted-name test declared directly in `container`. Declare the child as
/// `test "the same label"`; `test label_constant` is a distinct `decltest`
/// spelling and intentionally does not use this helper.
pub fn exactTestName(
    comptime container: type,
    comptime label: []const u8,
) []const u8 {
    return @typeName(container) ++ ".test." ++ label;
}

/// Skip a child-only test unless this process was launched for that exact test
/// by `runExact` and carries a valid per-spawn recursion token.
pub fn requireExactChild(full_test_name: []const u8) !void {
    if (comptime !supported) return error.SkipZigTest;

    var environment = try std.testing.environ.createMap(std.testing.allocator);
    defer environment.deinit();

    const selected_name = environment.get(child_test_name_key) orelse
        return error.SkipZigTest;
    if (!std.mem.eql(u8, selected_name, full_test_name))
        return error.SkipZigTest;

    const recursion_token = environment.get(child_recursion_token_key) orelse
        return error.SkipZigTest;
    if (!validRecursionToken(recursion_token))
        return error.SkipZigTest;

    // Self-limit before running the selected test body. A test that closes its
    // streams and then hangs is invisible to the parent's read deadlines, so
    // the child carries its own bound and dies by `SIG.ALRM`.
    const alarm_seconds = environment.get(child_alarm_seconds_key) orelse
        return error.SkipZigTest;
    _ = std.c.alarm(std.fmt.parseInt(c_uint, alarm_seconds, 10) catch
        return error.SkipZigTest);
}

/// Re-execute the already-built current test executable, select one exact test
/// by its checked local `builtin.test_functions` index, and contain the entire
/// test function under one absolute `.awake` deadline and bounded output.
///
/// The Zig test server shares stdout with the selected test. This protocol is a
/// containment mechanism for trusted, non-Byzantine repository tests; it is not
/// an authentication boundary against selected test code that deliberately
/// tampers with the server transport.
pub fn runExact(
    allocator: Allocator,
    full_test_name: []const u8,
    options: Options,
) !Result {
    if (comptime !supported) return error.Unsupported;
    try validateOptions(options);

    const selected_index = try resolveExactIndex(
        builtin.test_functions,
        full_test_name,
    );
    const io = std.testing.io;
    const deadline = try deadlineFromTimeout(
        Io.Clock.Timestamp.now(io, .awake),
        options.timeout,
    );

    var environment = if (options.environ_map) |provided_environment|
        try provided_environment.clone(allocator)
    else
        try std.testing.environ.createMap(allocator);
    defer environment.deinit();

    if (environment.get(child_test_name_key) != null) {
        if (environment.get(child_recursion_token_key)) |recursion_token| {
            if (validRecursionToken(recursion_token))
                return error.RecursiveInvocation;
        }
    }

    _ = environment.swapRemove(child_test_name_key);
    _ = environment.swapRemove(child_recursion_token_key);
    try environment.put(child_test_name_key, full_test_name);

    var token_entropy: [recursion_token_bytes]u8 = undefined;
    try io.randomSecure(&token_entropy);
    const recursion_token = std.fmt.bytesToHex(token_entropy, .lower);
    try environment.put(child_recursion_token_key, &recursion_token);

    var alarm_seconds_buffer: [32]u8 = undefined;
    try environment.put(child_alarm_seconds_key, std.fmt.bufPrint(
        &alarm_seconds_buffer,
        "{d}",
        .{childAlarmSeconds(options.timeout)},
    ) catch unreachable);

    const executable_path = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(executable_path);

    var runner: Runner = undefined;
    runner.init(
        allocator,
        io,
        try std.process.spawn(io, .{
            .argv = &.{ executable_path, "--listen=-" },
            .cwd = options.cwd,
            .environ_map = &environment,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }),
        deadline,
        options,
    );
    defer runner.deinit();

    return runner.run(selected_index);
}

fn resolveExactIndex(test_functions: anytype, full_test_name: []const u8) RunError!u32 {
    var selected_index: ?usize = null;
    for (test_functions, 0..) |test_function, index| {
        if (!std.mem.eql(u8, test_function.name, full_test_name)) continue;
        if (selected_index != null) return error.DuplicateTestName;
        selected_index = index;
    }

    return std.math.cast(u32, selected_index orelse return error.TestNotFound) orelse
        error.TestIndexOverflow;
}

fn validRecursionToken(token: []const u8) bool {
    if (token.len != recursion_token_hex_bytes) return false;
    for (token) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn validateOptions(options: Options) RunError!void {
    if (options.timeout.nanoseconds < 0) return error.InvalidTimeout;
    if (options.max_frame_bytes > options.max_protocol_bytes)
        return error.InvalidLimits;
}

/// Whole seconds for the child's own alarm, clamped to the `alarm` domain.
///
/// `alarm(0)` cancels rather than fires immediately, so a sub-second timeout
/// still rounds up to one second and remains bounded.
fn childAlarmSeconds(timeout: Io.Duration) c_uint {
    const bounded_seconds = @max(
        @divFloor(timeout.nanoseconds, std.time.ns_per_s),
        1,
    );
    const Seconds = @TypeOf(bounded_seconds);
    const granted = std.math.add(
        Seconds,
        bounded_seconds,
        child_alarm_grace_seconds,
    ) catch std.math.maxInt(Seconds);
    return std.math.cast(c_uint, granted) orelse std.math.maxInt(c_uint);
}

fn deadlineFromTimeout(
    started_at: Io.Clock.Timestamp,
    timeout: Io.Duration,
) RunError!Io.Clock.Timestamp {
    if (timeout.nanoseconds < 0) return error.InvalidTimeout;
    const deadline_nanoseconds = std.math.add(
        i96,
        started_at.raw.nanoseconds,
        timeout.nanoseconds,
    ) catch return error.InvalidTimeout;
    return .{
        .raw = .{ .nanoseconds = deadline_nanoseconds },
        .clock = started_at.clock,
    };
}

fn testServerProtocolSupported(
    is_fuzz: bool,
    backend: @TypeOf(builtin.zig_backend),
) bool {
    if (is_fuzz) return false;
    return switch (backend) {
        .stage2_aarch64,
        .stage2_powerpc,
        .stage2_riscv64,
        => false,
        else => true,
    };
}

const WireHeader = struct {
    tag: u32,
    body_len: u32,
};

const AwaitBytes = union(enum) {
    ready,
    eof,
    abnormal: Abnormal,
};

const ReceiveFrame = union(enum) {
    body: []const u8,
    eof,
    abnormal: Abnormal,
};

const ReapResult = union(enum) {
    term: Child.Term,
    timeout,
};

const Runner = struct {
    allocator: Allocator,
    io: Io,
    child: Child,
    deadline: Io.Clock.Timestamp,
    options: Options,
    multi_reader_buffer: MultiReader.Buffer(2),
    multi_reader: MultiReader,
    multi_reader_live: bool,
    stderr_capture: std.ArrayList(u8),
    protocol_consumed: usize,

    fn init(
        runner: *Runner,
        allocator: Allocator,
        io: Io,
        child: Child,
        deadline: Io.Clock.Timestamp,
        options: Options,
    ) void {
        runner.* = .{
            .allocator = allocator,
            .io = io,
            .child = child,
            .deadline = deadline,
            .options = options,
            .multi_reader_buffer = undefined,
            .multi_reader = undefined,
            .multi_reader_live = false,
            .stderr_capture = .empty,
            .protocol_consumed = 0,
        };

        runner.multi_reader.init(
            allocator,
            io,
            runner.multi_reader_buffer.toStreams(),
            &.{ runner.child.stdout.?, runner.child.stderr.? },
        );
        runner.multi_reader_live = true;
    }

    fn deinit(runner: *Runner) void {
        runner.cancelReads();
        if (runner.child.id != null) runner.child.kill(runner.io);
        runner.stderr_capture.deinit(runner.allocator);
    }

    fn run(runner: *Runner, selected_index: u32) !Result {
        const version_frame = try runner.receiveExpectedFrame(
            @intFromEnum(ServerMessage.Tag.zig_version),
            @intCast(builtin.zig_version_string.len),
        );
        const version_body = switch (version_frame) {
            .body => |body| body,
            .eof => return runner.finishPrematureTermination(),
            .abnormal => |abnormal| return runner.killAndFinish(abnormal),
        };
        if (!std.mem.eql(u8, version_body, builtin.zig_version_string)) {
            return runner.killAndFinish(.{
                .malformed_protocol = .zig_version,
            });
        }
        runner.consumeProtocol(version_body.len);

        var index_body: [@sizeOf(u32)]u8 = undefined;
        std.mem.writeInt(u32, &index_body, selected_index, .little);
        if (runner.deadlineExpired())
            return runner.killAndFinish(.timeout);
        try sendClientMessage(
            runner.io,
            runner.child.stdin.?,
            .run_test,
            &index_body,
        );
        if (runner.deadlineExpired())
            return runner.killAndFinish(.timeout);

        const started_frame = try runner.receiveExpectedFrame(
            @intFromEnum(ServerMessage.Tag.test_started),
            0,
        );
        switch (started_frame) {
            .body => |body| runner.consumeProtocol(body.len),
            .eof => return runner.finishPrematureTermination(),
            .abnormal => |abnormal| return runner.killAndFinish(abnormal),
        }

        const results_frame = try runner.receiveExpectedFrame(
            @intFromEnum(ServerMessage.Tag.test_results),
            test_results_body_bytes,
        );
        const results_body = switch (results_frame) {
            .body => |body| body,
            .eof => return runner.finishPrematureTermination(),
            .abnormal => |abnormal| return runner.killAndFinish(abnormal),
        };
        const completion = decodeCompletion(results_body, selected_index) catch |err| {
            return runner.killAndFinish(switch (err) {
                error.ResultIndexMismatch => .{
                    .result_index_mismatch = .{
                        .expected = selected_index,
                        .actual = std.mem.readInt(u32, results_body[0..4], .little),
                    },
                },
                error.MalformedStatus => .{
                    .malformed_status = std.mem.readInt(
                        u64,
                        results_body[4..12],
                        .little,
                    ),
                },
                error.UnexpectedFuzz => .unexpected_fuzz,
            });
        };
        runner.consumeProtocol(results_body.len);

        if (runner.deadlineExpired())
            return runner.killAndFinish(.timeout);
        try sendClientMessage(
            runner.io,
            runner.child.stdin.?,
            .exit,
            &.{},
        );
        if (runner.deadlineExpired())
            return runner.killAndFinish(.timeout);
        runner.child.stdin.?.close(runner.io);
        runner.child.stdin = null;

        return runner.finishCompleted(completion);
    }

    fn receiveExpectedFrame(
        runner: *Runner,
        expected_tag: u32,
        expected_body_len: u32,
    ) !ReceiveFrame {
        switch (try runner.ensureStdout(protocol_header_bytes)) {
            .ready => {},
            .eof => {
                const actual = runner.multi_reader.reader(0).bufferedLen();
                if (actual == 0) return .eof;
                return .{ .abnormal = .{
                    .malformed_protocol = .{ .truncated_frame = .{
                        .expected = protocol_header_bytes,
                        .actual = actual,
                    } },
                } };
            },
            .abnormal => |abnormal| return .{ .abnormal = abnormal },
        }

        const stdout = runner.multi_reader.reader(0);
        const header_bytes = stdout.buffered()[0..protocol_header_bytes];
        const header: WireHeader = .{
            .tag = std.mem.readInt(u32, header_bytes[0..4], .little),
            .body_len = std.mem.readInt(u32, header_bytes[4..8], .little),
        };
        runner.consumeProtocol(protocol_header_bytes);

        if (header.body_len > runner.options.max_frame_bytes) {
            return .{ .abnormal = .{
                .frame_too_large = .{
                    .limit = runner.options.max_frame_bytes,
                    .observed = header.body_len,
                },
            } };
        }
        const declared_total = saturatingAdd(
            runner.protocol_consumed,
            header.body_len,
        );
        if (declared_total > runner.options.max_protocol_bytes) {
            return .{ .abnormal = .{
                .protocol_overflow = .{
                    .limit = runner.options.max_protocol_bytes,
                    .observed = declared_total,
                },
            } };
        }
        if (header.tag != expected_tag) {
            if (knownServerTag(header.tag)) {
                return .{ .abnormal = .{
                    .unexpected_protocol_order = .{
                        .expected = expected_tag,
                        .actual = header.tag,
                    },
                } };
            }
            return .{ .abnormal = .{
                .unexpected_protocol_tag = header.tag,
            } };
        }
        if (header.body_len != expected_body_len) {
            return .{ .abnormal = .{
                .malformed_protocol = .{ .body_size = .{
                    .tag = header.tag,
                    .expected = expected_body_len,
                    .actual = header.body_len,
                } },
            } };
        }

        switch (try runner.ensureStdout(header.body_len)) {
            .ready => {},
            .eof => return .{ .abnormal = .{
                .malformed_protocol = .{ .truncated_frame = .{
                    .expected = header.body_len,
                    .actual = runner.multi_reader.reader(0).bufferedLen(),
                } },
            } },
            .abnormal => |abnormal| return .{ .abnormal = abnormal },
        }
        return .{ .body = stdout.buffered()[0..header.body_len] };
    }

    fn ensureStdout(runner: *Runner, needed: usize) !AwaitBytes {
        while (true) {
            if (try runner.checkBufferedLimits()) |abnormal|
                return .{ .abnormal = abnormal };
            if (runner.deadlineExpired()) return .{ .abnormal = .timeout };
            if (runner.multi_reader.reader(0).bufferedLen() >= needed)
                return .ready;

            runner.multi_reader.fill(
                @max(needed - runner.multi_reader.reader(0).bufferedLen(), 1),
                .{ .deadline = runner.deadline },
            ) catch |err| switch (err) {
                error.Timeout => return .{ .abnormal = .timeout },
                error.EndOfStream => {
                    if (try runner.checkBufferedLimits()) |abnormal|
                        return .{ .abnormal = abnormal };
                    if (runner.deadlineExpired())
                        return .{ .abnormal = .timeout };
                    if (runner.multi_reader.reader(0).bufferedLen() >= needed)
                        return .ready;
                    return .eof;
                },
                else => |other| return other,
            };

            if (try runner.checkBufferedLimits()) |abnormal|
                return .{ .abnormal = abnormal };
            if (runner.deadlineExpired()) return .{ .abnormal = .timeout };
        }
    }

    fn checkBufferedLimits(runner: *Runner) !?Abnormal {
        if (try runner.drainStderrOnly()) |abnormal| return abnormal;

        const protocol_observed = saturatingAdd(
            runner.protocol_consumed,
            runner.multi_reader.reader(0).bufferedLen(),
        );
        if (protocol_observed > runner.options.max_protocol_bytes) {
            return .{ .protocol_overflow = .{
                .limit = runner.options.max_protocol_bytes,
                .observed = protocol_observed,
            } };
        }
        return null;
    }

    fn consumeProtocol(runner: *Runner, count: usize) void {
        runner.multi_reader.reader(0).toss(count);
        runner.protocol_consumed += count;
    }

    fn finishPrematureTermination(runner: *Runner) !Result {
        runner.cancelReads();
        return switch (try runner.reapUntilDeadline()) {
            .term => |term| runner.finish(.{
                .abnormal = .{ .terminated = term },
            }),
            .timeout => runner.killAndFinish(.timeout),
        };
    }

    fn finishCompleted(
        runner: *Runner,
        completion: Completion,
    ) !Result {
        while (true) {
            if (try runner.drainStderrOnly()) |abnormal|
                return runner.killAndFinish(abnormal);
            if (runner.multi_reader.reader(0).bufferedLen() != 0) {
                return runner.killAndFinish(.{
                    .trailing_protocol = runner.multi_reader.reader(0).bufferedLen(),
                });
            }
            if (runner.deadlineExpired())
                return runner.killAndFinish(.timeout);

            runner.multi_reader.fill(1, .{ .deadline = runner.deadline }) catch |err| switch (err) {
                error.Timeout => return runner.killAndFinish(.timeout),
                error.EndOfStream => break,
                else => |other| return other,
            };

            if (try runner.drainStderrOnly()) |abnormal|
                return runner.killAndFinish(abnormal);
            if (runner.multi_reader.reader(0).bufferedLen() != 0) {
                return runner.killAndFinish(.{
                    .trailing_protocol = runner.multi_reader.reader(0).bufferedLen(),
                });
            }
            if (runner.deadlineExpired())
                return runner.killAndFinish(.timeout);
        }

        runner.cancelReads();
        return switch (try runner.reapUntilDeadline()) {
            .timeout => runner.killAndFinish(.timeout),
            .term => |term| switch (term) {
                .exited => |code| if (code == 0)
                    runner.finish(.{ .completed = completion })
                else
                    runner.finish(.{ .abnormal = .{ .unclean_exit = term } }),
                else => runner.finish(.{
                    .abnormal = .{ .unclean_exit = term },
                }),
            },
        };
    }

    /// Captures whatever stderr is currently buffered, bounded by the limit.
    ///
    /// Shared with `checkBufferedLimits`, which used to carry a byte-identical
    /// copy of this body. Keeping one copy means a correction to the truncation
    /// or overflow accounting cannot land on only one of the two paths.
    fn drainStderrOnly(runner: *Runner) !?Abnormal {
        const stderr = runner.multi_reader.reader(1);
        const stderr_bytes = stderr.buffered();
        if (stderr_bytes.len == 0) return null;

        const observed = saturatingAdd(
            runner.stderr_capture.items.len,
            stderr_bytes.len,
        );
        const remaining = runner.options.max_stderr_bytes -|
            @min(
                runner.stderr_capture.items.len,
                runner.options.max_stderr_bytes,
            );
        const copy_len = @min(remaining, stderr_bytes.len);
        try runner.stderr_capture.appendSlice(
            runner.allocator,
            stderr_bytes[0..copy_len],
        );
        stderr.toss(stderr_bytes.len);
        if (observed > runner.options.max_stderr_bytes) {
            return .{ .stderr_overflow = .{
                .limit = runner.options.max_stderr_bytes,
                .observed = observed,
            } };
        }
        return null;
    }

    /// Reaps the child, which is already bounded by its own alarm.
    ///
    /// Every read this runner performs is governed by the absolute deadline, so
    /// by the time reaping begins the child has closed its streams and exit is
    /// imminent. The one case a parent-side deadline cannot observe is a child
    /// that closed its streams and then hung; the alarm armed at spawn covers
    /// it, arriving as `SIG.ALRM` and classified here as a timeout.
    fn reapUntilDeadline(runner: *Runner) !ReapResult {
        const term = try runner.child.wait(runner.io);
        return switch (term) {
            .signal => |signal| if (signal == .ALRM)
                .timeout
            else
                .{ .term = term },
            else => .{ .term = term },
        };
    }

    fn deadlineExpired(runner: *const Runner) bool {
        return Io.Clock.Timestamp.now(runner.io, .awake).compare(
            .gte,
            runner.deadline,
        );
    }

    fn cancelReads(runner: *Runner) void {
        if (!runner.multi_reader_live) return;
        runner.multi_reader.deinit();
        runner.multi_reader_live = false;
    }

    fn killAndFinish(runner: *Runner, abnormal: Abnormal) !Result {
        runner.cancelReads();
        if (runner.child.id != null) runner.child.kill(runner.io);
        return runner.finish(.{ .abnormal = abnormal });
    }

    fn finish(runner: *Runner, outcome: Outcome) !Result {
        const stderr = try runner.stderr_capture.toOwnedSlice(runner.allocator);
        runner.stderr_capture = .empty;
        return .{
            .outcome = outcome,
            .stderr = stderr,
        };
    }
};

const DecodeCompletionError = error{
    ResultIndexMismatch,
    MalformedStatus,
    UnexpectedFuzz,
};

fn decodeCompletion(
    body: []const u8,
    expected_index: u32,
) DecodeCompletionError!Completion {
    std.debug.assert(body.len == test_results_body_bytes);
    const actual_index = std.mem.readInt(u32, body[0..4], .little);
    if (actual_index != expected_index) return error.ResultIndexMismatch;

    const raw_flags = std.mem.readInt(u64, body[4..12], .little);
    const raw_status: u2 = @truncate(raw_flags);
    if (raw_status == 3) return error.MalformedStatus;
    if ((raw_flags & (@as(u64, 1) << 2)) != 0)
        return error.UnexpectedFuzz;

    return .{
        .index = actual_index,
        .status = switch (raw_status) {
            0 => .pass,
            1 => .fail,
            2 => .skip,
            3 => unreachable,
        },
        .log_err_count = @truncate(raw_flags >> 3),
        .leak_count = @truncate(raw_flags >> 33),
    };
}

fn knownServerTag(raw_tag: u32) bool {
    return switch (@as(ServerMessage.Tag, @enumFromInt(raw_tag))) {
        .zig_version,
        .error_bundle,
        .emit_digest,
        .test_metadata,
        .test_results,
        .test_started,
        .file_system_inputs,
        .coverage_id,
        .fuzz_start_addr,
        .fuzz_test_change,
        .broadcast_fuzz_input,
        .time_report,
        => true,
        else => false,
    };
}

fn sendClientMessage(
    io: Io,
    file: Io.File,
    tag: ClientMessage.Tag,
    body: []const u8,
) !void {
    try sendWireMessage(io, file, @intFromEnum(tag), body);
}

fn sendWireMessage(
    io: Io,
    file: Io.File,
    raw_tag: u32,
    body: []const u8,
) !void {
    try sendWireHeader(io, file, raw_tag, @intCast(body.len));
    if (body.len != 0) try file.writeStreamingAll(io, body);
}

fn sendWireHeader(
    io: Io,
    file: Io.File,
    raw_tag: u32,
    body_len: u32,
) !void {
    var header: [protocol_header_bytes]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], raw_tag, .little);
    std.mem.writeInt(u32, header[4..8], body_len, .little);
    try file.writeStreamingAll(io, &header);
}

fn saturatingAdd(lhs: usize, rhs: usize) usize {
    return std.math.add(usize, lhs, rhs) catch std.math.maxInt(usize);
}

/// Run one exact test in a fresh image and require an ordinary pass with no
/// leaks or logged errors. On rejection, print the bounded child stderr and the
/// complete typed outcome so callers retain the containment diagnostic.
pub fn expectCompletedPass(
    allocator: Allocator,
    full_test_name: []const u8,
    options: Options,
) !void {
    if (comptime !supported) return error.SkipZigTest;

    var result = try runExact(allocator, full_test_name, options);
    defer result.deinit(allocator);

    const completion = switch (result.outcome) {
        .completed => |completion| completion,
        .abnormal => |abnormal| {
            std.debug.print(
                "exact child {s} ended abnormally: {any}\n{s}",
                .{ full_test_name, abnormal, result.stderr },
            );
            return error.UnexpectedChildOutcome;
        },
    };
    if (completion.status != .pass or
        completion.leak_count != 0 or
        completion.log_err_count != 0)
    {
        std.debug.print(
            "exact child {s} completed with status={s}, leaks={}, " ++
                "logged_errors={}\n{s}",
            .{
                full_test_name,
                @tagName(completion.status),
                completion.leak_count,
                completion.log_err_count,
                result.stderr,
            },
        );
        return error.UnexpectedChildCompletion;
    }
}

const fresh_image_child_label =
    "P0-07 task 474 child process runner fresh-image child";
const fresh_image_child_name = exactTestName(
    @This(),
    fresh_image_child_label,
);
var fresh_image_probe_state: u8 = 0;

test "P0-07 task 474 child process runner fresh-image child" {
    try requireExactChild(fresh_image_child_name);
    try std.testing.expectEqual(@as(u8, 0), fresh_image_probe_state);
}

test "P0-07 task 474 child process runner reexecutes a fresh test image" {
    if (comptime !supported) return error.SkipZigTest;

    fresh_image_probe_state = 1;
    defer fresh_image_probe_state = 0;

    try expectCompletedPass(
        std.testing.allocator,
        fresh_image_child_name,
        .{},
    );
}

test "P0-07 task 474 exact test selector requires one complete byte-equal name" {
    const TestEntry = struct { name: []const u8 };
    const unique_entries = [_]TestEntry{
        .{ .name = "src.nested.test.alpha" },
        .{ .name = "src.nested.test.alpha beta.γ" },
        .{ .name = "src.nested.test.alpha beta.γ_0" },
        .{ .name = "src.nested.test_0" },
    };

    try std.testing.expectEqual(
        @as(u32, 0),
        try resolveExactIndex(&unique_entries, "src.nested.test.alpha"),
    );
    try std.testing.expectEqual(
        @as(u32, 1),
        try resolveExactIndex(&unique_entries, "src.nested.test.alpha beta.γ"),
    );
    try std.testing.expectEqual(
        @as(u32, 2),
        try resolveExactIndex(&unique_entries, "src.nested.test.alpha beta.γ_0"),
    );
    try std.testing.expectEqual(
        @as(u32, 3),
        try resolveExactIndex(&unique_entries, "src.nested.test_0"),
    );

    const substring_or_fallback_names = [_][]const u8{
        "src.nested",
        "nested.test.alpha",
        "src.nested.test",
        "src.nested.test.alpha beta",
        "alpha beta.γ",
        "src.nested.test.alpha beta.γ_1",
    };
    for (&substring_or_fallback_names) |substring_or_fallback_name| {
        try std.testing.expectError(
            error.TestNotFound,
            resolveExactIndex(
                &unique_entries,
                substring_or_fallback_name,
            ),
        );
    }

    const ambiguous_entries = [_]TestEntry{
        .{ .name = "src.nested.test.duplicate" },
        .{ .name = "src.nested.test.other" },
        .{ .name = "src.nested.test.duplicate" },
    };
    try std.testing.expectError(
        error.DuplicateTestName,
        resolveExactIndex(
            &ambiguous_entries,
            "src.nested.test.duplicate",
        ),
    );
}

test "P0-07 task 474 child guard requires exact marker and recursion token" {
    try std.testing.expectError(
        error.SkipZigTest,
        requireExactChild(exactTestName(
            @This(),
            "P0-07 task 474 unreachable child name",
        )),
    );
}

const ordinary_failure_child_label =
    "P0-07 task 474 child process runner ordinary failure child";
const ordinary_failure_child_name = exactTestName(
    @This(),
    ordinary_failure_child_label,
);

const ordinary_skip_child_label =
    "P0-07 task 474 child process runner ordinary skip child";
const ordinary_skip_child_name = exactTestName(
    @This(),
    ordinary_skip_child_label,
);

const logged_error_child_label =
    "P0-07 task 474 child process runner logged error child";
const logged_error_child_name = exactTestName(
    @This(),
    logged_error_child_label,
);

const leak_child_label =
    "P0-07 task 474 child process runner leak child";
const leak_child_name = exactTestName(
    @This(),
    leak_child_label,
);

const crash_child_label =
    "P0-07 task 474 child process runner crash child";
const crash_child_name = exactTestName(
    @This(),
    crash_child_label,
);

const timeout_child_label =
    "P0-07 task 474 child process runner timeout child";
const timeout_child_name = exactTestName(
    @This(),
    timeout_child_label,
);

const truncated_protocol_child_label =
    "P0-07 task 474 child process runner truncated protocol child";
const truncated_protocol_child_name = exactTestName(
    @This(),
    truncated_protocol_child_label,
);

const malformed_status_child_label =
    "P0-07 task 474 child process runner malformed status child";
const malformed_status_child_name = exactTestName(
    @This(),
    malformed_status_child_label,
);
const malformed_status_raw_flags =
    (@as(u64, 0x1abc_def0) << 33) |
    (@as(u64, 0x1555_5555) << 3) |
    3;

const unexpected_fuzz_child_label =
    "P0-07 task 474 child process runner unexpected fuzz child";
const unexpected_fuzz_child_name = exactTestName(
    @This(),
    unexpected_fuzz_child_label,
);

const mismatched_index_child_label =
    "P0-07 task 474 child process runner mismatched index child";
const mismatched_index_child_name = exactTestName(
    @This(),
    mismatched_index_child_label,
);

const unexpected_tag_child_label =
    "P0-07 task 474 child process runner unexpected tag child";
const unexpected_tag_child_name = exactTestName(
    @This(),
    unexpected_tag_child_label,
);

const unexpected_order_child_label =
    "P0-07 task 474 child process runner unexpected order child";
const unexpected_order_child_name = exactTestName(
    @This(),
    unexpected_order_child_label,
);

const oversized_frame_child_label =
    "P0-07 task 474 child process runner oversized frame child";
const oversized_frame_child_name = exactTestName(
    @This(),
    oversized_frame_child_label,
);

const cumulative_protocol_child_label =
    "P0-07 task 474 child process runner cumulative protocol child";
const cumulative_protocol_child_name = exactTestName(
    @This(),
    cumulative_protocol_child_label,
);

const stderr_overflow_child_label =
    "P0-07 task 474 child process runner stderr overflow child";
const stderr_overflow_child_name = exactTestName(
    @This(),
    stderr_overflow_child_label,
);

const malformed_body_size_child_label =
    "P0-07 task 474 child process runner malformed body size child";
const malformed_body_size_child_name = exactTestName(
    @This(),
    malformed_body_size_child_label,
);

const trailing_protocol_child_label =
    "P0-07 task 474 child process runner trailing protocol child";
const trailing_protocol_child_name = exactTestName(
    @This(),
    trailing_protocol_child_label,
);

const unclean_exit_child_label =
    "P0-07 task 474 child process runner unclean exit child";
const unclean_exit_child_name = exactTestName(
    @This(),
    unclean_exit_child_label,
);

const configured_context_child_label =
    "P0-07 task 474 child process runner configured context child";
const configured_context_child_name = exactTestName(
    @This(),
    configured_context_child_label,
);

const recursive_invocation_child_label =
    "P0-07 task 474 child process runner recursive invocation child";
const recursive_invocation_child_name = exactTestName(
    @This(),
    recursive_invocation_child_label,
);

const caller_environment_key = "ZAP_TEST_CHILD_CALLER_ENVIRONMENT";
const expected_cwd_key = "ZAP_TEST_CHILD_EXPECTED_CWD";
const caller_environment_value = "caller environment preserved";
const stale_child_name = "stale child marker";
const stale_recursion_token = "stale recursion token";

test "P0-07 task 474 child process runner ordinary failure child" {
    try requireExactChild(ordinary_failure_child_name);
    return error.IntentionalContainedTestFailure;
}

test "P0-07 task 474 child process runner ordinary skip child" {
    try requireExactChild(ordinary_skip_child_name);
    return error.SkipZigTest;
}

test "P0-07 task 474 child process runner logged error child" {
    try requireExactChild(logged_error_child_name);
    std.log.err("intentional contained log marker", .{});
}

test "P0-07 task 474 child process runner leak child" {
    try requireExactChild(leak_child_name);
    const leaked_byte = try std.testing.allocator.create(u8);
    leaked_byte.* = 0x5a;
}

test "P0-07 task 474 child process runner crash child" {
    try requireExactChild(crash_child_name);
    @panic("intentional contained child crash");
}

test "P0-07 task 474 child process runner timeout child" {
    try requireExactChild(timeout_child_name);
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner truncated protocol child" {
    try requireExactChild(truncated_protocol_child_name);
    try Io.File.stdout().writeStreamingAll(std.testing.io, &.{ 0, 0, 0, 0 });
    std.process.exit(0);
}

fn emitForgedTestResults(actual_index: u32, raw_flags: u64) !void {
    var body: [test_results_body_bytes]u8 = undefined;
    std.mem.writeInt(u32, body[0..4], actual_index, .little);
    std.mem.writeInt(u64, body[4..12], raw_flags, .little);
    try sendWireMessage(
        std.testing.io,
        Io.File.stdout(),
        @intFromEnum(ServerMessage.Tag.test_results),
        &body,
    );
}

test "P0-07 task 474 child process runner malformed status child" {
    try requireExactChild(malformed_status_child_name);
    const selected_index = try resolveExactIndex(
        builtin.test_functions,
        malformed_status_child_name,
    );
    try emitForgedTestResults(selected_index, malformed_status_raw_flags);
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner unexpected fuzz child" {
    try requireExactChild(unexpected_fuzz_child_name);
    const selected_index = try resolveExactIndex(
        builtin.test_functions,
        unexpected_fuzz_child_name,
    );
    try emitForgedTestResults(selected_index, @as(u64, 1) << 2);
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner mismatched index child" {
    try requireExactChild(mismatched_index_child_name);
    const selected_index = try resolveExactIndex(
        builtin.test_functions,
        mismatched_index_child_name,
    );
    try emitForgedTestResults(selected_index + 1, 0);
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner unexpected tag child" {
    try requireExactChild(unexpected_tag_child_name);
    try sendWireMessage(
        std.testing.io,
        Io.File.stdout(),
        0xffff_fffe,
        &.{},
    );
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner unexpected order child" {
    try requireExactChild(unexpected_order_child_name);
    try sendWireMessage(
        std.testing.io,
        Io.File.stdout(),
        @intFromEnum(ServerMessage.Tag.test_started),
        &.{},
    );
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner oversized frame child" {
    try requireExactChild(oversized_frame_child_name);
    try sendWireHeader(
        std.testing.io,
        Io.File.stdout(),
        @intFromEnum(ServerMessage.Tag.test_results),
        4096,
    );
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner cumulative protocol child" {
    try requireExactChild(cumulative_protocol_child_name);
    try sendWireHeader(
        std.testing.io,
        Io.File.stdout(),
        @intFromEnum(ServerMessage.Tag.test_results),
        96,
    );
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner stderr overflow child" {
    try requireExactChild(stderr_overflow_child_name);
    const stderr_bytes: [256]u8 = @splat('E');
    try Io.File.stderr().writeStreamingAll(std.testing.io, &stderr_bytes);
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner malformed body size child" {
    try requireExactChild(malformed_body_size_child_name);
    try sendWireMessage(
        std.testing.io,
        Io.File.stdout(),
        @intFromEnum(ServerMessage.Tag.test_results),
        &.{},
    );
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner trailing protocol child" {
    try requireExactChild(trailing_protocol_child_name);
    const selected_index = try resolveExactIndex(
        builtin.test_functions,
        trailing_protocol_child_name,
    );
    try emitForgedTestResults(selected_index, 0);
    try Io.File.stdout().writeStreamingAll(std.testing.io, "trailing");
    while (true) std.atomic.spinLoopHint();
}

test "P0-07 task 474 child process runner unclean exit child" {
    try requireExactChild(unclean_exit_child_name);
    const selected_index = try resolveExactIndex(
        builtin.test_functions,
        unclean_exit_child_name,
    );
    try emitForgedTestResults(selected_index, 0);

    var exit_header: [protocol_header_bytes]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(std.testing.io, &.{});
    try stdin_reader.interface.readSliceAll(&exit_header);
    try std.testing.expectEqual(
        @intFromEnum(ClientMessage.Tag.exit),
        std.mem.readInt(u32, exit_header[0..4], .little),
    );
    try std.testing.expectEqual(
        @as(u32, 0),
        std.mem.readInt(u32, exit_header[4..8], .little),
    );
    std.process.exit(7);
}

test "P0-07 task 474 child process runner configured context child" {
    try requireExactChild(configured_context_child_name);

    var environment = try std.testing.environ.createMap(std.testing.allocator);
    defer environment.deinit();
    try std.testing.expectEqualStrings(
        caller_environment_value,
        environment.get(caller_environment_key) orelse
            return error.MissingCallerEnvironment,
    );
    const recursion_token = environment.get(child_recursion_token_key) orelse
        return error.MissingRecursionToken;
    try std.testing.expect(validRecursionToken(recursion_token));
    try std.testing.expect(!std.mem.eql(
        u8,
        recursion_token,
        stale_recursion_token,
    ));

    const expected_cwd = environment.get(expected_cwd_key) orelse
        return error.MissingExpectedCwd;
    const actual_cwd = try std.process.currentPathAlloc(
        std.testing.io,
        std.testing.allocator,
    );
    defer std.testing.allocator.free(actual_cwd);
    try std.testing.expectEqualStrings(expected_cwd, actual_cwd);
}

test "P0-07 task 474 child process runner recursive invocation child" {
    try requireExactChild(recursive_invocation_child_name);
    try std.testing.expectError(
        error.RecursiveInvocation,
        runExact(
            std.testing.allocator,
            fresh_image_child_name,
            .{ .timeout = .fromSeconds(10) },
        ),
    );
}

test "P0-07 task 474 child process runner preserves result distinctions" {
    if (comptime !supported) return error.SkipZigTest;

    const ExpectedCompletion = struct {
        name: []const u8,
        status: TestStatus,
        leak_count: u31,
        log_err_count: u30,
    };
    const expected_completions = [_]ExpectedCompletion{
        .{
            .name = ordinary_failure_child_name,
            .status = .fail,
            .leak_count = 0,
            .log_err_count = 0,
        },
        .{
            .name = ordinary_skip_child_name,
            .status = .skip,
            .leak_count = 0,
            .log_err_count = 0,
        },
        .{
            .name = logged_error_child_name,
            .status = .pass,
            .leak_count = 0,
            .log_err_count = 1,
        },
        .{
            .name = leak_child_name,
            .status = .pass,
            .leak_count = 1,
            // DebugAllocator reports each leak through the test runner's
            // error logger as well as its independent leak counter.
            .log_err_count = 1,
        },
    };

    for (&expected_completions) |expected| {
        var result = try runExact(
            std.testing.allocator,
            expected.name,
            .{},
        );
        defer result.deinit(std.testing.allocator);

        const completion = switch (result.outcome) {
            .completed => |completion| completion,
            .abnormal => return error.UnexpectedAbnormalChild,
        };
        try std.testing.expectEqual(expected.status, completion.status);
        try std.testing.expectEqual(expected.leak_count, completion.leak_count);
        try std.testing.expectEqual(
            expected.log_err_count,
            completion.log_err_count,
        );
    }
}

test "P0-07 task 474 child process runner preserves natural termination" {
    if (comptime !supported) return error.SkipZigTest;

    var result = try runExact(
        std.testing.allocator,
        crash_child_name,
        .{ .timeout = .fromSeconds(10) },
    );
    defer result.deinit(std.testing.allocator);

    const term = switch (result.outcome) {
        .abnormal => |abnormal| switch (abnormal) {
            .terminated => |term| term,
            else => return error.UnexpectedContainedOutcome,
        },
        .completed => return error.UnexpectedContainedCompletion,
    };
    switch (term) {
        .exited => |code| try std.testing.expect(code != 0),
        .signal, .stopped, .unknown => {},
    }
    try std.testing.expect(
        std.mem.indexOf(u8, result.stderr, "intentional contained child crash") != null,
    );
}

test "P0-07 task 474 child process runner enforces one absolute timeout" {
    if (comptime !supported) return error.SkipZigTest;

    var result = try runExact(
        std.testing.allocator,
        timeout_child_name,
        .{ .timeout = .fromMilliseconds(250) },
    );
    defer result.deinit(std.testing.allocator);

    switch (result.outcome) {
        .abnormal => |abnormal| switch (abnormal) {
            .timeout => {},
            else => return error.UnexpectedContainedOutcome,
        },
        .completed => return error.UnexpectedContainedCompletion,
    }
}

test "P0-07 task 474 child process runner rejects a truncated frame" {
    if (comptime !supported) return error.SkipZigTest;

    var result = try runExact(
        std.testing.allocator,
        truncated_protocol_child_name,
        .{ .timeout = .fromSeconds(10) },
    );
    defer result.deinit(std.testing.allocator);

    switch (result.outcome) {
        .abnormal => |abnormal| switch (abnormal) {
            .malformed_protocol => {},
            else => return error.UnexpectedContainedOutcome,
        },
        .completed => return error.UnexpectedContainedCompletion,
    }
}

test "P0-07 task 474 every child fixture has one exact quoted test name" {
    const child_names = [_][]const u8{
        fresh_image_child_name,
        ordinary_failure_child_name,
        ordinary_skip_child_name,
        logged_error_child_name,
        leak_child_name,
        crash_child_name,
        timeout_child_name,
        truncated_protocol_child_name,
        malformed_status_child_name,
        unexpected_fuzz_child_name,
        mismatched_index_child_name,
        unexpected_tag_child_name,
        unexpected_order_child_name,
        oversized_frame_child_name,
        cumulative_protocol_child_name,
        stderr_overflow_child_name,
        malformed_body_size_child_name,
        trailing_protocol_child_name,
        unclean_exit_child_name,
        configured_context_child_name,
        recursive_invocation_child_name,
    };
    for (&child_names) |child_name| {
        _ = try resolveExactIndex(builtin.test_functions, child_name);
    }
}

test "P0-07 task 474 child process runner rejects forged protocol outcomes" {
    if (comptime !supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const timeout = Io.Duration.fromSeconds(10);

    {
        var result = try runExact(
            allocator,
            malformed_status_child_name,
            .{ .timeout = timeout },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .malformed_status => |raw_flags| try std.testing.expectEqual(
                    malformed_status_raw_flags,
                    raw_flags,
                ),
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            unexpected_fuzz_child_name,
            .{ .timeout = timeout },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .unexpected_fuzz => {},
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        const expected_index = try resolveExactIndex(
            builtin.test_functions,
            mismatched_index_child_name,
        );
        var result = try runExact(
            allocator,
            mismatched_index_child_name,
            .{ .timeout = timeout },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .result_index_mismatch => |mismatch| {
                    try std.testing.expectEqual(expected_index, mismatch.expected);
                    try std.testing.expectEqual(expected_index + 1, mismatch.actual);
                },
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            unexpected_tag_child_name,
            .{ .timeout = timeout },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .unexpected_protocol_tag => |raw_tag| try std.testing.expectEqual(
                    @as(u32, 0xffff_fffe),
                    raw_tag,
                ),
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            unexpected_order_child_name,
            .{ .timeout = timeout },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .unexpected_protocol_order => |order| {
                    try std.testing.expectEqual(
                        @intFromEnum(ServerMessage.Tag.test_results),
                        order.expected,
                    );
                    try std.testing.expectEqual(
                        @intFromEnum(ServerMessage.Tag.test_started),
                        order.actual,
                    );
                },
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            malformed_body_size_child_name,
            .{ .timeout = timeout },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .malformed_protocol => |malformed| switch (malformed) {
                    .body_size => |mismatch| {
                        try std.testing.expectEqual(
                            @intFromEnum(ServerMessage.Tag.test_results),
                            mismatch.tag,
                        );
                        try std.testing.expectEqual(
                            @as(u32, test_results_body_bytes),
                            mismatch.expected,
                        );
                        try std.testing.expectEqual(@as(u32, 0), mismatch.actual);
                    },
                    else => return error.UnexpectedMalformedProtocol,
                },
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            oversized_frame_child_name,
            .{
                .timeout = timeout,
                .max_frame_bytes = 1024,
            },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .frame_too_large => |violation| {
                    try std.testing.expectEqual(@as(usize, 1024), violation.limit);
                    try std.testing.expectEqual(@as(usize, 4096), violation.observed);
                },
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            cumulative_protocol_child_name,
            .{
                .timeout = timeout,
                .max_frame_bytes = 96,
                .max_protocol_bytes = 110,
            },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .protocol_overflow => |violation| {
                    try std.testing.expectEqual(@as(usize, 110), violation.limit);
                    try std.testing.expect(violation.observed > violation.limit);
                },
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            stderr_overflow_child_name,
            .{
                .timeout = timeout,
                .max_stderr_bytes = 64,
            },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .stderr_overflow => |violation| {
                    try std.testing.expectEqual(@as(usize, 64), violation.limit);
                    try std.testing.expect(violation.observed > violation.limit);
                },
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
        try std.testing.expectEqual(@as(usize, 64), result.stderr.len);
        try std.testing.expectEqualSlices(
            u8,
            &@as([64]u8, @splat('E')),
            result.stderr,
        );
    }
}

test "P0-07 task 474 child process runner rejects trailing protocol and unclean exit" {
    if (comptime !supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    {
        var result = try runExact(
            allocator,
            trailing_protocol_child_name,
            .{ .timeout = .fromSeconds(10) },
        );
        defer result.deinit(allocator);
        switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .trailing_protocol => |byte_count| try std.testing.expect(byte_count != 0),
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        }
    }

    {
        var result = try runExact(
            allocator,
            unclean_exit_child_name,
            .{ .timeout = .fromSeconds(10) },
        );
        defer result.deinit(allocator);
        const term = switch (result.outcome) {
            .abnormal => |abnormal| switch (abnormal) {
                .unclean_exit => |term| term,
                else => return error.UnexpectedContainedOutcome,
            },
            .completed => return error.UnexpectedContainedCompletion,
        };
        switch (term) {
            .exited => |code| try std.testing.expectEqual(@as(u8, 7), code),
            else => return error.UnexpectedChildTermination,
        }
    }
}

test "P0-07 task 474 child process runner clones configured cwd and environment" {
    if (comptime !supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var temporary_directory = std.testing.tmpDir(.{});
    defer temporary_directory.cleanup();
    const cwd_path = try temporary_directory.dir.realPathFileAlloc(
        std.testing.io,
        ".",
        allocator,
    );
    defer allocator.free(cwd_path);

    var supplied_environment = try std.testing.environ.createMap(allocator);
    defer supplied_environment.deinit();
    try supplied_environment.put(caller_environment_key, caller_environment_value);
    try supplied_environment.put(expected_cwd_key, cwd_path);
    try supplied_environment.put(child_test_name_key, stale_child_name);
    try supplied_environment.put(child_recursion_token_key, stale_recursion_token);

    try expectCompletedPass(
        allocator,
        configured_context_child_name,
        .{
            .timeout = .fromSeconds(10),
            .cwd = .{ .path = cwd_path },
            .environ_map = &supplied_environment,
        },
    );

    try std.testing.expectEqualStrings(
        caller_environment_value,
        supplied_environment.get(caller_environment_key).?,
    );
    try std.testing.expectEqualStrings(
        cwd_path,
        supplied_environment.get(expected_cwd_key).?,
    );
    try std.testing.expectEqualStrings(
        stale_child_name,
        supplied_environment.get(child_test_name_key).?,
    );
    try std.testing.expectEqualStrings(
        stale_recursion_token,
        supplied_environment.get(child_recursion_token_key).?,
    );
}

test "P0-07 task 474 child process runner rejects recursive containment" {
    if (comptime !supported) return error.SkipZigTest;

    try expectCompletedPass(
        std.testing.allocator,
        recursive_invocation_child_name,
        .{ .timeout = .fromSeconds(10) },
    );
}

test "P0-07 task 474 child process runner rejects invalid bounds and timeout overflow" {
    try std.testing.expectError(
        error.InvalidLimits,
        validateOptions(.{
            .max_frame_bytes = 2,
            .max_protocol_bytes = 1,
        }),
    );
    try validateOptions(.{
        .max_frame_bytes = 0,
        .max_protocol_bytes = 0,
        .max_stderr_bytes = 0,
    });

    const near_maximum: Io.Clock.Timestamp = .{
        .raw = .{
            .nanoseconds = std.math.maxInt(i96) - 1,
        },
        .clock = .awake,
    };
    try std.testing.expectError(
        error.InvalidTimeout,
        deadlineFromTimeout(
            near_maximum,
            .fromNanoseconds(2),
        ),
    );
    const maximum = try deadlineFromTimeout(
        near_maximum,
        .fromNanoseconds(1),
    );
    try std.testing.expectEqual(
        std.math.maxInt(i96),
        maximum.raw.nanoseconds,
    );
}

test "P0-07 task 474 child process runner gates unsupported test-server modes" {
    try std.testing.expect(testServerProtocolSupported(false, .stage2_llvm));
    try std.testing.expect(!testServerProtocolSupported(true, .stage2_llvm));
    try std.testing.expect(!testServerProtocolSupported(false, .stage2_aarch64));
    try std.testing.expect(!testServerProtocolSupported(false, .stage2_powerpc));
    try std.testing.expect(!testServerProtocolSupported(false, .stage2_riscv64));
}

test "P0-07 task 474 child process runner pins test-server wire authority" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(ServerMessage.Header));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(ServerMessage.Header));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ServerMessage.Header, "tag"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(ServerMessage.Header, "bytes_len"));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(ServerMessage.TestResults));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(ServerMessage.TestResults));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ServerMessage.TestResults, "index"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(ServerMessage.TestResults, "flags"));
    try std.testing.expectEqual(
        @as(usize, 0),
        @bitOffsetOf(ServerMessage.TestResults.Flags, "status"),
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        @bitOffsetOf(ServerMessage.TestResults.Flags, "fuzz"),
    );
    try std.testing.expectEqual(
        @as(usize, 3),
        @bitOffsetOf(ServerMessage.TestResults.Flags, "log_err_count"),
    );
    try std.testing.expectEqual(
        @as(usize, 33),
        @bitOffsetOf(ServerMessage.TestResults.Flags, "leak_count"),
    );
    try std.testing.expect(@FieldType(Completion, "status") == TestStatus);
    try std.testing.expect(
        @FieldType(Completion, "log_err_count") ==
            @FieldType(ServerMessage.TestResults.Flags, "log_err_count"),
    );
    try std.testing.expect(
        @FieldType(Completion, "leak_count") ==
            @FieldType(ServerMessage.TestResults.Flags, "leak_count"),
    );
}

test "P0-07 task 474 child process runner shares exact-pass diagnostics" {
    if (comptime !supported) return error.SkipZigTest;

    try expectCompletedPass(
        std.testing.allocator,
        fresh_image_child_name,
        .{ .timeout = .fromSeconds(10) },
    );
    try std.testing.expectError(
        error.UnexpectedChildCompletion,
        expectCompletedPass(
            std.testing.allocator,
            ordinary_failure_child_name,
            .{ .timeout = .fromSeconds(10) },
        ),
    );
}

test "P0-07 task 474 test result flags reject invalid status and fuzz" {
    var body: [test_results_body_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, body[0..4], 7, .little);

    std.mem.writeInt(u64, body[4..12], 3, .little);
    try std.testing.expectError(
        error.MalformedStatus,
        decodeCompletion(&body, 7),
    );

    std.mem.writeInt(u64, body[4..12], @as(u64, 1) << 2, .little);
    try std.testing.expectError(
        error.UnexpectedFuzz,
        decodeCompletion(&body, 7),
    );

    std.mem.writeInt(u64, body[4..12], 0, .little);
    try std.testing.expectError(
        error.ResultIndexMismatch,
        decodeCompletion(&body, 8),
    );
}
