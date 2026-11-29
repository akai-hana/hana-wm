//! X-gated integration tests for the reconcile pipeline
//! (src/core/x11 + src/core/runtime). Runs the real engine -> Ctx -> sink
//! chain against a live X server and asserts the server state matches the
//! logged placements, plus the covering (fullscreen) winner/park branches.
//! Self-skips without a server so `zig build test` stays green headless.

// Declared here, next to the imports that make it necessary, rather than in a
// build.zig table that had to be kept in agreement with them by hand.
// build-gate: tiling, fullscreen

const std = @import("std");

const core = @import("core");
const model = @import("model");
const pipeline = @import("pipeline");
const window = @import("window");
const focus = @import("focus");
const fixture = @import("fixture");
const xcb = core.xcb;
const usable_area = @import("usable_area");
const reconcile = @import("reconcile");
const fullscreen = if (@import("build_options").has_fullscreen) @import("window.fullscreen") else struct {};

/// Two mapped windows, the arrangement most pipeline tests seed.
fn seedTwo(fx: *fixture.Fx) struct { u32, u32 } {
    const w1 = fx.createWindow();
    const w2 = fx.createWindow();
    window.mapRequest(w1, 0, true, null, null);
    window.mapRequest(w2, 0, true, null, null);
    fx.flush();
    return .{ w1, w2 };
}

test "pipeline: reconcile tiles to engine placements and records LastSent" {
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();

    const w1, const w2 = seedTwo(fx);

    try std.testing.expectEqual(w2, m.focused.?);
    const order = m.ws[m.current.index].tiled_order.items;
    try std.testing.expectEqual(w1, order[0]);
    try std.testing.expectEqual(w2, order[1]);

    // Both windows land exactly on their engine placements.
    try fx.expectTiledGeometry(w1);
    try fx.expectTiledGeometry(w2);

    // The sent ledger matches the actual server geometry.
    const lr = reconcile.lastRectFor(w1) orelse return error.NoLedgerEntry;
    const g1 = fx.geometry(w1) orelse return error.ClosedWindow;
    try std.testing.expectEqual(lr.width, g1.width);
    try std.testing.expectEqual(lr.height, g1.height);
    try std.testing.expectEqual(lr.x, @as(i32, g1.x));
    try std.testing.expectEqual(lr.y, @as(i32, g1.y));
}

test "pipeline: fullscreen winner covers the screen and parks siblings" {
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();
    const cs = core.getState();

    const w1, const w2 = seedTwo(fx);

    fullscreen.fullscreenToggleWindow(w2);
    fx.flush();

    try std.testing.expectEqual(w2, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));
    const e2 = m.store.get(w2) orelse return error.UnknownWindow;
    try std.testing.expect(e2.presence == .covering);

    const g = fx.geometry(w2) orelse return error.ClosedWindow;
    try std.testing.expectEqual(@as(i32, 0), @as(i32, g.x));
    try std.testing.expectEqual(@as(i32, 0), @as(i32, g.y));
    try std.testing.expectEqual(cs.screen.width_in_pixels, g.width);
    try std.testing.expectEqual(cs.screen.height_in_pixels, g.height);
    try std.testing.expectEqual(@as(u16, 0), g.border_width); // edge-to-edge, no border
    try fx.expectParked(w1);
}

test "pipeline: fullscreen switch moves the claim; exit restores tiled" {
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();

    const w1, const w2 = seedTwo(fx);

    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();
    try std.testing.expectEqual(w1, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));
    // The covering winner owns the screen, so it owns keyboard focus too
    // (the toggle ran against an unfocused w1, e.g. an EWMH request).
    try std.testing.expectEqual(w1, m.focused.?);
    try std.testing.expectEqual(w1, fx.inputFocus());

    // Direct covering hand-off: claiming a second window while occupied.
    fullscreen.fullscreenToggleWindow(w2);
    fx.flush();
    try std.testing.expectEqual(w2, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));
    try fx.expectParked(w1);
    // Focus follows the claim: the new occupant must get the screen's
    // keystrokes, not the displaced one.
    try std.testing.expectEqual(w2, m.focused.?);
    try std.testing.expectEqual(w2, fx.inputFocus());

    // Exit: both windows return to their tiled placements.
    fullscreen.fullscreenToggleWindow(w2);
    fx.flush();
    try std.testing.expect(model.coveringOccupantOn(m, m.current, .anchored_or_visible) == null);
    try fx.expectTiledGeometry(w1);
    try fx.expectTiledGeometry(w2);
    // Exit leaves focus with the window that left fullscreen.
    try std.testing.expectEqual(w2, m.focused.?);
    try std.testing.expectEqual(w2, fx.inputFocus());
}

test "reported flow: cover w1, spawn w2 under cover, cover w2 keeps focus on w2" {
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();

    const w1 = fx.createWindow();
    const w2 = fx.createWindow();
    // Like a real client: map before MapRequest and before X input focus can
    // legally target the window (set_input_focus on an unmapped window is a
    // BadMatch, silently ignored).
    _ = xcb.xcb_map_window(fx.conn, w1);
    _ = xcb.xcb_map_window(fx.conn, w2);
    fx.flush();
    window.mapRequest(w1, 0, true, null, null);
    fx.flush();
    try std.testing.expectEqual(w1, m.focused.?);
    try std.testing.expectEqual(w1, fx.inputFocus());

    // 1. Fullscreen w1 (keybinding on the focused window).
    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();
    try std.testing.expectEqual(w1, m.focused.?);
    try std.testing.expectEqual(w1, fx.inputFocus());
    try std.testing.expectEqual(w1, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));

    // 2. Open w2 while w1 is still fullscreened.
    window.mapRequest(w2, 0, true, null, null);
    fx.flush();
    try std.testing.expectEqual(w2, m.focused.?);
    try std.testing.expectEqual(w2, fx.inputFocus());

    // 3. Fullscreen w2 on top of the old fullscreened window.
    fullscreen.fullscreenToggleWindow(w2);
    fx.flush();
    try std.testing.expectEqual(w2, m.focused.?);
    try std.testing.expectEqual(w2, fx.inputFocus());
    try std.testing.expectEqual(w2, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));
}

// The deferred bar transition is resolved from MODEL TRUTH, and the
// pending entry is per-window. Two failure modes this pins against: dropping
// a second window's pending intent, and re-showing the bar whenever a
// window's ConfigureNotify stops reporting screen dimensions -- even if the
// model still recorded a covering occupant.
test "pipeline: deferred bar waits for model truth and keeps per-window entries" {
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const cs = core.getState();
    const sw: u16 = @intCast(cs.screen.width_in_pixels);
    const sh: u16 = @intCast(cs.screen.height_in_pixels);
    const small_w: u16 = sw / 2;
    const small_h: u16 = sh / 2;

    const w1, const w2 = seedTwo(fx);

    // 1. A pending HIDE is not confirmed by a non-fullscreen report: the
    //    window must REPORT screen dimensions before the bar moves.
    //    w1 has to be COVERING for a hide to confirm at all, because the
    //    decision is MODEL TRUTH, not the reported numbers -- which is
    //    exactly what step 2 asserts.
    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();
    fullscreen.armPendingBarHide(w1);
    const before = core.fullscreen.rev();
    fullscreen.notifyConfigureIfPending(w1, small_w, small_h);
    try std.testing.expectEqual(before, core.fullscreen.rev());
    //    The entry survived, so a later matching report still resolves it.
    fullscreen.notifyConfigureIfPending(w1, sw, sh);
    try std.testing.expectEqual(before + 1, core.fullscreen.rev());
    //    Back to NOT covering, which is the premise step 2 depends on.
    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();

    // 2. MODEL TRUTH gates the bar hide. Screen-sized dimensions with a model that
    //    says NOT covering must NOT move the bar: that combination is a client
    //    reporting fullscreen-shaped geometry after being told to leave, and
    //    hiding the bar there is the bug this gate exists to prevent.
    fullscreen.armPendingBarHide(w1);
    const before2 = core.fullscreen.rev();
    fullscreen.notifyConfigureIfPending(w1, sw, sh);
    try std.testing.expectEqual(before2, core.fullscreen.rev());

    // 3. PER WINDOW: arming w2 must not evict w1's pending entry.
    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();
    const before3 = core.fullscreen.rev();
    fullscreen.armPendingBarHide(w1);
    fullscreen.armPendingBarShow(w2);
    fullscreen.notifyConfigureIfPending(w2, small_w, small_h);
    //    w2's show resolved only because w1 no longer covers the screen.
    try std.testing.expectEqual(before3 + 1, core.fullscreen.rev());
    //    w1's own entry is still pending and still hidden-intent: a second
    //    report resolves it on its own account, not as w2's leftover.
    const before4 = core.fullscreen.rev();
    fullscreen.notifyConfigureIfPending(w1, small_w, small_h);
    try std.testing.expectEqual(before4, core.fullscreen.rev());
    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();
    fullscreen.notifyConfigureIfPending(w1, sw, sh);
    try std.testing.expectEqual(before4 + 1, core.fullscreen.rev());

    // 4. A pending SHOW for a window that still covers does not move the bar:
    //    non-fullscreen dimensions are the show's confirmation, and the model
    //    must also agree nothing covers. w1 has to be IN fullscreen for this
    //    to mean anything: step 3 toggled it back OUT, so the "still covers"
    //    premise must be re-established below.
    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();
    const before5 = core.fullscreen.rev();
    fullscreen.armPendingBarShow(w1);
    fullscreen.notifyConfigureIfPending(w1, small_w, small_h);
    try std.testing.expectEqual(before5, core.fullscreen.rev()); // w1 still covers
    fullscreen.fullscreenToggleWindow(w1);
    fx.flush();
    // The exit bumps the fact ITSELF, on purpose (fullscreen.zig: "the deferred
    // bar-show arm waits for a non-fullscreen ConfigureNotify, which never
    // arrives when a window's restored anchor IS the screen size"). Because the
    // toggle therefore answers the question, it also RETIRES the arm it left
    // behind, so the ConfigureNotify has nothing left to decide and no second
    // bump happens: a still-armed entry republishing the identical bar state
    // would be a redundant repaint on every fullscreen exit.
    const after_toggle = core.fullscreen.rev();
    fullscreen.notifyConfigureIfPending(w1, small_w, small_h);
    try std.testing.expectEqual(after_toggle, core.fullscreen.rev());
}

// Exiting fullscreen on an UNFOCUSED window must not arm the deferred bar
// show on whatever window happens to own focus: that arm would outlive the
// exit (which resolves only the exiting window's intent) and a later
// ConfigureNotify from the focused window would publish a redundant bar
// state.
test "pipeline: unfocused fullscreen exit leaves no stale bar-show arm" {
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();
    const cs = core.getState();
    const small_w: u16 = @intCast(cs.screen.width_in_pixels / 2);
    const small_h: u16 = @intCast(cs.screen.height_in_pixels / 2);

    const w1, const w2 = seedTwo(fx);

    // Cover with w2, then move focus to w1 without changing the covering
    // winner (a pager activation can do exactly this).
    fullscreen.fullscreenToggleWindow(w2);
    fx.flush();
    focus.grabFocus(w1, .user_command);
    fx.flush();
    try std.testing.expectEqual(w1, m.focused.?);

    // Exit w2. The deterministic exit bump answers the bar question, and the
    // deferred show must have been armed for w2, not for w1.
    fullscreen.fullscreenToggleWindow(w2);
    fx.flush();
    const after_exit = core.fullscreen.rev();
    fullscreen.notifyConfigureIfPending(w1, small_w, small_h);
    try std.testing.expectEqual(after_exit, core.fullscreen.rev());
}

// Leaving fullscreen restores the bar, which re-claims screen space, which
// changes the usable area the windows must tile into. The claim lands while
// the grab is already held -- the fullscreen path unmaps and re-claims the bar
// inside the same grab that re-tiles the windows -- so `reconcileNow` has to
// read the claim LIVE. Trusting the snapshot `grabScoped` took would tile into
// the pre-claim work area: the bar comes back but the layout still sizes as
// though it were not there, until a workspace switch rebuilds the ctx.
test "pipeline: a claim taken after the grab still moves the tiles" {
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();

    const w1, const w2 = seedTwo(fx);
    try fx.expectTiledGeometry(w1);
    try fx.expectTiledGeometry(w2);

    // Before: the tiles fill the screen, starting at the layout's own gap.
    const before = fx.geometry(w1) orelse return error.ClosedWindow;

    // The bar re-claims the top edge INSIDE the grab -- the ordering this
    // test exercises.
    const claim_px: u16 = 30;
    {
        var g = pipeline.grabScoped();
        defer g.deinit();
        usable_area.setClaim(.top, claim_px);
        defer usable_area.releaseClaim();
        g.reconcileNow(.{});
    }
    fx.flush();

    // Every tiled window was pushed down by the claim and shrank to fit the
    // reduced area. Asserted against the BEFORE geometry as well as the claim,
    // because "fits inside the work area" alone is satisfied by geometry that
    // never moved -- which is exactly the bug.
    for ([_]u32{ w1, w2 }) |win| {
        const g = fx.geometry(win) orelse return error.ClosedWindow;
        try std.testing.expectEqual(
            @as(i32, before.y) + @as(i32, claim_px),
            @as(i32, g.y),
        );
        try std.testing.expect(g.height < before.height);
        // And the bottom edge respects the claimed work area (not the screen).
        const wa = usable_area.workArea(fx.scr);
        try std.testing.expect(
            @as(i32, g.y) + @as(i32, g.border_width) + @as(i32, g.height) <=
                @as(i32, wa.y) + @as(i32, wa.height),
        );
    }
}

test "pipeline: an explicit fullscreen SET is a no-op, not a toggle" {
    // Guards the `_NET_WM_FULLSCREEN_REQUEST` path. That message carries the
    // intended END STATE, so feeding it to a toggle inverts it: a browser
    // re-asserting fullscreen on an already-covered window (or the user
    // pressing F twice) would kick the window back out.
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();
    const w1, const w2 = seedTwo(fx);

    // Redundant "enter" on a window that is not covering yet.
    fullscreen.fullscreenSetWindow(w2, true);
    fx.flush();
    try std.testing.expectEqual(w2, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));

    // The idempotent repeat: the exact case a browser produces.
    fullscreen.fullscreenSetWindow(w2, true);
    fx.flush();
    try std.testing.expectEqual(w2, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));
    try std.testing.expectEqual(.covering, (m.store.get(w2) orelse return error.UnknownWindow).presence);

    // Redundant "leave" on a window that is not covering.
    fullscreen.fullscreenSetWindow(w1, false);
    fx.flush();
    try std.testing.expect(w1 != (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse w1));
    try std.testing.expectEqual(w2, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));

    // A genuine leave still works, and the occupant is cleared.
    fullscreen.fullscreenSetWindow(w2, false);
    fx.flush();
    try std.testing.expect(model.coveringOccupantOn(m, m.current, .anchored_or_visible) == null);
}

test "pipeline: an explicit fullscreen SET still switches an existing occupant" {
    // "Set fullscreen on w1" while w2 holds the screen must hand the screen
    // over rather than no-op: the no-op guard is state equality, and here the
    // states genuinely differ.
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();
    const w1, const w2 = seedTwo(fx);

    fullscreen.fullscreenSetWindow(w1, true);
    fx.flush();
    try std.testing.expectEqual(w1, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));

    fullscreen.fullscreenSetWindow(w2, true);
    fx.flush();
    try std.testing.expectEqual(w2, (model.coveringOccupantOn(m, m.current, .anchored_or_visible) orelse return error.NoOccupant));
    // The displaced occupant is moved offscreen, which is the observable form
    // of "parked" -- the model marks presence itself.
    try fx.expectParked(w1);
}

test "pipeline: a client's XSetInputFocus is reasserted back to model focus" {
    // P1-09/D7: FocusChange was selected on every managed window but nothing
    // consumed the events, so a client that legally XSetInputFocus-ed its own
    // toplevel left the SERVER focus stranded on the stealer while the model
    // (the truth source for borders and _NET_ACTIVE_WINDOW) kept naming the
    // old window -- keystrokes landed on the wrong client until the next
    // hover/click. The handler must push the server focus back without the
    // model ever adopting the steal.
    var fx = try fixture.setUp("pipeline_test");
    defer fx.deinit();
    const m = pipeline.state();

    const w1, const w2 = seedTwo(fx); // w2 is the newest admit: model.focused
    try std.testing.expectEqual(w2, m.focused.?);
    try std.testing.expectEqual(w2, fx.inputFocus());

    // The steal: a client moves the server's input focus behind the WM's
    // back. The server obeys (it is a legal request); the model does not move.
    _ = xcb.xcb_set_input_focus(fx.conn, xcb.XCB_INPUT_FOCUS_POINTER_ROOT, w1, 0);
    fx.flush();
    try std.testing.expectEqual(w1, fx.inputFocus());
    try std.testing.expectEqual(w2, m.focused.?);

    // Deliver the FocusIn the server generated for the steal, through the
    // same handler the production dispatch table routes it to. Round trip
    // first so the event is sitting in the connection's queue.
    const sync = fx.inputFocus();
    _ = sync;
    try std.testing.expect(deliverNormalFocusIn(fx, w1));
    fx.flush();

    // Reasserted: server focus and the EWMH advertisement agree with the
    // model again, and the model itself never moved.
    try std.testing.expectEqual(w2, m.focused.?);
    try std.testing.expectEqual(w2, fx.inputFocus());
    try std.testing.expectEqual(@as(?u32, w2), fx.rootActiveWindow());
}

/// Drains the connection's event queue (every event freed) and feeds each
/// NORMAL-mode FocusIn naming `win` through `window.handleFocusIn` -- the
/// production handler, on the production event shape. Returns whether at
/// least one such event was seen.
fn deliverNormalFocusIn(fx: *const fixture.Fx, win: u32) bool {
    var seen = false;
    while (xcb.xcb_poll_for_event(fx.conn)) |raw| {
        defer std.c.free(raw);
        if (raw.*.response_type & 0x7F != xcb.XCB_FOCUS_IN) continue;
        const e: *const xcb.xcb_focus_in_event_t = @ptrCast(@alignCast(raw));
        if (e.event != win or e.mode != xcb.XCB_NOTIFY_MODE_NORMAL) continue;
        window.handleFocusIn(e);
        seen = true;
    }
    return seen;
}
