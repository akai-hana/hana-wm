//! Threadless title marquee: overflowing focused titles scroll by elapsed
//! time through pollDeadlineMs. All state is main-thread only.

const std = @import("std");
const title_mod = @import("title");

pub const sub: title_mod.Scroller = .{
    .offsetFor = offsetFor,
    .pivot = pivot,
    .pollDeadlineMs = pollDeadlineMs,
    .retire = retire,
};

/// Slot-growth hysteresis before a scrolling cell may stop: centered title
/// width wobbles a few pixels when a neighbour's digits change.
const scroll_exit_slack_px: u16 = 8;

/// Motion clock plus identity; position is a pure function of frame time.
/// `shown_off_px` is the last handed-out offset for pivot rebase.
const CarouselState = struct {
    anchor_ms: i64 = 0,
    shown_off_px: f32 = 0,
    last_drawn_ms: i64 = 0,
    active_win: u32 = 0,
    active_hash: u64 = 0,
    scrolling: bool = false,
    pivot_next_frame: bool = false,
};
var g: CarouselState = .{};

/// Returns the sub-pixel offset for this frame; `active` is true on the first
/// overflowing frame too, so the renderer never paints an ellipsis frame.
pub fn offsetFor(
    win: u32,
    title: []const u8,
    text_w: u16,
    avail_w: u16,
    enabled: bool,
    speed_px_s: u16,
    /// Gap between repeating copies, in px (config `carousel_gap_px`).
    gap_px: u16,
    now_ms: i64,
) title_mod.Scroll {
    g.last_drawn_ms = now_ms;
    const pivoting = g.pivot_next_frame;
    g.pivot_next_frame = false;

    const hash = std.hash.Wyhash.hash(0, title);
    const continues = g.scrolling and win == g.active_win and hash == g.active_hash;

    // Hysteresis: a scrolling cell stays scrolling until its slot grows to
    // fit the title with room to spare.
    const slack: u16 = if (continues) scroll_exit_slack_px else 0;
    const overflows = enabled and text_w > avail_w -| slack;
    g.scrolling = overflows;
    g.active_win = win;
    g.active_hash = hash;

    // `@mod` by zero is undefined, so guard cycle == 0.
    const cycle: f32 = @as(f32, @floatFromInt(text_w)) + @as(f32, @floatFromInt(gap_px));

    if (!overflows or !continues) {
        g.anchor_ms = now_ms;
        g.shown_off_px = 0;
        return .{ .off = 0, .cycle = cycle, .active = overflows };
    }

    const speed: f32 = @floatFromInt(speed_px_s);

    if (pivoting) {
        // Re-anchor so position at `now` matches the last shown offset; the
        // new speed/width may define a different cycle. Speed 0 has no inverse.
        g.anchor_ms = if (speed > 0)
            now_ms - @as(i64, @intFromFloat(@round(g.shown_off_px * 1000.0 / speed)))
        else
            now_ms;
    }

    const off: f32 = if (cycle > 0)
        @mod((@as(f32, @floatFromInt(now_ms - g.anchor_ms))) * speed / 1000.0, cycle)
    else
        0;
    g.shown_off_px = off;
    return .{ .off = off, .cycle = cycle, .active = true };
}

/// One display period at `hz`, rounded up; -1 when idle.
pub fn pollDeadlineMs(now_ms: i64, hz: f64) i32 {
    if (!g.scrolling) return -1;
    const period_ms: i64 = @intFromFloat(@ceil(1000.0 / @max(hz, 1.0)));
    const until_next = period_ms - (now_ms - g.last_drawn_ms);
    return @intCast(@max(1, until_next));
}

/// Rebase the clock at the next `offsetFor` so hidden gaps do not teleport.
pub fn pivot() void {
    g.pivot_next_frame = true;
}

pub fn retire() void {
    g = .{};
}

pub fn resetForTesting() void {
    retire();
}
