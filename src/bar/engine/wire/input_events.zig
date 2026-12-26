//! The bar's input event intake: expose/button handlers and click dispatch into segment hooks.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const pipeline = @import("pipeline");
const query = @import("query");
const window = @import("window");
const focus = @import("focus");
const masks = @import("masks");
const title_geom = @import("geom");
const contract = @import("bar.contract");
const segmod = @import("segment");
const visibility = @import("visibility");

const state = @import("state");
const render = @import("render");
const State = state.State;
const SegBound = state.SegBound;

fn dragHoldsBar(s: *const State) bool {
    return s.drag_segment != null and s.drag_inside_bar;
}

fn syncDragVisibility(s: *State) void {
    if (s.syncDragVisibility) |sync| {
        sync();
        return;
    }
    if (state.gBar.prompt_forced_visible or !core.isModelReady()) return;
    const ws = query.getCurrentWorkspace() orelse 0;
    const decision = visibility.desiredVisibilityWithDrag(pipeline.state(), ws, s.vis.preferred, dragHoldsBar(s));
    s.vis.shown = decision.should_be_visible;
}

pub fn titleIdBound(s: *State) ?SegBound {
    const center_id = state.title_id orelse return null;
    return render.recordedBound(s, center_id);
}

pub fn dispatchClick(s: *State, id: usize, offset: u16, is_left: bool, is_right: bool) void {
    if (segmod.segmentAt(id).onClick) |oc| {
        // Named, not inline `&.{}`: the temporary only lives to the end of
        // the call expression; a `ctx` that outlived it (a module storing
        // the pointer) would be a silent lifetime bug. This says the ctx
        // cannot outlive the call.
        const ctx: contract.ClickCtx = .{ .offset = offset, .is_left = is_left, .is_right = is_right, .state = @ptrCast(s), .title_click = titleClickTrampoline, .redraw = render.redrawInsideGrab };
        _ = oc(&ctx);
    }
}

pub fn handleExpose(event: *const xcb.xcb_expose_event_t) void {
    if (state.gBar.state) |s| if (event.window == s.win.win_id and event.count == 0) {
        // A damaged region must be REPAINTED now, even mid-drag: setting the
        // dirty flag and skipping performDraw loses the expose entirely --
        // the tick-driven next draw sees no seg bits dirty, skips
        // repainting, and clears the flag. The drag defers its own per-tick
        // blit, so the expose deserves a full performDraw here. Then re-blit
        // the whole window: the server dropped every segment's pixels, and a
        // dirty-span copy would leave untouched segments blank until their
        // own next tick (visible when a compositor starts and exposes the
        // mapped bar).
        // A compositor starting or stopping also changes how fills are
        // encoded (alpha is blended only while one owns the selection), so a
        // full repaint is required when that changed -- not just a re-blit.
        const needs_full = s.render.dc.refreshCompositor();
        if (needs_full) render.requestFullRedraw();
        render.performDraw();
        render.blitWindow();
    };
}

pub fn scrollDir(detail: u8) ?i8 {
    if (detail == masks.mouse_button_scroll_up) return 1;
    if (detail == masks.mouse_button_scroll_down) return -1;
    return null;
}

pub fn handleButtonPress(event: *const xcb.xcb_button_press_event_t) void {
    const s = state.gBar.state orelse return;
    if (!s.vis.shown) return;
    if (event.event_x < 0) return;
    const x: u16 = @intCast(event.event_x);

    const h = for (s.clicks.bounds[0..s.clicks.len]) |b| {
        if (b.contains(x)) break b;
    } else return;
    const id = h.id;

    const detail = event.detail;
    if (detail == masks.mouse_button_left) {
        s.drag_segment = id;
        s.drag_inside_bar = visibility.withinBar(event.event_x, event.event_y, s.render.width, s.render.height);
        syncDragVisibility(s);
        dispatchClick(s, id, x - h.x, true, false);
        return;
    }
    if (detail == masks.mouse_button_right) {
        dispatchClick(s, id, x - h.x, false, true);
        return;
    }
    // Scroll buttons 4/5: no click semantics, no drag anchor. The repaint is
    // segment-scoped (see redrawScopedSegment) so a fast wheel sweep never
    // forces full-bar redraws.
    //
    // `s.drag_segment` is deliberately NOT nulled on a scroll press -- a
    // button-1 drag currently in flight has its anchor here, and clearing it
    // would make handleButtonRelease's `orelse return` drop onDragEnd
    // (throttled commit unflushed, drag render mode stuck).
    if (scrollDir(detail)) |dir| {
        if (segmod.segmentAt(id).onScroll) |scroll| {
            s.scroll_segment = id;
            _ = scroll(dir, render.redrawScopedSegment);
            s.scroll_segment = null;
            return;
        }
    }
}

pub fn handleButtonMotion(event: *const xcb.xcb_motion_notify_event_t) void {
    const s = state.gBar.state orelse return;
    const id = s.drag_segment orelse return;
    const inside = visibility.withinBar(event.event_x, event.event_y, s.render.width, s.render.height);
    if (!inside) {
        s.drag_inside_bar = false;
        s.drag_segment = null;
        if (segmod.segmentAt(id).onDragEnd) |end| end(render.redrawInsideGrab);
        syncDragVisibility(s);
        return;
    }
    if (!s.drag_inside_bar) {
        s.drag_inside_bar = true;
        syncDragVisibility(s);
    }
    if (!s.vis.shown) return;
    if (segmod.segmentAt(id).onDragMotion) |drag| {
        const tb = render.recordedBound(s, id) orelse return;
        const off_i = @as(i32, event.event_x) - @as(i32, tb.x);
        const offset: u16 = @intCast(std.math.clamp(off_i, 0, std.math.maxInt(u16)));
        // Scoped repaint, not redrawInsideGrab: a scrub only mutates the
        // dragged segment's slot, and a full-bar redraw per motion is the
        // frame-rate killer for subprocess-bound segments.
        _ = drag(offset, render.redrawScopedSegment);
    }
}

pub fn handleButtonRelease(event: *const xcb.xcb_button_release_event_t) void {
    if (event.detail != masks.mouse_button_left) return;
    const s = state.gBar.state orelse return;
    const id = s.drag_segment orelse return;
    s.drag_segment = null;
    s.drag_inside_bar = false;
    if (segmod.segmentAt(id).onDragEnd) |end| end(render.redrawInsideGrab);
    syncDragVisibility(s);
}

pub const TitleAction = enum { unminimize, minimize, focus };

pub fn titleClickAction(target: title_geom.ClickTarget, focused: ?u32) TitleAction {
    if (target.minimized) return .unminimize;
    if (focused != null and focused.? == target.window) return .minimize;
    return .focus;
}

fn handleTitleClick(s: *State, offset: u16) void {
    if (s.frame.entries_len == 0) return;
    const tb = titleIdBound(s) orelse return;

    const target = title_geom.hitTest(s.frame.last_ctx.titleSnapshot(), tb.w, offset) orelse return;

    // `target.minimized` comes from the title snapshot's minimized set,
    // which the title addon synthesizes fresh; bar.zig never names minimize.
    switch (titleClickAction(target, focus.getFocused())) {
        .unminimize => window.callHook(.unminimize, .{target.window}),
        .minimize => window.callHook(.minimizeWindow, .{target.window}),
        .focus => focus.grabFocus(target.window, .mouse_click),
    }
}

fn titleClickTrampoline(ptr: *contract.BarState, offset: u16) void {
    const s: *State = @ptrCast(@alignCast(ptr));
    handleTitleClick(s, offset);
}
