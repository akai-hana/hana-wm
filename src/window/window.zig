//! Stable X11 window facade: public re-exports, lifecycle, property dispatch,
//! child-to-toplevel resolution, border color lookup, and module hook fan-out.
//!
//! Ownership map (keep public names on this module so callers stay unchanged):
//! - Module hook fan-out and provider lookup: `registry.zig` / generated registry.
//! - Admission and map-request policy: `admission.zig`.
//! - ICCCM/EWMH protocol and input protocol events: `icccm.zig`,
//!   `client_events.zig`, `focus.zig`.
//! - Geometry/action reconcile tails: `reconcile_tails.zig`.
//! - Child-to-toplevel cache and deferred property-refresh queue: this file
//!   (`windowState` below); these are process-lifetime facade caches.
//! - Geometry queries, parent traversal, and size-hint parsing: helper
//!   functions in this file, kept behind the facade for callers.
//!
//! A future structural split should move the cache/refresh queue and geometry
//! helpers into internal files while preserving this module as the public face.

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

// Re-exports: module hooks, reconcile tails, and protocol event entry points.

pub const dispatchAll = registry.dispatchAll;
pub const callHook = registry.callHook;
pub const callHookBool = registry.callHookBool;
pub const dispatchFirstTrue = registry.dispatchFirstTrue;
pub const providerOf = registry.providerOf;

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

pub const supportsWMDeleteCached = icccm.supportsWMDeleteCached;
pub const closeViaProtocol = icccm.closeViaProtocol;
pub const handleConfigureRequest = client_events.handleConfigureRequest;
pub const handleEnterNotify = client_events.handleEnterNotify;
pub const handleLeaveNotify = client_events.handleLeaveNotify;
pub const handleFocusIn = focus.handleFocusIn;
pub const handleClientMessage = client_events.handleClientMessage;

// Window-module border hooks.

pub fn updateWorkspaceBorders() void {
    registry.callHook(.updateWorkspaceBorders, .{});
}

pub fn updateFloatingWindowBorders() void {
    registry.callHook(.updateFloatingWindowBorders, .{});
}

pub fn reloadBorders() void {
    registry.callHook(.reloadBorders, .{});
}

// Border color lookup, injected into pipeline at startup.

pub fn borderColorOf(win: model_mod.WindowId, m: *const model_mod.Model) u32 {
    if (registry.providerOf(.colorOf)) |hooks| return hooks.colorOf.?(win, m);
    return 0;
}

// Geometry query and child-to-managed-window resolution.

pub const max_window_tree_depth: usize = 10;

pub fn getGeometry(conn: core.Connection, win: u32) ?model_mod.Rect {
    const reply = xcb.xcb_get_geometry_reply(conn, xcb.xcb_get_geometry(conn, win), null) orelse return null;
    defer std.c.free(reply);
    return requests.rectFromXcb(reply);
}

const capacity: usize = 64;

const State = struct {
    cache: idmap.IdMap(u32, capacity) = .{},
    prop_dirty: idmap.IdMap(u3, idmap.max_window_cache) = .{},
};
var windowState: State = .{};

pub fn reset() void {
    windowState = .{};
}

pub fn put(child: u32, managed: u32) void {
    if (child == managed) return;
    _ = windowState.cache.put(child, managed);
}

pub fn get(child: u32) ?u32 {
    return windowState.cache.get(child);
}

pub fn evictFor(managed_win: u32) void {
    var stale: [capacity]u32 = undefined;
    var n: usize = 0;
    var it = windowState.cache.iterator();
    while (it.next()) |item| {
        if (item.val.* != managed_win) continue;
        stale[n] = item.key;
        n += 1;
    }
    for (stale[0..n]) |child| _ = windowState.cache.remove(child);
}

pub const ParentStep = union(enum) { fail, stop, parent: u32 };
pub const ParentOf = *const fn (ctx: *anyopaque, current: u32) ParentStep;

const WalkCtx = struct { conn: core.Connection };

fn windowParentOf(raw: *anyopaque, current: u32) ParentStep {
    const ctx: *WalkCtx = @ptrCast(@alignCast(raw));
    const tree_reply = xcb.xcb_query_tree_reply(ctx.conn, xcb.xcb_query_tree(ctx.conn, current), null) orelse return .fail;
    defer std.c.free(tree_reply);
    if (tree_reply.*.parent == tree_reply.*.root or tree_reply.*.parent == 0) return .stop;
    return .{ .parent = tree_reply.*.parent };
}

pub fn findManagedWindowWith(win: u32, is_managed: *const fn (u32) bool, ctx: *anyopaque, parent_of: ParentOf) u32 {
    if (is_managed(win)) return win;
    if (get(win)) |managed| {
        if (is_managed(managed)) return managed;
        _ = windowState.cache.remove(win);
    }
    var current = win;
    for (0..max_window_tree_depth) |_| {
        switch (parent_of(ctx, current)) {
            .fail, .stop => return win,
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

pub fn findManagedWindow(conn: core.Connection, win: u32, is_managed: *const fn (u32) bool) u32 {
    var ctx: WalkCtx = .{ .conn = conn };
    return findManagedWindowWith(win, is_managed, &ctx, windowParentOf);
}

// Lifecycle: facade caches, protocol state, and module init hooks.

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

pub const isValidManagedWindow = query.isValidManagedWindow;
pub const clampToValidWorkspace = admission.clampToValidWorkspace;

// Map request admission.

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
    if (drain.is_dock) _ = struts.publish(win, drain.strut);
    admission.admitWindow(win, target_ws.index, on_current, decision.float or drain.is_dock, drain.size_hints, drain.transient_for);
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

pub fn unmanage(win: model_mod.WindowId) void {
    const m = pipeline.mut();
    const had_cover = reconcile_tails.currentOccupied(m);
    const was_focused = m.focused == win;
    window_state_ops.unregister(m, win);
    reconcile.forget(win);
    reconcile_tails.retileWithFallback(m, had_cover, was_focused);
}

fn unmanageWindow(win: u32) void {
    icccm.evict(win);
    _ = struts.release(win);
    evictFor(win);
    title_cache.removeWindow(win);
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

// Unmap/destroy/property events and deferred property refresh queue.

pub fn handlePropertyNotify(event: *const xcb.xcb_property_notify_event_t) void {
    if (!isValidManagedWindow(event.window)) return;
    const conn = core.getState().conn;
    const net_wm_name = atoms.getAtomOrZero("_NET_WM_NAME");
    if (event.atom == xcb.XCB_ATOM_WM_NAME or (net_wm_name != 0 and event.atom == net_wm_name)) {
        markPropertyDirty(event.window, prop_dirty_title, refreshTitleNow);
        return;
    }
    if (event.atom == xcb.XCB_ATOM_WM_NORMAL_HINTS) {
        markPropertyDirty(event.window, prop_dirty_hints, refreshHintsNow);
        return;
    }
    if (event.atom == atoms.getAtomOrZero("WM_PROTOCOLS") or event.atom == xcb.XCB_ATOM_WM_HINTS) {
        icccm.refreshCachedPropHalf(conn, event.window, event.atom);
        return;
    }
    const strut_atom = atoms.getAtomOrZero("_NET_WM_STRUT_PARTIAL");
    const wtype_atom = atoms.getAtomOrZero("_NET_WM_WINDOW_TYPE");
    if ((strut_atom != 0 and event.atom == strut_atom) or (wtype_atom != 0 and event.atom == wtype_atom)) markPropertyDirty(event.window, prop_dirty_strut, refreshStrutsNow);
}

const prop_dirty_title: u3 = 1;
const prop_dirty_hints: u3 = 2;
const prop_dirty_strut: u3 = 4;

fn markPropertyDirty(win: u32, bit: u3, comptime refresh: fn (u32) void) void {
    if (windowState.prop_dirty.getPtr(win)) |bits| {
        bits.* |= bit;
    } else if (!windowState.prop_dirty.put(win, bit)) {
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

pub fn flushPropertyRefresh() void {
    if (windowState.prop_dirty.count() == 0) return;
    const conn = core.getState().conn;
    var reflow = false;
    var it = windowState.prop_dirty.iterator();
    while (it.next()) |item| {
        const win = item.key;
        const bits = item.val.*;
        if (!query.isValidManagedWindow(win)) continue;
        if (bits & prop_dirty_title != 0 and title_cache.refreshTitle(conn, win)) core.window.bump();
        if (bits & prop_dirty_hints != 0 and refreshSizeHints(win)) reflow = true;
        if (bits & prop_dirty_strut != 0 and struts.refresh(conn, win)) reflow = true;
    }
    windowState.prop_dirty.clear();
    if (reflow) pipeline.reconcileGrab(.{});
}

pub fn pendingPropertyRefreshCount() usize {
    return windowState.prop_dirty.count();
}

// Size-hint query and parsing.

fn refreshSizeHints(win: u32) bool {
    const conn = core.getState().conn;
    const cookie = icccm.firePropQuery(conn, win, xcb.XCB_ATOM_WM_NORMAL_HINTS, xcb.XCB_ATOM_WM_SIZE_HINTS, reply_mod.wm_normal_hints_long_length);
    const parsed = parseSizeHints(cookie) orelse model_mod.SizeHints{};
    if (!core.isModelReady()) return false;
    const e = pipeline.mut().store.getPtr(win) orelse return false;
    if (std.meta.eql(e.size_hints, parsed)) return false;
    e.size_hints = parsed;
    return true;
}

pub fn parseSizeHints(cookie: xcb.xcb_get_property_cookie_t) ?model_mod.SizeHints {
    const reply = xcb.xcb_get_property_reply(core.getState().conn, cookie, null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32 or reply.*.value_len < 5) return null;
    return reply_mod.parse(icccm.u32Values(reply), reply.*.value_len);
}
