//! Window admission: workspace rules map, spawn queue, batched property-query
//! cookies, placement decision, and shared registration for both the runtime
//! MapRequest path and boot-time session adoption. Geometry/size-hints helpers
//! live in window.zig; admission policy lives here.

const std = @import("std");
const build_options = @import("build_options");

const core = @import("core");
const xcb = core.xcb;
const masks = @import("masks");
const log = std.log.scoped(.admission);
const query = @import("query");
const icccm = @import("icccm");
const reply_mod = @import("reply");
const title_cache = @import("title_cache");
const atoms = @import("atoms");
const focus = @import("focus");
const model_mod = @import("model");
const window_state_ops = @import("window_state_ops");
const layout = @import("layout_provider").provider;
const types = @import("types");
const window = @import("window");
const session = @import("session");
const pipeline = @import("pipeline");
const reconcile = @import("reconcile");
const usable_area_mod = @import("usable_area");
const struts = @import("struts");
const registry = @import("registry");

// Pending (workspace, pid) spawn assignments consumed at admission.

pub const SpawnEntry = struct {
    workspace: u8,
    /// _NET_WM_PID of the grandchild; 0 for daemon-mode terminals.
    pid: u32,
};

/// One spawn-queue match: the INDEX of the entry to consume (swapRemove
/// order, which carries no meaning) and WHETHER it matched by exact PID or
/// by the sole-entry heuristic (the caller logs the two differently).
pub const SpawnMatch = struct {
    index: usize,
    heuristic: bool,
};

/// Matches this window's PID to a pending spawn, or null when ambiguous.
/// Exact PID requires `win_pid != 0`; a sole pending entry is unambiguous.
/// With zero/several entries and no exact hit, returns null (never guesses).
pub fn spawnQueueMatch(queue: []const SpawnEntry, win_pid: u32) ?SpawnMatch {
    for (queue, 0..) |e, i| {
        if (win_pid != 0 and e.pid == win_pid) return .{ .index = i, .heuristic = false };
    }
    if (queue.len != 1) return null;
    return .{ .index = 0, .heuristic = true };
}

const spawn_queue_capacity: usize = 64;

// Single State struct so init/deinit reset everything in one assignment.
const State = struct {
    /// Module allocator; null until init().
    alloc: ?std.mem.Allocator = null,

    spawn_queue: std.ArrayListUnmanaged(SpawnEntry) = .empty,

    // WM_CLASS name -> outcome (null = float, u8 = target workspace).
    // Rebuilt on init/reload; first rule wins; keys borrow config memory.
    rules_map: std.StringHashMapUnmanaged(?u8) = .{},
};

var state: ?State = null;

/// Resets admission state and rebuilds the rules map; called from window.init.
pub fn init(alloc: std.mem.Allocator) void {
    state = .{ .alloc = alloc };
    state.?.spawn_queue.ensureTotalCapacity(alloc, 16) catch |err| {
        log.warn(
            "admission: spawn queue pre-allocation failed ({s}); will grow on demand",
            .{@errorName(err)},
        );
    };
    buildRulesMap();
}

pub fn deinit() void {
    if (state) |*s| {
        if (s.alloc) |a| {
            s.spawn_queue.deinit(a);
            s.rules_map.deinit(a);
        }
    }
    state = null;
}

/// Module allocator; null before init (adoption's readiness guard).
pub fn allocator() ?std.mem.Allocator {
    return if (state) |s| s.alloc else null;
}

/// Rebuilds `rules` with first-rule-wins semantics (float -> null, workspace
/// -> target). Keys borrow config memory; an OOM drop behaves as unruled.
pub fn buildRulesMapFrom(
    rules: *std.StringHashMapUnmanaged(?u8),
    alloc: std.mem.Allocator,
    config_rules: []const types.Rule,
) void {
    rules.clearRetainingCapacity();
    for (config_rules) |rule| {
        const value: ?u8 = if (rule.float) null else rule.workspace;
        const gop = rules.getOrPut(alloc, rule.class_name) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = value;
    }
}

/// Rebuilds the live map from the current config (see buildRulesMapFrom).
pub fn buildRulesMap() void {
    if (comptime !build_options.has_workspaces) return;
    const alloc = state.?.alloc orelse return;
    buildRulesMapFrom(&state.?.rules_map, alloc, core.getState().config.workspaces.rules.items);
}

pub inline fn clampToValidWorkspace(target: u8, fallback: core.WorkspaceId) core.WorkspaceId {
    return if (target < query.getWorkspaceCount())
        core.WorkspaceId.fromIndex(target)
    else
        fallback;
}

/// Matched class rule: workspace target, or float on the current workspace.
const AdmissionRule = struct {
    workspace: ?u8,
    float: bool,
};

/// Resolves a pre-fired WM_CLASS cookie via the rules map (class, then instance).
fn findAdmissionRuleByClass(cookie: xcb.xcb_get_property_cookie_t) ?AdmissionRule {
    const reply = xcb.xcb_get_property_reply(core.getState().conn, cookie, null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 8 or reply.*.value_len == 0) return null;

    const raw: [*]const u8 = @ptrCast(xcb.xcb_get_property_value(reply));
    const data = raw[0..reply.*.value_len];

    const wc = reply_mod.parseWmClass(data) orelse return null;
    return matchRule(&state.?.rules_map, wc.instance, wc.class);
}

/// Hash lookup for WM_CLASS (class first when non-empty, then instance).
pub fn matchRule(
    rules: *const std.StringHashMapUnmanaged(?u8),
    instance: []const u8,
    class: []const u8,
) ?AdmissionRule {
    for ([_][]const u8{ class, instance }) |key| {
        if (key.len == 0) continue;
        if (rules.get(key)) |ws| return .{ .workspace = ws, .float = ws == null };
    }
    return null;
}

/// Drains `_NET_WM_PID` and matches it via spawnQueueMatch.
fn findSpawnQueueWorkspace(
    c_net_wm_pid: xcb.xcb_get_property_cookie_t,
) ?u8 {
    const win_pid: u32 = pid: {
        const pid_reply = xcb.xcb_get_property_reply(
            core.getState().conn,
            c_net_wm_pid,
            null,
        ) orelse break :pid 0;
        defer std.c.free(pid_reply);
        if (pid_reply.*.format != 32 or pid_reply.*.value_len < 1) break :pid 0;
        break :pid icccm.u32Values(pid_reply)[0];
    };

    const match = spawnQueueMatch(state.?.spawn_queue.items, win_pid) orelse {
        log.debug(
            "spawn: no exact PID match for pid={d}, {d} pending; routing to current workspace",
            .{ win_pid, state.?.spawn_queue.items.len },
        );
        return null;
    };
    if (match.heuristic) {
        log.debug(
            "spawn: no exact PID match for pid={d}, sole entry ws={d}, using heuristic",
            .{ win_pid, state.?.spawn_queue.items[match.index].workspace },
        );
    }
    // swapRemove returns the removed entry; order has no semantic meaning.
    const removed = state.?.spawn_queue.swapRemove(match.index);
    return removed.workspace;
}

/// Target workspace plus class-rule float flag for a mapped window.
const AdmissionDecision = struct {
    workspace: core.WorkspaceId,
    float: bool,
};

/// Drains workspace cookies (both consumed) to resolve placement/float.
pub fn resolveAdmissionDecision(
    current_ws: core.WorkspaceId,
    cookies: WorkspaceCookies,
) AdmissionDecision {
    const cs = core.getState();

    // Drain replies: WM_CLASS first, then _NET_WM_PID.
    if (cookies.wm_class) |cookie| if (findAdmissionRuleByClass(cookie)) |rule| {
        icccm.discardCookie(cs.conn, cookies.net_wm_pid);
        const ws = if (rule.workspace) |target|
            clampToValidWorkspace(target, current_ws)
        else
            current_ws;
        return .{ .workspace = ws, .float = rule.float };
    };
    if (cookies.net_wm_pid) |cookie| if (findSpawnQueueWorkspace(cookie)) |spawn_ws|
        return .{
            .workspace = clampToValidWorkspace(spawn_ws, current_ws),
            .float = false,
        };
    return .{ .workspace = current_ws, .float = false };
}

pub fn registerSpawn(workspace: core.WorkspaceId, pid: u32) void {
    const alloc = state.?.alloc orelse return;
    if (state.?.spawn_queue.items.len >= spawn_queue_capacity) {
        log.warn(
            "registerSpawn: spawn queue full ({d} entries); entry dropped",
            .{spawn_queue_capacity},
        );
        return;
    }
    state.?.spawn_queue.append(alloc, .{ .workspace = workspace.index, .pid = pid }) catch |err| {
        log.warn("registerSpawn: failed to queue spawn entry: {}", .{err});
    };
}

/// Conditional workspace-resolution cookies (null when not fired).
pub const WorkspaceCookies = struct {
    wm_class: ?xcb.xcb_get_property_cookie_t,
    net_wm_pid: ?xcb.xcb_get_property_cookie_t,

    /// Releases fired workspace replies without parsing.
    pub fn discard(self: WorkspaceCookies, conn: core.Connection) void {
        icccm.discardCookie(conn, self.wm_class);
        icccm.discardCookie(conn, self.net_wm_pid);
    }
};

/// Payload cookies fired up-front for every admitted window.
pub const PayloadCookies = struct {
    normal_hints: xcb.xcb_get_property_cookie_t,
    protocols: xcb.xcb_get_property_cookie_t,
    hints: xcb.xcb_get_property_cookie_t,
    /// ICCCM WM_TRANSIENT_FOR (dialog parent).
    transient: xcb.xcb_get_property_cookie_t,
    title: title_cache.TitleCookies,
    /// EWMH window-type list + strut; caller publishes struts before reconcile.
    strut: struts.Cookies,

    /// Discards every cookie without parsing.
    pub fn discard(self: PayloadCookies, conn: core.Connection) void {
        title_cache.discardTitleCookies(conn, self.title);
        struts.discard(conn, self.strut);
        inline for (.{
            self.normal_hints,
            self.protocols,
            self.hints,
            self.transient,
        }) |ck| xcb.xcb_discard_reply(conn, ck.sequence);
    }
};

/// Complete pre-fired cookie batch for one admitted window.
pub const AdmissionCookies = struct {
    workspace: WorkspaceCookies,
    payload: PayloadCookies,
};

/// Fires all property queries before any reply is drained.
pub fn fireAdmissionCookies(conn: core.Connection, win: u32) AdmissionCookies {
    const cs = core.getState();

    // Workspace resolution cookies (conditional).
    const wm_class_atom = atoms.getAtomOrZero("WM_CLASS");
    const wm_class: ?xcb.xcb_get_property_cookie_t =
        if (comptime build_options.has_workspaces)
            if (cs.config.workspaces.rules.items.len > 0 and wm_class_atom != 0)
                icccm.firePropQuery(conn, win, wm_class_atom, xcb.XCB_ATOM_STRING, icccm.property_max_length)
            else
                null
        else
            null;

    const net_wm_pid: ?xcb.xcb_get_property_cookie_t =
        if (state.?.spawn_queue.items.len > 0)
            icccm.firePropQuery(conn, win, atoms.getAtomOrZero("_NET_WM_PID"), xcb.XCB_ATOM_CARDINAL, 1)
        else
            null;

    // Payload property cookies (always fired).
    const normal_hints = icccm.firePropQuery(conn, win, xcb.XCB_ATOM_WM_NORMAL_HINTS, xcb.XCB_ATOM_WM_SIZE_HINTS, reply_mod.wm_normal_hints_long_length);
    const protocols = icccm.fireWMProtocolsQuery(conn, win) orelse
        icccm.firePropQuery(conn, win, 0, xcb.XCB_ATOM_ATOM, icccm.property_max_length);
    const hints = icccm.firePropQuery(conn, win, xcb.XCB_ATOM_WM_HINTS, xcb.XCB_ATOM_WM_HINTS, icccm.wm_hints_long_length);
    const transient = icccm.firePropQuery(conn, win, xcb.XCB_ATOM_WM_TRANSIENT_FOR, xcb.XCB_ATOM_WINDOW, 1);

    return .{
        .workspace = .{ .wm_class = wm_class, .net_wm_pid = net_wm_pid },
        .payload = .{
            .normal_hints = normal_hints,
            .protocols = protocols,
            .hints = hints,
            .transient = transient,
            .title = title_cache.fireTitleCookies(conn, win),
            .strut = struts.fireCookies(conn, win),
        },
    };
}

/// Claims the managed-window event mask (shared by both admission paths).
fn claimManagedEventMask(conn: core.Connection, win: u32) void {
    _ = xcb.xcb_change_window_attributes(
        conn,
        win,
        xcb.XCB_CW_EVENT_MASK,
        &[_]u32{masks.EventMasks.managed_window},
    );
}

/// Facts extracted from a payload cookie batch.
pub const AdmissionDrain = struct {
    size_hints: ?model_mod.SizeHints,
    /// WM_TRANSIENT_FOR parent id (unvalidated here), or null.
    transient_for: ?u32,
    /// Window declares `_NET_WM_WINDOW_TYPE_DOCK`.
    is_dock: bool = false,
    /// Dock's `_NET_WM_STRUT_PARTIAL` insets when dock-typed and valid.
    strut: ?struts.Insets = null,
};

/// Drains payload cookies into parsed hints, transient parent, and dock facts.
pub fn drainAdmissionCookies(conn: core.Connection, win: u32, cookies: PayloadCookies) AdmissionDrain {
    const size_hints = window.parseSizeHints(cookies.normal_hints);
    icccm.populateFocusCacheFromCookies(conn, win, cookies.protocols, cookies.hints);
    title_cache.collectTitleCookies(conn, win, cookies.title);
    const dock = struts.drain(conn, cookies.strut);
    return .{
        .size_hints = size_hints,
        .transient_for = drainTransientFor(conn, cookies.transient),
        .is_dock = dock.is_dock,
        .strut = dock.strut,
    };
}

/// Drains WM_TRANSIENT_FOR parent id; absent/empty/wrong-typed means none.
fn drainTransientFor(conn: core.Connection, cookie: xcb.xcb_get_property_cookie_t) ?u32 {
    const reply = xcb.xcb_get_property_reply(conn, cookie, null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32 or reply.*.value_len == 0) return null;
    const parent = icccm.u32Values(reply)[0];
    return if (parent == xcb.XCB_WINDOW_NONE) null else parent;
}

/// Discards a whole admission batch (failed adoption candidates must consume replies).
pub fn discardAdmissionCookies(conn: core.Connection, cookies: AdmissionCookies) void {
    cookies.workspace.discard(conn);
    cookies.payload.discard(conn);
}

/// Registers a newly admitted window and performs its single reconcile and
/// focus handoff. `float_rect` detaches the entry to float before reconcile;
/// off-current spawns return after registration. Caller claims masks/queries.
pub fn mapRequest(
    win: model_mod.WindowId,
    target_ws: u8,
    on_current: bool,
    float_rect: ?model_mod.Rect,
    size_hints: ?model_mod.SizeHints,
) void {
    const m = pipeline.mut();
    if (query.isManaged(win)) return; // double-manage guard, see query.isManaged

    // Shared managed event-mask claim for both admission paths.
    claimManagedEventMask(core.getState().conn, win);

    // A defined refusal (store or home-list full) leaves the window
    // unmanaged.
    window_state_ops.register(m, win, if (on_current) null else model_mod.WSId.fromIndex(target_ws)) catch {
        log.warn("mapRequest: capacity full; window 0x{x} left unmanaged", .{win});
        // Evict caches and struts: XIDs recycle, and the drain may have populated them.
        title_cache.removeWindow(win);
        icccm.evict(win);
        _ = struts.release(win);
        return;
    };
    // Install the drain's parsed hints on the fresh entry.
    const e = m.store.getPtr(win);
    if (e) |ep| {
        if (size_hints) |h| ep.size_hints = h;
    }

    // Float admission detaches before fifo placement assumes a tiled home.
    if (float_rect) |rect| {
        if (e) |ep| model_mod.detachTiledToFloating(m, ep, win, rect);
    } else {
        // Fifo spawn placement via layout provider; clamp the home workspace.
        const home: model_mod.WSId = if (on_current)
            m.current
        else
            window.clampToValidWorkspace(target_ws, model_mod.WSId.fromIndex(m.current.index));
        if (layout.spawnHeadSlot(m, home)) |head_slot|
            layout.reorderTiled(m, win, head_slot);
    }
    focus.initWindowGrabs(win);
    core.window.bump();

    if (!on_current) return;

    // Prepare focus before model write; apply X focus after reconcile in one grab.
    const ft = focus.prepareAndSetFocus(m, win, .window_spawn);
    pipeline.reconcileGrabFocus(.{}, ft, .after, null);
}

/// Applies focus after geometry for adopted windows (same ordering as mapRequest).
pub fn focusAfterGeometry() void {
    if (pipeline.state().focused) |focused| {
        const ft = focus.prepareAndSetFocus(pipeline.mut(), focused, .window_spawn);
        pipeline.reconcileGrabFocus(.{}, ft, .after, null);
    } else {
        pipeline.reconcileGrab(.{});
    }
}

/// Shared admission policy for MapRequest and boot-time adoption.
pub fn admitWindow(
    win: u32,
    target_ws: u8,
    on_current: bool,
    float: bool,
    size_hints: ?model_mod.SizeHints,
    transient_for: ?u32,
) void {
    const cs = core.getState();
    // Transients float and center over their parent.
    const as_float = float or transient_for != null;
    var float_rect: ?model_mod.Rect = if (as_float) window.getGeometry(cs.conn, win) else null;
    if (float_rect) |*fr| if (transient_for) |parent| {
        if (parentCenteredRect(parent, fr.*)) |centered| fr.* = centered;
    };
    mapRequest(win, target_ws, on_current, float_rect, size_hints);
}

/// Centers a dialog over its parent, clamped to work area.
fn parentCenteredRect(parent: u32, dialog: model_mod.Rect) ?model_mod.Rect {
    const m = pipeline.state();
    const parent_rect: model_mod.Rect = reconcile.truthRect(m, parent) orelse
        window.getGeometry(core.getState().conn, parent) orelse return null;
    return model_mod.centerRectIn(parent_rect, dialog.width, dialog.height, usable_area_mod.workArea(core.getState().screen));
}

/// Resolves only the class float bit for adoption; consumes both workspace cookies.
fn resolveClassFloat(conn: core.Connection, cookies: WorkspaceCookies) bool {
    const float = if (cookies.wm_class) |cookie|
        if (findAdmissionRuleByClass(cookie)) |rule| rule.float else false
    else
        false;
    icccm.discardCookie(conn, cookies.net_wm_pid);
    return float;
}

/// Adopts surviving root windows from a re-exec restore file, then restores
/// level and focus. Missing/unreadable restore file is an ordinary first boot.
pub fn adoptSession(restore_path: []const u8) void {
    if (!session.loadToGlobal(core.getState().alloc, restore_path)) return;

    const n = adoptRootWindows() catch |err| blk: {
        log.err("Window adoption failed: {}", .{err});
        break :blk 0;
    };
    // Nothing adopted: the file named windows the server no longer has, and
    // there is no level to re-apply and nothing to focus.
    if (n == 0) return;

    // Re-play the persisted level now that every window is registered; no
    // reconcile here — the single reconcile after adoptSession places every
    // adopted window exactly as it was.
    session.applyModelLevel(pipeline.mut());
    focusAfterGeometry();
}

/// Linear lookup of a window's restore record (bounded by store_capacity).
fn findWindowRecord(windows: []const session.WindowRecord, win: u32) ?*const session.WindowRecord {
    for (windows) |*r| {
        if (r.win == win) return r;
    }
    return null;
}

/// Restored home workspace (lowest set mask bit), else current workspace.
fn restoredOrCurrent(record: ?*const session.WindowRecord) u8 {
    if (record) |r| {
        if (r.mask != 0) return @intCast((model_mod.lowestBit(r.mask) orelse unreachable).index);
    }
    return query.getCurrentWorkspace() orelse 0;
}

/// Re-applies a restore record's mask/anchor/ext onto a registered entry.
/// Presence routes through the owning window module's deserialize hook;
/// `presence`/`covering_ws` themselves are handled by `session.applyModelLevel`.
pub fn applyRestoredRecord(m: *model_mod.Model, win: u32, record: *const session.WindowRecord) void {
    const e = m.store.getPtr(win) orelse return;

    e.mask = record.mask;

    switch (record.anchor) {
        .tiled => {},
        // Floating anchor carries the rect and leaves the tiled slot.
        .floating => |rect| model_mod.detachTiledToFloating(m, e, win, rect),
    }

    // Route non-null ext through the registry deserialize hook. A recognized
    // header narrows the target; magic bytes stay the fallback. Unclaimed blobs
    // leave the entry present and on-screen.
    if (record.ext) |stored| {
        const header = session.decodeExt(stored);
        _ = registry.deserializeWindowExt(
            header.claimed_name,
            header.legacy_ordinal,
            win,
            header.payload,
            m,
        );
    }
}

const AdoptionEntry = struct {
    win: u32,
    attr_cookie: xcb.xcb_get_window_attributes_cookie_t,
    record: ?*const session.WindowRecord,
    cookies: AdmissionCookies,
};

/// Adopts pre-existing root children (skipping managed, bar, and
/// override-redirect windows; unmapped only when restored parked). Fires all
/// attribute/property queries up-front, then drains in order. Does NOT
/// reconcile: caller runs applyModelLevel then one reconcile. Returns count.
fn adoptRootWindows() !usize {
    // Guard boot order: admission state must exist.
    const alloc = allocator() orelse return 0;

    const cs = core.getState();
    const conn = cs.conn;

    const tree_reply = xcb.xcb_query_tree_reply(
        conn,
        xcb.xcb_query_tree(conn, cs.root),
        null,
    ) orelse return 0;
    defer std.c.free(tree_reply);
    const children = xcb.xcb_query_tree_children(tree_reply);
    const child_count: usize = @intCast(xcb.xcb_query_tree_children_length(tree_reply));

    const loaded = session.loaded();

    // Fire all attribute and admission queries up-front; drain replies in order.
    var entries: std.ArrayListUnmanaged(AdoptionEntry) = .empty;
    defer entries.deinit(alloc);
    try entries.ensureTotalCapacity(alloc, child_count);

    for (children[0..child_count]) |win| {
        // Never re-admit a window another path already manages.
        if (query.isManaged(win)) continue;

        // The bar window is ours; leave it alone.
        if (usable_area_mod.surfaceWindow()) |bar_win| if (bar_win == win) continue;

        // Carry restore record into the drain loop.
        const record = if (loaded) |f| findWindowRecord(f.windows, win) else null;

        entries.appendAssumeCapacity(.{
            .win = win,
            .attr_cookie = xcb.xcb_get_window_attributes(conn, win),
            .record = record,
            .cookies = fireAdmissionCookies(conn, win),
        });
    }

    var adopted: usize = 0;
    for (entries.items) |*entry| {
        const win = entry.win;

        const attr_reply = xcb.xcb_get_window_attributes_reply(conn, entry.attr_cookie, null);
        defer std.c.free(attr_reply);

        // Skip override-redirect and non-viewable windows unless restored
        // parked; a vanished window's cookies are discarded below.
        const adopt = if (attr_reply) |r|
            r.*.override_redirect == 0 and
                (r.*.map_state == xcb.XCB_MAP_STATE_VIEWABLE or
                    (entry.record != null and entry.record.?.presence == .parked))
        else
            false;
        if (!adopt) {
            discardAdmissionCookies(conn, entry.cookies);
            continue;
        }

        // Restored windows use their record; record-less ones honor class
        // float and DOCK floating. Each cookie half is consumed exactly once.
        const drain = drainAdmissionCookies(conn, win, entry.cookies.payload);
        const float = if (entry.record == null)
            resolveClassFloat(conn, entry.cookies.workspace) or drain.is_dock
        else blk: {
            entry.cookies.workspace.discard(conn);
            break :blk false;
        };

        // Publish dock strut before the end-of-adoption reconcile.
        if (drain.is_dock) _ = struts.publish(win, drain.strut);

        // Register off-current so adoption reconciles once and keeps session focus.
        admitWindow(win, restoredOrCurrent(entry.record), false, float, drain.size_hints, drain.transient_for);

        if (entry.record) |r| applyRestoredRecord(pipeline.mut(), win, r);

        adopted += 1;
    }

    log.info("Adopted {d} pre-existing windows", .{adopted});
    return adopted;
}
