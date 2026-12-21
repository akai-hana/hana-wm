//! Inbound EWMH struts: DOCK windows claim screen edges in the work-area ledger.
//! Only the four edge widths matter; partial ranges are ignored. Malformed or
//! absent struts release the claim. Publication happens before admission
//! reconcile so placement sees the shrunk work area.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const atoms = @import("atoms");
const icccm = @import("icccm");
const scaling = @import("scaling");
const usable_area = @import("usable_area");

pub const Insets = struct { left: u16 = 0, right: u16 = 0, top: u16 = 0, bottom: u16 = 0 };

/// Parses the 12-CARDINAL _NET_WM_STRUT_PARTIAL payload; null when short.
pub fn parsePartial(data: []const u32) ?Insets {
    if (data.len < 12) return null;
    return .{ .left = scaling.clampToU16(data[0]), .right = scaling.clampToU16(data[1]), .top = scaling.clampToU16(data[2]), .bottom = scaling.clampToU16(data[3]) };
}

pub const Cookies = struct {
    type_cookie: ?xcb.xcb_get_property_cookie_t,
    strut_cookie: ?xcb.xcb_get_property_cookie_t,
};

pub const Drain = struct { is_dock: bool = false, strut: ?Insets = null };

pub fn fireCookies(conn: core.Connection, win: u32) Cookies {
    const type_atom = atoms.getAtomOrZero("_NET_WM_WINDOW_TYPE");
    const strut_atom = atoms.getAtomOrZero("_NET_WM_STRUT_PARTIAL");
    return .{
        .type_cookie = if (type_atom != 0) icccm.firePropQuery(conn, win, type_atom, xcb.XCB_ATOM_ATOM, icccm.property_max_length) else null,
        .strut_cookie = if (strut_atom != 0) icccm.firePropQuery(conn, win, strut_atom, xcb.XCB_ATOM_CARDINAL, 12) else null,
    };
}

pub fn drain(conn: core.Connection, cookies: Cookies) Drain {
    if (!isDock(conn, cookies.type_cookie)) {
        icccm.discardCookie(conn, cookies.strut_cookie);
        return .{};
    }
    return .{ .is_dock = true, .strut = drainStrut(conn, cookies.strut_cookie) };
}

pub fn discard(conn: core.Connection, cookies: Cookies) void {
    icccm.discardCookie(conn, cookies.type_cookie);
    icccm.discardCookie(conn, cookies.strut_cookie);
}

fn isDock(conn: core.Connection, cookie: ?xcb.xcb_get_property_cookie_t) bool {
    const ck = cookie orelse return false;
    const reply = xcb.xcb_get_property_reply(conn, ck, null) orelse return false;
    defer std.c.free(reply);
    if (reply.*.format != 32) return false;
    const dock_atom = atoms.getAtomOrZero("_NET_WM_WINDOW_TYPE_DOCK");
    if (dock_atom == 0) return false;
    for (icccm.u32Values(reply)[0..@intCast(reply.*.value_len)]) |a| if (a == dock_atom) return true;
    return false;
}

fn drainStrut(conn: core.Connection, cookie: ?xcb.xcb_get_property_cookie_t) ?Insets {
    const ck = cookie orelse return null;
    const reply = xcb.xcb_get_property_reply(conn, ck, null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32) return null;
    return parsePartial(icccm.u32Values(reply)[0..@intCast(reply.*.value_len)]);
}

/// Publishes `insets` (null or all-zero releases); true when the ledger changed.
pub fn publish(win: core.WindowId, insets: ?Insets) bool {
    const n = insets orelse Insets{};
    return usable_area.setDockClaim(win, n.left, n.right, n.top, n.bottom);
}

pub fn release(win: core.WindowId) bool {
    return usable_area.releaseDockClaim(win);
}

pub fn refresh(conn: core.Connection, win: core.WindowId) bool {
    const d = drain(conn, fireCookies(conn, win));
    return if (!d.is_dock) publish(win, null) else publish(win, d.strut);
}
