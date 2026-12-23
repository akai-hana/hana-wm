//! Slider interaction shell: click hit-test, exclusive press-hold drag, wheel and scroll input, commit throttling, and drag preview.

const std = @import("std");
const core = @import("core");
const slider = @import("slider");
const drawing = @import("drawing");
const segmod = @import("segment");
const polled = @import("polled_segment");
const contract = @import("bar.contract");

const c = @import("c_libc");
const log = std.log.scoped(.bar);

const subs = @import("bar.slider_subs").subs;

const Sub = slider.Sub;
const pctFromSlot = slider.pctFromSlot;

pub const Write = slider.Write;
pub const CommitCost = slider.CommitCost;

const max_cadence_ms: i64 = 5000;

fn readIntervalMs(s: Sub) i64 {
    return if (s.read_interval_ms_of) |f| f() else s.read_interval_ms;
}

const throttle_ms: i64 = 80;

fn monotonicNow() i64 {
    return core.monotonicMs();
}

pub const Throttle = struct {
    interval_ms: i64,
    write: *const fn (Write, u8) void,
    clock: *const fn () i64 = monotonicNow,
    last_ms: i64 = 0,
    pending_pct: ?u8 = null,
    lands: u32 = 0,

    fn now(self: *const Throttle) i64 {
        return self.clock();
    }

    fn land(self: *Throttle, pct: u8) void {
        self.write(.commit, pct);
        self.last_ms = self.now();
        self.pending_pct = null;
        self.lands +%= 1;
    }

    pub fn apply(self: *Throttle, cost: CommitCost, pct: u8) void {
        if (cost == .immediate or self.now() -| self.last_ms >= self.interval_ms) self.land(pct) else self.pending_pct = pct;
    }

    pub fn reset(self: *Throttle) void {
        self.last_ms = self.now();
        self.pending_pct = null;
    }

    pub fn flushOwed(self: *Throttle) void {
        const pct = self.pending_pct orelse return;
        if (self.now() -| self.last_ms >= self.interval_ms) self.land(pct);
    }

    pub fn finish(self: *Throttle) void {
        if (self.pending_pct) |pct| self.land(pct);
    }
};

pub const SubState = struct { core: polled.CoreState = .{}, drag: bool = false, scroll_half: u16 = 0, scroll_stale: bool = true, scroll_seen_lands: u32 = 0, throttle: Throttle, scratch: [128]u8 = undefined };

var shellState: [subs.len]SubState = blk: {
    var states: [subs.len]SubState = undefined;
    for (0..subs.len) |i| states[i] = .{ .throttle = .{ .interval_ms = throttle_ms, .write = subs[i].write } };
    break :blk states;
};

fn applyCommitWindow(idx: usize) void {
    if (subs[idx].commit_window_ms) |w| shellState[idx].throttle.interval_ms = w;
}

const Policy = struct {
    pub const State = SubState;
    pub const width_redraw_on_consume = false;
    pub const width_redraw_on_paint = true;

    pub fn states() []SubState {
        return &shellState;
    }
    pub fn name(comptime idx: usize) []const u8 {
        return subs[idx].name;
    }
    pub fn intervalAfterRead(idx: usize) i64 {
        return readIntervalMs(subs[idx]);
    }
    pub fn read(idx: usize) bool {
        const changed = subs[idx].read();
        noteReadResult(&shellState[idx], changed);
        return changed;
    }
    pub fn beforeRead(idx: usize) void {
        shellState[idx].throttle.flushOwed();
    }
    pub fn extraDeadlineMs(idx: usize) ?i64 {
        const th = &shellState[idx].throttle;
        return if (th.pending_pct != null) th.last_ms + th.interval_ms else null;
    }
    pub fn deadlineCapMs(_: usize) i64 {
        return max_cadence_ms;
    }
    pub fn onArm(idx: usize) void {
        applyCommitWindow(idx);
    }
    pub fn present(idx: usize) bool {
        return slider.subPresent(subs[idx]);
    }
    pub fn reserveProbe(idx: usize) ?u16 {
        return subs[idx].probeNaturalWidth;
    }
};
const Lifecycle = polled.Lifecycle(Policy);

fn widthStateFor(comptime idx: usize) type {
    return Lifecycle.widthStateFor(idx);
}

fn reservedWidth(idx: usize) u16 {
    // Event handlers reach here with a RUNTIME idx, while the width state is
    // one comptime-tagged singleton. `inline for` keeps the selection
    // comptime; no runtime `slot_w` mirror to fall out of sync with.
    inline for (0..subs.len) |i| {
        if (i == idx) return widthStateFor(i).resolved(subs[i].probeNaturalWidth);
    }
    // Callers pass module indices from the generated registry; an unknown one
    // has no reserved slot, so fall back to zero width rather than crashing.
    log.err("slider.reservedWidth: unknown sub index {d}", .{idx});
    return 0;
}

fn pctAt(idx: usize, offset: u16) u8 {
    return pctFromSlot(0, reservedWidth(idx), offset);
}

pub fn noteReadResult(subState: *SubState, changed: bool) void {
    const th = &subState.throttle;
    if (th.lands != subState.scroll_seen_lands) {
        subState.scroll_seen_lands = th.lands;
        return;
    }
    if (changed and th.pending_pct == null) subState.scroll_stale = true;
}

pub const ScrollStep = enum { changed, unchanged };

pub fn scrollStep(sub: Sub, subState: *SubState, dir: i8) ScrollStep {
    const current = slider.subLevelOrZero(sub);
    var half = subState.scroll_half;
    if (subState.scroll_stale) half = @as(u16, current) * 2;
    const target_half = slider.snapHalfVisible(half, dir, current);
    // The sub speaks whole percent: truncate the half step for the label and
    // the backend, but keep the detent in the cursor so the next step
    // continues from 2.5/7.5 instead of rounding the fraction away.
    const pct: u8 = @intCast(target_half / 2);
    subState.scroll_half = target_half;
    subState.scroll_stale = false;
    // Boundary: the clamped detent equals the current level, so this wheel
    // step changes nothing. Claim it without writing or repainting --
    // scrolling at 0/100 % is a true no-op, never backend traffic.
    if (pct == current) return .unchanged;
    // Optimistic display + throttled commit: the label follows immediately
    // while the write is coalesced; truth arrives on the read cadence.
    sub.write(.preview, pct);
    subState.throttle.apply(sub.commit_cost(), pct);
    return .changed;
}

fn commitPreview(idx: usize, pct: u8) void {
    const sub = subs[idx];
    sub.write(.preview, pct);
    shellState[idx].throttle.apply(sub.commit_cost(), pct);
}

fn drawDragBar(dc: *segmod.DrawCtx, x: u16, slot: u16, pct: u8) u16 {
    const height = dc.height;
    // Half the padding so the fill sits one padding inside the slot; at
    // least one pixel or a 1px-tall bar paints nothing.
    const pad = @max(@as(u16, 1), dc.config.scaledSegmentPadding(height) / 2);
    const inner_w = slot -| pad * 2;
    const inner_h = height -| pad * 2;
    const fill_w = slider.offsetFromPct(0, inner_w, pct);
    if (fill_w != 0 and inner_h != 0)
        dc.dc.fillRect(x + pad, pad, fill_w, inner_h, dc.config.title_minimized_accent);

    var b: [8]u8 = undefined;
    const ps = std.fmt.bufPrint(&b, "{d}", .{pct}) catch return x + slot;
    const tw = dc.dc.measureTextWidth(ps);
    dc.dc.drawText(x +| slot / 2 -| tw / 2, dc.dc.baselineY(height), ps, dc.config.fg);
    return x + slot;
}

pub fn drawFor(comptime idx: usize, ctx: *contract.DrawCtx, x: u16) !contract.Painted {
    const dc = segmod.castDraw(ctx);
    const sub = subs[idx];
    const subState = &shellState[idx];
    // First draw arms the control: fill its label before its own cadence.
    Lifecycle.arm(idx);
    // Absent backend: zero-width slot, unclickable; naturalWidth reports 0 so
    // the layout leaves no gap. The control stays armed/polled on its cadence
    // so a backend that appears later can come back.
    if (!slider.subPresent(subs[idx])) return contract.Painted.nothing(x);
    // While scrubbed the control is a loading bar; the label resumes on the
    // drag-end redraw. The scrub fills the reserved slot, so the label width
    // must survive the scrub and not be overwritten by the painted span.
    if (subState.drag) return contract.Painted.span(x, drawDragBar(dc, x, reservedWidth(idx), slider.subLevelOrZero(subs[idx])));
    const label = sub.label(dc.config, &subState.scratch);
    const end_x = try drawing.drawPaddedSegmentValue(dc.dc, dc.config, dc.height, x, sub.name, label.text, label.value_start, label.value_len, dc.config.segmentProps(sub.name));
    // Report the ACTUAL painted width, not the row reservation: the module's
    // pending flag means the other repaint reason, a committed value; both
    // are consumed together here.
    return contract.Painted.span(x, end_x);
}

pub fn onClickFor(idx: usize, ctx: *const contract.ClickCtx) bool {
    const sub = subs[idx];
    const subState = &shellState[idx];
    if (!ctx.is_left and !ctx.is_right) return false;
    if (!slider.subPresent(subs[idx])) return false;
    // Bound by the SAME width the row reserved, not the last painted width:
    // a press that arrives before the first draw still maps to a level.
    const bound = reservedWidth(idx);
    if (ctx.offset >= bound) return false;
    if (ctx.is_left) {
        if (!sub.writable()) return false;
        // Enter drag immediately; restart the commit clock so the first
        // motion doesn't double-send. The press sets a level outside the
        // wheel detent cursor, so the next wheel step re-seeds from it.
        subState.drag = true;
        subState.scroll_stale = true;
        sub.write(.apply, pctAt(idx, ctx.offset));
        subState.throttle.reset();
    } else {
        const secondary = sub.secondary orelse return false;
        secondary();
    }
    subState.core.pending_redraw = true;
    ctx.redraw();
    return true;
}

pub fn onScrollFor(idx: usize, dir: i8, redraw: *const fn () void) bool {
    const sub = subs[idx];
    const subState = &shellState[idx];
    if (!subState.core.armed) return false;
    if (!slider.subPresent(subs[idx])) return false;
    if (!sub.writable()) return false;
    if (scrollStep(sub, subState, dir) == .changed) redraw();
    return true;
}

pub fn onDragMotionFor(idx: usize, offset: u16, redraw: *const fn () void) bool {
    if (!shellState[idx].drag) return false;
    if (!subs[idx].writable()) return false;
    shellState[idx].scroll_stale = true;
    commitPreview(idx, pctAt(idx, offset));
    redraw();
    return true;
}

pub fn onDragEndFor(idx: usize, redraw: *const fn () void) void {
    const subState = &shellState[idx];
    subState.throttle.finish();
    if (subState.drag) {
        subState.drag = false;
        _ = Policy.read(idx);
        subState.core.pending_redraw = true;
        redraw();
    }
}

fn invalidateFor(comptime idx: usize) void {
    Lifecycle.invalidateWidthFor(idx);
    Lifecycle.disarmFor(idx);
    shellState[idx].scroll_stale = true;
}

pub fn segmentFor(comptime idx: usize) contract.Segment {
    const Hooks = struct {
        fn draw(ctx: *contract.DrawCtx, x: u16) anyerror!contract.Painted {
            return drawFor(idx, ctx, x);
        }
        fn onClick(ctx: *const contract.ClickCtx) bool {
            return onClickFor(idx, ctx);
        }
        fn onScroll(dir: i8, request_redraw: *const fn () void) bool {
            return onScrollFor(idx, dir, request_redraw);
        }
        fn onDragMotion(offset: u16, request_redraw: *const fn () void) bool {
            return onDragMotionFor(idx, offset, request_redraw);
        }
        fn onDragEnd(request_redraw: *const fn () void) void {
            return onDragEndFor(idx, request_redraw);
        }
        fn invalidate() void {
            invalidateFor(idx);
        }
    };
    return Lifecycle.segmentFor(idx, .{
        .name = subs[idx].name,
        .clickable = true,
        .draw = Hooks.draw,
        .onClick = Hooks.onClick,
        .onScroll = Hooks.onScroll,
        .onDragMotion = Hooks.onDragMotion,
        .onDragEnd = Hooks.onDragEnd,
    }, Hooks.invalidate);
}

// ---------------------------------------------------------------------------
// `/bin/sh` spawn capture for spawned control commands (pactl / amixer /
// brightnessctl): run the child, drain stdout so a full pipe can never stall
// it, and report bytes or exit status into caller-owned buffers. Everything
// is DEADLINED -- the read loop and the post-EOF wait share one `timeout_ms`
// budget, and an expiring budget SIGKILLs the child. `popen`/`pclose` had no
// such bound: a helper wedged on a locked device froze the WM's event loop. A
// timed-out run reports total failure, never truncated output.

pub const timeout_ms: i64 = 3_000;

const kill_grace_ms: i64 = 200;

fn nowMs() i64 {
    return core.monotonicMs();
}

fn reap(pid: c_int, deadline: i64) ?bool {
    var status: c_int = 0;
    while (true) {
        const r = c.waitpid(pid, &status, c.WNOHANG);
        if (r == pid) return c.WIFEXITED(status) and c.WEXITSTATUS(status) == 0;
        if (r < 0 and std.posix.errno(r) != .INTR) return false;
        if (nowMs() >= deadline) return null;
        // One short pause. EINTR returns early: the WM's SIGCHLD handler fires
        // precisely when the child became waitable, and the loop re-checks.
        const req = std.os.linux.timespec{ .sec = 0, .nsec = std.time.ns_per_ms };
        _ = std.os.linux.nanosleep(&req, null);
    }
}

fn spawnCapture(cmd: []const u8, sink: []u8, budget_ms: i64) ?struct { bytes: usize, exit_ok: bool } {
    if (cmd.len + 1 > 256) return null;
    var cmd_buf: [256]u8 = undefined;
    @memcpy(cmd_buf[0..cmd.len], cmd);
    cmd_buf[cmd.len] = 0;
    const cmd_z: [*:0]const u8 = @ptrCast(&cmd_buf);

    var fds: [2]std.posix.fd_t = undefined;
    if (std.posix.errno(std.os.linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return null;

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
        return null;
    }
    if (pid == 0) {
        // Child: stdout into the pipe, stderr inherited (as `popen` did).
        // Async-signal-safe only: dup2, close, execvp.
        _ = c.close(fds[0]);
        if (c.dup2(fds[1], c.STDOUT_FILENO) < 0) std.process.exit(127);
        _ = c.close(fds[1]);
        _ = c.execvp("/bin/sh", @ptrCast(&[_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z, null }));
        std.process.exit(127);
    }

    _ = c.close(fds[1]);
    const deadline = nowMs() + budget_ms;
    var total: usize = 0;
    var scratch: [256]u8 = undefined;
    var eof = false;
    while (!eof) {
        const left = deadline - nowMs();
        if (left <= 0) break;
        var pfd = c.pollfd{ .fd = fds[0], .events = c.POLLIN, .revents = 0 };
        const pr = c.poll(&pfd, 1, @intCast(@min(left, std.math.maxInt(c_int))));
        if (pr < 0 and std.posix.errno(pr) == .INTR) continue;
        if (pr <= 0) break; // hard fd error or deadline
        const room = total < sink.len;
        const dst = if (room) sink[total..] else scratch[0..];
        const n = c.read(fds[0], dst.ptr, dst.len);
        if (n > 0) {
            if (room) total += @intCast(n);
        } else if (n == 0) {
            eof = true;
        } else if (std.posix.errno(n) != .INTR) break;
    }
    _ = c.close(fds[0]);

    // EOF means the pipe is gone; only the exit remains, inside the same
    // budget (a stray background holder must not park the loop either).
    if (eof) if (reap(pid, deadline)) |ok| return .{ .bytes = total, .exit_ok = ok };
    log.warn("spawn capture: '{s}' exceeded {d}ms, killing", .{ cmd, budget_ms });
    _ = c.kill(pid, c.SIGKILL);
    _ = reap(pid, nowMs() + kill_grace_ms);
    return null;
}

pub fn runOutFor(cmd: []const u8, buf: []u8, budget_ms: i64) []const u8 {
    const cap = spawnCapture(cmd, buf, budget_ms) orelse return "";
    return std.mem.trimEnd(u8, buf[0..cap.bytes], " \n\r");
}

pub fn runOut(cmd: []const u8, buf: []u8) []const u8 {
    return runOutFor(cmd, buf, timeout_ms);
}

pub fn runOk(cmd: []const u8) bool {
    var sink: [64]u8 = undefined;
    const cap = spawnCapture(cmd, &sink, timeout_ms) orelse return false;
    return cap.exit_ok;
}
