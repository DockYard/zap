//! Terminal consumption of `std.Io.File.Atomic` publication results.
//!
//! `std.Io.Dir.writeFileAtomic`, `copyFile`, and `copyFileAbsolute` return
//! `File.Atomic.OwnedResult(T)`. An `abort_failed` outcome still owns live
//! cleanup state for a temporary file, so the union is deliberately
//! non-discardable: dropping it leaks the temporary and its descriptor.
//!
//! The compiler is a terminal consumer. It has nowhere to hand a pending
//! cleanup transaction the way `std.Build.Step` hands one to a build step, so
//! these helpers finish the transaction here and report an error instead.

const std = @import("std");

const Atomic = std.Io.File.Atomic;

/// Bounded retry budget for a failed cleanup abort.
///
/// Aborting is itself a filesystem operation and can fail transiently. A fixed
/// budget keeps a wedged filesystem from spinning the compiler forever while
/// still giving a transient failure several chances to resolve.
pub const max_abort_attempts = 16;

/// Reported when a publication aborted and the abort itself kept failing.
///
/// A temporary file may remain on disk. This is distinct from the originating
/// cause because the two demand different operator responses: the cause
/// describes why the write failed, this describes an unreclaimed resource.
pub const CleanupError = error{AtomicCleanupFailed};

/// Consumes a publication result that produced no value.
///
/// Returns normally only when the contents were actually published. A failed
/// publication returns the originating cause once its transaction has been
/// cleaned up, or `error.AtomicCleanupFailed` when cleanup never succeeded.
///
/// `OperationError` must be the error set of the call that produced `result`.
/// The originating cause is always a member of that set, because the failing
/// operation is what recorded it.
pub fn finishWrite(
    comptime OperationError: type,
    io: std.Io,
    result: Atomic.OwnedResult(void),
) (OperationError || CleanupError)!void {
    _ = try finishValue(OperationError, void, io, result);
}

/// Consumes a publication result that carries a value.
///
/// Behaves exactly like `finishWrite`, returning the published value.
pub fn finishValue(
    comptime OperationError: type,
    comptime Value: type,
    io: std.Io,
    result: Atomic.OwnedResult(Value),
) (OperationError || CleanupError)!Value {
    return switch (result) {
        .value => |value| value,
        .abort_failed => |owned_failure| discardFailedAbort(
            OperationError,
            io,
            owned_failure,
        ),
    };
}

/// Finishes a transaction whose abort already failed once.
///
/// The originating cause is captured before the first retry because retrying
/// consumes the failure.
fn discardFailedAbort(
    comptime OperationError: type,
    io: std.Io,
    initial_failure: Atomic.AbortFailure,
) (OperationError || CleanupError) {
    var failure = initial_failure;
    const originating_cause = failure.cause;

    for (0..max_abort_attempts) |_| {
        var abort_result = failure.retry(io);
        if (abort_result.takeFailure(io)) |next_failure| {
            failure = next_failure;
            continue;
        }
        return @errorCast(originating_cause);
    }

    return CleanupError.AtomicCleanupFailed;
}

const WriteFileAtomicError = std.Io.Dir.WriteFileAtomicError;

test "finishWrite returns normally for a published transaction" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();

    try finishWrite(WriteFileAtomicError, threaded.io(), .{ .value = {} });
}

test "finishValue forwards the published value" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();

    const status = try finishValue(
        std.Io.Dir.UpdateFileError,
        std.Io.Dir.PrevStatus,
        threaded.io(),
        .{ .value = .stale },
    );
    try std.testing.expectEqual(std.Io.Dir.PrevStatus.stale, status);
}

test "an atomic write publishes its exact contents through finishWrite" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try finishWrite(WriteFileAtomicError, io, try tmp.dir.writeFileAtomic(io, .{
        .sub_path = "published.bin",
        .data = "exact contents",
        .replace = true,
    }));

    const contents = try tmp.dir.readFileAlloc(
        io,
        "published.bin",
        std.testing.allocator,
        .limited(4096),
    );
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("exact contents", contents);
}

test "a link publication over an existing name preserves the published file" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try finishWrite(WriteFileAtomicError, io, try tmp.dir.writeFileAtomic(io, .{
        .sub_path = "occupied.bin",
        .data = "first",
        .replace = true,
    }));

    // `replace = false` publishes with `link`, which refuses an existing name.
    try std.testing.expectError(error.PathAlreadyExists, publishWithoutReplace(
        io,
        tmp.dir,
        "occupied.bin",
        "second",
    ));

    const contents = try tmp.dir.readFileAlloc(
        io,
        "occupied.bin",
        std.testing.allocator,
        .limited(4096),
    );
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("first", contents);
}

fn publishWithoutReplace(
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
    data: []const u8,
) (WriteFileAtomicError || CleanupError)!void {
    return finishWrite(WriteFileAtomicError, io, try dir.writeFileAtomic(io, .{
        .sub_path = sub_path,
        .data = data,
        .replace = false,
    }));
}

/// Scripted transaction backend whose abort fails a fixed number of times.
///
/// The real `abort_failed` outcome only arises when the filesystem refuses the
/// cleanup of an already-failed publication, which no ordinary directory
/// operation reproduces. Driving `Atomic.Owner` directly is the only way to
/// exercise the retry budget deterministically.
const ScriptedAbortBackend = struct {
    remaining_abort_failures: usize,
    observed_abort_attempts: usize = 0,
    terminal_destroyed: bool = false,

    const ops: Atomic.Ops = .{
        .set_permissions = unreachableSetPermissions,
        .set_timestamps = unreachableSetTimestamps,
        .link = unreachableLink,
        .replace = unreachableReplace,
        .abort = abort,
        .destroy_terminal = destroyTerminal,
    };

    fn abort(context: *anyopaque, io: std.Io) Atomic.AbortError!void {
        _ = io;
        const backend: *ScriptedAbortBackend = @ptrCast(@alignCast(context));
        backend.observed_abort_attempts += 1;
        if (backend.remaining_abort_failures == 0) return;
        backend.remaining_abort_failures -= 1;
        return error.AbortMetadataAuthorityUnavailable;
    }

    fn destroyTerminal(context: *anyopaque, io: std.Io) void {
        _ = io;
        const backend: *ScriptedAbortBackend = @ptrCast(@alignCast(context));
        backend.terminal_destroyed = true;
    }

    fn unreachableSetPermissions(
        _: *anyopaque,
        _: std.Io,
        _: std.Io.File.Permissions,
    ) Atomic.SetPermissionsError!void {
        unreachable;
    }

    fn unreachableSetTimestamps(
        _: *anyopaque,
        _: std.Io,
        _: std.Io.File.SetTimestampsOptions,
    ) Atomic.SetTimestampsError!void {
        unreachable;
    }

    fn unreachableLink(_: *anyopaque, _: std.Io) Atomic.LinkError!void {
        unreachable;
    }

    fn unreachableReplace(_: *anyopaque, _: std.Io) Atomic.ReplaceError!void {
        unreachable;
    }

    fn failure(backend: *ScriptedAbortBackend, io: std.Io, cause: anyerror) Atomic.AbortFailure {
        return .{
            .owner = .{ .context = backend, .ops = &ops, .io = io },
            .cause = cause,
            .last_abort_error = error.AbortMetadataAuthorityUnavailable,
        };
    }
};

test "finishWrite reports the originating cause once cleanup succeeds on retry" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var backend: ScriptedAbortBackend = .{ .remaining_abort_failures = 3 };
    try std.testing.expectError(error.NoSpaceLeft, finishWrite(
        WriteFileAtomicError,
        io,
        .{ .abort_failed = backend.failure(io, error.NoSpaceLeft) },
    ));

    // Three refusals, then the fourth attempt reclaims the transaction.
    try std.testing.expectEqual(@as(usize, 4), backend.observed_abort_attempts);
    try std.testing.expect(backend.terminal_destroyed);
}

test "finishWrite reports unreclaimed cleanup after the retry budget" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var backend: ScriptedAbortBackend = .{
        .remaining_abort_failures = std.math.maxInt(usize),
    };
    try std.testing.expectError(CleanupError.AtomicCleanupFailed, finishWrite(
        WriteFileAtomicError,
        io,
        .{ .abort_failed = backend.failure(io, error.NoSpaceLeft) },
    ));

    try std.testing.expectEqual(max_abort_attempts, backend.observed_abort_attempts);
    try std.testing.expect(!backend.terminal_destroyed);
}

test "finishValue reports the originating cause instead of a value" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var backend: ScriptedAbortBackend = .{ .remaining_abort_failures = 1 };
    try std.testing.expectError(error.AccessDenied, finishValue(
        std.Io.Dir.UpdateFileError,
        std.Io.Dir.PrevStatus,
        io,
        .{ .abort_failed = backend.failure(io, error.AccessDenied) },
    ));

    try std.testing.expectEqual(@as(usize, 2), backend.observed_abort_attempts);
}
