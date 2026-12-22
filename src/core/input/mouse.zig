//! Mouse intake: button and motion events, press classification, and routing to actions or client grabs.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const types = @import("types");
const masks = @import("masks");
const log = std.log.scoped(.mouse);
const window = @import("window");
const query = @import("query");
const focus = @import("focus");
const icccm = @import("icccm");
const surfaces = @import("surfaces").Surfaces;
// Bind compilation, the conflict reporter, and the root-grab spec live together
// in keybinds.zig; mouse reads all three.
const keybinds = @import("keybinds");
// The action dispatcher; mouse binds dispatch through it. The alias keeps the
// call sites' `dispatch.*` spelling, and because dispatch does NOT import this
// file the two can never cycle.
const dispatch = @import("dispatch");

pub fn handleButtonPress(event: *const xcb.xcb_button_press_event_t) void {
    icccm.setLastEventTime(event.time);
    const super_held = (event.state & masks.mod_super) != 0;
    const clicked_window = if (event.child != 0) event.child else event.event;
    // The bar path: a plain (non-Super) click whose target is the bar window.
    // The bar selects BUTTON_PRESS directly rather than through the Super+Button
    // grab, so a plain click arrives ungrabbed; route it to the bar and skip
    // the managed-window/replay-pointer machinery built for the synchronous grab
    // a client-window click goes through.
    if (!super_held and surfaces.isBarWindow(clicked_window)) {
        surfaces.handleButtonPress(event);
        return;
    }
    handleWindowButtonPress(event, super_held, clicked_window);
}

pub const MousePress = struct { super_held: bool, button: u8, target_managed: bool, bind_fired: bool };

pub const MouseIntent = union(enum) { scroll_bind, unmanaged, focus_click, bound_action, start_drag, replay };

inline fn isScrollButton(button: u8) bool {
    return button == masks.mouse_button_scroll_up or button == masks.mouse_button_scroll_down;
}

pub fn classifyMousePress(p: MousePress) MouseIntent {
    if (p.super_held and isScrollButton(p.button)) {
        // A fired scroll bind reports the SAME intent as any other fired bind, so
        // every intent has exactly one grab outcome and no path can release twice.
        return if (p.bind_fired) .bound_action else .scroll_bind;
    }
    if (!p.target_managed) return .unmanaged;
    if (!p.super_held) return .focus_click;
    if (p.bind_fired) return .bound_action;
    if (p.button == masks.mouse_button_left or p.button == masks.mouse_button_right)
        return .start_drag;
    return .replay;
}

fn handleWindowButtonPress(event: *const xcb.xcb_button_press_event_t, super_held: bool, clicked_window: u32) void {
    const cs = core.getState();
    const mods = masks.toMask(masks.normalizeModifiers(event.state));

    const managed_window = window.findManagedWindow(cs.conn, clicked_window, query.isManaged);
    const target_managed = clicked_window != cs.root and managed_window != 0;

    // A scroll bind is looked up FIRST, with window 0, because it does not target a
    // window and must fire over the desktop and bar too; every other bind targets
    // the clicked window, unknown-until-managed above.
    const scroll_bind = super_held and isScrollButton(event.detail);
    const bind_fired = if (scroll_bind)
        tryConfigMouseBind(mods, event.detail, 0, event.time)
    else if (target_managed and super_held)
        tryConfigMouseBind(mods, event.detail, managed_window, event.time)
    else
        false;

    const intent = classifyMousePress(.{ .super_held = super_held, .button = event.detail, .target_managed = target_managed, .bind_fired = bind_fired });

    // Exhaustive, no `else`: an arm that forgets to settle the grab stops the build.
    switch (intent) {
        .scroll_bind, .unmanaged, .replay => releaseGrab(event.time),
        .focus_click => {
            focus.grabFocus(managed_window, .mouse_click);
            releaseGrab(event.time);
        },
        // The bind dispatch already released the grab.
        .bound_action => {},
        .start_drag => {
            window.dispatchAll(.startDrag, .{ managed_window, event.detail, event.root_x, event.root_y });
            keepDragGrab(event.time);
        },
    }
}

pub fn handleButtonRelease(event: *const xcb.xcb_button_release_event_t) void {
    icccm.setLastEventTime(event.time);
    // An active floating drag owns release even when the cursor is over the bar:
    // a release landing on the bar must still stop the drag, or the state latches
    // and later un-pressed motions keep moving the window via updateDrag. Route to
    // the bar only when no drag is in flight.
    if (window.dispatchFirstTrue(.isDragging, .{})) {
        window.dispatchAll(.stopDrag, .{});
        return;
    }
    // Releases on the bar window terminate a segment scrub (the bar clears
    // its drag anchor). Routed before the managed-window path, as clicks are.
    if (surfaces.isBarWindow(event.event)) {
        surfaces.handleButtonRelease(event);
        return;
    }
}

pub fn handleMotionNotify(event: *const xcb.xcb_motion_notify_event_t) void {
    icccm.setLastEventTime(event.time);

    // An active floating drag owns motion even when the cursor crosses the bar:
    // routing to the bar first would freeze updateDrag and feed spurious scrub
    // motion. Shift-held at the motion event frees a resize from the aspect-ratio
    // band (ratio-lock escape hatch); the drag engine ignores it for move drags.
    if (window.dispatchFirstTrue(.isDragging, .{})) {
        const break_aspect = (event.state & masks.mod_shift) != 0;
        window.dispatchAll(.updateDrag, .{ event.root_x, event.root_y, break_aspect });
        return;
    }

    // Press-hold motion on the bar window feeds the scrub-drag path: it is
    // routed before the managed-window drag engine, which targets a client
    // window grab, never the bar.
    if (surfaces.isBarWindow(event.event)) {
        surfaces.handleButtonMotion(event);
        return;
    }

    focus.setSuppressReason(.none);
}

pub fn reportUndeliverableMouseBinds() void {
    const binds = core.getState().config.core.mouse_bindings.items;
    // The grab as `keybinds.grabMouseButtons` actually makes it, handed to the
    // pure rule so it stays unit-testable without X knowledge.
    const grab: keybinds.MouseGrabSpec = .{ .buttons = &keybinds.mouse_grab_buttons, .modifiers = masks.mod_super, .lock_bits = masks.lock_bits };
    for (binds, 0..) |mb, i| {
        const reason = keybinds.undeliverableMouseBindReason(mb, grab) orelse continue;
        var dup = false;
        for (binds[0..i]) |earlier| {
            if (earlier.button == mb.button and earlier.modifiers == mb.modifiers) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        log.warn("Mouse binding #{} (mods=0x{x:0>4} button={}) can never fire: {s}", .{ i + 1, mb.modifiers, mb.button, reason });
    }
}

const ScanResult = struct { bind: ?*const types.MouseBind, shadowed_len: usize };

fn scanMouseBind(binds: []const types.MouseBind, mods: u16, button: u8, shadowed_out: ?[]usize) ScanResult {
    var found: ?*const types.MouseBind = null;
    var found_index: usize = 0;
    var shadowed_len: usize = 0;
    for (binds, 0..) |*mb, i| {
        if (mb.modifiers != mods or mb.button != button) continue;
        if (found != null) {
            // The previous match is the one that becomes shadowed; report its
            // index, not the index of the winning entry that replaced it.
            if (shadowed_out) |out| {
                if (shadowed_len < out.len) {
                    out[shadowed_len] = found_index;
                    shadowed_len += 1;
                }
            } else {
                keybinds.logShadowConflict("Mouse binding", found_index, mods, "button", button);
            }
        }
        found = mb;
        found_index = i;
    }
    return .{ .bind = found, .shadowed_len = shadowed_len };
}

pub fn findMouseBind(binds: []const types.MouseBind, mods: u16, button: u8) ?*const types.MouseBind {
    return scanMouseBind(binds, mods, button, null).bind;
}

pub fn findMouseBindShadowed(binds: []const types.MouseBind, mods: u16, button: u8, shadowed_out: []usize) ScanResult {
    return scanMouseBind(binds, mods, button, shadowed_out);
}

fn tryConfigMouseBind(mods: u16, button: u8, win: u32, ts: u32) bool {
    // Linear scan is intentional: mouse bindings are few (~5-10), hash overhead not worth it.
    const mb = findMouseBind(core.getState().config.core.mouse_bindings.items, mods, button) orelse
        return false;

    // Most mouse binds execute against the keyboard-focused window
    // (executeAction); toggle_floating_window is per-window and targets the
    // CLICKED window instead. A scroll bind carries no clicked window (win==0),
    // so fall back to the keyboard-focused window rather than dispatching
    // against id 0 (a silent no-op).
    switch (mb.action) {
        .toggle_floating_window => {
            const target = if (win != 0) win else focus.getFocused();
            // A scroll bind with no focused window has nothing to toggle, but
            // the grab still must be released below or both devices stay frozen.
            if (target) |t| dispatch.grafted(.toggle_floating_window, dispatch.toggleFloatingWindow, t);
        },
        else => dispatch.executeAction(&mb.action),
    }
    releaseGrab(ts);
    return true;
}

inline fn finishGrab(ts: u32, pointer_mode: c_uint) void {
    const conn = core.getState().conn;
    _ = xcb.xcb_allow_events(conn, pointer_mode, ts);
    _ = xcb.xcb_allow_events(conn, xcb.XCB_ALLOW_ASYNC_KEYBOARD, ts);
    _ = xcb.xcb_flush(conn);
}

inline fn releaseGrab(ts: u32) void {
    finishGrab(ts, xcb.XCB_ALLOW_REPLAY_POINTER);
}

inline fn keepDragGrab(ts: u32) void {
    finishGrab(ts, xcb.XCB_ALLOW_ASYNC_POINTER);
}
