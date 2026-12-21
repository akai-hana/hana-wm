//! Workspace state transitions and commands: tag membership, moves, pin,
//! all-view, and switching.

const std = @import("std");
const core = @import("core");
const model = @import("model");
const pipeline = @import("pipeline");
const focus = @import("focus");
const surfaces = @import("surfaces").Surfaces;
const build_options = @import("build_options");
const log = std.log.scoped(.workspaces);
const registry = @import("registry");
const reconcile_tails = @import("reconcile_tails");

pub fn switchTo(m: *model.Model, ws: model.WSId) void {
    m.current = ws;
}

pub fn moveWindowToWs(m: *model.Model, win: model.WindowId, ws: model.WSId) void {
    const e = m.store.getPtr(win) orelse return;
    if (!ws.isValid() or model.isPinned(e.*)) return;
    const home = model.findHome(m, win);
    const relist = if (home) |h| !h.eql(ws) else false;
    if (relist and m.ws[ws.index].tiled_order.len >= model.max_tiled_per_ws) return;
    transferFullscreenOnMove(m, win, ws);
    e.mask = model.bit(ws);
    if (relist) {
        model.removeValue(&m.ws[home.?.index].tiled_order, win);
        _ = m.ws[ws.index].tiled_order.append(win);
    }
}

fn retargetOrDropFullscreen(m: *model.Model, win: model.WindowId, dest: model.WSId) void {
    const occupant = model.coveringOccupantOn(m, dest, .anchored_and_visible);
    if (occupant != null and occupant != win) {
        registry.callHook(.releaseCovering, .{ m, win });
        return;
    }
    registry.callHook(.moveCoveringTo, .{ m, win, dest });
}

fn transferFullscreenOnMove(m: *model.Model, win: model.WindowId, ws: model.WSId) void {
    const fws = model.coveringWsOf(m, win) orelse return;
    if (fws.eql(ws)) return;
    retargetOrDropFullscreen(m, win, ws);
}

pub fn tagRemove(m: *model.Model, win: model.WindowId, ws: model.WSId) bool {
    const e = m.store.getPtr(win) orelse return false;
    if (@popCount(e.mask) <= 1 or !model.taggedOn(e.*, ws)) return false;
    const new_mask = e.mask & ~model.bit(ws);
    const home = model.findHome(m, win);
    const home_removed = if (home) |hw| hw.eql(ws) else false;
    const dest: ?model.WSId = if (home_removed and e.anchor == .tiled) model.lowestBit(new_mask) orelse unreachable else null;
    if (dest) |d| if (m.ws[d.index].tiled_order.len >= model.max_tiled_per_ws) return false;
    e.mask = new_mask;
    if (model.isCoveringOn(m, win, ws)) retargetOrDropFullscreen(m, win, model.lowestBit(e.mask) orelse unreachable);
    if (home_removed) {
        model.removeValue(&m.ws[home.?.index].tiled_order, win);
        if (dest) |d| _ = m.ws[d.index].tiled_order.append(win);
    }
    return true;
}

pub fn tagAdd(m: *model.Model, win: model.WindowId, ws: model.WSId, protect_current: bool) void {
    const e = m.store.getPtr(win) orelse return;
    e.mask |= model.bit(ws);
    if (protect_current) e.mask |= model.bit(m.current);
}

pub fn pinToggle(m: *model.Model, win: model.WindowId) void {
    const e = m.store.getPtr(win) orelse return;
    if (!model.isPinned(e.*)) {
        e.mask = model.ALL_MASK;
        return;
    }
    const home = model.findHome(m, win);
    const need_seat_move = e.anchor == .tiled and (home == null or !home.?.eql(m.current));
    if (need_seat_move and m.ws[m.current.index].tiled_order.len >= model.max_tiled_per_ws) return;
    transferFullscreenOnMove(m, win, m.current);
    e.mask = model.bit(m.current);
    if (need_seat_move) {
        if (home) |h| model.removeValue(&m.ws[h.index].tiled_order, win);
        _ = m.ws[m.current.index].tiled_order.append(win);
    }
}

pub fn allViewToggle(m: *model.Model) bool {
    m.all_view_active = !m.all_view_active;
    if (m.all_view_active) m.seedAllViewParams();
    return m.all_view_active;
}

fn canTagChange(m: *const model.Model, win: model.WindowId) bool {
    return m.store.get(win) != null and !registry.callHookBool(.isWindowHidden, .{ m, win });
}

pub fn moveToWorkspace(win: model.WindowId, ws_idx: u8) void {
    if (!core.isValidWorkspaceIndex(ws_idx)) return;
    const m = pipeline.mut();
    const was_focused = m.focused == win;
    const had_cover = reconcile_tails.currentOccupied(m);
    moveWindowToWs(m, win, model.WSId.fromIndex(ws_idx));
    if (m.store.get(win) == null) return;
    var ft: focus.FocusTransition = .none;
    if (ws_idx != m.current.index and was_focused) ft = focus.focusFallback(m, .tiling_operation);
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{ .mode = .focus }, ft);
}

pub fn setDesktop(win: model.WindowId, target: ?u8) void {
    const m = pipeline.mut();
    if (!canTagChange(m, win)) return;
    const e = m.store.getPtr(win) orelse return;
    if (target) |ws_idx| {
        if (!core.isValidWorkspaceIndex(ws_idx)) return;
        const dest = model.WSId.fromIndex(ws_idx);
        if (model.isPinned(e.*)) {
            const home = model.findHome(m, win);
            const relist = if (home) |h| !h.eql(dest) else false;
            if (relist and m.ws[dest.index].tiled_order.len >= model.max_tiled_per_ws) return;
            e.mask = model.bit(m.current);
        }
        moveToWorkspace(win, ws_idx);
        return;
    }
    if (model.isPinned(e.*) or !pinningEnabled()) return;
    const had_cover = reconcile_tails.currentOccupied(m);
    e.mask = model.ALL_MASK;
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{}, null);
}

fn pinningEnabled() bool {
    return core.getState().config.workspaces.pinning;
}

pub fn toggleTag(win: model.WindowId, ws_idx: u8, protect_current: bool) void {
    if (!core.isValidWorkspaceIndex(ws_idx)) return;
    const m = pipeline.mut();
    if (!canTagChange(m, win)) return;
    const e = m.store.get(win).?;
    const ws = model.WSId.fromIndex(ws_idx);
    const had_bit = model.taggedOn(e, ws);
    const removing_current = ws_idx == m.current.index;
    const had_cover = reconcile_tails.currentOccupied(m);
    var ft: focus.FocusTransition = .none;
    if (had_bit) {
        if (!tagRemove(m, win, ws)) return;
        if (removing_current and m.focused == win) ft = focus.focusFallback(m, .tiling_operation);
    } else {
        tagAdd(m, win, ws, protect_current);
    }
    reconcile_tails.syncBarCovering(m, had_cover);
    if (removing_current) {
        pipeline.reconcileGrabFocus(.{}, ft, .before, null);
    } else {
        core.window.bump();
    }
}

pub fn pinWindow(win: model.WindowId) void {
    if (!pinningEnabled()) return;
    const m = pipeline.mut();
    if (!canTagChange(m, win)) return;
    const had_cover = reconcile_tails.currentOccupied(m);
    pinToggle(m, win);
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{}, null);
}

pub fn allWorkspaces() void {
    const m = pipeline.mut();
    const had_cover = reconcile_tails.currentOccupied(m);
    const before = m.viewParamsConst().*;
    const entering = allViewToggle(m);
    const after = m.viewParamsConst().*;
    if (before.kind != after.kind or before.variant_idx != after.variant_idx) core.layout.bump();
    var ft: focus.FocusTransition = .none;
    if (!entering and m.focused != null and !model.visibleOn(m, m.focused.?, m.current)) ft = focus.focusFallback(m, .tiling_operation);
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{ .mode = .focus_restack }, ft);
}

pub fn switchWorkspace(ws_idx: u8) void {
    const m = pipeline.mut();
    if (!core.isValidWorkspaceIndex(ws_idx)) return;
    if (m.current.index == ws_idx and !m.all_view_active) return;
    const t0: u64 = if (build_options.profile_key) core.monotonicNs() else 0;
    focus.setSuppressReason(.none);
    const leaving = m.viewParamsConst().*;
    m.all_view_active = false;
    m.current = model.WSId.fromIndex(ws_idx);
    core.window.bump();
    const entering = m.ws[ws_idx].params;
    if (leaving.kind != entering.kind or leaving.variant_idx != entering.variant_idx) core.layout.bump();
    surfaces.updateBarVisibilityForWorkspace(ws_idx);
    if (model.coveringOccupantOn(m, m.current, .anchored_or_visible) != null) core.fullscreen.bump();
    const t1: u64 = if (build_options.profile_key) core.monotonicNs() else 0;
    const ft: focus.FocusTransition = focus.focusFallback(m, .workspace_switch);
    const t2: u64 = if (build_options.profile_key) core.monotonicNs() else 0;
    pipeline.reconcileGrabFocus(.{ .force_restack = true }, ft, .after, null);
    if (build_options.profile_key) {
        const t3 = core.monotonicNs();
        log.info("[TIMING] switchTo ws={}: model={d}us rt_prep={d}us grab_body={d}us total={d}us", .{
            ws_idx,
            @as(u64, @intCast(t1 - t0)) / 1000,
            @as(u64, @intCast(t2 - t1)) / 1000,
            @as(u64, @intCast(t3 - t2)) / 1000,
            @as(u64, @intCast(t3 - t0)) / 1000,
        });
    }
}

pub const module: @import("window.contract").WindowModule = .{
    .name = "workspaces",
    .sendToWs = moveWindowToWs,
    .addToWs = tagAdd,
    .removeFromWs = tagRemove,
    .togglePin = pinToggle,
    .toggleAllView = allViewToggle,
    .switchWorkspace = switchWorkspace,
    .moveToWorkspace = moveToWorkspace,
    .setDesktop = setDesktop,
    .toggleTag = toggleTag,
    .pinWindow = pinWindow,
    .allWorkspaces = allWorkspaces,
};
