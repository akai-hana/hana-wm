//! X request primitives: the allowlisted home for raw `xcb_*` calls, plus the small geometry/property helpers built on them.

const std = @import("std");

// Imported from the leaf xcb hub rather than `core`, so this layer stays a
// DAG root (`core` re-exports these decls upward; reaching back would close
// the loop).
const xcbmod = @import("xcb");
const xcb = xcbmod.xcb;
const Connection = xcbmod.Connection;
const Screen = xcbmod.Screen;

const atoms = @import("atoms");
const model = @import("model");
const masks = @import("masks");
const log = std.log.scoped(.requests);

// Geometry <-> wire conversions

pub inline fn rectFromXcb(reply: *const xcb.xcb_get_geometry_reply_t) model.Rect {
    return .{ .x = reply.x, .y = reply.y, .width = reply.width, .height = reply.height, .border_width = reply.border_width };
}

// Configure/raise/park primitives

pub inline fn raiseWindow(conn: Connection, win: u32) void {
    _ = xcb.xcb_configure_window(conn, win, xcb.XCB_CONFIG_WINDOW_STACK_MODE, &[_]u32{xcb.XCB_STACK_MODE_ABOVE});
}

pub inline fn setBorderPixel(conn: Connection, win: u32, pixel: u32) void {
    // Config colors are packed 0xAARRGGBB, but client windows use a 24-bit
    // visual: drop the alpha byte before handing the value to XCB.
    _ = xcb.xcb_change_window_attributes(conn, win, xcb.XCB_CW_BORDER_PIXEL, &[_]u32{pixel & 0x00FF_FFFF});
}

// X server grab state: grabServer/ungrabServer bracket every reconcile batch
// so the queued request run reaches the server atomically (zero-round-trip
// rule). The grab body runs on the main WM thread only.

pub inline fn grabServer(conn: Connection) void {
    _ = xcb.xcb_grab_server(conn);
}

pub inline fn ungrabAndFlush(conn: Connection) void {
    _ = xcb.xcb_ungrab_server(conn);
    _ = xcb.xcb_flush(conn);
}

inline fn changeProperty(conn: Connection, win: u32, atom: u32, comptime T: type, atom_type: u32, value: []const T) void {
    if (value.len == 0) return;
    _ = xcb.xcb_change_property(conn, xcb.XCB_PROP_MODE_REPLACE, win, atom, atom_type, @intCast(8 * @sizeOf(T)), @intCast(value.len), value.ptr);
}

// EWMH root window advertisement

pub const supported_atoms = [_][]const u8{
    "_NET_SUPPORTED",
    "_NET_SUPPORTING_WM_CHECK",
    "_NET_WM_NAME",
    "_NET_WM_STATE",
    "_NET_WM_STATE_FULLSCREEN",
    "_NET_WM_PID",
    "_NET_CLOSE_WINDOW",
    "_NET_CURRENT_DESKTOP",
    "_NET_WM_DESKTOP",
    "_NET_ACTIVE_WINDOW",
    "_NET_WM_WINDOW_TYPE_DOCK",
    "_NET_WM_STRUT_PARTIAL",
};

// Both lists must stay in sync at compile time: an advertised atom with no
// AtomCache field would intern XCB_ATOM_NONE (0) and silently claim support
// for nothing (the advertised set is a strict subset of the cached fields).
comptime {
    for (supported_atoms) |name| {
        // @hasField is exactly the question (and the same check atoms.zig uses
        // on this field set).
        if (!@hasField(atoms.AtomCache, name)) @compileError("supported_atoms has no AtomCache field: " ++ name);
    }
}

pub fn claimWindowManagerRole(conn: Connection, root: u32) !void {
    const cookie = xcb.xcb_change_window_attributes_checked(conn, root, xcb.XCB_CW_EVENT_MASK, &[_]u32{masks.EventMasks.root_window});
    if (xcb.xcb_request_check(conn, cookie)) |err| {
        defer std.c.free(err);
        // `xcb_request_check` funnels two failures through this one pointer:
        // a server-rejected request (response_type 1, BadAccess when another
        // WM holds the redirect), and -- when the stream DIED while the check
        // waited -- a synthetic error libxcb fabricates from the XCB_CONN_*
        // state (response_type 0). Only the first is "another WM";
        // mislabeling a dead server as one sends the user hunting a process
        // that no longer exists.
        if (xcb.xcb_connection_has_error(conn) != 0) {
            log.err("X11 connection failed while claiming the WM role", .{});
            return error.X11ConnectionFailed;
        }
        log.err("Another window manager is already running", .{});
        return error.AnotherWMRunning;
    }
}

pub fn flush(conn: Connection) void {
    _ = xcb.xcb_flush(conn);
}

pub fn advertiseEwmhSupport(conn: Connection, screen: Screen, root: u32) void {
    const supporting_wm_check = atoms.getAtomCached("_NET_SUPPORTING_WM_CHECK") orelse return;
    const net_wm_name = atoms.getAtomCached("_NET_WM_NAME") orelse return;
    const utf8_string = atoms.getAtomCached("UTF8_STRING") orelse return;
    const net_supported = atoms.getAtomCached("_NET_SUPPORTED") orelse return;

    // A small, invisible identity window. Override-redirect so hana's own
    // SubstructureRedirect handling never manages it as a client.
    const check_win = xcb.xcb_generate_id(conn);
    _ = xcb.xcb_create_window(conn, xcb.XCB_COPY_FROM_PARENT, check_win, root, -1, -1, 1, 1, 0, xcb.XCB_WINDOW_CLASS_INPUT_OUTPUT, screen.root_visual, @intCast(xcb.XCB_CW_OVERRIDE_REDIRECT), &[_]u32{1});

    // Identity dance required by the spec: the check window points at itself,
    // the root at the check window. Clients compare the two values to tell a
    // live WM from a stale property a crashed WM left behind.
    changeProperty(conn, check_win, supporting_wm_check, xcb.xcb_atom_t, xcb.XCB_ATOM_WINDOW, &[_]xcb.xcb_atom_t{check_win});
    changeProperty(conn, root, supporting_wm_check, xcb.xcb_atom_t, xcb.XCB_ATOM_WINDOW, &[_]xcb.xcb_atom_t{check_win});

    const wm_name = "hana";
    changeProperty(conn, check_win, net_wm_name, u8, utf8_string, wm_name);

    var supported: [supported_atoms.len]xcb.xcb_atom_t = undefined;
    inline for (supported_atoms, 0..) |name, i|
        supported[i] = atoms.getAtomCached(name) orelse xcb.XCB_ATOM_NONE;
    changeProperty(conn, root, net_supported, xcb.xcb_atom_t, xcb.XCB_ATOM_ATOM, &supported);
}

// Reply collection (poll-first)

pub fn collectPropertyReply(conn: Connection, cookie: xcb.xcb_get_property_cookie_t) ?*xcb.xcb_get_property_reply_t {
    var reply: ?*xcb.xcb_get_property_reply_t = null;
    var err: ?*xcb.xcb_generic_error_t = null;
    _ = xcb.xcb_poll_for_reply(conn, cookie.sequence, @ptrCast(&reply), &err);
    if (reply) |r| return r;
    if (err) |e| {
        std.c.free(e);
        return null;
    }
    return xcb.xcb_get_property_reply(conn, cookie, null);
}
