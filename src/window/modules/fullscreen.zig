//! Fullscreen (covering) window management using `model.covering_ws` as the
//! source of truth, EWMH advertising, and deferred bar hide/show. A minimized
//! cover stays a parked ghost; a pinned float taking over a cover suspends and
//! restores the displaced cover on exit.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const model = @import("model");
const pipeline = @import("pipeline");
const focus = @import("focus");
const build_options = @import("build_options");
const log = std.log.scoped(.fullscreen);
const registry = @import("registry");
const surfaces = @import("surfaces").Surfaces;
const window_mods = @import("window_modules").modules;
const atoms = @import("atoms");

/// One pending bar transition (hidden/public for `take`).
pub const PendingBar = struct {
    win: u32,
    hide: bool,
};

/// Per-window pending bar intent (enter=hide, exit=show), awaiting
/// ConfigureNotify. At capacity, arming replaces the last slot.
pub const PendingBarTable = struct {
    pub const max = 8;
    entries: [max]PendingBar = undefined,
    len: usize = 0,

    /// Upserts `win`'s intent.
    pub fn arm(self: *PendingBarTable, win: u32, hide: bool) void {
        for (self.entries[0..self.len], 0..) |e, i| {
            if (e.win != win) continue;
            self.entries[i] = .{ .win = win, .hide = hide };
            return;
        }
        if (self.len == max) {
            // Fixed ceiling: reuse the last slot.
            self.entries[max - 1] = .{ .win = win, .hide = hide };
            return;
        }
        self.entries[self.len] = .{ .win = win, .hide = hide };
        self.len += 1;
    }

    /// Removes and returns `win`'s intent.
    pub fn take(self: *PendingBarTable, win: u32) ?PendingBar {
        for (self.entries[0..self.len], 0..) |e, i| {
            if (e.win != win) continue;
            const found = e;
            self.entries[i] = self.entries[self.len - 1];
            self.len -= 1;
            return found;
        }
        return null;
    }

    /// Reads without consuming.
    pub fn peek(self: *const PendingBarTable, win: u32) ?PendingBar {
        for (self.entries[0..self.len]) |e| {
            if (e.win == win) return e;
        }
        return null;
    }

    pub fn clear(self: *PendingBarTable) void {
        self.len = 0;
    }
};

var g_pending_bars: PendingBarTable = .{};

/// Cover displaced by a pinned float's temporary fullscreen (one level).
const Suspended = struct {
    win: model.WindowId,
    by: model.WindowId,
    ws: model.WSId,
};

var g_suspended: ?Suspended = null;

// EWMH atoms; zero when unavailable (write is skipped).
var g_net_wm_state: xcb.xcb_atom_t = 0;
var g_net_wm_state_fullscreen: xcb.xcb_atom_t = 0;

fn resetState() void {
    g_pending_bars.clear();
    g_suspended = null;
    g_net_wm_state = 0;
    g_net_wm_state_fullscreen = 0;
}

/// Drops a pending restore when either involved window goes away.
fn forgetSuspended(win: model.WindowId) void {
    if (g_suspended) |s| {
        if (s.win == win or s.by == win) g_suspended = null;
    }
}

pub fn init() anyerror!void {
    resetState();

    // Resolve EWMH atoms from the shared cache.
    g_net_wm_state = atoms.getAtomOrZero("_NET_WM_STATE");
    g_net_wm_state_fullscreen = atoms.getAtomOrZero("_NET_WM_STATE_FULLSCREEN");
}

pub fn deinit() void {
    resetState();
}

/// Toggles `win`'s fullscreen capture of the current workspace. The anchor is
/// untouched (covering windows cannot be mutated by floating geometry edits).
/// Returns false when missing or minimized.
pub fn toggleFullscreen(m: *model.Model, win: model.WindowId) bool {
    if (registry.hide.callHookBool(.isWindowHidden, .{ m, win })) return false;
    const e = m.store.getPtr(win) orelse return false;
    if (e.covering_ws != null) {
        // Capture pending restore before releaseCovering forgets it.
        const suspended = g_suspended;
        releaseCovering(m, win);
        if (suspended) |s| {
            if (s.by == win) restoreSuspended(m, s);
        }
        return true;
    }
    // Switch: an occupant yields only if the entrant can claim this workspace.
    const entrant_claims_ws = e.presence != .parked and model.visibleOn(m, win, m.current);
    if (entrant_claims_ws) {
        if (model.coveringOccupantOn(m, m.current, .anchored_or_visible)) |occupant| {
            if (occupant != win) {
                // Pinned-float takeover is temporary; others displace permanently.
                const suspends = model.isPinnedFloat(e.*);
                releaseCovering(m, occupant);
                if (suspends) {
                    // After release (which forgets records naming `occupant`).
                    g_suspended = .{ .win = occupant, .by = win, .ws = m.current };
                }
            }
        }
    }
    e.presence = .covering;
    e.covering_ws = m.current;
    return true;
}

/// Restores a suspended cover to `s.ws` only if all premises still hold.
fn restoreSuspended(m: *model.Model, s: Suspended) void {
    if (!s.ws.eql(m.current)) return;
    const target = m.store.getPtr(s.win) orelse return;
    // Includes parked ghosts.
    if (!model.visibleOn(m, s.win, s.ws)) return;
    // Do not steal from another occupant.
    if (model.coveringOccupantOn(m, s.ws, .anchored_or_visible)) |other| {
        if (other != s.win) return;
    }
    target.presence = .covering;
    target.covering_ws = s.ws;
}

/// Clears `win`'s covering intent and presence (one-way demote, no-op otherwise).
pub fn releaseCovering(m: *model.Model, win: model.WindowId) void {
    forgetSuspended(win);
    const e = m.store.getPtr(win) orelse return;
    // Preserve parked ghosts; only `.covering` drops to `.present`.
    e.presence = if (e.presence == .parked) .parked else .present;
    e.covering_ws = null;
}

/// Retargets `win`'s covering intent to unoccupied `ws` (packed ghosts included).
pub fn moveFullscreenTo(m: *model.Model, win: model.WindowId, ws: model.WSId) void {
    const eptr = m.store.getPtr(win) orelse return;
    if (eptr.covering_ws == null) return;
    eptr.covering_ws = ws;
}

// Persistence rides session records; no module blob needed.

// Protocol hooks: EWMH advertisement and deferred bar hide/show.

/// Sets/clears _NET_WM_STATE_FULLSCREEN through the current sink.
pub fn setEwmhFullscreenState(win: u32, is_fullscreen: bool) void {
    if (g_net_wm_state == xcb.XCB_ATOM_NONE or g_net_wm_state_fullscreen == xcb.XCB_ATOM_NONE) return;
    // currentCtx: a fresh ctx would rerun pre-reconcile duties mid-grab.
    pipeline.currentCtx().sink.setStateAtom(
        win,
        g_net_wm_state,
        g_net_wm_state_fullscreen,
        is_fullscreen,
    );
}

/// ConfigureNotify handler for deferred bar transitions (hide on fullscreen
/// dimensions confirmed, show on exit).
pub fn notifyConfigureIfPending(win: u32, width: u16, height: u16) void {
    // Peek until a decision fires; early ConfigureNotify must not drop intent.
    const pending = g_pending_bars.peek(win) orelse return;

    const cs = core.getState();
    const screen_w = @as(u16, @intCast(cs.screen.width_in_pixels));
    const screen_h = @as(u16, @intCast(cs.screen.height_in_pixels));

    // Model truth decides covering; dimensions only confirm server caught up.
    const m = pipeline.state();
    const covering = if (m.store.get(win)) |e| e.presence == .covering else false;

    if (pending.hide) {
        // Enter requires screen dimensions and model covering.
        if (width == screen_w and height == screen_h and covering) {
            _ = g_pending_bars.take(win);
            core.fullscreen.bump();
        }
    } else if (width != screen_w or height != screen_h) {
        // Exit: non-fullscreen dimensions; keep hidden if another still covers.
        if (!covering) {
            _ = g_pending_bars.take(win);
            core.fullscreen.bump();
        }
    }
}

/// Arm the deferred bar-hide from the fullscreenToggle path.
pub fn armPendingBarHide(win: u32) void {
    g_pending_bars.arm(win, true);
}

/// Arm the deferred bar-show after an exit reconcile (armed AFTER geometry
/// settles).
pub fn armPendingBarShow(win: u32) void {
    g_pending_bars.arm(win, false);
}

/// Drops `win`'s pending bar intent without waiting for confirmation.
pub fn resolvePendingBarNow(win: u32) void {
    _ = g_pending_bars.take(win);
}

/// Clears pending bar state on teardown; a pending show still bumps the fact.
pub fn onWindowGone(win: u32) void {
    // Suspended covers cannot be reclaimed once either side is gone.
    forgetSuspended(win);
    const pending = g_pending_bars.take(win) orelse return;
    // Pending hide dies with the window; pending show must bump the fact.
    if (!pending.hide) core.fullscreen.bump();
}

/// Fullscreen enter/exit/switch in one model transition + reconcile.
const FullscreenKind = enum { enter, exit, switch_ };

/// Covering toggle for an arbitrary window.
pub fn fullscreenToggleWindow(win: model.WindowId) void {
    fullscreenSetWindow(win, null);
}

/// Sets explicit fullscreen state for EWMH SET requests; null toggles.
pub fn fullscreenSetWindow(win: model.WindowId, want: ?bool) void {
    // Profile action-entry to synchronous transition completion.
    const fs_t0: u64 = if (build_options.profile_key) core.monotonicNs() else 0;
    const m = pipeline.mut();
    // A cover off the viewed workspace would claim the current hidden one.
    if (!model.visibleOn(m, win, m.current)) return;

    // Classify before toggling using the reconciler's occupancy rule (all-view
    // can make another workspace's cover own this screen).
    const prev_fs_win = model.coveringOccupantOn(m, m.current, .anchored_or_visible);
    const is_fs = model.isCovering(m, win);
    // Explicit target matching current state is a no-op.
    if (want) |target| if (target == is_fs) return;
    const kind: FullscreenKind =
        if (is_fs) .exit else if (prev_fs_win != null) .switch_ else .enter;
    const was_focused = m.focused == win;

    // Direct call: this module owns toggleCovering.
    if (!toggleFullscreen(m, win)) return;

    // Screen owner after toggle (exit may restore a suspended cover).
    const cover_after = model.coveringOccupantOn(m, m.current, .anchored_or_visible);

    // Exit reflow can generate synthetic crossings under the pointer; suppress
    // hover focus until settle (armed after transition is proven, before reconcile).
    if (kind == .exit) focus.setSuppressReason(.tiling_operation);

    // Covering winner takes focus unless exiting or already focused.
    // Model write before reconcile; X focus applied after reconcile in the grab.
    var ft: focus.FocusTransition = .none;
    if (kind != .exit and !was_focused) ft = focus.prepareAndSetFocus(m, win, .user_command);

    // Exit restores the bar claim before reconcile so workarea/layout is right
    // in one pass instead of resizing twice when the bar remaps.
    if (kind == .exit) surfaces.updateBarVisibilityForWorkspace(m.current.index);

    // One server grab makes reconcile, focus, EWMH writes, and bar changes atomic.
    // Focus applies after reconcile so the entrant is mapped/raised first.
    {
        const g = pipeline.grabScoped();
        defer g.deinit();
        g.reconcileNow(.{ .force_restack = true });
        focus.applyPendingFocus(ft);
        // EWMH advertisement inside the grab: clear prior winner, set entrant.
        for (&window_mods) |*wm_mod| {
            if (wm_mod.setEwmhFullscreenState) |hook| {
                if (kind == .switch_) {
                    if (prev_fs_win) |old| hook(old, false);
                }
                hook(win, kind != .exit);
                // Exit that restored a suspended cover re-advertises it.
                if (kind == .exit) {
                    if (cover_after) |restored| {
                        if (restored != win) hook(restored, true);
                    }
                }
            }
        }
        // ENTER hides the bar immediately; EXIT arms show for cleanup below.
        if (kind != .exit) {
            surfaces.hideBarForFullscreen();
        } else {
            registry.dispatchAll(.armPendingBarShow, .{win});
        }
    }

    // Exit bumps the screen-owner fact immediately (deferred show confirmation
    // never arrives when the restored anchor already matches screen size).
    if (kind == .exit) {
        registry.dispatchAll(.resolvePendingBarNow, .{win});
        core.fullscreen.bump();
        // Settle after geometry flush so exit-generated crossings are filtered.
        focus.beginTilingOpSettle();
    }

    // Synchronous completion includes reconcile, bar hide, and flush.
    if (build_options.profile_key) {
        const dt = core.monotonicNs() - fs_t0;
        log.info("[FSPROF] win={d} kind={s} done {d}ns", .{
            win, @tagName(kind), dt,
        });
    }
}

/// This module's window contribution.
pub const module: @import("window.contract").WindowModule = .{
    .name = "fullscreen",
    .init = init,
    .deinit = deinit,
    .notifyConfigureIfPending = notifyConfigureIfPending,
    .onWindowGone = onWindowGone,
    .setEwmhFullscreenState = setEwmhFullscreenState,
    .armPendingBarHide = armPendingBarHide,
    .armPendingBarShow = armPendingBarShow,
    .resolvePendingBarNow = resolvePendingBarNow,
    .covering = .{
        .toggleCovering = toggleFullscreen,
        .releaseCovering = releaseCovering,
        .moveCoveringTo = moveFullscreenTo,
    },
    .command = .{
        .toggleFullscreenWindow = fullscreenToggleWindow,
        .setFullscreenWindow = fullscreenSetWindow,
    },
};
