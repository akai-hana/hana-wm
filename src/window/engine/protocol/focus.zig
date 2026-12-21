//! X11 focus protocol: apply/clear/track input focus, button grabs, and
//! EnterNotify suppression. Focus truth is `model.focused`; `last_applied` is
//! only a cache of what was pushed to X.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const icccm = @import("icccm");
const query = @import("query");
const log = std.log.scoped(.focus);
const pipeline = @import("pipeline");
const model_mod = @import("model");
const types = @import("types");
const registry = @import("registry");
const focus_select = @import("focus_select");
const atoms = @import("atoms");
const requests = @import("requests");
const reconcile = @import("reconcile");

const SpawnCursor = struct { x: i16 = 0, y: i16 = 0 };

const State = struct {
    last_applied: ?u32 = null,
    suppress_reason: core.FocusSuppressReason = .none,
    net_active_window: xcb.xcb_atom_t = xcb.XCB_ATOM_NONE,
    tiling_op_cookie: ?xcb.xcb_get_input_focus_cookie_t = null,
    spawn_cursor: SpawnCursor = .{},
    warned_focus_steal: bool = false,
};

var state: State = .{};

pub fn init() void {
    state = .{ .net_active_window = atoms.getAtomCached("_NET_ACTIVE_WINDOW") orelse 0 };
}

pub fn deinit() void {
    if (state.tiling_op_cookie != null) icccm.discardCookie(core.getState().conn, state.tiling_op_cookie);
    state = .{};
}

pub inline fn getFocused() ?u32 {
    if (!core.isModelReady()) return null;
    return pipeline.state().focused;
}

pub inline fn getSuppressReason() core.FocusSuppressReason {
    return state.suppress_reason;
}

pub fn spawnCursor() SpawnCursor {
    return state.spawn_cursor;
}

pub fn snapshotSpawnCursor(conn: core.Connection) void {
    const reply = xcb.xcb_query_pointer_reply(conn, xcb.xcb_query_pointer(conn, core.getState().root), null);
    defer if (reply) |r| std.c.free(r);
    if (reply) |r| state.spawn_cursor = .{ .x = r.*.root_x, .y = r.*.root_y };
}

pub inline fn shouldSuppressEnterNotify() bool {
    return state.suppress_reason == .tiling_operation;
}

// CurrentTime (0): clients forward the WM timestamp into their own
// XSetInputFocus, which the server drops if older than the last focus change.
inline fn focusNow(conn: core.Connection, win: u32) void {
    _ = xcb.xcb_set_input_focus(conn, xcb.XCB_INPUT_FOCUS_POINTER_ROOT, win, 0);
}

pub inline fn setSuppressReason(r: core.FocusSuppressReason) void {
    state.suppress_reason = r;
}

fn grabButtons(win: u32, focused: bool) void {
    const conn = core.getState().conn;
    _ = xcb.xcb_ungrab_button(conn, xcb.XCB_BUTTON_INDEX_ANY, win, xcb.XCB_MOD_MASK_ANY);
    if (focused) return;
    _ = xcb.xcb_grab_button(conn, 0, win, xcb.XCB_EVENT_MASK_BUTTON_PRESS, xcb.XCB_GRAB_MODE_SYNC, xcb.XCB_GRAB_MODE_SYNC, xcb.XCB_NONE, xcb.XCB_NONE, xcb.XCB_BUTTON_INDEX_ANY, xcb.XCB_MOD_MASK_ANY);
}

pub fn initWindowGrabs(win: u32) void {
    grabButtons(win, false);
}

pub const Reason = enum { mouse_click, mouse_enter, user_command, tiling_operation, window_spawn, workspace_switch };

const CommitFlags = struct {
    set_input_focus: bool,
    raise: bool,
    take_focus_known: bool,
    new_suppress: core.FocusSuppressReason,
};

pub const SetFocusIntent = struct {
    win: u32,
    old: ?u32,
    flags: CommitFlags,
};

pub const ClearFocusIntent = struct { old: ?u32 };

pub const FocusTransition = union(enum) {
    set: SetFocusIntent,
    clear: ClearFocusIntent,
    /// Target is no_input: focus must not move (distinct from `.none` dedup).
    no_input: void,
    none: void,
};

pub inline fn yieldsModelFocus(t: FocusTransition) bool {
    return switch (t) {
        .set, .clear => true,
        .no_input, .none => false,
    };
}

const Etiquette = struct { raise: bool, suppress: ?core.FocusSuppressReason, force_set_input_focus: bool };

fn etiquetteFor(reason: Reason) Etiquette {
    return switch (reason) {
        // Click raises even when already focused.
        .mouse_click => .{ .raise = true, .suppress = .none, .force_set_input_focus = false },
        // Hover never raises (synthetic FocusIn pairs confuse Electron).
        .mouse_enter => .{ .raise = false, .suppress = null, .force_set_input_focus = false },
        .user_command => .{ .raise = true, .suppress = .none, .force_set_input_focus = false },
        // Tiling owns stacking.
        .tiling_operation => .{ .raise = false, .suppress = null, .force_set_input_focus = false },
        .window_spawn => .{ .raise = false, .suppress = .window_spawn, .force_set_input_focus = false },
        // Clear suppression, force X focus, no raise.
        .workspace_switch => .{ .raise = false, .suppress = .none, .force_set_input_focus = true },
    };
}

inline fn suppressSpawnCrossing(root_x: i16, root_y: i16) bool {
    if (getSuppressReason() != .window_spawn) return false;
    // Mapping under a parked cursor yields a synthetic pair at the same pixel;
    // stay armed until a genuine move clears it.
    const cursor = spawnCursor();
    if (root_x == cursor.x and root_y == cursor.y) return true;
    setSuppressReason(.none);
    return false;
}

pub inline fn crossingShouldDrop(root_x: i16, root_y: i16) bool {
    if (registry.dispatchFirstTrue(.isDragging, .{})) return true;
    return suppressSpawnCrossing(root_x, root_y);
}

pub inline fn canFocusReach(win: u32) bool {
    const m = pipeline.state();
    if (!query.isOnCurrentWorkspace(win) and !m.all_view_active) return false;
    return !registry.callHookBool(.isWindowHidden, .{ m, win });
}

pub inline fn maybeFocusWindow(win: u32) void {
    if (!canFocusReach(win)) return;
    grabFocus(win, .mouse_enter);
}

fn resolveFocusTarget(win: u32, reason: Reason) bool {
    if (query.isInvalidWindow(win)) return false;
    const m = pipeline.state();
    const e = m.store.get(win) orelse return false;
    if (e.presence == .parked) return false;
    if (reason == .mouse_click and !isWindowMapped(core.getState().conn, win)) return false;
    return true;
}

/// Phase 1: resolve input model from cache and return the focus transition.
pub fn prepareFocus(win: u32, reason: Reason) FocusTransition {
    if (!resolveFocusTarget(win, reason)) return .none;
    const resolved = icccm.peekInputModelResolved(win) orelse icccm.provisionalResolution();
    if (resolved.model == .no_input) return .no_input;
    const et = etiquetteFor(reason);
    const raise = et.raise and !query.stackingOwnedByReconcile(win);
    const same_applied = state.last_applied == win;
    if (same_applied and !raise) return .none;
    const old: ?u32 = if (same_applied) null else state.last_applied;
    return .{ .set = .{
        .win = win,
        .old = old,
        .flags = .{
            .set_input_focus = et.force_set_input_focus or resolved.model != .globally_active,
            .raise = raise,
            .take_focus_known = resolved.take_focus,
            .new_suppress = et.suppress orelse state.suppress_reason,
        },
    } };
}

pub fn prepareClearFocus() FocusTransition {
    const applied = state.last_applied;
    const focused = getFocused();
    if (applied == null) return .none;
    if (focused) |f| if (f != applied) log.warn("focus: clear divergence last_applied=0x{x} model.focused=0x{x}; clearing applied", .{ applied.?, f });
    return .{ .clear = .{ .old = applied } };
}

/// Fallback order: focus_mru -> reversed tiled_order -> floating.
pub fn focusFallback(m: *model_mod.Model, reason: Reason) FocusTransition {
    var excluded: ?model_mod.WindowId = null;
    while (fallbackFocusCandidate(m, m.current, excluded)) |winner| {
        const prep = prepareAndSetFocus(m, winner, reason);
        if (prep == .no_input) {
            excluded = winner;
            continue;
        }
        return prep;
    }
    // prepareClearFocus reads model focus, so run it before clearing.
    const prep = prepareClearFocus();
    clearFocus(m);
    return prep;
}

pub fn prepareAndSetFocus(m: *model_mod.Model, win: model_mod.WindowId, reason: Reason) FocusTransition {
    const prep = prepareFocus(win, reason);
    if (yieldsModelFocus(prep)) setFocus(m, win);
    return prep;
}

fn clearTail() void {
    state.last_applied = null;
    state.suppress_reason = .none;
    const cs = core.getState();
    focusNow(cs.conn, cs.root);
    core.focus.bump();
    advertiseActiveWindow(xcb.XCB_WINDOW_NONE);
}

/// Phase 2: fire-and-forget XCB apply, safe inside a server grab.
pub fn applyPendingFocus(t: FocusTransition) void {
    switch (t) {
        .set => |intent| {
            state.last_applied = intent.win;
            state.suppress_reason = intent.flags.new_suppress;
            grabButtons(intent.win, true);
            if (intent.old) |o| grabButtons(o, false);
            const conn = core.getState().conn;
            if (intent.flags.set_input_focus) focusNow(conn, intent.win);
            if (intent.flags.raise) {
                requests.raiseWindow(conn, intent.win);
                reconcile.floatRaise(intent.win);
            }
            if (intent.flags.take_focus_known) icccm.sendWMTakeFocusKnown(conn, intent.win, 0, true);
            core.focus.bump();
            advertiseActiveWindow(intent.win);
        },
        .clear => |intent| {
            if (intent.old) |old_win| grabButtons(old_win, false);
            clearTail();
        },
        .no_input, .none => {},
    }
}

/// Pushes model focus back after a client self-focuses (never adopts steals).
pub fn handleFocusIn(event: *const xcb.xcb_focus_in_event_t) void {
    if (event.mode != xcb.XCB_NOTIFY_MODE_NORMAL) return;
    const win = event.event;
    if (!query.isValidManagedWindow(win)) return;
    const m = pipeline.state();
    if (m.focused == win) return;
    if (!state.warned_focus_steal) {
        state.warned_focus_steal = true;
        log.warn("focus: 0x{x} stole input focus (model.focused=0x{x}); reasserting", .{ win, m.focused orelse xcb.XCB_WINDOW_NONE });
    }
    reassertFocus(m);
}

fn reassertFocus(m: *const model_mod.Model) void {
    if (m.focused) |target| {
        if (!m.store.has(target)) {
            const cs = core.getState();
            focusNow(cs.conn, cs.root);
            core.focus.bump();
            return;
        }
        const resolved = icccm.peekInputModelResolved(target) orelse icccm.provisionalResolution();
        applyPendingFocus(.{ .set = .{
            .win = target,
            .old = null,
            .flags = .{ .set_input_focus = true, .raise = false, .take_focus_known = resolved.take_focus, .new_suppress = state.suppress_reason },
        } });
    } else clearTail();
}

inline fn isWindowMapped(conn: core.Connection, win: u32) bool {
    const reply = xcb.xcb_get_window_attributes_reply(conn, xcb.xcb_get_window_attributes(conn, win), null) orelse return false;
    defer std.c.free(reply);
    return reply.*.map_state == xcb.XCB_MAP_STATE_VIEWABLE;
}

fn advertiseActiveWindow(win: u32) void {
    if (state.net_active_window == xcb.XCB_ATOM_NONE) return;
    const cs = core.getState();
    _ = xcb.xcb_change_property(cs.conn, xcb.XCB_PROP_MODE_REPLACE, cs.root, state.net_active_window, xcb.XCB_ATOM_WINDOW, 32, 1, &win);
}

/// Fires async "server caught up" round trip for crossing settle.
pub fn beginTilingOpSettle() void {
    icccm.discardCookie(core.getState().conn, state.tiling_op_cookie);
    state.tiling_op_cookie = xcb.xcb_get_input_focus(core.getState().conn);
}

pub fn drainTilingOpSettle() void {
    const cookie = state.tiling_op_cookie orelse return;
    var reply: ?*anyopaque = null;
    var err: ?*xcb.xcb_generic_error_t = null;
    _ = xcb.xcb_poll_for_reply(core.getState().conn, cookie.sequence, &reply, &err);
    if (reply == null and err == null) return;
    state.tiling_op_cookie = null;
    if (err) |e| {
        std.c.free(e);
        return;
    }
    std.c.free(reply.?);
    if (state.suppress_reason == .tiling_operation) state.suppress_reason = .none;
}

pub fn grabFocus(win: u32, reason: Reason) void {
    grabFocusWithDuty(win, reason, null);
}

pub fn grabFocusWithDuty(win: u32, reason: Reason, duty: ?*const fn () void) void {
    const ft = prepareFocus(win, reason);
    if (!yieldsModelFocus(ft)) return;
    setFocus(pipeline.mut(), win);
    if (reason == .mouse_enter) {
        const g = pipeline.grabOnly();
        defer g.deinit();
        applyPendingFocus(ft);
        return;
    }
    pipeline.reconcileGrabFocus(.{}, ft, .before, duty);
}

pub fn cycleFocus(dir: types.Dir, duty: *const fn () void) void {
    const target = cycleTarget(dir) orelse return;
    grabFocusWithDuty(target, .user_command, duty);
}

pub fn cycleTarget(dir: types.Dir) ?u32 {
    return focus_select.cycleTarget(pipeline.state(), getFocused(), dir);
}

pub const setFocus = focus_select.setFocus;
pub const clearFocus = focus_select.clearFocus;
pub const focusedBorderColor = focus_select.focusedBorderColor;
pub const fallbackFocusCandidate = focus_select.fallbackFocusCandidate;
pub const previousFocusCandidate = focus_select.previousFocusCandidate;
pub const collectCyclePool = focus_select.collectCyclePool;
