//! Threadless title marquee: overflowing focused titles scroll by elapsed time with a configured gap and wrap period.

const std = @import("std");
const title_mod = @import("title");

pub const sub: title_mod.Scroller = .{ .offsetFor = offsetFor, .pivot = pivot, .pollDeadlineMs = pollDeadlineMs, .retire = retire };

const scroll_exit_slack_px: u16 = 8;

const CarouselState = struct { anchor_ms: i64 = 0, shown_off_px: f32 = 0, last_drawn_ms: i64 = 0, active_win: u32 = 0, active_hash: u64 = 0, scrolling: bool = false, pivot_next_frame: bool = false };
var carouselState: CarouselState = .{};

pub fn offsetFor(win: u32, title: []const u8, text_w: u16, avail_w: u16, enabled: bool, speed_px_s: u16, gap_px: u16, now_ms: i64) title_mod.Scroll {
    carouselState.last_drawn_ms = now_ms;
    const pivoting = carouselState.pivot_next_frame;
    carouselState.pivot_next_frame = false;

    // Only hash while a running marquee might continue or start; static and
    // disabled cells skip the per-frame title scan entirely.
    const was_scrolling = carouselState.scrolling;
    var hash: ?u64 = null;
    var continues = false;
    if (was_scrolling and enabled and win == carouselState.active_win) {
        hash = std.hash.Wyhash.hash(0, title);
        continues = hash.? == carouselState.active_hash;
    }

    // Hysteresis: a scrolling cell stays scrolling until its slot grows to
    // fit the title with room to spare.
    const slack: u16 = if (continues) scroll_exit_slack_px else 0;
    const overflows = enabled and text_w > avail_w -| slack;
    const cycle: f32 = @as(f32, @floatFromInt(@as(u32, text_w) + gap_px));

    if (!overflows) {
        if (was_scrolling) {
            carouselState.scrolling = false;
            carouselState.anchor_ms = now_ms;
            carouselState.shown_off_px = 0;
        }
        return .{ .off = 0, .cycle = cycle, .active = false };
    }

    if (!continues) {
        carouselState.scrolling = true;
        carouselState.active_win = win;
        carouselState.active_hash = hash orelse std.hash.Wyhash.hash(0, title);
        carouselState.anchor_ms = now_ms;
        carouselState.shown_off_px = 0;
        return .{ .off = 0, .cycle = cycle, .active = true };
    }

    const speed: f32 = @floatFromInt(speed_px_s);

    if (pivoting) {
        // Re-anchor so position at `now` matches the last shown offset; the
        // new speed/width may define a different cycle. Speed 0 has no inverse.
        carouselState.anchor_ms = if (speed > 0)
            now_ms - @as(i64, @intFromFloat(@round(carouselState.shown_off_px * 1000.0 / speed)))
        else
            now_ms;
    }

    const off: f32 = if (cycle > 0)
        @mod((@as(f32, @floatFromInt(now_ms - carouselState.anchor_ms))) * speed / 1000.0, cycle)
    else
        0;
    carouselState.shown_off_px = off;
    return .{ .off = off, .cycle = cycle, .active = true };
}

pub fn pollDeadlineMs(now_ms: i64, hz: f64) i32 {
    if (!carouselState.scrolling) return -1;
    const period_ms: i64 = @intFromFloat(@ceil(1000.0 / @max(hz, 1.0)));
    const until_next = period_ms - (now_ms - carouselState.last_drawn_ms);
    return @intCast(@max(1, until_next));
}

pub fn pivot() void {
    carouselState.pivot_next_frame = true;
}

pub fn retire() void {
    carouselState = .{};
}

pub fn resetForTesting() void {
    retire();
}
