//! Systatus readout segments. Every readout sub is promoted to its OWN bar segment through the generated `bar.systatus_subs` registry.

const std = @import("std");
const drawing = @import("drawing");
const segmod = @import("segment");
const polled = @import("polled_segment");
const contract = @import("bar.contract");

const core = @import("core");

fn readIntervalMs() i64 {
    return core.getState().config.bar.systatus_interval_ms;
}

const render_buf_len: usize = 128;

// Closed-core / open-module: the CLOSED CORE is this file (`Sub` + the
// per-segment poll/render machinery); the OPEN MODULES are the sibling files,
// each binding `pub const sub: Sub`, and membership in `subs` -- and therefore
// a bar segment named after it -- comes from FILE PRESENCE alone.
//
// To add a readout: drop `foo.zig` beside this file exporting `pub const sub`.

pub const Sub = struct { name: []const u8, label: []const u8, read: *const fn () ?Sample };

pub const Binding = Sub;

pub const Sample = struct { text: []const u8 };

pub fn percentSample(buf: []u8, value: u8) Sample {
    return .{ .text = std.fmt.bufPrint(buf, "{d}%", .{value}) catch "?" };
}

pub const subs = @import("bar.systatus_subs").subs;

const FileRead = struct { bytes: []const u8, truncated: bool };

pub fn readFileChecked(path: []const u8, buf: []u8) ?FileRead {
    const io = std.Options.debug_io;
    var f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    const n = f.readPositionalAll(io, buf, 0) catch return null;
    return .{ .bytes = buf[0..n], .truncated = n == buf.len };
}

const miss_tolerance: u8 = 3;

const absent_reprobe_ms: i64 = 30_000;

const Readout = struct { core: polled.CoreState = .{}, misses: u8 = 0, absent: bool = false, last: [render_buf_len]u8 = undefined, len: usize = 0, value_start: usize = 0, value_len: usize = 0 };
var g_readouts: [subs.len]Readout = @splat(.{});

const Policy = struct {
    pub const State = Readout;
    pub const width_redraw_on_consume = true;
    pub const width_redraw_on_paint = false;

    pub fn states() []Readout {
        return &g_readouts;
    }
    pub fn name(comptime idx: usize) []const u8 {
        return subs[idx].name;
    }
    pub fn intervalAfterRead(idx: usize) i64 {
        // The read just updated `absent`: a readout that collapsed on this
        // tick backs off, one that recovered returns to the fast cadence.
        return if (g_readouts[idx].absent) absent_reprobe_ms else readIntervalMs();
    }
    pub fn read(idx: usize) bool {
        return refresh(idx);
    }
    pub fn beforeRead(_: usize) void {}
    pub fn extraDeadlineMs(_: usize) ?i64 {
        return null;
    }
    pub fn deadlineCapMs(idx: usize) i64 {
        // An absent readout still wakes, but only for the slow re-probe.
        return if (g_readouts[idx].absent) absent_reprobe_ms else readIntervalMs();
    }
    pub fn onArm(_: usize) void {}
    pub fn present(_: usize) bool {
        // Collapse is expressed through the painted width, not presence: an
        // unreadable readout reports a zero span and `onPainted` stores it.
        return true;
    }
    pub fn reserveProbe(_: usize) ?u16 {
        return null;
    }
};
const Lifecycle = polled.Lifecycle(Policy);

const Rendered = struct { text: []const u8, value_start: usize, value_len: usize };

pub fn render(label: []const u8, sample: Sample, buf: []u8) Rendered {
    var n = appendText(buf, 0, label);
    n = appendText(buf, n, " ");
    const value_start = n;
    n = appendText(buf, n, sample.text);
    return .{
        .text = buf[0..n],
        .value_start = value_start,
        // Truncation must shorten the span, or it would point past `text`.
        .value_len = n - value_start,
    };
}

fn appendText(dst: []u8, start: usize, text: []const u8) usize {
    if (start >= dst.len) return start;
    const n = @min(dst.len - start, text.len);
    @memcpy(dst[start..][0..n], text[0..n]);
    return start + n;
}

fn refresh(idx: usize) bool {
    const sub = subs[idx];
    const st = &g_readouts[idx];

    var buf: [render_buf_len]u8 = undefined;
    var n: usize = 0;
    var value_start: usize = 0;
    var value_len: usize = 0;
    if (sub.read()) |sample| {
        st.misses = 0;
        // Recovering from absence re-fills the rendered text, so the ordinary
        // `changed` check below requests the redraw and the width store
        // re-expands the slot -- only the latch itself has to be cleared.
        st.absent = false;
        const r = render(sub.label, sample, buf[0..]);
        n = r.text.len;
        value_start = r.value_start;
        value_len = r.value_len;
    } else {
        // Sticky last-good: within the tolerance window KEEP whatever is
        // already in `st.last` and report no change, so the segment keeps
        // painting the last known-good reading. Once the window is exhausted
        // fall through with n == 0, which is the real collapse.
        if (st.misses < miss_tolerance) st.misses += 1;
        if (st.misses < miss_tolerance) return false;
        // Tolerated window exhausted: genuinely absent, so latch it and let
        // the poll back off to the slow re-probe cadence.
        st.absent = true;
    }

    const changed = st.len != n or !std.mem.eql(u8, st.last[0..n], buf[0..n]);
    @memcpy(st.last[0..n], buf[0..n]);
    st.len = n;
    st.value_start = value_start;
    st.value_len = value_len;
    return changed;
}

fn invalidateFor(comptime idx: usize) void {
    Lifecycle.disarmFor(idx);
}

fn drawFor(comptime idx: usize, ctx: *contract.DrawCtx, x: u16) !contract.Painted {
    const c = segmod.castDraw(ctx);
    const st = &g_readouts[idx];
    // First draw arms the readout: prime the text so it isn't empty.
    Lifecycle.arm(idx);

    // Nothing to show this tick: render nothing (zero width) so an absent
    // readout -- no battery, unreadable file -- takes no space. The reserved
    // slot collapses on the next re-layout.
    if (st.len == 0) {
        // An absent readout paints nothing. Reporting a 0 width is enough:
        // the bar feeds it back through onPainted, whose store raises the
        // redraw request on change, so the collapse needs no private
        // bookkeeping here.
        return contract.Painted.nothing(x);
    }

    // The stored offsets go straight to the painter; no subslice is
    // manufactured here just to carry a position.
    const end_x = try drawing.drawPaddedSegmentValue(c.dc, c.config, c.height, x, subs[idx].name, st.last[0..st.len], st.value_start, st.value_len, c.config.segmentProps(subs[idx].name));

    // Report the ACTUAL painted width, not the row reservation: the row must
    // follow the text or the segment locks onto the startup probe and paints
    // over its right neighbors ("RAM 42%" clipped by the next slot). The bar
    // feeds it back through onPainted, which raises the redraw on change.
    return contract.Painted.span(x, end_x);
}

pub fn segmentFor(comptime i: usize) contract.Segment {
    const Hooks = struct {
        fn draw(ctx: *contract.DrawCtx, x: u16) anyerror!contract.Painted {
            return drawFor(i, ctx, x);
        }
        fn invalidate() void {
            invalidateFor(i);
        }
    };
    return Lifecycle.segmentFor(i, .{ .name = subs[i].name, .clickable = false, .draw = Hooks.draw }, Hooks.invalidate);
}

pub const segments: [subs.len]contract.Segment = blk: {
    var out: [subs.len]contract.Segment = undefined;
    for (0..subs.len) |i| out[i] = segmentFor(i);
    break :blk out;
};
