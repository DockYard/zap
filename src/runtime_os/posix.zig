//! POSIX runtime-OS backend (`runtime_os` seam) — linux, macOS, and the
//! BSDs.
//!
//! This backend is the **native regression anchor** for the runtime
//! OS-portability campaign: every primitive here is a byte-for-byte lift
//! of the call `src/runtime.zig` made before the seam existed, so the
//! native (darwin/aarch64 + linux/x86_64) runtime behaves identically
//! whether the seam is present or not.
//!
//! ## Embedding contract
//!
//! `src/runtime.zig` ships into every Zap user binary as a single
//! standalone `@embedFile`'d source unit with no sibling files in the
//! emission cache (see the header comment in `runtime.zig`). It therefore
//! cannot `@import("runtime_os/posix.zig")`. Instead the compiler's
//! source-rewrite path (`src/compiler.zig`'s `rewriteRuntimeSource`)
//! splices the **body** of this backend — the text between the
//! `ZAP_RUNTIME_OS_BODY_BEGIN`/`END` sentinels — inline into the emitted
//! runtime as one arm of the comptime-selected `RuntimeOs` namespace.
//!
//! The body must therefore reference only names that are in scope inside
//! `runtime.zig` (`std`, `builtin`, and the seam-local helpers it
//! defines). It must not introduce top-level `@import`s, and every
//! declaration it needs that is not already in `runtime.zig` must be
//! declared inside the body itself.
//!
//! For standalone review and type-checking (`zig build test` compiles
//! this file as part of the runtime-os test aggregate), the file wraps
//! the body in `pub const Backend = struct { ... };` with the `std` and
//! `builtin` imports above it. The splice ignores everything outside the
//! sentinels.

const std = @import("std");
const builtin = @import("builtin");

pub const Backend = struct {
    // ZAP_RUNTIME_OS_BODY_BEGIN posix
    /// Capability model for the POSIX backend. POSIX has signals,
    /// termios, and small-integer file descriptors, and `std.debug`'s
    /// `SelfInfo` carries DWARF symbolization for the native targets.
    pub const caps = struct {
        /// POSIX delivers hardware faults as signals; the crash handler
        /// (Domain B, Phase D) installs `sigaction` handlers. Gated
        /// further at the `runtime.zig` call site by
        /// `zap_signal_handlers_supported`, which also requires the
        /// fork's `cpu_context.Native` to be a real type.
        pub const supports_signals: bool = true;

        /// POSIX terminals support raw mode through `termios`.
        pub const supports_termios: bool = true;

        /// DWARF symbolization is available when the fork's `SelfInfo`
        /// resolves to a real type for this target (it degrades to
        /// `void` on targets the fork cannot unwind).
        pub const supports_backtrace: bool = std.debug.SelfInfo != void;

        /// POSIX console primitives address files by small-integer
        /// descriptor (`std.posix.fd_t`).
        pub const console_handle: type = std.posix.fd_t;

        /// Whether the runtime can query the calling thread's exact stack
        /// segment — the execution-stack root class of a traced heap on
        /// the image thread (P0-09). This backend is also the `else` arm
        /// for freestanding and the BSDs, so it decides per OS:
        /// `rootQueriesAvailable`.
        pub const supports_thread_stack_bounds: bool =
            rootQueriesAvailable(builtin.target.os.tag, builtin.target.abi);

        /// Whether the runtime can enumerate the main image's writable
        /// segments — the image-globals root class of a traced heap
        /// (P0-09). Decided per OS like `supports_thread_stack_bounds`.
        pub const supports_image_global_ranges: bool =
            rootQueriesAvailable(builtin.target.os.tag, builtin.target.abi);

        /// The pure mirror (P0-09) of the canonical traced-root table's
        /// platform rule (`src/memory/abi.zig` `tracedRootSupport`): darwin
        /// has `pthread_get_stackaddr_np`/`pthread_get_stacksize_np` and
        /// the Mach-O load commands; linux has `pthread_getattr_np` and
        /// `dl_iterate_phdr` in glibc and musl. Every other OS this arm
        /// serves (freestanding, libc-less linux, the BSDs) has neither.
        /// `src/memory/traced_root_matrix_test.zig` pins it to the canonical
        /// table for every supported triple.
        pub fn rootQueriesAvailable(os_tag: std.Target.Os.Tag, abi_tag: std.Target.Abi) bool {
            if (os_tag.isDarwin()) return true;
            return os_tag == .linux and (abi_tag == .gnu or abi_tag == .musl);
        }
    };

    /// The standard-stream descriptors. On POSIX these are the
    /// well-known small integers `0`, `1`, `2`.
    pub const stdout_handle: caps.console_handle = std.posix.STDOUT_FILENO;
    pub const stderr_handle: caps.console_handle = std.posix.STDERR_FILENO;
    pub const stdin_handle: caps.console_handle = std.posix.STDIN_FILENO;

    /// Write all of `bytes` to the console descriptor `handle`, looping
    /// over partial writes. A non-positive `write(2)` return (EOF or an
    /// unrecoverable error) ends the loop — identical to the previous
    /// `posixWrite` helper this lifts. Uses `std.c.write` because Zap
    /// binaries link libc unconditionally on POSIX targets.
    pub fn consoleWrite(handle: caps.console_handle, bytes: []const u8) void {
        var written: usize = 0;
        while (written < bytes.len) {
            const rc = std.c.write(handle, bytes[written..].ptr, bytes[written..].len);
            if (rc <= 0) break;
            written += @intCast(rc);
        }
    }

    /// Read up to `buf.len` bytes from the console descriptor `handle`.
    /// Returns the number of bytes read, or `0` on EOF/error. Lifts the
    /// previous `posixRead` helper.
    pub fn consoleRead(handle: caps.console_handle, buf: []u8) usize {
        return std.posix.read(handle, buf) catch 0;
    }

    /// Write all of `bytes` to stdout. Stream-targeted entry point used
    /// by the runtime so a raw descriptor/handle never escapes the seam.
    pub fn writeStdout(bytes: []const u8) void {
        consoleWrite(stdout_handle, bytes);
    }

    /// Write all of `bytes` to stderr.
    pub fn writeStderr(bytes: []const u8) void {
        consoleWrite(stderr_handle, bytes);
    }

    /// Read up to `buf.len` bytes from stdin; returns the count read.
    pub fn readStdin(buf: []u8) usize {
        return consoleRead(stdin_handle, buf);
    }

    /// Whether stderr is an interactive terminal (`isatty(2)`). Drives
    /// the crash reporter's color decision.
    pub fn stderrIsTty() bool {
        return std.c.isatty(stderr_handle) != 0;
    }

    /// Current wall-clock time in nanoseconds since the Unix epoch via
    /// `clock_gettime(CLOCK.REALTIME)` — a byte-for-byte lift of the
    /// runtime's previous direct call. The embedded runtime's bundled
    /// std does NOT carry `std.time.nanoTimestamp`, so the seam calls
    /// `std.c.clock_gettime` directly (the original mechanism). Clamped
    /// to non-negative and `u64` to match the prior helper.
    pub fn nowNanos() u64 {
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        const total_ns: i128 = @as(i128, ts.sec) * 1_000_000_000 + @as(i128, ts.nsec);
        if (total_ns <= 0) return 0;
        return @intCast(total_ns);
    }

    /// Sleep for `nanoseconds` via `nanosleep`, retrying on `EINTR` — a
    /// byte-for-byte lift of the runtime's previous `nanosleep` loop
    /// (the bundled std has no `std.time.sleep`).
    pub fn sleepNanos(nanoseconds: u64) void {
        if (nanoseconds == 0) return;
        var ts = std.posix.timespec{
            .sec = @intCast(nanoseconds / 1_000_000_000),
            .nsec = @intCast(nanoseconds % 1_000_000_000),
        };
        while (true) {
            const rc = std.c.nanosleep(&ts, &ts);
            if (rc == 0) break;
            if (std.posix.errno(rc) != .INTR) break;
        }
    }

    /// Terminate the process with `code`, running no further user code
    /// in this thread. `std.process.exit` lowers to libc `exit` when
    /// libc is linked (the POSIX case for Zap), matching the prior
    /// behavior. NOTE: the crash-handler double-fault path keeps its own
    /// async-signal-safe `std.c._exit` (Domain B, Phase D) — this seam
    /// primitive is the *normal* exit path only.
    pub fn exitProcess(code: u8) noreturn {
        std.process.exit(code);
    }

    /// Register a C-ABI handler to run at normal process exit. Declares
    /// the libc `atexit` symbol directly because `std.c.atexit` is not
    /// part of the public `std.c` surface in 0.16; Zap binaries link
    /// libc unconditionally on POSIX. Returns 0 on success (matching
    /// libc `atexit`).
    pub fn registerAtExit(handler: *const fn () callconv(.c) void) c_int {
        const c = struct {
            extern "c" fn atexit(handler: *const fn () callconv(.c) void) c_int;
        };
        return c.atexit(handler);
    }

    /// Process argv. macOS recovers it via the `_NSGetArgv`/`_NSGetArgc`
    /// crt globals; linux parses `/proc/self/cmdline` (libc-independent,
    /// works for static/dynamic and musl/glibc) through the
    /// `loadLinuxCmdline` helper already present in `runtime.zig`. The
    /// remaining POSIX targets (the BSDs) have no uniform libc-free
    /// recovery, so they degrade to an empty slice — identical to the
    /// previous `getArgv` `else` arm.
    pub fn argv() []const [*:0]const u8 {
        if (comptime builtin.os.tag == .macos) {
            const c = struct {
                extern "c" fn _NSGetArgc() *c_int;
                extern "c" fn _NSGetArgv() *[*]const [*:0]const u8;
            };
            const argc: usize = @intCast(c._NSGetArgc().*);
            const args = c._NSGetArgv().*;
            return args[0..argc];
        } else if (comptime builtin.os.tag == .linux) {
            loadLinuxCmdline();
            return linux_cmdline_ptrs[0..linux_cmdline_argc];
        } else {
            return &.{};
        }
    }

    /// Current working directory absolute path, written into `out_buffer`;
    /// returns the populated sub-slice, or `null` on failure / when the
    /// buffer is too small. `getcwd` has no portable `std.fs`/`std.Io`
    /// abstraction (the `Dir.cwd()` handle is the `AT.FDCWD` sentinel, not
    /// a real fd `realPath` can resolve, and WASI's capability model has no
    /// canonical cwd at all), so it is an OS primitive carried by the seam.
    /// POSIX: a byte-for-byte lift of the prior `std.c.getcwd(&buf, len)` —
    /// returns the NUL-terminated path's slice (native anchor).
    pub fn cwd(out_buffer: []u8) ?[]const u8 {
        const ptr = std.c.getcwd(out_buffer.ptr, out_buffer.len) orelse return null;
        const len = std.mem.sliceTo(ptr, 0).len;
        return out_buffer[0..len];
    }

    /// Read up to `buf.len` bytes of OS entropy into `buf`; returns the
    /// number of bytes obtained (`0` if unavailable). Entropy has no
    /// uniform `std`-portable surface in the embedded runtime's bundled
    /// std (no `std.posix.getrandom`/`std.crypto.random` reachable), so it
    /// is an OS primitive carried by the seam. POSIX is a byte-for-byte
    /// lift of the runtime's previous `Random.osEntropy`: linux uses the
    /// `getrandom(2)` syscall; the BSDs/macOS degrade to `0` (the previous
    /// `else => return 0` arm), so the SplitMix64 seed falls back to
    /// `@returnAddress` ASLR entropy alone there, exactly as before.
    pub fn osEntropy(buf: []u8) usize {
        switch (comptime builtin.os.tag) {
            .linux => {
                const rc = std.os.linux.getrandom(buf.ptr, buf.len, 0);
                return if (rc <= buf.len) rc else 0;
            },
            else => return 0,
        }
    }

    /// Whether stdin has at least one byte ready WITHOUT blocking, via a
    /// zero-timeout `poll(POLLIN)` — a byte-for-byte lift of the runtime's
    /// previous `try_get_char` probe. A poll error degrades to `false`.
    pub fn pollStdinReady() bool {
        const POLLIN: i16 = 0x0001;
        var fds = [_]std.c.pollfd{.{
            .fd = stdin_handle,
            .events = POLLIN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 0) catch return false;
        return ready != 0;
    }

    /// Saved pre-raw-mode terminal attributes and a capture flag. POSIX-only
    /// state for `enterRawMode`/`exitRawMode` (the `termios` type is itself
    /// POSIX-only), lifted from the runtime's previous module globals.
    var original_termios: std.posix.termios = undefined;
    var raw_mode_saved: bool = false;

    /// Put the terminal into raw mode (no canonical buffering, no echo,
    /// `V.MIN=1`/`V.TIME=0`), saving the prior attributes on first entry.
    /// A byte-for-byte lift of the runtime's previous
    /// `set_terminal_mode("Raw")` arm; `tcgetattr`/`tcsetattr` errors
    /// degrade silently.
    pub fn enterRawMode() void {
        var termios = std.posix.tcgetattr(stdin_handle) catch return;
        if (!raw_mode_saved) {
            original_termios = termios;
            raw_mode_saved = true;
        }
        termios.lflag.ICANON = false;
        termios.lflag.ECHO = false;
        termios.cc[@intFromEnum(std.posix.V.MIN)] = 1;
        termios.cc[@intFromEnum(std.posix.V.TIME)] = 0;
        std.posix.tcsetattr(stdin_handle, .FLUSH, termios) catch return;
    }

    /// Restore the attributes saved by the first `enterRawMode` (no-op if
    /// raw mode was never entered). Byte-for-byte lift of the prior restore.
    pub fn exitRawMode() void {
        if (raw_mode_saved) {
            std.posix.tcsetattr(stdin_handle, .FLUSH, original_termios) catch return;
        }
    }

    /// Look up environment variable `name`. POSIX uses libc `getenv` on a
    /// NUL-terminated copy of `name` (Zap links libc on POSIX) — a
    /// byte-for-byte lift of the runtime's previous `envGetRuntime`. Names
    /// at or beyond the 256-byte scratch are rejected. The returned slice
    /// references the process environ block (process-lifetime).
    pub fn getEnv(name: []const u8) ?[]const u8 {
        var buf: [256]u8 = undefined;
        if (name.len >= buf.len) return null;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        const name_z: [*:0]const u8 = buf[0..name.len :0];
        const ptr = std.c.getenv(name_z) orelse return null;
        return std.mem.span(ptr);
    }

    // ---- Domain B: crash handling / backtrace / signals (Phase D) --------
    //
    // The crash REPORT renderers, the DWARF symbolizer, the `.zap-symbols`
    // sidecar reader, the double-fault guard, and the `Backtrace` capture
    // primitive all live in `runtime.zig` and are already portable (they
    // use `posixWrite` → the console seam and `std.debug.SelfInfo`, which
    // degrades to raw addresses). Only the genuinely OS-divergent surface
    // is carried here: the ASLR image slide, the async-signal-safe abort,
    // and the hardware-fault interception (POSIX `sigaction`; Windows VEH;
    // WASI none). The handler trampoline calls back into the runtime's
    // portable sink (`crashFromFault`) and capture primitive
    // (`Backtrace.captureFromContext`) — both top-level `runtime.zig`
    // symbols in scope where this body is spliced.

    /// Compute the main executable's runtime ASLR slide ONCE, at startup
    /// (NOT from a signal context — the loader queries take loader locks
    /// and are not async-signal-safe). The crash path subtracts this from
    /// each return address before the `0x<addr>` fallback so the report
    /// emits STATIC (file-relative) addresses (brief VI.B #9). A
    /// byte-for-byte lift of the runtime's previous `mainImageSlide`.
    ///
    /// macOS: `DarwinProgram`. Linux/ELF: the first object `dl_iterate_phdr`
    /// visits is the main program; its `dlpi_addr` is the load bias. Other POSIX
    /// targets (or a static no-PIE image): slide is 0 (static == runtime).
    pub fn imageSlide() usize {
        switch (comptime builtin.os.tag) {
            .macos, .ios, .tvos, .watchos, .visionos => {
                const program = DarwinProgram.find() orelse return 0;
                return program.slide;
            },
            .linux => {
                if (comptime builtin.object_format != .elf) return 0;
                const Finder = struct {
                    /// `dl_iterate_phdr` visits the main program first;
                    /// capture its load bias and stop (non-zero ends it).
                    fn callback(info: *std.c.dl_phdr_info, size: usize, data: ?*anyopaque) callconv(.c) c_int {
                        _ = size;
                        const out: *usize = @ptrCast(@alignCast(data.?));
                        out.* = @intCast(info.addr);
                        return 1;
                    }
                };
                var slide: usize = 0;
                _ = std.c.dl_iterate_phdr(Finder.callback, &slide);
                return slide;
            },
            else => return 0,
        }
    }

    /// Terminate the process IMMEDIATELY with `code`, running NO `atexit`
    /// handlers and performing no flushing — the async-signal-safe abort
    /// the crash path uses (a fault handler must not run `atexit`, which is
    /// not async-signal-safe). A byte-for-byte lift of the runtime's prior
    /// `std.c._exit(code)`. Distinct from `exitProcess`, which is the
    /// NORMAL exit and DOES run `atexit`.
    pub fn abortProcess(code: u8) noreturn {
        std.c._exit(code);
    }

    /// Map a fault signal to its Zap crash-report kind atom. SIGFPE is an
    /// `arithmetic_error` (the hardware sibling of the software
    /// divide-by-zero/overflow checks); the memory/instruction faults each
    /// get a dedicated kind. Snake-case to match the `Error.kind`
    /// convention. A verbatim lift of the runtime's prior `zapSignalKind`.
    fn signalKind(sig: std.posix.SIG) []const u8 {
        return switch (sig) {
            .SEGV => "segmentation_fault",
            .BUS => "bus_error",
            .FPE => "arithmetic_error",
            .ILL => "illegal_instruction",
            .TRAP => "trap",
            else => "fatal_signal",
        };
    }

    /// A human-readable description of the fault for the report's message
    /// slot. Mirrors the fork's own signal names. A verbatim lift of the
    /// runtime's prior `zapSignalMessage`.
    fn signalMessage(sig: std.posix.SIG) []const u8 {
        return switch (sig) {
            .SEGV => "segmentation fault (invalid memory access)",
            .BUS => "bus error (misaligned or non-existent memory access)",
            .FPE => "arithmetic exception",
            .ILL => "illegal instruction",
            .TRAP => "trace/breakpoint trap",
            else => "fatal signal",
        };
    }

    /// True on targets where the fork's `captureCurrentStackTrace` can
    /// unwind from a POSIX signal's saved CPU context. `cpu_context.Native`
    /// is `noreturn` on unsupported targets (and `CpuContextPtr` follows),
    /// so this gates the whole signal-handler subsystem at comptime; on an
    /// unsupported target `installCrashHandlers` is a no-op and the default
    /// signal disposition stands. A verbatim lift of the runtime's prior
    /// `zap_signal_handlers_supported` (minus the `os.tag != .windows`
    /// term, which is implicit: this body is the non-Windows arm).
    const signal_handlers_supported =
        std.debug.have_segfault_handling_support and
        std.debug.cpu_context.Native != noreturn;

    /// Whether hardware-fault interception is wired on this target. The
    /// `runtime.zig` call site reads this to decide whether to install the
    /// handler at startup; it is the seam-level generalization of the
    /// prior `zap_signal_handlers_supported` gate.
    pub const supports_fault_handlers: bool = signal_handlers_supported;

    var signal_handlers_installed: bool = false;

    /// The `SA_SIGINFO` handler installed for every hardware-fault signal.
    /// Async-signal-safe: reads the saved CPU context, captures a backtrace
    /// from the faulting frame, and routes to the runtime's shared crash
    /// sink (`crashFromFault`), which terminates via `abortProcess`. The
    /// double-fault observe-without-claim happens in `crashFromFault`, but
    /// a report already in progress is short-circuited HERE (before the
    /// context read/unwind, which can themselves fault) — a verbatim lift
    /// of the runtime's prior `zapSignalHandler`.
    fn faultSignalHandler(sig: std.posix.SIG, info: *const std.posix.siginfo_t, ctx_ptr: ?*anyopaque) callconv(.c) noreturn {
        _ = info;

        // A report is already underway: this signal interrupted the crash
        // printer (or a sibling fatal signal beat it here). Divert to the
        // minimal abort BEFORE the context read/unwind. `@atomicLoad` (not
        // a claiming RMW) so we observe-without-claiming; the single claim
        // stays in `crashFromFault`.
        if (crashReportInProgress()) doubleFaultAbort();

        const kind = signalKind(sig);
        const message = signalMessage(sig);

        if (comptime signal_handlers_supported) {
            if (std.debug.cpu_context.fromPosixSignalContext(ctx_ptr)) |cpu_ctx| {
                // `fromPosixSignalContext` returns a by-value
                // `cpu_context.Native`; bind it so the unwinder can take
                // its address. The PC seeds the first frame, so the trace
                // begins at the faulting instruction, not this handler.
                const ctx_local = cpu_ctx;
                const bt = captureFaultBacktrace(&ctx_local);
                crashFromFault(kind, message, bt);
            }
        }

        // No usable CPU context (extraction failed): still emit the
        // unified header so the fault is reported in the Zap format, just
        // without a symbolized backtrace.
        crashFromFault(kind, message, emptyBacktrace());
    }

    /// Install the `SA_SIGINFO` Zap crash handler for the hardware-fault
    /// signals (SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGTRAP). Idempotent and a
    /// comptime no-op on targets that cannot unwind a signal context.
    /// `SA_ONSTACK` so a stack-overflow SIGSEGV is handled on the alternate
    /// signal stack; `SA_RESETHAND` as defense-in-depth behind the
    /// runtime's explicit `crash_report_in_progress` double-fault guard. A
    /// verbatim lift of the runtime's prior `installZapSignalHandlers`.
    pub fn installCrashHandlers() void {
        if (comptime !signal_handlers_supported) return;
        if (signal_handlers_installed) return;
        signal_handlers_installed = true;

        const act: std.posix.Sigaction = .{
            .handler = .{ .sigaction = faultSignalHandler },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.SIGINFO | std.posix.SA.RESETHAND | std.posix.SA.ONSTACK,
        };
        std.posix.sigaction(.SEGV, &act, null);
        std.posix.sigaction(.BUS, &act, null);
        std.posix.sigaction(.FPE, &act, null);
        std.posix.sigaction(.ILL, &act, null);
        std.posix.sigaction(.TRAP, &act, null);
    }

    /// Phase B per-test hard timeout: arm (or, with 0, cancel) a `SIGALRM`
    /// `seconds` from now. SIGALRM's default action terminates the process, so
    /// a hung test that never returns still dies — and because the test's
    /// `##ZEST-BEGIN` marker was already flushed, the supervisor running the
    /// binary under `--supervised` sees an unterminated ordinal and isolates it
    /// via the SAME crash-resume path as a `@panic`/fault. POSIX-only
    /// (Darwin/Linux, the `signal_handlers_supported` gate); a no-op elsewhere,
    /// where the in-process `check_timeout` still catches slow-but-returning
    /// tests.
    pub fn alarmSeconds(seconds: u32) void {
        if (comptime !signal_handlers_supported) return;
        _ = std.c.alarm(@intCast(seconds));
    }

    /// The program's own Mach-O header, and how far the system moved the
    /// program from the addresses in its file. dyld's first image need not be
    /// the program: a library that `DYLD_INSERT_LIBRARIES` names comes before
    /// it. The C library knows the program's header. The symbol
    /// `_mh_execute_header` is no help, because std defines a dummy of that name
    /// and the program's own references find the dummy.
    const DarwinProgram = struct {
        header: *const std.macho.mach_header_64,
        slide: usize,

        fn find() ?DarwinProgram {
            const c = struct {
                extern "c" fn _NSGetMachExecuteHeader() *const std.macho.mach_header_64;
            };
            const header = c._NSGetMachExecuteHeader();
            if (header.magic != std.macho.MH_MAGIC_64) return null;
            var program: DarwinProgram = .{ .header = header, .slide = 0 };
            var segments = program.segmentIterator();
            while (segments.next()) |segment| {
                // The segment that begins with the header.
                if (!std.mem.eql(u8, segment.segName(), "__TEXT")) continue;
                program.slide = @intFromPtr(header) -% @as(usize, @intCast(segment.vmaddr));
                return program;
            }
            return null;
        }

        fn segmentIterator(program: DarwinProgram) SegmentIterator {
            return .{
                .command_address = @intFromPtr(program.header) + @sizeOf(std.macho.mach_header_64),
                .commands_left = program.header.ncmds,
            };
        }

        const SegmentIterator = struct {
            command_address: usize,
            commands_left: u32,

            fn next(iterator: *SegmentIterator) ?std.macho.segment_command_64 {
                while (iterator.commands_left != 0) {
                    const address = iterator.command_address;
                    const command = @as(*align(1) const std.macho.load_command, @ptrFromInt(address)).*;
                    iterator.command_address += command.cmdsize;
                    iterator.commands_left -= 1;
                    if (command.cmd != .SEGMENT_64) continue;
                    return @as(*align(1) const std.macho.segment_command_64, @ptrFromInt(address)).*;
                }
                return null;
            }
        };
    };

    // ---- Traced-heap root queries (P0-09 root provider) -------------------
    //
    // A tracing collector bounds its stack scan by the exact segment of the
    // stack its execution context runs on, and scans every writable segment
    // of the main image. These two queries answer both for the calling
    // thread and the main image. A failed query is a typed failure (null),
    // never a substituted stack pointer: the pre-P0-09 collector fell back to
    // the current SP, which silently dropped every root above it (T3). The
    // OS answers are parsed by pure functions so every failure branch is
    // testable without libc interposition.

    /// The exact segment `[low, high)` of the calling thread's stack, or null
    /// when this target has no query (`caps.supports_thread_stack_bounds`) or
    /// the query fails. Darwin: `pthread_get_stackaddr_np` (the high end) and
    /// `pthread_get_stacksize_np`. Linux with glibc or musl:
    /// `pthread_getattr_np` and `pthread_attr_getstack` (the low end and the
    /// size). The main thread's stack grows, and the segment holds all that it
    /// may become.
    pub fn threadStackSegment() ?AbiV1.ZapRootRangeV1 {
        if (comptime !caps.supports_thread_stack_bounds) return null;
        var stack_marker: u8 = 0;
        std.mem.doNotOptimizeAway(&stack_marker);
        const stack_pointer = @intFromPtr(&stack_marker);
        if (comptime builtin.target.os.tag.isDarwin()) {
            const c = struct {
                extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) ?*anyopaque;
                extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) usize;
            };
            const thread = std.c.pthread_self();
            const stack_high: usize = if (c.pthread_get_stackaddr_np(thread)) |high| @intFromPtr(high) else 0;
            return segmentFromDarwinStack(stack_high, c.pthread_get_stacksize_np(thread), stack_pointer);
        }
        const c = struct {
            extern "c" fn pthread_getattr_np(thread: std.c.pthread_t, attributes: *std.c.pthread_attr_t) c_int;
            extern "c" fn pthread_attr_getstack(attributes: *const std.c.pthread_attr_t, stack_low: *?*anyopaque, stack_size: *usize) c_int;
        };
        var attributes: std.c.pthread_attr_t = undefined;
        const attributes_status = c.pthread_getattr_np(std.c.pthread_self(), &attributes);
        if (attributes_status != 0) return segmentFromPthreadAttributes(attributes_status, 0, 0, stack_pointer);
        defer _ = std.c.pthread_attr_destroy(&attributes);
        var stack_low: ?*anyopaque = null;
        var stack_size: usize = 0;
        const stack_status = c.pthread_attr_getstack(&attributes, &stack_low, &stack_size);
        const low_address: usize = if (stack_low) |low| @intFromPtr(low) else 0;
        const segment = segmentFromPthreadAttributes(stack_status, low_address, stack_size, stack_pointer) orelse return null;
        if (comptime !builtin.target.abi.isMusl()) return segment;
        // Every other thread has all of its stack from the start.
        if (std.os.linux.gettid() != std.os.linux.getpid()) return segment;
        const limit = std.posix.getrlimit(.STACK) catch return null;
        return fullyGrownStack(segment, limit.cur);
    }

    /// The segment of a main thread's stack that may grow to `limit` bytes.
    /// musl reports `mapped`, the part that is mapped now; glibc looks at the
    /// limit itself. Without a limit the stack may grow until it meets another
    /// mapping, wherever that will be.
    pub fn fullyGrownStack(mapped: AbiV1.ZapRootRangeV1, limit: u64) AbiV1.ZapRootRangeV1 {
        const lowest = std.heap.page_size_min;
        const grown_low = if (limit < mapped.high - lowest) mapped.high - @as(usize, @intCast(limit)) else lowest;
        return .{ .low = @min(mapped.low, grown_low), .high = mapped.high };
    }

    /// Parse the linux thread-stack query: `query_status` is the
    /// `pthread_getattr_np`/`pthread_attr_getstack` result, `stack_low` and
    /// `stack_size` what `pthread_attr_getstack` reported. Null on a failed
    /// query, a missing low address, an empty or wrapping segment, or a
    /// segment that does not hold `stack_pointer`.
    pub fn segmentFromPthreadAttributes(query_status: c_int, stack_low: usize, stack_size: usize, stack_pointer: usize) ?AbiV1.ZapRootRangeV1 {
        if (query_status != 0) return null;
        if (stack_low == 0 or stack_size == 0) return null;
        const stack_high = std.math.add(usize, stack_low, stack_size) catch return null;
        return segmentHoldingStackPointer(stack_low, stack_high, stack_pointer);
    }

    /// Parse the darwin thread-stack query: `stack_high` is what
    /// `pthread_get_stackaddr_np` reported (the HIGH end of the stack) and
    /// `stack_size` what `pthread_get_stacksize_np` reported. Null on a
    /// missing base, an empty segment, a base below the size, or a segment
    /// that does not hold `stack_pointer`.
    pub fn segmentFromDarwinStack(stack_high: usize, stack_size: usize, stack_pointer: usize) ?AbiV1.ZapRootRangeV1 {
        if (stack_high == 0 or stack_size == 0) return null;
        const stack_low = std.math.sub(usize, stack_high, stack_size) catch return null;
        return segmentHoldingStackPointer(stack_low, stack_high, stack_pointer);
    }

    fn segmentHoldingStackPointer(stack_low: usize, stack_high: usize, stack_pointer: usize) ?AbiV1.ZapRootRangeV1 {
        if (stack_pointer < stack_low or stack_pointer >= stack_high) return null;
        return .{ .low = stack_low, .high = stack_high };
    }

    /// Every writable segment of the main image, written into `buffer`, or
    /// null when this target has no walk (`caps.supports_image_global_ranges`),
    /// the walk fails or misses the runtime's own globals, or `buffer` is too
    /// small. Darwin: the program's Mach-O `LC_SEGMENT_64` commands whose
    /// initial protection grants write (`DarwinProgram`). Linux with glibc or
    /// musl: the main object's `PT_LOAD` program headers with `PF_W`, from the
    /// first object `dl_iterate_phdr` visits (the main program), at its load
    /// bias.
    pub fn imageWritableRanges(buffer: []AbiV1.ZapRootRangeV1) ?[]AbiV1.ZapRootRangeV1 {
        if (comptime !caps.supports_image_global_ranges) return null;
        if (comptime builtin.target.os.tag.isDarwin()) {
            const program = DarwinProgram.find() orelse return null;
            var count: usize = 0;
            var segments = program.segmentIterator();
            while (segments.next()) |segment| {
                if (!segment.initprot.WRITE or segment.vmsize == 0) continue;
                if (count == buffer.len) return null;
                const segment_low = @as(usize, @intCast(segment.vmaddr)) +% program.slide;
                buffer[count] = .{ .low = segment_low, .high = segment_low +% @as(usize, @intCast(segment.vmsize)) };
                count += 1;
            }
            return rangesHolding(buffer[0..count], @intFromPtr(&image_walk_witness));
        }
        const MainObjectWalk = struct {
            ranges: []AbiV1.ZapRootRangeV1,
            count: usize = 0,
            visited: bool = false,
            overflowed: bool = false,

            /// `dl_iterate_phdr` visits the main program first: record its
            /// writable loadable segments and stop (non-zero ends the walk).
            fn visit(info: *std.c.dl_phdr_info, info_size: usize, data: ?*anyopaque) callconv(.c) c_int {
                _ = info_size;
                const walk: *@This() = @ptrCast(@alignCast(data.?));
                walk.visited = true;
                for (info.phdr[0..info.phnum]) |program_header| {
                    if (program_header.type != .LOAD or !program_header.flags.W or program_header.memsz == 0) continue;
                    if (walk.count == walk.ranges.len) {
                        walk.overflowed = true;
                        return 1;
                    }
                    const segment_low = @as(usize, @intCast(info.addr)) +% @as(usize, @intCast(program_header.vaddr));
                    walk.ranges[walk.count] = .{ .low = segment_low, .high = segment_low +% @as(usize, @intCast(program_header.memsz)) };
                    walk.count += 1;
                }
                return 1;
            }
        };
        var walk: MainObjectWalk = .{ .ranges = buffer };
        _ = std.c.dl_iterate_phdr(MainObjectWalk.visit, &walk);
        if (!walk.visited or walk.overflowed) return null;
        return rangesHolding(buffer[0..walk.count], @intFromPtr(&image_walk_witness));
    }

    /// A writable global of the runtime, which a walk over the program's
    /// writable segments must come across.
    var image_walk_witness: u8 = 0;

    /// The result of a walk, or null when it does not hold the program's global
    /// at `witness_address`: the walk then saw another image or none at all, and
    /// a collector would free what only the program's globals refer to.
    pub fn rangesHolding(ranges: []AbiV1.ZapRootRangeV1, witness_address: usize) ?[]AbiV1.ZapRootRangeV1 {
        for (ranges) |range| {
            if (range.low <= witness_address and witness_address < range.high) return ranges;
        }
        return null;
    }
    // ZAP_RUNTIME_OS_BODY_END posix
};

// Standalone stub for the root-provider range type the spliced body names.
// Inside the embedded runtime the body sees `runtime.zig`'s `AbiV1`; the splice
// never sees this stub (it lives outside the sentinels).
const AbiV1 = struct {
    pub const ZapRootRangeV1 = extern struct { low: usize, high: usize };
};

// The standalone test build needs the `loadLinuxCmdline` symbol and its
// backing state to exist so `Backend.argv` type-checks. Inside the
// embedded runtime these are already defined (the runtime owns the
// `/proc/self/cmdline` cache); the splice references the runtime's
// copies and never sees the stubs below (they live outside the
// sentinels). They are deliberately minimal — the production
// implementation is in `runtime.zig`.
var linux_cmdline_ptrs: [1][*:0]const u8 = undefined;
var linux_cmdline_argc: usize = 0;
fn loadLinuxCmdline() void {
    linux_cmdline_argc = 0;
}

// Standalone stubs for the crash-handler seam↔runtime contract. The spliced
// body (between the BODY sentinels) calls back into these `runtime.zig`
// top-level symbols — the portable crash-report sink, the double-fault guard,
// and the `Backtrace` capture primitive — which are all in scope where the
// body is spliced. For the standalone type-check build (`zig build test`
// compiling this file via `Backend = struct{}`) the same names must exist, so
// these minimal stubs stand in; the splice never sees them (they live outside
// the sentinels). The production implementations are in `runtime.zig`.
const StubBacktrace = extern struct { addresses: [1]usize, len: usize };
fn crashReportInProgress() bool {
    return false;
}
fn doubleFaultAbort() noreturn {
    std.c._exit(137);
}
fn captureFaultBacktrace(ctx: std.debug.CpuContextPtr) StubBacktrace {
    _ = ctx;
    return .{ .addresses = undefined, .len = 0 };
}
fn emptyBacktrace() StubBacktrace {
    return .{ .addresses = undefined, .len = 0 };
}
fn crashFromFault(kind: []const u8, message: []const u8, bt: StubBacktrace) noreturn {
    _ = kind;
    _ = message;
    _ = bt;
    std.c._exit(1);
}

test "posix backend caps describe a POSIX target" {
    // POSIX always has signals and termios; console handles are fds.
    try std.testing.expect(Backend.caps.supports_signals);
    try std.testing.expect(Backend.caps.supports_termios);
    try std.testing.expectEqual(std.posix.fd_t, Backend.caps.console_handle);
}

test "posix backend nowNanos is monotonic-ish and non-zero" {
    // A wall clock read should be far above zero on any real host.
    const t = Backend.nowNanos();
    try std.testing.expect(t > 0);
}

test "posix backend reports the traced-heap root queries per OS (P0-09)" {
    try std.testing.expect(Backend.caps.rootQueriesAvailable(.macos, .none));
    try std.testing.expect(Backend.caps.rootQueriesAvailable(.linux, .gnu));
    try std.testing.expect(Backend.caps.rootQueriesAvailable(.linux, .musl));
    try std.testing.expect(!Backend.caps.rootQueriesAvailable(.linux, .none));
    try std.testing.expect(!Backend.caps.rootQueriesAvailable(.freestanding, .none));
    try std.testing.expect(!Backend.caps.rootQueriesAvailable(.freebsd, .none));
    const host = Backend.caps.rootQueriesAvailable(builtin.target.os.tag, builtin.target.abi);
    try std.testing.expectEqual(host, Backend.caps.supports_thread_stack_bounds);
    try std.testing.expectEqual(host, Backend.caps.supports_image_global_ranges);
}

// P0-09 R2 (spec `p0-09-spec.md` §5.2, §7.4): the thread-stack query's results
// are parsed by pure functions, so every failure branch is a typed failure
// (null) and never a substituted stack pointer — the silent fallback the
// pre-P0-09 collector took (T3). Every linux and darwin branch runs on any
// host, because the parsers take the query's answers as arguments.
test "P0-09 runtime_os: a thread-stack query failure is a typed failure and never a substituted stack pointer" {
    const page: usize = 0x4000;
    const stack_low: usize = 0x7000_0000;
    const stack_size: usize = 8 * 1024 * 1024;
    const inside = stack_low + stack_size - page;

    // Linux `pthread_getattr_np` + `pthread_attr_getstack`: the low address
    // and the size.
    const linux_segment = Backend.segmentFromPthreadAttributes(0, stack_low, stack_size, inside) orelse
        return error.ValidLinuxSegmentRejected;
    try std.testing.expectEqual(stack_low, linux_segment.low);
    try std.testing.expectEqual(stack_low + stack_size, linux_segment.high);
    try std.testing.expect(Backend.segmentFromPthreadAttributes(1, stack_low, stack_size, inside) == null); // query failed
    try std.testing.expect(Backend.segmentFromPthreadAttributes(0, 0, stack_size, inside) == null); // no low address
    try std.testing.expect(Backend.segmentFromPthreadAttributes(0, stack_low, 0, inside) == null); // empty segment
    try std.testing.expect(Backend.segmentFromPthreadAttributes(0, std.math.maxInt(usize) - page, stack_size, inside) == null); // wraps
    try std.testing.expect(Backend.segmentFromPthreadAttributes(0, stack_low, stack_size, stack_low - page) == null); // SP below
    try std.testing.expect(Backend.segmentFromPthreadAttributes(0, stack_low, stack_size, stack_low + stack_size) == null); // SP at the exclusive end

    // Darwin `pthread_get_stackaddr_np` (the HIGH end) +
    // `pthread_get_stacksize_np`.
    const stack_high = stack_low + stack_size;
    const darwin_segment = Backend.segmentFromDarwinStack(stack_high, stack_size, inside) orelse
        return error.ValidDarwinSegmentRejected;
    try std.testing.expectEqual(stack_low, darwin_segment.low);
    try std.testing.expectEqual(stack_high, darwin_segment.high);
    try std.testing.expect(Backend.segmentFromDarwinStack(0, stack_size, inside) == null); // no base
    try std.testing.expect(Backend.segmentFromDarwinStack(stack_high, 0, inside) == null); // empty segment
    try std.testing.expect(Backend.segmentFromDarwinStack(page, stack_size, inside) == null); // base below size
    try std.testing.expect(Backend.segmentFromDarwinStack(stack_high, stack_size, stack_high) == null); // SP at the exclusive end
    try std.testing.expect(Backend.segmentFromDarwinStack(stack_high, stack_size, stack_low - page) == null); // SP below
}

/// A writable global the live root-query cell looks for in the image ranges.
var p009_writable_global_probe: usize = 0x5a5a_5a5a;

const LiveStackSegmentProbe = struct {
    segment: ?AbiV1.ZapRootRangeV1 = null,
    stack_pointer: usize = 0,

    fn run(probe: *LiveStackSegmentProbe) void {
        var stack_marker: u8 = 0;
        std.mem.doNotOptimizeAway(&stack_marker);
        probe.stack_pointer = @intFromPtr(&stack_marker);
        probe.segment = Backend.threadStackSegment();
    }
};

// P0-09 (spec §5.2): the live queries on this host. The calling thread's
// segment holds its stack pointer, a second thread gets its own segment, and
// the image ranges hold a writable global but not code.
test "P0-09 runtime_os: the host's thread-stack segment holds the caller and the image ranges hold its writable globals" {
    if (comptime !Backend.caps.supports_thread_stack_bounds) return error.SkipZigTest;
    var main_probe = LiveStackSegmentProbe{};
    main_probe.run();
    const main_segment = main_probe.segment orelse return error.ThreadStackSegmentUnavailable;
    try std.testing.expect(main_segment.low <= main_probe.stack_pointer and main_probe.stack_pointer < main_segment.high);

    var thread_probe = LiveStackSegmentProbe{};
    const thread = try std.Thread.spawn(.{}, LiveStackSegmentProbe.run, .{&thread_probe});
    thread.join();
    const thread_segment = thread_probe.segment orelse return error.ThreadStackSegmentUnavailable;
    try std.testing.expect(thread_segment.low <= thread_probe.stack_pointer and thread_probe.stack_pointer < thread_segment.high);
    // Two live threads' stacks never overlap.
    try std.testing.expect(thread_segment.high <= main_segment.low or main_segment.high <= thread_segment.low);

    var buffer: [16]AbiV1.ZapRootRangeV1 = undefined;
    const ranges = Backend.imageWritableRanges(&buffer) orelse return error.ImageWritableRangesUnavailable;
    try std.testing.expect(ranges.len > 0);
    const global_address = @intFromPtr(&p009_writable_global_probe);
    const code_address = @intFromPtr(&Backend.nowNanos);
    var global_covered = false;
    for (ranges) |range| {
        try std.testing.expect(range.low < range.high);
        if (range.low <= global_address and global_address < range.high) global_covered = true;
        try std.testing.expect(!(range.low <= code_address and code_address < range.high));
    }
    try std.testing.expect(global_covered);
    // A buffer too small for every segment is a failure, never a truncation.
    try std.testing.expect(Backend.imageWritableRanges(buffer[0 .. ranges.len - 1]) == null);
}

/// Uses `remaining` more pages of stack. Returns whether `segment` holds the
/// deepest one.
noinline fn segmentHoldsStackBelow(segment: AbiV1.ZapRootRangeV1, remaining: usize) bool {
    var page: [4096]u8 = undefined;
    page[0] = 0;
    std.mem.doNotOptimizeAway(&page);
    if (remaining != 0) return segmentHoldsStackBelow(segment, remaining - 1);
    return segment.low <= @intFromPtr(&page) and @intFromPtr(&page) < segment.high;
}

// The runtime asks for the image thread's segment once, at startup, and the
// thread's stack grows after that. musl's answer ends where the stack ends at
// the moment of the question, glibc's where the stack may end.
test "P0-09 runtime_os: the main thread's segment holds its stack at any later depth" {
    if (comptime !Backend.caps.supports_thread_stack_bounds) return error.SkipZigTest;
    const segment = Backend.threadStackSegment() orelse return error.ThreadStackSegmentUnavailable;
    try std.testing.expect(segmentHoldsStackBelow(segment, 0));
    try std.testing.expect(segmentHoldsStackBelow(segment, 512));

    const mapped: AbiV1.ZapRootRangeV1 = .{ .low = 0x7000_0000, .high = 0x7002_0000 };
    const limited = Backend.fullyGrownStack(mapped, 8 * 1024 * 1024);
    try std.testing.expectEqual(mapped.high - 8 * 1024 * 1024, limited.low);
    try std.testing.expectEqual(mapped.high, limited.high);
    // The limit was lowered after the stack had grown.
    try std.testing.expectEqual(mapped.low, Backend.fullyGrownStack(mapped, 4096).low);
    // No limit (`RLIM_INFINITY`), and one beyond the address space.
    try std.testing.expectEqual(std.heap.page_size_min, Backend.fullyGrownStack(mapped, std.math.maxInt(u64)).low);
    try std.testing.expectEqual(std.heap.page_size_min, Backend.fullyGrownStack(mapped, mapped.high).low);
}

test "P0-09 runtime_os: a walk that misses the runtime's own globals is a failure" {
    var ranges = [_]AbiV1.ZapRootRangeV1{ .{ .low = 0x1000, .high = 0x2000 }, .{ .low = 0x5000, .high = 0x6000 } };
    try std.testing.expectEqual(2, (Backend.rangesHolding(&ranges, 0x5000) orelse return error.WalkRejected).len);
    // Another image's segments.
    try std.testing.expect(Backend.rangesHolding(&ranges, 0x2000) == null);
    // A walk that found nothing.
    try std.testing.expect(Backend.rangesHolding(ranges[0..0], 0x1000) == null);
}

// `scripts/remote.sh mac kernel` runs this file's tests with an inserted
// library too, which dyld loads before the program.
test "P0-09 runtime_os: the image slide is the program's own" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;
    const program = std.c._dyld_get_image_header_containing_address(@ptrCast(&Backend.nowNanos)) orelse
        return error.ProgramHeaderUnavailable;
    // In the file, a program begins right after the 4 GiB that it keeps
    // unmapped.
    try std.testing.expectEqual(0x1_0000_0000, @intFromPtr(program) - Backend.imageSlide());
}
