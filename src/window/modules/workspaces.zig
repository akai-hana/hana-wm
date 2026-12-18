//! Workspace state transitions over the window model: tag membership, moves,
//! pin and all-view toggles. A window's membership IS its tag mask plus its
//! workspace's `tiled_order`, so a move is one mask write plus two list
//! edits. The only cross-module rule is covering intent: a move or a removed
//! tag retargets a covering window to the new workspace, or drops it to
//! de-fullscreen when that destination already has an owner (dispatched
//! through the registry, so `fullscreen` is never named here).
//!
//! The module also owns the WORKSPACE COMMANDS (switch, move, tag, pin,
//! all-view): each is one model transition plus one reconcile entry, bound
//! as a `module` hook so the core reaches it through the registry. Deleting
//! this file drops the commands along with the state — which is why this
//! file may import `pipeline`/`focus`/`core` (the "pure model edits" claim
//! covers the model transitions, not the commands layered on them).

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
const covering = registry.covering;
const wsf = registry.workspaces;

/// Model-only workspace assignment; the production switch path is
/// `switchWorkspace` below (one model transition + one reconcile).
pub fn switchTo(m: *model.Model, ws: model.WSId) void {
    m.current = ws;
}

pub fn moveWindowToWs(m: *model.Model, win: model.WindowId, ws: model.WSId) void {
    const e = m.store.getPtr(win) orelse return;
    if (!ws.isValid()) return; // bad target: indexing m.ws[ws] below would OOB (ReleaseFast)
    if (model.isPinned(e.*)) return; // pinned stays everywhere-visible

    // Only a window that holds a tiled seat has a list to move between;
    // floating and parked windows just retag.
    const home = model.findHome(m, win);
    const relist = if (home) |h| !h.eql(ws) else false;

    // Refuse-before-mutate: full destination list cancels the move.
    if (relist and m.ws[ws.index].tiled_order.len >= model.max_tiled_per_ws) return;

    transferFullscreenOnMove(m, win, ws);
    e.mask = model.bit(ws);
    if (relist) {
        model.removeValue(&m.ws[home.?.index].tiled_order, win);
        _ = m.ws[ws.index].tiled_order.append(win);
    }
}

/// Move `win`'s covering intent to `dest`, or drop it when a resident
/// occupant there swallows the transfer.
///
/// The demote direction is EXPLICIT: `toggleCovering` is a two-edged verb
/// whose correctness depends on a guard the caller has already proved — that
/// `win` really is covering. If that proof were ever lost, a "demote"
/// silently becomes a fullscreen ENTRY, and the failure is a window jumping
/// to screen-covering, not a no-op. `releaseCovering` only goes one way, so
/// the wrong-direction mistake is unrepresentable.
fn retargetOrDropFullscreen(m: *model.Model, win: model.WindowId, dest: model.WSId) void {
    // Screen-owner question: the AND rule, straight from the model.
    const occupant = model.coveringOccupantOn(m, dest, .anchored_and_visible);
    if (occupant != null and occupant != win) {
        if (covering.providerOf(.releaseCovering)) |wm| {
            wm.covering.releaseCovering.?(m, win);
        }
        return; // a resident owner swallows the transfer
    }
    if (covering.providerOf(.moveCoveringTo)) |wm| {
        wm.covering.moveCoveringTo.?(m, win, dest);
    }
}

/// Fullscreen record follows the move; a destination owner drops the mover
/// into de-fullscreen rather than clobbering the resident. Ghost records
/// (minimized-from-fullscreen) move their workspace too, following the
/// parked mask.
fn transferFullscreenOnMove(m: *model.Model, win: model.WindowId, ws: model.WSId) void {
    // Model query, not a peer-module dispatch: a dispatch returns null when
    // no covering module is bound, which would answer "is this window
    // covering" false while the model still holds the intent (and session
    // restore persists it).
    const fws = model.coveringWsOf(m, win) orelse return;
    if (fws.eql(ws)) return;
    retargetOrDropFullscreen(m, win, ws);
}

/// Remove tag `ws`; the last remaining tag is protected (returns false).
/// Fullscreen on the removed workspace transfers to the lowest remaining
/// bit, or drops into de-fullscreen when that destination is occupied.
pub fn tagRemove(m: *model.Model, win: model.WindowId, ws: model.WSId) bool {
    const e = m.store.getPtr(win) orelse return false;
    if (@popCount(e.mask) <= 1) return false;
    if (!model.taggedOn(e.*, ws)) return false; // tag wasn't set: true no-op
    const new_mask = e.mask & ~model.bit(ws);
    const home = model.findHome(m, win);
    const home_removed = if (home) |hw| hw.eql(ws) else false;
    const dest = if (home_removed and e.anchor == .tiled)
        model.lowestBit(new_mask) orelse unreachable
    else
        null;
    // Refuse-before-mutate: removing the home tag of a tiled window must move
    // its seat to the lowest surviving tag; a full destination cancels the
    // whole tag removal rather than stranding the seat.
    if (dest) |d| {
        if (m.ws[d.index].tiled_order.len >= model.max_tiled_per_ws) return false;
    }
    e.mask = new_mask;
    // Model query (see transferFullscreenOnMove).
    if (model.isCoveringOn(m, win, ws)) {
        const cover_dest = model.lowestBit(e.mask) orelse unreachable;
        retargetOrDropFullscreen(m, win, cover_dest);
    }
    // Removing the home tag must not strand the seat: the window can no
    // longer be placed on its old home workspace, so its tiled_order entry
    // has to move to a surviving tag (or the seat drops and reconcile parks
    // the unplaced window). Leaving it would inflate the old list's len and
    // feed capacity refusals while the window never returns to a layout.
    if (home_removed) {
        const hw = home.?;
        model.removeValue(&m.ws[hw.index].tiled_order, win);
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
    // Unpin collapses the mask to the current workspace. A tiled window homed
    // elsewhere must move its seat too, or it would be visible on current
    // with no layout slot while its old list keeps a stale id.
    const home = model.findHome(m, win);
    const need_seat_move = e.anchor == .tiled and
        (home == null or !home.?.eql(m.current));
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
    // The view owns its tiling configuration once it is first shown; later
    // toggles keep it rather than re-adopting the current workspace.
    if (m.all_view_active) m.seedAllViewParams();
    return m.all_view_active;
}

/// Workspace commands: one model transition + one reconcile entry each,
/// living beside the state they write. The core reaches them through the
/// `module` hooks, so a tree without this file compiles with no binder.
/// Shared change guard for the tag/pin commands: the window must be present
/// in the model and not hidden.
fn canTagChange(m: *const model.Model, win: model.WindowId) bool {
    if (m.store.get(win) == null) return false;
    return !registry.isMinimizedOnAnyWs(m, win);
}

/// move_to_workspace. Model moves mask + home list + covering record in one
/// call; the reconcile's diff parks/repairs geometry globally.
pub fn moveToWorkspace(win: model.WindowId, ws_idx: u8) void {
    const wm = wsf.providerOf(.sendToWs) orelse {
        log.warn("move_to_workspace: no sendToWs provider bound", .{});
        return;
    };
    if (!core.isValidWorkspaceIndex(ws_idx)) return;

    const m = pipeline.mut();
    const was_focused = m.focused == win;
    // Occupancy under the reconciler's union rule: a cover can claim this
    // screen while anchored elsewhere (all-view / multi-tag mask), and a move
    // can add OR remove that claim. Sample before the transition and let the
    // shared tail apply the bar's new answer before the reconcile reads it.
    const had_cover = reconcile_tails.currentOccupied(m);

    wm.workspaces.sendToWs.?(m, win, model.WSId.fromIndex(ws_idx));
    if (m.store.get(win) == null) return; // unknown window: no-op

    var ft: focus.FocusTransition = .none;
    if (ws_idx != m.current.index and was_focused) {
        ft = focus.focusFallback(m, .tiling_operation);
    }
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{ .mode = .focus }, ft);
}

/// EWMH `_NET_WM_DESKTOP` set form. `null` means all desktops (pin);
/// a value means that workspace, clearing a pin first.
pub fn setDesktop(win: model.WindowId, target: ?u8) void {
    const m = pipeline.mut();
    if (!canTagChange(m, win)) return;
    const e = m.store.getPtr(win) orelse return;

    if (target) |ws_idx| {
        if (!core.isValidWorkspaceIndex(ws_idx)) return;
        const dest = model.WSId.fromIndex(ws_idx);
        // A specific-desktop request also leaves all-desktops mode. Only
        // clear the pin once the move is known to be admissible: clearing it
        // first and then refusing a full destination would strand the window
        // on the current workspace with no move applied.
        if (model.isPinned(e.*)) {
            const home = model.findHome(m, win);
            const relist = if (home) |h| !h.eql(dest) else false;
            if (relist and m.ws[dest.index].tiled_order.len >= model.max_tiled_per_ws) return;
            e.mask = model.bit(m.current);
        }
        moveToWorkspace(win, ws_idx);
        return;
    }

    if (model.isPinned(e.*)) return;
    // EWMH all-desktops is a pin request: the config gate applies here too.
    if (!pinningEnabled()) return;
    const had_cover = reconcile_tails.currentOccupied(m);
    e.mask = model.ALL_MASK;
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{}, null);
}

/// Whether the live config allows pinning a window to every workspace.
/// Command and EWMH entry points consult this; the pure model transitions
/// (`pinToggle`) stay config-free so they remain directly testable.
fn pinningEnabled() bool {
    return core.getState().config.workspaces.pinning;
}

/// toggle_tag (Mod+Alt+N). Focus is left unchanged on add (multi-tag
/// gesture); removing the CURRENT tag evicts the window and re-focuses.
pub fn toggleTag(win: model.WindowId, ws_idx: u8, protect_current: bool) void {
    // Guard on the two hooks this command dispatches: with neither bound
    // there is nothing to toggle (and no reconcile to trigger).
    const add_prov = wsf.providerOf(.addToWs);
    const rem_prov = wsf.providerOf(.removeFromWs);
    if (add_prov == null and rem_prov == null) {
        log.warn("toggle_tag: no addToWs/removeFromWs provider bound", .{});
        return;
    }
    if (!core.isValidWorkspaceIndex(ws_idx)) return;

    const m = pipeline.mut();
    if (!canTagChange(m, win)) return;
    const e = m.store.get(win).?;

    const had_bit = model.taggedOn(e, model.WSId.fromIndex(ws_idx));
    const removing_current = ws_idx == m.current.index;
    // A tag edit can add or remove a cover's visibility here (the toggle may
    // target the current tag, and removing a cover's ANCHOR tag can retarget
    // it onto this workspace). Sample the union-rule occupancy before the
    // edit so the bar is re-derived before the reconcile reads work area.
    const had_cover = reconcile_tails.currentOccupied(m);

    var ft: focus.FocusTransition = .none;
    if (had_bit) {
        if (rem_prov) |rp| {
            if (!rp.workspaces.removeFromWs.?(m, win, model.WSId.fromIndex(ws_idx))) return; // last tag protected
        }
        if (removing_current and m.focused == win) {
            ft = focus.focusFallback(m, .tiling_operation);
        }
    } else {
        if (add_prov) |ap| ap.workspaces.addToWs.?(m, win, model.WSId.fromIndex(ws_idx), protect_current);
    }

    reconcile_tails.syncBarCovering(m, had_cover);
    if (removing_current) {
        // Visible-set changed on the shown workspace: atomic evict/map+retile.
        pipeline.reconcileGrabFocus(.{}, ft, .before, null);
    }
    if (!removing_current) {
        // Off-workspace change: the tag set changed; bump the fact so the
        // workspace-aware consumers redraw.
        core.window.bump();
    }
}

/// move_to_all_workspaces / toggle_tag_all: pinned <-> current-only.
pub fn pinWindow(win: model.WindowId) void {
    if (!pinningEnabled()) return;
    const wm = wsf.providerOf(.togglePin) orelse {
        log.warn("pin_window: no togglePin provider bound", .{});
        return;
    };
    const m = pipeline.mut();
    if (!canTagChange(m, win)) return;
    // Pinning makes a cover visible on every workspace, including this one;
    // a toggle back to current-only can also change the answer. Sample before
    // the edit so the bar claim lands before the reconcile reads work area.
    const had_cover = reconcile_tails.currentOccupied(m);
    wm.workspaces.togglePin.?(m, win);
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{}, null);
}

/// all_workspaces (Mod+5): flag flip; the reconciler maps foreign windows
/// on enter and parks them again on exit through the ordinary diff.
pub fn allWorkspaces() void {
    const wm = wsf.providerOf(.toggleAllView) orelse {
        log.warn("all_workspaces: no toggleAllView provider bound", .{});
        return;
    };
    const m = pipeline.mut();
    // All-view changes which covering windows are visible on the current
    // workspace: a fullscreen window elsewhere now shares this screen. The
    // bar's screen claim must follow the same fact as a workspace switch.
    const had_cover = reconcile_tails.currentOccupied(m);
    const before = m.viewParamsConst().*;
    const entering = wm.workspaces.toggleAllView.?(m);
    // The bar's layout/variant indicators render whichever view is shown; the
    // window fact alone does not carry that, so bump the layout fact when the
    // toggle changed the effective kind/variant (typically exiting a view
    // whose own configuration differs from the current workspace's).
    const after = m.viewParamsConst().*;
    if (before.kind != after.kind or before.variant_idx != after.variant_idx)
        core.layout.bump();
    var ft: focus.FocusTransition = .none;
    if (!entering and m.focused != null and !model.visibleOn(m, m.focused.?, m.current)) {
        ft = focus.focusFallback(m, .tiling_operation);
    }
    // Apply the new claim NOW (before the reconcile snapshots the workarea),
    // exactly like switchWorkspace, so the first pass already uses the
    // bar-less area when a fullscreen window now owns the screen and the bar
    // hides (or returns on exit). The shared tail bumps the fact only when the
    // answer actually changed, so a no-cover toggle does not churn a bar pass.
    reconcile_tails.syncBarCovering(m, had_cover);
    reconcile_tails.retile(.{ .mode = .focus_restack }, ft);
}

/// Workspace switch: one model transition + one reconcile; the LastSent diff
/// parks leavers once and maps+places arrivers. Kept protocol-side for the
/// pointer-hover query and focus suppression reset; `model.current` is the
/// single store (query's getCurrentWorkspace is a read-through facade).
pub fn switchWorkspace(ws_idx: u8) void {
    const m = pipeline.mut();
    if (!core.isValidWorkspaceIndex(ws_idx)) return;
    // No-op only when the view is already exactly this workspace (no
    // all-view to exit). In all-view the current index may already equal the
    // target: hitting the tag must still exit the all-view flag.
    if (m.current.index == ws_idx and !m.all_view_active) return;

    const t0: u64 = if (build_options.profile_key) core.monotonicNs() else 0;

    // Suppression reset, then the switch transition.
    focus.setSuppressReason(.none);

    // The shown view's params are captured BEFORE the flip: leaving the
    // all-view must compare against the VIEW's own kind/variant, not the
    // current workspace's (they can differ once the view has its own layout).
    const leaving = m.viewParamsConst().*;
    // All-view exit is a flag flip (emerges from visibility).
    m.all_view_active = false;

    // model.current is the ONLY store for the current workspace; the layout
    // params are per-workspace too.
    m.current = model.WSId.fromIndex(ws_idx);

    // Bump the window fact: the workspace indicator always changes on
    // switch. prepareClearFocus returns .none for an empty-to-empty switch,
    // so the focus fact alone can't guarantee a redraw.
    core.window.bump();
    // The window fact repaints only the frame-declaring segments (title,
    // tags): the layout/variants indicators render the ACTIVE view's
    // kind/variant, which that fact does not carry. The layout fact means
    // "the kind or variants changed"; bump it ONLY when the switch changed
    // what they render (an identical switch must not churn a redraw).
    const entering = m.ws[ws_idx].params;
    if (leaving.kind != entering.kind or leaving.variant_idx != entering.variant_idx)
        core.layout.bump();
    // Bar visibility follows the NEW workspace's fullscreen occupant. Apply
    // it NOW (X-free, no reconcile) so the first reconcile already reads the
    // correct screen claim / workarea — otherwise a deferred update would
    // need a SECOND reconcile, retiling geometry twice and flickering. No
    // `has_bar` guard: the hook is a no-op with no surface module.
    surfaces.updateBarVisibilityForWorkspace(ws_idx);
    // Bump the core fullscreen fact only when the target workspace carries
    // a covering occupant: spuriously bumping on every switch churns a bar
    // redraw (the claim was already applied above). OR rule (not the AND
    // screen-owner rule): any covering entry, anchored or merely visible on
    // the current workspace, owns the screen here.
    if (model.coveringOccupantOn(m, m.current, .anchored_or_visible) != null) core.fullscreen.bump();

    const t1: u64 = if (build_options.profile_key) core.monotonicNs() else 0;

    // The server grab wraps pure fire-and-forget XCB, so no blocking wait
    // can freeze input while it is held. All decision work (focus-candidate
    // selection, FocusTransition prep) runs BEFORE grabServer so a
    // fast-following keypress is never starved.

    // Keyboard-triggered switch focuses the model's tiered fallback
    // (newest-first MRU, then reversed tiled_order, then floating) — NO
    // pointer query: a synchronous round trip stalls the single-threaded
    // event loop, and a fast-following keypress waits behind that stall
    // ("quick workspace switches sometimes don't register"). A keyboard
    // switch has no pointer gesture to honor, so focus is decided purely
    // from the model.
    const ft: focus.FocusTransition = focus.focusFallback(m, .workspace_switch);

    const t2: u64 = if (build_options.profile_key) core.monotonicNs() else 0;

    // Reconcile + focus under one server grab. Geometry-before-focus
    // (FocusOrder.after): the arriving window may have been spawned
    // off-current and never mapped (the spawn path registers but defers the
    // map to the first reconcile). Firing xcb_set_input_focus on an unmapped
    // window is a BadMatch that leaves X focus on the old workspace's
    // window; `.after` maps the arriving window before applyPendingFocus
    // targets it, in the same flush.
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

/// This module's window contribution: pure model transitions + the workspace
/// commands; lifecycle is the query facade's init and model state lives in
/// the model.
pub const module: @import("window.contract").WindowModule = .{
    .name = "workspaces",
    .workspaces = .{
        .sendToWs = moveWindowToWs,
        .addToWs = tagAdd,
        .removeFromWs = tagRemove,
        .togglePin = pinToggle,
        .toggleAllView = allViewToggle,
    },
    .command = .{
        .switchWorkspace = switchWorkspace,
        .moveToWorkspace = moveToWorkspace,
        .setDesktop = setDesktop,
        .toggleTag = toggleTag,
        .pinWindow = pinWindow,
        .allWorkspaces = allWorkspaces,
    },
};
