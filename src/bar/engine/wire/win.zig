//! Bar self-window lifecycle: creation, dock/EWMH properties, atom
//! resolution, visual/colormap selection, draw-context wiring. Protocol-side
//! traffic answering the COMPOSITOR/EWMH contract (dock strut, window type,
//! state hints), not layout policy — hence outside sync, under the
//! check-layers.sh Rule-1 allowlist. Atoms are owned on this module
//! (resolved once in initAtoms), not by the bar orchestrator.

const std = @import("std");
const core = @import("core");
const bar_config = @import("bar.config");
const xcb = core.xcb;

const drawing = @import("drawing");
const surface = @import("surface");

const atom = @import("atoms");
const BarAtoms = struct {
    strut_partial: xcb.xcb_atom_t = 0,
    window_type: xcb.xcb_atom_t = 0,
    window_type_dock: xcb.xcb_atom_t = 0,
    wm_state: xcb.xcb_atom_t = 0,
    state_above: xcb.xcb_atom_t = 0,
    state_sticky: xcb.xcb_atom_t = 0,
    allowed_actions: xcb.xcb_atom_t = 0,
    action_close: xcb.xcb_atom_t = 0,
    action_above: xcb.xcb_atom_t = 0,
    action_stick: xcb.xcb_atom_t = 0,
};

var atoms: BarAtoms = .{};

const log = std.log.scoped(.bar);

pub fn initAtoms() void {
    const entries = .{
        .{ "strut_partial", "_NET_WM_STRUT_PARTIAL" },
        .{ "window_type", "_NET_WM_WINDOW_TYPE" },
        .{ "window_type_dock", "_NET_WM_WINDOW_TYPE_DOCK" },
        .{ "wm_state", "_NET_WM_STATE" },
        .{ "state_above", "_NET_WM_STATE_ABOVE" },
        .{ "state_sticky", "_NET_WM_STATE_STICKY" },
        .{ "allowed_actions", "_NET_WM_ALLOWED_ACTIONS" },
        .{ "action_close", "_NET_WM_ACTION_CLOSE" },
        .{ "action_above", "_NET_WM_ACTION_ABOVE" },
        .{ "action_stick", "_NET_WM_ACTION_STICK" },
    };
    var missing = false;
    inline for (entries) |e| {
        const id = atom.getAtomCached(e[1]) orelse 0;
        @field(atoms, e[0]) = id;
        if (id == 0) missing = true;
    }
    if (missing) log.warn("Bar atoms missing (atom cache uninitialized?); skipping EWMH properties", .{});
}

/// The bar window's top-edge y for a given position, size and screen height.
///
/// Takes all three as values instead of reading `core.getState()`: the
/// screen height and height are both u16, so reading the wrong one compiles,
/// and a wrong reference means a bar on the wrong edge (or past the screen
/// bottom) with no error to point at it. Pure in its arguments, so
/// checkable without a display.
pub fn calcBarYPos(position: bar_config.BarScreenPosition, screen_height_px: u16, height: u16) i16 {
    if (position != .bottom) return 0;
    // A u16 screen height can exceed i16's positive range (and a bar taller
    // than the screen goes negative), so clamp into the X coordinate range
    // instead of panicking or wrapping in the intCast.
    const raw: i32 = @as(i32, screen_height_px) - @as(i32, height);
    return @intCast(std.math.clamp(raw, std.math.minInt(i16), std.math.maxInt(i16)));
}

pub const BarWindowSetup = struct { win_id: u32, visual_id: u32, has_argb: bool, colormap: u32 };

fn setAtomProperty(
    conn: core.Connection,
    win_id: u32,
    prop: u32,
    atom_type: u32,
    values: anytype,
) void {
    _ = xcb.xcb_change_property(
        conn,
        xcb.XCB_PROP_MODE_REPLACE,
        win_id,
        prop,
        atom_type,
        32,
        @intCast(values.len),
        values.ptr,
    );
}

pub fn setWindowProperties(win_id: u32, height: u16) void {
    const cs = core.getState();
    // _NET_WM_STRUT_PARTIAL layout: index 2 = top strut, index 3 = bottom strut.
    const strut: [12]u32 = if (cs.config.bar.bar_position == .top)
        .{ 0, 0, height, 0, 0, 0, 0, 0, 0, cs.screen.width_in_pixels, 0, 0 }
    else
        .{ 0, 0, 0, height, 0, 0, 0, 0, 0, 0, 0, cs.screen.width_in_pixels };
    const entries = .{
        .{ "strut_partial", xcb.XCB_ATOM_CARDINAL, &strut },
        .{ "window_type", xcb.XCB_ATOM_ATOM, &[_]u32{atoms.window_type_dock} },
        .{ "wm_state", xcb.XCB_ATOM_ATOM, &[_]u32{ atoms.state_above, atoms.state_sticky } },
        .{
            "allowed_actions",
            xcb.XCB_ATOM_ATOM,
            &[_]u32{ atoms.action_close, atoms.action_above, atoms.action_stick },
        },
    };
    inline for (entries) |e| {
        const id = @field(atoms, e[0]);
        if (id != 0)
            setAtomProperty(cs.conn, win_id, id, e[1], e[2]);
    }
}

/// Frees the bar's colormap (identity on the non-transparent 0 case).
fn freeColormap(conn: core.Connection, colormap: u32) void {
    if (colormap != 0) _ = xcb.xcb_free_colormap(conn, colormap);
}

pub fn destroyBarWindow(conn: core.Connection, win_id: u32, colormap: u32) void {
    _ = xcb.xcb_destroy_window(conn, win_id);
    freeColormap(conn, colormap);
}

/// Creates the bar window. `want_transparency` is passed in rather than read
/// from the live config so the window's visual, depth and colormap are all
/// decided by the one value the caller was given, instead of re-deriving
/// "is this bar opaque?" from config the caller may be about to replace.
///
/// Checked create requests so a colormap/window failure names the failed
/// operation at startup/reload instead of surfacing later as a draw-context
/// error. A successful colormap is freed if window creation fails.
pub fn createBarWindow(height: u16, y_pos: i16, want_transparency: bool) !BarWindowSetup {
    const cs = core.getState();
    const argb_visual = if (want_transparency) surface.findVisualByDepth(cs.screen, 32) else null;
    const has_argb = argb_visual != null;
    const visual_id = argb_visual orelse cs.screen.root_visual;
    const depth: u8 = if (has_argb) 32 else xcb.XCB_COPY_FROM_PARENT;
    var colormap: u32 = 0;
    errdefer freeColormap(cs.conn, colormap);
    if (has_argb) {
        const cmap = xcb.xcb_generate_id(cs.conn);
        const cookie = xcb.xcb_create_colormap_checked(
            cs.conn,
            xcb.XCB_COLORMAP_ALLOC_NONE,
            cmap,
            cs.screen.root,
            visual_id,
        );
        if (xcb.xcb_request_check(cs.conn, cookie)) |err| {
            std.c.free(err);
            log.err("Bar colormap creation failed", .{});
            return error.BarColormapCreateFailed;
        }
        colormap = cmap;
    }
    const win_id = xcb.xcb_generate_id(cs.conn);
    const value_mask = xcb.XCB_CW_BACK_PIXEL | xcb.XCB_CW_BORDER_PIXEL |
        xcb.XCB_CW_OVERRIDE_REDIRECT | xcb.XCB_CW_EVENT_MASK |
        if (has_argb) xcb.XCB_CW_COLORMAP else 0;
    const base_events = xcb.XCB_EVENT_MASK_EXPOSURE | xcb.XCB_EVENT_MASK_BUTTON_PRESS |
        xcb.XCB_EVENT_MASK_BUTTON_RELEASE | xcb.XCB_EVENT_MASK_BUTTON_MOTION;
    // value_list slot order must match the CW_* bit order in value_mask above.
    const value_list = [5]u32{ 0, 0, 1, base_events, colormap };
    const win_cookie = xcb.xcb_create_window_checked(
        cs.conn,
        depth,
        win_id,
        cs.screen.root,
        0,
        y_pos,
        cs.screen.width_in_pixels,
        height,
        0,
        xcb.XCB_WINDOW_CLASS_INPUT_OUTPUT,
        visual_id,
        @intCast(value_mask),
        &value_list,
    );
    if (xcb.xcb_request_check(cs.conn, win_cookie)) |err| {
        std.c.free(err);
        log.err("Bar window creation failed", .{});
        return error.BarWindowCreateFailed;
    }
    return .{
        .win_id = win_id,
        .visual_id = visual_id,
        .has_argb = has_argb,
        .colormap = colormap,
    };
}

pub fn createDrawContext(setup: BarWindowSetup, height: u16, font_size: u16) !*drawing.DrawContext {
    const cs = core.getState();
    const dc = try drawing.DrawContext.initWithVisual(
        cs.alloc,
        cs.conn,
        setup.win_id,
        cs.screen.width_in_pixels,
        height,
        setup.visual_id,
        core.dpi(),
        setup.has_argb,
        cs.config.bar.transparency,
    );
    errdefer dc.deinit();
    try drawing.loadBarFonts(dc, cs.alloc, cs.config.bar.fonts.items, font_size);
    return dc;
}
