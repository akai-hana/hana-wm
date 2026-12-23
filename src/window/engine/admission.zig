//! Window admission: rules map, spawn queue, cookie batching, placement, and focus handoff for newly mapped windows.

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

pub const SpawnEntry = struct { workspace: u8, pid: u32 };

pub const SpawnMatch = struct { index: usize, heuristic: bool };

/// Match a new window against queued spawns. An exact PID match wins; when
/// the queue holds exactly one entry, an unknown PID (for example a client
/// that never sets _NET_WM_PID) falls back to that sole entry.
pub fn spawnQueueMatch(queue: []const SpawnEntry, win_pid: u32) ?SpawnMatch {
    for (queue, 0..) |e, i| if (win_pid != 0 and e.pid == win_pid) return .{ .index = i, .heuristic = false };
    if (queue.len != 1) return null;
    return .{ .index = 0, .heuristic = true };
}

const spawn_queue_capacity: usize = 64;

const State = struct { alloc: ?std.mem.Allocator = null, spawn_queue: std.ArrayListUnmanaged(SpawnEntry) = .empty, rules_map: std.StringHashMapUnmanaged(?u8) = .{} };

var state: ?State = null;

pub fn init(alloc: std.mem.Allocator) void {
    state = .{ .alloc = alloc };
    state.?.spawn_queue.ensureTotalCapacity(alloc, 16) catch |err| log.warn("admission: spawn queue pre-allocation failed ({s}); will grow on demand", .{@errorName(err)});
    buildRulesMap();
}

pub fn deinit() void {
    if (state) |*s| if (s.alloc) |a| {
        s.spawn_queue.deinit(a);
        s.rules_map.deinit(a);
    };
    state = null;
}

pub fn allocator() ?std.mem.Allocator {
    return if (state) |s| s.alloc else null;
}

/// Rebuild the class/instance rule map. The first rule for a key wins; a
/// floating rule is stored as a null workspace so matching stays a single map
/// lookup. Allocation failure skips that rule rather than failing admission.
pub fn buildRulesMapFrom(rules: *std.StringHashMapUnmanaged(?u8), alloc: std.mem.Allocator, config_rules: []const types.Rule) void {
    rules.clearRetainingCapacity();
    for (config_rules) |rule| {
        // Rules are a best-effort lookup cache: an allocation failure skips
        // that class rule instead of failing admission or boot.
        const gop = rules.getOrPut(alloc, rule.class_name) catch continue;
        if (!gop.found_existing) gop.value_ptr.* = if (rule.float) null else rule.workspace;
    }
}

pub fn buildRulesMap() void {
    if (comptime !build_options.has_workspaces) return;
    const alloc = state.?.alloc orelse return;
    buildRulesMapFrom(&state.?.rules_map, alloc, core.getState().config.workspaces.rules.items);
}

pub inline fn clampToValidWorkspace(target: u8, fallback: core.WorkspaceId) core.WorkspaceId {
    return if (target < query.getWorkspaceCount()) core.WorkspaceId.fromIndex(target) else fallback;
}

const AdmissionRule = struct { workspace: ?u8, float: bool };

fn findAdmissionRuleByClass(cookie: xcb.xcb_get_property_cookie_t) ?AdmissionRule {
    const reply = xcb.xcb_get_property_reply(core.getState().conn, cookie, null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 8 or reply.*.value_len == 0) return null;
    const raw: [*]const u8 = @ptrCast(xcb.xcb_get_property_value(reply));
    const wc = reply_mod.parseWmClass(raw[0..reply.*.value_len]) orelse return null;
    return matchRule(&state.?.rules_map, wc.instance, wc.class);
}

/// Look up a window class/instance pair, preferring the class name.
/// Empty keys never match; null value means float.
pub fn matchRule(rules: *const std.StringHashMapUnmanaged(?u8), instance: []const u8, class: []const u8) ?AdmissionRule {
    for ([_][]const u8{ class, instance }) |key| {
        if (key.len == 0) continue;
        if (rules.get(key)) |ws| return .{ .workspace = ws, .float = ws == null };
    }
    return null;
}

fn findSpawnQueueWorkspace(c_net_wm_pid: xcb.xcb_get_property_cookie_t) ?u8 {
    const win_pid: u32 = blk: {
        const pid_reply = xcb.xcb_get_property_reply(core.getState().conn, c_net_wm_pid, null) orelse break :blk 0;
        defer std.c.free(pid_reply);
        if (pid_reply.*.format != 32 or pid_reply.*.value_len < 1) break :blk 0;
        break :blk icccm.u32Values(pid_reply)[0];
    };
    const match = spawnQueueMatch(state.?.spawn_queue.items, win_pid) orelse {
        log.debug("spawn: no exact PID match for pid={d}, {d} pending; routing to current workspace", .{ win_pid, state.?.spawn_queue.items.len });
        return null;
    };
    if (match.heuristic) log.debug("spawn: no exact PID match for pid={d}, sole entry ws={d}, using heuristic", .{ win_pid, state.?.spawn_queue.items[match.index].workspace });
    return state.?.spawn_queue.swapRemove(match.index).workspace;
}

const AdmissionDecision = struct { workspace: core.WorkspaceId, float: bool };

/// Choose a new window's workspace and float state in priority order:
/// configured class rule, queued spawn workspace, then the current workspace.
/// The spawn queue entry is consumed only when it actually routes the window.
pub fn resolveAdmissionDecision(current_ws: core.WorkspaceId, cookies: WorkspaceCookies) AdmissionDecision {
    const cs = core.getState();
    if (cookies.wm_class) |cookie| if (findAdmissionRuleByClass(cookie)) |rule| {
        icccm.discardCookie(cs.conn, cookies.net_wm_pid);
        const ws = if (rule.workspace) |target| clampToValidWorkspace(target, current_ws) else current_ws;
        return .{ .workspace = ws, .float = rule.float };
    };
    if (cookies.net_wm_pid) |cookie| if (findSpawnQueueWorkspace(cookie)) |spawn_ws| return .{ .workspace = clampToValidWorkspace(spawn_ws, current_ws), .float = false };
    return .{ .workspace = current_ws, .float = false };
}

pub fn registerSpawn(workspace: core.WorkspaceId, pid: u32) void {
    const alloc = state.?.alloc orelse return;
    if (state.?.spawn_queue.items.len >= spawn_queue_capacity) {
        log.warn("registerSpawn: spawn queue full ({d} entries); entry dropped", .{spawn_queue_capacity});
        return;
    }
    state.?.spawn_queue.append(alloc, .{ .workspace = workspace.index, .pid = pid }) catch |err| log.warn("registerSpawn: failed to queue spawn entry: {}", .{err});
}

pub const WorkspaceCookies = struct {
    wm_class: ?xcb.xcb_get_property_cookie_t,
    net_wm_pid: ?xcb.xcb_get_property_cookie_t,

    pub fn discard(self: WorkspaceCookies, conn: core.Connection) void {
        icccm.discardCookie(conn, self.wm_class);
        icccm.discardCookie(conn, self.net_wm_pid);
    }
};

pub const PayloadCookies = struct {
    normal_hints: xcb.xcb_get_property_cookie_t,
    protocols: xcb.xcb_get_property_cookie_t,
    hints: xcb.xcb_get_property_cookie_t,
    transient: xcb.xcb_get_property_cookie_t,
    title: title_cache.TitleCookies,
    strut: struts.Cookies,

    pub fn discard(self: PayloadCookies, conn: core.Connection) void {
        title_cache.discardTitleCookies(conn, self.title);
        struts.discard(conn, self.strut);
        inline for (.{ self.normal_hints, self.protocols, self.hints, self.transient }) |ck| xcb.xcb_discard_reply(conn, ck.sequence);
    }
};

pub const AdmissionCookies = struct { workspace: WorkspaceCookies, payload: PayloadCookies };

pub fn fireAdmissionCookies(conn: core.Connection, win: u32) AdmissionCookies {
    const cs = core.getState();
    const wm_class_atom = atoms.getAtomOrZero("WM_CLASS");
    const wm_class: ?xcb.xcb_get_property_cookie_t = if (comptime !build_options.has_workspaces)
        null
    else if (cs.config.workspaces.rules.items.len > 0 and wm_class_atom != 0)
        icccm.firePropQuery(conn, win, wm_class_atom, xcb.XCB_ATOM_STRING, icccm.property_max_length)
    else
        null;
    const net_wm_pid: ?xcb.xcb_get_property_cookie_t = if (state.?.spawn_queue.items.len > 0)
        icccm.firePropQuery(conn, win, atoms.getAtomOrZero("_NET_WM_PID"), xcb.XCB_ATOM_CARDINAL, 1)
    else
        null;
    const normal_hints = icccm.firePropQuery(conn, win, xcb.XCB_ATOM_WM_NORMAL_HINTS, xcb.XCB_ATOM_WM_SIZE_HINTS, reply_mod.wm_normal_hints_long_length);
    const protocols = icccm.fireWMProtocolsQuery(conn, win) orelse icccm.firePropQuery(conn, win, 0, xcb.XCB_ATOM_ATOM, icccm.property_max_length);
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

fn claimManagedEventMask(conn: core.Connection, win: u32) void {
    _ = xcb.xcb_change_window_attributes(conn, win, xcb.XCB_CW_EVENT_MASK, &[_]u32{masks.EventMasks.managed_window});
}

pub const AdmissionDrain = struct { size_hints: ?model_mod.SizeHints, transient_for: ?u32, is_dock: bool = false, strut: ?struts.Insets = null };

pub fn drainAdmissionCookies(conn: core.Connection, win: u32, cookies: PayloadCookies) AdmissionDrain {
    const size_hints = window.parseSizeHints(cookies.normal_hints);
    icccm.populateFocusCacheFromCookies(conn, win, cookies.protocols, cookies.hints);
    title_cache.collectTitleCookies(conn, win, cookies.title);
    const dock = struts.drain(conn, cookies.strut);
    return .{ .size_hints = size_hints, .transient_for = drainTransientFor(conn, cookies.transient), .is_dock = dock.is_dock, .strut = dock.strut };
}

fn drainTransientFor(conn: core.Connection, cookie: xcb.xcb_get_property_cookie_t) ?u32 {
    const reply = xcb.xcb_get_property_reply(conn, cookie, null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32 or reply.*.value_len == 0) return null;
    const parent = icccm.u32Values(reply)[0];
    return if (parent == xcb.XCB_WINDOW_NONE) null else parent;
}

pub fn discardAdmissionCookies(conn: core.Connection, cookies: AdmissionCookies) void {
    cookies.workspace.discard(conn);
    cookies.payload.discard(conn);
}

/// Admit a mapped window into the model. Capacity failure leaves the window
/// unmanaged and clears every cache populated by the admission queries.
pub fn mapRequest(win: model_mod.WindowId, target_ws: u8, on_current: bool, float_rect: ?model_mod.Rect, size_hints: ?model_mod.SizeHints) void {
    const m = pipeline.mut();
    if (query.isManaged(win)) return;
    claimManagedEventMask(core.getState().conn, win);
    window_state_ops.register(m, win, if (on_current) null else model_mod.WSId.fromIndex(target_ws)) catch {
        log.warn("mapRequest: capacity full; window 0x{x} left unmanaged", .{win});
        title_cache.removeWindow(win);
        icccm.evict(win);
        _ = struts.release(win);
        return;
    };
    const e = m.store.getPtr(win);
    if (e) |ep| {
        if (size_hints) |h| ep.size_hints = h;
    }
    if (float_rect) |rect| {
        if (e) |ep| model_mod.detachTiledToFloating(m, ep, win, rect);
    } else {
        const home: model_mod.WSId = if (on_current) m.current else window.clampToValidWorkspace(target_ws, model_mod.WSId.fromIndex(m.current.index));
        if (layout.geometry.spawnHeadSlot(m, home)) |head_slot| layout.mutation.reorderTiled(m, win, head_slot);
    }
    focus.initWindowGrabs(win);
    core.window.bump();
    if (!on_current) return;
    const focusTransition = focus.prepareAndSetFocus(m, win, .window_spawn);
    pipeline.reconcileGrabFocus(.{}, focusTransition, .after, null);
}

pub fn focusAfterGeometry() void {
    if (pipeline.state().focused) |focused| {
        const focusTransition = focus.prepareAndSetFocus(pipeline.mut(), focused, .window_spawn);
        pipeline.reconcileGrabFocus(.{}, focusTransition, .after, null);
    } else {
        pipeline.reconcileGrab(.{});
    }
}

pub fn admitWindow(win: u32, target_ws: u8, on_current: bool, float: bool, size_hints: ?model_mod.SizeHints, transient_for: ?u32) void {
    const cs = core.getState();
    var float_rect: ?model_mod.Rect = if (float or transient_for != null) window.getGeometry(cs.conn, win) else null;
    if (float_rect) |*fr| if (transient_for) |parent| {
        if (parentCenteredRect(parent, fr.*)) |centered| fr.* = centered;
    };
    mapRequest(win, target_ws, on_current, float_rect, size_hints);
}

fn parentCenteredRect(parent: u32, dialog: model_mod.Rect) ?model_mod.Rect {
    const m = pipeline.state();
    const parent_rect: model_mod.Rect = reconcile.truthRect(m, parent) orelse (window.getGeometry(core.getState().conn, parent) orelse return null);
    return model_mod.centerRectIn(parent_rect, dialog.width, dialog.height, usable_area_mod.workArea(core.getState().screen));
}

fn resolveClassFloat(conn: core.Connection, cookies: WorkspaceCookies) bool {
    const float = if (cookies.wm_class) |cookie| if (findAdmissionRuleByClass(cookie)) |rule| rule.float else false else false;
    icccm.discardCookie(conn, cookies.net_wm_pid);
    return float;
}

pub fn adoptSession(restore_path: []const u8) void {
    if (!session.loadToGlobal(core.getState().alloc, restore_path)) return;
    const n = adoptRootWindows() catch |err| blk: {
        log.err("Window adoption failed: {}", .{err});
        break :blk 0;
    };
    // Workspace/current-view state is session state even with zero surviving
    // windows (for example, layouts selected while every workspace is empty).
    session.applyModelLevel(pipeline.mut());
    if (n == 0) return;
    focusAfterGeometry();
}

fn findWindowRecord(windows: []const session.WindowRecord, win: u32) ?*const session.WindowRecord {
    for (windows) |*r| if (r.win == win) return r;
    return null;
}

fn restoredOrCurrent(record: ?*const session.WindowRecord) u8 {
    if (record) |r| if (model_mod.lowestBit(r.mask)) |ws| return @intCast(ws.index);
    return query.getCurrentWorkspace() orelse 0;
}

pub fn applyRestoredRecord(m: *model_mod.Model, win: u32, record: *const session.WindowRecord) void {
    const e = m.store.getPtr(win) orelse return;
    e.mask = record.mask;
    switch (record.anchor) {
        .tiled => {},
        .floating => |rect| model_mod.detachTiledToFloating(m, e, win, rect),
    }
    if (record.ext) |stored| {
        const header = session.decodeExt(stored);
        _ = registry.deserializeWindowExt(header.claimed_name, header.legacy_ordinal, win, header.payload, m);
    }
}

const AdoptionEntry = struct { win: u32, attr_cookie: xcb.xcb_get_window_attributes_cookie_t, record: ?*const session.WindowRecord, cookies: AdmissionCookies };

fn adoptRootWindows() !usize {
    const alloc = allocator() orelse return 0;
    const cs = core.getState();
    const conn = cs.conn;
    const tree_reply = xcb.xcb_query_tree_reply(conn, xcb.xcb_query_tree(conn, cs.root), null) orelse return 0;
    defer std.c.free(tree_reply);
    const children = xcb.xcb_query_tree_children(tree_reply);
    const child_count: usize = @intCast(xcb.xcb_query_tree_children_length(tree_reply));
    const loaded = session.loaded();
    var entries: std.ArrayListUnmanaged(AdoptionEntry) = .empty;
    defer entries.deinit(alloc);
    try entries.ensureTotalCapacity(alloc, child_count);
    for (children[0..child_count]) |win| {
        if (query.isManaged(win)) continue;
        if (usable_area_mod.surfaceWindow()) |bar_win| if (bar_win == win) continue;
        const record = if (loaded) |f| findWindowRecord(f.windows, win) else null;
        entries.appendAssumeCapacity(.{ .win = win, .attr_cookie = xcb.xcb_get_window_attributes(conn, win), .record = record, .cookies = fireAdmissionCookies(conn, win) });
    }
    var adopted: usize = 0;
    for (entries.items) |*entry| {
        const win = entry.win;
        const attr_reply = xcb.xcb_get_window_attributes_reply(conn, entry.attr_cookie, null);
        defer std.c.free(attr_reply);
        const adopt = if (attr_reply) |r| r.*.override_redirect == 0 and (r.*.map_state == xcb.XCB_MAP_STATE_VIEWABLE or (entry.record != null and entry.record.?.presence == .parked)) else false;
        if (!adopt) {
            discardAdmissionCookies(conn, entry.cookies);
            continue;
        }
        const drain = drainAdmissionCookies(conn, win, entry.cookies.payload);
        const float = if (entry.record == null)
            resolveClassFloat(conn, entry.cookies.workspace) or drain.is_dock
        else blk: {
            entry.cookies.workspace.discard(conn);
            break :blk false;
        };
        if (drain.is_dock) _ = struts.publish(win, drain.strut);
        admitWindow(win, restoredOrCurrent(entry.record), false, float, drain.size_hints, drain.transient_for);
        if (entry.record) |r| applyRestoredRecord(pipeline.mut(), win, r);
        adopted += 1;
    }
    log.info("Adopted {d} pre-existing windows", .{adopted});
    return adopted;
}
