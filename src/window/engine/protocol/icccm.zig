//! ICCCM property support: WM_HINTS/WM_PROTOCOLS cache, input-model
//! resolution, WM_TAKE_FOCUS dispatch, event timestamp, and WM_DELETE_WINDOW.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const atoms = @import("atoms");
const idmap = @import("idmap");

pub const property_max_length: u32 = 256;
pub const property_no_delete: u8 = 0;
const wm_hints_input_flag: u32 = 1 << 0;
const wm_hints_flags_field: usize = 0;
const wm_hints_input_field: usize = 1;
pub const wm_hints_long_length: u32 = 9;

pub const InputModel = enum { no_input, passive, locally_active, globally_active };

pub const InputModelResolution = struct { model: InputModel, take_focus: bool };

/// Cached WM_HINTS/WM_PROTOCOLS verdicts; kept in sync via PropertyNotify.
pub const CachedProps = struct { accepts_input: bool, wm_delete: bool, take_focus: bool };

const max_window_cache: usize = idmap.max_window_cache;
var cache_slots: idmap.IdMap(CachedProps, max_window_cache) = .{};
var last_event_time: u32 = 0;

pub fn reset() void {
    cache_slots.clear();
    last_event_time = 0;
}

pub fn evict(win: u32) void {
    _ = cache_slots.remove(win);
}

pub fn put(win: u32, p: CachedProps) void {
    _ = cache_slots.put(win, p);
}

pub fn peek(win: u32) ?CachedProps {
    return cache_slots.get(win);
}

fn inputModelFrom(supports_take_focus: bool, accepts_input: bool) InputModel {
    return if (supports_take_focus) (if (accepts_input) .locally_active else .globally_active) else (if (accepts_input) .passive else .no_input);
}

fn resolve(cp: CachedProps) InputModelResolution {
    return .{ .model = inputModelFrom(cp.take_focus, cp.accepts_input), .take_focus = cp.take_focus };
}

/// Cache-only resolution; null on miss so the focus hot path never blocks.
pub fn peekInputModelResolved(win: u32) ?InputModelResolution {
    return if (peek(win)) |p| resolve(p) else null;
}

/// Miss-path fallback: dwm-style provisional focus without blocking query.
pub fn provisionalResolution() InputModelResolution {
    return .{ .model = .passive, .take_focus = false };
}

const FocusAtoms = struct { protocols: u32, take_focus: u32 };

fn sendTakeFocusEvent(conn: core.Connection, win: u32, time: u32, at: FocusAtoms) void {
    var event = std.mem.zeroes(xcb.xcb_client_message_event_t);
    event.response_type = xcb.XCB_CLIENT_MESSAGE;
    event.window = win;
    event.type = at.protocols;
    event.format = 32;
    event.data.data32[0] = at.take_focus;
    event.data.data32[1] = time;
    _ = xcb.xcb_send_event(conn, 0, win, xcb.XCB_EVENT_MASK_NO_EVENT, @ptrCast(&event));
}

fn focusAtoms() ?FocusAtoms {
    const protocols = atoms.getAtomCached("WM_PROTOCOLS") orelse return null;
    const take_focus = atoms.getAtomCached("WM_TAKE_FOCUS") orelse return null;
    return .{ .protocols = protocols, .take_focus = take_focus };
}

pub fn sendWMTakeFocusKnown(conn: core.Connection, win: u32, time: u32, advertises_take_focus: bool) void {
    if (!advertises_take_focus) return;
    sendTakeFocusEvent(conn, win, time, focusAtoms() orelse return);
}

/// Refreshes only the property half invalidated by PropertyNotify.
pub fn refreshCachedPropHalf(conn: core.Connection, win: u32, atom: u32) void {
    const is_protocols = atom == atoms.getAtomOrZero("WM_PROTOCOLS");
    const existing: ?CachedProps = peek(win);
    const protocols: WMProtocolsProps = if (existing == null or is_protocols) queryWMProtocolsProps(conn, win) else .{ .wm_delete = existing.?.wm_delete, .take_focus = existing.?.take_focus };
    const accepts_input: bool = if (existing == null or !is_protocols) queryWMHintsAcceptsInput(conn, win) else existing.?.accepts_input;
    put(win, .{ .accepts_input = accepts_input, .wm_delete = protocols.wm_delete, .take_focus = protocols.take_focus });
}

pub inline fn getLastEventTime() u32 {
    return last_event_time;
}

pub inline fn setLastEventTime(t: u32) void {
    last_event_time = t;
}

pub fn populateFocusCacheFromCookies(conn: core.Connection, win: u32, protocols_cookie: xcb.xcb_get_property_cookie_t, hints_cookie: xcb.xcb_get_property_cookie_t) void {
    const protocols_result = drainWMProtocolsReply(conn, protocols_cookie);
    put(win, .{ .accepts_input = extractWMHintsInput(conn, hints_cookie), .wm_delete = protocols_result.wm_delete, .take_focus = protocols_result.take_focus });
}

pub fn firePropQuery(conn: core.Connection, win: u32, prop: u32, comptime prop_type: u32, comptime length: u32) xcb.xcb_get_property_cookie_t {
    return xcb.xcb_get_property(conn, property_no_delete, win, prop, prop_type, 0, length);
}

pub fn fireWMProtocolsQuery(conn: core.Connection, win: u32) ?xcb.xcb_get_property_cookie_t {
    const protocols_atom = atoms.getAtomCached("WM_PROTOCOLS") orelse return null;
    return firePropQuery(conn, win, protocols_atom, xcb.XCB_ATOM_ATOM, property_max_length);
}

fn extractWMHintsInput(conn: core.Connection, hints_cookie: xcb.xcb_get_property_cookie_t) bool {
    const r = xcb.xcb_get_property_reply(conn, hints_cookie, null) orelse return true;
    defer std.c.free(r);
    if (r.*.format != 32 or r.*.value_len < 1) return true;
    const hints = u32Values(r);
    const input_flag_set = (hints[wm_hints_flags_field] & wm_hints_input_flag) != 0;
    const has_input_field = r.*.value_len > @as(u32, wm_hints_input_field);
    if (!input_flag_set or !has_input_field) return true;
    return hints[wm_hints_input_field] != 0;
}

fn getOrQueryCachedProps(conn: core.Connection, win: u32) CachedProps {
    if (peek(win)) |p| return p;
    const protocols = queryWMProtocolsProps(conn, win);
    const result: CachedProps = .{ .accepts_input = queryWMHintsAcceptsInput(conn, win), .wm_delete = protocols.wm_delete, .take_focus = protocols.take_focus };
    put(win, result);
    return result;
}

pub fn supportsWMDeleteCached(conn: core.Connection, win: u32) bool {
    return getOrQueryCachedProps(conn, win).wm_delete;
}

/// Shared ICCCM close path: WM_DELETE_WINDOW client message, else destroy.
pub fn closeViaProtocol(win: u32) void {
    const conn = core.getState().conn;
    if (supportsWMDeleteCached(conn, win)) blk: {
        const protocols_atom = atoms.getAtomCached("WM_PROTOCOLS") orelse break :blk;
        const delete_atom = atoms.getAtomCached("WM_DELETE_WINDOW") orelse break :blk;
        var event = std.mem.zeroes(xcb.xcb_client_message_event_t);
        event.response_type = xcb.XCB_CLIENT_MESSAGE;
        event.format = 32;
        event.window = win;
        event.type = protocols_atom;
        event.data.data32[0] = delete_atom;
        event.data.data32[1] = getLastEventTime();
        _ = xcb.xcb_send_event(conn, 0, win, xcb.XCB_EVENT_MASK_NO_EVENT, @ptrCast(&event));
        return;
    }
    _ = xcb.xcb_destroy_window(conn, win);
}

pub const WMProtocolsProps = struct { take_focus: bool = false, wm_delete: bool = false };

pub fn u32Values(r: *xcb.xcb_get_property_reply_t) [*]const u32 {
    return @ptrCast(@alignCast(xcb.xcb_get_property_value(r)));
}

fn protocolPropsFromReply(reply: *xcb.xcb_get_property_reply_t, take_focus_atom: u32, wm_delete_atom: u32) WMProtocolsProps {
    if (reply.*.format != 32 or reply.*.value_len == 0) return .{};
    var found: WMProtocolsProps = .{};
    for (u32Values(reply)[0..@intCast(reply.*.value_len)]) |atom| {
        if (atom == take_focus_atom) found.take_focus = true;
        if (atom == wm_delete_atom) found.wm_delete = true;
        if (found.take_focus and found.wm_delete) break;
    }
    return found;
}

pub fn queryWMProtocolsProps(conn: core.Connection, win: u32) WMProtocolsProps {
    return drainWMProtocolsReply(conn, fireWMProtocolsQuery(conn, win) orelse return .{});
}

fn drainWMProtocolsReply(conn: core.Connection, cookie: xcb.xcb_get_property_cookie_t) WMProtocolsProps {
    const reply = xcb.xcb_get_property_reply(conn, cookie, null) orelse return .{};
    defer std.c.free(reply);
    // A zero atom never matches a real client atom during early startup.
    const wm_delete = atoms.getAtomOrZero("WM_DELETE_WINDOW");
    const take_focus = atoms.getAtomCached("WM_TAKE_FOCUS") orelse 0;
    return protocolPropsFromReply(reply, take_focus, wm_delete);
}

pub fn discardCookie(conn: core.Connection, opt: anytype) void {
    if (opt) |ck| xcb.xcb_discard_reply(conn, ck.sequence);
}

pub fn queryWMHintsAcceptsInput(conn: core.Connection, win: u32) bool {
    return extractWMHintsInput(conn, firePropQuery(conn, win, xcb.XCB_ATOM_WM_HINTS, xcb.XCB_ATOM_WM_HINTS, wm_hints_long_length));
}
