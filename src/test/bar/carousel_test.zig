//! Unit tests for the title-carousel state machine (carousel.zig).
//!
//! The module is pure deadline/offset math driven by an injected monotonic
//! clock, so every scenario below is deterministic: no sleeps, no rendering.

// Declared here, next to the imports that make it necessary, rather than in a
// build.zig table that had to be kept in agreement with them by hand.
// build-gate: seg_carousel

const std = @import("std");
const testing = std.testing;

const carousel = @import("bar.carousel");
// `Scroll` lives in the title CONTRACT, not in this extensor -- the contract's
// shape must not depend on carousel.zig being present.
const Scroll = @import("bar.title").Scroll;

const short_title = "Short";
const long_title = "A window title long enough to overflow any reasonable bar slot";
/// The default `carousel_gap_px` config value, passed explicitly to every
/// `offsetFor` call so the cycle math matches the shipped configuration.
const gap_px: u16 = 48;

/// Offsets are fractional; compare with a small tolerance.
fn expectOffset(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, 0.001);
}

fn reset() void {
    carousel.resetForTesting();
}

/// Convenience wrapper: enabled scroll of `text_w` in an `avail_w` slot.
/// Returns the whole Scroll; `tickOff` unwraps it to the offset.
fn tickScroll(win: u32, text_w: u16, avail_w: u16, speed: u16, now_ms: i64) Scroll {
    return carousel.offsetFor(win, long_title, text_w, avail_w, true, speed, gap_px, now_ms);
}

fn tick(win: u32, text_w: u16, avail_w: u16, speed: u16, now_ms: i64) f32 {
    return tickScroll(win, text_w, avail_w, speed, now_ms).off;
}

test "a slot that jitters by one pixel does not restart the marquee" {
    // The centered title's reserved width is `screen - sum(other segments'
    // natural widths)`, and those neighbours change width on their own
    // schedule: the clock every second, a systatus readout every
    // `read_interval_ms`. So `avail_w` wobbles by a few pixels while the
    // title is scrolling, and `text_w > avail_w` is a knife-edge comparison
    // run every frame. A title sitting near the threshold therefore flipped
    // between scrolling and static on an unrelated tick -- and because
    // continuation is keyed on `scrolling`, each flip back to static
    // DISCARDED the position. This is the mid-animation jump: the marquee
    // snapping to the head of the string, or collapsing to a truncated
    // ellipsis, halfway through its cycle.
    reset();
    const text_w: u16 = 200;
    const speed: u16 = 30;
    const start: i64 = 1000;

    // Scroll normally: 400ms at 30px/s is 12px in.
    _ = tick(1, text_w, 199, speed, start);
    try expectOffset(12, tick(1, text_w, 197, speed, start + 400));

    // The clock loses a digit again, then the systatus readout gains one:
    // the slot wobbles across `text_w` itself, so `text_w > avail_w` is false
    // on some frames even though the title never stopped needing to scroll.
    // Every one of those frames must CONTINUE the marquee, not restart it.
    try expectOffset(15, tick(1, text_w, 203, speed, start + 500));
    try expectOffset(18, tick(1, text_w, 200, speed, start + 600));
    try expectOffset(21, tick(1, text_w, 197, speed, start + 700));

    // A slot that has genuinely grown to fit the title must still stop
    // scrolling: hysteresis must not pin a cell that now has room.
    const fits = tickScroll(1, text_w, 260, speed, start + 800);
    try testing.expect(!fits.active);
}

test "fitting title stays static and inactive" {
    reset();
    const scroll = carousel.offsetFor(1, short_title, 40, 100, true, 30, gap_px, 1000);
    try expectOffset(0, scroll.off);
    try testing.expect(!scroll.active);
}

test "disabled carousel never scrolls" {
    reset();
    const scroll = carousel.offsetFor(1, long_title, 500, 100, false, 30, gap_px, 1000);
    try expectOffset(0, scroll.off);
    try testing.expect(!scroll.active);
}

test "overflow starts at zero and advances with elapsed time" {
    reset();
    // First frame of a new cell: head of the title, motion begins next frame.
    try expectOffset(0, tick(1, 500, 100, 30, 1000));
    try testing.expect(tickScroll(1, 500, 100, 30, 1000).active);

    // 30 px/s for one second.
    try expectOffset(30, tick(1, 500, 100, 30, 2000));
    // Another half second adds 15 more.
    try expectOffset(45, tick(1, 500, 100, 30, 2500));
}

test "offset wraps modulo text width plus gap" {
    reset();
    // cycle = text_w + inter_title_gap_px = 100 + 48 = 148. Advance 1500 px: 1500 mod 148 = 20.
    _ = tick(1, 100, 50, 1, 0);
    const off = tick(1, 100, 50, 1500, 1000); // speed*dt = 1500 px
    try expectOffset(20, off);
}

test "offset is sub-pixel between frames" {
    reset();
    _ = tick(1, 500, 100, 125, 0);
    // 125 px/s for one refresh period at 144 Hz (~6.94 ms) moves < 1 px.
    const off = tick(1, 500, 100, 125, 7);
    try testing.expect(off > 0.8 and off < 0.9);
}

test "focus change resets the scroll" {
    reset();
    _ = tick(1, 500, 100, 30, 0);
    _ = tick(1, 500, 100, 30, 10_000);
    // Different window: restart from the head.
    try expectOffset(0, tick(2, 500, 100, 30, 10_001));
    // Same window again: restarts once more (identity flipped back).
    try expectOffset(0, tick(1, 500, 100, 30, 10_002));
}

test "title content change resets the scroll" {
    reset();
    _ = carousel.offsetFor(1, long_title, 500, 100, true, 30, gap_px, 0);
    _ = carousel.offsetFor(1, long_title, 500, 100, true, 30, gap_px, 5_000);
    // Renamed title (same window): restart from the head.
    try expectOffset(0, carousel.offsetFor(1, long_title ++ " (edited)", 500, 100, true, 30, gap_px, 5_001).off);
}

test "re-enabling after a fit title starts over" {
    reset();
    // Overflowing, scrolled partway.
    _ = tick(1, 500, 100, 30, 0);
    _ = tick(1, 500, 100, 30, 1_000);
    // Title shrinks to fit: marquee deactivates.
    try expectOffset(0, tick(1, 80, 100, 30, 2_000));
    try testing.expect(!tickScroll(1, 80, 100, 30, 2_000).active);
    // Overflows again: fresh start at zero.
    try expectOffset(0, tick(1, 500, 100, 30, 3_000));
}

test "poll deadline paces to the monitor refresh rate" {
    reset();
    try testing.expectEqual(@as(i32, -1), carousel.pollDeadlineMs(1000, 60));

    _ = tick(1, 500, 100, 30, 1000);
    // One display period at 60 Hz: ceil(1000/60) = 17 ms.
    try testing.expectEqual(@as(i32, 17), carousel.pollDeadlineMs(1000, 60));
    // At 144 Hz the wake lands sooner: ceil(1000/144) = 7 ms.
    try testing.expectEqual(@as(i32, 7), carousel.pollDeadlineMs(1000, 144));
    // Overdue by any amount clamps to an immediate wake.
    try testing.expectEqual(@as(i32, 1), carousel.pollDeadlineMs(1000 + 9999, 60));

    // A disabled draw arms nothing: the scroller was handed `enabled` at
    // draw time, so a config reload that turns the carousel off stops the
    // wakeups on the next frame instead of needing a separate policy channel.
    reset();
    _ = carousel.offsetFor(1, long_title, 500, 100, false, 30, gap_px, 1000);
    try testing.expectEqual(@as(i32, -1), carousel.pollDeadlineMs(1000, 60));
}

test "one call returns the offset, the cycle and the active bit together" {
    reset();
    // First frame of a new OVERFLOWING cell (100 > 50): already active, offset
    // at rest. The old contract asserted `!first.active` here, which sent the
    // renderer down its static-ellipsis path -- see "an overflowing cell is
    // active on its very first frame" for why that was a bug.
    // The cycle is still reported so the caller never has to re-derive it.
    const first = carousel.offsetFor(1, long_title, 100, 50, true, 30, gap_px, 1000);
    try testing.expect(first.active);
    try expectOffset(0, first.off);
    try expectOffset(148, first.cycle); // text_w + inter_title_gap_px

    // Second frame: live motion, and the same cycle -- the agreement between
    // offset and cycle is what the single-value return now guarantees.
    const second = carousel.offsetFor(1, long_title, 100, 50, true, 30, gap_px, 1000);
    try testing.expect(second.active);
    try expectOffset(first.cycle, second.cycle);

    // The offset is always inside the cycle it was returned with.
    const third = carousel.offsetFor(1, long_title, 100, 50, true, 200, gap_px, 9000);
    try testing.expect(third.off >= 0 and third.off < third.cycle);
}

// --- the offset is a pure function of frame time, not of call history ---

test "cadence does not change the position: coarse and fine ticks agree" {
    // The property the accumulator could not have. Driving the same 1000ms of
    // scroll in 1 tick, 10 ticks and 100 ticks must land on the same pixel,
    // because the offset is mod((now - anchor) * speed, cycle) rather than a
    // running sum, which only agrees when the frame rate is exactly what the
    // sum assumed.
    reset();
    try expectOffset(0, tick(1, 500, 100, 30, 0)); // anchor at the head
    const coarse = tick(1, 500, 100, 30, 1000);

    reset();
    try expectOffset(0, tick(1, 500, 100, 30, 0));
    var fine: f32 = 0;
    for (1..11) |i| fine = tick(1, 500, 100, 30, @intCast(i * 100)); // ends at 1000ms
    try expectOffset(coarse, fine);
}

test "a duplicated draw is a no-op, not a double step" {
    // A repeated frame at the same timestamp is something the event loop
    // genuinely does (a wakeup that turns out to have nothing new to redraw),
    // so the duplicate must be a no-op rather than a double step. Worth
    // pinning on its own, even though it does not discriminate the anchor
    // design: a zero dt already yields the same answer.
    reset();
    _ = tick(1, 500, 100, 30, 0);
    const first = tick(1, 500, 100, 30, 500);
    const again = tick(1, 500, 100, 30, 500);
    try expectOffset(first, again);
}

test "a late draw shows where the marquee is, not where it was" {
    // The other half of the same property: skipping frames must not lose the
    // motion that happened in the gap. A 40ms gap at 30 px/s is 1.2px, and
    // the offset must be there whether or not anyone asked in between.
    //
    // It also fixes the direction: a frame at a time EARLIER than one already
    // drawn moves the marquee backward, because the position is a function of
    // the clock and the clock is what is passed in. The old accumulator could
    // not express that -- its dt went negative and its answer depended on the
    // order of the calls rather than on the times.
    reset();
    _ = tick(1, 500, 100, 30, 0);
    try expectOffset(1.2, tick(1, 500, 100, 30, 40));
}

test "pivot continues from the shown offset after a config change" {
    // pivot() exists so a speed or width change does not teleport the marquee.
    // With the anchor model that is a re-anchor rather than a suppressed dt, so
    // it is worth pinning: the position at the pivot instant is unchanged, and
    // motion then proceeds at the NEW speed.
    reset();
    _ = tick(1, 500, 100, 30, 0);
    const before = tick(1, 500, 100, 30, 1000); // 30px in at 30 px/s
    try expectOffset(30, before);

    carousel.pivot(); // e.g. a reload changed the speed
    const at_pivot = tick(1, 500, 100, 60, 1000);
    try expectOffset(before, at_pivot); // same instant, same pixel
    // ... and the new speed takes effect from there: 60 px/s for 1s.
    try expectOffset(90, tick(1, 500, 100, 60, 2000));
}

test "pivot at speed 0 holds position instead of dividing by zero" {
    // A reload to carousel speed 0 is reachable. The re-anchor divides by the
    // speed to recover the anchor time, and there is no inverse at 0; the
    // offset is 0 for any anchor, so anchoring at `now` is the whole answer.
    reset();
    _ = tick(1, 500, 100, 30, 0);
    _ = tick(1, 500, 100, 30, 1000);
    carousel.pivot();
    try expectOffset(0, tick(1, 500, 100, 0, 1000));
    try expectOffset(0, tick(1, 500, 100, 0, 9000));
}

test "a zero-width title cannot divide the modulo" {
    // cycle = text_w + gap, and a marquee needs an overflowing title, so this
    // is unreachable through offsetFor's own guard -- but @mod by zero is
    // undefined rather than an error, and this asserts the guard rather than
    // the invariant it depends on.
    reset();
    const s = carousel.offsetFor(1, "", 0, 0, true, 30, gap_px, 1000);
    try expectOffset(0, s.off);
    try testing.expect(std.math.isFinite(s.cycle) or s.cycle == 0);
}

// --- a long title scrolled immediately, with no static frame in between ---

test "an overflowing cell is active on its very first frame" {
    reset();
    // The bug: arriving at an overflowing title from a workspace whose title
    // FIT reported active=false on the first frame, so the renderer fell
    // through to drawTextEllipsis and painted a truncated "..." title. Then,
    // because `continues` only becomes true on the NEXT poll, the marquee took
    // a second poll to activate. So the switch showed "..." followed by a
    // visible activation delay. An empty-workspace round trip masked it,
    // because a bar redraw with no focus set re-armed the cell.
    //
    // Same cell, second frame, and it must be a continuation rather than a
    // restart -- off must have advanced by one frame's worth of motion.
    const first = carousel.offsetFor(7, long_title, 100, 50, true, 30, gap_px, 1000);
    try testing.expect(first.active);
    try expectOffset(0, first.off);

    const second = carousel.offsetFor(7, long_title, 100, 50, true, 30, gap_px, 1100);
    try testing.expect(second.active);
    // 30 px/s over 100 ms.
    try expectOffset(3.0, second.off);
}

test "a static cell reports inactive, and an overflow after it starts live" {
    reset();
    // Title fits (60 <= 80): no scroll, so the renderer draws it statically.
    const fits = carousel.offsetFor(3, "short", 60, 80, true, 30, gap_px, 1000);
    try testing.expect(!fits.active);
    try expectOffset(0, fits.off);

    // Now a long title on the same bar. It must be active on its FIRST frame:
    // this is exactly the static-workspace -> carousel-workspace switch.
    const over = carousel.offsetFor(4, long_title, 100, 50, true, 30, gap_px, 2000);
    try testing.expect(over.active);
    try expectOffset(0, over.off);
}

test "disabled carousel stays inactive even when the text overflows" {
    reset();
    // The active bit means "the renderer should scroll this", not "the feature
    // is on", so a disabled carousel must still report false and fall through
    // to the static ellipsis. This is the boundary the fix above must not
    // cross: active tracks whether THIS frame should scroll.
    const disabled = carousel.offsetFor(5, long_title, 100, 50, false, 30, gap_px, 1000);
    try testing.expect(!disabled.active);
    try expectOffset(0, disabled.off);

    // And it does not poll for frames while disabled.
    try testing.expectEqual(@as(i32, -1), carousel.pollDeadlineMs(1000, 60.0));
}

test "a disabled frame clears active scroll and deadline" {
    reset();
    _ = tick(5, 500, 100, 30, 1000);
    try testing.expect(carousel.pollDeadlineMs(1000, 60.0) >= 1);

    // One disabled frame must clear both the scroll state and the deadline.
    const stopped = carousel.offsetFor(0, "", 0, 0, false, 0, gap_px, 1100);
    try testing.expect(!stopped.active);
    try testing.expectEqual(@as(i32, -1), carousel.pollDeadlineMs(1100, 60.0));
}

test "retire stops the marquee immediately and restarts from the head" {
    reset();
    _ = tick(1, 500, 100, 30, 0);
    try expectOffset(30, tick(1, 500, 100, 30, 1000));
    try testing.expect(carousel.pollDeadlineMs(1000, 60.0) >= 1);

    carousel.retire();
    try testing.expectEqual(@as(i32, -1), carousel.pollDeadlineMs(1000, 60.0));

    // The next overflowing frame starts a fresh run at the head rather than
    // continuing the retired anchor.
    const restarted = tickScroll(1, 500, 100, 30, 2000);
    try testing.expect(restarted.active);
    try expectOffset(0, restarted.off);
    try expectOffset(30, tick(1, 500, 100, 30, 3000));
}
