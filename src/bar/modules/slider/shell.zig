//! Slider interaction shell: click hit-test, exclusive press-hold drag, wheel
//! steps, one-shot applies, the poll loop, the commit scheduler (`Throttle`),
//! per-segment lifecycle through the shared `engine/polled_segment.zig`
//! helper, and the deadline-bounded `/bin/sh` runner used by spawned control
//! commands.
//!
//! The package core (`slider.zig`) owns the contract and the segment binding;
//! this file reaches controls through the generated registry. Wheel steps snap
//! to the 2.5 % detent grid and display whole percent; left press / press-hold
//! drag sets the level from the horizontal position, right press runs the
//! secondary action (volume mute). Native commits land immediately; subprocess
//! spawns are rate-limited to `throttle_ms` and coalesced onto the newest
//! value. Display follows the optimistic `preview`; backend truth arrives on
//! the next read.

const std = @import("std");
const core = @import("core");
const slider = @import("slider");
const drawing = @import("drawing");
const segmod = @import("segment");
const polled = @import("polled_segment");
const contract = @import("bar.contract");

const c = @import("c_libc");
const log = std.log.scoped(.bar);

/// The generated registry, imported directly: the shell only needs the
/// controls, not the core's segment table.
const subs = @import("bar.slider_subs").subs;

const Sub = slider.Sub;
const pctFromSlot = slider.pctFromSlot;

pub const Write = slider.Write;
pub const CommitCost = slider.CommitCost;

/// Longest cadence in the registry; a poll deadline closer than this wins
/// anyway, so this only bounds how far ahead a single wake can be scheduled.
const max_cadence_ms: i64 = 5000;

/// The control's effective poll cadence: its runtime hook when it has one,
/// else the static field.
fn readIntervalMs(s: Sub) i64 {
    return if (s.read_interval_ms_of) |f| f() else s.read_interval_ms;
}

/// Spawn-commit window DEFAULT. A fork+exec+pipe+waitpid blocks the WM's event
/// loop for ~1-5 ms, so a per-event spawn throttles the whole WM under a fast
/// drag; coalescing keeps a sweep to one window (`immediate` ignores it).
const throttle_ms: i64 = 80;

/// Default clock: monotonic milliseconds. Injected so tests can drive the
/// window without sleeping or depending on the wall clock.
fn monotonicNow() i64 {
    return core.monotonicMs();
}

/// Commit scheduler for scroll/drag events, shared by every slider control.
pub const Throttle = struct {
    interval_ms: i64,
    /// Where a landed commit goes. Per control, so it belongs here rather
    /// than threaded through `apply`/`flushOwed`/`finish`.
    write: *const fn (Write, u8) void,
    /// Time source; defaults to monotonic milliseconds.
    clock: *const fn () i64 = monotonicNow,
    last_ms: i64 = 0,
    /// The newest value waiting for the window to open, or null when nothing
    /// is owed. Storing the value (not just a flag) keeps a read between
    /// preview and flush from replacing the target with stale backend truth.
    pending_pct: ?u8 = null,
    /// Count of landed commits, used by the shell to attribute the next
    /// backend read to our own write rather than an external change.
    lands: u32 = 0,

    fn now(self: *const Throttle) i64 {
        return self.clock();
    }

    /// Commits `pct` through `write`, restarts the clock, clears any owed.
    fn land(self: *Throttle, pct: u8) void {
        self.write(.commit, pct);
        self.last_ms = self.now();
        self.pending_pct = null;
        self.lands +%= 1;
    }

    /// Decides one event: an in-process write lands every time; a spawn
    /// waits for its window.
    pub fn apply(self: *Throttle, cost: CommitCost, pct: u8) void {
        if (cost == .immediate or self.now() -| self.last_ms >= self.interval_ms) {
            self.land(pct);
        } else {
            self.pending_pct = pct;
        }
    }

    /// Restarts the clock and clears any owed value, for an immediate
    /// one-shot (the press entering drag mode) so first motion doesn't
    /// double-send.
    pub fn reset(self: *Throttle) void {
        self.last_ms = self.now();
        self.pending_pct = null;
    }

    /// Poll-loop sweep: flushes an owed commit whose window has elapsed.
    pub fn flushOwed(self: *Throttle) void {
        const pct = self.pending_pct orelse return;
        if (self.now() -| self.last_ms >= self.interval_ms) {
            self.land(pct);
        }
    }

    /// Drag end: force-lands the final owed value, regardless of the window.
    pub fn finish(self: *Throttle) void {
        if (self.pending_pct) |pct| self.land(pct);
    }
};

/// One control's mutable state, indexed by registry position (segment i ==
/// subs[i]). Public so interaction tests can drive the same state machine
/// with a fake Sub instead of a real backend.
pub const SubState = struct {
    /// Shared arm/poll/redraw lifecycle.
    core: polled.CoreState = .{},
    /// Whether this control is currently scrubbed by a press-hold.
    drag: bool = false,
    /// Wheel cursor in half-percent units, so steps land on the 2.5 % grid
    /// even though the sub contract (and the label) speak whole percent.
    scroll_half: u16 = 0,
    /// True when the cursor must be re-seeded from the live level before the
    /// next step: initially, after a drag/click set the level, or after a
    /// backend read changed it externally. A read-back quantized from our
    /// own commit (or a read while a commit is still owed) leaves the cursor
    /// alone, so odd-span backends cannot pin the wheel at one value.
    scroll_stale: bool = true,
    /// `Throttle.lands` observed at the last read attributed to our own write.
    scroll_seen_lands: u32 = 0,
    /// The control's commit scheduler, pointing at its own write hook.
    throttle: Throttle,
    /// Sub-scoped label scratch, so each control's label stays valid until
    /// its own next draw.
    scratch: [128]u8 = undefined,
};

var g_state: [subs.len]SubState = blk: {
    var states: [subs.len]SubState = undefined;
    for (0..subs.len) |i| states[i] = .{ .throttle = .{ .interval_ms = throttle_ms, .write = subs[i].write } };
    break :blk states;
};

/// Applies control `idx`'s declared commit window to its scheduler, once the
/// control is known. Called at arm time.
fn applyCommitWindow(idx: usize) void {
    if (subs[idx].commit_window_ms) |w| g_state[idx].throttle.interval_ms = w;
}

/// The lifecycle policy for sliders: per-control cadence, an owed commit as a
/// second deadline, and a width probe that keeps the row stable until the
/// first paint.
const Policy = struct {
    pub const State = SubState;
    pub const width_redraw_on_consume = false;
    pub const width_redraw_on_paint = true;

    pub fn states() []SubState {
        return &g_state;
    }
    pub fn name(comptime idx: usize) []const u8 {
        return subs[idx].name;
    }
    pub fn intervalAfterRead(idx: usize) i64 {
        return readIntervalMs(subs[idx]);
    }
    pub fn read(idx: usize) bool {
        const changed = subs[idx].read();
        noteReadResult(&g_state[idx], changed);
        return changed;
    }
    pub fn beforeRead(idx: usize) void {
        g_state[idx].throttle.flushOwed();
    }
    pub fn extraDeadlineMs(idx: usize) ?i64 {
        const th = &g_state[idx].throttle;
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

/// The shared `segmod.widthState` singleton for this control's name.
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
    unreachable;
}

/// The slider denominator for control `idx` at pointer `offset`.
fn pctAt(idx: usize, offset: u16) u8 {
    return pctFromSlot(0, reservedWidth(idx), offset);
}

/// Attribute one backend read result: a commit that landed since the last
/// observed read means this read reflects our own write (possibly quantized
/// by a coarse backend range, so the wheel cursor must survive it). A read
/// while a rate-limited commit is still owed likewise ran before our write
/// reached the backend. Any other changed read moved the level externally
/// (or via a drag, which already marks the cursor stale): re-seed next wheel.
pub fn noteReadResult(st: *SubState, changed: bool) void {
    const th = &st.throttle;
    if (th.lands != st.scroll_seen_lands) {
        st.scroll_seen_lands = th.lands;
        return;
    }
    if (changed and th.pending_pct == null) {
        st.scroll_stale = true;
    }
}

pub const ScrollStep = enum { changed, unchanged };

/// One wheel step's state transition. Re-seeds the detent cursor from the
/// live level only when it is stale; otherwise continues the 2.5 % grid from
/// the previous step even if a read-back quantized the displayed value.
pub fn scrollStep(sub: Sub, st: *SubState, dir: i8) ScrollStep {
    const current = slider.subLevelOrZero(sub);
    var half = st.scroll_half;
    if (st.scroll_stale) half = @as(u16, current) * 2;
    const target_half = slider.snapHalfVisible(half, dir, current);
    // The sub speaks whole percent: truncate the half step for the label and
    // the backend, but keep the detent in the cursor so the next step
    // continues from 2.5/7.5 instead of rounding the fraction away.
    const pct: u8 = @intCast(target_half / 2);
    st.scroll_half = target_half;
    st.scroll_stale = false;
    // Boundary: the clamped detent equals the current level, so this wheel
    // step changes nothing. Claim it without writing or repainting --
    // scrolling at 0/100 % is a true no-op, never backend traffic.
    if (pct == current) return .unchanged;
    // Optimistic display + throttled commit: the label follows immediately
    // while the write is coalesced; truth arrives on the read cadence.
    sub.write(.preview, pct);
    st.throttle.apply(sub.commit_cost(), pct);
    return .changed;
}

/// Preview the value optimistically and run it through the control's own
/// commit scheduler (native un-throttled, spawn rate-limited).
fn commitPreview(idx: usize, pct: u8) void {
    const sub = subs[idx];
    sub.write(.preview, pct);
    g_state[idx].throttle.apply(sub.commit_cost(), pct);
}

/// Drag-mode loading bar for one control: track, fill, centered percentage.
/// Returns the slot's far edge; `finishDraw` reports that painted span through
/// `onPainted`, so the scrub stores the same reserved width the drag
/// denominator used.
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
    const st = &g_state[idx];
    // First draw arms the control: fill its label before its own cadence.
    Lifecycle.arm(idx);
    // Absent backend: zero-width slot, unclickable; naturalWidth reports 0 so
    // the layout leaves no gap. The control stays armed/polled on its cadence
    // so a backend that appears later can come back.
    if (!slider.subPresent(subs[idx])) return contract.Painted.nothing(x);
    // While scrubbed the control is a loading bar; the label resumes on the
    // drag-end redraw. The scrub fills the reserved slot, so the label width
    // must survive the scrub and not be overwritten by the painted span.
    if (st.drag) {
        return contract.Painted.span(x, drawDragBar(dc, x, reservedWidth(idx), slider.subLevelOrZero(subs[idx])));
    }
    const label = sub.label(dc.config, &st.scratch);
    const end_x = try drawing.drawPaddedSegmentValue(dc.dc, dc.config, dc.height, x, sub.name, label.text, label.value_start, label.value_len, dc.config.segmentProps(sub.name));
    // Report the ACTUAL painted width, not the row reservation: the module's
    // pending flag means the other repaint reason, a committed value; both
    // are consumed together here.
    return contract.Painted.span(x, end_x);
}

/// Left press: enter drag mode and set the level at that position; right
/// press: the control's secondary action (mute toggle), reserved for controls
/// without one.
pub fn onClickFor(idx: usize, ctx: *const contract.ClickCtx) bool {
    const sub = subs[idx];
    const st = &g_state[idx];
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
        st.drag = true;
        st.scroll_stale = true;
        sub.write(.apply, pctAt(idx, ctx.offset));
        st.throttle.reset();
    } else {
        const secondary = sub.secondary orelse return false;
        secondary();
    }
    st.core.pending_redraw = true;
    ctx.redraw();
    return true;
}

pub fn onScrollFor(idx: usize, dir: i8, redraw: *const fn () void) bool {
    const sub = subs[idx];
    const st = &g_state[idx];
    if (!st.core.armed) return false;
    if (!slider.subPresent(subs[idx])) return false;
    if (!sub.writable()) return false;
    if (scrollStep(sub, st, dir) == .changed) redraw();
    return true;
}

/// Press-hold scrub: updates the display immediately and schedules the commit
/// per motion -- native commits apply on every event, subprocess spawns at
/// most every `throttle_ms`. A value owed inside the window is coalesced and
/// flushed on release, or by the poll loop.
///
/// Deliberately does NOT raise `pending_redraw`: bar.zig's post-batch
/// `updateIfDirty` folds that flag into a FULL-bar redraw, defeating the
/// scoped `redraw` callback every motion.
pub fn onDragMotionFor(idx: usize, offset: u16, redraw: *const fn () void) bool {
    if (!g_state[idx].drag) return false;
    if (!subs[idx].writable()) return false;
    g_state[idx].scroll_stale = true;
    commitPreview(idx, pctAt(idx, offset));
    redraw();
    return true;
}

/// Scrub end (button-1 release): force-land any owed commit, re-read so the
/// label shows the truth, and repaint back to text mode.
pub fn onDragEndFor(idx: usize, redraw: *const fn () void) void {
    const st = &g_state[idx];
    st.throttle.finish();
    if (st.drag) {
        st.drag = false;
        _ = Policy.read(idx);
        st.core.pending_redraw = true;
        redraw();
    }
}

/// Bar (re)creation / config reload: drop the cached painted width so the
/// next layout reserves the control's probe until it repaints at the new
/// font/format, mark the wheel cursor stale, and disarm the poll lifecycle so
/// a control removed from the layout stops waking the loop until redrawn.
fn invalidateFor(comptime idx: usize) void {
    Lifecycle.invalidateWidthFor(idx);
    Lifecycle.disarmFor(idx);
    g_state[idx].scroll_stale = true;
}

/// The bar-module binding for control `idx` (comptime so each instantiation
/// is a distinct segment with its own hooks into `subs[idx]`'s state): the
/// shared lifecycle supplies poll/redraw/reservation, and the interaction
/// hooks stay package-owned.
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

/// Hard cap on one captured command (read loop AND post-EOF wait). Control
/// commands answer in single-digit ms; 3 s is the "something is wedged" line.
pub const timeout_ms: i64 = 3_000;

/// How long a SIGKILLed child gets to become reapable. A zombie left behind
/// is collected by the WM's `waitpid(-1)` sweep on the next SIGCHLD, so only
/// the exit STATUS is lost.
const kill_grace_ms: i64 = 200;

fn nowMs() i64 {
    return core.monotonicMs();
}

/// Polls `waitpid` until `pid` is reaped or `deadline` passes. True when it
/// exited 0, null on timeout. ECHILD (another reap path got there first) is
/// "ran, status unknown" -- NOT ok, the verdict `pclose == -1` produced.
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

/// Runs `cmd` via /bin/sh, drains its stdout into `sink` (the remainder goes
/// to scratch so the child always reaches EOF), and reports the bytes
/// captured plus whether the child exited 0. Null on any failure: command
/// longer than the fixed 256-byte buffer, fork/pipe denied, or deadline hit.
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

/// Runs `cmd` and returns its stdout trimmed of trailing whitespace, or an
/// empty slice on any failure.
pub fn runOutFor(cmd: []const u8, buf: []u8, budget_ms: i64) []const u8 {
    const cap = spawnCapture(cmd, buf, budget_ms) orelse return "";
    return std.mem.trimEnd(u8, buf[0..cap.bytes], " \n\r");
}

pub fn runOut(cmd: []const u8, buf: []u8) []const u8 {
    return runOutFor(cmd, buf, timeout_ms);
}

/// Runs `cmd`, discarding its output; true when it exited 0.
pub fn runOk(cmd: []const u8) bool {
    var sink: [64]u8 = undefined;
    const cap = spawnCapture(cmd, &sink, timeout_ms) orelse return false;
    return cap.exit_ok;
}
