//! Process lifecycle: module-level atomics, the in-place exec coordinator, and
//! the signal self-pipe (POSIX signals routed through a self-pipe so the event
//! loop dispatches without handler reentrancy). Config reloads (SIGHUP) are
//! separate from re-exec.

const std = @import("std");
const log = std.log.scoped(.process);
const builtin = @import("builtin");
const spawn = @import("spawn");

/// Set to false by SIGTERM/SIGINT to break the main event loop.
pub var running = std.atomic.Value(bool).init(true);

/// Set by SIGHUP or the `reload_config` keybinding; consumed by `consumeReload`.
var should_reload = std.atomic.Value(bool).init(false);

/// Write end of the signal self-pipe (owned by `setup`), registered so
/// `reload()` can wake the event loop out of poll.
var signal_write_fd: std.posix.fd_t = -1;

/// Byte `reload()`/`wake()` write to poke the event loop; pure wake token, the
/// drain dispatches from the real-signal bitmap so no value collides.
const wake_byte: u8 = 0xff;

pub fn setSignalWriteFd(fd: std.posix.fd_t) void {
    signal_write_fd = fd;
}

/// Writes the wake byte if the pipe is registered. Lossy by design: the event
/// loop polls its flags every iteration, so a lost byte costs one poll timeout.
fn writeWakeByte() void {
    if (signal_write_fd >= 0)
        _ = std.os.linux.write(signal_write_fd, &[_]u8{wake_byte}, 1);
}

pub fn quit() void {
    running.store(false, .release);
}

/// Signals the event loop to reload the user config. Safe from any thread.
pub fn reload() void {
    if (!should_reload.swap(true, .acq_rel)) writeWakeByte();
}

pub fn wake() void {
    writeWakeByte();
}

pub fn consumeReload() bool {
    return should_reload.swap(false, .acq_rel);
}

// libc bindings for execv/setenv. execv (not execvp) is deliberate: we hand it
// the absolute self path and inherit the environ carrying DISPLAY/HANA_RESTORE.
const c = @import("c_libc");

/// c_allocator-owned, NUL-terminated copy of `src`, or die: the X connection
/// is already closed, so ending the session is all that is left.
fn mustDupeZ(src: []const u8, what: []const u8) [:0]const u8 {
    return std.heap.c_allocator.dupeSentinel(u8, src, 0) catch {
        log.err("restart: out of memory copying {s}", .{what});
        std.process.exit(1);
    };
}

/// Null-terminated `/proc/self/exe` path for re-exec; process-lifetime.
var exec_path_z: ?[:0]const u8 = null;

var should_reexec = std.atomic.Value(bool).init(false);

/// Resolves the binary to exec on re-exec (readLink of `/proc/self/exe`),
/// one-shot at startup before any request can arrive.
pub fn init() void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.os.linux.readlinkat(std.os.linux.AT.FDCWD, "/proc/self/exe", &buf, buf.len);
    // readlinkat returns exactly buf.len (errno SUCCESS) when truncated; a full
    // buffer must count as unresolvable so execv never receives a cut-off path.
    if (std.posix.errno(n) != .SUCCESS or n == buf.len) {
        log.warn("restart: readlink /proc/self/exe failed or truncated; in-place re-exec disabled", .{});
        exec_path_z = null;
    } else {
        exec_path_z = std.heap.c_allocator.dupeSentinel(u8, buf[0..n], 0) catch null;
    }
}

/// Unconditional re-exec (`reload_hana` / SIGUSR1).
pub fn requestReexec() void {
    should_reexec.store(true, .release);
    wake();
}

/// Atomic, mirrors consumeReload: true exactly once per request. Consumed by
/// the event loop AFTER consumeReload.
pub fn consumeReexec() bool {
    return should_reexec.swap(false, .acq_rel);
}

/// Env vars carrying the re-exec hand-off. Writer (`execNext`) and reader
/// (boot, via `restorePathFromEnv`) must agree on these names exactly.
pub const restore_env = "HANA_RESTORE";
pub const config_dir_env = "HANA_CONFIG_DIR";

/// The restore path a previous instance handed over, or null on cold boot.
/// Borrowed from the environ -- do not free or retain past adoption.
pub fn restorePathFromEnv() ?[*:0]const u8 {
    return std.c.getenv(restore_env);
}

/// The complete re-exec hand-off.
pub const Handoff = struct {
    self_path: [:0]const u8,
    restore_path: []const u8,
    /// Frozen last-good config dir, or null when no user config was ever loaded.
    config_snapshot: ?[:0]const u8 = null,
};

pub fn currentHandoff(restore_path: []const u8, config_snapshot: ?[:0]const u8) ?Handoff {
    const self_path = exec_path_z orelse return null;
    return .{
        .self_path = self_path,
        .restore_path = restore_path,
        .config_snapshot = config_snapshot,
    };
}

/// Execs `self_path` IN PLACE, inheriting environ/DISPLAY. Never returns.
/// MUST run only after the X connection is closed: a live inherited fd would
/// keep the old client's root grab alive (BadAccess on reconnect).
/// Deliberately NO fork: the pid/parent identity must survive so the startx
/// session chain stays unbroken.
pub fn execNext(handoff: Handoff) noreturn {
    const self_z = handoff.self_path;
    const restore_z = mustDupeZ(handoff.restore_path, "restore path");
    if (c.setenv(restore_env, restore_z, 1) != 0) {
        log.err("restart: setenv failed", .{});
        std.process.exit(1);
    }
    if (handoff.config_snapshot) |snap_z| {
        if (c.setenv(config_dir_env, snap_z, 1) != 0) {
            log.err("restart: setenv failed for config snapshot", .{});
            std.process.exit(1);
        }
    }
    _ = c.execv(self_z, @ptrCast(&[_:null]?[*:0]const u8{ self_z, null }));
    log.err("restart: execv failed", .{});
    std.process.exit(1);
}

const pipe_read = 0;
const pipe_write = 1;
const drain_buf_size: usize = 16;
var signal_pipe: [2]std.posix.fd_t = .{ -1, -1 };

// Alternate-signal-stack backing for the SA.ONSTACK SIGUSR2 handler: 64 KiB,
// static (no allocator in signal context), align(16) for the kernel ABI.
var alt_stack_mem: [64 * 1024]u8 align(16) = undefined;

// Async-signal-safe pending-signal bitmap. The pipe byte is only a WAKE TOKEN:
// signal state rides on this bitmap because a full pipe can discard a byte.
var pending_signals: std.atomic.Value(u64) = .init(0);

fn signalHandler(signo: std.posix.SIG) callconv(.c) void {
    // Clamp past-63 signal numbers rather than panic in signal context.
    const bit: u6 = @intCast(@min(@backingInt(signo), 63));
    _ = pending_signals.fetchOr(@as(u64, 1) << bit, .release);
    writeWakeToken();
}

const wake_token: u8 = 1;

/// Async-signal-safe, non-blocking write of the wake token. EAGAIN needs no
/// recovery: a full pipe already holds an unconsumed token.
fn writeWakeToken() void {
    const wfd = signal_pipe[pipe_write];
    const rc: isize = @bitCast(std.os.linux.write(wfd, &[_]u8{wake_token}, 1));
    if (rc <= 0) return;
}

var backtrace_in_progress = std.atomic.Value(bool).init(false);

// SIGUSR2: live diagnostic. Dumps the interrupted main thread's stack straight
// to stderr; trigger with `kill -USR2 <pid>`. No pipe byte: the point is to work
// when the event loop itself is wedged.
//
// ASYNC-SIGNAL-SAFETY: only raw write(2) on stack buffers plus a bounded walk of
// the interrupted thread's own frame chain. No locks, allocator, or symbolization.
fn handleBacktraceRequest(
    sig: std.posix.SIG,
    info: *const std.posix.siginfo_t,
    ctx_ptr: ?*anyopaque,
) callconv(.c) void {
    _ = sig;
    _ = info;
    if (backtrace_in_progress.swap(true, .acq_rel)) return;
    defer backtrace_in_progress.store(false, .release);

    const fd = std.posix.STDERR_FILENO;
    writeLiteral(fd, "hana: SIGUSR2 backtrace of interrupted main thread (raw addresses):\n");

    const opt_ctx: ?std.debug.cpu_context.Native =
        std.debug.cpu_context.fromPosixSignalContext(ctx_ptr);
    if (opt_ctx) |*ctx| {
        writePcLine(fd, 0, ctx.getPc());
        if (builtin.cpu.arch == .x86_64) {
            // Frame-pointer walk over the interrupted stack: chains grow upward
            // from rsp, so bound reads to rsp..rsp+span.
            const span: usize = 8 << 20;
            const frame_stride: usize = 16;
            const frame_alignment: usize = 8;
            const max_depth: usize = 96;
            const lo = ctx.gprs.get(.rsp);
            const hi = lo +| span;
            var rbp = ctx.getFp();
            var depth: usize = 0;
            while (rbp >= lo and
                rbp +| frame_stride <= hi and
                (rbp & (frame_alignment - 1)) == 0 and
                depth < max_depth)
            {
                const next: usize = @as(*align(8) const usize, @ptrFromInt(rbp)).*;
                const ret: usize = @as(*align(8) const usize, @ptrFromInt(rbp +| 8)).*;
                if (!(next > rbp and
                    next +| frame_stride <= hi and
                    (next & (frame_alignment - 1)) == 0)) break;
                rbp = next;
                depth += 1;
                writePcLine(fd, depth, ret);
            }
        } else {
            writeLiteral(fd, "  (frame-pointer walk not implemented for this architecture)\n");
        }
    } else {
        writeLiteral(fd, "  (no ucontext available; interrupted frames unrecoverable)\n");
    }
}

fn writeLiteral(fd: std.posix.fd_t, s: []const u8) void {
    _ = std.os.linux.write(fd, s.ptr, s.len);
}

/// Async-signal-safe frame line: "  #<depth> 0x<16 hex>\n" via stack-local
/// formatting plus one raw write(2).
fn writePcLine(fd: std.posix.fd_t, depth: usize, addr: usize) void {
    const hex = "0123456789abcdef";
    var buf: [8 + 16 + 1]u8 = undefined;
    buf[0] = ' ';
    buf[1] = ' ';
    buf[2] = '#';
    buf[3] = @as(u8, '0') + @as(u8, @intCast(depth / 10));
    buf[4] = @as(u8, '0') + @as(u8, @intCast(depth % 10));
    buf[5] = ' ';
    buf[6] = '0';
    buf[7] = 'x';
    var rest = addr;
    var i = buf.len - 2;
    while (i >= 8) : (i -= 1) {
        buf[i] = hex[rest & 0xf];
        rest >>= 4;
    }
    buf[buf.len - 1] = '\n';
    _ = std.os.linux.write(fd, &buf, buf.len);
}

fn setupBacktraceHandler() void {
    const sa: std.posix.Sigaction = .{
        .handler = .{ .sigaction = handleBacktraceRequest },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.SIGINFO | std.posix.SA.RESTART | std.posix.SA.ONSTACK,
    };
    std.posix.sigaction(std.posix.SIG.USR2, &sa, null);
}

/// The signals that get the self-pipe handler. SIGCHLD is reaped in
/// dispatchSignal; the rest control the event loop.
const handled_signals = [_]std.posix.SIG{
    std.posix.SIG.HUP,
    std.posix.SIG.TERM,
    std.posix.SIG.INT,
    std.posix.SIG.CHLD,
    std.posix.SIG.USR1,
};

/// What `setup` installs, as DATA with no side effects, so `plan` is pure and
/// testable without installing real dispositions.
pub const Plan = struct {
    handled: []const std.posix.SIG,
    ignored: std.posix.SIG,
};

pub fn plan() Plan {
    return .{ .handled = &handled_signals, .ignored = std.posix.SIG.PIPE };
}

pub fn setup() !void {
    signal_pipe = try spawn.makePipe();
    errdefer deinit();
    setSignalWriteFd(signal_pipe[pipe_write]);
    try install(plan());
}

/// Performs the side effects `p` describes: the only function here that mutates
/// process-wide signal state.
fn install(p: Plan) !void {
    const sa: std.posix.Sigaction = .{
        .handler = .{ .handler = signalHandler },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    for (p.handled) |sig| std.posix.sigaction(sig, &sa, null);

    // SIGPIPE: ignore it. The spawn engine deliberately writes into an
    // early-closed pipe end; default disposition would SIGPIPE-kill the WM.
    std.posix.sigaction(p.ignored, &.{
        .handler = .{ .handler = @ptrFromInt(1) }, // SIG_IGN
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);

    // Alternate stack before any ONSTACK handler: the backtrace handler runs on
    // it and without one would run on the possibly corrupted stack it diagnoses.
    const ss: std.posix.stack_t = .{ .sp = &alt_stack_mem, .flags = 0, .size = alt_stack_mem.len };
    try std.posix.sigaltstack(&ss, null);
    setupBacktraceHandler();
}

pub fn deinit() void {
    setSignalWriteFd(-1);
    for (&signal_pipe) |*fd| {
        if (fd.* == -1) continue;
        _ = std.os.linux.close(fd.*);
        fd.* = -1;
    }
}

pub fn readFd() std.posix.fd_t {
    return signal_pipe[pipe_read];
}

fn dispatchSignal(pending_sig: u8) void {
    switch (@as(std.posix.SIG, @fromBackingInt(@intCast(pending_sig)))) {
        .HUP => reload(),
        .USR1 => requestReexec(),
        .TERM, .INT => quit(),
        // SIGCHLD: reap WNOHANG, then drain spawn pipes so registerSpawn fires
        // without waiting for the next XCB batch.
        .CHLD => {
            spawn.reapPendingChildren();
            spawn.drainPendingSpawns();
        },
        else => {},
    }
}

/// Drains the non-blocking signal pipe and dispatches each pending signal.
/// Read-then-swap ordering: a signal arriving after the bitmap swap re-arms
/// the pipe, so the next poll drains and consumes it.
pub fn drainAndDispatch(fd: std.posix.fd_t) void {
    var buf: [drain_buf_size]u8 = undefined;
    while (true) {
        const rc: isize = @bitCast(std.os.linux.read(fd, &buf, buf.len));
        if (rc <= 0) break; // 0 = EOF, negative = error/EAGAIN
    }
    var bits = pending_signals.swap(0, .acq_rel);
    while (bits != 0) {
        const bit: u6 = @intCast(@ctz(bits));
        bits &= bits - 1;
        dispatchSignal(@intCast(bit));
    }
}
