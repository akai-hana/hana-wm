//! Interaction-shell tests for the slider core: wheel cursor retention across
//! quantized backend read-backs (odd and low-range spans), and the pending
//! commit target surviving a read between optimistic preview and flush.

// build-gate: seg_slider, level

const std = @import("std");
const shell = @import("bar.shell");
const slider = @import("bar.slider");
const submod = @import("bar.sub");
const bar_config = @import("bar.config");
const drawing = @import("drawing");
const testing = std.testing;

var g_min: i64 = 0;
var g_max: i64 = 87;
var g_raw: i64 = 0;
var g_display: u8 = 0;
var g_present: bool = true;
var g_writable: bool = true;
var g_cost: slider.CommitCost = .immediate;
var g_commits: usize = 0;
var g_last_commit: ?u8 = null;
var g_now: i64 = 0;

fn fakeNow() i64 {
    return g_now;
}

fn quantizedDisplay() u8 {
    return slider.pctFromRaw(i64, g_raw, g_min, g_max);
}

fn resetFake(min: i64, max: i64, raw: i64) void {
    g_min = min;
    g_max = max;
    g_raw = raw;
    g_display = quantizedDisplay();
    g_present = true;
    g_writable = true;
    g_cost = .immediate;
    g_commits = 0;
    g_last_commit = null;
    g_now = 1000;
}

fn fakeLevel() ?u8 {
    return if (g_present) g_display else null;
}

fn fakeWritable() bool {
    return g_writable;
}

fn fakeReadHook() bool {
    return false;
}

fn fakeCost() slider.CommitCost {
    return g_cost;
}

fn fakeWrite(w: slider.Write, pct: u8) void {
    switch (w) {
        .preview => g_display = pct,
        .commit => {
            g_raw = slider.rawFromPct(i64, pct, g_min, g_max);
            g_commits += 1;
            g_last_commit = pct;
        },
        .apply => {
            g_display = pct;
            g_raw = slider.rawFromPct(i64, pct, g_min, g_max);
            g_commits += 1;
            g_last_commit = pct;
        },
    }
}

fn fakeLabel(_: *const bar_config.Config, _: []u8) drawing.Label {
    return .{ .text = "", .value_start = 0, .value_len = 0 };
}

fn fakeSub() slider.Sub {
    return .{
        .name = "fake",
        .read_interval_ms = 1000,
        .level = fakeLevel,
        .writable = fakeWritable,
        .read = fakeReadHook,
        .write = fakeWrite,
        .commit_cost = fakeCost,
        .label = fakeLabel,
    };
}

fn newState() shell.SubState {
    return .{ .throttle = .{ .interval_ms = 80, .write = fakeWrite, .clock = fakeNow } };
}

/// Simulates a backend read landing in the shell: the control updates its
/// displayed level from the raw device value, then the shell attributes the
/// change to either its own commit or an external move.
fn backendRead(st: *shell.SubState) bool {
    const old = g_display;
    g_display = quantizedDisplay();
    const changed = old != g_display;
    shell.noteReadResult(st, changed);
    return changed;
}

test "leaf contract is shared by the slider core, shell and registry binding" {
    try testing.expect(submod.Binding == submod.Sub);
    try testing.expect(slider.Sub == submod.Sub);
    try testing.expect(slider.Write == submod.Write);
    try testing.expect(slider.CommitCost == submod.CommitCost);
    try testing.expect(shell.Write == submod.Write);
    try testing.expect(shell.CommitCost == submod.CommitCost);
}

test "wheel cursor survives quantized read-back on an odd span" {
    // 0..87: 50 % writes raw 44, which reads back as 51 %. A slow downward
    // scroll must not re-seed from 51 every tick and keep sending 50 %.
    resetFake(0, 87, 44);
    try testing.expectEqual(@as(u8, 51), g_display);
    var st = newState();
    const sub = fakeSub();

    try testing.expectEqual(shell.ScrollStep.changed, shell.scrollStep(sub, &st, -1));
    try testing.expectEqual(@as(?u8, 50), g_last_commit);
    try testing.expectEqual(@as(u8, 50), g_display);

    try testing.expect(backendRead(&st));
    try testing.expectEqual(@as(u8, 51), g_display);
    try testing.expect(!st.scroll_stale);

    try testing.expectEqual(shell.ScrollStep.changed, shell.scrollStep(sub, &st, -1));
    try testing.expectEqual(@as(?u8, 47), g_last_commit);
    try testing.expectEqual(@as(u16, 95), st.scroll_half);
}

test "wheel cursor climbs out of a low-range backend's quantized zero" {
    // 0..15: the first wheel step writes 2 %, which rounds to raw 0 and reads
    // back as 0 %. The next step must continue from the detent cursor (5 %),
    // not re-seed at 0 and repeat the same useless 2 % write forever.
    resetFake(0, 15, 0);
    try testing.expectEqual(@as(u8, 0), g_display);
    var st = newState();
    const sub = fakeSub();

    try testing.expectEqual(shell.ScrollStep.changed, shell.scrollStep(sub, &st, 1));
    try testing.expectEqual(@as(?u8, 2), g_last_commit);
    try testing.expect(backendRead(&st));
    try testing.expectEqual(@as(u8, 0), g_display);
    try testing.expect(!st.scroll_stale);

    try testing.expectEqual(shell.ScrollStep.changed, shell.scrollStep(sub, &st, 1));
    try testing.expectEqual(@as(?u8, 5), g_last_commit);
    try testing.expectEqual(@as(i64, 1), g_raw);
    try testing.expect(backendRead(&st));
    try testing.expectEqual(@as(u8, 7), g_display);
}

test "a read before flush preserves the owed commit target" {
    resetFake(0, 87, 35); // displays 40 %
    try testing.expectEqual(@as(u8, 40), g_display);
    g_cost = .rate_limited;
    var st = newState();
    const sub = fakeSub();

    // First step lands immediately (no prior commit): 40 -> 42.
    try testing.expectEqual(shell.ScrollStep.changed, shell.scrollStep(sub, &st, 1));
    try testing.expectEqual(@as(?u8, 42), g_last_commit);
    try testing.expectEqual(@as(?u8, null), st.throttle.pending_pct);

    // Second step inside the window previews 45 and owes the commit.
    try testing.expectEqual(shell.ScrollStep.changed, shell.scrollStep(sub, &st, 1));
    try testing.expectEqual(@as(usize, 1), g_commits);
    try testing.expectEqual(@as(?u8, 45), st.throttle.pending_pct);
    try testing.expectEqual(@as(u8, 45), g_display);

    // A read before the window opens observes the older device value (42 %
    // written as raw 37 quantizes to 43 %) and snaps the preview back. It
    // must neither invalidate the wheel cursor nor overwrite the target owed
    // for flush.
    try testing.expect(backendRead(&st));
    try testing.expectEqual(@as(u8, 43), g_display);
    try testing.expectEqual(@as(?u8, 45), st.throttle.pending_pct);
    try testing.expect(!st.scroll_stale);

    g_now += 80;
    st.throttle.flushOwed();
    try testing.expectEqual(@as(usize, 2), g_commits);
    try testing.expectEqual(@as(?u8, 45), g_last_commit);
    try testing.expectEqual(@as(?u8, null), st.throttle.pending_pct);
    _ = backendRead(&st);

    // A genuinely external move (no owed/landed commit to attribute) marks
    // the cursor stale; the next wheel re-seeds from the new live level.
    g_raw = slider.rawFromPct(i64, 20, g_min, g_max);
    try testing.expect(backendRead(&st));
    try testing.expectEqual(@as(u8, 20), g_display);
    try testing.expect(st.scroll_stale);

    try testing.expectEqual(shell.ScrollStep.changed, shell.scrollStep(sub, &st, 1));
    try testing.expectEqual(@as(u8, 22), g_display);
    try testing.expectEqual(@as(u16, 45), st.scroll_half);
}
