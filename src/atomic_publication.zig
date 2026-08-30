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

pub const WriteFileOptions = struct {
    /// Create missing parent directories of the destination.
    make_path: bool = false,
    /// Flush contents to stable storage before publication, for files that must
    /// survive power loss rather than only a partial write.
    sync: bool = false,
};

/// Writes a whole file atomically using the caller's allocator.
///
/// `std.Options.debug_io` cannot serve this: it is the singleton `std.debug`
/// uses, deliberately independent of the application's `Io`, and its allocator
/// is `.failing`. The portable atomic path must allocate transaction state that
/// outlives the call, so every publication through `debug_io` fails with
/// `OutOfMemory`. Callers here already supply the allocator the transaction
/// should own, so the write runs on an `Io` built from it.
pub fn writeFile(
    allocator: std.mem.Allocator,
    path: []const u8,
    contents: []const u8,
    options: WriteFileOptions,
) (WriteFileAtomicError || CleanupError)!void {
    var threaded: std.Io.Threaded = .init(allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    return finishWrite(WriteFileAtomicError, io, try std.Io.Dir.cwd().writeFileAtomic(io, .{
        .sub_path = path,
        .data = contents,
        .replace = true,
        .make_path = options.make_path,
        .sync = options.sync,
    }));
}

/// Copies a file atomically using the caller's allocator.
///
/// `copyFile` publishes through the same atomic transaction as
/// `writeFileAtomic`, so it is unusable through `std.Options.debug_io` for the
/// reason described on `writeFile`.
pub fn copyFile(
    allocator: std.mem.Allocator,
    source_dir: std.Io.Dir,
    source_path: []const u8,
    destination_dir: std.Io.Dir,
    destination_path: []const u8,
    options: std.Io.Dir.CopyFileOptions,
) (std.Io.Dir.CopyFileError || CleanupError)!void {
    var threaded: std.Io.Threaded = .init(allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    return finishWrite(std.Io.Dir.CopyFileError, io, try source_dir.copyFile(
        source_path,
        destination_dir,
        destination_path,
        io,
        options,
    ));
}

/// Same as `copyFile`, except both paths must be absolute.
pub fn copyFileAbsolute(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    destination_path: []const u8,
    options: std.Io.Dir.CopyFileOptions,
) (std.Io.Dir.CopyFileError || CleanupError)!void {
    var threaded: std.Io.Threaded = .init(allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    return finishWrite(std.Io.Dir.CopyFileError, io, try std.Io.Dir.copyFileAbsolute(
        source_path,
        destination_path,
        io,
        options,
    ));
}

test "copyFile publishes through an allocator-backed Io" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    try tmp.dir.writeFile(io, .{ .sub_path = "source.bin", .data = "copied payload" });
    try copyFile(
        std.testing.allocator,
        tmp.dir,
        "source.bin",
        tmp.dir,
        "destination.bin",
        .{ .replace = true },
    );

    const contents = try tmp.dir.readFileAlloc(
        io,
        "destination.bin",
        std.testing.allocator,
        .limited(4096),
    );
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("copied payload", contents);
}

test "writeFile publishes through an allocator-backed Io" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{
        .argv0 = .empty,
        .environ = .empty,
    });
    defer threaded.deinit();
    const io = threaded.io();

    const directory = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(
        std.testing.allocator,
        &.{ directory, "nested", "published.bin" },
    );
    defer std.testing.allocator.free(path);

    try writeFile(std.testing.allocator, path, "first", .{ .make_path = true });
    try writeFile(std.testing.allocator, path, "second and longer", .{ .make_path = true });

    const contents = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        std.testing.allocator,
        .limited(4096),
    );
    defer std.testing.allocator.free(contents);
    try std.testing.expectEqualStrings("second and longer", contents);
}

test "debug_io cannot publish, which is why writeFile owns its Io" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Pins the reason `writeFile` exists. If `debug_io` ever gains a working
    // allocator this fails, and the indirection can be reconsidered.
    try std.testing.expectError(error.OutOfMemory, tmp.dir.writeFileAtomic(
        std.Options.debug_io,
        .{ .sub_path = "probe.bin", .data = "payload", .replace = true },
    ));
}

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
