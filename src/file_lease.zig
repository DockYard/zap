//! Leases: locks on files that end with their holder.
//!
//! A lease is an advisory lock on a lease file. The operating system drops it
//! once the last descriptor of the open file that took it is closed, so at the
//! latest when the holding process ends, however it ends. A lease that can be
//! taken therefore has no live holder, and nobody has to guess from a process
//! number or from how long something has taken.
//!
//! A lease does not say who holds it. Where people want to know which process
//! is at work, the process signs a file (`sign`), and the system tells the
//! number (`signer`).

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const testing = std.testing;

/// Upper bound on attempts to lock a lease file that is still linked under
/// its name. An attempt is lost only when another process takes the name or
/// retires the file within a few system calls of this one; the bound keeps a
/// pathological filesystem from spinning forever.
pub const max_attempts = 16;

pub const LeaseError = Io.File.OpenError || Io.File.StatError || Io.Dir.StatFileError || error{
    /// Every attempt lost its race for the name, see `max_attempts`.
    LeaseFileUnstable,
};

/// A held lock on a lease file.
pub const Lease = struct {
    file: Io.File,

    /// Drops the lock and leaves the lease file for its next holder.
    pub fn release(lease: Lease, io: Io) void {
        lease.file.close(io);
    }

    /// Unlinks the lease file while the lock is still held, then drops the
    /// lock. A process that opened the file before the unlink locks an
    /// unlinked file afterwards, which `open` and `create` detect, so nobody
    /// ever relies on a retired lease.
    pub fn retire(lease: Lease, io: Io, dir: Io.Dir, path: []const u8) Io.Dir.DeleteFileError!void {
        defer lease.file.close(io);
        try dir.deleteFile(io, path);
    }

    /// True while the lease file is the file linked under `path`.
    pub fn isLinked(lease: Lease, io: Io, dir: Io.Dir, path: []const u8) LeaseError!bool {
        const held = try lease.file.stat(io);
        const linked = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => |stat_err| return stat_err,
        };
        return held.inode == linked.inode;
    }
};

/// A lock to take on a lease file.
pub const Request = struct {
    lock: Io.File.Lock,
    /// Wait for an incompatible holder to finish. When false, an incompatible
    /// holder makes the attempt report contention.
    wait: bool,
    /// The permissions of a lease file this request creates. Whoever may open
    /// the file may lock it.
    permissions: Io.File.Permissions = .default_file,
};

/// What locking an existing lease file came to.
pub const Opening = union(enum) {
    held: Lease,
    /// An incompatible lock is held and the request does not wait.
    contended,
    /// No file is linked under the name.
    missing,
    /// The file was retired between the open and the lock.
    retired,
};

/// What creating and locking a new lease file came to.
pub const Creation = union(enum) {
    held: Lease,
    /// An incompatible lock is held and the request does not wait. Only a
    /// process that found the new file before it was locked, where locking is
    /// a separate system call, can hold one.
    contended,
    /// A file is already linked under the name.
    taken,
    /// The file was retired between the open and the lock.
    retired,
};

/// Locks the existing lease file at `path` under `dir`. The open grants the
/// access the lock needs where `flock` is emulated with POSIX record locks
/// (Linux on NFS and CIFS): read access for a shared lock, so a lease file
/// without write permission still serves shared leases, and write access for
/// an exclusive one, so such a file cannot be locked exclusively.
pub fn open(io: Io, dir: Io.Dir, path: []const u8, request: Request) LeaseError!Opening {
    const file = dir.openFile(io, path, .{
        .mode = switch (request.lock) {
            .exclusive => .read_write,
            .shared, .none => .read_only,
        },
        .lock = request.lock,
        .lock_nonblocking = !request.wait,
    }) catch |err| switch (err) {
        error.WouldBlock => return .contended,
        error.FileNotFound => return .missing,
        else => |open_err| return open_err,
    };
    const lease = (try trusted(io, dir, path, file)) orelse return .retired;
    return .{ .held = lease };
}

/// Creates the lease file at `path` under `dir`, which must not exist yet,
/// and locks it. The file is opened for reading as well as writing, which an
/// emulated `flock` (see `open`) needs for a shared lock.
pub fn create(io: Io, dir: Io.Dir, path: []const u8, request: Request) LeaseError!Creation {
    const file = dir.createFile(io, path, .{
        .read = true,
        .exclusive = true,
        .truncate = false,
        .lock = request.lock,
        .lock_nonblocking = !request.wait,
        .permissions = request.permissions,
    }) catch |err| switch (err) {
        error.WouldBlock => return .contended,
        error.PathAlreadyExists => return .taken,
        else => |create_err| return create_err,
    };
    const lease = (try trusted(io, dir, path, file)) orelse return .retired;
    return .{ .held = lease };
}

/// Trusts the lock just taken on `file` only while `file` is still the one
/// linked under `path`: another holder may retire the file between our open
/// and our lock (on Linux and Windows the lock is a separate system call),
/// and a lock on a retired file guards nothing. Otherwise closes `file` and
/// returns null.
fn trusted(io: Io, dir: Io.Dir, path: []const u8, file: Io.File) LeaseError!?Lease {
    const lease: Lease = .{ .file = file };
    const linked = lease.isLinked(io, dir, path) catch |err| {
        lease.release(io);
        return err;
    };
    if (linked) return lease;
    lease.release(io);
    return null;
}

/// Locks the lease file at `path` under `dir`, creating it only when it is
/// missing. Returns null only when `request.wait` is false and an
/// incompatible lock is held.
pub fn acquire(io: Io, dir: Io.Dir, path: []const u8, request: Request) LeaseError!?Lease {
    for (0..max_attempts) |_| {
        switch (try open(io, dir, path, request)) {
            .held => |lease| return lease,
            .contended => return null,
            .retired => continue,
            .missing => switch (try create(io, dir, path, request)) {
                .held => |lease| return lease,
                .contended => return null,
                // A concurrent creator got there first: lock its file.
                .taken, .retired => continue,
            },
        }
    }
    return error.LeaseFileUnstable;
}

/// Signs `file`, which is open for writing, with the number of this process.
/// The system takes the signature away when the process ends, and also when it
/// closes any descriptor of the file, so it opens the file only once. Nobody
/// else can sign the file meanwhile.
pub fn sign(file: Io.File) error{SignatureUnavailable}!void {
    var signature = wholeFileRecordLock();
    if (std.c.fcntl(file.handle, std.c.F.SETLK, &signature) != 0) return error.SignatureUnavailable;
}

/// The number of the process that has signed `file`, unless that is this one.
/// Null when nobody has, and when the process has no number here because it
/// runs in another container or on another computer.
pub fn signer(file: Io.File) ?std.posix.pid_t {
    var signature = wholeFileRecordLock();
    if (std.c.fcntl(file.handle, std.c.F.GETLK, &signature) != 0) return null;
    if (signature.type == std.c.F.UNLCK or signature.pid <= 0) return null;
    return signature.pid;
}

/// Record locks, unlike the locks of leases, have an owner that can be asked
/// for. On macOS one file cannot have both kinds.
fn wholeFileRecordLock() std.c.Flock {
    var lock = std.mem.zeroes(std.c.Flock);
    lock.type = std.c.F.WRLCK;
    return lock;
}

// Linux emulates flock() with POSIX record locks on NFS and CIFS, and those
// need a descriptor open for reading to take a shared lock and one open for
// writing to take an exclusive lock; otherwise the lock fails with EBADF.

test "an exclusive lease on an existing lease file holds it open for writing" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "probe.lease", .data = "" });

    const lease = switch (try open(testing.io, tmp_dir.dir, "probe.lease", .{ .lock = .exclusive, .wait = false })) {
        .held => |held| held,
        else => return error.TestUnexpectedResult,
    };
    defer lease.release(testing.io);
    try lease.file.writePositionalAll(testing.io, "x", 0);
}

test "a lease on an existing lease file holds it open for reading" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "probe.lease", .data = "x" });

    for ([_]Io.File.Lock{ .shared, .exclusive }) |lock| {
        const lease = switch (try open(testing.io, tmp_dir.dir, "probe.lease", .{ .lock = lock, .wait = false })) {
            .held => |held| held,
            else => return error.TestUnexpectedResult,
        };
        defer lease.release(testing.io);
        var byte: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), try lease.file.readPositionalAll(testing.io, &byte, 0));
    }
}

test "a created lease file is held open for reading and writing" {
    for ([_]Io.File.Lock{ .shared, .exclusive }) |lock| {
        var tmp_dir = testing.tmpDir(.{});
        defer tmp_dir.cleanup();

        const lease = switch (try create(testing.io, tmp_dir.dir, "probe.lease", .{ .lock = lock, .wait = false })) {
            .held => |held| held,
            else => return error.TestUnexpectedResult,
        };
        defer lease.release(testing.io);
        try lease.file.writePositionalAll(testing.io, "x", 0);
        var byte: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), try lease.file.readPositionalAll(testing.io, &byte, 0));
    }
}

test "a created lease file gets the requested permissions" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const lease = (try acquire(testing.io, tmp_dir.dir, "probe.lease", .{
        .lock = .exclusive,
        .wait = false,
        .permissions = .fromMode(0o600),
    })).?;
    defer lease.release(testing.io);
    const permissions = (try lease.file.stat(testing.io)).permissions;
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), permissions.toMode() & 0o777);
}

/// Waits on a lease another holder has locked exclusively, as a process
/// starting up does while a reclaimer holds the lease it needs.
const Waiter = struct {
    dir: Io.Dir,
    /// Set before `started`, on the waiter's own thread.
    lock_wait_probe: LockWaitProbe = undefined,
    started: std.atomic.Value(bool) = .init(false),
    outcome: ?(LeaseError!?Lease) = null,

    fn run(waiter: *Waiter) void {
        waiter.lock_wait_probe = .ofCurrentThread();
        waiter.started.store(true, .release);
        waiter.outcome = acquire(testing.io, waiter.dir, "probe.lease", .{ .lock = .shared, .wait = true });
    }
};

/// Tells when a test thread is blocked in the kernel waiting for a file lock,
/// so a test can act at that moment instead of after a guessed delay. Linux
/// names the system call a blocked thread is in. Darwin takes the lock inside
/// open() and reports only that the thread is waiting, which on the probed
/// thread's path, once it has started, can only be that lock.
const LockWaitProbe = struct {
    thread: Thread,

    const Thread = switch (builtin.os.tag) {
        .linux => std.os.linux.pid_t,
        else => if (builtin.os.tag.isDarwin()) std.c.thread_act_t else void,
    };
    const supported = Thread != void;

    /// Darwin's `TH_STATE_WAITING` run state (`mach/thread_info.h`).
    const darwin_waiting_run_state = 3;

    extern "c" fn pthread_mach_thread_np(thread: std.c.pthread_t) std.c.mach_port_t;

    /// The probe for the calling thread. Only called where `supported`.
    fn ofCurrentThread() LockWaitProbe {
        return .{ .thread = switch (builtin.os.tag) {
            .linux => std.os.linux.gettid(),
            else => if (comptime supported) pthread_mach_thread_np(std.c.pthread_self()) else {},
        } };
    }

    fn isBlockedOnLock(probe: LockWaitProbe, io: Io) !bool {
        return switch (builtin.os.tag) {
            .linux => probe.isBlockedInFlock(io),
            else => if (comptime supported) probe.isWaiting() else error.SkipZigTest,
        };
    }

    /// Linux: the thread is in the `flock` system call.
    fn isBlockedInFlock(probe: LockWaitProbe, io: Io) !bool {
        var path_buffer: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "/proc/self/task/{d}/syscall", .{probe.thread});
        var syscall_buffer: [256]u8 = undefined;
        // "<number> <arguments...>" while in a system call, "running"
        // otherwise.
        const syscall_text = try Io.Dir.cwd().readFile(io, path, &syscall_buffer);
        const number_text = syscall_text[0 .. std.mem.indexOfAny(u8, syscall_text, " \n") orelse syscall_text.len];
        const number = std.fmt.parseInt(usize, number_text, 10) catch return false;
        return number == @intFromEnum(std.os.linux.SYS.flock);
    }

    /// Darwin: the thread is waiting in the kernel.
    fn isWaiting(probe: LockWaitProbe) !bool {
        var info: std.c.thread_basic_info = undefined;
        var count: std.c.mach_msg_type_number_t = std.c.THREAD.BASIC.INFO_COUNT;
        if (std.c.thread_info(probe.thread, std.c.THREAD.BASIC.INFO, @ptrCast(&info), &count) != 0) return error.Unexpected;
        return info.run_state == darwin_waiting_run_state;
    }
};

/// How often, and for at most how many polls (ten seconds), a test checks
/// whether a thread has blocked on a lock.
const lock_wait_poll_interval: Io.Duration = .fromMilliseconds(1);
const lock_wait_max_polls = 10_000;

test "a lease retired while a holder waits on it is re-locked on the file now linked" {
    if (comptime !LockWaitProbe.supported) return error.SkipZigTest;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "probe.lease", .data = "" });
    const reclaimer = try tmp_dir.dir.openFile(testing.io, "probe.lease", .{ .lock = .exclusive });
    var reclaimer_open = true;
    defer if (reclaimer_open) reclaimer.close(testing.io);

    var waiter: Waiter = .{ .dir = tmp_dir.dir };
    const waiter_thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    var waiter_joined = false;
    // A failed wait below must not leave the waiter blocked on the lock.
    defer if (!waiter_joined) {
        if (reclaimer_open) reclaimer.close(testing.io);
        reclaimer_open = false;
        waiter_thread.join();
        const outcome = waiter.outcome orelse unreachable;
        if (outcome) |acquired| {
            if (acquired) |lease| lease.release(testing.io);
        } else |_| {}
    };
    while (!waiter.started.load(.acquire)) std.atomic.spinLoopHint();
    // Wait until the waiter is blocked on the reclaimer's lock, so the file
    // it ends up locking is the one about to be retired.
    const waiter_blocked = for (0..lock_wait_max_polls) |_| {
        if (try waiter.lock_wait_probe.isBlockedOnLock(testing.io)) break true;
        try testing.io.sleep(lock_wait_poll_interval, .awake);
    } else false;
    try testing.expect(waiter_blocked);

    // Retire: unlink under the lock, then drop the lock.
    try tmp_dir.dir.deleteFile(testing.io, "probe.lease");
    reclaimer.close(testing.io);
    reclaimer_open = false;
    waiter_thread.join();
    waiter_joined = true;

    const lease = (try waiter.outcome.?).?;
    defer lease.release(testing.io);
    try testing.expect(try lease.isLinked(testing.io, tmp_dir.dir, "probe.lease"));
    // The held lock guards the linked file: a reclaimer cannot take it.
    try testing.expect(try acquire(testing.io, tmp_dir.dir, "probe.lease", .{ .lock = .exclusive, .wait = false }) == null);
}

test "a lease is trusted only while its file is still linked under its name" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "probe.lease", .data = "" });
    const held: Lease = .{ .file = try tmp_dir.dir.openFile(testing.io, "probe.lease", .{}) };
    defer held.release(testing.io);
    try testing.expect(try held.isLinked(testing.io, tmp_dir.dir, "probe.lease"));

    // Retired by a reclaimer: the name is gone.
    try tmp_dir.dir.deleteFile(testing.io, "probe.lease");
    try testing.expect(!try held.isLinked(testing.io, tmp_dir.dir, "probe.lease"));

    // Retired and recreated by a later holder: the name is another file.
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "probe.lease", .data = "" });
    try testing.expect(!try held.isLinked(testing.io, tmp_dir.dir, "probe.lease"));
}

test "a signature is that of the process that has signed, for as long as it lives" {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const file = try tmp_dir.dir.createFile(testing.io, "signed.log", .{ .read = true });
    defer file.close(testing.io);
    try testing.expectEqual(null, signer(file));

    var signed: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&signed));
    var may_end: [2]std.posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&may_end));
    defer for ([_]std.posix.fd_t{ signed[0], may_end[0] }) |fd| {
        _ = std.c.close(fd);
    };
    const process = std.c.fork();
    if (process < 0) return error.SkipZigTest;
    var byte = [_]u8{0};
    if (process == 0) {
        _ = std.c.close(may_end[1]);
        sign(file) catch std.c._exit(1);
        _ = std.c.write(signed[1], &byte, 1);
        _ = std.c.read(may_end[0], &byte, 1);
        std.c._exit(0);
    }
    // So that the end of the process ends the wait for its signature.
    _ = std.c.close(signed[1]);
    defer {
        // It ends when nobody can write into this pipe any more.
        _ = std.c.close(may_end[1]);
        var status: c_int = 0;
        _ = std.c.waitpid(process, &status, 0);
    }
    try testing.expectEqual(@as(isize, 1), std.c.read(signed[0], &byte, 1));
    try testing.expectEqual(@as(?std.posix.pid_t, process), signer(file));
    try testing.expectError(error.SignatureUnavailable, sign(file));
}
