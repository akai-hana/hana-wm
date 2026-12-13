//! X atom interning: the name -> atom-id table every property request reads.
//! Interning is a round trip with the server's atom table, not wire I/O, and
//! it is a distinct concern from the request shims that consume the ids.

const std = @import("std");

// Imported from the leaf xcb hub (pure C bindings) rather than from `core`, so
// this layer stays a DAG root: `core` re-exports these decls upward.
const xcb = @import("xcb");
const Connection = xcb.Connection;

// Atom cache: field names match X11 atom strings exactly, so getAtomCached
// resolves them with a single @field call -- no switch, no enum, no second
// place to add entries. Public so `requests.zig` can prove at comptime that its
// advertised EWMH set is a subset of these fields.
pub const AtomCache = struct {
    WM_PROTOCOLS: u32,
    WM_DELETE_WINDOW: u32,
    WM_TAKE_FOCUS: u32,
    _NET_WM_NAME: u32,
    UTF8_STRING: u32,
    WM_CLASS: u32,
    // Root window EWMH-conformance atoms, see requests.advertiseEwmhSupport.
    _NET_SUPPORTED: u32,
    _NET_SUPPORTING_WM_CHECK: u32,
    // Bar window property atoms, batched so setWindowProperties pays zero X
    // round-trips instead of serial ones.
    _NET_WM_STRUT_PARTIAL: u32,
    _NET_WM_WINDOW_TYPE: u32,
    _NET_WM_WINDOW_TYPE_DOCK: u32,
    _NET_WM_STATE: u32,
    _NET_WM_STATE_FULLSCREEN: u32,
    // Inbound: the EWMH message browsers send for native video fullscreen.
    // handleClientMessage dispatches on it, so it must be resolvable.
    _NET_WM_FULLSCREEN_REQUEST: u32,
    _NET_WM_STATE_ABOVE: u32,
    _NET_WM_STATE_STICKY: u32,
    _NET_WM_ALLOWED_ACTIONS: u32,
    _NET_WM_ACTION_CLOSE: u32,
    _NET_WM_ACTION_ABOVE: u32,
    _NET_WM_ACTION_STICK: u32,
    _NET_WM_PID: u32,
    // Root-window focus advertisement: read by focus.zig's setFocus path.
    _NET_ACTIVE_WINDOW: u32,
    // Pager/taskbar messages handled in client_events.handleClientMessage:
    // _NET_CLOSE_WINDOW is the close BUTTON (ICCCM deletion request),
    // _NET_CURRENT_DESKTOP switches workspace, _NET_WM_DESKTOP moves or pins a
    // managed window. All three are advertised in requests.supported_atoms.
    _NET_CLOSE_WINDOW: u32,
    _NET_CURRENT_DESKTOP: u32,
    _NET_WM_DESKTOP: u32,
    // X resource-database atom: read by display/dpi.zig for Xft.dpi.
    RESOURCE_MANAGER: u32,
    // Compositor-manager selection: the bar probes its owner to decide
    // whether ARGB alpha is blended (see bar/render/surface.zig).
    _NET_WM_CM_S0: u32,
};

var atom_cache: ?AtomCache = null;

/// Interns all atoms in a single round-trip batch. Atom names come from
/// `AtomCache`'s field names at comptime, so adding a field is the only change
/// required -- no parallel array, no index-order mismatch risk.
pub fn initAtomCache(conn: Connection) !void {
    const names = @typeInfo(AtomCache).@"struct".field_names;
    var cookies: [names.len]xcb.xcb.xcb_intern_atom_cookie_t = undefined;

    inline for (names, 0..) |name, i|
        cookies[i] = xcb.xcb.xcb_intern_atom(conn, 0, @intCast(name.len), name.ptr);

    var cache: AtomCache = undefined;
    inline for (names, 0..) |name, i| {
        const reply = xcb.xcb.xcb_intern_atom_reply(conn, cookies[i], null) orelse {
            for (i + 1..names.len) |j| xcb.xcb.xcb_discard_reply(conn, cookies[j].sequence);
            return error.AtomFailed;
        };
        defer std.c.free(reply);
        @field(cache, name) = reply.*.atom;
    }
    atom_cache = cache;
}

/// Looks up a cached atom by name, or null when the atom cache isn't ready.
/// Unknown names produce a compile error rather than a silent runtime failure.
pub inline fn getAtomCached(comptime name: []const u8) ?u32 {
    comptime if (!@hasField(AtomCache, name)) @compileError("atom not in cache: " ++ name);
    const cache = atom_cache orelse return null;
    return @field(cache, name);
}

/// Like getAtomCached but returns 0 (the X11 "no atom" sentinel) instead of
/// null when the cache isn't ready. Callers guard `if (atom != 0)`.
pub inline fn getAtomOrZero(comptime name: []const u8) u32 {
    return getAtomCached(name) orelse 0;
}

/// Test seam: install a replacement atom cache and hand back the one it
/// displaced, so a test can drive the primed-then-cleared sequences that pin
/// consumers' latch rules (`title_cache_test`) without a connection and still
/// restore whatever real cache a previous test set up. Production only ever
/// writes `atom_cache` in `initAtomCache`.
pub fn swapAtomCacheForTest(cache: ?AtomCache) ?AtomCache {
    const prev = atom_cache;
    atom_cache = cache;
    return prev;
}
