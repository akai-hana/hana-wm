//! Unit tests for the shared commit throttle state machine, which lives
//! in the slider shell (`shell.zig`). The scheduler takes an injected clock,
//! so tests advance a fake monotonic counter instead of sleeping or touching
//! the wall clock.

const std = @import("std");
const slider = @import("bar.slider");
const testing = std.testing;

var g_calls: usize = 0;
var g_last_pct: u8 = 0;
var g_now: i64 = 0;

fn fakeNow() i64 {
    return g_now;
}

/// The scheduler's target, in the shape it now holds: a `write` hook that
/// takes a `Write` mode. The test only ever drives the `.commit` path, so the
/// other two modes are the no-ops they would be for a control that only
/// records -- what is under test is WHEN a commit lands, not what a mode does.
fn record(w: slider.Write, pct: u8) void {
    if (w != .commit) return;
    g_calls += 1;
    g_last_pct = pct;
}

fn testThrottle() slider.Throttle {
    g_calls = 0;
    g_last_pct = 0;
    return .{ .interval_ms = 80, .write = record, .clock = fakeNow };
}

test "immediate commits apply on every event, never throttled" {
    g_now = 1000;
    var t = testThrottle();
    t.apply(.immediate, 50);
    t.apply(.immediate, 51);
    try testing.expectEqual(@as(usize, 2), g_calls);
    try testing.expectEqual(@as(u8, 51), g_last_pct);
    try testing.expectEqual(@as(?u8, null), t.pending_pct);
    try testing.expectEqual(@as(u32, 2), t.lands);
}

test "rate-limited commits throttle, coalesce, and flush the stored target" {
    g_now = 1000;
    var t = testThrottle();
    t.apply(.rate_limited, 40); // first spawn: the window is "elapsed"
    try testing.expectEqual(@as(usize, 1), g_calls);
    try testing.expectEqual(@as(?u8, null), t.pending_pct);

    t.apply(.rate_limited, 41); // inside the window: owed, not sent
    try testing.expectEqual(@as(usize, 1), g_calls);
    try testing.expectEqual(@as(?u8, 41), t.pending_pct);

    // A newer event replaces the owed target; the scheduler carries the
    // value itself, so the flush cannot pick up a stale backend read instead.
    t.apply(.rate_limited, 42);
    try testing.expectEqual(@as(?u8, 42), t.pending_pct);

    g_now = 1079;
    t.flushOwed(); // window not elapsed: still owed
    try testing.expectEqual(@as(usize, 1), g_calls);
    try testing.expectEqual(@as(?u8, 42), t.pending_pct);

    g_now = 1080;
    t.flushOwed(); // sweep lands the newest stored value
    try testing.expectEqual(@as(usize, 2), g_calls);
    try testing.expectEqual(@as(u8, 42), g_last_pct);
    try testing.expectEqual(@as(?u8, null), t.pending_pct);
}

test "finish lands an owed value at drag end regardless of the window" {
    g_now = 2000;
    var t = testThrottle();
    t.apply(.rate_limited, 10);
    try testing.expectEqual(@as(usize, 1), g_calls);

    g_now = 2010;
    t.apply(.rate_limited, 11); // owed
    t.finish(); // drag end force-lands the stored value
    try testing.expectEqual(@as(usize, 2), g_calls);
    try testing.expectEqual(@as(u8, 11), g_last_pct);
    try testing.expectEqual(@as(?u8, null), t.pending_pct);

    t.finish(); // nothing owed: no write
    try testing.expectEqual(@as(usize, 2), g_calls);
}

test "reset restarts the clock and clears an owed commit" {
    g_now = 3000;
    var t = testThrottle();
    t.apply(.rate_limited, 1);
    g_now = 3010;
    t.apply(.rate_limited, 2); // owed
    try testing.expectEqual(@as(?u8, 2), t.pending_pct);

    t.reset();
    try testing.expectEqual(@as(?u8, null), t.pending_pct);

    g_now = 3200; // well past the old window
    t.flushOwed(); // reset settled the owe, so nothing sends
    try testing.expectEqual(@as(usize, 1), g_calls);
}
