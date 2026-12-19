//! ICCCM protocol support: WM_HINTS/WM_PROTOCOLS property queries, the
//! per-window focus-property cache and ICCCM 4.1.7 input-model resolution,
//! WM_TAKE_FOCUS dispatch, PropertyNotify half-refresh, the event timestamp
//! shared by protocol sends, and the WM_DELETE_WINDOW close path.
//! focus.zig consumes this module one-way; the cache and every wire path
//! that fills or refreshes it live here.

const std = @import("std");

const core = @import("core");
const xcb = core.xcb;
const atoms = @import("atoms");
const idmap = @import("idmap");

/// Maximum 32-bit words to request when fetching a window property (256 =
/// 1 KiB, sufficient for all fixed-size properties the WM reads).
pub const property_max_length: u32 = 256;
/// Value for the `delete` argument to xcb_get_property that leaves the property intact.
pub const property_no_delete: u8 = 0;

// WM_HINTS constants (ICCCM 4.1.2.4)
const wm_hints_input_flag: u32 = 1 << 0;
const wm_hints_flags_field: usize = 0;
const wm_hints_input_field: usize = 1;
pub const wm_hints_long_length: u32 = 9; // flags + 8 fields

// Focus-property cache + ICCCM 4.1.7 input-model resolution.

/// The four ICCCM focus delivery modes (4.1.7), determined by the combination of
/// WM_HINTS.input and WM_TAKE_FOCUS presence in WM_PROTOCOLS.
pub const InputModel = enum {
    no_input, // input=False, no WM_TAKE_FOCUS: window doesn't want focus
    passive, // input=True,  no WM_TAKE_FOCUS: set focus via `XSetInputFocus`
    locally_active, // input=True,  WM_TAKE_FOCUS:    set focus + send protocol
    globally_active, // input=False, WM_TAKE_FOCUS:    only send protocol
};

/// Resolves the ICCCM 4.1.7 focus-delivery model for `win` together with the
/// take_focus verdict, so callers can dispatch WM_TAKE_FOCUS without issuing a
/// second query. Both answers come from the focus-property cache on a hit.
pub const InputModelResolution = struct {
    model: InputModel,
    /// True when `win` advertises WM_TAKE_FOCUS.
    take_focus: bool,
};

/// Per-window properties cached from WM_HINTS and WM_PROTOCOLS. Kept in
/// sync via PropertyNotify; take_focus is safe to cache because the mask-first
/// map ordering guarantees it cannot stale.
pub const CachedProps = struct {
    accepts_input: bool,
    wm_delete: bool,
    take_focus: bool,
};

// Upper bound on live cache entries. The backing IdMap is a fixed
// allocation-free open-addressed table, so lookups are O(1) even at the cap.
// Windows beyond idmap.max_window_cache still work; they just fall through to the
// live X11 path.
const max_window_cache: usize = idmap.max_window_cache;

var cache_slots: idmap.IdMap(CachedProps, max_window_cache) = .{};

/// Most recent X event timestamp, maintained for external consumers that need
/// it for protocol ordering (ICCCM close sends). focus.zig itself always uses
/// CurrentTime (0), see its "Timestamp handling" note.
var last_event_time: u32 = 0;

/// Drops every cache entry and clears the event timestamp at the window
/// init/deinit boundary. No armed flag: an empty map already reads as "not yet
/// seen" for every window, so reset IS the disabled state.
pub fn reset() void {
    cache_slots.clear();
    last_event_time = 0;
}

/// Removes a window's cache entry on unmanage so a reused XID can't borrow a
/// stale focus verdict.
pub fn evict(win: u32) void {
    _ = cache_slots.remove(win);
}

/// Silently drops the entry when the cache is full;
/// the live-query fallback is always correct.
pub fn put(win: u32, p: CachedProps) void {
    // No warn on failure: a capacity miss only degrades that window to the
    // live-query fallback, which the docs already say is correct; a log line
    // on the property-notify hot path would be noise the reader has to
    // disprove.
    _ = cache_slots.put(win, p);
}

/// Returns cached props without triggering a live query, or null on a miss.
/// The null case means the window's WM_HINTS/WM_PROTOCOLS have not been seen
/// since the cache seeded (or the cache is full); callers fall back to a
/// live query or a pre-fired cookie.
pub fn peek(win: u32) ?CachedProps {
    return cache_slots.get(win);
}

/// See ICCCM 4.1.7: the matrix of (accepts_input x supports_take_focus)
/// determines which focus delivery mechanism the WM must use.
fn inputModelFrom(supports_take_focus: bool, accepts_input: bool) InputModel {
    return if (supports_take_focus)
        (if (accepts_input) .locally_active else .globally_active)
    else
        (if (accepts_input) .passive else .no_input);
}

fn resolve(cp: CachedProps) InputModelResolution {
    return .{
        .model = inputModelFrom(cp.take_focus, cp.accepts_input),
        .take_focus = cp.take_focus,
    };
}

/// Bloom-path input-model resolve: from the focus-property cache only, with no
/// fallback round trip. Returns null on a cache miss (never blocking); the
/// focus hot path resolves a miss as provisional focus instead of querying.
pub fn peekInputModelResolved(win: u32) ?InputModelResolution {
    return if (peek(win)) |p| resolve(p) else null;
}

/// Fallback for a cache miss in the focus hot path: dwm-style provisional
/// focus, `xcb_set_input_focus` with no WM_TAKE_FOCUS, never a blocking live
/// query. Correct because the next map/property refresh corrects the verdict.
pub fn provisionalResolution() InputModelResolution {
    return .{ .model = .passive, .take_focus = false };
}

/// The WM_PROTOCOLS and WM_TAKE_FOCUS atoms this module's focus paths share.
const FocusAtoms = struct { protocols: u32, take_focus: u32 };

/// Builds and sends the WM_TAKE_FOCUS ClientMessage. No protocol-list scan:
/// callers either scanned already or hold an authoritative answer.
fn sendTakeFocusEvent(
    conn: core.Connection,
    win: u32,
    time: u32,
    at: FocusAtoms,
) void {
    var event = std.mem.zeroes(xcb.xcb_client_message_event_t);
    event.response_type = xcb.XCB_CLIENT_MESSAGE;
    event.window = win;
    event.type = at.protocols;
    event.format = 32;
    event.data.data32[0] = at.take_focus;
    event.data.data32[1] = time;

    _ = xcb.xcb_send_event(conn, 0, win, xcb.XCB_EVENT_MASK_NO_EVENT, @ptrCast(&event));
}

/// Resolves the WM_PROTOCOLS and WM_TAKE_FOCUS atoms the focus paths share, or
/// null when the atom cache is not ready. The atom set is atomic (one cache),
/// so a partial failure is impossible.
fn focusAtoms() ?FocusAtoms {
    const protocols = atoms.getAtomCached("WM_PROTOCOLS") orelse return null;
    const take_focus = atoms.getAtomCached("WM_TAKE_FOCUS") orelse return null;
    return .{ .protocols = protocols, .take_focus = take_focus };
}

/// Dispatches WM_TAKE_FOCUS from an already-known advertisement bit, the one
/// resolved into the input-model verdict. Skips the WM_PROTOCOLS round trip
/// entirely; used by the grab-wrapped focus path so a keyboard focus change
/// costs one protocol query instead of two.
pub fn sendWMTakeFocusKnown(
    conn: core.Connection,
    win: u32,
    time: u32,
    advertises_take_focus: bool,
) void {
    if (!advertises_take_focus) return;
    const at = focusAtoms() orelse return;
    sendTakeFocusEvent(conn, win, time, at);
}

/// Refresh one half of CachedProps after a PropertyNotify, keeping the other
/// halves from cache to avoid a redundant round-trip. When the old is not
/// cached, the affected half is queried live; this fallback costs one extra
/// XCB call per window until populateFocusCacheFromCookies seeds the cache.
///
/// A WM_PROTOCOLS notify invalidates both wm_delete and take_focus (same
/// property); a WM_HINTS notify invalidates only accepts_input.
pub fn refreshCachedPropHalf(conn: core.Connection, win: u32, atom: u32) void {
    const is_protocols = atom == atoms.getAtomOrZero("WM_PROTOCOLS");
    const existing: ?CachedProps = peek(win);

    // Refresh only the half the notify invalidated; the other half reuses the
    // cache when present, otherwise both halves query live.
    const protocols: WMProtocolsProps = if (existing == null or is_protocols)
        queryWMProtocolsProps(conn, win)
    else
        .{ .wm_delete = existing.?.wm_delete, .take_focus = existing.?.take_focus };
    const accepts_input: bool = if (existing == null or !is_protocols)
        queryWMHintsAcceptsInput(conn, win)
    else
        existing.?.accepts_input;

    put(win, .{
        .accepts_input = accepts_input,
        .wm_delete = protocols.wm_delete,
        .take_focus = protocols.take_focus,
    });
}

// Timestamp maintained for protocol sends (see last_event_time).

pub inline fn getLastEventTime() u32 {
    return last_event_time;
}

pub inline fn setLastEventTime(t: u32) void {
    last_event_time = t;
}

/// Shared admission drain: the MapRequest and boot-adoption routes fire
/// their admission cookies up-front and land here (via
/// admission.drainAdmissionCookies) to consume the focus-relevant pair. The
/// WM_PROTOCOLS reply is drained through the same protocolPropsFromReply
/// path as the live query, so the pipelined verdict is byte-identical; both
/// halves are cached.
pub fn populateFocusCacheFromCookies(
    conn: core.Connection,
    win: u32,
    protocols_cookie: xcb.xcb_get_property_cookie_t,
    hints_cookie: xcb.xcb_get_property_cookie_t,
) void {
    // Scan WM_PROTOCOLS once for both atoms (no second round-trip).
    const protocols_result = drainWMProtocolsReply(conn, protocols_cookie);

    put(win, .{
        .accepts_input = extractWMHintsInput(conn, hints_cookie),
        .wm_delete = protocols_result.wm_delete,
        .take_focus = protocols_result.take_focus,
    });
}

/// Shared low-level property-query fire used by the WM_* queries in this
/// module, admission.zig's cookie batch, and title/strut helpers.
pub fn firePropQuery(conn: core.Connection, win: u32, prop: u32, comptime prop_type: u32, comptime length: u32) xcb.xcb_get_property_cookie_t {
    return xcb.xcb_get_property(
        conn,
        property_no_delete,
        win,
        prop,
        prop_type,
        0,
        length,
    );
}

/// Fires (but does not drain) a WM_PROTOCOLS query for `win`, so a caller
/// can pipeline it with other round trips and drain later via
/// queryWMProtocolsProps. Null when the WM_PROTOCOLS atom is not yet
/// interned (the caller then falls back to the live query path).
pub fn fireWMProtocolsQuery(
    conn: core.Connection,
    win: u32,
) ?xcb.xcb_get_property_cookie_t {
    const protocols_atom = atoms.getAtomCached("WM_PROTOCOLS") orelse return null;
    return firePropQuery(conn, win, protocols_atom, xcb.XCB_ATOM_ATOM, property_max_length);
}

/// Drains the WM_HINTS cookie and returns the ICCCM input flag. True when
/// absent, when the flag is unset, or when the field is explicitly True,
/// matching ICCCM 4.1.2.4 defaults.
fn extractWMHintsInput(
    conn: core.Connection,
    hints_cookie: xcb.xcb_get_property_cookie_t,
) bool {
    const r = xcb.xcb_get_property_reply(conn, hints_cookie, null) orelse return true;
    defer std.c.free(r);
    if (r.*.format != 32 or r.*.value_len < 1) return true;
    const hints = u32Values(r);
    const input_flag_set = (hints[wm_hints_flags_field] & wm_hints_input_flag) != 0;
    const has_input_field = r.*.value_len > @as(u32, wm_hints_input_field);
    if (!input_flag_set or !has_input_field) return true;
    return hints[wm_hints_input_field] != 0;
}

/// Returns cached props if available, otherwise queries, caches, and
/// returns. Blocking only on a miss; used by the non-hot ICCCM paths
/// (supportsWMDeleteCached / window close) that genuinely need the verdict.
fn getOrQueryCachedProps(conn: core.Connection, win: u32) CachedProps {
    if (peek(win)) |p| return p;
    const protocols = queryWMProtocolsProps(conn, win);
    const result: CachedProps = .{
        .accepts_input = queryWMHintsAcceptsInput(conn, win),
        .wm_delete = protocols.wm_delete,
        .take_focus = protocols.take_focus,
    };
    put(win, result);
    return result;
}

/// Cached WM_DELETE_WINDOW verdict, live-queried only on a genuine miss
/// (rare: the cache is seeded at map time).
pub fn supportsWMDeleteCached(conn: core.Connection, win: u32) bool {
    return getOrQueryCachedProps(conn, win).wm_delete;
}

/// ICCCM §4.1.2.7 close: the WM_DELETE_WINDOW client message (timestamp in
/// data32[1] per §4.1.2.7), falling back to xcb_destroy_window for clients
/// that don't advertise the protocol. The ONE close path: the close_window
/// keybind (dispatch.zig) and EWMH's _NET_CLOSE_WINDOW (client_events.zig)
/// both land here, so "close" cannot mean two different things depending on
/// who asked.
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

/// Alignment-cast to the u32 value array of a format-32 get_property reply.
/// Shared with window.zig's size-hints parsing.
pub fn u32Values(r: *xcb.xcb_get_property_reply_t) [*]const u32 {
    return @ptrCast(@alignCast(xcb.xcb_get_property_value(r)));
}

/// Shared by queryWMProtocolsProps (live query) and populateFocusCacheFromCookies
/// (cookie path); the caller owns `reply`'s memory.
fn protocolPropsFromReply(
    reply: *xcb.xcb_get_property_reply_t,
    take_focus_atom: u32,
    wm_delete_atom: u32,
) WMProtocolsProps {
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
    const ck = fireWMProtocolsQuery(conn, win) orelse return .{};
    return drainWMProtocolsReply(conn, ck);
}

/// Drains a WM_PROTOCOLS reply (the cookie fired by queryWMProtocolsProps
/// or the admission path) into take_focus/wm_delete. Sharing one drain keeps
/// the pipelined verdict byte-identical to the live one; a failed atom
/// resolution returns early with empty props so the reply still drains
/// cleanly.
fn drainWMProtocolsReply(conn: core.Connection, cookie: xcb.xcb_get_property_cookie_t) WMProtocolsProps {
    const reply = xcb.xcb_get_property_reply(conn, cookie, null) orelse return .{};
    defer std.c.free(reply);
    // WM_DELETE_WINDOW resolves independently of the focus-atom cache, so a
    // client that advertises it still gets wm_delete detection during the
    // narrow startup window where take_focus is not yet available. take_focus
    // atom 0 can never match a real client atom, so the miss path stays
    // correct.
    const wm_delete = atoms.getAtomOrZero("WM_DELETE_WINDOW");
    // Resolve through the same atom cache the WM_TAKE_FOCUS sender uses; a
    // not-yet-ready cache yields 0, which can never match a real client atom.
    const take_focus = atoms.getAtomCached("WM_TAKE_FOCUS") orelse 0;
    return protocolPropsFromReply(reply, take_focus, wm_delete);
}

/// Discards a pre-fired property/query cookie without draining it, so a
/// candidate/caller that rejects or skips it never leaks a pending reply on
/// the stream. Accepts an optional cookie so conditional fires discard cleanly.
pub fn discardCookie(conn: core.Connection, opt: anytype) void {
    if (opt) |ck| xcb.xcb_discard_reply(conn, ck.sequence);
}

/// Returns true when absent (assume True per ICCCM) or explicitly True.
pub fn queryWMHintsAcceptsInput(conn: core.Connection, win: u32) bool {
    return extractWMHintsInput(conn, firePropQuery(conn, win, xcb.XCB_ATOM_WM_HINTS, xcb.XCB_ATOM_WM_HINTS, wm_hints_long_length));
}
