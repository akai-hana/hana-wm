//! Systatus readout segments. Every readout sub is promoted to its OWN bar
//! segment ("cpu", "ram", "batt", ...) via `segmentFor(i)`, so each is
//! selected, ordered, and spaced independently in `[bar.layout.*]`. Readouts
//! refresh on a 2 s poll. All reads are plain file reads on the main thread
//! -- no subprocesses, no allocation -- so the cadence is effectively free.
//!
//! The readout modules keep binding `pub const sub: Sub`; this closed core
//! owns the machinery every readout shares: arm-on-first-draw, the poll
//! deadline, dirty redraw requests, and the "<label> <pct>%" render.
//!
//! The poll/redraw lifecycle itself lives in `engine/polled_segment.zig` and
//! is shared with slider: a readout supplies only its cadence, its read and
//! its absence policy. The slider's extra drag/scroll/commit machinery stays
//! in its own shell; see slider.zig.

const std = @import("std");
const drawing = @import("drawing");
const segmod = @import("segment");
const polled = @import("polled_segment");
const contract = @import("bar.contract");

const core = @import("core");

fn readIntervalMs() i64 {
    return core.getState().config.bar.systatus_interval_ms;
}

/// Length of the per-segment rendered-text buffers: room for "<label> <pct>%"
/// (worst-case label plus a 3-digit readout).
const render_buf_len: usize = 128;

// Closed-core / open-module: the CLOSED CORE is this file (`Sub` + the
// per-segment poll/render machinery); the OPEN MODULES are the sibling files,
// each binding `pub const sub: Sub`, and membership in `subs` -- and therefore
// a bar segment named after it -- comes from FILE PRESENCE alone.
//
// To add a readout: drop `foo.zig` beside this file exporting `pub const sub`.

pub const Sub = struct {
    /// Config identity ("ram", "cpu", ...): the name its bar segment is
    /// selected by in `[bar.layout.*]`.
    name: []const u8,
    /// Label prefix rendered before the value.
    label: []const u8,
    /// Current readout, or null when unreadable / not present this tick (the
    /// segment then renders nothing, zero width).
    read: *const fn () ?Sample,
};

/// The registry-facing spelling of this contract: build.zig types the
/// generated `systatus_subs` array through it, so no module names the struct.
pub const Binding = Sub;

/// One reading from a readout, carrying its DISPLAY text: the module owns
/// its own presentation; the core just paints two spans. `text` is borrowed
/// from storage the module owns; the core COPIES it into the render buffer.
pub const Sample = struct {
    /// Display form, e.g. "42%". Rendered in the segment's value colour.
    text: []const u8,
};

/// Builds a percentage `Sample` into `buf`, the common case.
pub fn percentSample(buf: []u8, value: u8) Sample {
    return .{ .text = std.fmt.bufPrint(buf, "{d}%", .{value}) catch "?" };
}

/// The readout registry, generated from file presence (build.zig).
pub const subs = @import("bar.systatus_subs").subs;

/// One file read, with truncation reported rather than hidden.
const FileRead = struct {
    bytes: []const u8,
    /// True when the read filled `buf` completely so the tail was dropped.
    /// Keeps a /proc/meminfo larger than the buffer distinguishable from a
    /// meminfo with no MemAvailable: truncation is an I/O problem, not "no RAM".
    truncated: bool,
};

/// Opens `path` and reads into `buf`, reporting whether the buffer was
/// filled. Null when absent/unreadable.
pub fn readFileChecked(path: []const u8, buf: []u8) ?FileRead {
    const io = std.Options.debug_io;
    var f = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer f.close(io);
    const n = f.readPositionalAll(io, buf, 0) catch return null;
    return .{ .bytes = buf[0..n], .truncated = n == buf.len };
}

/// Consecutive failed reads tolerated before a readout collapses. One
/// transient miss (a sysfs attribute mid-update, an EAGAIN on procfs) must
/// not blank the segment: collapsing on a single failure causes a visible
/// blink plus a spurious re-lay on every hiccup. After this many it is gone.
const miss_tolerance: u8 = 3;

/// How long a collapsed-ABSENT readout goes unprobed before one more chance.
/// Without this, a desktop with no battery pays eight futile opens every
/// 2 s forever; with a one-way latch it would never notice a hot-swapped
/// battery. The absent readout is silent (no slot) but not abandoned.
const absent_reprobe_ms: i64 = 30_000;

/// One readout's mutable state, indexed by registry position (segment i ==
/// subs[i]). `&g_readouts[idx]` hands the whole lifecycle to a helper.
const Readout = struct {
    /// Shared arm/poll/redraw lifecycle.
    core: polled.CoreState = .{},
    /// Consecutive failed reads; reset on every successful read. Drives the
    /// sticky last-good window (see `miss_tolerance`).
    misses: u8 = 0,
    /// True once `misses` exhausted its tolerance: the segment reserves
    /// nothing and its poll slows to `absent_reprobe_ms`. Cleared by the
    /// first success.
    absent: bool = false,
    /// The last rendered text ("<label> <value>"), owned here so the sticky
    /// last-good window (see `refresh`) can keep it without a second buffer.
    last: [render_buf_len]u8 = undefined,
    len: usize = 0,
    /// Byte range of the numeric readout ("42%") inside `last`; `value_len == 0`
    /// when there is no value this tick. The number paints in `_value`.
    value_start: usize = 0,
    value_len: usize = 0,
};
var g_readouts: [subs.len]Readout = @splat(.{});

/// The lifecycle policy for readouts: one fixed cadence, sticky absence with
/// a slow re-probe, and a raw painted width (no declared probe) because a
/// readout has no stable pre-paint size.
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
    pub fn intervalMs(_: usize) i64 {
        return readIntervalMs();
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

/// A rendered readout: the full segment text plus the span of the value within
/// it. Offsets, not a subslice, so the painter never has to recover a
/// position from an address.
const Rendered = struct {
    text: []const u8,
    value_start: usize,
    value_len: usize,
};

/// PURE: renders "<label> <value>" into `buf` from a sample. No globals,
/// no I/O, no latching -- the absence and tolerance POLICY stays in `refresh`,
/// so this half of the segment is directly testable.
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

/// Re-reads readout `idx` and renders "<label> <pct>%" into its `last` slot;
/// a failed read renders nothing (the segment goes zero-width). Returns true
/// when the rendered text changed.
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

/// Poll deadline for readout `idx`: the segment doesn't arm itself until its
/// first draw, so an unconfigured readout never wakes the loop. Returns -1
/// while unarmed, ms until the next read otherwise (0 = due now).
fn pollDeadlineMsFor(comptime idx: usize) i32 {
    return Lifecycle.pollDeadlineMsFor(idx);
}

/// Config reload: disarm the poll lifecycle so a readout removed from the
/// layout stops waking the loop; a surviving readout re-arms on its next draw.
/// The cached painted width stays so the recreated bar's first layout does not
/// collapse every readout to zero before repainting.
fn invalidateFor(comptime idx: usize) void {
    Lifecycle.disarmFor(idx);
}

fn onPollWakeupFor(comptime idx: usize) void {
    Lifecycle.onPollWakeupFor(idx);
}

/// A redraw is owed for either reason the segment can change shape: the
/// TEXT changed (refresh), or the painted WIDTH changed (widthState). The
/// shared lifecycle consumes both.
fn consumeRedrawRequestFor(comptime idx: usize) bool {
    return Lifecycle.consumeRedrawRequestFor(idx);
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

/// The bar-module binding for readout `i` (comptime so each instantiation is
/// a distinct segment with its own hooks into `subs[i]`'s state). Emitted by
/// build.zig per discovered readout, in `subs` order.
pub fn segmentFor(comptime i: usize) contract.Segment {
    const Hooks = struct {
        fn poll() i32 {
            return pollDeadlineMsFor(i);
        }
        fn wakeup() void {
            return onPollWakeupFor(i);
        }
        fn redraw() bool {
            return consumeRedrawRequestFor(i);
        }
        fn naturalWidth(frame: *const contract.Frame, fallback: u16) u16 {
            return Lifecycle.naturalWidthFor(i, frame, fallback);
        }
        fn draw(ctx: *contract.DrawCtx, x: u16) anyerror!contract.Painted {
            return drawFor(i, ctx, x);
        }
        /// Where the bar's painted-width report lands: this readout's own
        /// width state, which its naturalWidth hook reads back.
        fn onPainted(width: u16) void {
            Lifecycle.onPaintedFor(i, width);
        }
        fn invalidate() void {
            invalidateFor(i);
        }
    };
    return .{
        .name = subs[i].name,
        .clickable = false,
        .invalidate = Hooks.invalidate,
        .invalidateReloadCaches = Hooks.invalidate,
        .pollTimeoutMs = Hooks.poll,
        .onPollWakeup = Hooks.wakeup,
        .consumeRedrawRequest = Hooks.redraw,
        .naturalWidth = Hooks.naturalWidth,
        .draw = Hooks.draw,
        .onPainted = Hooks.onPainted,
    };
}
