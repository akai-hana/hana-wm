//! Clock bar segment. Renders wall-clock time and schedules its own second-aligned wakeups.

const std = @import("std");
const bar_config = @import("bar.config");
const drawing = @import("drawing");
const segmod = @import("segment");
const contract = @import("bar.contract");

const core = @import("core");
const c = @import("c_libc");

const ns_per_s = std.time.ns_per_s;

const clock_measure_string: []const u8 = "0000-00-00 00:00:00";

const time_measure_string: []const u8 = "00:00:00";
const date_measure_string: []const u8 = "0000-00-00";

pub fn measureStringFor(m: DisplayMode) []const u8 {
    return switch (m) {
        .date_time => clock_measure_string,
        .time => time_measure_string,
        .date => date_measure_string,
    };
}

fn measureString() []const u8 {
    return measureStringFor(clockState.mode);
}

pub const DisplayMode = enum(u2) { date_time, time, date };

const time_format: []const u8 = "%H:%M:%S";
const date_format: []const u8 = "%Y-%m-%d";

pub const fmt_limit: usize = 128;

const ClockState = struct { mode: DisplayMode = .date_time, on_screen: bool = false, rendered_sec: i64 = -1, rendered_mode: DisplayMode = .date_time, rendered_fmt_buf: [fmt_limit]u8 = undefined, rendered_fmt_len: usize = 0 };
var clockState: ClockState = .{};

pub inline fn displayMode() DisplayMode {
    return clockState.mode;
}

pub fn effectiveFormatFor(base: []const u8, m: DisplayMode) []const u8 {
    return switch (m) {
        .date_time => base,
        .time => time_format,
        .date => date_format,
    };
}

pub fn cycledMode(m: DisplayMode, forward: bool) DisplayMode {
    return switch (m) {
        .date_time => if (forward) .time else .date,
        .time => if (forward) .date else .date_time,
        .date => if (forward) .date_time else .time,
    };
}

fn clip(fmt: []const u8) []const u8 {
    return fmt[0..@min(fmt.len, fmt_limit)];
}

pub fn stalenessFor(sec: i64, rendered_sec_val: i64, m: DisplayMode, rendered_mode_val: DisplayMode, fmt: []const u8, rendered_fmt_val: []const u8) bool {
    if (sec != rendered_sec_val) return true;
    if (m != rendered_mode_val) return true;
    const want = clip(fmt);
    if (want.len != rendered_fmt_val.len) return true;
    return !std.mem.eql(u8, want, rendered_fmt_val);
}

fn secondElapsed(base_fmt: []const u8) bool {
    if (!clockState.on_screen) return false;
    const sec = currentEpochSeconds();
    const fmt = effectiveFormatFor(base_fmt, clockState.mode);
    return stalenessFor(sec, clockState.rendered_sec, clockState.mode, clockState.rendered_mode, fmt, clockState.rendered_fmt_buf[0..clockState.rendered_fmt_len]);
}

fn recordRendered(sec: i64, m: DisplayMode, fmt: []const u8) void {
    clockState.rendered_sec = sec;
    clockState.rendered_mode = m;
    const src = clip(fmt);
    clockState.rendered_fmt_len = src.len;
    @memcpy(clockState.rendered_fmt_buf[0..src.len], src);
}

pub fn deadlineFromMs(now_ms: i64) i32 {
    return @intCast(1000 - @mod(now_ms, 1000));
}

fn tickDeadlineMs() i32 {
    if (!clockState.on_screen) return -1;
    return deadlineFromMs(core.realtimeMs());
}

fn invalidateFor() void {
    clockState.on_screen = false;
}

// Drawing

fn draw(dc: *drawing.DrawContext, config: *const bar_config.Config, height: u16, start_x: u16) !contract.Painted {
    var buf: [64]u8 = undefined;
    clockState.on_screen = true;
    const sec = currentEpochSeconds();
    const fmt = effectiveFormatFor(drawing.clockFormat(config), clockState.mode);
    // Record the attempt BEFORE rendering. A persistent render failure
    // (e.g. fonts unavailable) must degrade to one retry per boundary --
    // the second-boundary cadence -- never to a per-event-batch retry
    // storm, and only an assignment ahead of the fallible call can
    // promise that.
    recordRendered(sec, clockState.mode, fmt);
    // Propagation is fine: the record above is already written, so a
    // failure still leaves the next retry one boundary away.
    const str = try formatTime(&buf, sec, fmt);
    return contract.Painted.span(start_x, try drawing.drawPaddedSegment(dc, config, height, start_x, "clock", str, measureStringFor(clockState.mode), config.segmentProps("clock")));
}

fn currentEpochSeconds() i64 {
    return @intCast(core.realtimeNs() / ns_per_s);
}

fn formatTime(buf: []u8, sec: i64, fmt: []const u8) ![]const u8 {
    var raw_sec: c.time_t = @intCast(sec);
    var tm_buf: c.struct_tm = undefined;
    const tm_ptr = c.localtime_r(&raw_sec, &tm_buf) orelse c.gmtime_r(&raw_sec, &tm_buf);
    if (tm_ptr == null) return error.TimeFailed;

    var fmt_z: [fmt_limit]u8 = undefined;
    if (fmt.len >= fmt_limit) return error.FormatTooLong;
    @memcpy(fmt_z[0..fmt.len], fmt);
    fmt_z[fmt.len] = 0;

    const n = c.strftime(buf.ptr, buf.len, &fmt_z, tm_ptr);
    if (n == 0) return error.StrftimeFailed;
    return buf[0..n];
}

fn onClickHook(ctx: *const contract.ClickCtx) bool {
    clockState.mode = cycledMode(clockState.mode, ctx.is_left);
    return true;
}

pub const module = segmod.module("clock", draw, null, .{
    .mode = .self_measured,
    .segment = .{
        .self_ticking = true,
        .invalidate = invalidateFor,
        .invalidateReloadCaches = invalidateFor,
        .onClick = onClickHook,
        .pollTimeoutMs = tickDeadlineMs,
        .secondsElapsed = secondElapsed,
        .measureString = measureString,
        // Reserved width is measured per mode, not observed from what
        // painted -- see SlotMode.self_measured.
    },
});
