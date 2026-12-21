//! Detached command spawning for `exec` actions: fork+setsid, WM as subreaper,
//! O_CLOEXEC pipe for outcome reporting; PIDs tracked and reaped in event loop.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c_libc");
const core = @import("core");
const log = std.log.scoped(.spawn);
const query = @import("query");
const admission = @import("admission");
const bounded = @import("bounded");

/// Installs hana as a child subreaper (PR_SET_CHILD_SUBREAPER), once, before
/// anything forks. Orphans then re-parent to hana and its waitpid(-1) sweep
/// collects them. Idempotent.
fn ensureSubreaper() void {
    if (builtin.os.tag != .linux or subreaper_installed) return;
    if (c.prctl(c.PR_SET_CHILD_SUBREAPER, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)) != 0) {
        // Not fatal: the spawn still runs; orphaned grandchildren fall back to init.
        std.debug.print("hana: prctl(PR_SET_CHILD_SUBREAPER) failed; orphan reaping falls back to init\n", .{});
        return;
    }
    subreaper_installed = true;
}

var subreaper_installed: bool = false;

/// The spawn pipe's only message; tests assert against it.
pub const tag_failed: u8 = 1;

fn failWithTag(pipe_write: c_int) noreturn {
    const msg = [1]u8{tag_failed};
    _ = c.write(pipe_write, &msg, msg.len);
    _ = c.close(pipe_write);
    std.process.exit(1);
}

/// Creates a pipe with O_NONBLOCK | O_CLOEXEC on both ends via pipe2(2).
/// Shared with the signal self-pipe (process.zig).
pub fn makePipe() ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    const flags = std.os.linux.O{ .CLOEXEC = true, .NONBLOCK = true };
    switch (std.posix.errno(std.os.linux.pipe2(&fds, flags))) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    return fds;
}

fn execShell(cmd_z: [*:0]const u8) void {
    _ = c.execvp("/bin/sh", @ptrCast(&[_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z, null }));
}

/// Child of the WM: detaches and execs the command. On execvp failure it
/// writes tag_failed to pipe_write; on success O_CLOEXEC closes that end.
fn execDetached(pipe_write: c_int, cmd_z: [*:0]const u8) noreturn {
    // setsid() makes the child a session leader so a terminal emulator can
    // acquire a controlling terminal.
    _ = c.setsid();
    execShell(cmd_z);
    failWithTag(pipe_write);
}

const max_pending_spawns: usize = 16;
const stack_cmd_capacity: usize = 256;

/// Nul-terminated command copied into `buf` when it fits; otherwise a heap
/// allocation owned by `alloc`.
fn resolveCmdZ(alloc: std.mem.Allocator, cmd: []const u8, buf: *[stack_cmd_capacity]u8) ![:0]const u8 {
    if (cmd.len < buf.len) {
        @memcpy(buf[0..cmd.len], cmd);
        buf[cmd.len] = 0;
        return buf[0..cmd.len :0];
    }
    return try alloc.dupeSentinel(u8, cmd, 0);
}

fn isHeapResolved(z: [:0]const u8, buf: *const [stack_cmd_capacity]u8) bool {
    return @intFromPtr(z.ptr) != @intFromPtr(buf);
}

const spawn_msg_max: usize = 1;
const cmd_report_max: usize = 96;
const spawn_timeout_ms: i64 = 5_000;

const PendingSpawn = struct {
    pid: c_int,
    spawn_fd: ?c_int,
    buf: [spawn_msg_max]u8 = undefined,
    len: usize = 0,
    spawn_ws: ?u8,
    cmd: [cmd_report_max]u8 = undefined,
    cmd_len: u8 = 0,
    started_ms: i64 = 0,

    fn command(self: *const PendingSpawn) []const u8 {
        return self.cmd[0..self.cmd_len];
    }
};

var g_pending: bounded.BoundedList(PendingSpawn, max_pending_spawns) = .{};

/// Spawns `cmd` as a detached child, returning immediately; lifecycle is
/// tracked in g_pending and resolved without blocking the event loop.
pub fn executeShellCommand(cmd: []const u8) !void {
    // Snapshot the workspace now; correct for sequence actions like
    // [exec, switch_workspace] where a later action mutates g_current.
    const spawn_ws = query.getCurrentWorkspace();
    var cmd_buf: [stack_cmd_capacity]u8 = undefined;
    const cmd_z = try resolveCmdZ(core.getState().alloc, cmd, &cmd_buf);
    defer if (isHeapResolved(cmd_z, &cmd_buf)) core.getState().alloc.free(cmd_z);

    // Refuse up front rather than fork-then-discover the table is full.
    if (g_pending.len >= max_pending_spawns) {
        log.err("spawn: pending spawn table full, rejecting '{s}'", .{cmd});
        return error.SpawnQueueFull;
    }

    const pipe_fds = makePipe() catch {
        log.err("pipe2() failed (spawn pipe): {s}", .{cmd});
        return error.PipeFailed;
    };
    ensureSubreaper();
    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(pipe_fds[0]);
        _ = c.close(pipe_fds[1]);
        log.err("First fork failed: {s}", .{cmd});
        return error.ForkFailed;
    }
    if (pid == 0) {
        // Keep pipe_write open: O_CLOEXEC closes it on successful execvp;
        // only an exec failure writes to it.
        _ = c.close(pipe_fds[0]);
        execDetached(pipe_fds[1], cmd_z.ptr);
    }
    _ = c.close(pipe_fds[1]);

    var entry = PendingSpawn{
        .pid = pid,
        .spawn_fd = pipe_fds[0],
        .spawn_ws = spawn_ws,
        .started_ms = core.monotonicMs(),
    };
    const keep = @min(cmd.len, cmd_report_max);
    @memcpy(entry.cmd[0..keep], cmd[0..keep]);
    entry.cmd_len = @intCast(keep);
    std.debug.assert(g_pending.append(entry));
}

pub const max_read_fds: usize = max_pending_spawns;

/// Copies the read end of every pending spawn pipe into `buf`; closed entries
/// are skipped. Polling these fds keeps spawn hand-off free of unbounded latency.
pub fn readFds(buf: []std.posix.fd_t) []std.posix.fd_t {
    var n: usize = 0;
    for (g_pending.slice()) |*entry| {
        if (entry.spawn_fd == null) continue;
        if (n == buf.len) break;
        buf[n] = entry.spawn_fd.?;
        n += 1;
    }
    return buf[0..n];
}

/// Nearest stuck-entry deadline across g_pending, in ms from now, or null.
pub fn nextDeadlineMs() ?i32 {
    if (g_pending.len == 0) return null;
    const now = core.monotonicMs();
    var nearest: ?i64 = null;
    for (g_pending.slice()) |*entry| {
        if (entry.started_ms == 0) continue;
        const remaining = spawn_timeout_ms - (now - entry.started_ms);
        if (nearest == null or remaining < nearest.?) nearest = remaining;
    }
    if (nearest == null) return null;
    const ms = nearest.?;
    if (ms <= 0) return 0;
    if (ms > std.math.maxInt(i32)) return std.math.maxInt(i32);
    return @intCast(ms);
}

/// Drains pending spawn entries non-blockingly until EOF or a full buffer.
pub fn drainPendingSpawns() void {
    if (g_pending.len == 0) return;
    // One clock read for the whole sweep so every timeout check shares an instant.
    const now_ms = core.monotonicMs();
    var i: usize = 0;
    while (i < g_pending.len) {
        const entry = &g_pending.slice()[i];
        if (entry.spawn_fd) |fd| {
            const n = c.read(fd, &entry.buf[entry.len], entry.buf.len - entry.len);
            if (n > 0) {
                entry.len += @intCast(n);
                if (entry.len == entry.buf.len) {
                    _ = c.close(fd);
                    entry.spawn_fd = null;
                }
            } else if (n < 0 and (std.posix.errno(n) == .AGAIN or std.posix.errno(n) == .INTR)) {
                // Not ready yet (or interrupted); retry on the next call.
            } else {
                _ = c.close(fd);
                entry.spawn_fd = null;
            }
        }
        // Only a pipe STILL OPEN past spawn_timeout_ms is stuck; dropping it
        // closes the fd and attempts one last reap.
        if (entry.spawn_fd != null and entry.started_ms != 0 and
            now_ms - entry.started_ms > spawn_timeout_ms)
        {
            log.warn("spawn stuck for {d}ms, dropping: '{s}'", .{ spawn_timeout_ms, entry.command() });
            _ = c.close(entry.spawn_fd.?);
            entry.spawn_fd = null;
            if (entry.pid > 0) {
                if (c.waitpid(entry.pid, null, c.WNOHANG) > 0) entry.pid = -1;
            }
            g_pending.swapRemove(i);
            continue;
        }
        if (entry.spawn_fd != null) {
            i += 1;
            continue;
        }
        // Pipe EOF means the intermediate child just exited; reap it eagerly.
        // `drained_pid` captures the real pid before any clearing: finishSpawn
        // passes it to registerSpawn, where -1 would @intCast into a huge u32.
        const drained_pid = entry.pid;
        if (entry.pid > 0 and c.waitpid(entry.pid, null, c.WNOHANG) > 0)
            entry.pid = -1;
        finishSpawn(entry, drained_pid);
        g_pending.swapRemove(i);
    }
}

/// Pure failure rule: BYTES MEAN FAILURE, NO BYTES MEAN SUCCESS (a successful
/// exec closes the O_CLOEXEC write end, so the parent sees clean EOF).
pub fn conversationFailed(data: []const u8) bool {
    return data.len != 0;
}

fn finishSpawn(entry: *PendingSpawn, pid: i32) void {
    if (conversationFailed(entry.buf[0..entry.len])) {
        log.warn("spawn failed: '{s}' (exec did not succeed)", .{entry.command()});
        return;
    }
    if (entry.spawn_ws) |ws| {
        admission.registerSpawn(core.WorkspaceId.fromIndex(ws), @intCast(pid));
    }
}

/// Reaps zombie children without blocking. One reaper path: waitpid(-1, WNOHANG)
/// sweeps every child hana owns, including re-parented subreaper orphans.
pub fn reapPendingChildren() void {
    while (c.waitpid(-1, null, c.WNOHANG) > 0) {}
}

pub const sync_exec_timeout_ms = 5000;

pub fn execSynchronous(alloc: std.mem.Allocator, cmd: []const u8) void {
    execSynchronousBounded(alloc, cmd, sync_exec_timeout_ms);
}

/// The timeout-injectable wait behind execSynchronous (test seam). Blocks the
/// WM event loop until the command exits, capped at `timeout_ms` (SIGKILL + warn).
pub fn execSynchronousBounded(alloc: std.mem.Allocator, cmd: []const u8, timeout_ms: i64) void {
    var cmd_buf: [stack_cmd_capacity]u8 = undefined;
    const cmd_z = resolveCmdZ(alloc, cmd, &cmd_buf) catch return;
    defer if (isHeapResolved(cmd_z, &cmd_buf)) alloc.free(cmd_z);

    ensureSubreaper();
    const pid = c.fork();
    if (pid < 0) {
        log.err("Fork failed (synchronous exec): {s}", .{cmd});
        return;
    }
    if (pid == 0) {
        // Single-fork child: inherits stdio, stays re-parentable to the WM.
        execShell(cmd_z.ptr);
        std.process.exit(127);
    }

    var status: c_int = 0;
    const deadline_ms = core.monotonicMs() + timeout_ms;
    while (true) {
        const rc = c.waitpid(pid, &status, c.WNOHANG);
        if (rc == pid) return; // exited and reaped
        if (rc < 0) {
            switch (std.posix.errno(rc)) {
                .INTR => continue,
                else => {
                    log.err("waitpid failed (synchronous exec): {s}", .{cmd});
                    return;
                },
            }
        }
        // rc == 0: still running. Enforce the deadline.
        if (core.monotonicMs() >= deadline_ms) {
            log.warn("sync_exec timed out after {d}ms; killing: '{s}'", .{ timeout_ms, cmd });
            _ = c.kill(pid, c.SIGKILL);
            // Bounded reap grace: SIGKILL lands unless the child is stuck in
            // uninterruptible sleep; then the waitpid(-1) sweep collects it later.
            var grace: usize = 0;
            while (grace < 50) : (grace += 1) { // ~500ms of 10ms naps
                const r2 = c.waitpid(pid, &status, c.WNOHANG);
                if (r2 == pid or r2 < 0) return;
                syncNap();
            }
            return;
        }
        syncNap();
    }
}

fn syncNap() void {
    var req = std.os.linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    var rem = std.os.linux.timespec{ .sec = 0, .nsec = 0 };
    _ = std.os.linux.nanosleep(&req, &rem);
}
