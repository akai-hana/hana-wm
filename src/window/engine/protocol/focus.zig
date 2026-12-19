//! X11 focus protocol: apply/clear/track input focus, button grabs, and
//! EnterNotify suppression. Focus-property cache and ICCCM input-model
//! resolution live in icccm.zig. Focus truth is `model.focused`; `last_applied`
//! is only a cache of what was pushed to X. Callers read `getFocused()`.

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

/// Pointer root position at spawn admission, compared against synthetic crossings.
const SpawnCursor = struct { x: i16 = 0, y: i16 = 0 };

// Single per-process State struct resets in one assignment.

const State = struct {
    /// Last window we applied X focus to (dedupe + grab bookkeeping).
    last_applied: ?u32 = null,
    suppress_reason: core.FocusSuppressReason = .none,

    // _NET_ACTIVE_WINDOW atom; NONE if unavailable at init.
    net_active_window: xcb.xcb_atom_t = xcb.XCB_ATOM_NONE,

    // Pending "server caught up" reply from beginTilingOpSettle.
    tiling_op_cookie: ?xcb.xcb_get_input_focus_cookie_t = null,

    /// Spawn-admission pointer snapshot.
    spawn_cursor: SpawnCursor = .{},

    /// Once-per-process warn latch for FocusIn reasserts.
    warned_focus_steal: bool = false,
};

// Per-process focus state, reset by init/deinit.
var state: State = .{};

pub fn init() void {
    state = .{ .net_active_window = atoms.getAtomCached("_NET_ACTIVE_WINDOW") orelse 0 };
}

pub fn deinit() void {
    // Discard any pending cookie; safe before init or on repeat calls.
    if (state.tiling_op_cookie != null) icccm.discardCookie(core.getState().conn, state.tiling_op_cookie);
    state = .{};
}

// Query API (pure reads)

/// Focus truth: `model.focused` (null before the model exists).
pub inline fn getFocused() ?u32 {
    if (!core.isModelReady()) return null;
    return pipeline.state().focused;
}

pub inline fn getSuppressReason() core.FocusSuppressReason {
    return state.suppress_reason;
}

/// Spawn-admission pointer snapshot.
pub fn spawnCursor() SpawnCursor {
    return state.spawn_cursor;
}

/// Snapshots pointer root position at spawn admission for crossing suppression.
pub fn snapshotSpawnCursor(conn: core.Connection) void {
    const reply = xcb.xcb_query_pointer_reply(conn, xcb.xcb_query_pointer(conn, core.getState().root), null);
    defer if (reply) |r| std.c.free(r);
    if (reply) |r| {
        state.spawn_cursor = .{ .x = r.*.root_x, .y = r.*.root_y };
    }
}

/// True when an EnterNotify should be ignored (non-coordinate suppression).
pub inline fn shouldSuppressEnterNotify() bool {
    return state.suppress_reason == .tiling_operation;
}

// Always pass CurrentTime (0): Electron/Qt forward the WM timestamp to their
// own XSetInputFocus, which the server drops if older than the last focus change.

/// Sets X input focus to `win` with CurrentTime.
inline fn focusNow(conn: core.Connection, win: u32) void {
    _ = xcb.xcb_set_input_focus(conn, xcb.XCB_INPUT_FOCUS_POINTER_ROOT, win, 0);
}

/// Writes suppress_reason independently of a focus change.
pub inline fn setSuppressReason(r: core.FocusSuppressReason) void {
    state.suppress_reason = r;
}

// Button grabs are a focus-protocol concern.

/// Releases all button grabs on `win`, re-grabbing when unfocused.
fn grabButtons(win: u32, focused: bool) void {
    const conn = core.getState().conn;
    _ = xcb.xcb_ungrab_button(conn, xcb.XCB_BUTTON_INDEX_ANY, win, xcb.XCB_MOD_MASK_ANY);
    if (focused) return;
    _ = xcb.xcb_grab_button(
        conn,
        0,
        win,
        xcb.XCB_EVENT_MASK_BUTTON_PRESS,
        xcb.XCB_GRAB_MODE_SYNC,
        xcb.XCB_GRAB_MODE_SYNC,
        xcb.XCB_NONE,
        xcb.XCB_NONE,
        xcb.XCB_BUTTON_INDEX_ANY,
        xcb.XCB_MOD_MASK_ANY,
    );
}

/// Initial button grabs for a registered window.
pub fn initWindowGrabs(win: u32) void {
    grabButtons(win, false);
}

pub const Reason = enum {
    /// Direct click on an unfocused window.
    mouse_click,

    /// EnterNotify hover (focus-follows-mouse).
    mouse_enter,

    /// Keyboard-driven focus cycle or explicit WM command.
    user_command,

    /// Internal retile reassigned focus (tiling owns stacking).
    tiling_operation,

    /// Spawn crossing suppression.
    window_spawn,

    /// Workspace switch: clear suppression, force X focus on target, no raise.
    workspace_switch,
};

// Side effects applied by applyPendingFocus; non-defaulted so callers are explicit.
const CommitFlags = struct {
    /// Send xcb_set_input_focus (forced true by workspace_switch).
    set_input_focus: bool,

    /// Raise to top of stack.
    raise: bool,

    /// Send WM_TAKE_FOCUS from the cached protocol answer.
    take_focus_known: bool,

    /// New suppress_reason.
    new_suppress: core.FocusSuppressReason,
};

// Two-phase commit: prepare outside the grab (no X traffic), apply inside it
// (fire-and-forget XCB only). Caller writes the model before the grab.

pub const SetFocusIntent = struct {
    win: u32,
    old: ?u32,
    flags: CommitFlags,
};

pub const ClearFocusIntent = struct {
    old: ?u32,
};

pub const FocusTransition = union(enum) {
    set: SetFocusIntent,
    clear: ClearFocusIntent,
    /// Target is no_input: focus must not move (distinct from `.none` dedup).
    no_input: void,
    none: void,
};

/// Whether the transition lands focus and licenses a model write (`.no_input`
/// is false, unlike a naive `!= .none` test).
pub inline fn yieldsModelFocus(t: FocusTransition) bool {
    return switch (t) {
        .set, .clear => true,
        .no_input, .none => false,
    };
}

/// Per-reason focus policy as data.
const Etiquette = struct {
    /// Whether a focus target is raised here (reconciler-owned stacking is
    /// excluded in prepareFocus).
    raise: bool,
    /// Suppression reason to set; null leaves the current one alone.
    suppress: ?core.FocusSuppressReason,
    /// Force xcb_set_input_focus even for globally_active input.
    force_set_input_focus: bool,
};

/// One row per reason; switch exhaustiveness catches missing variants.
fn etiquetteFor(reason: Reason) Etiquette {
    return switch (reason) {
        // Click raises even when already focused.
        .mouse_click => .{ .raise = true, .suppress = .none, .force_set_input_focus = false },
        // Hover never raises (synthetic FocusIn pairs confuse Electron).
        .mouse_enter => .{ .raise = false, .suppress = null, .force_set_input_focus = false },
        .user_command => .{ .raise = true, .suppress = .none, .force_set_input_focus = false },
        // Tiling owns stacking.
        .tiling_operation => .{ .raise = false, .suppress = null, .force_set_input_focus = false },
        // Own suppression reason so tiling ops do not inherit it.
        .window_spawn => .{ .raise = false, .suppress = .window_spawn, .force_set_input_focus = false },
        // Clear suppression; force X focus; no raise (stacking already correct).
        .workspace_switch => .{ .raise = false, .suppress = .none, .force_set_input_focus = true },
    };
}

// Crossing suppression + hover focus.

inline fn suppressSpawnCrossing(root_x: i16, root_y: i16) bool {
    if (getSuppressReason() != .window_spawn) return false;
    // Mapping under a parked cursor yields a pair of crossings at the same
    // pixel; stay armed until a genuine move clears it.
    const cursor = spawnCursor();
    if (root_x == cursor.x and root_y == cursor.y) return true;
    setSuppressReason(.none);
    return false;
}

/// Drops crossings while dragging or for a spawn's synthetic crossing.
pub inline fn crossingShouldDrop(root_x: i16, root_y: i16) bool {
    if (registry.drag.dispatchFirstTrue(.isDragging, .{})) return true;
    return suppressSpawnCrossing(root_x, root_y);
}

/// True when `win` can receive focus: on current workspace/all-view and not hidden.
pub inline fn canFocusReach(win: u32) bool {
    const m = pipeline.state();
    if (!query.isOnCurrentWorkspace(win) and !m.all_view_active) return false;
    return !registry.hide.callHookBool(.isWindowHidden, .{ m, win });
}

pub inline fn maybeFocusWindow(win: u32) void {
    if (!canFocusReach(win)) return;
    grabFocus(win, .mouse_enter);
}

/// Validates a focus target: valid id, live model entry, not parked, and
/// (for mouse_click) live mapped attributes.
fn resolveFocusTarget(win: u32, reason: Reason) bool {
    if (query.isInvalidWindow(win)) return false;
    const m = pipeline.state();
    const e = m.store.get(win) orelse return false;
    if (e.presence == .parked) return false;
    if (reason == .mouse_click and !isWindowMapped(core.getState().conn, win)) return false;
    return true;
}

/// Phase 1: resolves input model from cache (never blocking) and returns the
/// transition; `.none` when no focus change is needed.
pub fn prepareFocus(win: u32, reason: Reason) FocusTransition {
    if (!resolveFocusTarget(win, reason)) return .none;

    const resolved = icccm.peekInputModelResolved(win) orelse icccm.provisionalResolution();
    if (resolved.model == .no_input) {
        // `.no_input` is distinct from `.none`: never take model focus.
        return .no_input;
    }

    // Dedup unless an explicit raise is still needed; `old = null` skips
    // button ungrab/regrab of the same window.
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

/// Phase 1 clear: targets `last_applied` (what X was told), logging divergence
/// from model.focused. Callers must run clearFocus after this.
pub fn prepareClearFocus() FocusTransition {
    const applied = state.last_applied;
    const focused = getFocused();

    if (applied == null) return .none; // model-only focus (none) -- nothing applied to clear
    if (focused) |f| {
        if (f != applied) {
            log.warn(
                "focus: clear divergence last_applied=0x{x} model.focused=0x{x}; clearing applied",
                .{ applied.?, f },
            );
        }
    }

    return .{ .clear = .{ .old = applied } };
}

/// Fallback focus on the current workspace: focus_mru -> reversed tiled_order
/// -> floating. Skips no_input windows; clears focus if none remain.
pub fn focusFallback(m: *model_mod.Model, reason: Reason) FocusTransition {
    // Skip no_input candidates; clear focus only when none remain.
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

/// Prepares focus and writes model focus only when the transition lands it.
pub fn prepareAndSetFocus(m: *model_mod.Model, win: model_mod.WindowId, reason: Reason) FocusTransition {
    const prep = prepareFocus(win, reason);
    // yieldsModelFocus excludes `.no_input` refusal.
    if (yieldsModelFocus(prep)) setFocus(m, win);
    return prep;
}

// Apply phase.

/// Clears applied focus, resets suppression, refocuses root.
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
            // Raise flag implies a float; record it in the ledger raise order.
            if (intent.flags.raise) {
                requests.raiseWindow(conn, intent.win);
                reconcile.floatRaise(intent.win);
            }

            if (intent.flags.take_focus_known)
                icccm.sendWMTakeFocusKnown(conn, intent.win, 0, true);

            // Bump so focus-consuming surfaces redraw.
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
/// Bypasses prepareFocus dedup; terminating and warns once per process.
pub fn handleFocusIn(event: *const xcb.xcb_focus_in_event_t) void {
    if (event.mode != xcb.XCB_NOTIFY_MODE_NORMAL) return;
    // FocusIn binding spells the target field `event`.
    const win = event.event;
    if (!query.isValidManagedWindow(win)) return;
    const m = pipeline.state();
    if (m.focused == win) return;
    if (!state.warned_focus_steal) {
        state.warned_focus_steal = true;
        log.warn(
            "focus: 0x{x} stole input focus (model.focused=0x{x}); reasserting",
            .{ win, m.focused orelse xcb.XCB_WINDOW_NONE },
        );
    }
    reassertFocus(m);
}

/// Reapplies model focus after a steal (no raise, forced set_input_focus).
fn reassertFocus(m: *const model_mod.Model) void {
    if (m.focused) |target| {
        if (!m.store.has(target)) {
            // Dead window not yet torn down: focus root instead.
            const cs = core.getState();
            focusNow(cs.conn, cs.root);
            core.focus.bump();
            return;
        }
        const resolved = icccm.peekInputModelResolved(target) orelse icccm.provisionalResolution();
        applyPendingFocus(.{ .set = .{
            .win = target,
            .old = null,
            .flags = .{
                .set_input_focus = true,
                .raise = false,
                .take_focus_known = resolved.take_focus,
                .new_suppress = state.suppress_reason,
            },
        } });
    } else {
        clearTail();
    }
}

/// True when `win` is currently mapped/viewable.
inline fn isWindowMapped(conn: core.Connection, win: u32) bool {
    const reply = xcb.xcb_get_window_attributes_reply(conn, xcb.xcb_get_window_attributes(conn, win), null) orelse return false;
    defer std.c.free(reply);
    return reply.*.map_state == xcb.XCB_MAP_STATE_VIEWABLE;
}

/// Writes _NET_ACTIVE_WINDOW on root; no-op when atom unavailable.
fn advertiseActiveWindow(win: u32) void {
    if (state.net_active_window == xcb.XCB_ATOM_NONE) return;
    const cs = core.getState();
    _ = xcb.xcb_change_property(cs.conn, xcb.XCB_PROP_MODE_REPLACE, cs.root, state.net_active_window, xcb.XCB_ATOM_WINDOW, 32, 1, &win);
}

// Settle: deferred server round trip before lifting crossing suppression.

/// Fires async "server caught up" round trip; never calls setFocus itself.
pub fn beginTilingOpSettle() void {
    icccm.discardCookie(core.getState().conn, state.tiling_op_cookie);
    const cs = core.getState();
    state.tiling_op_cookie = xcb.xcb_get_input_focus(cs.conn);
}

/// Drains the pending settle reply and clears only `.tiling_operation`
/// suppression. Safe when nothing is pending.
pub fn drainTilingOpSettle() void {
    const cookie = state.tiling_op_cookie orelse return;
    var reply: ?*anyopaque = null;
    var err: ?*xcb.xcb_generic_error_t = null;
    _ = xcb.xcb_poll_for_reply(core.getState().conn, cookie.sequence, &reply, &err);
    if (reply == null and err == null) return; // still pending; cookie stays in flight
    state.tiling_op_cookie = null; // consumed either way
    if (err) |e| {
        std.c.free(e);
        return;
    }

    // Reply content is unused; consume it to drain XCB.
    std.c.free(reply.?);
    if (state.suppress_reason == .tiling_operation) state.suppress_reason = .none;
}

// Grab-wrapped commit API + focus cycle.

/// Focuses `win`; protocol, borders, and geometry land in one server grab.
pub fn grabFocus(win: u32, reason: Reason) void {
    grabFocusWithDuty(win, reason, null);
}

/// Focus with an optional `duty` inside the same grab before reconcile
/// (viewport snap). Hover focus is a focus-only commit and skips reconcile.
pub fn grabFocusWithDuty(win: u32, reason: Reason, duty: ?*const fn () void) void {
    const ft = prepareFocus(win, reason);
    if (!yieldsModelFocus(ft)) return;
    setFocus(pipeline.mut(), win);
    if (reason == .mouse_enter) {
        // Focus-only commit uses grabOnly (no pre-reconcile duties/ctx).
        const g = pipeline.grabOnly();
        defer g.deinit();
        applyPendingFocus(ft);
        return;
    }
    pipeline.reconcileGrabFocus(.{}, ft, .before, duty);
}

/// Cycles focus one step, committing the viewport-snap duty in the same grab.
pub fn cycleFocus(dir: types.Dir, duty: *const fn () void) void {
    const target = cycleTarget(dir) orelse return;
    grabFocusWithDuty(target, .user_command, duty);
}

/// Binds focus_select.cycleTarget to live model/current focus.
pub fn cycleTarget(dir: types.Dir) ?u32 {
    return focus_select.cycleTarget(pipeline.state(), getFocused(), dir);
}

// Re-exports from pure focus_select.

/// Focuses `win` and moves it to the front of the focus MRU.
pub const setFocus = focus_select.setFocus;

/// Clears model focus.
pub const clearFocus = focus_select.clearFocus;

/// Focused/unfocused border-pixel pick.
pub const focusedBorderColor = focus_select.focusedBorderColor;

/// Minimize-fallback target policy.
pub const fallbackFocusCandidate = focus_select.fallbackFocusCandidate;

/// MRU-previous focus target (swap_master).
pub const previousFocusCandidate = focus_select.previousFocusCandidate;

/// Visible windows of `ws` in on-screen order for cycling.
pub const collectCyclePool = focus_select.collectCyclePool;
