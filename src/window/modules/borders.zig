//! Optional window module: border width/color policy and per-batch sweeps.
//! Without this module the `borders` family dispatches no-ops and
//! `window.borderColorOf` returns 0 while the configured width stays intact.

const core = @import("core");
const xcb = core.xcb;

const model = @import("model");
const focus = @import("focus");
const pipeline = @import("pipeline");
const build_options = @import("build_options");
const requests = @import("requests");
const reconcile = @import("reconcile");
const query = @import("query");

fn coveredAt(occupants: []const ?model.WindowId, ws: model.WSId) bool {
    return ws.index < occupants.len and occupants[ws.index] != null;
}

/// True when `win` is hidden behind a covering (fullscreen) occupant and must
/// render borderless. Pinned floats stay above the cover; pinned tiled windows
/// follow the shown workspace `current`.
pub fn isBehindCoveringWindowWith(
    m: *const model.Model,
    win: u32,
    current: model.WSId,
    comptime has_fullscreen: bool,
    occupants: []const ?model.WindowId,
) bool {
    const e = m.store.get(win) orelse return false;
    if (model.isPinnedFloat(e)) return false;
    if (model.isPinned(e)) {
        return has_fullscreen and coveredAt(occupants, current);
    }
    if (model.findHome(m, win)) |home| {
        if (home.index < occupants.len) return occupants[home.index] != null;
    }
    return has_fullscreen and coveredAt(occupants, current);
}

fn focusedBorderColor(m: *const model.Model, win: u32) u32 {
    if (comptime !build_options.has_tiling) return 0;
    const cfg = &core.getState().config.tiling;
    return focus.focusedBorderColor(m, win, cfg.border_focused.raw(), cfg.border_unfocused.raw());
}

/// Border-color decision for the sweeps, against a precomputed occupant table.
pub fn resolveBorderColorWith(win: u32, occupants: []const ?model.WindowId) u32 {
    if (comptime !build_options.has_tiling) return 0;
    const m = pipeline.state();
    if (model.isCovering(m, win)) return 0;
    if (isBehindCoveringWindowWith(m, win, m.current, build_options.has_fullscreen, occupants)) return 0;
    return focusedBorderColor(m, win);
}

/// Reconcile-delta color hook: covering and parked windows are zeroed by the
/// reconciler's desire policy, so this only answers the focus-based color.
fn colorOf(win: model.WindowId, m: *const model.Model) u32 {
    return focusedBorderColor(m, win);
}

fn applyWidth(conn: core.Connection, win: u32) void {
    const w = core.borderWidth();
    if (w == 0) return;
    if (reconcile.sentGet(win)) |e| {
        if (e.bw == w) return;
    }
    _ = xcb.xcb_configure_window(conn, win, xcb.XCB_CONFIG_WINDOW_BORDER_WIDTH, &[_]u32{w});
    if (build_options.has_tiling) reconcile.markSentBorderWidth(win, w);
}

fn applyColor(conn: core.Connection, win: u32, color: u32) void {
    if (reconcile.markSentBorderPixelIfChanged(win, color)) requests.setBorderPixel(conn, win, color);
}

fn occupantTable() [model.max_workspaces]?model.WindowId {
    var table: [model.max_workspaces]?model.WindowId = @splat(null);
    model.coveringOccupants(pipeline.state(), &table);
    return table;
}

fn sweepCurrentWorkspace(comptime skip_tiled: bool) void {
    const cur = query.getCurrentWorkspace() orelse return;
    const cur_ws = model.WSId.fromIndex(cur);
    const m = pipeline.state();
    const occupants = occupantTable();
    const conn = core.getState().conn;

    var snapshot: [model.store_capacity]query.Entry = undefined;
    for (query.allWindowsInto(&snapshot)) |entry| {
        if (!model.visibleMasked(m, entry.presence, entry.mask, cur_ws)) continue;
        if (skip_tiled and build_options.has_tiling and query.isTiledMode(entry.win)) continue;
        applyColor(conn, entry.win, resolveBorderColorWith(entry.win, &occupants));
    }
}

fn updateWorkspaceBorders() void {
    sweepCurrentWorkspace(false);
}

fn updateFloatingWindowBorders() void {
    sweepCurrentWorkspace(true);
}

fn reloadBorders() void {
    const occupants = occupantTable();
    const conn = core.getState().conn;
    var snapshot: [model.store_capacity]query.Entry = undefined;
    for (query.allWindowsInto(&snapshot)) |entry| {
        applyWidth(conn, entry.win);
        applyColor(conn, entry.win, resolveBorderColorWith(entry.win, &occupants));
    }
}

pub const module: @import("window.contract").WindowModule = .{
    .name = "borders",
    .borders = .{
        .colorOf = colorOf,
        .updateWorkspaceBorders = updateWorkspaceBorders,
        .updateFloatingWindowBorders = updateFloatingWindowBorders,
        .reloadBorders = reloadBorders,
    },
};
