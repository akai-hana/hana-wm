//! Fullscreen (covering) state machine, EWMH advertising, and deferred bar hide/show.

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

pub const PendingBar = struct { win: u32, hide: bool };

pub const PendingBarTable = struct {
    pub const max = 8;
    entries: [max]PendingBar = undefined,
    len: usize = 0,

    pub fn arm(self: *PendingBarTable, win: u32, hide: bool) void {
        for (self.entries[0..self.len], 0..) |e, i| {
            if (e.win != win) continue;
            self.entries[i] = .{ .win = win, .hide = hide };
            return;
        }
        if (self.len == max) {
            self.entries[max - 1] = .{ .win = win, .hide = hide };
            return;
        }
        self.entries[self.len] = .{ .win = win, .hide = hide };
        self.len += 1;
    }

    pub fn take(self: *PendingBarTable, win: u32) ?PendingBar {
        for (self.entries[0..self.len], 0..) |e, i| {
            if (e.win != win) continue;
            self.entries[i] = self.entries[self.len - 1];
            self.len -= 1;
            return e;
        }
        return null;
    }

    pub fn peek(self: *const PendingBarTable, win: u32) ?PendingBar {
        for (self.entries[0..self.len]) |e| if (e.win == win) return e;
        return null;
    }

    pub fn clear(self: *PendingBarTable) void {
        self.len = 0;
    }
};

const Suspended = struct { win: model.WindowId, by: model.WindowId, ws: model.WSId };

const State = struct {
    pending_bars: PendingBarTable = .{},
    suspended: ?Suspended = null,
    net_wm_state: xcb.xcb_atom_t = 0,
    net_wm_state_fullscreen: xcb.xcb_atom_t = 0,
};
var fullscreenState: State = .{};

fn resetState() void {
    fullscreenState = .{};
}

pub fn resetForTests() void {
    resetState();
}

fn forgetSuspended(win: model.WindowId) void {
    if (fullscreenState.suspended) |s| {
        if (s.win == win or s.by == win) fullscreenState.suspended = null;
    }
}

pub fn init() anyerror!void {
    resetState();
    fullscreenState.net_wm_state = atoms.getAtomOrZero("_NET_WM_STATE");
    fullscreenState.net_wm_state_fullscreen = atoms.getAtomOrZero("_NET_WM_STATE_FULLSCREEN");
}

pub fn deinit() void {
    resetState();
}

pub fn toggleFullscreen(m: *model.Model, win: model.WindowId) bool {
    if (registry.callHookBool(.isWindowHidden, .{ m, win })) return false;
    const e = m.store.getPtr(win) orelse return false;
    if (e.covering_ws != null) {
        const suspended = fullscreenState.suspended;
        releaseCovering(m, win);
        if (suspended) |s| if (s.by == win) restoreSuspended(m, s);
        return true;
    }
    if (e.presence != .parked and model.visibleOn(m, win, m.current)) {
        if (model.coveringOccupantOn(m, m.current, .anchored_or_visible)) |occupant| if (occupant != win) {
            const suspends = model.isPinnedFloat(e.*);
            releaseCovering(m, occupant);
            if (suspends) fullscreenState.suspended = .{ .win = occupant, .by = win, .ws = m.current };
        };
    }
    e.presence = .covering;
    e.covering_ws = m.current;
    return true;
}

fn restoreSuspended(m: *model.Model, s: Suspended) void {
    if (!s.ws.eql(m.current)) return;
    const target = m.store.getPtr(s.win) orelse return;
    if (!model.visibleOn(m, s.win, s.ws)) return;
    if (model.coveringOccupantOn(m, s.ws, .anchored_or_visible)) |other| if (other != s.win) return;
    target.presence = .covering;
    target.covering_ws = s.ws;
}

pub fn releaseCovering(m: *model.Model, win: model.WindowId) void {
    forgetSuspended(win);
    const e = m.store.getPtr(win) orelse return;
    e.presence = if (e.presence == .parked) .parked else .present;
    e.covering_ws = null;
}

pub fn moveFullscreenTo(m: *model.Model, win: model.WindowId, ws: model.WSId) void {
    const eptr = m.store.getPtr(win) orelse return;
    if (eptr.covering_ws == null) return;
    eptr.covering_ws = ws;
}

pub fn setEwmhFullscreenState(win: u32, is_fullscreen: bool) void {
    if (fullscreenState.net_wm_state == xcb.XCB_ATOM_NONE or fullscreenState.net_wm_state_fullscreen == xcb.XCB_ATOM_NONE) return;
    pipeline.currentCtx().sink.setStateAtom(win, fullscreenState.net_wm_state, fullscreenState.net_wm_state_fullscreen, is_fullscreen);
}

pub fn notifyConfigureIfPending(win: u32, width: u16, height: u16) void {
    const pending = fullscreenState.pending_bars.peek(win) orelse return;
    const cs = core.getState();
    const screen_w: u16 = @intCast(cs.screen.width_in_pixels);
    const screen_h: u16 = @intCast(cs.screen.height_in_pixels);
    const m = pipeline.state();
    const covering = if (m.store.get(win)) |e| e.presence == .covering else false;
    if (pending.hide) {
        if (width == screen_w and height == screen_h and covering) {
            _ = fullscreenState.pending_bars.take(win);
            core.fullscreen.bump();
        }
    } else if (width != screen_w or height != screen_h) {
        if (!covering) {
            _ = fullscreenState.pending_bars.take(win);
            core.fullscreen.bump();
        }
    }
}

pub fn armPendingBarHide(win: u32) void {
    fullscreenState.pending_bars.arm(win, true);
}

pub fn armPendingBarShow(win: u32) void {
    fullscreenState.pending_bars.arm(win, false);
}

pub fn resolvePendingBarNow(win: u32) void {
    _ = fullscreenState.pending_bars.take(win);
}

pub fn onWindowGone(win: u32) void {
    forgetSuspended(win);
    const pending = fullscreenState.pending_bars.take(win) orelse return;
    if (!pending.hide) core.fullscreen.bump();
}

const FullscreenKind = enum { enter, exit, switch_ };

pub fn fullscreenToggleWindow(win: model.WindowId) void {
    fullscreenSetWindow(win, null);
}

pub fn fullscreenSetWindow(win: model.WindowId, want: ?bool) void {
    const fs_t0: u64 = if (build_options.profile_key) core.monotonicNs() else 0;
    const m = pipeline.mut();
    if (!model.visibleOn(m, win, m.current)) return;
    const prev_fs_win = model.coveringOccupantOn(m, m.current, .anchored_or_visible);
    const is_fs = model.isCovering(m, win);
    if (want) |target| if (target == is_fs) return;
    const kind: FullscreenKind = if (is_fs) .exit else if (prev_fs_win != null) .switch_ else .enter;
    const was_focused = m.focused == win;
    if (!toggleFullscreen(m, win)) return;
    const cover_after = model.coveringOccupantOn(m, m.current, .anchored_or_visible);
    if (kind == .exit) focus.setSuppressReason(.tiling_operation);
    var ft: focus.FocusTransition = .none;
    if (kind != .exit and !was_focused) ft = focus.prepareAndSetFocus(m, win, .user_command);
    if (kind == .exit) surfaces.updateBarVisibilityForWorkspace(m.current.index);
    {
        const grab = pipeline.grabScoped();
        defer grab.deinit();
        grab.reconcileNow(.{ .force_restack = true });
        focus.applyPendingFocus(ft);
        for (&window_mods) |*wm_mod| {
            const hook = wm_mod.setEwmhFullscreenState orelse continue;
            if (kind == .switch_) if (prev_fs_win) |old| hook(old, false);
            hook(win, kind != .exit);
            if (kind == .exit) if (cover_after) |restored| if (restored != win) hook(restored, true);
        }
        if (kind != .exit) {
            surfaces.hideBarForFullscreen();
        } else {
            registry.dispatchAll(.armPendingBarShow, .{win});
        }
    }
    if (kind == .exit) {
        registry.dispatchAll(.resolvePendingBarNow, .{win});
        core.fullscreen.bump();
        focus.beginTilingOpSettle();
    }
    if (build_options.profile_key) {
        const dt = core.monotonicNs() - fs_t0;
        log.info("[FSPROF] win={d} kind={s} done {d}ns", .{ win, @tagName(kind), dt });
    }
}

pub const module: @import("window.contract").WindowModule = .{
    .name = "fullscreen",
    .init = init,
    .deinit = deinit,
    .resetForTests = resetForTests,
    .notifyConfigureIfPending = notifyConfigureIfPending,
    .onWindowGone = onWindowGone,
    .setEwmhFullscreenState = setEwmhFullscreenState,
    .armPendingBarHide = armPendingBarHide,
    .armPendingBarShow = armPendingBarShow,
    .resolvePendingBarNow = resolvePendingBarNow,
    .toggleCovering = toggleFullscreen,
    .releaseCovering = releaseCovering,
    .moveCoveringTo = moveFullscreenTo,
    .toggleFullscreenWindow = fullscreenToggleWindow,
    .setFullscreenWindow = fullscreenSetWindow,
};
