//! X11 window protocol layer and stable `window.*` facade. Owns lifecycle and
//! property dispatch, child-to-toplevel resolution, size-hint parsing, and
//! re-exports protocol handlers and the generated window-module registry.
//! Admission policy and boot adoption live in admission.zig; event handlers
//! live in protocol/.

const std = @import("std");

const core = @import("core");
const xcb = core.xcb;
const log = std.log.scoped(.window);
const query = @import("query");
const focus = @import("focus");
const icccm = @import("icccm");
const reply_mod = @import("reply");
const build_options = @import("build_options");
const window_mods = @import("window_modules").modules;
const registry = @import("registry");
const title_cache = @import("title_cache");
const client_events = @import("client_events");
const pipeline = @import("pipeline");
const admission = @import("admission");
const model_mod = @import("model");
const window_state_ops = @import("window_state_ops");
const idmap = @import("idmap");

const atoms = @import("atoms");
const requests = @import("requests");
const reconcile_tails = @import("reconcile_tails");
const reconcile = @import("reconcile");
const struts = @import("struts");

// Facade re-exports; inside `src/window/**`, import `registry` directly.
pub const dispatchAll = registry.dispatchAll;
pub const callHook = registry.callHook;
pub const callHookBool = registry.callHookBool;
pub const dispatchFirstTrue = registry.dispatchFirstTrue;
pub const providerOf = registry.providerOf;

// Command surface; optional-module commands go through hooks.
pub const mapRequest = admission.mapRequest;
pub const cycleLayoutKind = reconcile_tails.cycleLayoutKind;
pub const stepVariantDir = reconcile_tails.stepVariantDir;
pub const adjustPrimaryWidthAction = reconcile_tails.adjustPrimaryWidthAction;
pub const adjustPrimaryCount = reconcile_tails.adjustPrimaryCount;
pub const adjustSecondaryBalance = reconcile_tails.adjustSecondaryBalance;
pub const swapPrimaryAction = reconcile_tails.swapPrimaryAction;
pub const moveFocused = reconcile_tails.moveFocused;
pub const viewportStep = reconcile_tails.viewportStep;
pub const snapViewportFocusedDuty = reconcile_tails.snapViewportFocusedDuty;

// ICCCM protocol surface.
pub const supportsWMDeleteCached = icccm.supportsWMDeleteCached;
pub const closeViaProtocol = icccm.closeViaProtocol;
// Protocol event handlers.
pub const handleConfigureRequest = client_events.handleConfigureRequest;
pub const handleEnterNotify = client_events.handleEnterNotify;
pub const handleLeaveNotify = client_events.handleLeaveNotify;

pub const handleFocusIn = focus.handleFocusIn;
pub const handleClientMessage = client_events.handleClientMessage;

/// Border sweeps through the optional `borders` family (no-op when absent).
pub fn updateWorkspaceBorders() void {
    registry.callHook(.updateWorkspaceBorders, .{});
}
pub fn updateFloatingWindowBorders() void {
    registry.callHook(.updateFloatingWindowBorders, .{});
}
pub fn reloadBorders() void {
    registry.callHook(.reloadBorders, .{});
}

/// Reconcile-delta border color; 0 when the optional borders module is absent.
/// Covered/parked windows are zeroed by the reconciler's desire policy.
pub fn borderColorOf(win: model_mod.WindowId, m: *const model_mod.Model) u32 {
    if (registry.providerOf(.colorOf)) |hooks| return hooks.colorOf.?(win, m);
    return 0;
}

/// Maximum parent-query depth when walking the X11 window tree.
pub const max_window_tree_depth: usize = 10;

/// Live wire geometry; null if the window does not exist or is not mapped.
pub fn getGeometry(conn: core.Connection, win: u32) ?model_mod.Rect {
    const reply = xcb.xcb_get_geometry_reply(conn, xcb.xcb_get_geometry(conn, win), null) orelse
        return null;
    defer std.c.free(reply);
    return requests.rectFromXcb(reply);
}

/// Fixed child-XID -> managed-toplevel cache capacity (avoids a blocking tree walk).
const capacity: usize = 64;

var cache: idmap.IdMap(u32, capacity) = .{};

/// Resets module-local caches for a fresh init cycle.
pub fn reset() void {
    cache = .{};
    prop_dirty = .{};
}

/// Records `child` -> `managed`; cache-full drops the entry, falling back to a walk.
pub fn put(child: u32, managed: u32) void {
    if (child == managed) return;
    _ = cache.put(child, managed);
}

/// Cached child->toplevel resolution; null on miss (fresh tree walk).
pub fn get(child: u32) ?u32 {
    return cache.get(child);
}

/// Drops cached children of `managed_win` (collect first; removal tombstones slots).
pub fn evictFor(managed_win: u32) void {
    var stale: [capacity]u32 = undefined;
    var n: usize = 0;
    var it = cache.iterator();
    while (it.next()) |item| {
        if (item.val.* != managed_win) continue;
        stale[n] = item.key;
        n += 1;
    }
    for (stale[0..n]) |child| _ = cache.remove(child);
}

/// One tree-walk step: query failed, reached root, or next parent.
pub const ParentStep = union(enum) { fail, stop, parent: u32 };

/// Adapter signature for `findManagedWindowWith`; see `ParentStep`.
pub const ParentOf = *const fn (ctx: *anyopaque, current: u32) ParentStep;

/// Production parent query: one blocking `xcb_query_tree` round trip.
fn windowParentOf(raw: *anyopaque, current: u32) ParentStep {
    const ctx: *WalkCtx = @ptrCast(@alignCast(raw));
    const tree_reply = xcb.xcb_query_tree_reply(
        ctx.conn,
        xcb.xcb_query_tree(ctx.conn, current),
        null,
    ) orelse return .fail;
    defer std.c.free(tree_reply);
    if (tree_reply.*.parent == tree_reply.*.root or tree_reply.*.parent == 0) return .stop;
    return .{ .parent = tree_reply.*.parent };
}

const WalkCtx = struct { conn: core.Connection };

/// Tree-walk core with injected parent query. Fast paths are direct-managed
/// and cached; slow path is bounded by `max_window_tree_depth`. A failed or
/// exhausted walk returns `win` unchanged.
pub fn findManagedWindowWith(
    win: u32,
    is_managed: *const fn (u32) bool,
    ctx: *anyopaque,
    parent_of: ParentOf,
) u32 {
    if (is_managed(win)) return win;

    if (get(win)) |managed| {
        if (is_managed(managed)) return managed;
        _ = cache.remove(win);
    }

    var current = win;
    for (0..max_window_tree_depth) |_| {
        switch (parent_of(ctx, current)) {
            .fail => return win,
            .stop => return win,
            .parent => |p| {
                current = p;
                if (is_managed(current)) {
                    put(win, current);
                    return current;
                }
            },
        }
    }
    return win;
}

/// Walks up the X11 tree to find the managed toplevel.
pub fn findManagedWindow(conn: core.Connection, win: u32, is_managed: *const fn (u32) bool) u32 {
    var ctx: WalkCtx = .{ .conn = conn };
    return findManagedWindowWith(win, is_managed, &ctx, windowParentOf);
}

pub fn init(alloc: std.mem.Allocator) !void {
    reset();
    pipeline.clearFocusMru();
    icccm.reset();
    focus.init();
    title_cache.init(alloc);
    for (window_mods) |wm| if (wm.init) |f| try f();
    admission.init(alloc);
    client_events.reset();
}

pub fn deinit() void {
    title_cache.deinit();
    dispatchAll(.deinit, .{});
    admission.deinit();
    focus.deinit();
    icccm.reset();
    pipeline.clearFocusMru();
    reset();
}

// Window predicates

pub const isValidManagedWindow = query.isValidManagedWindow;
pub const clampToValidWorkspace = admission.clampToValidWorkspace;

/// Handles MapRequest: fires all property cookies up front (parallel server
/// processing), drains workspace decision then payload, publishes dock struts,
/// and admits the window. `-Dprofile-key` logs stage timings.
pub fn handleMapRequest(event: *const xcb.xcb_map_request_event_t) void {
    const win = event.window;
    const conn = core.getState().conn;
    const t0: u64 = if (build_options.profile_key) core.monotonicNs() else 0;

    if (query.isManaged(win)) return;

    focus.snapshotSpawnCursor(conn);

    const current_ws = core.WorkspaceId.fromIndex(query.getCurrentWorkspace() orelse 0);

    const cookies = admission.fireAdmissionCookies(conn, win);
    const t_fire: u64 = if (build_options.profile_key) core.monotonicNs() else 0;

    const decision = admission.resolveAdmissionDecision(current_ws, cookies.workspace);
    const target_ws = decision.workspace;
    const on_current = target_ws.eql(current_ws);

    const drain = admission.drainAdmissionCookies(conn, win, cookies.payload);
    const t_drain: u64 = if (build_options.profile_key) core.monotonicNs() else 0;

    // Publish dock struts before admission so placement sees the shrunk work area.
    if (drain.is_dock) _ = struts.publish(win, drain.strut);

    // Shared with boot-time adoption.
    admission.admitWindow(
        win,
        target_ws.index,
        on_current,
        decision.float or drain.is_dock,
        drain.size_hints,
        drain.transient_for,
    );

    if (build_options.profile_key) {
        const t_map = core.monotonicNs();
        log.info("[TIMING] spawn 0x{x}: local={d}us drain={d}us after_drain={d}us total={d}us", .{
            win,
            @as(u64, @intCast(t_fire - t0)) / 1000,
            @as(u64, @intCast(t_drain - t_fire)) / 1000,
            @as(u64, @intCast(t_map - t_drain)) / 1000,
            @as(u64, @intCast(t_map - t0)) / 1000,
        });
    }
}

/// Unmanage tail: drops the model entry and re-focuses. Covering/focus truth
/// must be captured before unregister drops the entry; occupancy uses the
/// reconciler's union rule so all-view covers also release their screen.
pub fn unmanage(win: model_mod.WindowId) void {
    const m = pipeline.mut();
    const had_cover = reconcile_tails.currentOccupied(m);
    const was_focused = m.focused == win;

    window_state_ops.unregister(m, win);
    reconcile.forget(win); // X ids recycle; stale LastSent must not survive

    reconcile_tails.retileWithFallback(m, had_cover, was_focused);
}

fn unmanageWindow(win: u32) void {
    icccm.evict(win);
    _ = struts.release(win);
    evictFor(win);
    title_cache.removeWindow(win);
    // Exactly one fan-out before the model entry disappears.
    dispatchAll(.onWindowGone, .{win});
    unmanage(win);
}

pub fn handleUnmapNotify(event: *const xcb.xcb_unmap_notify_event_t) void {
    if (isValidManagedWindow(event.window)) unmanageWindow(event.window);
}

pub fn handleDestroyNotify(event: *const xcb.xcb_destroy_notify_event_t) void {
    dispatchAll(.cancelDragForWindow, .{event.window});
    if (isValidManagedWindow(event.window)) unmanageWindow(event.window);
}

pub fn handlePropertyNotify(event: *const xcb.xcb_property_notify_event_t) void {
    if (!isValidManagedWindow(event.window)) return;
    const conn = core.getState().conn;

    // Mark title/hints/struts dirty and fetch once at batch end (coalescing
    // property storms); never block per PropertyNotify.
    const net_wm_name = atoms.getAtomOrZero("_NET_WM_NAME");
    if (event.atom == xcb.XCB_ATOM_WM_NAME or (net_wm_name != 0 and event.atom == net_wm_name)) {
        markPropertyDirty(event.window, prop_dirty_title, refreshTitleNow);
        return;
    }

    if (event.atom == xcb.XCB_ATOM_WM_NORMAL_HINTS) {
        markPropertyDirty(event.window, prop_dirty_hints, refreshHintsNow);
        return;
    }

    if (event.atom == atoms.getAtomOrZero("WM_PROTOCOLS") or
        event.atom == xcb.XCB_ATOM_WM_HINTS)
    {
        icccm.refreshCachedPropHalf(conn, event.window, event.atom);
        return;
    }

    const strut_atom = atoms.getAtomOrZero("_NET_WM_STRUT_PARTIAL");
    const wtype_atom = atoms.getAtomOrZero("_NET_WM_WINDOW_TYPE");
    if ((strut_atom != 0 and event.atom == strut_atom) or
        (wtype_atom != 0 and event.atom == wtype_atom))
    {
        markPropertyDirty(event.window, prop_dirty_strut, refreshStrutsNow);
    }
}

// Coalesced property refresh: marks windows in a fixed-capacity allocation-free
// set; a full set falls back to an immediate refresh.
const prop_dirty_title: u3 = 1;
const prop_dirty_hints: u3 = 2;
const prop_dirty_strut: u3 = 4;
var prop_dirty: idmap.IdMap(u3, idmap.max_window_cache) = .{};

/// Marks `win` for batch refresh; a full set refreshes immediately.
fn markPropertyDirty(win: u32, bit: u3, comptime refresh: fn (u32) void) void {
    if (prop_dirty.getPtr(win)) |bits| {
        bits.* |= bit;
    } else if (!prop_dirty.put(win, bit)) {
        refresh(win);
    }
}

fn refreshTitleNow(win: u32) void {
    if (title_cache.refreshTitle(core.getState().conn, win)) core.window.bump();
}

fn refreshStrutsNow(win: u32) void {
    if (struts.refresh(core.getState().conn, win)) pipeline.reconcileGrab(.{});
}

fn refreshHintsNow(win: u32) void {
    if (refreshSizeHints(win)) pipeline.reconcileGrab(.{});
}

/// Batch-end flush: refresh each marked managed window once, clear the set,
/// and reconcile once if any geometry/strut changed.
pub fn flushPropertyRefresh() void {
    if (prop_dirty.count() == 0) return;
    const conn = core.getState().conn;
    var reflow = false;
    var it = prop_dirty.iterator();
    while (it.next()) |item| {
        const win = item.key;
        const bits = item.val.*;
        if (!query.isValidManagedWindow(win)) continue;
        if (bits & prop_dirty_title != 0) {
            if (title_cache.refreshTitle(conn, win)) core.window.bump();
        }
        if (bits & prop_dirty_hints != 0) {
            if (refreshSizeHints(win)) reflow = true;
        }
        if (bits & prop_dirty_strut != 0) {
            if (struts.refresh(conn, win)) reflow = true;
        }
    }
    prop_dirty.clear();
    if (reflow) pipeline.reconcileGrab(.{});
}

/// Test seam: how many windows the live dirty set covers (pre-flush).
pub fn pendingPropertyRefreshCount() usize {
    return prop_dirty.count();
}

/// Refreshes stored size hints; absence/malformed clears them to the empty default.
fn refreshSizeHints(win: u32) bool {
    const conn = core.getState().conn;
    const cookie = icccm.firePropQuery(conn, win, xcb.XCB_ATOM_WM_NORMAL_HINTS, xcb.XCB_ATOM_WM_SIZE_HINTS, reply_mod.wm_normal_hints_long_length);
    // Always drain; no entry yet means admission will read the fresh property.
    const parsed = parseSizeHints(cookie) orelse model_mod.SizeHints{};
    if (!core.isModelReady()) return false;
    const e = pipeline.mut().store.getPtr(win) orelse return false;
    if (std.meta.eql(e.size_hints, parsed)) return false;
    e.size_hints = parsed;
    return true;
}

/// Parses a WM_NORMAL_HINTS reply; null when malformed or constraint-free.
pub fn parseSizeHints(
    cookie: xcb.xcb_get_property_cookie_t,
) ?model_mod.SizeHints {
    const reply = xcb.xcb_get_property_reply(core.getState().conn, cookie, null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32 or reply.*.value_len < 5) return null;
    return reply_mod.parse(icccm.u32Values(reply), reply.*.value_len);
}
