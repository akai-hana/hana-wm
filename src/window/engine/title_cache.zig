//! Per-window title cache: admission caches _NET_WM_NAME/WM_NAME, title
//! PropertyNotify refreshes one window, and the bar reads via peekTitle() with
//! no X11 on the draw path. Titles live in fixed inline buffers.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const icccm = @import("icccm");
const atoms = @import("atoms");
const requests = @import("requests");
const idmap = @import("idmap");

pub const max_title_len = 256;

const WindowData = struct {
    title_buf: [max_title_len]u8 = @splat(0),
    title_len: u16 = 0,
};

const max_entries = idmap.max_window_cache;
var cache: idmap.IdMap(WindowData, max_entries) = .{};

pub fn cachedWindowCount() usize {
    return cache.count();
}

pub fn init(_: std.mem.Allocator) void {
    reset();
}

pub fn deinit() void {
    reset();
}

fn reset() void {
    cache.clear();
    title_atoms = null;
}

pub fn removeWindow(window_id: u32) void {
    _ = cache.remove(window_id);
}

const property_no_delete = icccm.property_no_delete;

const TitleAtoms = struct { net_wm_name: u32, utf8_string: u32 };
var title_atoms: ?TitleAtoms = null;

pub const TitleCookies = struct {
    net_wm: xcb.xcb_get_property_cookie_t,
    wm_name: xcb.xcb_get_property_cookie_t,
};

fn ensureAtoms() void {
    if (title_atoms != null) return;
    // Only a full answer latches; a not-yet-ready atom cache is retried.
    const name = atoms.getAtomCached("_NET_WM_NAME") orelse return;
    const utf = atoms.getAtomCached("UTF8_STRING") orelse return;
    title_atoms = .{ .net_wm_name = name, .utf8_string = utf };
}

pub fn resolveTitleAtomsForTest() struct { resolved: bool, net_wm_name: ?u32, utf8_string: ?u32 } {
    ensureAtoms();
    return if (title_atoms) |a| .{ .resolved = true, .net_wm_name = a.net_wm_name, .utf8_string = a.utf8_string } else .{ .resolved = false, .net_wm_name = null, .utf8_string = null };
}

/// Fires both title queries up-front so WM_NAME fallback costs no extra trip.
pub fn fireTitleCookies(conn: core.Connection, win: u32) TitleCookies {
    ensureAtoms();
    const utf_type = utf8Type();
    return .{
        .net_wm = xcb.xcb_get_property(conn, property_no_delete, win, if (title_atoms) |a| a.net_wm_name else 0, utf_type, 0, max_title_len),
        .wm_name = xcb.xcb_get_property(conn, property_no_delete, win, xcb.XCB_ATOM_WM_NAME, xcb.XCB_ATOM_STRING, 0, max_title_len),
    };
}

pub fn discardTitleCookies(conn: core.Connection, cookies: TitleCookies) void {
    xcb.xcb_discard_reply(conn, cookies.net_wm.sequence);
    xcb.xcb_discard_reply(conn, cookies.wm_name.sequence);
}

pub fn collectTitleCookies(conn: core.Connection, win: u32, cookies: TitleCookies) void {
    var buf: [max_title_len]u8 = undefined;
    storeTitle(win, pickTitle(conn, cookies, &buf));
}

pub fn refreshTitle(conn: core.Connection, win: u32) bool {
    const cookies = fireTitleCookies(conn, win);
    var buf: [max_title_len]u8 = undefined;
    const title = pickTitle(conn, cookies, &buf);
    if (std.mem.eql(u8, title, peekTitle(win))) return false;
    storeTitle(win, title);
    return true;
}

inline fn utf8Type() u32 {
    return if (title_atoms) |a| a.utf8_string else xcb.XCB_ATOM_STRING;
}

fn pickTitle(conn: core.Connection, cookies: TitleCookies, buf: []u8) []const u8 {
    ensureAtoms();
    var title: []const u8 = "";
    if (title_atoms != null) {
        if (takePropertyReply(conn, cookies.net_wm, utf8Type(), buf)) |t| title = t;
    } else xcb.xcb_discard_reply(conn, cookies.net_wm.sequence);
    if (title.len == 0) {
        if (takePropertyReply(conn, cookies.wm_name, xcb.XCB_ATOM_STRING, buf)) |t| title = t;
    } else xcb.xcb_discard_reply(conn, cookies.wm_name.sequence);
    return title;
}

fn takePropertyReply(conn: core.Connection, cookie: xcb.xcb_get_property_cookie_t, atom_type: u32, buf: []u8) ?[]const u8 {
    const reply = requests.collectPropertyReply(conn, cookie) orelse return null;
    defer std.c.free(reply);
    const r = reply.*;
    if (r.format != 8 or r.value_len == 0 or r.type != atom_type) return null;
    // Reply may exceed the buffer; truncate rather than dropping both titles.
    const n = @min(@as(usize, @intCast(r.value_len)), buf.len);
    const value_ptr: [*]const u8 = @ptrCast(xcb.xcb_get_property_value(reply));
    @memcpy(buf[0..n], value_ptr[0..n]);
    return buf[0..n];
}

/// Caches `title` for `win`; at capacity new windows are dropped, overwrites kept.
pub fn storeTitle(win: u32, title: []const u8) void {
    const wd = cache.getPtr(win) orelse blk: {
        if (!cache.put(win, .{})) return;
        break :blk cache.getPtr(win).?;
    };
    setTitle(wd, title);
}

/// Truncates at max_title_len, backing up to a UTF-8 character boundary.
fn setTitle(wd: *WindowData, title: []const u8) void {
    const cut_end: usize = @min(title.len, max_title_len);
    var n = cut_end;
    while (n > 0 and (title[n - 1] & 0xC0) == 0x80) n -= 1;
    if (n > 0) {
        const lead = title[n - 1];
        const seq_len: usize = if (lead < 0x80) 1 else if (lead & 0xE0 == 0xC0) 2 else if (lead & 0xF0 == 0xE0) 3 else if (lead & 0xF8 == 0xF0) 4 else 1;
        if (n - 1 + seq_len > cut_end) n -= 1;
    }
    @memcpy(wd.title_buf[0..n], title[0..n]);
    wd.title_len = @intCast(n);
}

/// Returns a slice borrowing the cache buffer; valid until the next store.
pub fn peekTitle(win: u32) []const u8 {
    const wd = cache.getPtr(win) orelse return "";
    return wd.title_buf[0..wd.title_len];
}
