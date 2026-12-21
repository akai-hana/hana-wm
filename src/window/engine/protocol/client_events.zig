//! Window-layer event handlers: ConfigureRequest, EWMH ClientMessage, and
//! Enter/Leave crossing. Focus protocol and suppression live in focus.zig.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const log = std.log.scoped(.client_events);
const pipeline = @import("pipeline");
const build_options = @import("build_options");
const reconcile = @import("reconcile");
const model_mod = @import("model");
const atoms = @import("atoms");
const focus = @import("focus");
const icccm = @import("icccm");
const query = @import("query");
const window = @import("window");
const registry = @import("registry");

const geometry_mask: u16 = xcb.XCB_CONFIG_WINDOW_X | xcb.XCB_CONFIG_WINDOW_Y | xcb.XCB_CONFIG_WINDOW_WIDTH | xcb.XCB_CONFIG_WINDOW_HEIGHT | xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH;

fn sendConfigureNotify(win: u32, rect: model_mod.Rect) void {
    var ev = std.mem.zeroes(xcb.xcb_configure_notify_event_t);
    ev.response_type = xcb.XCB_CONFIGURE_NOTIFY;
    ev.event = win;
    ev.window = win;
    ev.x = rect.x;
    ev.y = rect.y;
    ev.width = rect.width;
    ev.height = rect.height;
    ev.border_width = rect.border_width;
    _ = xcb.xcb_send_event(core.getState().conn, 0, win, xcb.XCB_EVENT_MASK_STRUCTURE_NOTIFY, @ptrCast(&ev));
}

/// Resolves model/sync truth first (including covering screen pin), then a
/// blocking geometry fallback on a cache miss.
fn resolveConfigureGeometry(win: u32) ?model_mod.Rect {
    if (reconcile.truthRect(pipeline.state(), win)) |rect| {
        // Report the last-sent border width, not the global default; clients size from this echo.
        const border: u16 = if (!build_options.has_tiling) 0 else reconcile.lastBorderWidthFor(win) orelse core.borderWidth();
        return .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height, .border_width = border };
    }
    return window.getGeometry(core.getState().conn, win);
}

fn sendSyntheticConfigureNotify(win: u32) void {
    sendConfigureNotify(win, resolveConfigureGeometry(win) orelse return);
}

fn handleManagedConfigureRequest(win: u32, event: *const xcb.xcb_configure_request_event_t, mask: u16) void {
    const req: model_mod.ConfigureReq = .{
        .x = if (mask & xcb.XCB_CONFIG_WINDOW_X != 0) event.x else null,
        .y = if (mask & xcb.XCB_CONFIG_WINDOW_Y != 0) event.y else null,
        .width = if (mask & xcb.XCB_CONFIG_WINDOW_WIDTH != 0) event.width else null,
        .height = if (mask & xcb.XCB_CONFIG_WINDOW_HEIGHT != 0) event.height else null,
        .border_width = if (mask & xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH != 0) event.border_width else null,
    };
    const floating = registry.providerOf(.honorConfigureRequest) orelse {
        // ICCCM 4.1.5 still requires the synthetic echo when floating is absent.
        sendSyntheticConfigureNotify(win);
        return;
    };
    switch (floating.honorConfigureRequest.?(pipeline.mut(), win, req)) {
        .geometry_applied => {
            // ICCCM 4.1.5: border-width-only needs the echo and ledger update.
            if (mask == xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH) {
                noteHonoredBorderWidth(win, event.border_width);
                sendSyntheticConfigureNotify(win);
                return;
            }
            // Do not move an off-screen/off-workspace window onto the screen.
            const m = pipeline.state();
            if (model_mod.visibleOn(m, win, m.current)) sendRequestedConfigure(win, event, mask);
            return;
        },
        .border_only => {
            if (mask != xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH) _ = xcb.xcb_configure_window(core.getState().conn, win, xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH, &[_]u32{event.border_width});
            noteHonoredBorderWidth(win, event.border_width);
        },
        .ignored => {},
    }
    sendSyntheticConfigureNotify(win);
}

fn noteHonoredBorderWidth(win: u32, bw: u16) void {
    if (build_options.has_tiling) reconcile.markSentBorderWidth(win, bw);
}

pub fn handleConfigureRequest(event: *const xcb.xcb_configure_request_event_t) void {
    const win = event.window;
    const mask = event.value_mask & geometry_mask;
    if (mask == 0) return;
    // Deny requests while drag-resizing; echo committed ledger geometry.
    if (registry.dispatchFirstTrue(.isResizingWindow, .{win})) {
        sendSyntheticConfigureNotify(win);
        return;
    }
    if (core.isModelReady() and query.isValidManagedWindow(win)) {
        handleManagedConfigureRequest(win, event, mask);
        return;
    }
    sendRequestedConfigure(win, event, mask);
}

/// Builds values in XCB_CONFIG_WINDOW_* bit order and sends ConfigureWindow.
fn sendRequestedConfigure(win: u32, event: *const xcb.xcb_configure_request_event_t, mask: u16) void {
    const fields = .{
        .{ xcb.XCB_CONFIG_WINDOW_X, model_mod.toXcbCoord(event.x) },
        .{ xcb.XCB_CONFIG_WINDOW_Y, model_mod.toXcbCoord(event.y) },
        .{ xcb.XCB_CONFIG_WINDOW_WIDTH, event.width },
        .{ xcb.XCB_CONFIG_WINDOW_HEIGHT, event.height },
        .{ xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH, event.border_width },
    };
    var values: [5]u32 = undefined;
    var n: usize = 0;
    inline for (fields) |f| if (mask & f[0] != 0) {
        values[n] = @intCast(f[1]);
        n += 1;
    };
    _ = xcb.xcb_configure_window(core.getState().conn, win, mask, &values);
}

const State = struct {
    warned_unmanaged_fs_request: bool = false,
    warned_active_ignore: bool = false,
    warned_active_unreachable: bool = false,
    warned_unmanaged_state: bool = false,
};

var state: State = .{};

pub fn reset() void {
    state = .{};
}

fn warnOnce(latch: *bool, comptime fmt: []const u8, args: anytype) void {
    if (latch.*) return;
    latch.* = true;
    log.warn(fmt, args);
}

fn hasType(event: *const xcb.xcb_client_message_event_t, comptime name: []const u8) bool {
    const atom = atoms.getAtomOrZero(name);
    return atom != 0 and event.type == atom;
}

pub fn handleClientMessage(event: *const xcb.xcb_client_message_event_t) void {
    if (event.format != 32) return;
    if (hasType(event, "_NET_WM_FULLSCREEN_REQUEST")) {
        const win = event.window;
        if (!query.isValidManagedWindow(win)) {
            warnOnce(&state.warned_unmanaged_fs_request, "Ignoring _NET_WM_FULLSCREEN_REQUEST for unmanaged window 0x{x}", .{win});
            return;
        }
        const target = switch (event.data.data32[0]) {
            0 => false,
            1 => true,
            else => return,
        };
        registry.callHook(.setFullscreenWindow, .{ win, target });
        return;
    }
    if (hasType(event, "_NET_ACTIVE_WINDOW")) {
        const win = event.window;
        if (!query.isValidManagedWindow(win)) {
            warnOnce(&state.warned_active_ignore, "Ignoring _NET_ACTIVE_WINDOW for unmanaged window 0x{x}", .{win});
            return;
        }
        if (!focus.canFocusReach(win)) {
            warnOnce(&state.warned_active_unreachable, "Ignoring _NET_ACTIVE_WINDOW for unreachable window 0x{x} (other workspace or hidden)", .{win});
            return;
        }
        focus.grabFocus(win, .user_command);
        return;
    }
    if (hasType(event, "_NET_CLOSE_WINDOW")) {
        if (query.isValidManagedWindow(event.window)) window.closeViaProtocol(event.window);
        return;
    }
    if (hasType(event, "_NET_CURRENT_DESKTOP")) {
        const ws = event.data.data32[0];
        if (ws < query.getWorkspaceCount()) registry.callHook(.switchWorkspace, .{@as(u8, @intCast(ws))});
        return;
    }
    if (hasType(event, "_NET_WM_DESKTOP")) {
        const win = event.window;
        if (query.isValidManagedWindow(win)) {
            const ws = event.data.data32[0];
            if (ws == 0xFFFFFFFF) {
                registry.callHook(.setDesktop, .{ win, @as(?u8, null) });
            } else if (ws < query.getWorkspaceCount()) {
                registry.callHook(.setDesktop, .{ win, @as(?u8, @intCast(ws)) });
            }
        }
        return;
    }
    const net_wm_state = atoms.getAtomOrZero("_NET_WM_STATE");
    if (net_wm_state == 0 or event.type != net_wm_state) return;
    const fs_atom = atoms.getAtomOrZero("_NET_WM_STATE_FULLSCREEN");
    if (fs_atom == 0) return;
    if (event.data.data32[1] != fs_atom and event.data.data32[2] != fs_atom) return;
    const win = event.window;
    if (!query.isValidManagedWindow(win)) {
        warnOnce(&state.warned_unmanaged_state, "Ignoring _NET_WM_STATE request for unmanaged window 0x{x}", .{win});
        return;
    }
    const want: ?bool = switch (event.data.data32[0]) {
        1 => true,
        0 => false,
        2 => null,
        else => return,
    };
    registry.callHook(.setFullscreenWindow, .{ win, want });
}

pub fn handleEnterNotify(event: *const xcb.xcb_enter_notify_event_t) void {
    icccm.setLastEventTime(event.time);
    if (event.mode != xcb.XCB_NOTIFY_MODE_NORMAL or event.detail == xcb.XCB_NOTIFY_DETAIL_INFERIOR) return;
    if (focus.crossingShouldDrop(event.root_x, event.root_y)) return;
    if (focus.shouldSuppressEnterNotify()) return;
    focus.maybeFocusWindow(window.findManagedWindow(core.getState().conn, event.event, query.isManaged));
}

pub fn handleLeaveNotify(event: *const xcb.xcb_leave_notify_event_t) void {
    icccm.setLastEventTime(event.time);
    if (event.event != core.getState().root) return;
    if (event.mode != xcb.XCB_NOTIFY_MODE_NORMAL) return;
    if (focus.crossingShouldDrop(event.root_x, event.root_y)) return;
    if (event.child == 0) return;
    focus.maybeFocusWindow(window.findManagedWindow(core.getState().conn, event.child, query.isManaged));
}
