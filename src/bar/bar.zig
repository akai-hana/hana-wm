//! Status bar orchestrator: owns the bar window and drives segment lifecycle,
//! polls, draw, width, and click uniformly over the generated registry. Batched
//! redraw requests are capped by `max_batched_redraws`.

const std = @import("std");

const core = @import("core");
const xcb = core.xcb;
const usable_area = @import("usable_area");
const log = std.log.scoped(.bar);

const types = @import("types");

const focus = @import("focus");
const pipeline = @import("pipeline");
const model = @import("model");
const query = @import("query");

const window = @import("window");

const drawing = @import("drawing");
const metrics = @import("metrics");
const Metrics = metrics.Metrics;
const segmod = @import("segment");
const barwin = @import("win");

const visibility = @import("visibility");
const input_events = @import("input_events");
const render = @import("render");

const contract = @import("bar.contract");
const dispatch = @import("contract_dispatch");

const state = @import("state");
// State lives in the leaf state.zig so render/input_events can read it.
const Bar = state.Bar;
const State = state.State;
const anyBoolHook = segmod.anyBoolHook;
const gBar = &state.gBar;
const renderBar = state.renderBar;
const runVoidHook = segmod.runVoidHook;
const self_ticking_ids = segmod.self_ticking_ids;

/// Uniform poll wakeup: run module hooks, fold queued redraws, then draw.
pub fn onPollWakeup() void {
    const s = gBar.state orelse return;
    s.owed_redraw = false;
    runVoidHook(.onPollWakeup);
    _ = render.foldModuleRedraw(s);
    render.performDraw();
}

/// Shortest non-negative module poll deadline, or null when none wants a wake.
pub fn pollTimeoutMs() ?i32 {
    const s = gBar.state orelse return null;
    if (!s.vis.shown) return null;

    var nearest: ?i32 = null;
    for (segmod.all()) |m| {
        if (m.pollTimeoutMs) |h| {
            const t = h();
            if (t >= 0 and (nearest == null or t < nearest.?)) nearest = t;
        }
    }
    // Retry until the compositor owns the selection (for ARGB repaint).
    if (s.render.dc.compositorProbeTimeoutMs()) |t| {
        if (nearest == null or t < nearest.?) nearest = t;
    }
    // A deferred owed frame outranks all module deadlines.
    if (s.owed_redraw) return 0;
    return nearest;
}

/// Routes a keypress through every module that consumes one (chrome overlay).
pub fn chromeHandleKeypress(
    event: *const xcb.xcb_key_press_event_t,
    resolved_keysym: u32,
    matched: ?*const types.Action,
) bool {
    const key_event: contract.KeyPress = .{
        .response_type = event.response_type,
        .state = event.state,
        .detail = event.detail,
        .keysym = resolved_keysym,
    };
    return anyBoolHook(.handleKeypress, .{ &key_event, matched });
}

/// Toggles the chrome overlay through the resolved title module's click path.
pub fn chromeToggleOverlay() void {
    const s = gBar.state orelse return;
    if (input_events.titleIdBound(s)) |tb| {
        const is_right_click = true;
        input_events.dispatchClick(s, tb.id, 0, false, is_right_click);
    }
}

/// Bar-lifetime service handles; segments retain this pointer, so it must
/// outlive `init()`.
var g_bar_handlers: segmod.BarHandlers = undefined;

const BarSetup = struct {
    setup: barwin.BarWindowSetup,
    state: *State,
};

/// Creates bar window, draw context, and live state; frees partial work on error.
fn createBar(m: Metrics, y_pos: i16) !BarSetup {
    const height = m.height;
    const cs = core.getState();
    const setup = try barwin.createBarWindow(height, y_pos, cs.config.bar.needsArgb());
    errdefer barwin.destroyBarWindow(cs.conn, setup.win_id, setup.colormap);
    barwin.setWindowProperties(setup.win_id, height);
    const dc = try barwin.createDrawContext(setup, height, m.font_size);
    errdefer dc.deinit();
    log.info(
        "Bar transparency: {s}",
        .{if (setup.has_argb) "enabled (ARGB)" else "disabled (opaque)"},
    );
    const st = try State.init(
        cs.alloc,
        cs.conn,
        setup.win_id,
        setup.colormap,
        cs.screen.width_in_pixels,
        height,
        dc,
        cs.config.bar,
    );
    return .{ .setup = setup, .state = st };
}

// Lifecycle

pub fn init() !void {
    const cs = core.getState();
    std.debug.assert(cs.config.bar.enabled);
    barwin.initAtoms();
    const m = metrics.resolveBarMetrics();
    const bar = try createBar(m, barwin.calcBarYPos(cs.config.bar.bar_position, cs.screen.height_in_pixels, m.height));
    gBar.state = bar.state;
    errdefer deinit();
    usable_area.setSurfaceWindow(bar.setup.win_id);
    // Map before drawing: blits to unmapped windows are discarded.
    _ = xcb.xcb_map_window(cs.conn, bar.setup.win_id);
    render.performDraw();
    // Fold first-paint width reflows into the same initial frame.
    if (render.foldModuleRedraw(bar.state)) render.performDraw();
    _ = xcb.xcb_flush(cs.conn);
    g_bar_handlers = .{
        .presentForPrompt = presentForPrompt,
        .dismissAfterPrompt = dismissAfterPrompt,
        .isBarWindow = isBarWindow,
    };
    for (segmod.all()) |seg| if (seg.init) |f| try f(cs.alloc, @ptrCast(cs.conn), &g_bar_handlers);
    syncScreenClaim();
}

pub fn deinit() void {
    const alloc = core.getState().alloc;
    dispatch.callAll(contract.Segment, segmod.all(), .deinit, .{alloc});
    if (gBar.state) |s| {
        s.render.dc.deinit();
        s.deinit();
        gBar.state = null;
    }
    usable_area.releaseClaim();
    usable_area.clearSurfaceWindow();
}

pub fn reload() void {
    const old = gBar.state orelse {
        if (core.getState().config.bar.enabled) {
            init() catch |err| log.err("Bar init failed: {}", .{err});
        }
        return;
    };
    if (!core.getState().config.bar.enabled) {
        deinit();
        return;
    }
    applyReload(old, metrics.resolveBarMetrics()) catch |err| {
        log.err("Bar reload failed ({s}), keeping old bar", .{@errorName(err)});
    };
}

fn applyReload(old: *State, m: Metrics) !void {
    const height = m.height;
    const cs = core.getState();
    // Atomic swap: grabOnly because reload runs no geometry pass.
    const grab = pipeline.grabOnly();
    defer grab.deinit();
    // Caches are built against the old config; new config is already live.
    runVoidHook(.invalidateReloadCaches);
    const new_bar = createBar(m, barwin.calcBarYPos(cs.config.bar.bar_position, cs.screen.height_in_pixels, height)) catch |err| {
        return err;
    };
    const new_state = new_bar.state;
    new_state.vis.shown = old.vis.shown;
    new_state.vis.preferred = old.vis.preferred;
    gBar.state = new_state;
    usable_area.setSurfaceWindow(new_bar.setup.win_id);
    syncScreenClaim();
    if (new_state.vis.shown) _ = xcb.xcb_map_window(cs.conn, new_bar.setup.win_id);
    render.submitDrawBlockingFull();
    if (render.foldModuleRedraw(new_state)) render.performDraw();
    old.render.dc.deinit();
    old.deinit();
}

// Visibility wire glue: turns pure visibility policy into X11 map/unmap and
// screen-claim writes.

/// Publishes the bar's occupied edge pixels to core's usable-area math.
fn syncScreenClaim() void {
    const s = gBar.state orelse return;
    const cs = core.getState();
    const edge: usable_area.Edge = if (cs.config.bar.bar_position == .bottom) .bottom else .top;
    const px: u16 = if (s.vis.shown) s.render.height else 0;
    usable_area.setClaim(edge, px);
}

fn raiseBar() void {
    if (gBar.state) |s|
        _ = xcb.xcb_configure_window(
            s.win.conn,
            s.win.win_id,
            xcb.XCB_CONFIG_WINDOW_STACK_MODE,
            &[_]u32{xcb.XCB_STACK_MODE_ABOVE},
        );
}

/// Forces the bar mapped and on top while the inline prompt is active; pair
/// with `dismissAfterPrompt`.
fn presentForPrompt() void {
    const s = gBar.state orelse return;
    if (!s.vis.shown) {
        gBar.prompt_forced_visible = true;
        s.vis.shown = true;
        runVoidHook(.onBarShown);
        _ = xcb.xcb_map_window(s.win.conn, s.win.win_id);
        render.submitDrawBlockingFull();
    }
    raiseBar();
    _ = xcb.xcb_flush(s.win.conn);
}

/// Undoes `presentForPrompt` on prompt exit, recomputing natural visibility.
fn dismissAfterPrompt() void {
    const s = gBar.state orelse return;
    if (!gBar.prompt_forced_visible) return;
    gBar.prompt_forced_visible = false;
    const current_ws = query.getCurrentWorkspace() orelse 0;
    const should_show = visibility.keepPromptOverride(pipeline.state(), current_ws, s.vis.preferred);
    if (!should_show) {
        s.vis.shown = false;
        _ = xcb.xcb_unmap_window(s.win.conn, s.win.win_id);
    }
    syncScreenClaim();
    if (!should_show) _ = xcb.xcb_flush(s.win.conn);
}

/// Applies a visibility decision: map/unmap, draw when shown, publish the claim,
/// and optionally reconcile. `resize_parked` is true only for the user toggle.
fn applyVisibility(s: *State, should_be_visible: bool, do_reconcile: bool, resize_parked: bool) void {
    s.vis.shown = should_be_visible;
    const conn = core.getState().conn;
    // Publish before the grab: grabScoped snapshots workArea.
    syncScreenClaim();
    var grab: ?pipeline.ScopedGrab = null;
    if (do_reconcile) grab = pipeline.grabScoped();
    defer if (grab) |g| g.deinit();
    _ = if (should_be_visible) xcb.xcb_map_window(conn, s.win.win_id) else xcb.xcb_unmap_window(conn, s.win.win_id);
    // Draw after map so the blit lands in a mapped window.
    if (should_be_visible) {
        runVoidHook(.onBarShown);
        if (do_reconcile) {
            render.submitDrawBlockingFull();
        } else {
            render.requestFullRedraw();
        }
    }
    if (grab) |g| {
        g.reconcileNow(.{ .resize_parked = resize_parked });
        if (should_be_visible) raiseBar();
    }
}

/// Applies visibility for `ws` without triggering a reconcile.
fn updateBarVisibilityForWorkspace(ws: u8) void {
    applyVisibilityDecision(ws, false, false);
}

/// Unmaps the bar atomically from the fullscreen-enter grab; no-op when hidden.
fn hideBarForFullscreen() void {
    const s = gBar.state orelse return;
    if (!s.vis.shown) return;
    if (gBar.prompt_forced_visible) return;
    applyVisibility(s, false, false, false);
}

/// Reacts to core's fullscreen-occupancy fact change.
fn applyFullscreenVisibility(resize_parked: bool) void {
    applyVisibilityDecision(query.getCurrentWorkspace() orelse 0, true, resize_parked);
}

/// Computes desired visibility for `ws` and applies it when it differs.
fn applyVisibilityDecision(ws: u8, do_reconcile: bool, resize_parked: bool) void {
    const s = gBar.state orelse return;
    if (gBar.prompt_forced_visible) return;
    const decision = visibility.desiredVisibility(pipeline.state(), ws, s.vis.preferred);
    if (decision.should_be_visible == s.vis.shown) return;
    applyVisibility(s, decision.should_be_visible, do_reconcile, resize_parked);
    log.info(
        "Bar {s} for workspace {d} ({s})",
        .{ if (decision.should_be_visible) "shown" else "hidden", ws, @tagName(decision.reason) },
    );
}

// Public event handlers & queries

/// Moves the bar window to the configured edge and publishes its claim.
fn applyBarScreenPosition() i16 {
    const s = gBar.state orelse return 0;
    const cs = core.getState();
    const new_y = barwin.calcBarYPos(cs.config.bar.bar_position, cs.screen.height_in_pixels, s.render.height);
    barwin.setWindowProperties(s.win.win_id, s.render.height);
    render.requestFullRedraw();
    // Drop every recorded self-ticker bound so a stale tick cannot
    // region-scope a repaint before the layout pass re-records them.
    for (&s.clock.segs) |*sc| sc.valid = false;
    // Claim publish stays inside the grab/flush token.
    const grab = pipeline.grabScoped();
    defer grab.deinit();
    _ = xcb.xcb_configure_window(
        cs.conn,
        s.win.win_id,
        xcb.XCB_CONFIG_WINDOW_Y,
        &[_]u32{model.toXcbCoord(new_y)},
    );
    // Publishes the new edge to core BEFORE the caller's reconcile
    // re-derives any placement from it.
    syncScreenClaim();
    return new_y;
}

/// Flips the bar's configured edge and re-anchors; caller reconciles.
pub fn toggleBarSegmentAnchor() void {
    const cfg = &core.getState().config.bar;
    cfg.bar_position = switch (cfg.bar_position) {
        .top => .bottom,
        .bottom => .top,
    };
    _ = applyBarScreenPosition();
}

pub fn isBarWindow(win: u32) bool {
    return if (gBar.state) |s| s.win.win_id == win else false;
}

/// User-level visibility toggle; the only path with `resize_parked = true`.
pub fn setBarState(action: types.Action) void {
    const s = gBar.state orelse return;
    if (action == .toggle_bar_visibility) s.vis.preferred = !s.vis.preferred;
    applyFullscreenVisibility(true);
}

pub fn updateIfDirty() void {
    const s = gBar.state orelse return;

    // Fullscreen reaction runs even while hidden (may need to show on exit).
    const fullscreen_rev = core.fullscreen.rev();
    if (s.facts.fullscreen_rev != fullscreen_rev) {
        s.facts.fullscreen_rev = fullscreen_rev;
        applyFullscreenVisibility(false);
    }
    if (!s.vis.shown) return;

    render.refreshCompositorIfDue(s);

    // Diff fact revisions against what was last drawn.
    const focus_rev = core.focus.rev();
    const window_rev = core.window.rev();
    const layout_rev = core.layout.rev();
    if (s.facts.focus_rev != focus_rev) render.markDirtySource(s, .focus);
    if (s.facts.window_rev != window_rev) render.markDirtySource(s, .frame);
    if (s.facts.layout_rev != layout_rev) {
        render.requestFullRedraw();
    }
    s.facts.focus_rev = focus_rev;
    s.facts.window_rev = window_rev;
    s.facts.layout_rev = layout_rev;

    // Fold queued redraws and draw; a module can re-request during draw, so
    // the loop is capped by `max_batched_redraws`.
    const redraw_cap: u8 = core.getState().config.bar.max_batched_redraws;
    var redraw_iter: u8 = 0;
    while (redraw_iter < redraw_cap) : (redraw_iter += 1) {
        _ = render.foldModuleRedraw(s);
        if (!s.dirty.flag) break;
        render.performDraw();
    }
    if (redraw_iter == redraw_cap) {
        // Defer any overflow to an immediate self-wake rather than stranding it.
        if (render.foldModuleRedraw(s)) s.owed_redraw = true;
        log.info("bar: updateIfDirty redraw loop hit its iteration cap; owed frame deferred to self-wake", .{});
    }
}

/// Redraws the clock segment only when its content is stale; a width change
/// reflows the row rather than ticking in place.
pub fn updateClock() void {
    const s = gBar.state orelse return;
    if (!s.vis.shown) return;
    if (self_ticking_ids.len == 0) return;
    const fmt = drawing.clockFormat(state.renderBar());
    if (!anyBoolHook(.secondsElapsed, .{fmt})) return;

    if (render.adoptFreshClockWidth(s)) {
        render.requestFullRedraw();
        render.performDraw();
        _ = xcb.xcb_flush(core.getState().conn);
        return;
    }
    render.drawClockOnly(s);
}

/// Chrome-surface hook set. The generated no-bar surface provides one no-op
/// value of this type so every build shares one shape.
pub const Surfaces = struct {
    init: *const fn () anyerror!void,
    deinit: *const fn () void,
    // Event-loop hooks.
    handleExpose: *const fn (*const xcb.xcb_expose_event_t) void,
    /// Errors are logged internally rather than propagated.
    updateIfDirty: *const fn () void,
    pollTimeoutMs: *const fn () ?i32,
    onPollWakeup: *const fn () void,
    updateClock: *const fn () void,
    onReload: *const fn () void,
    chromeHandleKeypress: *const fn (*const xcb.xcb_key_press_event_t, u32, ?*const types.Action) bool,
    isBarWindow: *const fn (u32) bool,
    handleButtonPress: *const fn (*const xcb.xcb_button_press_event_t) void,
    handleButtonMotion: *const fn (*const xcb.xcb_motion_notify_event_t) void,
    handleButtonRelease: *const fn (*const xcb.xcb_button_release_event_t) void,
    setBarState: *const fn (types.Action) void,
    updateBarVisibilityForWorkspace: *const fn (u8) void,
    hideBarForFullscreen: *const fn () void,
    toggleBarSegmentAnchor: *const fn () void,
    barForcedHiddenByFullscreen: ?*const fn (*const model.Model, u8) bool,
    chromeToggleOverlay: *const fn () void,
};

/// UI-surface hooks core's event loop calls through the generated surfaces module.
pub const surfaces = Surfaces{
    .init = init,
    .deinit = deinit,
    .handleExpose = input_events.handleExpose,
    .updateIfDirty = updateIfDirty,
    .pollTimeoutMs = pollTimeoutMs,
    .onPollWakeup = onPollWakeup,
    .updateClock = updateClock,
    .onReload = reload,
    .chromeHandleKeypress = chromeHandleKeypress,
    .isBarWindow = isBarWindow,
    .handleButtonPress = input_events.handleButtonPress,
    .handleButtonMotion = input_events.handleButtonMotion,
    .handleButtonRelease = input_events.handleButtonRelease,
    .setBarState = setBarState,
    .hideBarForFullscreen = hideBarForFullscreen,
    .updateBarVisibilityForWorkspace = updateBarVisibilityForWorkspace,
    .toggleBarSegmentAnchor = toggleBarSegmentAnchor,
    .barForcedHiddenByFullscreen = visibility.barForcedHiddenByFullscreen,
    .chromeToggleOverlay = chromeToggleOverlay,
};
